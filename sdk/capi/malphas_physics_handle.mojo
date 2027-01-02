"""C structure mirrors, storage layout, pose interpolation and argument checks behind `MphysWorld*`."""
from std.memory import OpaquePointer
from std.reflection import reflect
from std.sys import size_of
from math import Quat, Vec3f
from physics import (
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_KINEMATIC,
    BODY_FLAG_SLEEPING,
    PhysicsEvent,
    PhysicsWorld,
    body_handle_index,
    physics_is_alive,
    physics_step,
    physics_world_init_in_buffer,
    physics_world_required_bytes,
)
from physics.types import BODY_COORD_LIMIT, _f32_finite, _vec3_finite, _vec3_within

comptime MPHYS_OK: Int32 = 0
comptime MPHYS_ERR_INVALID_ARGUMENT: Int32 = -1
comptime MPHYS_ERR_STALE_HANDLE: Int32 = -2
comptime MPHYS_ERR_CAPACITY: Int32 = -3
comptime MPHYS_ERR_NOT_DYNAMIC: Int32 = -10

# physics_step clamps its timestep to this range, so the fixed step does too.
comptime MIN_STEP: Float32 = 1e-4
comptime MAX_STEP: Float32 = 0.05

comptime WorldArg = Optional[OpaquePointer[MutUntrackedOrigin]]
comptime FloatsIn = Optional[Pointer[Float32, ImmAnyOrigin]]
comptime FloatsOut = Optional[Pointer[Float32, MutUntrackedOrigin]]


# =========================================================================
# C mirrors of sdk/include/malphas_physics.h
# =========================================================================
@fieldwise_init
struct MphysBodyDescC(TrivialRegisterPassable):
    var motion_type: UInt32
    var shape_kind: UInt32
    var px: Float32; var py: Float32; var pz: Float32
    var vx: Float32; var vy: Float32; var vz: Float32
    var hx: Float32; var hy: Float32; var hz: Float32
    var mass: Float32
    var restitution: Float32
    var friction: Float32
    var pad0: UInt32
    var user_entity_id: UInt64


@fieldwise_init
struct MphysBodyInfoC(TrivialRegisterPassable):
    var user_entity_id: UInt64
    var motion_type: UInt32
    var shape_kind: UInt32
    var flags: UInt32
    var hx: Float32; var hy: Float32; var hz: Float32
    var mass: Float32
    var restitution: Float32
    var friction: Float32
    var linear_damping: Float32
    var angular_damping: Float32
    var reserved: UInt32


@fieldwise_init
struct MphysHitC(TrivialRegisterPassable):
    var body_handle: UInt64
    var distance_or_toi: Float32
    var px: Float32; var py: Float32; var pz: Float32
    var nx: Float32; var ny: Float32; var nz: Float32
    var hit: UInt32


@fieldwise_init
struct MphysCapsuleSweepC(TrivialRegisterPassable):
    var sx: Float32; var sy: Float32; var sz: Float32
    var ex: Float32; var ey: Float32; var ez: Float32
    var radius: Float32
    var half_height: Float32
    var ignore_body: UInt64


@fieldwise_init
struct MphysCharMoveDescC(TrivialRegisterPassable):
    var px: Float32; var py: Float32; var pz: Float32
    var mx: Float32; var my: Float32; var mz: Float32
    var radius: Float32
    var half_height: Float32
    var step_height: Float32
    var max_slope_cos: Float32
    var skin_width: Float32
    var grounded_in: UInt32


@fieldwise_init
struct MphysCharMoveResultC(TrivialRegisterPassable):
    var px: Float32; var py: Float32; var pz: Float32
    var nx: Float32; var ny: Float32; var nz: Float32
    var ground_body: UInt64
    var grounded: UInt32
    var pad0: UInt32


@fieldwise_init
struct MphysSoaViewC(TrivialRegisterPassable):
    var pos_x: UInt64
    var pos_y: UInt64
    var pos_z: UInt64
    var vel_x: UInt64
    var vel_y: UInt64
    var vel_z: UInt64
    var high_water: UInt32
    var body_count: UInt32


