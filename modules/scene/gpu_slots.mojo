"""Dense GPU instance slot table attached to COMP_RENDER via ECS lifecycle hooks."""

from std.memory import OpaquePointer
from std.sys import size_of
from ecs.archetype import INVALID_ENTITY, WorldHookFn, entity_index, make_entity_id
from ecs.registry import LifecycleFn
from ecs.slab import (
    COL_GPU_SLOT,
    COMP_RENDER,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    INVALID_GPU_SLOT,
    slab_col_u32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
)
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import (
    EcsWorld,
    ecs_get_resource,
    ecs_is_alive,
    ecs_register_resource,
    ecs_register_world_hook,
)

comptime GPU_SLOTS_RESOURCE_HASH: UInt64 = 0x475055534C4F5431  # "GPUSLOT1"
comptime COMP_RENDER_ID: Int = 3


@fieldwise_init
struct GpuSlotTable(Copyable, Movable, TrivialRegisterPassable):
    """32-byte ECS Resource tracking dense 0..active_count-1 GPU BDA instance slot owners."""

    var owners_ptr: UInt64
    var owners_bytes: UInt64
    var active_count: UInt32
    var capacity: UInt32
    var pad0: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0)


@always_inline
def _round_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


@always_inline
def _zero_u64(addr: UInt64, n_bytes: UInt64):
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    for i in range(Int(n_bytes >> 3)):
        p[unsafe_offset=i] = 0


def _find_gpu_slots_rid(world: EcsWorld) -> Int:
    if world.archetypes_ptr == 0:
        return -1
    var slots = world.resources()
    for i in range(Int(world.resource_count)):
        var s = slots[unsafe_offset=i]
        if s.active != 0 and s.type_hash == GPU_SLOTS_RESOURCE_HASH:
            return i
    return -1


def _gpu_slots_ptr_raw(world: EcsWorld) -> UInt64:
    var rid = _find_gpu_slots_rid(world)
    if rid < 0:
        return 0
    return ecs_get_resource(world, rid)


def _ensure_owners_backing(mut world: EcsWorld, tbl_p: Pointer[GpuSlotTable, MutUntrackedOrigin]) -> Bool:
    if tbl_p[].owners_ptr != 0:
        return True
    if world.alloc_fn_addr == 0 or world.max_entities == 0:
        return False
    var fn_addr = world.alloc_fn_addr
    var alloc_fn = Pointer(to=fn_addr).unsafe_bitcast[AllocPagesFn]()[]
    var bytes = _round_4k(UInt64(Int(world.max_entities) * 8))
    var mem = alloc_fn(bytes, 64)
    if not mem:
        return False
    var ptr = UInt64(Int(mem.value()))
    _zero_u64(ptr, bytes)
    tbl_p[].owners_ptr = ptr
    tbl_p[].owners_bytes = bytes
    tbl_p[].capacity = world.max_entities
    return True


def _gpu_slot_on_add(world_addr: UInt64, hook_ctx: UInt64, entity_id: UInt64, comp_id: UInt32) abi("C"):
    _ = hook_ctx
    _ = comp_id
    if world_addr == 0 or entity_id == INVALID_ENTITY:
        return
    var wp = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))
    var tbl_addr = _gpu_slots_ptr_raw(wp[])
    if tbl_addr == 0:
        return
    var tbl_p = Pointer[GpuSlotTable, MutUntrackedOrigin](unsafe_from_address=Int(tbl_addr))
    if not ecs_is_alive(wp[], entity_id):
        return
    var rec = wp[].entities()[unsafe_offset=Int(entity_index(entity_id))]
    if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_GPU_SLOT):
        return
    var row = Int(rec.row_in_slab)
    var slot: UInt32 = INVALID_GPU_SLOT
    if _ensure_owners_backing(wp[], tbl_p):
        if tbl_p[].active_count < tbl_p[].capacity and tbl_p[].active_count < INVALID_GPU_SLOT:
            slot = tbl_p[].active_count
            var owners = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(tbl_p[].owners_ptr))
            owners[unsafe_offset=Int(slot)] = entity_id
            tbl_p[].active_count += 1
    slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=row] = slot


