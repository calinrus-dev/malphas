"""One simulation step: pairs, contacts, sub-stepped solver, free flight, sleep.

A step finds the pairs that can touch before it ends and builds one contact patch per pair. The
bodies in a contact or a joint then run substeps of 1/480 s or less with soft constraints: impacts,
velocities, warm start, a biased sweep, positions, and a relaxation sweep that removes the velocity
the bias added. All other bodies follow the closed-form solution of free flight, and fast ones are
swept against the scene.
"""

from std.bit import pop_count
from std.math import ceil
from std.memory import pack_bits
from math.vec import TILE_WIDTH, Vec3f
from .box_contact import CLIP_SLACK, GRAZE
from .bounds import pair_margin, settle_bounds, stretch_bounds
from .broadphase import find_pairs
from .ccd import keep_start_positions, stop_fast_bodies
from .coloring import GROUPS, MARK_CONSTRAINED, GroupStarts, color_patches
from .contact import ContactPatch, ContactSet, PatchF32
from .contact_cache import carry_impulses, index_cache, patches_at, thaw_patches, was_pressed
from .contact_solver import solve_contacts, warm_start_contacts
from .contact_tiles import prepare_tiles, store_patches
from .dynamics import (
    body_tiles, fly_free_bodies, integrate_positions, integrate_velocities, load_bodies, store_bodies,
)
from .impacts import resolve_impacts
from .islands import update_sleep
from .jobs import (
    BODIES_PER_JOB, BODY_GRAIN, JOINTS_PER_JOB, MAX_JOBS, PAIR_GRAIN, PATCHES_PER_JOB, TILE_GRAIN, CrewPtr, DispatchJobsFn, LoopArgs,
    StepCrew, block_end, end_step, flush_subnormals, help_step, leads, run_loop, set_float_mode,
)
from .joint_bank import PhysicsJointBank, drop_joined_pairs, joint_bodies, wake_joined_bodies
from .joint_tiles import keep_tile_impulses
from .joints import joints_prepare, joints_solve, joints_warm_start
from .mesh_contact import MeshContacts, repeat_mesh_pairs
from .narrowphase import collide_bodies
from .tree_contact import solve_tree_contacts
from .tree_order import fill_tile, find_free_trees, is_in_free_tree, list_tree_runs
from .tree_steps import step_free_trees
from .types import BODY_FLAG_DYNAMIC, BODY_FLAG_SLEEPING, SHAPE_MESH, _f32_finite
from .world import PhysicsWorld, _wake_index, body_inv_inertia, load_vec3

comptime MIN_STEP: Float32 = 1e-4
comptime MAX_STEP: Float32 = 0.05  # Longer steps are cut to this one

# Waking an island changes the pairs, so they are found again. A sleeping island touches nothing
# outside itself, and the second pass is almost always the last.
comptime WAKE_PASSES: Int = 3

# Grazing boxes (see GRAZE) at rest that nothing presses together get no contact: no weight along the normal
# beyond this share of gravity, and no point that moves past the other body faster than this, in m/s.
comptime IDLE_SLOPE: Float32 = 0.01
comptime IDLE_SPEED: Float32 = 0.01
comptime PAIR_ASLEEP: Int = 1 << 32  # Counted above the contacts: a pair that waits for its turn to wake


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


@always_inline
def _find_contact(
    world: PhysicsWorld, i: Int, a: Int, b: Int, mut mesh: MeshContacts, mut out: ContactSet, least: Float32 = CLIP_SLACK
) -> Bool:
    """The contact of entry `i` of `arrays.pairs`. `least` is that of `collide_boxes`."""
    var margin = pair_margin(world, a, b)
    if world.u32_col(world.off_shape)[unsafe_offset=b] == SHAPE_MESH:
        return mesh.find(world, i, margin, out)
    return collide_bodies(world, a, b, margin, out, least)