@fieldwise_init
struct MphysBodyColumnsC(TrivialRegisterPassable):
    var pos_x: UInt64; var pos_y: UInt64; var pos_z: UInt64
    var rot_x: UInt64; var rot_y: UInt64; var rot_z: UInt64; var rot_w: UInt64
    var vel_x: UInt64; var vel_y: UInt64; var vel_z: UInt64
    var ang_vel_x: UInt64; var ang_vel_y: UInt64; var ang_vel_z: UInt64
    var user_entity_ids: UInt64
    var generations: UInt64
    var flags: UInt64
    var high_water: UInt32
    var body_count: UInt32


@fieldwise_init
struct MphysStatsC(TrivialRegisterPassable):
    var body_count: UInt32
    var awake_count: UInt32
    var sleeping_count: UInt32
    var pair_count: UInt32
    var contact_count: UInt32
    var reserved0: UInt32
    var reserved1: UInt32
    var reserved2: UInt32


def _is_packed[T: AnyType](expected_bytes: Int) -> Bool:
    """True when `T` has the expected size and no padding, so every offset matches the C header."""
    comptime types = reflect[T].field_types()
    var end = 0
    comptime for i in range(reflect[T].field_count()):
        comptime F = types[i]
        if reflect[T].field_offset[index=i]() != end:
            return False
        end += size_of[F]()
    return end == expected_bytes and size_of[T]() == expected_bytes


def verify_physics_abi():
    """Compile-time counterpart of the MPHYS_STATIC_ASSERT block in the header."""
    comptime assert _is_packed[MphysHitC](40)
    comptime assert _is_packed[MphysCapsuleSweepC](40)
    comptime assert _is_packed[MphysCharMoveDescC](48)
    comptime assert _is_packed[MphysCharMoveResultC](40)
    comptime assert _is_packed[MphysSoaViewC](56)
    comptime assert _is_packed[MphysBodyColumnsC](136)
    comptime assert _is_packed[MphysStatsC](32)
    comptime assert _is_packed[MphysBodyInfoC](56)
    comptime assert _is_packed[PhysicsEvent](64)
    # Four bytes after `pad0` align `user_entity_id`.
    comptime assert size_of[MphysBodyDescC]() == 72


# =========================================================================
# World handle and storage layout
# =========================================================================
struct PhysicsHandle(Movable):
    """The world and fixed-step clock behind one `MphysWorld*`."""

    var world: PhysicsWorld
    var owned_buf: Int  # 0 when the caller owns the storage
    var prev_pos: Int  # Float32[3 * capacity], positions before the last fixed step
    var prev_rot: Int  # Float32[4 * capacity], orientations before the last fixed step
    var fixed_dt: Float32
    var accumulator: Float32
    var alpha: Float32
    var max_substeps: UInt32
    var direct_step: UInt32  # mphys_step() ran since the last fixed step

    def __init__(out self, owned: Int):
        self.world = PhysicsWorld.empty()
        self.owned_buf = owned
        self.prev_pos = 0
        self.prev_rot = 0
        self.fixed_dt = Float32(1.0 / 60.0)
        self.accumulator = 0.0
        self.alpha = 1.0
        self.max_substeps = 4
        self.direct_step = 0


comptime HANDLE_BYTES: Int = (size_of[PhysicsHandle]() + 63) & ~63


@always_inline
def _align64(n: Int) -> Int:
    return (n + 63) & ~63


@always_inline
def effective_capacity(max_bodies: UInt32) -> Int:
    """Rounds the body count the way `physics_world_init_in_buffer` does."""
    return (max(Int(max_bodies), 64) + 7) & ~7


def storage_bytes(max_bodies: UInt32) -> UInt64:
    """Bytes from the aligned handle to the end of the last column."""
    var cap = effective_capacity(max_bodies)
    return UInt64(HANDLE_BYTES + _align64(cap * 12) + _align64(cap * 16)) + physics_world_required_bytes(cap)


