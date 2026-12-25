"""Freestanding C11 ABI facade for standalone `malphas_ecs` (`libmalphas_ecs.{so,dll,dylib}`).

Every export lives in this file. `scripts/build_sdk.py` checks them against `sdk/include/malphas_ecs.h`.
"""

from std.sys import size_of
from ecs.archetype import INVALID_ENTITY
from ecs.registry import CompMask256, MAX_COMPONENTS, STORAGE_SPARSE_SET
from ecs.slab import COMP_HIERARCHY, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, slab_header
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_despawn, ecs_despawn_recursive
from ecs.world_core import EcsWorld, ecs_advance_epoch, ecs_is_alive, ecs_world_destroy, ecs_world_init
from ecs.world_mutate import ecs_get_pos_checked, ecs_set_local_pos
from ecs.world_prefab import ecs_instantiate_prefab
from ecs.world_runtime import ecs_ensure_cmd_buffers
from ecs.world_spawn import ecs_spawn_archetype, ecs_spawn_batch_dynamic_256
from ecs.world_storage import ecs_has_relation
from malphas_ecs_handle import (
    BytesIn,
    FloatsIn,
    FloatsOut,
    HANDLE_BYTES,
    Handle,
    IdsOut,
    MECS_ERR_INVALID_ARGUMENT,
    MECS_ERR_NOT_REGISTERED,
    MECS_ERR_OUT_OF_MEMORY,
    MECS_ERR_STALE_HANDLE,
    MECS_INVALID_ENTITY,
    MECS_OK,
    MecsComponentDescC,
    MecsComponentInfoC,
    MecsFieldDescC,
    WorldArg,
    _MecsHandle,
    add_component,
    component_info,
    default_alloc,
    default_free,
    find_component,
    finite3,
    get_component,
    has_component,
    name_hash_of,
    open_world,
    parent_of,
    register_component,
    registered,
    remove_component,
    set_component,
)
from malphas_ecs_graph import (
    MecsCommandC,
    MecsQueryC,
    MecsRelationQueryC,
    MecsSlabViewC,
    MecsSparseViewC,
    changed_tiles,
    despawn_all,
    edit_relation,
    fill_view,
    flush_commands,
    mark_changed,
    push_command,
    query_relation,
    query_slabs,
    register_relation,
    set_parent,
    slab_column,
    snapshot_bytes,
    snapshot_load,
    snapshot_save,
    spawn_archetype,
    update_world_positions,
)

comptime MECS_ABI_VERSION: UInt32 = 1


@export("mecs_abi_version")
def mecs_abi_version() abi("C") -> UInt32:
    comptime assert size_of[MecsSlabViewC]() == 72
    comptime assert size_of[MecsFieldDescC]() == 8
    comptime assert size_of[MecsComponentDescC]() == 32
    comptime assert size_of[MecsComponentInfoC]() == 48
    comptime assert size_of[MecsQueryC]() == 104
    comptime assert size_of[MecsSparseViewC]() == 32
    comptime assert size_of[MecsRelationQueryC]() == 24
    comptime assert size_of[MecsCommandC]() == 32
    return MECS_ABI_VERSION


# =========================================================================
# World lifecycle
# =========================================================================
@export("mecs_world_create")
def mecs_world_create(max_entities: UInt32, alloc_fn_addr: UInt64, free_fn_addr: UInt64) abi("C") -> WorldArg:
    # The callbacks release what each other allocated, so one without the other is a caller error.
    if (alloc_fn_addr == 0) != (free_fn_addr == 0) or max_entities > 0x7FFFFFFF:
        return None
    var a_tmp = alloc_fn_addr
    var f_tmp = free_fn_addr
    var af = Pointer(to=a_tmp).unsafe_bitcast[AllocPagesFn]()[] if alloc_fn_addr != 0 else default_alloc
    var ff = Pointer(to=f_tmp).unsafe_bitcast[FreePagesFn]()[] if free_fn_addr != 0 else default_free
    var mem = af(HANDLE_BYTES, 64)
    if not mem:
        return None
    var w = EcsWorld.empty()
    # Index 0 is reserved, so the world needs one slot more than the caller asked for.
    if ecs_world_init(w, af, max(Int(max_entities), 64) + 1, ff) != 0:
        ff(mem.value(), HANDLE_BYTES)
        return None
    var hp = Handle(unsafe_from_address=Int(mem.value()))
    hp[] = _MecsHandle(w^, af, ff)
    return mem


@export("mecs_world_destroy")
def mecs_world_destroy(world: WorldArg) abi("C") -> None:
    if not world:
        return
    var hp = open_world(world)
    var ff = hp[].free_fn
    ecs_world_destroy(hp[].world, ff)
    ff(world.value(), HANDLE_BYTES)