def _is_idle(world: PhysicsWorld, a: Int, b: Int, mask: Int, n: Vec3f) -> Bool:
    """Whether two bodies rest next to each other and nothing presses them together along `n`: neither gravity nor
    a load of the last step."""
    var g = Vec3f(world.gravity_x, world.gravity_y, world.gravity_z)
    var weight = g.dot(n)
    if weight * weight > IDLE_SLOPE * IDLE_SLOPE * g.dot(g):
        return False
    var v = load_vec3(world, world.off_vx, world.off_vy, world.off_vz, a) - load_vec3(
        world, world.off_vx, world.off_vy, world.off_vz, b
    )
    var d = load_vec3(world, world.off_px, world.off_py, world.off_pz, b) - load_vec3(
        world, world.off_px, world.off_py, world.off_pz, a
    )
    var spin = load_vec3(world, world.off_wx, world.off_wy, world.off_wz, a).length() + load_vec3(
        world, world.off_wx, world.off_wy, world.off_wz, b
    ).length()
    return v.length() + spin * d.length() < IDLE_SPEED and not was_pressed(world, mask, a, b)


@always_inline
def _meet_pair(world: PhysicsWorld, i: Int, mask: Int, mut mesh: MeshContacts, mut contact: ContactSet) -> Int:
    """Fills `contact` and returns 1 if entry `i` of `arrays.pairs` has one, PAIR_ASLEEP if a body sleeps, else 0."""
    var key = world.u64_col(world.arrays.pairs)[unsafe_offset=i]
    var a = Int(key >> 32)
    var b = Int(key & 0xFFFFFFFF)
    var flags = world.u32_col(world.off_flags)
    if ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING) != 0:
        return PAIR_ASLEEP
    if _find_contact(world, i, a, b, mesh, contact, GRAZE):
        return 1
    var held = contact.grazes and not _is_idle(world, a, b, mask, contact.normal)
    return Int(held and _find_contact(world, i, a, b, mesh, contact))


@always_inline
def _start_patch(
    world: PhysicsWorld, key: UInt64, contact: ContactSet, mask: Int, scale: Float32, several: Bool
) -> ContactPatch:
    """The contact of a pair, with the impulses it ended the last step with. All in registers: it is read back while
    it is built, and the slot it goes to is not in the cache."""
    var a = Int(key >> 32)
    var b = Int(key & 0xFFFFFFFF)
    var gen = world.u32_col(world.off_gen)
    var zero = PatchF32(0.0)
    var patch = ContactPatch(
        UInt32(a), UInt32(b), UInt32(contact.count), 0, contact.normal, 0,
        gen[unsafe_offset=a], gen[unsafe_offset=b], contact.radius_a, contact.radius_b,
        contact.id, contact.x, contact.y, contact.z, contact.sep, zero, zero, zero,
    )
    carry_impulses(world, mask, patch, scale, several)
    return patch