def init_handle(base: Int, max_bodies: UInt32, owned: Int) -> Bool:
    """Builds the handle and world inside `storage_bytes` bytes at 64-byte aligned `base`.

    The storage may hold anything: each column is written before it is read.
    """
    var cap = effective_capacity(max_bodies)
    var h = PhysicsHandle(owned)
    var world_bytes = physics_world_required_bytes(cap)
    if physics_world_init_in_buffer(h.world, base + HANDLE_BYTES, world_bytes, cap) != 0:
        return False
    h.prev_pos = base + HANDLE_BYTES + Int(world_bytes)
    h.prev_rot = h.prev_pos + _align64(cap * 12)
    Pointer[PhysicsHandle, MutUntrackedOrigin](unsafe_from_address=base)[] = h^
    return True


# =========================================================================
# Fixed steps and interpolation
# =========================================================================
def remember_pose(h: PhysicsHandle, slot: Int):
    """Makes the previous pose equal to the current one, so a placed body does not streak across the scene."""
    var pos = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=h.prev_pos + slot * 12)
    var rot = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=h.prev_rot + slot * 16)
    pos[unsafe_offset=0] = h.world.f32_col(h.world.off_px)[unsafe_offset=slot]
    pos[unsafe_offset=1] = h.world.f32_col(h.world.off_py)[unsafe_offset=slot]
    pos[unsafe_offset=2] = h.world.f32_col(h.world.off_pz)[unsafe_offset=slot]
    rot[unsafe_offset=0] = h.world.f32_col(h.world.off_qx)[unsafe_offset=slot]
    rot[unsafe_offset=1] = h.world.f32_col(h.world.off_qy)[unsafe_offset=slot]
    rot[unsafe_offset=2] = h.world.f32_col(h.world.off_qz)[unsafe_offset=slot]
    rot[unsafe_offset=3] = h.world.f32_col(h.world.off_qw)[unsafe_offset=slot]


def remember_poses(h: PhysicsHandle):
    """`remember_pose` for every slot. Storage holds whole tiles of 8 slots, so the last tile stays inside it."""
    var px = h.world.f32_col(h.world.off_px)
    var py = h.world.f32_col(h.world.off_py)
    var pz = h.world.f32_col(h.world.off_pz)
    var qx = h.world.f32_col(h.world.off_qx)
    var qy = h.world.f32_col(h.world.off_qy)
    var qz = h.world.f32_col(h.world.off_qz)
    var qw = h.world.f32_col(h.world.off_qw)
    var pos = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=h.prev_pos)
    var rot = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=h.prev_rot)
    for i in range(0, h.world.high_water, 8):
        var xy = px.unsafe_load[width=8](i).join(py.unsafe_load[width=8](i))
        var z = pz.unsafe_load[width=8](i)
        var zz = z.join(z)
        pos.unsafe_store(i * 3, xy.shuffle[0, 8, 16, 1, 9, 17, 2, 10, 18, 3, 11, 19, 4, 12, 20, 5](zz))
        pos.unsafe_store(i * 3 + 16, xy.shuffle[13, 21, 6, 14, 22, 7, 15, 23, 0, 0, 0, 0, 0, 0, 0, 0](zz).slice[8]())
        var xz = qx.unsafe_load[width=8](i).interleave(qz.unsafe_load[width=8](i))
        var yw = qy.unsafe_load[width=8](i).interleave(qw.unsafe_load[width=8](i))
        rot.unsafe_store(i * 4, xz.interleave(yw))


def advance(mut h: PhysicsHandle, frame_dt: Float32) -> Int32:
    """Runs the fixed steps that `frame_dt` completes. Time beyond `max_substeps` steps is dropped."""
    h.accumulator += frame_dt
    var steps: UInt32 = 0
    while h.accumulator >= h.fixed_dt and steps < h.max_substeps:
        # Only the poses before the last step are read back.
        if h.accumulator - h.fixed_dt < h.fixed_dt or steps + 1 == h.max_substeps:
            remember_poses(h)
        physics_step(h.world, h.fixed_dt)
        h.accumulator -= h.fixed_dt
        h.direct_step = 0
        steps += 1
    if h.accumulator >= h.fixed_dt:
        h.accumulator = 0.0
    h.alpha = h.accumulator / h.fixed_dt
    return Int32(steps)