@export("mecs_world_clear")
def mecs_world_clear(world: WorldArg) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    despawn_all(open_world(world)[].world)
    return MECS_OK


# =========================================================================
# Entity lifecycle and transform
# =========================================================================
@always_inline
def _spawn_mask(comp_mask: UInt64) -> UInt64:
    """Adds TRANSFORM, and WORLD to hierarchy members."""
    var mask = comp_mask | COMP_TRANSFORM
    return mask | COMP_WORLD if (mask & COMP_HIERARCHY) != 0 else mask


@export("mecs_spawn")
def mecs_spawn(world: WorldArg, comp_mask: UInt64, pos3: FloatsIn, vel3: FloatsIn) abi("C") -> UInt64:
    if not world or (pos3 and not finite3(pos3.value())) or (vel3 and not finite3(vel3.value())):
        return MECS_INVALID_ENTITY
    var hp = open_world(world)
    var mask = _spawn_mask(comp_mask)
    var px: Float32 = 0.0; var py: Float32 = 0.0; var pz: Float32 = 0.0
    var vx: Float32 = 0.0; var vy: Float32 = 0.0; var vz: Float32 = 0.0
    if pos3:
        var p = pos3.value()
        px = p[unsafe_offset=0]; py = p[unsafe_offset=1]; pz = p[unsafe_offset=2]
    if vel3:
        var v = vel3.value()
        vx = v[unsafe_offset=0]; vy = v[unsafe_offset=1]; vz = v[unsafe_offset=2]
        mask |= COMP_VELOCITY
    var eid = ecs_spawn_archetype(hp[].world, hp[].alloc_fn, hp[].free_fn, mask, 0, 0, px, py, pz, vx, vy, vz)
    return MECS_INVALID_ENTITY if eid == INVALID_ENTITY else eid


@export("mecs_spawn_batch")
def mecs_spawn_batch(world: WorldArg, comp_mask: UInt64, count: UInt32, out_ids: IdsOut) abi("C") -> UInt32:
    if not world or count == 0:
        return 0
    var hp = open_world(world)
    var mask = _spawn_mask(comp_mask)
    if count > 1 and (mask & COMP_HIERARCHY) == 0:
        # Index 0 is reserved. A full world must not gain an empty archetype.
        var room = Int(hp[].world.max_entities) - 1 - Int(hp[].world.alive_entity_count)
        var addr = UInt64(Int(out_ids.value())) if out_ids else UInt64(0)
        return UInt32(ecs_spawn_batch_dynamic_256(hp[].world, hp[].alloc_fn, hp[].free_fn, min(Int(count), room), CompMask256(mask, 0, 0, 0), addr))
    var spawned: UInt32 = 0
    for i in range(Int(count)):
        var eid = ecs_spawn_archetype(hp[].world, hp[].alloc_fn, hp[].free_fn, mask, 0, 0, 0.0, 0.0, 0.0)
        if eid == INVALID_ENTITY:
            break
        if out_ids:
            out_ids.value()[unsafe_offset=i] = eid
        spawned += 1
    return spawned


@export("mecs_spawn_archetype")
def mecs_spawn_archetype(
    world: WorldArg, mask4: Optional[Pointer[UInt64, ImmAnyOrigin]], count: UInt32, out_ids: IdsOut
) abi("C") -> UInt32:
    if not world or not mask4 or count == 0:
        return 0
    var m = mask4.value()
    var mask = CompMask256(m[unsafe_offset=0], m[unsafe_offset=1], m[unsafe_offset=2], m[unsafe_offset=3])
    return spawn_archetype(open_world(world), mask, count, UInt64(Int(out_ids.value())) if out_ids else UInt64(0))


@export("mecs_instantiate")
def mecs_instantiate(world: WorldArg, prefab: UInt64, count: UInt32, out_ids: IdsOut) abi("C") -> UInt32:
    if not world:
        return 0
    var hp = open_world(world)
    var want = min(Int(count), Int(hp[].world.max_entities))
    var addr = UInt64(Int(out_ids.value())) if out_ids else UInt64(0)
    return UInt32(ecs_instantiate_prefab(hp[].world, hp[].alloc_fn, hp[].free_fn, prefab, want, addr))


@export("mecs_despawn")
def mecs_despawn(world: WorldArg, entity_id: UInt64) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    return MECS_OK if ecs_despawn(open_world(world)[].world, entity_id) else MECS_ERR_STALE_HANDLE