def _collide_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Writes the contacts of a block of pairs one after another, from the slot of its first pair on,
    and leaves their number in `pairs_tmp`."""
    var keys = world.u64_col(world.arrays.pairs)
    var out = patches_at(world, world.arrays.cache_b).unsafe_offset(args.at + begin)
    var contact = ContactSet.empty()
    var mesh = MeshContacts()
    var found = 0
    for i in range(begin, end):
        var one = _meet_pair(world, args.first + i, args.mask, mesh, contact)
        if one == 1:
            var key = keys[unsafe_offset=args.first + i]
            out[unsafe_offset=found & (PAIR_ASLEEP - 1)] = _start_patch(
                world, key, contact, args.mask, args.h, mesh.has_several(key)
            )
        found += one
    world.u64_col(world.arrays.pairs_tmp)[unsafe_offset=begin // PAIR_GRAIN] = UInt64(found & (PAIR_ASLEEP - 1))
    return found


def _wake_touched(mut world: PhysicsWorld, i: Int, dt: Float32, mut mesh: MeshContacts) -> Bool:
    """Wakes the islands of entry `i` of `arrays.pairs` if a body of it sleeps and is about to be touched."""
    var key = world.u64_col(world.arrays.pairs)[unsafe_offset=i]
    var a = Int(key >> 32)
    var b = Int(key & 0xFFFFFFFF)
    var flags = world.u32_col(world.off_flags)
    var contact = ContactSet.empty()
    if (
        ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING) == 0
        or not _find_contact(world, i, a, b, mesh, contact)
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

    Every block of pairs starts at a slot of its own, and the gaps between them are closed up
    afterwards. A pair with a sleeping body gives no contact: if it is about to touch, its island is
    woken. When the array is full, contacts with fixed bodies replace those between dynamic ones, so a
    crowded world loses neighbors before it loses its floor.
    """
    var inv_m = world.f32_col(world.off_inv_mass)
    var mesh = MeshContacts()
    var out = patches_at(world, world.arrays.cache_b)
    var sizes = world.u64_col(world.arrays.pairs_tmp)
    var mask = index_cache(world)
    var cap = world.arrays.patch_cap
    var count = 0
    var next = 0
    while next < pairs and count < cap:
        var slots = min(pairs - next, cap - count)
        var first = count
        var found = run_loop[_collide_block](crew, world, slots, PAIR_GRAIN, LoopArgs(scale, next, first, mask))
        if wake and found >= PAIR_ASLEEP:
            for i in range(next, next + slots):
                woke = _wake_touched(world, i, dt, mesh) or woke
        count += Int(sizes[])
        for at in range(PAIR_GRAIN, block_end(crew, slots), PAIR_GRAIN):
            for i in range(first + at, first + at + Int(sizes[unsafe_offset=at // PAIR_GRAIN])):
                out[unsafe_offset=count] = out[unsafe_offset=i]
                count += 1
        next += slots
    var keys = world.u64_col(world.arrays.pairs)
    var contact = ContactSet.empty()
    var victim = 0
    for i in range(next, pairs):
        var found = _meet_pair(world, i, mask, mesh, contact)
        if found == PAIR_ASLEEP:
            woke = (wake and _wake_touched(world, i, dt, mesh)) or woke
        elif found != 0:
            world.stats.dropped_pairs += 1
            if inv_m[unsafe_offset=Int(keys[unsafe_offset=i] & 0xFFFFFFFF)] > Float32(0.0):
                continue
            while victim < cap and inv_m[unsafe_offset=Int(out[unsafe_offset=victim].body_b)] == Float32(0.0):
                victim += 1
            if victim < cap:
                var key = keys[unsafe_offset=i]
                out[unsafe_offset=victim] = _start_patch(world, key, contact, mask, scale, mesh.has_several(key))
                victim += 1
    return count


def _list_active(world: PhysicsWorld, bank: PhysicsJointBank) -> Int:
    """Lists the constrained bodies but those of free trees, padded with the massless one to whole tiles.
    Those with three equal moments come last: a tile of them turns without `turn_free`."""
    var mark = world.u32_col(world.arrays.mark)
    var active = world.u32_col(world.arrays.active)
    var trees = bank.loose_trees > 0
    var n = 0
    for last in range(2):
        for i in range(world.high_water):
            if mark[unsafe_offset=i] == 0:
                continue
            var moments = body_inv_inertia(world, i)
            var round_body = moments.x == moments.y and moments.y == moments.z
            if round_body == (last == 1) and not (trees and is_in_free_tree(world, bank, i)):
                active[unsafe_offset=n] = UInt32(i)
                n += 1
    return fill_tile(world, n, UInt32(world.capacity))


def _solve(
    crew: CrewPtr, mut world: PhysicsWorld, mut bank: PhysicsJointBank, patches: Int, h: Float32, substeps: Int
):
    """Moves the bodies of contacts and joints through the step."""
    var mark = world.u32_col(world.arrays.mark)
    for i in range(world.high_water):
        mark[unsafe_offset=i] = 0
    mark[unsafe_offset=world.capacity] = 0  # The massless body in the unused lanes of a tile
    var joints = 0
    for k in range(bank.joint_count):
        var a, b, moves = joint_bodies(world, bank, k)
        if moves and ((world.u32_col(world.off_flags)[unsafe_offset=a] | world.u32_col(world.off_flags)[unsafe_offset=b]) & BODY_FLAG_SLEEPING) == 0:
            mark[unsafe_offset=a] |= MARK_CONSTRAINED
            mark[unsafe_offset=b] |= MARK_CONSTRAINED
            joints += 1
    if joints > 0:
        joints_prepare(world, bank, h)
    else:
        bank.loose_trees = 0
        bank.tile_link = 0
    var starts = GroupStarts(fill=0)
    color_patches(world, bank, patches_at(world, world.arrays.cache_b), patches, starts)
    var joined = joints > find_free_trees(world, bank)
    var active = _list_active(world, bank) // TILE_WIDTH
    var runs = 0
    var all = list_tree_runs(world, bank, active * TILE_WIDTH, runs) // TILE_WIDTH
    var args = LoopArgs.of(h)
    _ = run_loop[load_bodies](crew, world, all, BODY_GRAIN, args)
    var bouncy = run_loop[prepare_tiles](crew, world, starts[GROUPS], 2 * TILE_GRAIN, args) > 0
    # The marks of the listed bodies become the times of their last blow, before any at 1
    var listed = world.u32_col(world.arrays.active)
    for i in range(active * TILE_WIDTH):
        mark[unsafe_offset=Int(listed[unsafe_offset=i])] = 1
    var clock = UInt32(1)
    for _ in range(substeps):
        if bouncy:
            resolve_impacts(crew, world, bank, starts, active, h, joined, clock)
        _ = run_loop[integrate_velocities](crew, world, active, BODY_GRAIN, args)
        if joined:
            joints_warm_start(world, bank, h)
        warm_start_contacts(crew, world, starts, h)
        if joined:
            joints_solve(world, bank, h, True)
        solve_contacts[True](crew, world, starts, h)
        solve_tree_contacts[True](world, bank, starts, h)
        _ = run_loop[integrate_positions](crew, world, active, BODY_GRAIN, args)
        if joined:
            joints_solve(world, bank, h, False)
        solve_contacts[False](crew, world, starts, h)
        solve_tree_contacts[False](world, bank, starts, h)
    if joined:
        keep_tile_impulses(bank)
    _ = run_loop[step_free_trees](crew, world, runs, 1, LoopArgs.of(h, substeps, Int(crew[].bank_address)))
    store_patches(crew, world, patches)
    _ = run_loop[store_bodies](crew, world, all, BODY_GRAIN, args)


def _count_bodies(mut world: PhysicsWorld):
    var flags = world.u32_col(world.off_flags)
    var awake = 0
    var asleep = 0
    for i in range(0, world.high_water, TILE_WIDTH):
        var f = flags.unsafe_load[width=TILE_WIDTH](i)
        var dynamic = (f & BODY_FLAG_DYNAMIC).ne(0)
        var sleeps = (f & BODY_FLAG_SLEEPING).ne(0)
        awake += Int(pop_count(pack_bits(dynamic & ~sleeps)))
        asleep += Int(pop_count(pack_bits(dynamic & sleeps)))
    world.stats.body_count = UInt32(world.body_count)
    world.stats.active_dynamic = UInt32(awake)
    world.stats.sleeping_count = UInt32(asleep)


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
        world.stats.broadphase_pairs = UInt32(pairs)
        world.stats.dropped_pairs = dropped
        if world.mesh_count > 0:
            pairs = repeat_mesh_pairs(world, pairs)
        if world.arrays.thaw:
            thaw_patches(world)
        var woke = False
        patches = _build_patches(crew, world, pairs, step, scale, attempt + 1 < WAKE_PASSES, woke)
        if not woke:
            break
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
    var mode = flush_subnormals()
    if leads(crew):
        _advance(crew, crew[].world()[], crew[].bank()[], crew[].dt)
        end_step(crew)
    else:
        help_step(crew)
    set_float_mode(mode)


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
    # Of the joints, only those that trees solved in the last step. One thread sweeps those of loops.
    var work = world.arrays.patch_count // PATCHES_PER_JOB + world.body_count // BODIES_PER_JOB + bank.tile_link // JOINTS_PER_JOB
    var jobs = min(work, MAX_JOBS)
    var alone = jobs < 2 or not dispatch_jobs
    var crew = StepCrew(world, bank, step, alone)
    var at: CrewPtr = Pointer(to=crew)
    if alone:
        var mode = flush_subnormals()
        _advance(at, world, bank, step)
        set_float_mode(mode)
    else:
        var job: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _step_job
        dispatch_jobs.value()(Pointer(to=job).unsafe_bitcast[UInt64]()[], UInt64(Int(at)), UInt32(jobs), UInt32(1))
    _ = crew^


def physics_step(mut world: PhysicsWorld, dt: Float32, dispatch_jobs: Optional[DispatchJobsFn] = None):
    """Advances a world without joints by `dt` seconds, clamped to 0.1 ms .. 50 ms."""
    var bank = PhysicsJointBank.empty()
    physics_step(world, bank, dt, dispatch_jobs)
