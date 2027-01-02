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
from std.sys import size_of
from math.vec import TILE_WIDTH, Vec3f
from .box_contact import CLIP_SLACK, GRAZE
from .bounds import pair_margin, settle_bounds, stretch_bounds
from .broadphase import sort_pairs, sweep_pairs
from .ccd import keep_start_positions, stop_fast_bodies
from .coloring import GROUPS, MARK_CONSTRAINED, SERIAL_GROUP, color_patches, color_trees
from .contact import ContactPatch, ContactSet, PatchF32
from .contact_cache import carry_impulses, index_cache, patches_at, thaw_patches, was_pressed
from .contact_solver import solve_contacts, warm_start_contacts
from .contact_tiles import close_contacts, prepare_tiles, store_patches
from .dynamics import (
    body_tiles, fly_free_bodies, integrate_positions, integrate_velocities, load_bodies, store_bodies,
)
from .impacts import resolve_impacts
from .islands import update_sleep
from .jobs import (
    BODIES_PER_JOB, BODY_GRAIN, JOINTS_PER_JOB, PAIR_GRAIN, PATCHES_PER_JOB, PATCH_GRAIN, TILE_GRAIN, CrewPtr,
    DispatchJobsFn, LoopArgs, StepCrew, block_end, dismiss, flush_subnormals, gather, jobs_worth, run_loop,
    set_float_mode,
)
from .joint_bank import PhysicsJointBank, drop_joined_pairs, wake_joined_bodies
from .joint_tiles import (
    count_loop_jobs, follow_tile_turns, is_tile_body, keep_tile_impulses, load_joint_tiles, tile_bodies_of,
)
from .joints import JOINT_GRAIN, joints_prepare, joints_solve, joints_warm_start, set_up_joints
from .mesh_contact import MeshContacts, repeat_mesh_pairs
from .narrowphase import collide_bodies
from .storage import CONTACT_TILE_ROWS
from .tree_contact import solve_tree_contacts, warm_start_tree_contacts
from .tree_order import fill_tile, find_free_trees, is_in_free_tree, list_tree_runs
from .tree_steps import count_tree_jobs, step_free_trees
from .types import BODY_FLAG_DYNAMIC, BODY_FLAG_SLEEPING, SHAPE_MESH, _f32_finite
from .world import PhysicsWorld, _wake_index, body_inv_inertia, load_vec3

comptime MIN_STEP: Float32 = 1e-4
comptime MAX_STEP: Float32 = 0.05  # Longer steps are cut to this one

# Stages of a step. Each starts with work for one thread.
comptime FIND_PAIRS: Int = 0
comptime SORT_PAIRS: Int = 1
comptime COLLIDE: Int = 2
comptime ORDER_SOLVE: Int = 3
comptime MOVE: Int = 4
comptime LOOPS_DONE: Int = 5
comptime STEP_DONE: Int = 6  # Nothing moves

comptime LONG_STAGE: Int = 49152  # Contacts that one thread colors in about 800 us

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
    var apart = load_vec3(world, world.off_px, world.off_py, world.off_pz, b) - load_vec3(
        world, world.off_px, world.off_py, world.off_pz, a
    )
    var patch = ContactPatch(
        UInt32(a), UInt32(b), UInt32(contact.count), 0, contact.normal, 0,
        gen[unsafe_offset=a], gen[unsafe_offset=b], contact.radius_a, contact.radius_b,
        contact.id, contact.x, contact.y, contact.z, contact.sep, zero, zero, zero, apart, 0,
    )
    carry_impulses(world, mask, patch, scale, several)
    return patch


