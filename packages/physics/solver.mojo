"""One simulation step: pairs, contacts, sub-stepped solver, free flight, sleep.

A step finds the pairs that can touch before it ends and builds one contact patch per pair. The
bodies in a contact or a joint then run substeps of 1/480 s or less with soft constraints: impacts,
velocities, warm start, a biased sweep, positions, and a relaxation sweep that removes the velocity
the bias added. All other bodies follow the closed-form solution of free flight, and fast ones are
swept against the scene.
"""

from std.math import ceil
from math.vec import TILE_WIDTH, Vec3f
from .bounds import pair_margin, settle_bounds, stretch_bounds
from .broadphase import find_pairs
from .ccd import keep_start_positions, stop_fast_bodies
from .coloring import MARK_CONSTRAINED, GroupStarts, color_patches
from .contact import ContactPatch, ContactSet, PatchF32
from .contact_cache import carry_impulses, index_cache, patches_at, thaw_patches
from .contact_solver import prepare_tiles, solve_contacts, store_patches, warm_start_contacts
from .dynamics import (
    body_tiles, fly_free_bodies, integrate_positions, integrate_velocities, load_bodies, store_bodies,
)
from .impacts import resolve_impacts
from .islands import update_sleep
from .jobs import (
    BODIES_PER_JOB, BODY_GRAIN, MAX_JOBS, PAIR_GRAIN, PATCHES_PER_JOB, TILE_GRAIN, CrewPtr, DispatchJobsFn, LoopArgs,
    StepCrew, end_step, help_step, leads, run_loop,
)
from .joint_bank import PhysicsJointBank, drop_joined_pairs, joint_bodies, wake_joined_bodies
from .joints import joints_prepare, joints_solve, joints_warm_start
from .narrowphase import collide_bodies
from .storage import CONTACT_COLORS
from .types import BODY_FLAG_DYNAMIC, BODY_FLAG_SLEEPING, _f32_finite
from .world import PhysicsWorld, _wake_index, load_vec3

comptime MIN_STEP: Float32 = 1e-4
comptime MAX_STEP: Float32 = 0.05  # Longer steps are cut to this one

# Waking an island changes the pairs, so they are found again. A sleeping island touches nothing
# outside itself, and the second pass is almost always the last.
comptime WAKE_PASSES: Int = 3

comptime PAIR_ASLEEP: UInt32 = 0xFFFFFFFF  # In `count` of a patch: the pair waits for its turn to wake


def _will_touch(world: PhysicsWorld, a: Int, b: Int, contact: ContactSet, dt: Float32) -> Bool:
    """Whether the surfaces overlap or close their gap within the step."""
    var flags = world.u32_col(world.off_flags)
    var va = load_vec3(world, world.off_vx, world.off_vy, world.off_vz, a)
    var vb = load_vec3(world, world.off_vx, world.off_vy, world.off_vz, b)
    var wa = load_vec3(world, world.off_wx, world.off_wy, world.off_wz, a)
    var wb = load_vec3(world, world.off_wx, world.off_wy, world.off_wz, b)
    var g = Vec3f(world.gravity_x, world.gravity_y, world.gravity_z) * dt
    if (flags[unsafe_offset=a] & BODY_FLAG_SLEEPING) == 0:
        va = va + g
    var d = load_vec3(world, world.off_px, world.off_py, world.off_pz, b) - load_vec3(
        world, world.off_px, world.off_py, world.off_pz, a
    )
    for k in range(contact.count):
        var p = contact.point(k)
        var closing = ((va + wa.cross(p)) - (vb + wb.cross(p - d))).dot(contact.normal)
        if contact.sep[k] <= max(closing * dt, Float32(0.0)):
            return True
    return False


def _collide_pair(world: PhysicsWorld, key: UInt64, mask: Int, scale: Float32, mut patch: ContactPatch):
    """Fills `patch` with the contact of a pair. `count` is 0 without one, PAIR_ASLEEP if a body sleeps."""
    var a = Int(key >> 32)
    var b = Int(key & 0xFFFFFFFF)
    var flags = world.u32_col(world.off_flags)
    if ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING) != 0:
        patch.count = PAIR_ASLEEP
        return
    var contact = ContactSet.empty()
    if not collide_bodies(world, a, b, pair_margin(world, a, b), contact):
        patch.count = 0
        return
    var gen = world.u32_col(world.off_gen)
    var zero = PatchF32(0.0)
    patch = ContactPatch(
        UInt32(a), UInt32(b), UInt32(contact.count), 0, contact.normal, 0,
        gen[unsafe_offset=a], gen[unsafe_offset=b], contact.radius_a, contact.radius_b,
        contact.id, contact.x, contact.y, contact.z, contact.sep, zero, zero, zero,
    )
    carry_impulses(world, mask, patch, scale)


def _collide_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    var keys = world.u64_col(world.arrays.pairs)
    var out = patches_at(world, world.arrays.cache_b)
    for i in range(begin, end):
        _collide_pair(world, keys[unsafe_offset=args.first + i], args.mask, args.h, out[unsafe_offset=args.at + i])
    return 0


