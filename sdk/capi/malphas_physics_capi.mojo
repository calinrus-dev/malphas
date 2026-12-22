"""Freestanding C11 ABI facade for standalone `malphas_physics` (`libmalphas_physics.{so,dll,dylib}`)."""
from std.memory import OpaquePointer

from std.ffi import external_call
from std.sys import size_of
from math import Vec3f
from physics.types import _f32_finite, _vec3_finite
from physics import (
    INVALID_BODY,
    BodyDesc,
    CharacterConfig,
    CharacterState,
    PhysicsWorld,
    physics_despawn_body,
    physics_get_position,
    physics_is_alive,
    physics_move_character,
    physics_raycast,
    physics_set_velocity,
    physics_spawn_body,
    physics_step,
    physics_sweep_sphere,
    physics_world_init_in_buffer,
    physics_world_required_bytes,
)

comptime MPHYS_ABI_VERSION: UInt32 = 1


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
struct MphysHitC(TrivialRegisterPassable):
    var body_handle: UInt64
    var distance_or_toi: Float32
    var px: Float32; var py: Float32; var pz: Float32
    var nx: Float32; var ny: Float32; var nz: Float32
    var hit: UInt32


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


struct _MphysHandle(Copyable, Movable):
    var world: PhysicsWorld
    var owned_buf: Int

    def __init__(out self, var w: PhysicsWorld, owned: Int):
        self.world = w^
        self.owned_buf = owned


# Reserve one extra alignment unit for arbitrary external addresses and aligned_alloc sizes.
comptime _HANDLE_BYTES: Int = (size_of[_MphysHandle]() + 63) & ~63
comptime _EXTERNAL_PREFIX: UInt64 = UInt64(_HANDLE_BYTES + 64)


def _aligned_alloc(sz: UInt64) -> Int:
    var aligned_sz = (sz + 63) & ~UInt64(63)
    if aligned_sz == 0:
        aligned_sz = 64
    var p = external_call["KGEN_CompilerRT_AlignedAlloc", Int](Int(64), Int(aligned_sz))
    if p != 0:
        var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
        for i in range(Int(aligned_sz)):
            dst[unsafe_offset=i] = 0
    return p


@export("mphys_abi_version")
def mphys_abi_version() abi("C") -> UInt32:
    comptime assert size_of[MphysBodyDescC]() == 72
    comptime assert size_of[MphysHitC]() == 40
    comptime assert size_of[MphysCharMoveDescC]() == 48
    comptime assert size_of[MphysCharMoveResultC]() == 40
    comptime assert size_of[MphysSoaViewC]() == 56
    return MPHYS_ABI_VERSION


@export("mphys_world_required_bytes")
def mphys_world_required_bytes(max_bodies: UInt32) abi("C") -> UInt64:
    return physics_world_required_bytes(max(Int(max_bodies), 16)) + _EXTERNAL_PREFIX


@export("mphys_world_create")
def mphys_world_create(
    max_bodies: UInt32,
    ext_buf: Optional[OpaquePointer[MutUntrackedOrigin]],
    ext_bytes: UInt64,
) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var cap = max(Int(max_bodies), 16)
    var req = physics_world_required_bytes(cap)
    var hmem: Int
    var owned = 0
    if ext_buf:
        if ext_bytes < _EXTERNAL_PREFIX or req > ext_bytes - _EXTERNAL_PREFIX:
            return None
        hmem = (Int(ext_buf.value()) + 63) & ~63
    else:
        hmem = _aligned_alloc(req + UInt64(_HANDLE_BYTES))
        if hmem == 0:
            return None
        owned = hmem

    var w = PhysicsWorld.empty()
    if physics_world_init_in_buffer(w, hmem + _HANDLE_BYTES, req, cap) != 0:
        if owned != 0:
            external_call["KGEN_CompilerRT_AlignedFree", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=owned))
        return None

    var hp = Pointer[_MphysHandle, MutUntrackedOrigin](unsafe_from_address=hmem)
    hp[] = _MphysHandle(w^, owned)
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=hmem)