def interpolated_pose(h: PhysicsHandle, slot: Int, mut pos: Vec3f, mut rot: Quat):
    """Blends the poses before and after the last fixed step by the leftover frame time."""
    pos = Vec3f(
        h.world.f32_col(h.world.off_px)[unsafe_offset=slot],
        h.world.f32_col(h.world.off_py)[unsafe_offset=slot],
        h.world.f32_col(h.world.off_pz)[unsafe_offset=slot],
    )
    rot = Quat(
        h.world.f32_col(h.world.off_qx)[unsafe_offset=slot],
        h.world.f32_col(h.world.off_qy)[unsafe_offset=slot],
        h.world.f32_col(h.world.off_qz)[unsafe_offset=slot],
        h.world.f32_col(h.world.off_qw)[unsafe_offset=slot],
    )
    if h.direct_step != 0:
        return
    var a = h.alpha
    var p = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=h.prev_pos + slot * 12)
    var q = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=h.prev_rot + slot * 16)
    pos = Vec3f(p[unsafe_offset=0], p[unsafe_offset=1], p[unsafe_offset=2]) * (Float32(1.0) - a) + pos * a
    rot = Quat(q[unsafe_offset=0], q[unsafe_offset=1], q[unsafe_offset=2], q[unsafe_offset=3]).slerp(rot, a)


# =========================================================================
# Argument checks
# =========================================================================
@always_inline
def open_world(world: WorldArg) -> Pointer[PhysicsHandle, MutUntrackedOrigin]:
    return Pointer[PhysicsHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))


@always_inline
def load3(src: FloatsIn) -> Vec3f:
    var p = src.value()
    return Vec3f(p[unsafe_offset=0], p[unsafe_offset=1], p[unsafe_offset=2])


@always_inline
def store3(dst: FloatsOut, v: Vec3f):
    var p = dst.value()
    p[unsafe_offset=0] = v.x; p[unsafe_offset=1] = v.y; p[unsafe_offset=2] = v.z


@always_inline
def is_share(x: Float32) -> Bool:
    """A finite value from 0 to 1."""
    return x >= Float32(0.0) and x <= Float32(1.0)


@always_inline
def is_amount(x: Float32) -> Bool:
    """A finite value of 0 or more."""
    return _f32_finite(x) and x >= Float32(0.0)


@always_inline
def finite3(v: Vec3f) -> Bool:
    return _vec3_finite(v)


@always_inline
def is_position(v: Vec3f) -> Bool:
    """A point where a body can be placed."""
    return _vec3_within(v, BODY_COORD_LIMIT)


def velocity_target(h: PhysicsHandle, body: UInt64) -> Int32:
    """MPHYS_OK for a live dynamic or kinematic body, or the error code."""
    if not physics_is_alive(h.world, body):
        return MPHYS_ERR_STALE_HANDLE
    var flags = h.world.u32_col(h.world.off_flags)[unsafe_offset=body_handle_index(body)]
    return MPHYS_OK if (flags & (BODY_FLAG_DYNAMIC | BODY_FLAG_KINEMATIC)) != 0 else MPHYS_ERR_NOT_DYNAMIC


def wake_all(mut h: PhysicsHandle):
    """Wakes every body in one pass. Waking island by island is quadratic in the number of islands."""
    var flags = h.world.u32_col(h.world.off_flags)
    var timer = h.world.f32_col(h.world.off_sleep_timer)
    for i in range(h.world.high_water):
        flags[unsafe_offset=i] &= ~BODY_FLAG_SLEEPING
        timer[unsafe_offset=i] = 0.0
    h.world.stats.sleeping_count = 0
    h.world.arrays.thaw = True


@always_inline
def dynamic_slot(h: PhysicsHandle, body: UInt64, mut slot: Int) -> Int32:
    """Slot of a live dynamic body, or the error code."""
    if not physics_is_alive(h.world, body):
        return MPHYS_ERR_STALE_HANDLE
    slot = body_handle_index(body)
    return MPHYS_OK if h.world.f32_col(h.world.off_inv_mass)[unsafe_offset=slot] > 0.0 else MPHYS_ERR_NOT_DYNAMIC
