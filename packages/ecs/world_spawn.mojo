from std.bit import pop_count
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from math.vec import TILE_WIDTH, TileF32
from ecs.registry import CompMask256
from ecs.sparse_rel import (
    relation_store_ensure_edge_cap,
    relation_add_pair,
)
from ecs.slab import (
    align_up_64, SLAB_HEADER_BYTES, SLAB_SMALL_BYTES, SLAB_MEDIUM_BYTES, SLAB_LARGE_BYTES,
    CHUNK_TIER_0_TILES, CHUNK_TIER_1_TILES, CHUNK_TIER_2_TILES,
    DIRTY_CH_XFORM, DIRTY_CH_RENDER, DIRTY_CH_EDITOR,
    COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, COMP_RENDER, COMP_HIERARCHY, COMP_DATA,
    COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_VEL_X, COL_VEL_Y, COL_VEL_Z,
    COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_YAW, COL_PACKED_META, COL_GPU_SLOT, COL_DATA_0, INVALID_GPU_SLOT,
    SlabHeader, slab_header, slab_planar_base, slab_col0_block, slab_col_entity_ids,
    slab_col_f32, slab_col_u32, slab_blob_col_addr, slab_mark_row_epoch, slab_mark_all_epochs,
    pack_render_meta,
)
from ecs.slab_ops import cold_slab_zero_row, slab_mark_row_all_slots, slab_mark_all_slots
from ecs.archetype import (
    INVALID_ENTITY, MAX_DEPTH_LEVELS, OBS_ON_ADD, HOOK_MASK_DYN_SENTINEL,
    EntityRecord, Archetype, make_depth_alive, entity_index, entity_generation,
)
from ecs.world_core import (
    EcsWorld, _zero_raw_bytes, ecs_is_alive, _alloc_entity_handle, _release_unused_entity_slot,
    _fire_observers, _fire_observers_comp_id, _fire_comp_lifecycle, _fire_lo_comp_lifecycles,
)
from ecs.world_arena import _find_or_create_archetype_256, _find_or_create_archetype
from ecs.world_chunk import _ensure_cold_slab, _ensure_slab_capacity
from ecs.world_storage import _ensure_relations_init
from ecs.world_hierarchy import _depth_bucket_add
from ecs.planar_views import planar_write_slot_val
from ecs.world_spawn_simd import (
    _write_ents_8wide, _transpose_vec3_aos_to_soa, _spawn_pv_fused_8wide,
    ecs_spawn_batch_planar_1, ecs_spawn_batch_planar_2, ecs_spawn_batch_planar_3,
)


