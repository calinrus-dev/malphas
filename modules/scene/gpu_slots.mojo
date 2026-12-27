"""Dense GPU instance slot table attached to COMP_RENDER via ECS lifecycle hooks."""

from std.reflection import reflect
from std.sys import size_of
from ecs import World
from ecs.archetype import INVALID_ENTITY, WorldHookFn, entity_index
from ecs.registry import LifecycleFn
from ecs.slab import (
    COL_GPU_SLOT,
    COMP_RENDER,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    INVALID_GPU_SLOT,
    slab_col_entity_ids,
    slab_col_u32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
)
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import (
    ecs_get_resource,
    ecs_is_alive,
    ecs_register_resource,
    ecs_register_world_hook,
)
from ecs.world_core import world_at
from ecs.world_memory import free_pages
from ecs.world_storage import ecs_find_resource_by_hash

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
    def owners(ref self) -> Span[UInt64, origin_of(self)]:
        """Entity of every slot, `capacity` long. Empty until the first renderable entity."""
        if self.owners_ptr == 0:
            return Span[UInt64, origin_of(self)]()
        var p = Pointer[UInt64, origin_of(self)](unsafe_from_address=Int(self.owners_ptr))
        return Span(unsafe_ptr=p, length=Int(self.capacity))


@always_inline
def _round_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


@always_inline
def world_from_hook(world_addr: UInt64) -> ref [MutUntrackedOrigin] World:
    """The world an ECS hook was called for. The hook gets the address of `World._raw`, which is also that of its `World`."""
    comptime assert reflect[World].field_offset[name="_raw"]() == 0, "World must start with its raw storage"
    return world_at[MutUntrackedOrigin](world_addr).unsafe_bitcast[World]()[]


@always_inline
def scene_resource[T: AnyType](ref world: World, type_hash: UInt64) -> Optional[Pointer[T, origin_of(world)]]:
    """The resource registered under `type_hash`, borrowed from the arena of `world`."""
    var addr = ecs_get_resource(world.raw(), ecs_find_resource_by_hash(world.raw(), type_hash))
    if addr == 0:
        return None
    return Pointer[T, origin_of(world)](unsafe_from_address=Int(addr))


@always_inline
def _gpu_slots(ref world: World) -> Optional[Pointer[GpuSlotTable, origin_of(world)]]:
    return scene_resource[GpuSlotTable](world, GPU_SLOTS_RESOURCE_HASH)


def _ensure_owners_backing(mut table: GpuSlotTable, alloc_fn_addr: UInt64, max_entities: UInt32) -> Bool:
    if table.owners_ptr != 0:
        return True
    if alloc_fn_addr == 0 or max_entities == 0:
        return False
    var fn_addr = alloc_fn_addr
    var alloc_fn = Pointer(to=fn_addr).unsafe_bitcast[AllocPagesFn]()[]
    var bytes = _round_4k(UInt64(Int(max_entities) * 8))
    var mem = alloc_fn(bytes, 64)
    if not mem:
        return False
    table.owners_ptr = UInt64(Int(mem.value()))
    table.owners_bytes = bytes
    table.capacity = max_entities
    table.owners().fill(0)
    return True


def _clear_owners(mut table: GpuSlotTable):
    """Drops every owner. The entries from `active_count` on are always 0."""
    table.owners()[: Int(table.active_count)].fill(0)
    table.active_count = 0


def _gpu_slot_on_add(world_addr: UInt64, hook_ctx: UInt64, entity_id: UInt64, comp_id: UInt32) abi("C"):
    _ = hook_ctx
    _ = comp_id
    if world_addr == 0 or entity_id == INVALID_ENTITY:
        return
    ref world = world_from_hook(world_addr)
    var found = _gpu_slots(world)
    if not found:
        return
    ref table = found.value()[]
    if not ecs_is_alive(world.raw(), entity_id):
        return
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(entity_id))]
    if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_GPU_SLOT):
        return
    var row = Int(rec.row_in_slab)
    var slot: UInt32 = INVALID_GPU_SLOT
    # Without the first test, the call makes a spawn about 8% slower.
    if table.owners_ptr != 0 or _ensure_owners_backing(table, world.raw().alloc_fn_addr, world.raw().max_entities):
        if table.active_count < table.capacity and table.active_count < INVALID_GPU_SLOT:
            slot = table.active_count
            table.owners()[Int(slot)] = entity_id
            table.active_count += 1
    slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=row] = slot