def _collide_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Writes the contacts of a block of pairs one after another, from the slot of its first pair on,
    and leaves their number in `pairs_tmp`. The first block writes to `cache_b`, where its contacts stay. Those
    of the others wait in the tiles for `_close_blocks`."""
    var keys = world.u64_col(world.arrays.pairs)
    var out = patches_at(world, world.arrays.cache_b if begin == 0 else world.arrays.tiles).unsafe_offset(args.at + begin)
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


def _close_blocks(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Moves the contacts of some blocks of pairs to `cache_b`. `pairs_tmp` has their slot and their number."""
    comptime assert size_of[ContactPatch]() <= CONTACT_TILE_ROWS * 4, "a tile has room for the patches of its lanes"
    var places = world.u64_col(world.arrays.pairs_tmp)
    for block in range(max(begin, 1), end):
        var place = places[unsafe_offset=block]
        var from_ = patches_at(world, world.arrays.tiles).unsafe_offset(args.at + block * PAIR_GRAIN)
        var to = patches_at(world, world.arrays.cache_b).unsafe_offset(Int(place >> 32))
        for i in range(Int(place & 0xFFFFFFFF)):
            to[unsafe_offset=i] = from_[unsafe_offset=i]
    return 0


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


@always_inline
def _contact_jobs(patches: Int) -> Int:
    """Threads for a number of contacts. Beyond eight each has to bring 512 more: they wait for each other at the end
    of every short loop, and for milliseconds if the system puts two of them on one processor."""
    return min(patches // PATCHES_PER_JOB, max(8, patches // 512))


def _build_patches(crew: CrewPtr, pairs: Int, dt: Float32, scale: Float32, wake: Bool, mut woke: Bool) -> Int:
    """Fills `cache_b` with the contacts of the candidate pairs, in pair order.

    Every block of pairs starts at a slot of its own, and the gaps between them are closed up
    afterwards. A pair with a sleeping body gives no contact: if it is about to touch, its island is
    woken. When the array is full, contacts with fixed bodies replace those between dynamic ones, so a
    crowded world loses neighbors before it loses its floor.
    """
    ref world = crew[].world()[]
    var inv_m = world.f32_col(world.off_inv_mass)
    var mesh = MeshContacts()
    var out = patches_at(world, world.arrays.cache_b)
    var places = world.u64_col(world.arrays.pairs_tmp)
    var mask = index_cache(world)
    var cap = world.arrays.patch_cap
    var count = 0
    var next = 0
    while next < pairs and count < cap:
        var slots = min(pairs - next, cap - count)
        var first = count
        var args = LoopArgs(scale, next, first, mask)
        var jobs = _contact_jobs(min(world.arrays.patch_count, slots))
        var found = run_loop[_collide_block](crew, world, slots, PAIR_GRAIN, args, jobs)
        if wake and found >= PAIR_ASLEEP:
            for i in range(next, next + slots):
                woke = _wake_touched(world, i, dt, mesh) or woke
        count += Int(places[])
        var blocks = (block_end(crew, slots) + PAIR_GRAIN - 1) // PAIR_GRAIN
        for block in range(1, blocks):
            var size = places[unsafe_offset=block]
            places[unsafe_offset=block] = UInt64(count) << 32 | size
            count += Int(size)
        # The thread that colors them next wants few contacts in its own cache.
        _ = run_loop[_close_blocks](crew, world, blocks, 64, args, jobs)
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


@always_inline
def _is_round(world: PhysicsWorld, body: Int) -> Bool:
    var moments = body_inv_inertia(world, body)
    return moments.x == moments.y and moments.y == moments.z


def _list_active(world: PhysicsWorld, bank: PhysicsJointBank) -> Int:
    """Lists the constrained bodies but those of free trees, padded with the massless one to whole tiles.
    Those with three equal moments come last: a tile of them turns without `turn_free`. If threads share the joints of
    loops, their bodies come first in both parts, in the order of the tiles, so that each stays with one thread."""
    var mark = world.u32_col(world.arrays.mark)
    var active = world.u32_col(world.arrays.active)
    var trees = bank.loose_trees > 0
    var tiled = bank.tile_bodies * TILE_WIDTH if bank.loop_jobs > 1 else 0
    var n = 0
    for last in range(2):
        for i in range(tiled):
            var body = Int(tile_bodies_of(world)[unsafe_offset=i])
            if body != world.capacity and _is_round(world, body) == (last == 1):
                active[unsafe_offset=n] = UInt32(body)
                n += 1
        for i in range(world.high_water):
            if mark[unsafe_offset=i] == 0 or (tiled > 0 and is_tile_body(world, i)):
                continue
            if _is_round(world, i) == (last == 1) and not (trees and is_in_free_tree(world, bank, i)):
                active[unsafe_offset=n] = UInt32(i)
                n += 1
    return fill_tile(world, n, UInt32(world.capacity))


def _find_pairs(crew: CrewPtr):
    ref world = crew[].world()[]
    ref plan = crew[].plan
    wake_joined_bodies(world, crew[].bank()[])
    plan.moving = run_loop[stretch_bounds](crew, world, body_tiles(world), BODY_GRAIN, LoopArgs.of(plan.dt))
    if plan.moving == 0:
        crew[].bank()[].loop_jobs = 0
        plan.stage = STEP_DONE
        return
    var dropped = UInt32(0)
    plan.pairs = sweep_pairs(world, dropped, crew)
    world.stats.dropped_pairs = dropped
    plan.stage = SORT_PAIRS


def _sort_pairs(crew: CrewPtr):
    ref world = crew[].world()[]
    ref plan = crew[].plan
    sort_pairs(world, plan.pairs)
    plan.pairs = drop_joined_pairs(world, crew[].bank()[], plan.pairs)
    world.stats.broadphase_pairs = UInt32(plan.pairs)
    if world.mesh_count > 0:
        plan.pairs = repeat_mesh_pairs(world, plan.pairs)
    if world.arrays.thaw:
        thaw_patches(world)
    plan.stage = COLLIDE


def _collide(crew: CrewPtr):
    ref world = crew[].world()[]
    ref plan = crew[].plan
    var scale = plan.h / world.arrays.last_h if world.arrays.last_h > Float32(0.0) else Float32(0.0)
    var woke = False
    plan.wake_passes += 1
    plan.patches = _build_patches(crew, plan.pairs, plan.dt, scale, plan.wake_passes < WAKE_PASSES, woke)
    plan.stage = FIND_PAIRS if woke else ORDER_SOLVE


def _order_solve(crew: CrewPtr):
    """Decides what the solver takes together, and on how many threads."""
    ref world = crew[].world()[]
    ref bank = crew[].bank()[]
    ref plan = crew[].plan
    keep_start_positions(world)
    var mark = world.u32_col(world.arrays.mark)
    for i in range(world.high_water):
        mark[unsafe_offset=i] = 0
    mark[unsafe_offset=world.capacity] = 0  # The massless body in the unused lanes of a tile
    var args = LoopArgs.of(plan.h, 0, Int(crew[].bank_address))
    var joints = 0
    if bank.joint_count > 0:
        joints = run_loop[set_up_joints](crew, world, bank.joint_count, JOINT_GRAIN, args)
    for k in range(bank.joint_count):
        ref s = bank.states()[unsafe_offset=k]
        if s.active:
            mark[unsafe_offset=Int(s.a)] |= MARK_CONSTRAINED
            mark[unsafe_offset=Int(s.b)] |= MARK_CONSTRAINED
    if joints > 0:
        joints_prepare(world, bank, plan.h)
        _ = run_loop[load_joint_tiles](crew, world, bank.tile_count, TILE_GRAIN, args)
    else:
        bank.loose_trees = 0
        bank.tile_link = 0
        bank.tile_count = 0
    var lone_tiles = count_loop_jobs(bank)
    color_patches(world, bank, patches_at(world, world.arrays.cache_b), plan.patches, plan.starts)
    color_trees(world, bank, patches_at(world, world.arrays.cache_b), plan.tree_starts)
    var free_joints = find_free_trees(world, bank)
    plan.joined = joints > free_joints
    # A sweep waits at the end of each color. As many threads as the widest one has blocks would find none in most
    # others, so the crew goes halfway to an average color.
    var widest = 0
    var colors = 0
    for c in range(SERIAL_GROUP):
        widest = max(widest, plan.starts[c + 1] - plan.starts[c])
        colors += Int(plan.starts[c + 1] > plan.starts[c])
    var width = (widest + plan.starts[SERIAL_GROUP] // max(colors, 1)) // 2
    var sweep_jobs = min(_contact_jobs(plan.patches), (width + TILE_GRAIN - 1) // TILE_GRAIN)
    # In contacts, which take one thread half a microsecond each in a step
    var loops = joints - bank.tile_link
    var split = (loops - bank.single_joints) * (bank.tile_count - lone_tiles) // max(bank.tile_count, 1)
    var shared = plan.starts[SERIAL_GROUP] * TILE_WIDTH + 16 * free_joints + plan.moving // 8 + split // 2
    var alone = (loops - split) // 2 + 20 * (bank.tile_link - free_joints)
    var loose_joints = Int(bank.trees()[unsafe_offset=bank.loose_trees - 1].link_end) if bank.loose_trees > 0 else 0
    var bound = loose_joints - free_joints
    plan.tree_jobs = count_tree_jobs(bank, bound)
    if plan.tree_jobs > 1:
        shared += 20 * bound
        alone -= 20 * bound
    plan.jobs = min(
        max(sweep_jobs, bank.loop_jobs, plan.tree_jobs, free_joints // JOINTS_PER_JOB, plan.moving // BODIES_PER_JOB),
        jobs_worth(shared, alone),
    )
    dismiss(crew, plan.jobs)
    plan.stage = MOVE


def _move(crew: CrewPtr):
    """Moves the bodies through the step: those of contacts and joints by substeps, the others at once."""
    ref world = crew[].world()[]
    ref bank = crew[].bank()[]
    ref plan = crew[].plan
    var h = plan.h
    var joined = plan.joined
    var active = _list_active(world, bank) // TILE_WIDTH
    var runs = 0
    var all = list_tree_runs(world, bank, active * TILE_WIDTH, runs) // TILE_WIDTH
    var args = LoopArgs.of(h)
    _ = run_loop[load_bodies](crew, world, all, BODY_GRAIN, args)
    var bouncy = run_loop[prepare_tiles](crew, world, plan.starts[GROUPS], 2 * TILE_GRAIN, args) > 0
    # The marks of the listed bodies become the times of their last blow, before any at 1
    var mark = world.u32_col(world.arrays.mark)
    var listed = world.u32_col(world.arrays.active)
    for i in range(active * TILE_WIDTH):
        mark[unsafe_offset=Int(listed[unsafe_offset=i])] = 1
    var free_jobs = max(runs, bank.loop_jobs, plan.tree_jobs, max(plan.moving - all * TILE_WIDTH, 0) // BODIES_PER_JOB)
    var clock = UInt32(1)
    for _ in range(plan.substeps if active > 0 else 0):
        if bouncy:
            resolve_impacts(crew, world, bank, plan.starts, active, h, joined, clock, free_jobs)
        _ = run_loop[integrate_velocities](crew, world, active, BODY_GRAIN, args)
        if joined:
            joints_warm_start(crew, world, bank, h)
        warm_start_contacts(crew, world, plan.starts, h)
        warm_start_tree_contacts(crew, world, h)
        if joined:
            joints_solve(crew, world, bank, h, True)
        solve_contacts[True](crew, world, plan.starts, h)
        solve_tree_contacts[True](crew, world, bank, h)
        _ = run_loop[integrate_positions](crew, world, active, BODY_GRAIN, args)
        if joined:
            joints_solve(crew, world, bank, h, False)
        solve_contacts[False](crew, world, plan.starts, h)
        solve_tree_contacts[False](crew, world, bank, h)
    var bank_args = LoopArgs.of(h, plan.substeps, Int(crew[].bank_address))
    if bank.tile_count > 0:
        _ = run_loop[follow_tile_turns](crew, world, bank.tile_bodies, BODY_GRAIN, args)
        _ = run_loop[keep_tile_impulses](crew, world, bank.tile_count, TILE_GRAIN, bank_args)
    _ = run_loop[step_free_trees](crew, world, runs, 1, bank_args)
    world.stats.contact_count = UInt32(run_loop[store_patches](crew, world, plan.patches, PATCH_GRAIN, LoopArgs.of()))
    plan.contact_end = block_end(crew, plan.patches)
    _ = run_loop[store_bodies](crew, world, all, BODY_GRAIN, args)
    fly_free_bodies(world, crew, plan.dt, plan.substeps)
    plan.stage = LOOPS_DONE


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


def _is_long(crew: CrewPtr) -> Bool:
    """Whether the next stage starts with more than about 800 us of work for one thread. For less the others stay. In
    the job pool they spin for the first 100 us as well, and sixteen that wake at once can find two on the same
    processor, which holds up all of them for milliseconds."""
    ref world = crew[].world()[]
    ref plan = crew[].plan
    if plan.stage == FIND_PAIRS:
        return 2 * world.body_count > LONG_STAGE
    if plan.stage == SORT_PAIRS:
        return plan.pairs // 2 > LONG_STAGE
    if plan.stage == COLLIDE:
        return world.arrays.patch_count > LONG_STAGE
    return plan.stage == ORDER_SOLVE and plan.patches + 4 * crew[].bank()[].joint_count > LONG_STAGE


def _run_stages(crew: CrewPtr):
    """Runs the next stage, and with other threads around all up to the next long one."""
    ref plan = crew[].plan
    while True:
        if plan.stage == FIND_PAIRS:
            _find_pairs(crew)
        elif plan.stage == SORT_PAIRS:
            _sort_pairs(crew)
        elif plan.stage == COLLIDE:
            _collide(crew)
        elif plan.stage == ORDER_SOLVE:
            _order_solve(crew)
        else:
            _move(crew)
        if not crew[].gathered or plan.stage >= LOOPS_DONE or _is_long(crew):
            return


def _advance(crew: CrewPtr, step: Float32):
    ref world = crew[].world()[]
    ref bank = crew[].bank()[]
    ref plan = crew[].plan
    # Contacts sink by the square of the substep length, so a long step takes more substeps.
    plan.dt = step
    plan.substeps = max(Int(ceil(step * Float32(60 * world.solver_substeps) - Float32(0.01))), 1)
    plan.h = step / Float32(plan.substeps)
    # Until the contacts and the loops are known, those of the last step tell how much there is to do.
    plan.jobs = max(
        _contact_jobs(world.arrays.patch_count), bank.loop_jobs, world.body_count // BODIES_PER_JOB,
        bank.tile_link // JOINTS_PER_JOB,
    )
    while plan.stage < LOOPS_DONE:
        gather[_run_stages](crew, 1 if _is_long(crew) else plan.jobs)
    if plan.stage == LOOPS_DONE:
        close_contacts(world, plan.contact_end)
        stop_fast_bodies(world, bank, step)
        _ = settle_bounds(world, LoopArgs.of(), 0, body_tiles(world))
        swap(world.arrays.cache_a, world.arrays.cache_b)
        world.arrays.patch_count = plan.patches
        world.arrays.last_h = plan.h
        update_sleep(world, bank, step)
    _count_bodies(world)


def physics_step(
    mut world: PhysicsWorld, mut bank: PhysicsJointBank, dt: Float32, dispatch_jobs: Optional[DispatchJobsFn] = None
):
    """Advances the world and the joints of `bank` by `dt` seconds, clamped to 0.1 ms .. 50 ms.

    `dispatch_jobs(function, context, items, grain)` calls `function(context, begin, end, worker)` for
    all items, on any threads, and returns when they are done. With a grain of 0 every thread gets one share of the
    items. A host that makes the calls one after another starts with the first item, because the others wait for the
    loops of that one. The result has the same bits without `dispatch_jobs`.
    """
    world.stats.broadphase_pairs = 0
    world.stats.contact_count = 0
    world.stats.dropped_pairs = 0
    world.stats.ccd_hits = 0
    if world.storage_ptr == 0 or world.body_count == 0 or not _f32_finite(dt) or dt <= Float32(0.0):
        return
    var crew = StepCrew(world, bank, dispatch_jobs)
    var mode = flush_subnormals()
    _advance(Pointer(to=crew), min(max(dt, MIN_STEP), MAX_STEP))
    set_float_mode(mode)
    _ = crew^


def physics_step(mut world: PhysicsWorld, dt: Float32, dispatch_jobs: Optional[DispatchJobsFn] = None):
    """Advances a world without joints by `dt` seconds, clamped to 0.1 ms .. 50 ms."""
    var bank = PhysicsJointBank.empty()
    physics_step(world, bank, dt, dispatch_jobs)