@export("mecs_despawn_recursive")
def mecs_despawn_recursive(world: WorldArg, entity_id: UInt64) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    var n = ecs_despawn_recursive(open_world(world)[].world, entity_id)
    return Int32(n) if n > 0 else MECS_ERR_STALE_HANDLE


@export("mecs_is_alive")
def mecs_is_alive(world: WorldArg, entity_id: UInt64) abi("C") -> Int32:
    if not world:
        return 0
    var hp = open_world(world)
    return 1 if ecs_is_alive(hp[].world, entity_id) else 0


@export("mecs_entity_count")
def mecs_entity_count(world: WorldArg) abi("C") -> UInt32:
    if not world:
        return 0
    var hp = open_world(world)
    return hp[].world.alive_entity_count


@export("mecs_archetype_count")
def mecs_archetype_count(world: WorldArg) abi("C") -> UInt32:
    if not world:
        return 0
    var hp = open_world(world)
    return hp[].world.archetype_count


@export("mecs_set_pos")
def mecs_set_pos(world: WorldArg, entity_id: UInt64, pos3: FloatsIn) abi("C") -> Int32:
    if not world or not pos3 or not finite3(pos3.value()):
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not ecs_is_alive(hp[].world, entity_id):
        return MECS_ERR_STALE_HANDLE
    var p = pos3.value()
    ecs_set_local_pos(hp[].world, entity_id, p[unsafe_offset=0], p[unsafe_offset=1], p[unsafe_offset=2])
    return MECS_OK


@export("mecs_get_pos")
def mecs_get_pos(world: WorldArg, entity_id: UInt64, out_pos3: FloatsOut) abi("C") -> Int32:
    if not world or not out_pos3:
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    var x: Float32 = 0.0; var y: Float32 = 0.0; var z: Float32 = 0.0
    if not ecs_get_pos_checked(hp[].world, entity_id, x, y, z):
        return MECS_ERR_STALE_HANDLE
    var dst = out_pos3.value()
    dst[unsafe_offset=0] = x; dst[unsafe_offset=1] = y; dst[unsafe_offset=2] = z
    return MECS_OK


# =========================================================================
# Components
# =========================================================================
@export("mecs_register_component")
def mecs_register_component(world: WorldArg, desc: Optional[Pointer[MecsComponentDescC, ImmAnyOrigin]]) abi("C") -> Int32:
    if not world or not desc:
        return MECS_ERR_INVALID_ARGUMENT
    return register_component(open_world(world), desc.value()[])


@export("mecs_find_component")
def mecs_find_component(world: WorldArg, name: Optional[Pointer[UInt8, ImmAnyOrigin]]) abi("C") -> Int32:
    if not world or not name:
        return MECS_ERR_INVALID_ARGUMENT
    var hash = name_hash_of(UInt64(Int(name.value())))
    if hash == 0:
        return MECS_ERR_INVALID_ARGUMENT
    var cid = find_component(open_world(world)[].world, hash)
    return Int32(cid) if cid >= 0 else MECS_ERR_NOT_REGISTERED


@export("mecs_get_component_info")
def mecs_get_component_info(
    world: WorldArg, component: UInt32, out_info: Optional[Pointer[MecsComponentInfoC, MutUntrackedOrigin]]
) abi("C") -> Int32:
    if not world or not out_info or component >= UInt32(MAX_COMPONENTS):
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not registered(hp[].world, Int(component)):
        return MECS_ERR_NOT_REGISTERED
    out_info.value()[] = component_info(hp[].world, Int(component))
    return MECS_OK


@export("mecs_add_component")
def mecs_add_component(world: WorldArg, entity_id: UInt64, component: UInt32) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    return add_component(open_world(world), entity_id, Int(component))


@export("mecs_remove_component")
def mecs_remove_component(world: WorldArg, entity_id: UInt64, component: UInt32) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    return remove_component(open_world(world), entity_id, Int(component))


@export("mecs_has_component")
def mecs_has_component(world: WorldArg, entity_id: UInt64, component: UInt32) abi("C") -> Int32:
    if not world or component >= UInt32(MAX_COMPONENTS):
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not ecs_is_alive(hp[].world, entity_id):
        return MECS_ERR_STALE_HANDLE
    if not registered(hp[].world, Int(component)):
        return MECS_ERR_NOT_REGISTERED
    return 1 if has_component(hp, entity_id, Int(component)) else 0


@export("mecs_set_component")
def mecs_set_component(world: WorldArg, entity_id: UInt64, component: UInt32, data: BytesIn) abi("C") -> Int32:
    if not world or not data:
        return MECS_ERR_INVALID_ARGUMENT
    return set_component(open_world(world), entity_id, Int(component), UInt64(Int(data.value())))