def ecs_spawn_dynamic_archetype_256(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    w0: UInt64,
    w1: UInt64,
    w2: UInt64 = 0,
    w3: UInt64 = 0,
    prefab_pair: UInt64 = 0,
) -> UInt64:
    """Spawns an entity directly into any 256-bit planar + hot-blob + cold-blob archetype."""
    var eid = _alloc_entity_handle(world)
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    var idx = Int(entity_index(eid))
    var gen = entity_generation(eid)
    var arch_idx = _find_or_create_archetype_256(world, w0, w1, w2, w3, prefab_pair)
    if arch_idx < 0:
        _release_unused_entity_slot(world, UInt32(idx))
        return INVALID_ENTITY
    var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn)
    if slab == 0:
        _release_unused_entity_slot(world, UInt32(idx))
        return INVALID_ENTITY
    var hdr = slab_header(slab)
    var h_val = hdr[]
    var row = Int(h_val.entity_count)
    hdr[].entity_count = UInt16(row + 1)
    slab_col_entity_ids(slab)[unsafe_offset=row] = eid

    var p_cols = Int(pop_count(h_val.active_col_mask))
    if p_cols > 0:
        var p_base = Int(slab) + SLAB_HEADER_BYTES + Int(h_val.epoch_col_bytes) + Int(h_val.ent_col_bytes)
        var stride = Int(h_val.col_stride_64) << 6
        for c in range(p_cols):
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=p_base + c * stride)[unsafe_offset=row] = 0
    if (w0 & COMP_RENDER) != 0:
        slab_col_f32(slab, COL_SCALE_X)[unsafe_offset=row] = 1.0
        slab_col_f32(slab, COL_SCALE_Y)[unsafe_offset=row] = 1.0
        slab_col_f32(slab, COL_SCALE_Z)[unsafe_offset=row] = 1.0
        slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row] = pack_render_meta(1)
        slab_col_u32(slab, COL_GPU_SLOT)[unsafe_offset=row] = INVALID_GPU_SLOT

    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var n_blobs = Int(arch_p[].blob_col_count)
    if n_blobs > 0:
        var b_sizes = arch_p[].blob_elem_sizes
        var p_mask = arch_p[].blob_planar_mask
        var layouts = world.comp_planar_layouts()
        var cap = Int(h_val.entity_capacity)
        for b in range(n_blobs):
            var slot_base = slab_blob_col_addr(slab, h_val, b, b_sizes, p_mask)
            if ((p_mask >> UInt32(b)) & 1) != 0:
                var lay = layouts[unsafe_offset=Int(arch_p[].blob_comp_ids[b])]
                var lb = slot_base
                for lk in range(Int(lay.leaf_count)):
                    var lsz = Int(lay.leaf_sizes[lk])
                    _zero_raw_bytes(lb + UInt64(row * lsz), lsz)
                    lb += UInt64(align_up_64(cap * lsz))
            else:
                var eb = Int(b_sizes[b])
                _zero_raw_bytes(slot_base + UInt64(row * eb), eb)
    if h_val.cold_slab_ptr != 0 and arch_p[].cold_blob_col_count > 0:
        cold_slab_zero_row(
            h_val.cold_slab_ptr, Int(h_val.entity_capacity), row,
            Int(arch_p[].cold_blob_col_count), arch_p[].cold_blob_elem_sizes,
        )

    var dirty_ch = (DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR) if (w0 & COMP_RENDER) != 0 else (DIRTY_CH_XFORM | DIRTY_CH_EDITOR)
    slab_mark_row_all_slots(slab, row, world.change_epoch, dirty_ch)
    arch_p[].entity_count += 1
    world.entities()[unsafe_offset=idx] = EntityRecord(
        slab, UInt16(arch_idx), UInt16(row), gen, slab_col0_block(h_val), make_depth_alive(0, 1)
    )
    world.alive_entity_count += 1
    _fire_observers(world, w0, OBS_ON_ADD, eid)
    if (world.comp_hook_mask_lo & w0) != 0:
        _fire_lo_comp_lifecycles(world, w0, OBS_ON_ADD, eid)
    if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
        for b in range(n_blobs):
            _fire_observers_comp_id(world, Int(arch_p[].blob_comp_ids[b]), OBS_ON_ADD, eid)
        for cb in range(Int(arch_p[].cold_blob_col_count)):
            _fire_observers_comp_id(world, Int(arch_p[].cold_blob_comp_ids[cb]), OBS_ON_ADD, eid)
    if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
        for b in range(n_blobs):
            _fire_comp_lifecycle(world, Int(arch_p[].blob_comp_ids[b]), OBS_ON_ADD, eid)
        for cb in range(Int(arch_p[].cold_blob_col_count)):
            _fire_comp_lifecycle(world, Int(arch_p[].cold_blob_comp_ids[cb]), OBS_ON_ADD, eid)
    return eid


@always_inline
def ecs_spawn_dynamic_archetype(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    comp_mask_lo: UInt64,
    comp_mask_hi: UInt64,
    prefab_pair: UInt64 = 0,
) -> UInt64:
    """Backwards-compatible 128-bit wrapper over ecs_spawn_dynamic_archetype_256."""
    return ecs_spawn_dynamic_archetype_256(world, alloc_fn, free_fn, comp_mask_lo, comp_mask_hi, 0, 0, prefab_pair)