def _wake_touched(mut world: PhysicsWorld, key: UInt64, dt: Float32) -> Bool:
    """Wakes the islands of a pair with a sleeping body if it is about to touch."""
    var a = Int(key >> 32)
    var b = Int(key & 0xFFFFFFFF)
    var flags = world.u32_col(world.off_flags)
    var contact = ContactSet.empty()
    if (
        ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING) == 0
        or not collide_bodies(world, a, b, pair_margin(world, a, b), contact)
        or not _will_touch(world, a, b, contact, dt)
    ):
        return False
    _wake_index(world, a)
    _wake_index(world, b)
    return True


def _build_patches(
    crew: CrewPtr, mut world: PhysicsWorld, pairs: Int, dt: Float32, scale: Float32, wake: Bool, mut woke: Bool
) -> Int:
    """Fills `cache_b` with the contacts of the candidate pairs, in pair order.

    Every pair gets a slot of its own, and the empty ones are closed up afterwards. A pair with a
    sleeping body gives no contact: if it is about to touch, its island is woken. When the array is
    full, contacts with fixed bodies replace those between dynamic ones, so a crowded world loses
    neighbors before it loses its floor.
    """
    var keys = world.u64_col(world.arrays.pairs)
    var inv_m = world.f32_col(world.off_inv_mass)
    var out = patches_at(world, world.arrays.cache_b)
    var mask = index_cache(world)
    var cap = world.arrays.patch_cap
    var count = 0
    var next = 0
    while next < pairs and count < cap:
        var slots = min(pairs - next, cap - count)
        var first = count
        _ = run_loop[_collide_block](crew, world, slots, PAIR_GRAIN, LoopArgs(scale, next, first, mask))
        for i in range(slots):
            var points = out[unsafe_offset=first + i].count
            if points == PAIR_ASLEEP:
                woke = (wake and _wake_touched(world, keys[unsafe_offset=next + i], dt)) or woke
            elif points != 0:
                if count != first + i:
                    out[unsafe_offset=count] = out[unsafe_offset=first + i]
                count += 1
        next += slots
    var victim = 0
    for i in range(next, pairs):
        var patch = out[]
        _collide_pair(world, keys[unsafe_offset=i], mask, scale, patch)
        if patch.count == PAIR_ASLEEP:
            woke = (wake and _wake_touched(world, keys[unsafe_offset=i], dt)) or woke
        elif patch.count != 0:
            world.stats.dropped_pairs += 1
            if inv_m[unsafe_offset=Int(patch.body_b)] > Float32(0.0):
                continue
            while victim < cap and inv_m[unsafe_offset=Int(out[unsafe_offset=victim].body_b)] == Float32(0.0):
                victim += 1
            if victim < cap:
                out[unsafe_offset=victim] = patch
                victim += 1
    return count


def _list_active(world: PhysicsWorld) -> Int:
    """Lists the constrained bodies, padded with the massless one to whole tiles."""
    var mark = world.u32_col(world.arrays.mark)
    var active = world.u32_col(world.arrays.active)
    var n = 0
    for i in range(world.high_water):
        if mark[unsafe_offset=i] != 0:
            active[unsafe_offset=n] = UInt32(i)
            n += 1
    while n % TILE_WIDTH != 0:
        active[unsafe_offset=n] = UInt32(world.capacity)
        n += 1
    return n


def _solve(
    crew: CrewPtr, mut world: PhysicsWorld, mut bank: PhysicsJointBank, patches: Int, h: Float32, substeps: Int
):
    """Moves the bodies of contacts and joints through the step."""
    var mark = world.u32_col(world.arrays.mark)
    for i in range(world.high_water):
        mark[unsafe_offset=i] = 0
    mark[unsafe_offset=world.capacity] = 0  # The massless body in the unused lanes of a tile
    var joined = False
    for k in range(bank.joint_count):
        var a, b, moves = joint_bodies(world, bank, k)
        if moves and ((world.u32_col(world.off_flags)[unsafe_offset=a] | world.u32_col(world.off_flags)[unsafe_offset=b]) & BODY_FLAG_SLEEPING) == 0:
            mark[unsafe_offset=a] |= MARK_CONSTRAINED
            mark[unsafe_offset=b] |= MARK_CONSTRAINED
            joined = True
    var starts = GroupStarts(fill=0)
    color_patches(world, patches_at(world, world.arrays.cache_b), patches, starts)
    var active = _list_active(world) // TILE_WIDTH
    var args = LoopArgs.of(h)
    _ = run_loop[load_bodies](crew, world, active, BODY_GRAIN, args)
    _ = run_loop[prepare_tiles](crew, world, starts[CONTACT_COLORS + 1], 2 * TILE_GRAIN, args)
    if joined:
        joints_prepare(world, bank, h)
    # The marks of the listed bodies become the times of their last blow, before any at 1
    var listed = world.u32_col(world.arrays.active)
    for i in range(active * TILE_WIDTH):
        mark[unsafe_offset=Int(listed[unsafe_offset=i])] = 1
    var clock = UInt32(1)
    for _ in range(substeps):
        resolve_impacts(crew, world, bank, starts, active, h, joined, clock)
        _ = run_loop[integrate_velocities](crew, world, active, BODY_GRAIN, args)
        if joined:
            joints_warm_start(world, bank, h)
        warm_start_contacts(crew, world, starts, h)
        if joined:
            joints_solve(world, bank, h, True)
        solve_contacts[True](crew, world, starts, h)
        _ = run_loop[integrate_positions](crew, world, active, BODY_GRAIN, args)
        if joined:
            joints_solve(world, bank, h, False)
        solve_contacts[False](crew, world, starts, h)
    store_patches(crew, world, patches)
    _ = run_loop[store_bodies](crew, world, active, BODY_GRAIN, args)