@export("mecs_get_component")
def mecs_get_component(world: WorldArg, entity_id: UInt64, component: UInt32, out_data: BytesIn) abi("C") -> Int32:
    if not world or not out_data:
        return MECS_ERR_INVALID_ARGUMENT
    return get_component(open_world(world), entity_id, Int(component), UInt64(Int(out_data.value())))


# =========================================================================
# Slabs, queries and change tracking
# =========================================================================
@export("mecs_iter_slabs")
def mecs_iter_slabs(
    world: WorldArg,
    required_mask: UInt64,
    out_views: Optional[Pointer[MecsSlabViewC, MutUntrackedOrigin]],
    max_views: UInt32,
) abi("C") -> UInt32:
    if not world:
        return 0
    var hp = open_world(world)
    var archs = hp[].world.archetypes()
    var found: UInt32 = 0
    for ai in range(Int(hp[].world.archetype_count)):
        var arch_p = archs.unsafe_offset(ai)
        if (arch_p[].comp_mask & required_mask) != required_mask:
            continue
        var cur = arch_p[].head_slab_ptr
        var si: UInt32 = 0
        while cur != 0:
            var hdr = slab_header(cur)
            if hdr[].entity_count > 0:
                if out_views and found < max_views:
                    out_views.value()[unsafe_offset=Int(found)] = fill_view(cur, ai, si)
                found += 1
            cur = hdr[].next_slab_ptr
            si += 1
    return found


@export("mecs_query_slabs")
def mecs_query_slabs(
    world: WorldArg,
    query: Optional[Pointer[MecsQueryC, ImmAnyOrigin]],
    out_views: Optional[Pointer[MecsSlabViewC, MutUntrackedOrigin]],
    max_views: UInt32,
) abi("C") -> Int32:
    if not world or not query:
        return MECS_ERR_INVALID_ARGUMENT
    var addr = UInt64(Int(out_views.value())) if out_views else UInt64(0)
    return query_slabs(open_world(world)[].world, query.value()[], addr, max_views)


@export("mecs_slab_column")
def mecs_slab_column(
    world: WorldArg, view: Optional[Pointer[MecsSlabViewC, ImmAnyOrigin]], component: UInt32, field: UInt32
) abi("C") -> UInt64:
    if not world or not view or component >= UInt32(MAX_COMPONENTS):
        return 0
    return slab_column(open_world(world)[].world, view.value()[], Int(component), Int(field))


@export("mecs_sparse_view")
def mecs_sparse_view(
    world: WorldArg, component: UInt32, out_view: Optional[Pointer[MecsSparseViewC, MutUntrackedOrigin]]
) abi("C") -> Int32:
    if not world or not out_view or component >= UInt32(MAX_COMPONENTS):
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not registered(hp[].world, Int(component)):
        return MECS_ERR_NOT_REGISTERED
    var d = hp[].world.comp_descs()[unsafe_offset=Int(component)]
    if d.storage_kind != STORAGE_SPARSE_SET:
        return MECS_ERR_INVALID_ARGUMENT
    var pool = hp[].world.sparse_pools()[unsafe_offset=Int(d.sparse_pool_idx)]
    out_view.value()[] = MecsSparseViewC(
        pool.dense_ents_ptr, pool.dense_data_ptr, pool.dense_epoch_ptr, pool.count, UInt32(pool.elem_bytes)
    )
    return MECS_OK


@export("mecs_epoch")
def mecs_epoch(world: WorldArg) abi("C") -> UInt32:
    return open_world(world)[].world.change_epoch if world else UInt32(0)


@export("mecs_advance_epoch")
def mecs_advance_epoch(world: WorldArg) abi("C") -> UInt32:
    return ecs_advance_epoch(open_world(world)[].world) if world else UInt32(0)


@export("mecs_slab_changed_tiles")
def mecs_slab_changed_tiles(
    world: WorldArg, view: Optional[Pointer[MecsSlabViewC, ImmAnyOrigin]], component: UInt32, since_epoch: UInt32
) abi("C") -> UInt64:
    if not world or not view or component >= UInt32(MAX_COMPONENTS):
        return 0
    return changed_tiles(open_world(world)[].world, view.value()[], Int(component), since_epoch)


@export("mecs_slab_mark_changed")
def mecs_slab_mark_changed(
    world: WorldArg, view: Optional[Pointer[MecsSlabViewC, ImmAnyOrigin]], component: UInt32
) abi("C") -> Int32:
    if not world or not view or component >= UInt32(MAX_COMPONENTS):
        return MECS_ERR_INVALID_ARGUMENT
    return mark_changed(open_world(world)[].world, view.value()[], Int(component))