def ecs_spawn_batch_dynamic_256(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    count: Int,
    mask: CompMask256,
    out_entities_ptr: UInt64 = 0,
) -> Int:
    """High-throughput zero-initialized bulk spawner for complex 256-bit hot+cold archetypes (512-ent chunks)."""
    if count <= 0:
        return 0
    var arch_idx = _find_or_create_archetype_256(world, mask.w0, mask.w1, mask.w2, mask.w3, 0)
    if arch_idx < 0:
        return 0
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var has_obs = (world.observer_mask & mask.w0) != 0
    var has_hooks = (world.comp_hook_mask_lo & mask.w0) != 0
    var ents = world.entities()
    var out_eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_entities_ptr)) if out_entities_ptr != 0 else Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=64)
    var init_tiles = CHUNK_TIER_2_TILES if count > 64 else (CHUNK_TIER_1_TILES if count > 8 else CHUNK_TIER_0_TILES)
    var init_bytes = SLAB_LARGE_BYTES if count > 56 else SLAB_SMALL_BYTES
    var n_blobs = Int(arch_p[].blob_col_count)
    var b_sizes = arch_p[].blob_elem_sizes
    var c_cols = Int(arch_p[].cold_blob_col_count)
    var c_sizes = arch_p[].cold_blob_elem_sizes
    var spawned = 0

    while spawned < count:
        var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn, init_bytes, init_tiles)
        if slab == 0:
            break
        var hdr = slab_header(slab)
        var h = hdr[]
        var start_row = Int(h.entity_count)
        var avail = Int(h.entity_capacity) - start_row
        var batch = min(count - spawned, avail)
        var col0_blk = slab_col0_block(h)
        var eids_p = slab_col_entity_ids(slab)

        var actual = 0
        if world.free_count == 0:
            var rem_cap = Int(world.max_entities) - Int(world.next_entity_index)
            if batch > rem_cap:
                batch = rem_cap
            if batch <= 0:
                break
            var base_eidx = Int(world.next_entity_index)
            world.next_entity_index = UInt32(base_eidx + batch)
            _write_ents_8wide(
                ents, eids_p, out_eids, out_entities_ptr != 0, slab,
                base_eidx, start_row, spawned, batch, UInt16(arch_idx), col0_blk, make_depth_alive(0, 1),
            )
            actual = batch
        else:
            for k in range(batch):
                var eid = _alloc_entity_handle(world)
                if eid == INVALID_ENTITY:
                    break
                var row = start_row + k
                var eidx = Int(entity_index(eid))
                eids_p[unsafe_offset=row] = eid
                if out_entities_ptr != 0:
                    out_eids[unsafe_offset=spawned + k] = eid
                ents[unsafe_offset=eidx] = EntityRecord(
                    slab, UInt16(arch_idx), UInt16(row), entity_generation(eid), col0_blk, make_depth_alive(0, 1)
                )
                actual += 1
        if actual == 0:
            break

        var p_cols = Int(pop_count(h.active_col_mask))
        if p_cols > 0:
            var p_base = Int(slab) + SLAB_HEADER_BYTES + Int(h.epoch_col_bytes) + Int(h.ent_col_bytes)
            var stride = Int(h.col_stride_64) << 6
            for c in range(p_cols):
                _zero_raw_bytes(UInt64(p_base + c * stride + start_row * 4), actual * 4)
        var has_render = (mask.w0 & COMP_RENDER) != 0
        if has_render:
            var sx = slab_col_f32(slab, COL_SCALE_X)
            var sy = slab_col_f32(slab, COL_SCALE_Y)
            var sz = slab_col_f32(slab, COL_SCALE_Z)
            var pm = slab_col_u32(slab, COL_PACKED_META)
            var gs = slab_col_u32(slab, COL_GPU_SLOT)
            for k in range(actual):
                var r = start_row + k
                sx[unsafe_offset=r] = 1.0
                sy[unsafe_offset=r] = 1.0
                sz[unsafe_offset=r] = 1.0
                pm[unsafe_offset=r] = pack_render_meta(1)
                gs[unsafe_offset=r] = INVALID_GPU_SLOT
        var p_mask = arch_p[].blob_planar_mask
        var layouts = world.comp_planar_layouts()
        var cap = Int(h.entity_capacity)
        for b in range(n_blobs):
            var slot_base = slab_blob_col_addr(slab, h, b, b_sizes, p_mask)
            if ((p_mask >> UInt32(b)) & 1) != 0:
                var lay = layouts[unsafe_offset=Int(arch_p[].blob_comp_ids[b])]
                var lb = slot_base
                for lk in range(Int(lay.leaf_count)):
                    var lsz = Int(lay.leaf_sizes[lk])
                    _zero_raw_bytes(lb + UInt64(start_row * lsz), actual * lsz)
                    lb += UInt64(align_up_64(cap * lsz))
            else:
                var eb = Int(b_sizes[b])
                _zero_raw_bytes(slot_base + UInt64(start_row * eb), actual * eb)
        if h.cold_slab_ptr != 0 and c_cols > 0:
            for k in range(actual):
                cold_slab_zero_row(h.cold_slab_ptr, Int(h.entity_capacity), start_row + k, c_cols, c_sizes)

        hdr[].entity_count = UInt16(start_row + actual)
        var d_ch = (DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR) if has_render else (DIRTY_CH_XFORM | DIRTY_CH_EDITOR)
        slab_mark_all_slots(slab, start_row + actual, world.change_epoch, d_ch)
        arch_p[].entity_count += UInt32(actual)
        world.alive_entity_count += UInt32(actual)
        if has_obs or has_hooks:
            for k in range(actual):
                var ek = eids_p[unsafe_offset=start_row + k]
                if has_obs:
                    _fire_observers(world, mask.w0, OBS_ON_ADD, ek)
                if has_hooks:
                    _fire_lo_comp_lifecycles(world, mask.w0, OBS_ON_ADD, ek)
        spawned += actual
    return spawned