def _gpu_slot_on_remove(world_addr: UInt64, hook_ctx: UInt64, entity_id: UInt64, comp_id: UInt32) abi("C"):
    _ = hook_ctx
    _ = comp_id
    if world_addr == 0 or entity_id == INVALID_ENTITY:
        return
    ref world = world_from_hook(world_addr)
    var found = _gpu_slots(world)
    if not found:
        return
    ref table = found.value()[]
    if table.active_count == 0 or table.owners_ptr == 0:
        return
    if not ecs_is_alive(world.raw(), entity_id):
        return
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(entity_id))]
    if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_GPU_SLOT):
        return
    var row = Int(rec.row_in_slab)
    var slots_col = slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)
    var freed_slot = slots_col[unsafe_offset=row]
    if freed_slot == INVALID_GPU_SLOT or freed_slot >= table.active_count:
        return
    var last_slot = Int(table.active_count) - 1
    var owners = table.owners()
    if Int(freed_slot) != last_slot:
        var swapped_eid = owners[last_slot]
        owners[Int(freed_slot)] = swapped_eid
        if ecs_is_alive(world.raw(), swapped_eid):
            var srec = world.raw().entities()[unsafe_offset=Int(entity_index(swapped_eid))]
            if srec.slab_ptr != 0 and slab_has_col(slab_header(srec.slab_ptr)[], COL_GPU_SLOT):
                var s_row = Int(srec.row_in_slab)
                slab_col_u32(srec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=s_row] = freed_slot
                slab_mark_row_epoch(
                    srec.slab_ptr, s_row, world.epoch(),
                    DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR,
                )
    owners[last_slot] = INVALID_ENTITY
    table.active_count = UInt32(last_slot)
    slots_col[unsafe_offset=row] = INVALID_GPU_SLOT


def scene_gpu_slots_on_reset(world_addr: UInt64, free_fn_addr: UInt64) abi("C"):
    """Clears active GPU slot owners without releasing the lazy backing pages."""
    _ = free_fn_addr
    if world_addr == 0:
        return
    ref world = world_from_hook(world_addr)
    var found = _gpu_slots(world)
    if not found:
        return
    ref table = found.value()[]
    _clear_owners(table)


def scene_gpu_slots_on_destroy(world_addr: UInt64, free_fn_addr: UInt64) abi("C"):
    """Frees the PAL-backed GPU slot owner table during ecs_world_destroy (zero leaks)."""
    if world_addr == 0 or free_fn_addr == 0:
        return
    ref world = world_from_hook(world_addr)
    var found = _gpu_slots(world)
    if not found:
        return
    ref table = found.value()[]
    var ff_addr = free_fn_addr
    free_pages(Pointer(to=ff_addr).unsafe_bitcast[FreePagesFn]()[], table.owners_ptr, table.owners_bytes)
    table = GpuSlotTable.empty()


def scene_gpu_slots_rebuild(mut world: World) -> Bool:
    """Rebuilds the dense owner table from live COMP_RENDER COL_GPU_SLOT values after snapshot load."""
    var found = _gpu_slots(world)
    if not found:
        return False
    ref table = found.value()[]
    _clear_owners(table)

    var archs = world.raw().archetypes()
    var max_slot_plus_one: UInt32 = 0
    var count: UInt32 = 0
    for a in range(world.archetype_count()):
        ref arch = archs[unsafe_offset=a]
        if (arch.comp_mask & COMP_RENDER) == 0 or arch.entity_count == 0:
            continue
        if not _ensure_owners_backing(table, world.raw().alloc_fn_addr, world.raw().max_entities):
            return False
        var owners = table.owners()
        var cur = arch.head_slab_ptr
        while cur != 0:
            var ids = slab_col_entity_ids(cur)
            var slots = slab_col_u32(cur, COL_GPU_SLOT)
            for row in range(Int(slab_header(cur)[].entity_count)):
                var slot = slots[unsafe_offset=row]
                if slot == INVALID_GPU_SLOT or slot >= table.capacity:
                    continue
                owners[Int(slot)] = ids[unsafe_offset=row]
                count += 1
                max_slot_plus_one = max(max_slot_plus_one, slot + 1)
            cur = slab_header(cur)[].next_slab_ptr
    table.active_count = max_slot_plus_one if max_slot_plus_one >= count else count
    return True


def scene_gpu_slots_on_snapshot(world_addr: UInt64, aux_addr: UInt64) abi("C"):
    _ = aux_addr
    if world_addr == 0:
        return
    _ = scene_gpu_slots_rebuild(world_from_hook(world_addr))