def _gpu_slot_on_remove(world_addr: UInt64, hook_ctx: UInt64, entity_id: UInt64, comp_id: UInt32) abi("C"):
    _ = hook_ctx
    _ = comp_id
    if world_addr == 0 or entity_id == INVALID_ENTITY:
        return
    var wp = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))
    var tbl_addr = _gpu_slots_ptr_raw(wp[])
    if tbl_addr == 0:
        return
    var tbl_p = Pointer[GpuSlotTable, MutUntrackedOrigin](unsafe_from_address=Int(tbl_addr))
    if tbl_p[].active_count == 0 or tbl_p[].owners_ptr == 0:
        return
    if not ecs_is_alive(wp[], entity_id):
        return
    var rec = wp[].entities()[unsafe_offset=Int(entity_index(entity_id))]
    if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_GPU_SLOT):
        return
    var row = Int(rec.row_in_slab)
    var slots_col = slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)
    var freed_slot = slots_col[unsafe_offset=row]
    if freed_slot == INVALID_GPU_SLOT or freed_slot >= tbl_p[].active_count:
        return
    var last_slot = Int(tbl_p[].active_count) - 1
    var owners = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(tbl_p[].owners_ptr))
    if Int(freed_slot) != last_slot:
        var swapped_eid = owners[unsafe_offset=last_slot]
        owners[unsafe_offset=Int(freed_slot)] = swapped_eid
        if ecs_is_alive(wp[], swapped_eid):
            var srec = wp[].entities()[unsafe_offset=Int(entity_index(swapped_eid))]
            if srec.slab_ptr != 0 and slab_has_col(slab_header(srec.slab_ptr)[], COL_GPU_SLOT):
                var s_row = Int(srec.row_in_slab)
                slab_col_u32(srec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=s_row] = freed_slot
                slab_mark_row_epoch(
                    srec.slab_ptr, s_row, wp[].change_epoch,
                    DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR,
                )
    owners[unsafe_offset=last_slot] = INVALID_ENTITY
    tbl_p[].active_count = UInt32(last_slot)
    slots_col[unsafe_offset=row] = INVALID_GPU_SLOT


def scene_gpu_slots_on_reset(world_addr: UInt64, free_fn_addr: UInt64) abi("C"):
    """Clears active GPU slot owners without releasing the lazy backing pages."""
    _ = free_fn_addr
    if world_addr == 0:
        return
    var wp = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))
    var tbl_addr = _gpu_slots_ptr_raw(wp[])
    if tbl_addr == 0:
        return
    var tbl_p = Pointer[GpuSlotTable, MutUntrackedOrigin](unsafe_from_address=Int(tbl_addr))
    if tbl_p[].owners_ptr != 0 and tbl_p[].owners_bytes > 0:
        _zero_u64(tbl_p[].owners_ptr, tbl_p[].owners_bytes)
    tbl_p[].active_count = 0


def scene_gpu_slots_on_destroy(world_addr: UInt64, free_fn_addr: UInt64) abi("C"):
    """Frees the PAL-backed GPU slot owner table during ecs_world_destroy (zero leaks)."""
    if world_addr == 0 or free_fn_addr == 0:
        return
    var wp = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))
    var tbl_addr = _gpu_slots_ptr_raw(wp[])
    if tbl_addr == 0:
        return
    var tbl_p = Pointer[GpuSlotTable, MutUntrackedOrigin](unsafe_from_address=Int(tbl_addr))
    if tbl_p[].owners_ptr != 0 and tbl_p[].owners_bytes > 0:
        var ff_addr = free_fn_addr
        var free_fn = Pointer(to=ff_addr).unsafe_bitcast[FreePagesFn]()[]
        free_fn(
            OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(tbl_p[].owners_ptr)),
            tbl_p[].owners_bytes,
        )
    tbl_p[] = GpuSlotTable.empty()


def scene_gpu_slots_rebuild(mut world: EcsWorld) -> Bool:
    """Rebuilds the dense owner table from live COMP_RENDER COL_GPU_SLOT values after snapshot load."""
    var tbl_addr = _gpu_slots_ptr_raw(world)
    if tbl_addr == 0:
        return False
    var tbl_p = Pointer[GpuSlotTable, MutUntrackedOrigin](unsafe_from_address=Int(tbl_addr))
    if tbl_p[].owners_ptr != 0 and tbl_p[].owners_bytes > 0:
        _zero_u64(tbl_p[].owners_ptr, tbl_p[].owners_bytes)
    tbl_p[].active_count = 0

    var ents = world.entities()
    var lim = min(Int(world.next_entity_index), Int(world.max_entities))
    var max_slot_plus_one: UInt32 = 0
    var count: UInt32 = 0
    for idx in range(1, lim):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive() or rec.slab_ptr == 0:
            continue
        var hdr = slab_header(rec.slab_ptr)[]
        if (hdr.comp_mask & COMP_RENDER) == 0 or not slab_has_col(hdr, COL_GPU_SLOT):
            continue
        if not _ensure_owners_backing(world, tbl_p):
            return False
        var slot = slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec.row_in_slab)]
        if slot == INVALID_GPU_SLOT or slot >= tbl_p[].capacity:
            continue
        var eid = make_entity_id(UInt32(idx), world.generation_of(idx))
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(tbl_p[].owners_ptr))[unsafe_offset=Int(slot)] = eid
        count += 1
        if slot + 1 > max_slot_plus_one:
            max_slot_plus_one = slot + 1
    tbl_p[].active_count = max_slot_plus_one if max_slot_plus_one >= count else count
    return True


def scene_gpu_slots_on_snapshot(world_addr: UInt64, aux_addr: UInt64) abi("C"):
    _ = aux_addr
    if world_addr == 0:
        return
    var wp = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))
    _ = scene_gpu_slots_rebuild(wp[])


