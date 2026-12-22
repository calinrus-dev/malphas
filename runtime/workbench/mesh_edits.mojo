"""Identity-preserving mesh changes and single-object copies for the command bus."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import (
    COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_YAW, COL_PACKED_META, COL_VEL_X, COL_VEL_Y, COL_VEL_Z, COL_DATA_0,
    COMP_VELOCITY, COMP_DATA, COMP_RENDER, slab_col_f32, slab_col_u32, slab_header,
    slab_has_col, unpack_material_id, unpack_mesh_asset_id,
)
from ecs.world import ecs_is_alive, ecs_spawn_archetype, ecs_query_relation_targets
from scene.scene_refs import ecs_get_authored_mesh, ecs_set_authored_mesh
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState
from workbench.mesh_sources import change_mesh, object_mesh
from workbench.undo import undo_push

comptime CMD_REPLACE_MESH: UInt16 = 47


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


def _cmd_duplicate_entity(mut state: EditorWorldState, src: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> UInt64:
    if not ecs_is_alive(state.ecs, src):
        return INVALID_ENTITY
    var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(src))]
    var arch = state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var hdr = slab_header(rec.slab_ptr)[]
    var r = Int(rec.row_in_slab)
    var par_arr = Array[UInt64, 2](fill=INVALID_ENTITY)
    var par_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(par_arr.unsafe_ptr()))
    var parent = INVALID_ENTITY
    if state.ecs.childof_rel_id != 0 and ecs_query_relation_targets(state.ecs, src, state.ecs.childof_rel_id, par_ptr, 2) > 0:
        if ecs_is_alive(state.ecs, par_ptr[unsafe_offset=0]):
            parent = par_ptr[unsafe_offset=0]
    _ = par_arr.unsafe_ptr()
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
        state.ecs, alloc_fn, free_fn, arch.comp_mask, arch.prefab_pair, parent,
        lx + Float32(0.65), ly, lz, vx, vy, vz, sx, sy, sz, yaw, mat, d0, mesh_id,
    )
    var authored = ecs_get_authored_mesh(state.ecs, src)
    if clone != INVALID_ENTITY and authored != 0:
        _ = ecs_set_authored_mesh(state.ecs, alloc_fn, free_fn, clone, authored)
    return clone