# =========================================================================
# Deferred commands
# =========================================================================
@export("mecs_cmd_reserve")
def mecs_cmd_reserve(world: WorldArg) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    return MECS_OK if ecs_ensure_cmd_buffers(hp[].world, hp[].alloc_fn) else MECS_ERR_OUT_OF_MEMORY


@export("mecs_cmd_push")
def mecs_cmd_push(world: WorldArg, worker: UInt32, command: Optional[Pointer[MecsCommandC, ImmAnyOrigin]]) abi("C") -> Int32:
    if not world or not command:
        return MECS_ERR_INVALID_ARGUMENT
    return push_command(open_world(world)[].world, worker, command.value()[])


@export("mecs_cmd_flush")
def mecs_cmd_flush(world: WorldArg) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    return flush_commands(open_world(world))


# =========================================================================
# Relations and hierarchy
# =========================================================================
@export("mecs_register_relation")
def mecs_register_relation(world: WorldArg, name: Optional[Pointer[UInt8, ImmAnyOrigin]], flags: UInt32) abi("C") -> Int32:
    if not world or not name:
        return MECS_ERR_INVALID_ARGUMENT
    return register_relation(open_world(world), UInt64(Int(name.value())), flags)


@export("mecs_add_relation")
def mecs_add_relation(world: WorldArg, source: UInt64, relation: UInt32, target: UInt64) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    return edit_relation(open_world(world), source, relation, target, False)


@export("mecs_remove_relation")
def mecs_remove_relation(world: WorldArg, source: UInt64, relation: UInt32, target: UInt64) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    return edit_relation(open_world(world), source, relation, target, True)


@export("mecs_has_relation")
def mecs_has_relation(world: WorldArg, source: UInt64, relation: UInt32, target: UInt64) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not ecs_is_alive(hp[].world, source) or not ecs_is_alive(hp[].world, target):
        return MECS_ERR_STALE_HANDLE
    return 1 if ecs_has_relation(hp[].world, source, relation, target) else 0


@export("mecs_query_relation")
def mecs_query_relation(
    world: WorldArg, query: Optional[Pointer[MecsRelationQueryC, ImmAnyOrigin]], out_entities: IdsOut, max_entities: UInt32
) abi("C") -> Int32:
    if not world or not query:
        return MECS_ERR_INVALID_ARGUMENT
    var addr = UInt64(Int(out_entities.value())) if out_entities else UInt64(0)
    return query_relation(open_world(world)[].world, query.value()[], addr, max_entities)


@export("mecs_set_parent")
def mecs_set_parent(world: WorldArg, child: UInt64, parent: UInt64) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    return set_parent(open_world(world), child, parent)


@export("mecs_get_parent")
def mecs_get_parent(world: WorldArg, child: UInt64, out_parent: IdsOut) abi("C") -> Int32:
    if not world or not out_parent:
        return MECS_ERR_INVALID_ARGUMENT
    var hp = open_world(world)
    if not ecs_is_alive(hp[].world, child):
        return MECS_ERR_STALE_HANDLE
    var parent = parent_of(hp[].world, child)
    out_parent.value()[] = parent if parent != 0 else MECS_INVALID_ENTITY
    return MECS_OK


@export("mecs_update_world_positions")
def mecs_update_world_positions(world: WorldArg) abi("C") -> Int32:
    if not world:
        return MECS_ERR_INVALID_ARGUMENT
    update_world_positions(open_world(world)[].world)
    return MECS_OK


# =========================================================================
# Snapshots
# =========================================================================
@export("mecs_snapshot_bytes")
def mecs_snapshot_bytes(world: WorldArg) abi("C") -> UInt64:
    return snapshot_bytes(open_world(world)) if world else UInt64(0)


@export("mecs_snapshot_save")
def mecs_snapshot_save(world: WorldArg, out_buf: BytesIn, buf_bytes: UInt64) abi("C") -> UInt64:
    if not world or not out_buf or buf_bytes == 0:
        return 0
    return snapshot_save(open_world(world)[].world, UInt64(Int(out_buf.value())), buf_bytes)


@export("mecs_snapshot_load")
def mecs_snapshot_load(world: WorldArg, in_buf: BytesIn, buf_bytes: UInt64) abi("C") -> Int32:
    if not world or not in_buf or buf_bytes == 0:
        return MECS_ERR_INVALID_ARGUMENT
    return snapshot_load(open_world(world), UInt64(Int(in_buf.value())), buf_bytes)