def ecs_spawn_archetype(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    comp_mask: UInt64,
    prefab_pair: UInt64,
    parent_entity: UInt64,
    lx: Float32,
    ly: Float32,
    lz: Float32,
    vx: Float32 = 0.0,
    vy: Float32 = 0.0,
    vz: Float32 = 0.0,
    sx: Float32 = 1.0,
    sy: Float32 = 1.0,
    sz: Float32 = 1.0,
    yaw: Float32 = 0.0,
    material_id: UInt32 = 1,
    data0: Float32 = 0.0,
    mesh_asset_id: UInt32 = 0,
) -> UInt64:
    """General-purpose O(1) spawn into any compact per-archetype slab."""
    var depth = 0
    var valid_parent = (comp_mask & COMP_HIERARCHY) != 0 and ecs_is_alive(world, parent_entity)
    if valid_parent:
        depth = world.entities()[unsafe_offset=Int(entity_index(parent_entity))].depth() + 1
        if depth >= MAX_DEPTH_LEVELS:
            return INVALID_ENTITY

    var eid = _alloc_entity_handle(world)
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    var idx = Int(entity_index(eid))
    var gen = entity_generation(eid)

    var arch_idx = _find_or_create_archetype(world, comp_mask, prefab_pair)
    if arch_idx < 0:
        _release_unused_entity_slot(world, UInt32(idx))
        return INVALID_ENTITY

    var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn)
    if slab == 0:
        _release_unused_entity_slot(world, UInt32(idx))
        return INVALID_ENTITY

    var hdr = slab_header(slab)
    var h_val = hdr[]
    var row = Int(h_val.entity_count)
    hdr[].entity_count = UInt16(row + 1)
    slab_col_entity_ids(slab)[unsafe_offset=row] = eid
    var col0_blk = slab_col0_block(h_val)

    if (comp_mask & COMP_TRANSFORM) != 0:
        slab_col_f32(slab, COL_LOCAL_X)[unsafe_offset=row] = lx
        slab_col_f32(slab, COL_LOCAL_Y)[unsafe_offset=row] = ly
        slab_col_f32(slab, COL_LOCAL_Z)[unsafe_offset=row] = lz
    if (comp_mask & COMP_VELOCITY) != 0:
        slab_col_f32(slab, COL_VEL_X)[unsafe_offset=row] = vx
        slab_col_f32(slab, COL_VEL_Y)[unsafe_offset=row] = vy
        slab_col_f32(slab, COL_VEL_Z)[unsafe_offset=row] = vz
    if (comp_mask & COMP_WORLD) != 0:
        slab_col_f32(slab, COL_WORLD_X)[unsafe_offset=row] = lx
        slab_col_f32(slab, COL_WORLD_Y)[unsafe_offset=row] = ly
        slab_col_f32(slab, COL_WORLD_Z)[unsafe_offset=row] = lz
    if (comp_mask & COMP_RENDER) != 0:
        slab_col_f32(slab, COL_SCALE_X)[unsafe_offset=row] = sx
        slab_col_f32(slab, COL_SCALE_Y)[unsafe_offset=row] = sy
        slab_col_f32(slab, COL_SCALE_Z)[unsafe_offset=row] = sz
        slab_col_f32(slab, COL_YAW)[unsafe_offset=row] = yaw
        slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row] = pack_render_meta(material_id, mesh_asset_id)
        slab_col_u32(slab, COL_GPU_SLOT)[unsafe_offset=row] = INVALID_GPU_SLOT
    if (comp_mask & COMP_DATA) != 0:
        slab_col_f32(slab, COL_DATA_0)[unsafe_offset=row] = data0

    var dirty_ch = (DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR) if (comp_mask & COMP_RENDER) != 0 else (DIRTY_CH_XFORM | DIRTY_CH_EDITOR)
    slab_mark_row_epoch(slab, row, world.change_epoch, dirty_ch)

    var arch_p = Pointer[Archetype, MutUntrackedOrigin](
        unsafe_from_address=Int(world.archetypes()) + arch_idx * size_of[Archetype]()
    )
    arch_p[].entity_count += 1

    var ents = world.entities()
    if (comp_mask & COMP_HIERARCHY) != 0:
        var p_slab: UInt64 = 0
        var p_row: UInt16 = 0
        if valid_parent:
            var prec = ents[unsafe_offset=Int(entity_index(parent_entity))]
            p_slab = prec.slab_ptr
            p_row = prec.row_in_slab
        var ws = _depth_bucket_add(
            world, alloc_fn, free_fn, eid, parent_entity if valid_parent else INVALID_ENTITY,
            slab, UInt16(row), p_slab, p_row, depth,
        )
        if world.wave_slots_ptr != 0:
            world.wave_slots()[unsafe_offset=idx] = UInt32(ws + 1) if ws >= 0 else UInt32(0)
        if valid_parent and _ensure_relations_init(world, alloc_fn, free_fn):
            if world.relations.free_edge_head < 0 and world.relations.edge_used >= world.relations.edge_cap:
                _ = relation_store_ensure_edge_cap(world.relations, alloc_fn, free_fn)
            _ = relation_add_pair(world.relations, eid, world.childof_rel_id, parent_entity)

    ents[unsafe_offset=idx] = EntityRecord(
        slab, UInt16(arch_idx), UInt16(row), gen, col0_blk, make_depth_alive(depth, 1)
    )
    world.alive_entity_count += 1
    _fire_observers(world, comp_mask, OBS_ON_ADD, eid)
    if (world.comp_hook_mask_lo & comp_mask) != 0:
        _fire_lo_comp_lifecycles(world, comp_mask, OBS_ON_ADD, eid)
    return eid


