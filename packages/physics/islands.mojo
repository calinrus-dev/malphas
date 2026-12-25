"""Sleep: islands of touching or joined bodies stop together once all of them are at rest."""

from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import TileBool, TileU32
from .bounds import is_driven, load_col, load_col3, load_start
from .contact import PATCH_TOUCHING
from .contact_cache import freeze_patches, patches_at
from .joint_bank import PhysicsJointBank, joint_bodies
from .types import BODY_FLAG_ALIVE, BODY_FLAG_DYNAMIC, BODY_FLAG_SLEEPING
from .world import PhysicsWorld, _store_vec3


@always_inline
def _awake_dynamic(world: PhysicsWorld, i: Int) -> TileBool:
    var f = world.u32_col(world.off_flags).unsafe_load[width=TILE_WIDTH](i)
    return (f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_SLEEPING)).eq(BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)


def _advance_timers(world: PhysicsWorld, dt: Float32) -> Bool:
    """Counts the time each awake body has been slow. Returns whether any has been for long enough.

    A body pushed out of an overlap moves without a velocity, so the way it went counts too.
    """
    var zero = TileF32(0.0)
    var due = False
    for i in range(0, world.high_water, TILE_WIDTH):
        var awake = _awake_dynamic(world, i)
        if not awake.reduce_or():
            continue
        var v = load_col3(world, world.off_vx, world.off_vy, world.off_vz, i)
        var w = load_col3(world, world.off_wx, world.off_wy, world.off_wz, i)
        var way = load_col3(world, world.off_px, world.off_py, world.off_pz, i) - load_start(world, i)
        var slow = (
            v.dot(v).lt(TileF32(world.sleep_lin_vel2))
            & way.dot(way).lt(TileF32(world.sleep_lin_vel2 * dt * dt))
            & w.dot(w).lt(TileF32(world.sleep_ang_vel2))
        )
        var t0 = load_col(world, world.off_sleep_timer, i)
        var t = awake.select(slow.select(t0 + TileF32(dt), zero), t0)
        world.f32_col(world.off_sleep_timer).unsafe_store[width=TILE_WIDTH](i, t)
        due = due or (awake & t.ge(TileF32(world.sleep_delay_sec))).reduce_or()
    return due


@always_inline
def _root(parent: Pointer[UInt32, MutUntrackedOrigin], i: Int) -> Int:
    var r = i
    while Int(parent[unsafe_offset=r]) != r:
        parent[unsafe_offset=r] = parent[unsafe_offset=Int(parent[unsafe_offset=r])]
        r = Int(parent[unsafe_offset=r])
    return r


@always_inline
def _join(
    world: PhysicsWorld, parent: Pointer[UInt32, MutUntrackedOrigin], state: Pointer[UInt32, MutUntrackedOrigin], a: Int, b: Int
):
    """Merges the islands of two bodies under the lower root. Fixed bodies do not connect islands, but
    hold them up."""
    var flags = world.u32_col(world.off_flags)
    var timer = world.f32_col(world.off_sleep_timer)
    var both = flags[unsafe_offset=a] & flags[unsafe_offset=b] & BODY_FLAG_DYNAMIC
    if both == 0:
        if is_driven(world, a):
            timer[unsafe_offset=b] = 0.0
        if is_driven(world, b):
            timer[unsafe_offset=a] = 0.0
        state[unsafe_offset=a] |= HELD
        state[unsafe_offset=b] |= HELD
        return
    var ra = _root(parent, a)
    var rb = _root(parent, b)
    parent[unsafe_offset=max(ra, rb)] = UInt32(min(ra, rb))


# What is known of a body, gathered at the root of its island
comptime RESTLESS: UInt32 = 1
comptime HELD: UInt32 = 2


def update_sleep(mut world: PhysicsWorld, bank: PhysicsJointBank, dt: Float32):
    """Puts the islands to sleep whose bodies have all been slow for `sleep_delay_sec`.

    With gravity, an island also has to touch something fixed or hang from it. What is slow without a
    hold is at the top of a throw, which lasts longer the weaker the gravity.
    """
    if not _advance_timers(world, dt):
        return
    var n = world.high_water
    var flags = world.u32_col(world.off_flags)
    var timer = world.f32_col(world.off_sleep_timer)
    var island = world.u32_col(world.arrays.island)
    var state = world.u32_col(world.arrays.mark)
    for i in range(0, n, TILE_WIDTH):
        # The island of a sleeping body stays: it names the group that wakes together.
        var self_index = TileU32(0, 1, 2, 3, 4, 5, 6, 7) + UInt32(i)
        var old = island.unsafe_load[width=TILE_WIDTH](i)
        island.unsafe_store[width=TILE_WIDTH](i, _awake_dynamic(world, i).select(self_index, old))
        state.unsafe_store[width=TILE_WIDTH](i, TileU32(0))
    var cache = patches_at(world, world.arrays.cache_a)
    for i in range(world.arrays.patch_count):
        if (cache[unsafe_offset=i].flags & PATCH_TOUCHING) != 0:
            _join(world, island, state, Int(cache[unsafe_offset=i].body_a), Int(cache[unsafe_offset=i].body_b))
    for k in range(bank.joint_count):
        var a, b, moves = joint_bodies(world, bank, k)
        if moves:
            _join(world, island, state, a, b)

    var awake = BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC
    var kinds = awake | BODY_FLAG_SLEEPING
    for i in range(n):
        if (flags[unsafe_offset=i] & kinds) == awake:
            # Parents come first, so one step from a parent already leads to its root
            var r = island[unsafe_offset=Int(island[unsafe_offset=i])]
            island[unsafe_offset=i] = r
            var own = state[unsafe_offset=i] | (RESTLESS if timer[unsafe_offset=i] < world.sleep_delay_sec else UInt32(0))
            state[unsafe_offset=Int(r)] |= own
    var falls = Vec3f(world.gravity_x, world.gravity_y, world.gravity_z).length_sq() > Float32(0.0)
    var ready = HELD if falls else UInt32(0)
    var slept = False
    var still = Vec3f(0.0, 0.0, 0.0)
    for i in range(n):
        if (flags[unsafe_offset=i] & kinds) != awake:
            continue
        if (state[unsafe_offset=Int(island[unsafe_offset=i])] & (RESTLESS | ready)) != ready:
            continue
        flags[unsafe_offset=i] |= BODY_FLAG_SLEEPING
        _store_vec3(world, i, world.off_vx, world.off_vy, world.off_vz, still)
        _store_vec3(world, i, world.off_wx, world.off_wy, world.off_wz, still)
        slept = True
    if slept:
        freeze_patches(world)
