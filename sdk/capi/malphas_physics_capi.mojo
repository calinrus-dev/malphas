"""Freestanding C11 ABI facade for standalone `malphas_physics` (`libmalphas_physics.{so,dll,dylib}`).

Every export lives in this file. `scripts/build_sdk.py` checks them against `sdk/include/malphas_physics.h`.
"""
from std.math import sqrt
from std.memory import OpaquePointer
from std.ffi import external_call

from math import Quat, Vec3f
from physics import (
    BODY_DYNAMIC,
    BODY_FLAG_ALIVE,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_KINEMATIC,
    BODY_FLAG_SLEEPING,
    BODY_FLAG_TRIGGER,
    BODY_KINEMATIC,
    BODY_STATIC,
    INVALID_BODY,
    BodyDesc,
    CharacterConfig,
    CharacterState,
    PhysicsEvent,
    PhysicsJointBank,
    body_handle_index,
    body_handle_make,
    physics_apply_angular_impulse,
    physics_apply_impulse,
    physics_apply_impulse_at_point,
    physics_collect_events,
    physics_despawn_body,
    physics_get_angular_velocity,
    physics_get_orientation,
    physics_get_position,
    physics_get_velocity,
    physics_is_alive,
    physics_is_sleeping,
    physics_move_character,
    physics_overlap_sphere,
    physics_raycast,
    physics_set_angular_velocity,
    physics_set_orientation,
    physics_set_position,
    physics_set_trigger,
    physics_set_velocity,
    physics_spawn_body,
    physics_step,
    physics_sweep_capsule,
    physics_sweep_sphere,
    physics_wake_body,
)
from physics.types import _f32_finite
from malphas_physics_handle import (
    FloatsIn,
    FloatsOut,
    MAX_STEP,
    MIN_STEP,
    MPHYS_ERR_INVALID_ARGUMENT,
    MPHYS_ERR_STALE_HANDLE,
    MPHYS_OK,
    MphysBodyColumnsC,
    MphysBodyDescC,
    MphysBodyInfoC,
    MphysCapsuleSweepC,
    MphysCharMoveDescC,
    MphysCharMoveResultC,
    MphysHitC,
    MphysSoaViewC,
    MphysStatsC,
    PhysicsHandle,
    WorldArg,
    advance,
    dynamic_slot,
    finite3,
    init_handle,
    interpolated_pose,
    is_amount,
    is_position,
    is_share,
    load3,
    open_world,
    remember_pose,
    storage_bytes,
    store3,
    velocity_target,
    verify_physics_abi,
    wake_all,
)

comptime MPHYS_ABI_VERSION: UInt32 = 1

comptime BodiesOut = Optional[Pointer[UInt64, MutUntrackedOrigin]]
comptime HitOut = Optional[Pointer[MphysHitC, MutUntrackedOrigin]]


@export("mphys_abi_version")
def mphys_abi_version() abi("C") -> UInt32:
    verify_physics_abi()
    return MPHYS_ABI_VERSION


# =========================================================================
# World lifecycle and settings
# =========================================================================
@export("mphys_world_required_bytes")
def mphys_world_required_bytes(max_bodies: UInt32) abi("C") -> UInt64:
    # One extra alignment unit covers a caller buffer at any address.
    return storage_bytes(max_bodies) + 64


@export("mphys_world_create")
def mphys_world_create(max_bodies: UInt32, ext_buf: WorldArg, ext_bytes: UInt64) abi("C") -> WorldArg:
    if max_bodies > (UInt32(1) << 28):
        return None
    var req = storage_bytes(max_bodies)
    var base: Int
    var owned = 0
    if ext_buf:
        if ext_bytes < req + 64:
            return None
        base = (Int(ext_buf.value()) + 63) & ~63
    else:
        base = external_call["KGEN_CompilerRT_AlignedAlloc", Int](Int(64), Int((req + 63) & ~UInt64(63)))
        if base == 0:
            return None
        owned = base
    if not init_handle(base, max_bodies, owned):
        if owned != 0:
            external_call["KGEN_CompilerRT_AlignedFree", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=owned))
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=base)


