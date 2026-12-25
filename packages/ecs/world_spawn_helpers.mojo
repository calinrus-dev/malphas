"""Typed single-entity planar SoA spawners: cached archetype and direct slot writes."""

from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import CompMask256
from ecs.slab import SLAB_HEADER_BYTES, slab_header, slab_col_entity_ids
from ecs.slab_ops import slab_mark_row_all_slots
from ecs.archetype import INVALID_ENTITY, OBS_ON_ADD, EntityRecord, Archetype, make_depth_alive, entity_index
from ecs.world_core import (
    EcsWorld, _alloc_entity_handle, _release_unused_entity_slot, _fire_entity_callbacks, _has_callbacks,
)
from ecs.world_arena import _find_or_create_archetype_256
from ecs.world_chunk import _ensure_slab_capacity
from ecs.planar_views import planar_write_slot_val


@always_inline
def ecs_resolve_archetype_256(mut world: EcsWorld, mask: CompMask256, prefab_pair: UInt64 = 0) -> Int:
    """Resolves or creates a 256-bit archetype index once for cached spawners."""
    return _find_or_create_archetype_256(world, mask.w0, mask.w1, mask.w2, mask.w3, prefab_pair)


@always_inline
def _spawn_planar_alloc_arch(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, arch_idx: Int,
    mut out_slab: UInt64, mut out_row: Int,
) -> UInt64:
    var eid = _alloc_entity_handle(world)
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var slab = arch_p[].tail_slab_ptr
    if slab == 0 or slab_header(slab)[].entity_count >= slab_header(slab)[].entity_capacity:
        slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn)
        if slab == 0:
            _release_unused_entity_slot(world, entity_index(eid))
            return INVALID_ENTITY
    var hdr_p = slab_header(slab)
    var row = Int(hdr_p[].entity_count)
    hdr_p[].entity_count = UInt16(row + 1)
    slab_col_entity_ids(slab)[unsafe_offset=row] = eid
    out_slab = slab; out_row = row
    return eid


@always_inline
def _spawn_planar_commit_arch(
    mut world: EcsWorld, arch_idx: Int, arch_p: Pointer[Archetype, MutUntrackedOrigin],
    slab: UInt64, col0_bytes: Int, row: Int, eid: UInt64,
):
    slab_mark_row_all_slots(slab, row, world.change_epoch)
    arch_p[].entity_count += 1
    world.entities()[unsafe_offset=Int(entity_index(eid))] = EntityRecord(
        slab, UInt16(arch_idx), UInt16(row), UInt16(0), UInt8(col0_bytes >> 6), make_depth_alive(0, 1)
    )
    world.alive_entity_count += 1
    if _has_callbacks(world, arch_p[].mask256()):
        _fire_entity_callbacks(world, arch_p[].mask256(), OBS_ON_ADD, eid)


@always_inline
def ecs_spawn_planar_arch_0(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, arch_idx: Int,
) -> UInt64:
    """Cached-archetype O(1) spawn for empty or ZST-tag-only archetypes."""
    var slab: UInt64 = 0; var row = 0
    var eid = _spawn_planar_alloc_arch(world, alloc_fn, free_fn, arch_idx, slab, row)
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    var hdr_p = slab_header(slab)
    var col0_bytes = SLAB_HEADER_BYTES + Int(hdr_p[].epoch_col_bytes) + Int(hdr_p[].ent_col_bytes)
    _spawn_planar_commit_arch(world, arch_idx, world.archetypes().unsafe_offset(arch_idx), slab, col0_bytes, row, eid)
    return eid


@always_inline
def ecs_spawn_planar_arch_1[T1: Copyable & Deinitable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, arch_idx: Int, slot1: Int, v1: T1,
) -> UInt64:
    """Cached-archetype O(1) spawn for 1 planar struct (plus any ZST tags baked into arch_idx)."""
    var slab: UInt64 = 0; var row = 0
    var eid = _spawn_planar_alloc_arch(world, alloc_fn, free_fn, arch_idx, slab, row)
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    var hdr_p = slab_header(slab); var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var col0_bytes = SLAB_HEADER_BYTES + Int(hdr_p[].epoch_col_bytes) + Int(hdr_p[].ent_col_bytes)
    var stride_4b = Int(hdr_p[].col_stride_64) << 6
    planar_write_slot_val[T1](v1, slab, hdr_p, arch_p, slot1, stride_4b, col0_bytes, row)
    _spawn_planar_commit_arch(world, arch_idx, arch_p, slab, col0_bytes, row, eid)
    return eid


