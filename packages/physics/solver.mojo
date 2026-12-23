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
    fly_free_bodies, integrate_positions, integrate_velocities, load_active_bodies, store_active_bodies,
)
from .impacts import resolve_impacts
from .islands import update_sleep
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


def _build_patches(mut world: PhysicsWorld, pairs: Int, dt: Float32, scale: Float32, wake: Bool, mut woke: Bool) -> Int:
    """Fills `cache_b` with the contacts of the candidate pairs, in pair order.

    A pair with a sleeping body gives no contact: if it is about to touch, its island is woken.
    When the array is full, contacts with fixed bodies replace those between dynamic ones, so a
    crowded world loses neighbors before it loses its floor.
    """
    var keys = world.u64_col(world.arrays.pairs)
    var flags = world.u32_col(world.off_flags)
    var gen = world.u32_col(world.off_gen)
    var inv_m = world.f32_col(world.off_inv_mass)
    var out = patches_at(world, world.arrays.cache_b)
    var mask = index_cache(world)
    var cap = world.arrays.patch_cap
    var victim = 0
    var count = 0
    var contact = ContactSet.empty()
    var zero = PatchF32(0.0)
    for i in range(pairs):
        var key = keys[unsafe_offset=i]
        var a = Int(key >> 32)
        var b = Int(key & 0xFFFFFFFF)
        if not collide_bodies(world, a, b, pair_margin(world, a, b), contact):
            continue
        if ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING) != 0:
            if wake and _will_touch(world, a, b, contact, dt):
                _wake_index(world, a)
                _wake_index(world, b)
                woke = True
            continue
        var at = count
        if count < cap:
            count += 1
        else:
            world.stats.dropped_pairs += 1
            if inv_m[unsafe_offset=b] > Float32(0.0):
                continue
            while victim < cap and inv_m[unsafe_offset=Int(out[unsafe_offset=victim].body_b)] == Float32(0.0):
                victim += 1
            if victim == cap:
                continue
            at = victim
            victim += 1
        var patch = ContactPatch(
            UInt32(a), UInt32(b), UInt32(contact.count), 0, contact.normal, 0,
            gen[unsafe_offset=a], gen[unsafe_offset=b], contact.radius_a, contact.radius_b,
            contact.id, contact.x, contact.y, contact.z, contact.sep, zero, zero, zero,
        )
        carry_impulses(world, mask, patch, scale)
        out[unsafe_offset=at] = patch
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


def _solve(mut world: PhysicsWorld, mut bank: PhysicsJointBank, patches: Int, h: Float32, substeps: Int):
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
    var cache = patches_at(world, world.arrays.cache_b)
    var starts = GroupStarts(fill=0)
    color_patches(world, cache, patches, starts)
    var active = _list_active(world)
    load_active_bodies(world, active)
    prepare_tiles(world, cache, patches, starts[CONTACT_COLORS + 1], h)
    if joined:
        joints_prepare(world, bank, h)
    # The marks of the listed bodies become the times of their last blow, before any at 1
    var listed = world.u32_col(world.arrays.active)
    for i in range(active):
        mark[unsafe_offset=Int(listed[unsafe_offset=i])] = 1
    var clock = UInt32(1)
    for _ in range(substeps):
        resolve_impacts(world, bank, starts, active, h, joined, clock)
        integrate_velocities(world, active, h)
        if joined:
            joints_warm_start(world, bank, h)
        warm_start_contacts(world, starts, h)
        if joined:
            joints_solve(world, bank, h, True)
        solve_contacts[True](world, starts, h)
        integrate_positions(world, active, h)
        if joined:
            joints_solve(world, bank, h, False)
        solve_contacts[False](world, starts, h)
    store_patches(world, cache, patches)
    store_active_bodies(world, active)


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


def physics_step(mut world: PhysicsWorld, mut bank: PhysicsJointBank, dt: Float32):
    """Advances the world and the joints of `bank` by `dt` seconds, clamped to 0.1 ms .. 50 ms."""
    world.stats.broadphase_pairs = 0
    world.stats.contact_count = 0
    world.stats.dropped_pairs = 0
    world.stats.ccd_hits = 0
    if world.storage_ptr == 0 or world.body_count == 0 or not _f32_finite(dt) or dt <= Float32(0.0):
        return
    var step = min(max(dt, MIN_STEP), MAX_STEP)
    # Contacts sink by the square of the substep length, so a long step takes more substeps.
    var substeps = max(Int(ceil(step * Float32(60 * world.solver_substeps) - Float32(0.01))), 1)
    var h = step / Float32(substeps)
    var scale = h / world.arrays.last_h if world.arrays.last_h > Float32(0.0) else Float32(0.0)

    var pairs = 0
    var patches = 0
    for attempt in range(WAKE_PASSES):
        wake_joined_bodies(world, bank)
        if stretch_bounds(world, step) == 0:
            _count_bodies(world)
            return
        var dropped = UInt32(0)
        pairs = drop_joined_pairs(world, bank, find_pairs(world, dropped))
        world.stats.dropped_pairs = dropped
        if world.arrays.thaw:
            thaw_patches(world)
        var woke = False
        patches = _build_patches(world, pairs, step, scale, attempt + 1 < WAKE_PASSES, woke)
        if not woke:
            break
    world.stats.broadphase_pairs = UInt32(pairs)
    keep_start_positions(world)
    _solve(world, bank, patches, h, substeps)
    fly_free_bodies(world, step, substeps)
    stop_fast_bodies(world, bank, step)
    settle_bounds(world)
    swap(world.arrays.cache_a, world.arrays.cache_b)
    world.arrays.patch_count = patches
    world.arrays.last_h = h
    update_sleep(world, bank, step)
    _count_bodies(world)


def physics_step(mut world: PhysicsWorld, dt: Float32):
    """Advances a world without joints by `dt` seconds, clamped to 0.1 ms .. 50 ms."""
    var bank = PhysicsJointBank.empty()
    physics_step(world, bank, dt)