def ecs_spawn_batch_from_buffers(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    count: Int,
    comp_mask: UInt64,
    pos_aos_ptr: UInt64,
    vel_aos_ptr: UInt64,
    out_entities_ptr: UInt64,
) -> Int:
    """
    Bulk external-buffer spawner:
    ingests external AoS Float32[count * 3] position & velocity buffers from RAM,
    transposes them into 64B-aligned planar W=8 slabs, writes handles to out_entities_ptr,
    marks O(1) uniform_epoch, and fires OBS_ON_ADD if observers are registered.
    """
    var arch_idx = _find_or_create_archetype(world, comp_mask, 0)
    if arch_idx < 0:
        return 0
    var has_pos_in = (comp_mask & COMP_TRANSFORM) != 0 and pos_aos_ptr != 0
    var has_vel = (comp_mask & COMP_VELOCITY) != 0 and vel_aos_ptr != 0
    var has_world = (comp_mask & COMP_WORLD) != 0
    var has_render = (comp_mask & COMP_RENDER) != 0
    var has_data = (comp_mask & COMP_DATA) != 0
    var ents = world.entities()
    var arch_p = Pointer[Archetype, MutUntrackedOrigin](
        unsafe_from_address=Int(world.archetypes()) + arch_idx * size_of[Archetype]()
    )
    var has_obs = (world.observer_mask & comp_mask) != 0
    var has_hooks = (world.comp_hook_mask_lo & comp_mask) != 0
    var pos_in = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pos_aos_ptr)) if pos_aos_ptr != 0 else Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var vel_in = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(vel_aos_ptr)) if vel_aos_ptr != 0 else Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var out_eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_entities_ptr)) if out_entities_ptr != 0 else Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=64)
    var init_tier = SLAB_LARGE_BYTES if count > 56 else SLAB_SMALL_BYTES
    var can_fuse_pv = has_pos_in and has_vel and out_entities_ptr != 0 and not has_world and not has_render and not has_data
    var spawned = 0

    while spawned < count:
        var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn, init_tier)
        if slab == 0:
            break
        var hdr = slab_header(slab)
        var h = hdr[]
        var start_row = Int(h.entity_count)
        var avail = Int(h.entity_capacity) - start_row
        var batch = min(count - spawned, avail)
        var col0_blk = slab_col0_block(h)
        var eids_p = slab_col_entity_ids(slab)
        var fast_pv = (h.active_col_mask & 0x3F) == 0x3F
        var p_base = slab_planar_base(slab, h)
        var p_st = Int(h.col_stride_64) << 6

        if world.free_count == 0 and can_fuse_pv and fast_pv:
            var rem_cap = Int(world.max_entities) - Int(world.next_entity_index)
            if batch > rem_cap:
                batch = rem_cap
            if batch <= 0:
                break
            var base_eidx = Int(world.next_entity_index)
            world.next_entity_index = UInt32(base_eidx + batch)
            _spawn_pv_fused_8wide(
                ents, eids_p, out_eids, pos_in, vel_in, slab, p_base, p_st,
                base_eidx, start_row, spawned, batch, UInt16(arch_idx), col0_blk, make_depth_alive(0, 1),
            )
        else:
            if world.free_count == 0:
                var rem_cap = Int(world.max_entities) - Int(world.next_entity_index)
                if batch > rem_cap:
                    batch = rem_cap
                if batch <= 0:
                    break
                var base_eidx = Int(world.next_entity_index)
                world.next_entity_index = UInt32(base_eidx + batch)
                _write_ents_8wide(
                    ents, eids_p, out_eids, out_entities_ptr != 0, slab,
                    base_eidx, start_row, spawned, batch, UInt16(arch_idx), col0_blk, make_depth_alive(0, 1),
                )
            else:
                for k in range(batch):
                    var eid = _alloc_entity_handle(world)
                    if eid == INVALID_ENTITY:
                        batch = k
                        break
                    var row = start_row + k
                    var eidx = Int(entity_index(eid))
                    eids_p[unsafe_offset=row] = eid
                    if out_entities_ptr != 0:
                        out_eids[unsafe_offset=spawned + k] = eid
                    ents[unsafe_offset=eidx] = EntityRecord(
                        slab, UInt16(arch_idx), UInt16(row), entity_generation(eid), col0_blk, make_depth_alive(0, 1)
                    )
            if has_pos_in:
                var lx_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base) if fast_pv else slab_col_f32(slab, COL_LOCAL_X)
                var ly_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st) if fast_pv else slab_col_f32(slab, COL_LOCAL_Y)
                var lz_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 2) if fast_pv else slab_col_f32(slab, COL_LOCAL_Z)
                _transpose_vec3_aos_to_soa(pos_in, lx_p, ly_p, lz_p, spawned * 3, start_row, batch)
            if has_vel:
                var vx_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 3) if fast_pv else slab_col_f32(slab, COL_VEL_X)
                var vy_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 4) if fast_pv else slab_col_f32(slab, COL_VEL_Y)
                var vz_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 5) if fast_pv else slab_col_f32(slab, COL_VEL_Z)
                _transpose_vec3_aos_to_soa(vel_in, vx_p, vy_p, vz_p, spawned * 3, start_row, batch)
            if has_world and (comp_mask & COMP_TRANSFORM) != 0:
                var lx_p = slab_col_f32(slab, COL_LOCAL_X)
                var ly_p = slab_col_f32(slab, COL_LOCAL_Y)
                var lz_p = slab_col_f32(slab, COL_LOCAL_Z)
                var wx_p = slab_col_f32(slab, COL_WORLD_X)
                var wy_p = slab_col_f32(slab, COL_WORLD_Y)
                var wz_p = slab_col_f32(slab, COL_WORLD_Z)
                var kw = 0
                while kw + 8 <= batch:
                    var r = start_row + kw
                    wx_p.unsafe_store(r, lx_p.unsafe_load[width=8](r))
                    wy_p.unsafe_store(r, ly_p.unsafe_load[width=8](r))
                    wz_p.unsafe_store(r, lz_p.unsafe_load[width=8](r))
                    kw += 8
                while kw < batch:
                    var r = start_row + kw
                    wx_p[unsafe_offset=r] = lx_p[unsafe_offset=r]
                    wy_p[unsafe_offset=r] = ly_p[unsafe_offset=r]
                    wz_p[unsafe_offset=r] = lz_p[unsafe_offset=r]
                    kw += 1
            if has_render:
                var sx = slab_col_f32(slab, COL_SCALE_X)
                var sy = slab_col_f32(slab, COL_SCALE_Y)
                var sz = slab_col_f32(slab, COL_SCALE_Z)
                var yw = slab_col_f32(slab, COL_YAW)
                var pm = slab_col_u32(slab, COL_PACKED_META)
                var gs = slab_col_u32(slab, COL_GPU_SLOT)
                for k in range(batch):
                    var r = start_row + k
                    sx[unsafe_offset=r] = 1.0
                    sy[unsafe_offset=r] = 1.0
                    sz[unsafe_offset=r] = 1.0
                    yw[unsafe_offset=r] = 0.0
                    pm[unsafe_offset=r] = pack_render_meta(1)
                    gs[unsafe_offset=r] = INVALID_GPU_SLOT
            if has_data:
                var d_p = slab_col_f32(slab, COL_DATA_0)
                for k in range(batch):
                    d_p[unsafe_offset=start_row + k] = 1.0

        hdr[].entity_count = UInt16(start_row + batch)
        var d_ch = (DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR) if has_render else (DIRTY_CH_XFORM | DIRTY_CH_EDITOR)
        slab_mark_all_epochs(slab, start_row + batch, world.change_epoch, d_ch)
        arch_p[].entity_count += UInt32(batch)
        world.alive_entity_count += UInt32(batch)
        if has_obs or has_hooks:
            for k in range(batch):
                var ek = eids_p[unsafe_offset=start_row + k]
                if has_obs:
                    _fire_observers(world, comp_mask, OBS_ON_ADD, ek)
                if has_hooks:
                    _fire_lo_comp_lifecycles(world, comp_mask, OBS_ON_ADD, ek)
        spawned += batch
        if batch == 0:
            break
    return spawned