def scene_attach_gpu_slots(mut world: EcsWorld) -> Bool:
    """Registers GpuSlotTable if absent and points the COMP_RENDER and world hooks at this core image (idempotent)."""
    if world.archetypes_ptr == 0:
        return False
    var rid = _find_gpu_slots_rid(world)
    if rid < 0:
        rid = ecs_register_resource(world, GPU_SLOTS_RESOURCE_HASH, size_of[GpuSlotTable](), 8)
        if rid < 0:
            return False
        var tbl_addr = ecs_get_resource(world, rid)
        if tbl_addr == 0:
            return False
        Pointer[GpuSlotTable, MutUntrackedOrigin](unsafe_from_address=Int(tbl_addr))[] = GpuSlotTable.empty()
        world.resources()[unsafe_offset=rid].changed_epoch = world.change_epoch

    var add_fn: LifecycleFn = _gpu_slot_on_add
    var rem_fn: LifecycleFn = _gpu_slot_on_remove
    var add_addr = Pointer(to=add_fn).unsafe_bitcast[UInt64]()[]
    var rem_addr = Pointer(to=rem_fn).unsafe_bitcast[UInt64]()[]
    var descs = world.comp_descs()
    var cd = descs[unsafe_offset=COMP_RENDER_ID]
    cd.on_add_fn = add_addr
    cd.on_remove_fn = rem_addr
    descs[unsafe_offset=COMP_RENDER_ID] = cd
    world.comp_hook_mask_lo |= COMP_RENDER

    var reset_fn: WorldHookFn = scene_gpu_slots_on_reset
    var destroy_fn: WorldHookFn = scene_gpu_slots_on_destroy
    var snap_fn: WorldHookFn = scene_gpu_slots_on_snapshot
    var reset_addr = Pointer(to=reset_fn).unsafe_bitcast[UInt64]()[]
    var destroy_addr = Pointer(to=destroy_fn).unsafe_bitcast[UInt64]()[]
    var snap_addr = Pointer(to=snap_fn).unsafe_bitcast[UInt64]()[]
    return ecs_register_world_hook(world, GPU_SLOTS_RESOURCE_HASH, reset_addr, destroy_addr, snap_addr) >= 0


def scene_gpu_slot_count(world: EcsWorld) -> UInt32:
    var addr = _gpu_slots_ptr_raw(world)
    if addr == 0:
        return 0
    return Pointer[GpuSlotTable, ImmAnyOrigin](unsafe_from_address=Int(addr))[].active_count


def scene_gpu_slots_allocated(world: EcsWorld) -> Bool:
    var addr = _gpu_slots_ptr_raw(world)
    if addr == 0:
        return False
    return Pointer[GpuSlotTable, ImmAnyOrigin](unsafe_from_address=Int(addr))[].owners_ptr != 0


def scene_gpu_slot_owner(world: EcsWorld, slot: Int) -> UInt64:
    var addr = _gpu_slots_ptr_raw(world)
    if addr == 0 or slot < 0:
        return INVALID_ENTITY
    var tbl = Pointer[GpuSlotTable, ImmAnyOrigin](unsafe_from_address=Int(addr))[]
    if tbl.owners_ptr == 0 or slot >= Int(tbl.active_count):
        return INVALID_ENTITY
    return Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(tbl.owners_ptr))[unsafe_offset=slot]


def scene_restore_draw_order(src: EcsWorld, mut dst: EcsWorld) -> Bool:
    """Restores exact per-slot mesh bindings from src world onto staged dst world."""
    var src_addr = _gpu_slots_ptr_raw(src)
    var dst_addr = _gpu_slots_ptr_raw(dst)
    if src_addr == 0 or dst_addr == 0:
        return scene_gpu_slot_count(src) == scene_gpu_slot_count(dst)
    var st = Pointer[GpuSlotTable, ImmAnyOrigin](unsafe_from_address=Int(src_addr))[]
    var dt = Pointer[GpuSlotTable, ImmAnyOrigin](unsafe_from_address=Int(dst_addr))[]
    var exact = st.active_count == dt.active_count
    if st.owners_ptr == 0 or dt.owners_ptr == 0:
        return exact
    var src_owners = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(st.owners_ptr))
    var dst_owners = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dt.owners_ptr))
    var n = Int(min(st.active_count, dt.active_count))
    for i in range(n):
        var eid = src_owners[unsafe_offset=i]
        if not ecs_is_alive(dst, eid):
            exact = False
            continue
        var rec = dst.entities()[unsafe_offset=Int(entity_index(eid))]
        if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_GPU_SLOT):
            exact = False
            continue
        var slots = slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)
        var row = Int(rec.row_in_slab)
        var j = Int(slots[unsafe_offset=row])
        if j >= Int(dt.active_count) or dst_owners[unsafe_offset=j] != eid:
            exact = False
            continue
        if j == i:
            continue
        var other = dst_owners[unsafe_offset=i]
        var displaced = dst.entities()[unsafe_offset=Int(entity_index(other))]
        slab_col_u32(displaced.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(displaced.row_in_slab)] = UInt32(j)
        slots[unsafe_offset=row] = UInt32(i)
        dst_owners[unsafe_offset=j] = other
        dst_owners[unsafe_offset=i] = eid
    return exact


def verify_gpu_slot_layouts():
    comptime assert size_of[GpuSlotTable]() == 32, "GpuSlotTable must be 32 bytes"