@always_inline
def ecs_spawn_planar_arch_2[T1: Copyable & Deinitable, T2: Copyable & Deinitable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    arch_idx: Int, slot1: Int, v1: T1, slot2: Int, v2: T2,
) -> UInt64:
    """Cached-archetype O(1) spawn for 2 planar structs (plus any ZST tags baked into arch_idx)."""
    var slab: UInt64 = 0; var row = 0
    var eid = _spawn_planar_alloc_arch(world, alloc_fn, free_fn, arch_idx, slab, row)
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    var hdr_p = slab_header(slab); var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var col0_bytes = SLAB_HEADER_BYTES + Int(hdr_p[].epoch_col_bytes) + Int(hdr_p[].ent_col_bytes)
    var stride_4b = Int(hdr_p[].col_stride_64) << 6
    planar_write_slot_val[T1](v1, slab, hdr_p, arch_p, slot1, stride_4b, col0_bytes, row)
    planar_write_slot_val[T2](v2, slab, hdr_p, arch_p, slot2, stride_4b, col0_bytes, row)
    _spawn_planar_commit_arch(world, arch_idx, arch_p, slab, col0_bytes, row, eid)
    return eid


@always_inline
def ecs_spawn_planar_arch_3[T1: Copyable & Deinitable, T2: Copyable & Deinitable, T3: Copyable & Deinitable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    arch_idx: Int, slot1: Int, v1: T1, slot2: Int, v2: T2, slot3: Int, v3: T3,
) -> UInt64:
    """Cached-archetype O(1) spawn for 3 planar structs (plus any ZST tags baked into arch_idx)."""
    var slab: UInt64 = 0; var row = 0
    var eid = _spawn_planar_alloc_arch(world, alloc_fn, free_fn, arch_idx, slab, row)
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    var hdr_p = slab_header(slab); var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var col0_bytes = SLAB_HEADER_BYTES + Int(hdr_p[].epoch_col_bytes) + Int(hdr_p[].ent_col_bytes)
    var stride_4b = Int(hdr_p[].col_stride_64) << 6
    planar_write_slot_val[T1](v1, slab, hdr_p, arch_p, slot1, stride_4b, col0_bytes, row)
    planar_write_slot_val[T2](v2, slab, hdr_p, arch_p, slot2, stride_4b, col0_bytes, row)
    planar_write_slot_val[T3](v3, slab, hdr_p, arch_p, slot3, stride_4b, col0_bytes, row)
    _spawn_planar_commit_arch(world, arch_idx, arch_p, slab, col0_bytes, row, eid)
    return eid


@always_inline
def ecs_spawn_planar_1[T1: Copyable & Deinitable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    cid1: Int, v1: T1, extra_mask: CompMask256 = CompMask256.zero(),
) -> UInt64:
    """Single-shot O(1) spawn for 1 STORAGE_TABLE_PLANAR_SOA user struct (zero double-write)."""
    var arch_idx = ecs_resolve_archetype_256(world, extra_mask.with_bit(cid1))
    if arch_idx < 0:
        return INVALID_ENTITY
    var slot1 = world.archetypes().unsafe_offset(arch_idx)[].find_blob_slot(UInt8(cid1))
    return ecs_spawn_planar_arch_1[T1](world, alloc_fn, free_fn, arch_idx, slot1, v1)


@always_inline
def ecs_spawn_planar_2[T1: Copyable & Deinitable, T2: Copyable & Deinitable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    cid1: Int, v1: T1, cid2: Int, v2: T2, extra_mask: CompMask256 = CompMask256.zero(),
) -> UInt64:
    """Single-shot O(1) spawn for 2 STORAGE_TABLE_PLANAR_SOA user structs."""
    var arch_idx = ecs_resolve_archetype_256(world, extra_mask.with_bit(cid1).with_bit(cid2))
    if arch_idx < 0:
        return INVALID_ENTITY
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    return ecs_spawn_planar_arch_2[T1, T2](
        world, alloc_fn, free_fn, arch_idx,
        arch_p[].find_blob_slot(UInt8(cid1)), v1,
        arch_p[].find_blob_slot(UInt8(cid2)), v2,
    )


@always_inline
def ecs_spawn_planar_3[
    T1: Copyable & Deinitable, T2: Copyable & Deinitable, T3: Copyable & Deinitable
](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    cid1: Int, v1: T1, cid2: Int, v2: T2, cid3: Int, v3: T3,
    extra_mask: CompMask256 = CompMask256.zero(),
) -> UInt64:
    """Single-shot O(1) spawn for 3 STORAGE_TABLE_PLANAR_SOA user structs."""
    var arch_idx = ecs_resolve_archetype_256(world, extra_mask.with_bit(cid1).with_bit(cid2).with_bit(cid3))
    if arch_idx < 0:
        return INVALID_ENTITY
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    return ecs_spawn_planar_arch_3[T1, T2, T3](
        world, alloc_fn, free_fn, arch_idx,
        arch_p[].find_blob_slot(UInt8(cid1)), v1,
        arch_p[].find_blob_slot(UInt8(cid2)), v2,
        arch_p[].find_blob_slot(UInt8(cid3)), v3,
    )