@export("mphys_world_destroy")
def mphys_world_destroy(world: WorldArg) abi("C") -> None:
    if not world:
        return
    var owned = open_world(world)[].owned_buf
    if owned != 0:
        external_call["KGEN_CompilerRT_AlignedFree", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=owned))


@export("mphys_world_clear")
def mphys_world_clear(world: WorldArg) abi("C") -> Int32:
    """Despawns body by body, so slot generations advance and old handles stay stale."""
    if not world:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var flags = hp[].world.u32_col(hp[].world.off_flags)
    var gens = hp[].world.u32_col(hp[].world.off_gen)
    wake_all(hp[])
    for i in range(hp[].world.high_water - 1, -1, -1):
        if (flags[unsafe_offset=i] & BODY_FLAG_ALIVE) != 0:
            _ = physics_despawn_body(hp[].world, body_handle_make(UInt32(i), gens[unsafe_offset=i]))
    hp[].accumulator = 0.0
    hp[].alpha = 1.0
    return MPHYS_OK


@export("mphys_get_stats")
def mphys_get_stats(world: WorldArg, out_stats: Optional[Pointer[MphysStatsC, MutUntrackedOrigin]]) abi("C") -> Int32:
    if not world or not out_stats:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var flags = hp[].world.u32_col(hp[].world.off_flags)
    var awake: UInt32 = 0
    var sleeping: UInt32 = 0
    for i in range(hp[].world.high_water):
        var f = flags[unsafe_offset=i]
        if (f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)) == (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
            if (f & BODY_FLAG_SLEEPING) != 0:
                sleeping += 1
            else:
                awake += 1
    out_stats.value()[] = MphysStatsC(
        UInt32(hp[].world.body_count), awake, sleeping,
        UInt32(hp[].world.stats.broadphase_pairs), UInt32(hp[].world.stats.contact_count), 0, 0, 0,
    )
    return MPHYS_OK


@export("mphys_set_gravity")
def mphys_set_gravity(world: WorldArg, gravity3: FloatsIn) abi("C") -> Int32:
    if not world or not gravity3 or not finite3(load3(gravity3)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var g = load3(gravity3)
    hp[].world.gravity_x = g.x; hp[].world.gravity_y = g.y; hp[].world.gravity_z = g.z
    wake_all(hp[])
    return MPHYS_OK


@export("mphys_get_gravity")
def mphys_get_gravity(world: WorldArg, out_gravity3: FloatsOut) abi("C") -> Int32:
    if not world or not out_gravity3:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    store3(out_gravity3, Vec3f(hp[].world.gravity_x, hp[].world.gravity_y, hp[].world.gravity_z))
    return MPHYS_OK


@export("mphys_set_sleep_thresholds")
def mphys_set_sleep_thresholds(world: WorldArg, linear_speed: Float32, angular_speed: Float32, delay_seconds: Float32) abi("C") -> Int32:
    if not world or not (is_amount(linear_speed) and is_amount(angular_speed) and is_amount(delay_seconds)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    hp[].world.sleep_lin_vel2 = linear_speed * linear_speed
    hp[].world.sleep_ang_vel2 = angular_speed * angular_speed
    hp[].world.sleep_delay_sec = delay_seconds
    return MPHYS_OK


@export("mphys_get_sleep_thresholds")
def mphys_get_sleep_thresholds(world: WorldArg, out_linear_angular_delay3: FloatsOut) abi("C") -> Int32:
    if not world or not out_linear_angular_delay3:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    store3(
        out_linear_angular_delay3,
        Vec3f(sqrt(hp[].world.sleep_lin_vel2), sqrt(hp[].world.sleep_ang_vel2), hp[].world.sleep_delay_sec),
    )
    return MPHYS_OK


# =========================================================================
# Stepping
# =========================================================================
@export("mphys_step")
def mphys_step(world: WorldArg, dt_seconds: Float32) abi("C") -> Int32:
    if not world or not _f32_finite(dt_seconds) or dt_seconds <= Float32(0.0):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    physics_step(hp[].world, dt_seconds)
    hp[].direct_step = 1
    return MPHYS_OK


@export("mphys_set_fixed_step")
def mphys_set_fixed_step(world: WorldArg, fixed_dt: Float32, max_substeps: UInt32) abi("C") -> Int32:
    if not world or not (fixed_dt >= MIN_STEP and fixed_dt <= MAX_STEP) or max_substeps == 0 or max_substeps > 1000:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    hp[].fixed_dt = fixed_dt
    hp[].max_substeps = max_substeps
    hp[].accumulator = 0.0
    hp[].alpha = 1.0
    return MPHYS_OK


@export("mphys_get_fixed_step")
def mphys_get_fixed_step(
    world: WorldArg, out_fixed_dt: FloatsOut, out_max_substeps: Optional[Pointer[UInt32, MutUntrackedOrigin]]
) abi("C") -> Int32:
    if not world or not out_fixed_dt or not out_max_substeps:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    out_fixed_dt.value()[] = hp[].fixed_dt
    out_max_substeps.value()[] = hp[].max_substeps
    return MPHYS_OK


@export("mphys_advance")
def mphys_advance(world: WorldArg, frame_dt: Float32, out_alpha: FloatsOut) abi("C") -> Int32:
    if not world or not is_amount(frame_dt):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var steps = advance(hp[], frame_dt)
    if out_alpha:
        out_alpha.value()[] = hp[].alpha
    return steps


@export("mphys_events")
def mphys_events(
    world: WorldArg, out_events: Optional[Pointer[PhysicsEvent, MutUntrackedOrigin]], max_events: UInt32
) abi("C") -> Int32:
    if not world or not out_events:
        return MPHYS_ERR_INVALID_ARGUMENT
    # A bank without joints, whose events are the buffer of the caller
    var bank = PhysicsJointBank(0, 0, 0, 0, Int(out_events.value()), 0, Int(min(max_events, UInt32(1) << 28)), 0)
    return Int32(physics_collect_events(open_world(world)[].world, bank))


# =========================================================================
# Bodies
# =========================================================================
@export("mphys_spawn_body")
def mphys_spawn_body(world: WorldArg, desc: Optional[Pointer[MphysBodyDescC, ImmAnyOrigin]]) abi("C") -> UInt64:
    if not world or not desc:
        return INVALID_BODY
    var hp = open_world(world)
    var d = desc.value()[]
    var bd = BodyDesc(
        d.motion_type, d.shape_kind, Vec3f(d.px, d.py, d.pz), Vec3f(d.vx, d.vy, d.vz), Vec3f(d.hx, d.hy, d.hz),
        d.mass, d.restitution, d.friction, Float32(0.05), Float32(0.08), d.user_entity_id,
    )
    var body = physics_spawn_body(hp[].world, bd)
    if body != INVALID_BODY:
        remember_pose(hp[], body_handle_index(body))
    return body


@export("mphys_despawn_body")
def mphys_despawn_body(world: WorldArg, handle: UInt64) abi("C") -> Int32:
    if not world:
        return MPHYS_ERR_INVALID_ARGUMENT
    return MPHYS_OK if physics_despawn_body(open_world(world)[].world, handle) else MPHYS_ERR_STALE_HANDLE


@export("mphys_is_alive")
def mphys_is_alive(world: WorldArg, handle: UInt64) abi("C") -> Int32:
    if not world:
        return 0
    return 1 if physics_is_alive(open_world(world)[].world, handle) else 0


@export("mphys_get_body_info")
def mphys_get_body_info(
    world: WorldArg, handle: UInt64, out_info: Optional[Pointer[MphysBodyInfoC, MutUntrackedOrigin]]
) abi("C") -> Int32:
    if not world or not out_info:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    var i = body_handle_index(handle)
    var flags = hp[].world.u32_col(hp[].world.off_flags)[unsafe_offset=i]
    var inv_mass = hp[].world.f32_col(hp[].world.off_inv_mass)[unsafe_offset=i]
    var motion = BODY_STATIC
    if (flags & BODY_FLAG_DYNAMIC) != 0:
        motion = BODY_DYNAMIC
    elif (flags & BODY_FLAG_KINEMATIC) != 0:
        motion = BODY_KINEMATIC
    out_info.value()[] = MphysBodyInfoC(
        hp[].world.u64_col(hp[].world.off_entity)[unsafe_offset=i],
        motion,
        hp[].world.u32_col(hp[].world.off_shape)[unsafe_offset=i],
        flags & (BODY_FLAG_SLEEPING | BODY_FLAG_TRIGGER),
        hp[].world.f32_col(hp[].world.off_hx)[unsafe_offset=i],
        hp[].world.f32_col(hp[].world.off_hy)[unsafe_offset=i],
        hp[].world.f32_col(hp[].world.off_hz)[unsafe_offset=i],
        Float32(1.0) / inv_mass if inv_mass > 0.0 else Float32(0.0),
        hp[].world.f32_col(hp[].world.off_restitution)[unsafe_offset=i],
        hp[].world.f32_col(hp[].world.off_friction)[unsafe_offset=i],
        hp[].world.f32_col(hp[].world.off_lin_damp)[unsafe_offset=i],
        hp[].world.f32_col(hp[].world.off_ang_damp)[unsafe_offset=i],
        0,
    )
    return MPHYS_OK


@export("mphys_get_pos")
def mphys_get_pos(world: WorldArg, handle: UInt64, out_pos3: FloatsOut) abi("C") -> Int32:
    if not world or not out_pos3:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    store3(out_pos3, physics_get_position(hp[].world, handle))
    return MPHYS_OK


@export("mphys_set_pos")
def mphys_set_pos(world: WorldArg, handle: UInt64, pos3: FloatsIn) abi("C") -> Int32:
    if not world or not pos3 or not is_position(load3(pos3)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    physics_set_position(hp[].world, handle, load3(pos3))
    remember_pose(hp[], body_handle_index(handle))
    return MPHYS_OK


@export("mphys_set_pose")
def mphys_set_pose(world: WorldArg, handle: UInt64, pos3: FloatsIn, rot4: FloatsIn) abi("C") -> Int32:
    if not world or not pos3 or not rot4 or not is_position(load3(pos3)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var r = rot4.value()
    var x = r[unsafe_offset=0]; var y = r[unsafe_offset=1]; var z = r[unsafe_offset=2]; var w = r[unsafe_offset=3]
    var n2 = x * x + y * y + z * z + w * w
    if not (_f32_finite(n2) and n2 > Float32(1e-12)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    # Orientation first: set_position refreshes the bounds for the final pose.
    physics_set_orientation(hp[].world, handle, Quat(x, y, z, w))
    physics_set_position(hp[].world, handle, load3(pos3))
    remember_pose(hp[], body_handle_index(handle))
    return MPHYS_OK


def _store_quat(dst: FloatsOut, q: Quat):
    var p = dst.value()
    p[unsafe_offset=0] = q.x; p[unsafe_offset=1] = q.y; p[unsafe_offset=2] = q.z; p[unsafe_offset=3] = q.w


@export("mphys_get_pose")
def mphys_get_pose(world: WorldArg, handle: UInt64, out_pos3: FloatsOut, out_rot4: FloatsOut) abi("C") -> Int32:
    if not world or not out_pos3 or not out_rot4:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    store3(out_pos3, physics_get_position(hp[].world, handle))
    _store_quat(out_rot4, physics_get_orientation(hp[].world, handle))
    return MPHYS_OK


@export("mphys_get_interpolated_pose")
def mphys_get_interpolated_pose(world: WorldArg, handle: UInt64, out_pos3: FloatsOut, out_rot4: FloatsOut) abi("C") -> Int32:
    if not world or not out_pos3 or not out_rot4:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    var pos = Vec3f(0.0, 0.0, 0.0)
    var rot = Quat.identity()
    interpolated_pose(hp[], body_handle_index(handle), pos, rot)
    store3(out_pos3, pos)
    _store_quat(out_rot4, rot)
    return MPHYS_OK


@export("mphys_set_vel")
def mphys_set_vel(world: WorldArg, handle: UInt64, vel3: FloatsIn) abi("C") -> Int32:
    if not world or not vel3:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var rc = velocity_target(hp[], handle)
    if rc == MPHYS_ERR_STALE_HANDLE:
        return rc
    if not finite3(load3(vel3)):
        return MPHYS_ERR_INVALID_ARGUMENT
    if rc == MPHYS_OK:
        physics_set_velocity(hp[].world, handle, load3(vel3))
    return rc


@export("mphys_get_vel")
def mphys_get_vel(world: WorldArg, handle: UInt64, out_vel3: FloatsOut) abi("C") -> Int32:
    if not world or not out_vel3:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    store3(out_vel3, physics_get_velocity(hp[].world, handle))
    return MPHYS_OK


@export("mphys_set_ang_vel")
def mphys_set_ang_vel(world: WorldArg, handle: UInt64, ang_vel3: FloatsIn) abi("C") -> Int32:
    if not world or not ang_vel3 or not finite3(load3(ang_vel3)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var rc = velocity_target(hp[], handle)
    if rc == MPHYS_OK:
        physics_set_angular_velocity(hp[].world, handle, load3(ang_vel3))
    return rc


@export("mphys_get_ang_vel")
def mphys_get_ang_vel(world: WorldArg, handle: UInt64, out_ang_vel3: FloatsOut) abi("C") -> Int32:
    if not world or not out_ang_vel3:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    store3(out_ang_vel3, physics_get_angular_velocity(hp[].world, handle))
    return MPHYS_OK


@export("mphys_apply_impulse")
def mphys_apply_impulse(world: WorldArg, handle: UInt64, impulse3: FloatsIn) abi("C") -> Int32:
    if not world or not impulse3 or not finite3(load3(impulse3)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var slot = 0
    var rc = dynamic_slot(hp[], handle, slot)
    if rc == MPHYS_OK:
        physics_apply_impulse(hp[].world, handle, load3(impulse3))
    return rc


@export("mphys_apply_impulse_at_point")
def mphys_apply_impulse_at_point(world: WorldArg, handle: UInt64, impulse3: FloatsIn, point3: FloatsIn) abi("C") -> Int32:
    if not world or not impulse3 or not point3 or not (finite3(load3(impulse3)) and finite3(load3(point3))):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var slot = 0
    var rc = dynamic_slot(hp[], handle, slot)
    if rc == MPHYS_OK:
        physics_apply_impulse_at_point(hp[].world, handle, load3(impulse3), load3(point3))
    return rc


@export("mphys_apply_angular_impulse")
def mphys_apply_angular_impulse(world: WorldArg, handle: UInt64, impulse3: FloatsIn) abi("C") -> Int32:
    if not world or not impulse3 or not finite3(load3(impulse3)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var slot = 0
    var rc = dynamic_slot(hp[], handle, slot)
    if rc == MPHYS_OK:
        physics_apply_angular_impulse(hp[].world, handle, load3(impulse3))
    return rc


@export("mphys_set_damping")
def mphys_set_damping(world: WorldArg, handle: UInt64, linear: Float32, angular: Float32) abi("C") -> Int32:
    if not world or not (is_amount(linear) and is_amount(angular)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    var i = body_handle_index(handle)
    hp[].world.f32_col(hp[].world.off_lin_damp)[unsafe_offset=i] = linear
    hp[].world.f32_col(hp[].world.off_ang_damp)[unsafe_offset=i] = angular
    return MPHYS_OK


@export("mphys_set_material")
def mphys_set_material(world: WorldArg, handle: UInt64, restitution: Float32, friction: Float32) abi("C") -> Int32:
    if not world or not (is_share(restitution) and is_amount(friction)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    var i = body_handle_index(handle)
    var restitutions = hp[].world.f32_col(hp[].world.off_restitution)
    var frictions = hp[].world.f32_col(hp[].world.off_friction)
    if restitutions[unsafe_offset=i] != restitution or frictions[unsafe_offset=i] != friction:
        restitutions[unsafe_offset=i] = restitution
        frictions[unsafe_offset=i] = friction
        wake_all(hp[])  # Whatever rests on this body can start to slide.
    return MPHYS_OK


@export("mphys_set_trigger")
def mphys_set_trigger(world: WorldArg, handle: UInt64, is_trigger: UInt32) abi("C") -> Int32:
    if not world:
        return MPHYS_ERR_INVALID_ARGUMENT
    return MPHYS_OK if physics_set_trigger(open_world(world)[].world, handle, is_trigger != 0) else MPHYS_ERR_STALE_HANDLE


@export("mphys_wake_body")
def mphys_wake_body(world: WorldArg, handle: UInt64) abi("C") -> Int32:
    if not world:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var slot = 0
    var rc = dynamic_slot(hp[], handle, slot)
    if rc == MPHYS_OK:
        physics_wake_body(hp[].world, handle)
    return rc


@export("mphys_is_sleeping")
def mphys_is_sleeping(world: WorldArg, handle: UInt64) abi("C") -> Int32:
    if not world:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not physics_is_alive(hp[].world, handle):
        return MPHYS_ERR_STALE_HANDLE
    return 1 if physics_is_sleeping(hp[].world, handle) else 0


# =========================================================================
# Queries
# =========================================================================
def _ray_args_valid(origin: Vec3f, direction: Vec3f, max_dist: Float32) -> Bool:
    var len_sq = direction.length_sq()
    return finite3(origin) and finite3(direction) and _f32_finite(len_sq) and len_sq > Float32(1e-12) and is_amount(max_dist) and max_dist > 0.0


@export("mphys_raycast")
def mphys_raycast(world: WorldArg, origin3: FloatsIn, dir3: FloatsIn, max_dist: Float32, out_hit: HitOut) abi("C") -> Int32:
    if not world or not origin3 or not dir3 or not out_hit or not _ray_args_valid(load3(origin3), load3(dir3), max_dist):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hit = physics_raycast(open_world(world)[].world, load3(origin3), load3(dir3), max_dist)
    out_hit.value()[] = MphysHitC(
        hit.body_handle, hit.distance,
        hit.point.x, hit.point.y, hit.point.z,
        hit.normal.x, hit.normal.y, hit.normal.z,
        UInt32(1) if hit.hit != 0 else UInt32(0),
    )
    return 1 if hit.hit != 0 else 0


@export("mphys_sweep_sphere")
def mphys_sweep_sphere(world: WorldArg, start3: FloatsIn, end3: FloatsIn, radius: Float32, out_hit: HitOut) abi("C") -> Int32:
    if (
        not world or not start3 or not end3 or not out_hit
        or not (finite3(load3(start3)) and finite3(load3(end3)) and is_amount(radius))
    ):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hit = physics_sweep_sphere(open_world(world)[].world, load3(start3), load3(end3), radius)
    out_hit.value()[] = MphysHitC(
        hit.body, hit.toi,
        hit.point.x, hit.point.y, hit.point.z,
        hit.normal.x, hit.normal.y, hit.normal.z,
        hit.hit,
    )
    return 1 if hit.hit != 0 else 0


@export("mphys_sweep_capsule")
def mphys_sweep_capsule(
    world: WorldArg, sweep: Optional[Pointer[MphysCapsuleSweepC, ImmAnyOrigin]], out_hit: HitOut
) abi("C") -> Int32:
    if not world or not sweep or not out_hit:
        return MPHYS_ERR_INVALID_ARGUMENT
    var s = sweep.value()[]
    var start = Vec3f(s.sx, s.sy, s.sz)
    var end = Vec3f(s.ex, s.ey, s.ez)
    if not (finite3(start) and finite3(end) and is_amount(s.radius) and is_amount(s.half_height)):
        return MPHYS_ERR_INVALID_ARGUMENT
    var hit = physics_sweep_capsule(open_world(world)[].world, start, end, s.radius, s.half_height, s.ignore_body)
    out_hit.value()[] = MphysHitC(
        hit.body, hit.toi,
        hit.point.x, hit.point.y, hit.point.z,
        hit.normal.x, hit.normal.y, hit.normal.z,
        hit.hit,
    )
    return 1 if hit.hit != 0 else 0


@export("mphys_overlap_sphere")
def mphys_overlap_sphere(
    world: WorldArg, center3: FloatsIn, radius: Float32, out_bodies: BodiesOut, max_bodies: UInt32
) abi("C") -> Int32:
    if not world or not center3 or not out_bodies or not (finite3(load3(center3)) and is_amount(radius)):
        return MPHYS_ERR_INVALID_ARGUMENT
    return Int32(
        physics_overlap_sphere(
            open_world(world)[].world, load3(center3), radius, out_bodies.value(), Int(min(max_bodies, UInt32(1) << 28))
        )
    )


def _move_character(
    world: WorldArg,
    desc: Optional[Pointer[MphysCharMoveDescC, ImmAnyOrigin]],
    ignore_body: UInt64,
    out_res: Optional[Pointer[MphysCharMoveResultC, MutUntrackedOrigin]],
) -> Int32:
    if not world or not desc or not out_res:
        return MPHYS_ERR_INVALID_ARGUMENT
    var d = desc.value()[]
    var pos_in = Vec3f(d.px, d.py, d.pz)
    var move_in = Vec3f(d.mx, d.my, d.mz)
    if not (
        finite3(pos_in) and finite3(move_in) and is_amount(d.radius) and is_amount(d.half_height)
        and _f32_finite(d.step_height) and _f32_finite(d.max_slope_cos) and _f32_finite(d.skin_width)
    ):
        return MPHYS_ERR_INVALID_ARGUMENT
    var cfg = CharacterConfig(d.radius, d.half_height, d.step_height, d.max_slope_cos, d.skin_width)
    var st = CharacterState(pos_in, Vec3f(0.0, 0.0, 0.0), d.grounded_in, Vec3f(0.0, 1.0, 0.0), INVALID_BODY)
    physics_move_character(open_world(world)[].world, cfg, st, move_in, ignore_body)
    out_res.value()[] = MphysCharMoveResultC(
        st.position.x, st.position.y, st.position.z,
        st.ground_normal.x, st.ground_normal.y, st.ground_normal.z,
        st.ground_body, st.grounded, 0,
    )
    return MPHYS_OK


@export("mphys_move_character")
def mphys_move_character(
    world: WorldArg,
    desc: Optional[Pointer[MphysCharMoveDescC, ImmAnyOrigin]],
    out_res: Optional[Pointer[MphysCharMoveResultC, MutUntrackedOrigin]],
) abi("C") -> Int32:
    return _move_character(world, desc, INVALID_BODY, out_res)


@export("mphys_move_character_ignoring")
def mphys_move_character_ignoring(
    world: WorldArg,
    desc: Optional[Pointer[MphysCharMoveDescC, ImmAnyOrigin]],
    ignore_body: UInt64,
    out_res: Optional[Pointer[MphysCharMoveResultC, MutUntrackedOrigin]],
) abi("C") -> Int32:
    return _move_character(world, desc, ignore_body, out_res)


# =========================================================================
# Bulk access
# =========================================================================
@always_inline
def _column(hp: Pointer[PhysicsHandle, MutUntrackedOrigin], offset: Int) -> UInt64:
    return UInt64(hp[].world.storage_ptr) + UInt64(offset)


@export("mphys_soa_view")
def mphys_soa_view(world: WorldArg, out_view: Optional[Pointer[MphysSoaViewC, MutUntrackedOrigin]]) abi("C") -> Int32:
    if not world or not out_view:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    out_view.value()[] = MphysSoaViewC(
        _column(hp, hp[].world.off_px), _column(hp, hp[].world.off_py), _column(hp, hp[].world.off_pz),
        _column(hp, hp[].world.off_vx), _column(hp, hp[].world.off_vy), _column(hp, hp[].world.off_vz),
        UInt32(hp[].world.high_water), UInt32(hp[].world.body_count),
    )
    return MPHYS_OK


@export("mphys_body_columns")
def mphys_body_columns(world: WorldArg, out_columns: Optional[Pointer[MphysBodyColumnsC, MutUntrackedOrigin]]) abi("C") -> Int32:
    if not world or not out_columns:
        return MPHYS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    out_columns.value()[] = MphysBodyColumnsC(
        _column(hp, hp[].world.off_px), _column(hp, hp[].world.off_py), _column(hp, hp[].world.off_pz),
        _column(hp, hp[].world.off_qx), _column(hp, hp[].world.off_qy), _column(hp, hp[].world.off_qz),
        _column(hp, hp[].world.off_qw),
        _column(hp, hp[].world.off_vx), _column(hp, hp[].world.off_vy), _column(hp, hp[].world.off_vz),
        _column(hp, hp[].world.off_wx), _column(hp, hp[].world.off_wy), _column(hp, hp[].world.off_wz),
        _column(hp, hp[].world.off_entity), _column(hp, hp[].world.off_gen), _column(hp, hp[].world.off_flags),
        UInt32(hp[].world.high_water), UInt32(hp[].world.body_count),
    )
    return MPHYS_OK