def scene_attach_gpu_slots(mut world: World) -> Bool:
    """Registers GpuSlotTable if absent and points the COMP_RENDER and world hooks at this core image (idempotent)."""
    if world.raw().archetypes_ptr == 0:
        return False
    if not _gpu_slots(world):
        var rid = ecs_register_resource(world.raw_mut(), GPU_SLOTS_RESOURCE_HASH, size_of[GpuSlotTable](), 8)
        if rid < 0:
            return False
        _gpu_slots(world).value()[] = GpuSlotTable.empty()
        world.raw().resources()[unsafe_offset=rid].changed_epoch = world.epoch()

    var add_fn: LifecycleFn = _gpu_slot_on_add
    var rem_fn: LifecycleFn = _gpu_slot_on_remove
    var add_addr = Pointer(to=add_fn).unsafe_bitcast[UInt64]()[]
    var rem_addr = Pointer(to=rem_fn).unsafe_bitcast[UInt64]()[]
    var descs = world.raw().comp_descs()
    var cd = descs[unsafe_offset=COMP_RENDER_ID]
    cd.on_add_fn = add_addr
    cd.on_remove_fn = rem_addr
    descs[unsafe_offset=COMP_RENDER_ID] = cd
    world.raw_mut().comp_hook_mask_lo |= COMP_RENDER

    var reset_fn: WorldHookFn = scene_gpu_slots_on_reset
    var destroy_fn: WorldHookFn = scene_gpu_slots_on_destroy
    var snap_fn: WorldHookFn = scene_gpu_slots_on_snapshot
    var reset_addr = Pointer(to=reset_fn).unsafe_bitcast[UInt64]()[]
    var destroy_addr = Pointer(to=destroy_fn).unsafe_bitcast[UInt64]()[]
    var snap_addr = Pointer(to=snap_fn).unsafe_bitcast[UInt64]()[]
    return ecs_register_world_hook(world.raw_mut(), GPU_SLOTS_RESOURCE_HASH, reset_addr, destroy_addr, snap_addr) >= 0


def scene_gpu_slot_count(world: World) -> UInt32:
    var table = _gpu_slots(world)
    return table.value()[].active_count if table else UInt32(0)


def scene_gpu_slots_allocated(world: World) -> Bool:
    var table = _gpu_slots(world)
    return Bool(table) and table.value()[].owners_ptr != 0


def scene_gpu_slot_owner(world: World, slot: Int) -> UInt64:
    var table = _gpu_slots(world)
    if not table or slot < 0 or slot >= Int(table.value()[].active_count):
        return INVALID_ENTITY
    return table.value()[].owners()[slot]


def scene_restore_draw_order(src: World, mut dst: World) -> Bool:
    """Restores exact per-slot mesh bindings from src world onto staged dst world."""
    var src_table = _gpu_slots(src)
    var dst_table = _gpu_slots(dst)
    if not src_table or not dst_table:
        return scene_gpu_slot_count(src) == scene_gpu_slot_count(dst)
    ref st = src_table.value()[]
    ref dt = dst_table.value()[]
    var exact = st.active_count == dt.active_count
    if st.owners_ptr == 0 or dt.owners_ptr == 0:
        return exact
    var src_owners = st.owners()
    var dst_owners = dt.owners()
    var n = Int(min(st.active_count, dt.active_count))
    for i in range(n):
        var eid = src_owners[i]
        if eid == dst_owners[i] and eid != INVALID_ENTITY:
            continue
        if not ecs_is_alive(dst.raw(), eid):
            exact = False
            continue
        var rec = dst.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_GPU_SLOT):
            exact = False
            continue
        var slots = slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)
        var row = Int(rec.row_in_slab)
        var j = Int(slots[unsafe_offset=row])
        if j >= Int(dt.active_count) or dst_owners[j] != eid:
            exact = False
            continue
        if j == i:
            continue
        var other = dst_owners[i]
        var displaced = dst.raw().entities()[unsafe_offset=Int(entity_index(other))]
        slab_col_u32(displaced.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(displaced.row_in_slab)] = UInt32(j)
        slots[unsafe_offset=row] = UInt32(i)
        dst_owners[j] = other
        dst_owners[i] = eid
    return exact


def verify_gpu_slot_layouts():
    comptime assert size_of[GpuSlotTable]() == 32, "GpuSlotTable must be 32 bytes"