@export("mphys_world_destroy")
def mphys_world_destroy(world: Optional[OpaquePointer[MutUntrackedOrigin]]) abi("C") -> None:
    if not world:
        return
    var hp = Pointer[_MphysHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    var owned = hp[].owned_buf
    if owned != 0:
        external_call["KGEN_CompilerRT_AlignedFree", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=owned))


@export("mphys_spawn_body")
def mphys_spawn_body(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    desc: Optional[Pointer[MphysBodyDescC, ImmAnyOrigin]],
) abi("C") -> UInt64:
    if not world or not desc:
        return INVALID_BODY
    var hp = Pointer[_MphysHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    var d = desc.value()[]
    var bd = BodyDesc(
        d.motion_type,
        d.shape_kind,
        Vec3f(d.px, d.py, d.pz),
        Vec3f(d.vx, d.vy, d.vz),
        Vec3f(d.hx, d.hy, d.hz),
        d.mass,
        d.restitution,
        d.friction,
        Float32(0.05),
        Float32(0.08),
        d.user_entity_id,
    )
    return physics_spawn_body(hp[].world, bd)


@export("mphys_despawn_body")
def mphys_despawn_body(world: Optional[OpaquePointer[MutUntrackedOrigin]], handle: UInt64) abi("C") -> Int32:
    if not world:
        return -1
    var hp = Pointer[_MphysHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    return 0 if physics_despawn_body(hp[].world, handle) else -1


@export("mphys_step")
def mphys_step(world: Optional[OpaquePointer[MutUntrackedOrigin]], dt_seconds: Float32) abi("C") -> Int32:
    if not world or not _f32_finite(dt_seconds) or dt_seconds <= Float32(0.0):
        return -1
    var hp = Pointer[_MphysHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    physics_step(hp[].world, dt_seconds)
    return 0


@export("mphys_get_pos")
def mphys_get_pos(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    handle: UInt64,
    out_pos3: Optional[Pointer[Float32, MutUntrackedOrigin]],
) abi("C") -> Int32:
    if not world or not out_pos3:
        return -1
    var hp = Pointer[_MphysHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    if not physics_is_alive(hp[].world, handle):
        return -2
    var p = physics_get_position(hp[].world, handle)
    var dst = out_pos3.value()
    dst[unsafe_offset=0] = p.x; dst[unsafe_offset=1] = p.y; dst[unsafe_offset=2] = p.z
    return 0


@export("mphys_set_vel")
def mphys_set_vel(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    handle: UInt64,
    vel3: Optional[Pointer[Float32, ImmAnyOrigin]],
) abi("C") -> Int32:
    if not world or not vel3:
        return -1
    var hp = Pointer[_MphysHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    if not physics_is_alive(hp[].world, handle):
        return -2
    var v = vel3.value()
    var vv = Vec3f(v[unsafe_offset=0], v[unsafe_offset=1], v[unsafe_offset=2])
    if not _vec3_finite(vv):
        return -1
    physics_set_velocity(hp[].world, handle, vv)
    return 0


@export("mphys_raycast")
def mphys_raycast(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    origin3: Optional[Pointer[Float32, ImmAnyOrigin]],
    dir3: Optional[Pointer[Float32, ImmAnyOrigin]],
    max_dist: Float32,
    out_hit: Optional[Pointer[MphysHitC, MutUntrackedOrigin]],
) abi("C") -> Int32:
    if not world or not origin3 or not dir3 or not out_hit:
        return -1
    var hp = Pointer[_MphysHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    var o = origin3.value(); var d = dir3.value()
    var hit = physics_raycast(
        hp[].world,
        Vec3f(o[unsafe_offset=0], o[unsafe_offset=1], o[unsafe_offset=2]),
        Vec3f(d[unsafe_offset=0], d[unsafe_offset=1], d[unsafe_offset=2]),
        max_dist,
    )
    out_hit.value()[] = MphysHitC(
        hit.body_handle, hit.distance,
        hit.point.x, hit.point.y, hit.point.z,
        hit.normal.x, hit.normal.y, hit.normal.z,
        UInt32(1) if hit.hit != 0 else UInt32(0),
    )
    return 1 if hit.hit != 0 else 0


@export("mphys_sweep_sphere")
def mphys_sweep_sphere(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    start3: Optional[Pointer[Float32, ImmAnyOrigin]],
    end3: Optional[Pointer[Float32, ImmAnyOrigin]],
    radius: Float32,
    out_hit: Optional[Pointer[MphysHitC, MutUntrackedOrigin]],
) abi("C") -> Int32:
    if not world or not start3 or not end3 or not out_hit:
        return -1
    var hp = Pointer[_MphysHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    var s = start3.value(); var e = end3.value()
    var hit = physics_sweep_sphere(
        hp[].world,
        Vec3f(s[unsafe_offset=0], s[unsafe_offset=1], s[unsafe_offset=2]),
        Vec3f(e[unsafe_offset=0], e[unsafe_offset=1], e[unsafe_offset=2]),
        radius,
    )
    out_hit.value()[] = MphysHitC(
        hit.body, hit.toi,
        hit.point.x, hit.point.y, hit.point.z,
        hit.normal.x, hit.normal.y, hit.normal.z,
        hit.hit,
    )
    return 1 if hit.hit != 0 else 0


@export("mphys_move_character")
def mphys_move_character(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    desc: Optional[Pointer[MphysCharMoveDescC, ImmAnyOrigin]],
    out_res: Optional[Pointer[MphysCharMoveResultC, MutUntrackedOrigin]],
) abi("C") -> Int32:
    if not world or not desc or not out_res:
        return -1
    var hp = Pointer[_MphysHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    var d = desc.value()[]
    var pos_in = Vec3f(d.px, d.py, d.pz)
    var move_in = Vec3f(d.mx, d.my, d.mz)
    if (
        not (_vec3_finite(pos_in) and _vec3_finite(move_in))
        or not (
            _f32_finite(d.radius)
            and _f32_finite(d.half_height)
            and _f32_finite(d.step_height)
            and _f32_finite(d.max_slope_cos)
            and _f32_finite(d.skin_width)
        )
        or d.radius < Float32(0.0)
        or d.half_height < Float32(0.0)
    ):
        return -1
    var cfg = CharacterConfig(d.radius, d.half_height, d.step_height, d.max_slope_cos, d.skin_width)
    var st = CharacterState(pos_in, Vec3f(0.0, 0.0, 0.0), d.grounded_in, Vec3f(0.0, 1.0, 0.0), INVALID_BODY)
    physics_move_character(hp[].world, cfg, st, move_in)
    out_res.value()[] = MphysCharMoveResultC(
        st.position.x, st.position.y, st.position.z,
        st.ground_normal.x, st.ground_normal.y, st.ground_normal.z,
        st.ground_body, st.grounded, 0,
    )
    return 0


@export("mphys_soa_view")
def mphys_soa_view(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    out_view: Optional[Pointer[MphysSoaViewC, MutUntrackedOrigin]],
) abi("C") -> Int32:
    if not world or not out_view:
        return -1
    var hp = Pointer[_MphysHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    var base = UInt64(hp[].world.storage_ptr)
    out_view.value()[] = MphysSoaViewC(
        base + UInt64(hp[].world.off_px),
        base + UInt64(hp[].world.off_py),
        base + UInt64(hp[].world.off_pz),
        base + UInt64(hp[].world.off_vx),
        base + UInt64(hp[].world.off_vy),
        base + UInt64(hp[].world.off_vz),
        UInt32(hp[].world.high_water),
        UInt32(hp[].world.body_count),
    )
    return 0
