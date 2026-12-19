"""Freestanding C11 ABI facade for standalone `malphas_ecs` (`libmalphas_ecs.{so,dll,dylib}`)."""
from std.memory import OpaquePointer

from std.ffi import external_call
from std.sys import size_of
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import (
    COL_LOCAL_X,
    COL_LOCAL_Y,
    COL_LOCAL_Z,
    COL_VEL_X,
    COL_VEL_Y,
    COL_VEL_Z,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    slab_col_entity_ids,
    slab_col_f32,
    slab_has_col,
    slab_header,
)
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import (
    EcsWorld,
    ecs_despawn,
    ecs_get_pos_checked,
    ecs_is_alive,
    ecs_set_local_pos,
    ecs_spawn_archetype,
    ecs_world_destroy,
    ecs_world_init,
)
from ecs.world_snapshot import ecs_world_snapshot_load, ecs_world_snapshot_save

comptime MECS_ABI_VERSION: UInt32 = 1


@fieldwise_init
struct MecsSlabViewC(TrivialRegisterPassable):
    """64-byte C11 ABI mirror of `MecsSlabView` in `sdk/include/malphas_ecs.h`."""
    var entity_ids: UInt64
    var local_x: UInt64
    var local_y: UInt64
    var local_z: UInt64
    var vel_x: UInt64
    var vel_y: UInt64
    var vel_z: UInt64
    var count: UInt32
    var arch_index: UInt32
    var slab_index: UInt32
    var reserved: UInt32


struct _MecsHandle(Copyable, Movable):
    var world: EcsWorld
    var alloc_fn: AllocPagesFn
    var free_fn: FreePagesFn

    def __init__(out self, var w: EcsWorld, af: AllocPagesFn, ff: FreePagesFn):
        self.world = w^
        self.alloc_fn = af
        self.free_fn = ff


def _default_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var al = max(align_bytes, UInt32(64))
    var sz = (size_bytes + UInt64(al - 1)) & ~UInt64(al - 1)
    if sz == 0:
        sz = UInt64(al)
    var p = external_call["KGEN_CompilerRT_AlignedAlloc", Int](Int(al), Int(sz))
    if p == 0:
        return None
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
    for i in range(Int(sz)):
        dst[unsafe_offset=i] = 0
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _default_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C") -> None:
    _ = size_bytes
    external_call["KGEN_CompilerRT_AlignedFree", NoneType](ptr)


@export("mecs_abi_version")
def mecs_abi_version() abi("C") -> UInt32:
    comptime assert size_of[MecsSlabViewC]() == 72
    return MECS_ABI_VERSION


@export("mecs_world_create")
def mecs_world_create(
    max_entities: UInt32,
    alloc_fn_addr: UInt64,
    free_fn_addr: UInt64,
) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var a_tmp = alloc_fn_addr
    var f_tmp = free_fn_addr
    var af = Pointer(to=a_tmp).unsafe_bitcast[AllocPagesFn]()[] if alloc_fn_addr != 0 else _default_alloc
    var ff = Pointer(to=f_tmp).unsafe_bitcast[FreePagesFn]()[] if free_fn_addr != 0 else _default_free
    var cap = max(Int(max_entities), 64)
    var mem = af(UInt64(size_of[_MecsHandle]()), 64)
    if not mem:
        return None
    var w = EcsWorld.empty()
    if ecs_world_init(w, af, 1, cap, ff) != 0:
        ff(mem.value(), UInt64(size_of[_MecsHandle]()))
        return None
    var hp = Pointer[_MecsHandle, MutUntrackedOrigin](unsafe_from_address=Int(mem.value()))
    hp[] = _MecsHandle(w^, af, ff)
    return mem