def ecs_spawn_batch_pos_vel(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    count: Int, comp_mask: UInt64, vx: Float32, vy: Float32, vz: Float32, mut out_first_id: UInt64,
) -> Int:
    """Convenience bulk spawner for internal tests & scene generation."""
    var spawned = ecs_spawn_batch_from_buffers(world, alloc_fn, free_fn, count, comp_mask, 0, 0, 0)
    if spawned <= 0:
        return 0
    var arch_idx = _find_or_create_archetype(world, comp_mask, 0)
    var cur = world.archetypes()[unsafe_offset=arch_idx].head_slab_ptr
    var g = 0
    var has_vel = (comp_mask & COMP_VELOCITY) != 0
    var has_world = (comp_mask & COMP_WORLD) != 0
    while cur != 0:
        var hdr = slab_header(cur)
        var n_ent = Int(hdr[].entity_count)
        if g == 0 and n_ent > 0:
            out_first_id = slab_col_entity_ids(cur)[unsafe_offset=0]
        var lx = slab_col_f32(cur, COL_LOCAL_X)
        var ly = slab_col_f32(cur, COL_LOCAL_Y)
        var lz = slab_col_f32(cur, COL_LOCAL_Z)
        for r in range(n_ent):
            var fi = Float32(g + r)
            lx[unsafe_offset=r] = fi * 0.01
            ly[unsafe_offset=r] = fi * 0.02
            lz[unsafe_offset=r] = fi * 0.03
        if has_vel:
            var vxp = slab_col_f32(cur, COL_VEL_X)
            var vyp = slab_col_f32(cur, COL_VEL_Y)
            var vzp = slab_col_f32(cur, COL_VEL_Z)
            for r in range(n_ent):
                vxp[unsafe_offset=r] = vx
                vyp[unsafe_offset=r] = vy
                vzp[unsafe_offset=r] = vz
        if has_world:
            var wx = slab_col_f32(cur, COL_WORLD_X)
            var wy = slab_col_f32(cur, COL_WORLD_Y)
            var wz = slab_col_f32(cur, COL_WORLD_Z)
            for r in range(n_ent):
                wx[unsafe_offset=r] = lx[unsafe_offset=r]
                wy[unsafe_offset=r] = ly[unsafe_offset=r]
                wz[unsafe_offset=r] = lz[unsafe_offset=r]
        g += n_ent
        cur = hdr[].next_slab_ptr
    return spawned


# =========================================================================
# First-Class Planar SoA Typed Single Spawners (Cached Arch + Direct Write)
# =========================================================================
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
        slab, UInt16(arch_idx), UInt16(row), entity_generation(eid), UInt8(col0_bytes >> 6), make_depth_alive(0, 1)
    )
    world.alive_entity_count += 1
    if ((world.observer_mask | world.comp_hook_mask_lo) & HOOK_MASK_DYN_SENTINEL) != 0:
        if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
            for b in range(Int(arch_p[].blob_col_count)):
                _fire_observers_comp_id(world, Int(arch_p[].blob_comp_ids[b]), OBS_ON_ADD, eid)
        if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
            for b in range(Int(arch_p[].blob_col_count)):
                _fire_comp_lifecycle(world, Int(arch_p[].blob_comp_ids[b]), OBS_ON_ADD, eid)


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