def _count_bodies(mut world: PhysicsWorld):
    var flags = world.u32_col(world.off_flags)
    var awake = UInt32(0)
    var asleep = UInt32(0)
    for i in range(world.high_water):
        var f = flags[unsafe_offset=i]
        if (f & BODY_FLAG_DYNAMIC) != 0:
            if (f & BODY_FLAG_SLEEPING) != 0:
                asleep += 1
            else:
                awake += 1
    world.stats.body_count = UInt32(world.body_count)
    world.stats.active_dynamic = awake
    world.stats.sleeping_count = asleep


def _advance(crew: CrewPtr, mut world: PhysicsWorld, mut bank: PhysicsJointBank, step: Float32):
    # Contacts sink by the square of the substep length, so a long step takes more substeps.
    var substeps = max(Int(ceil(step * Float32(60 * world.solver_substeps) - Float32(0.01))), 1)
    var h = step / Float32(substeps)
    var scale = h / world.arrays.last_h if world.arrays.last_h > Float32(0.0) else Float32(0.0)
    var bodies = body_tiles(world)

    var pairs = 0
    var patches = 0
    for attempt in range(WAKE_PASSES):
        wake_joined_bodies(world, bank)
        if run_loop[stretch_bounds](crew, world, bodies, BODY_GRAIN, LoopArgs.of(step)) == 0:
            _count_bodies(world)
            return
        var dropped = UInt32(0)
        pairs = drop_joined_pairs(world, bank, find_pairs(world, dropped))
        world.stats.dropped_pairs = dropped
        if world.arrays.thaw:
            thaw_patches(world)
        var woke = False
        patches = _build_patches(crew, world, pairs, step, scale, attempt + 1 < WAKE_PASSES, woke)
        if not woke:
            break
    world.stats.broadphase_pairs = UInt32(pairs)
    keep_start_positions(world)
    _solve(crew, world, bank, patches, h, substeps)
    fly_free_bodies(world, crew, step, substeps)
    stop_fast_bodies(world, bank, step)
    _ = run_loop[settle_bounds](crew, world, bodies, BODY_GRAIN, LoopArgs.of())
    swap(world.arrays.cache_a, world.arrays.cache_b)
    world.arrays.patch_count = patches
    world.arrays.last_h = h
    update_sleep(world, bank, step)
    _count_bodies(world)


def _step_job(crew_address: UInt64, begin: UInt32, end: UInt32, worker: UInt32) abi("C"):
    var crew = CrewPtr(unsafe_from_address=Int(crew_address))
    if leads(crew):
        _advance(crew, crew[].world()[], crew[].bank()[], crew[].dt)
        end_step(crew)
    else:
        help_step(crew)


def physics_step(
    mut world: PhysicsWorld, mut bank: PhysicsJointBank, dt: Float32, dispatch_jobs: Optional[DispatchJobsFn] = None
):
    """Advances the world and the joints of `bank` by `dt` seconds, clamped to 0.1 ms .. 50 ms.

    `dispatch_jobs(function, context, items, grain)` calls `function(context, begin, end, worker)` for
    all items, on any threads, and returns when they are done. The result has the same bits without it.
    """
    world.stats.broadphase_pairs = 0
    world.stats.contact_count = 0
    world.stats.dropped_pairs = 0
    world.stats.ccd_hits = 0
    if world.storage_ptr == 0 or world.body_count == 0 or not _f32_finite(dt) or dt <= Float32(0.0):
        return
    var step = min(max(dt, MIN_STEP), MAX_STEP)
    var jobs = min(world.arrays.patch_count // PATCHES_PER_JOB + world.body_count // BODIES_PER_JOB, MAX_JOBS)
    var alone = jobs < 2 or not dispatch_jobs
    var crew = StepCrew(world, bank, step, alone)
    var at: CrewPtr = Pointer(to=crew)
    if alone:
        _advance(at, world, bank, step)
    else:
        var job: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _step_job
        dispatch_jobs.value()(Pointer(to=job).unsafe_bitcast[UInt64]()[], UInt64(Int(at)), UInt32(jobs), UInt32(1))
    _ = crew^


def physics_step(mut world: PhysicsWorld, dt: Float32, dispatch_jobs: Optional[DispatchJobsFn] = None):
    """Advances a world without joints by `dt` seconds, clamped to 0.1 ms .. 50 ms."""
    var bank = PhysicsJointBank.empty()
    physics_step(world, bank, dt, dispatch_jobs)