@export("mecs_world_destroy")
def mecs_world_destroy(world: Optional[OpaquePointer[MutUntrackedOrigin]]) abi("C") -> None:
    if not world:
        return
    var hp = Pointer[_MecsHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    var ff = hp[].free_fn
    ecs_world_destroy(hp[].world, ff)
    ff(world.value(), UInt64(size_of[_MecsHandle]()))


@export("mecs_spawn")
def mecs_spawn(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    comp_mask: UInt64,
    pos3: Optional[Pointer[Float32, ImmAnyOrigin]],
    vel3: Optional[Pointer[Float32, ImmAnyOrigin]],
) abi("C") -> UInt64:
    if not world:
        return INVALID_ENTITY
    var hp = Pointer[_MecsHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    var mask = comp_mask | COMP_TRANSFORM
    var px: Float32 = 0.0; var py: Float32 = 0.0; var pz: Float32 = 0.0
    var vx: Float32 = 0.0; var vy: Float32 = 0.0; var vz: Float32 = 0.0
    if pos3:
        var p = pos3.value()
        px = p[unsafe_offset=0]; py = p[unsafe_offset=1]; pz = p[unsafe_offset=2]
    if vel3:
        var v = vel3.value()
        vx = v[unsafe_offset=0]; vy = v[unsafe_offset=1]; vz = v[unsafe_offset=2]
        mask |= COMP_VELOCITY
    return ecs_spawn_archetype(hp[].world, hp[].alloc_fn, hp[].free_fn, mask, 0, 0, px, py, pz, vx, vy, vz)


@export("mecs_spawn_batch")
def mecs_spawn_batch(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    comp_mask: UInt64,
    count: UInt32,
    out_ids: Optional[Pointer[UInt64, MutUntrackedOrigin]],
) abi("C") -> UInt32:
    if not world or count == 0:
        return 0
    var hp = Pointer[_MecsHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    var mask = comp_mask | COMP_TRANSFORM
    var spawned: UInt32 = 0
    for i in range(Int(count)):
        var eid = ecs_spawn_archetype(hp[].world, hp[].alloc_fn, hp[].free_fn, mask, 0, 0, 0.0, 0.0, 0.0)
        if eid == INVALID_ENTITY:
            break
        if out_ids:
            out_ids.value()[unsafe_offset=i] = eid
        spawned += 1
    return spawned


@export("mecs_despawn")
def mecs_despawn(world: Optional[OpaquePointer[MutUntrackedOrigin]], entity_id: UInt64) abi("C") -> Int32:
    if not world:
        return -1
    var hp = Pointer[_MecsHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    return 0 if ecs_despawn(hp[].world, entity_id) else -1


@export("mecs_is_alive")
def mecs_is_alive(world: Optional[OpaquePointer[MutUntrackedOrigin]], entity_id: UInt64) abi("C") -> Int32:
    if not world:
        return 0
    var hp = Pointer[_MecsHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    return 1 if ecs_is_alive(hp[].world, entity_id) else 0


@export("mecs_entity_count")
def mecs_entity_count(world: Optional[OpaquePointer[MutUntrackedOrigin]]) abi("C") -> UInt32:
    if not world:
        return 0
    var hp = Pointer[_MecsHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    return hp[].world.alive_entity_count


@export("mecs_archetype_count")
def mecs_archetype_count(world: Optional[OpaquePointer[MutUntrackedOrigin]]) abi("C") -> UInt32:
    if not world:
        return 0
    var hp = Pointer[_MecsHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    return hp[].world.archetype_count


@export("mecs_set_pos")
def mecs_set_pos(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    entity_id: UInt64,
    pos3: Optional[Pointer[Float32, ImmAnyOrigin]],
) abi("C") -> Int32:
    if not world or not pos3:
        return -1
    var hp = Pointer[_MecsHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    if not ecs_is_alive(hp[].world, entity_id):
        return -2
    var p = pos3.value()
    ecs_set_local_pos(hp[].world, entity_id, p[unsafe_offset=0], p[unsafe_offset=1], p[unsafe_offset=2])
    return 0


@export("mecs_get_pos")
def mecs_get_pos(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    entity_id: UInt64,
    out_pos3: Optional[Pointer[Float32, MutUntrackedOrigin]],
) abi("C") -> Int32:
    if not world or not out_pos3:
        return -1
    var hp = Pointer[_MecsHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    var x: Float32 = 0.0; var y: Float32 = 0.0; var z: Float32 = 0.0
    if not ecs_get_pos_checked(hp[].world, entity_id, x, y, z):
        return -2
    var dst = out_pos3.value()
    dst[unsafe_offset=0] = x; dst[unsafe_offset=1] = y; dst[unsafe_offset=2] = z
    return 0


@export("mecs_iter_slabs")
def mecs_iter_slabs(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    required_mask: UInt64,
    out_views: Optional[Pointer[MecsSlabViewC, MutUntrackedOrigin]],
    max_views: UInt32,
) abi("C") -> UInt32:
    if not world:
        return 0
    var hp = Pointer[_MecsHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    var archs = hp[].world.archetypes()
    var n_arch = Int(hp[].world.archetype_count)
    var found: UInt32 = 0
    for ai in range(n_arch):
        var arch = archs[unsafe_offset=ai]
        if (arch.comp_mask & required_mask) != required_mask:
            continue
        var cur = arch.head_slab_ptr
        var si: UInt32 = 0
        while cur != 0:
            var hdr = slab_header(cur)[]
            if hdr.entity_count > 0:
                if out_views and found < max_views:
                    var has_vel = slab_has_col(hdr, COL_VEL_X)
                    out_views.value()[unsafe_offset=Int(found)] = MecsSlabViewC(
                        UInt64(Int(slab_col_entity_ids(cur))),
                        UInt64(Int(slab_col_f32(cur, COL_LOCAL_X))) if slab_has_col(hdr, COL_LOCAL_X) else 0,
                        UInt64(Int(slab_col_f32(cur, COL_LOCAL_Y))) if slab_has_col(hdr, COL_LOCAL_Y) else 0,
                        UInt64(Int(slab_col_f32(cur, COL_LOCAL_Z))) if slab_has_col(hdr, COL_LOCAL_Z) else 0,
                        UInt64(Int(slab_col_f32(cur, COL_VEL_X))) if has_vel else 0,
                        UInt64(Int(slab_col_f32(cur, COL_VEL_Y))) if has_vel else 0,
                        UInt64(Int(slab_col_f32(cur, COL_VEL_Z))) if has_vel else 0,
                        UInt32(hdr.entity_count),
                        UInt32(ai),
                        si,
                        0,
                    )
                found += 1
            cur = hdr.next_slab_ptr
            si += 1
    return found


@export("mecs_snapshot_save")
def mecs_snapshot_save(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    out_buf: Optional[OpaquePointer[MutUntrackedOrigin]],
    buf_bytes: UInt64,
) abi("C") -> UInt64:
    if not world or not out_buf or buf_bytes == 0:
        return 0
    var hp = Pointer[_MecsHandle, ImmAnyOrigin](unsafe_from_address=Int(world.value()))
    return ecs_world_snapshot_save(hp[].world, UInt64(Int(out_buf.value())), buf_bytes, True)


@export("mecs_snapshot_load")
def mecs_snapshot_load(
    world: Optional[OpaquePointer[MutUntrackedOrigin]],
    in_buf: Optional[OpaquePointer[MutUntrackedOrigin]],
    buf_bytes: UInt64,
) abi("C") -> Int32:
    if not world or not in_buf or buf_bytes == 0:
        return -1
    var hp = Pointer[_MecsHandle, MutUntrackedOrigin](unsafe_from_address=Int(world.value()))
    var fresh = EcsWorld.empty()
    if ecs_world_init(fresh, hp[].alloc_fn, 1, Int(hp[].world.max_entities), hp[].free_fn) != 0:
        return -4
    var rc = ecs_world_snapshot_load(fresh, hp[].alloc_fn, hp[].free_fn, UInt64(Int(in_buf.value())), buf_bytes, 0)
    if rc < 0:
        ecs_world_destroy(fresh, hp[].free_fn)
        return rc
    ecs_world_destroy(hp[].world, hp[].free_fn)
    hp[].world = fresh^
    return 0
