"""Identity-preserving mesh changes and single-object copies for the command bus."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import (
    COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_YAW, COL_PACKED_META, COL_VEL_X, COL_VEL_Y, COL_VEL_Z, COL_DATA_0,
    COMP_VELOCITY, COMP_DATA, COMP_RENDER, slab_col_f32, slab_col_u32, slab_header,
    slab_has_col, unpack_material_id, unpack_mesh_asset_id,
)
from ecs.world import ecs_get_planar_leaf_ptr, ecs_spawn_archetype
from ecs.world_core import _copy_raw_bytes
from ecs.world_mutate import ecs_get_dynamic_blob, ecs_set_dynamic_blob
from ecs.world_rotation import _parent_of
from ecs.world_storage import ecs_get_sparse_component, ecs_set_sparse_component
from scene.scene_components import rhi_lookup_scene_comp_ids
from scene.scene_refs import ecs_get_authored_mesh, ecs_set_authored_mesh
from workbench.command_types import CMD_REPLACE_MESH
from workbench.joints import shift_joint
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState
from workbench.mesh_sources import change_mesh, object_mesh
from workbench.undo import undo_push


def replace_mesh(
    mut state: EditorWorldState, eid: UInt64, kind: UInt32, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    if state.mode != EDITOR_MODE_EDIT or not state.meshes.published or not state.meshes.available(kind):
        return False
    var before = object_mesh(state.ecs, eid)
    var before_kind = ecs_get_authored_mesh(state.ecs, eid)
    var after = Int(state.meshes.slots[Int(kind) - 1])
    if before == after or not change_mesh(state.ecs, eid, after):
        return False
    _ = ecs_set_authored_mesh(state.ecs, alloc_fn, free_fn, eid, kind)
    if not undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0, CMD_REPLACE_MESH):
        _ = change_mesh(state.ecs, eid, before)
        if before_kind != 0:
            _ = ecs_set_authored_mesh(state.ecs, alloc_fn, free_fn, eid, before_kind)
        return False
    state.layout_dirty = 1
    return True


def _copy_registered_components(
    mut world: World, src: UInt64, dst: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """Copies light, material, camera and every other component with an ID from 64 on. A spawn sets only the first 64.
    A scene has one Environment, so the copy gets none."""
    var env_cid = rhi_lookup_scene_comp_ids(world).env_cid
    ref raw = world.raw_mut()
    for cid in range(64, Int(raw.comp_count)):
        var size = Int(raw.comp_descs()[unsafe_offset=cid].size_bytes)
        # Attach first: it moves the row of the copy, and a sparse pool that grows moves the source.
        if ecs_get_sparse_component(raw, src, cid) != 0:
            if ecs_set_sparse_component(raw, alloc_fn, free_fn, dst, cid, 0):
                _copy_raw_bytes(
                    ecs_get_sparse_component(raw, dst, cid), ecs_get_sparse_component(raw, src, cid), size
                )
            continue
        var arch = raw.entities()[unsafe_offset=Int(entity_index(src))].archetype_idx
        if cid == env_cid or not raw.archetypes()[unsafe_offset=Int(arch)].mask256().has(cid):
            continue
        if not ecs_set_dynamic_blob(raw, alloc_fn, free_fn, dst, cid, 0, 0):
            continue
        var layout = raw.comp_planar_layouts()[unsafe_offset=cid]
        if ecs_get_planar_leaf_ptr(raw, src, cid, 0) != 0:
            for leaf in range(Int(layout.leaf_count)):
                _copy_raw_bytes(
                    ecs_get_planar_leaf_ptr(raw, dst, cid, leaf), ecs_get_planar_leaf_ptr(raw, src, cid, leaf),
                    Int(layout.leaf_sizes[leaf]),
                )
        else:
            var stored = ecs_get_dynamic_blob(raw, src, cid)
            # A cold column has no memory before the first write to its slab. The copy already reads as zero.
            if stored != 0:
                _copy_raw_bytes(ecs_get_dynamic_blob(raw, dst, cid), stored, size)


def _cmd_duplicate_entity(mut state: EditorWorldState, src: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> UInt64:
    if not state.ecs.is_alive(Entity.from_raw(src)):
        return INVALID_ENTITY
    var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(src))]
    var arch = state.ecs.raw().archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var hdr = slab_header(rec.slab_ptr)[]
    var r = Int(rec.row_in_slab)
    var parent = _parent_of(state.ecs.raw(), src)
    var lx = slab_col_f32(rec.slab_ptr, COL_LOCAL_X)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_X) else Float32(0.0)
    var ly = slab_col_f32(rec.slab_ptr, COL_LOCAL_Y)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_Y) else Float32(0.0)
    var lz = slab_col_f32(rec.slab_ptr, COL_LOCAL_Z)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_Z) else Float32(0.0)
    var vx = slab_col_f32(rec.slab_ptr, COL_VEL_X)[unsafe_offset=r] if (hdr.comp_mask & COMP_VELOCITY) != 0 else Float32(0.0)
    var vy = slab_col_f32(rec.slab_ptr, COL_VEL_Y)[unsafe_offset=r] if (hdr.comp_mask & COMP_VELOCITY) != 0 else Float32(0.0)
    var vz = slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=r] if (hdr.comp_mask & COMP_VELOCITY) != 0 else Float32(0.0)
    var sx = slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(1.0)
    var sy = slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(1.0)
    var sz = slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(1.0)
    var yaw = slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(0.0)
    var meta_raw = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else UInt32(1)
    var mat = unpack_material_id(meta_raw)
    var mesh_id = unpack_mesh_asset_id(meta_raw)
    var d0 = slab_col_f32(rec.slab_ptr, COL_DATA_0)[unsafe_offset=r] if (hdr.comp_mask & COMP_DATA) != 0 else Float32(0.0)
    var clone = ecs_spawn_archetype(
        state.ecs.raw_mut(), alloc_fn, free_fn, arch.comp_mask, arch.prefab_pair, parent,
        lx + Float32(0.65), ly, lz, vx, vy, vz, sx, sy, sz, yaw, mat, d0, mesh_id,
    )
    if clone != INVALID_ENTITY:
        _copy_registered_components(state.ecs, src, clone, alloc_fn, free_fn)
        shift_joint(state.ecs, src, clone)
    return clone
