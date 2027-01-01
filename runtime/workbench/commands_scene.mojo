"""Scene entity, transform, hierarchy, material, and property command handlers."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id, pair_target_id
from ecs.registry import DTYPE_F32, FIELD_FLAG_UI_READONLY
from ecs.slab import (
    COL_PACKED_META,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COMP_DATA,
    COMP_DISABLED,
    COMP_PREFAB,
    COMP_RENDER,
    COMP_VELOCITY,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_col_u32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
    unpack_material_id,
)
from ecs.world import (
    ecs_frame,
    ecs_get_component_field_range,
    ecs_get_telemetry,
    ecs_parent_frame,
    ecs_propagate_waves,
    ecs_set_local_pos,
    ecs_transition_component,
)
from math.xform import Quat
from scene.scene_components import (
    LIGHT_FLAG_CAST_SHADOWS,
    LIGHT_FLAG_ENABLED,
    ecs_spawn_primitive,
    rhi_lookup_scene_comp_ids,
    rhi_register_scene_components,
)
from scene.scene_prefabs import scene_spawn_from_prefab
from scene.scene_refs import ecs_bind_role, ecs_set_authored_mesh, ecs_unbind_role
from scene.scene_state import scene_root
from sim_runtime import sim_sync_skins
from workbench.arrange import arrange_selection
from workbench.command_types import (
    CMD_ALIGN,
    CMD_ATTACH_SCENE_COMP,
    CMD_BIND_ROLE,
    CMD_CYCLE_MATERIAL,
    CMD_DELETE,
    CMD_DISTRIBUTE,
    CMD_DUPLICATE,
    CMD_ERR_FAILED,
    CMD_ERR_HISTORY,
    CMD_ERR_INVALID_ENTITY,
    CMD_ERR_NON_FINITE,
    CMD_FLAG_HAS_SCALE,
    CMD_FLAG_HAS_X,
    CMD_FLAG_HAS_Y,
    CMD_FLAG_HAS_YAW,
    CMD_FLAG_HAS_Z,
    CMD_FLAG_NON_UNIFORM_SCALE,
    CMD_GROUP,
    CMD_REMOVE_COMPONENT,
    CMD_REPARENT,
    CMD_REPLACE_MESH,
    CMD_RESET_PROPERTIES,
    CMD_SET_COLOR,
    CMD_SET_FIELD_F32,
    CMD_SET_LIGHT_FLAG,
    CMD_SET_SCENE_CHOICE,
    CMD_SET_SELECTION,
    CMD_SET_ROTATION,
    CMD_SET_TRANSFORM,
    CMD_SET_VISIBILITY,
    CMD_SPAWN,
    CMD_SPAWN_CHILD,
    CMD_SPAWN_PRIMITIVE,
    CMD_SRC_HUMAN,
    CMD_TOGGLE_DATA,
    CMD_TOGGLE_VELOCITY,
    CMD_UNBIND_ROLE,
    CMD_UNGROUP,
    CommandResult,
    EditorCommand,
)
from workbench.hierarchy_groups import scene_group
from workbench.hierarchy_move import scene_reparent, tree_parent
from workbench.inspector_values import (
    attach_scene_component,
    choice_count,
    choice_default,
    finite_value,
    has_numeric_defaults,
    inspector_write_field_f32,
    numeric_default,
    remove_component,
    write_choice,
    write_light_flag,
    field_value,
)
from workbench.mesh_edits import _cmd_duplicate_entity, keep_topmost, replace_mesh
from workbench.mesh_sources import change_mesh
from workbench.rotation import turn_object, write_angle
from workbench.scene_color import _rgb_location, write_scene_color
from workbench.scene_icons import scene_symbol, symbol_name
from workbench.state import (
    EDITOR_MODE_EDIT,
    LOG_WARN,
    EditorWorldState,
    editor_set_expanded,
    editor_set_status,
    prefab_display_name,
)
from workbench.state_fmt import LabelText
from workbench.tree_selection import selection_count
from workbench.undo import record_edit, undo_push


def _environment_owner(world: World, cid: Int) -> Int:
    """Index of the first object with an Environment, or 0."""
    ref raw = world.raw()
    var ents = raw.entities()
    for idx in range(1, min(Int(raw.next_entity_index), Int(raw.max_entities))):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var arch = raw.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & COMP_PREFAB) == 0 and arch.mask256().has(cid):
            return idx
    return 0


def _workbench_spawn_next_entity(
    mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> UInt64:
    var c = Int(state.spawn_cursor)
    state.spawn_cursor += 1
    var pf_id = UInt32((c % 3) + 1)
    var col = c % 5
    var row = (c // 5) % 4
    var lx = Float32(-2.1 + Float32(col) * 1.05)
    var lz = Float32(-1.35 + Float32(row) * 0.90)
    var ly = Float32(0.52 + Float32((c // 20) % 3) * 0.72)
    var eid = scene_spawn_from_prefab(state.ecs, alloc_fn, free_fn, pf_id, scene_root(state.ecs), lx, ly, lz, Float32(c) * 0.42)
    if state.ecs.is_alive(Entity.from_raw(eid)):
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        var r = Int(rec.row_in_slab)
        slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = 0.56
        slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = 0.56
        slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = 0.56
    return eid


def _cmd_spawn(
    mut state: EditorWorldState, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> CommandResult:
    guard finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) and finite_value(cmd.f4) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    var pf_id = cmd.arg0
    var has_pos = (cmd.flags & (CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z)) != 0
    var px = cmd.f0 if (cmd.flags & CMD_FLAG_HAS_X) != 0 else Float32(0.0)
    var py = cmd.f1 if (cmd.flags & CMD_FLAG_HAS_Y) != 0 else Float32(0.72)
    var pz = cmd.f2 if (cmd.flags & CMD_FLAG_HAS_Z) != 0 else Float32(0.0)
    var yaw = cmd.f4 if (cmd.flags & CMD_FLAG_HAS_YAW) != 0 else Float32(0.0)
    var sp = scene_spawn_from_prefab(state.ecs, alloc_fn, free_fn, pf_id, scene_root(state.ecs), px, py, pz, yaw) if pf_id != 0 else _workbench_spawn_next_entity(state, alloc_fn, free_fn)
    guard sp != INVALID_ENTITY else:
        return CommandResult.fail(CMD_ERR_FAILED)
    if has_pos and pf_id == 0:
        ecs_set_local_pos(state.ecs.raw_mut(), sp, px, py, pz)
        state.ecs.raw_mut().waves_dirty = 1
    if (cmd.flags & CMD_FLAG_HAS_SCALE) != 0:
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(sp))]
        var hdr = slab_header(rec.slab_ptr)[]
        if (hdr.comp_mask & COMP_RENDER) != 0 and slab_has_col(hdr, COL_SCALE_X):
            var r = Int(rec.row_in_slab)
            var sv = min(max(cmd.f3, Float32(0.08)), Float32(100.0))
            slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = sv
            slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = sv
            slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = sv
            slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    state.selected_entity_id = sp
    if state.mode == EDITOR_MODE_EDIT and cmd.arg1 == 0:
        guard record_edit(state, sp, alloc_fn, free_fn, cmd.merge_key, cmd.kind) else:
            return CommandResult.fail(CMD_ERR_HISTORY)
    state.layout_dirty = 1
    editor_set_status(state, "Spawned entity")
    return CommandResult.success(sp, entity_index(sp))


def _cmd_set_transform(
    mut state: EditorWorldState, eid: UInt64, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> CommandResult:
    guard finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) and finite_value(cmd.f4) and finite_value(cmd.f5) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    var tel = ecs_get_telemetry(state.ecs.raw(), eid)
    guard tel.alive != 0 else:
        return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
    if (cmd.flags & (CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z)) != 0:
        var nx = cmd.f0 if (cmd.flags & CMD_FLAG_HAS_X) != 0 else tel.local_x
        var ny = cmd.f1 if (cmd.flags & CMD_FLAG_HAS_Y) != 0 else tel.local_y
        var nz = cmd.f2 if (cmd.flags & CMD_FLAG_HAS_Z) != 0 else tel.local_z
        ecs_set_local_pos(state.ecs.raw_mut(), eid, nx, ny, nz)
        state.ecs.raw_mut().waves_dirty = 1
    if (cmd.flags & (CMD_FLAG_HAS_SCALE | CMD_FLAG_HAS_YAW | CMD_FLAG_NON_UNIFORM_SCALE)) != 0:
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        var hdr = slab_header(rec.slab_ptr)[]
        if (hdr.comp_mask & COMP_RENDER) != 0 and slab_has_col(hdr, COL_SCALE_X):
            var r = Int(rec.row_in_slab)
            if (cmd.flags & CMD_FLAG_NON_UNIFORM_SCALE) != 0:
                slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = min(max(cmd.f0, Float32(0.08)), Float32(100.0))
                slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = min(max(cmd.f1, Float32(0.08)), Float32(100.0))
                slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = min(max(cmd.f2, Float32(0.08)), Float32(100.0))
            elif (cmd.flags & CMD_FLAG_HAS_SCALE) != 0:
                var sv = min(max(cmd.f3, Float32(0.08)), Float32(100.0))
                slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = sv
                slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = sv
                slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = sv
            slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
            state.ecs.raw_mut().waves_dirty = 1
    if (cmd.flags & CMD_FLAG_HAS_YAW) != 0:
        _ = write_angle(state.ecs, eid, 1, cmd.f4)
    if state.mode == EDITOR_MODE_EDIT:
        guard record_edit(state, eid, alloc_fn, free_fn, cmd.merge_key, cmd.kind) else:
            return CommandResult.fail(CMD_ERR_HISTORY)
    if eid == state.inspector_entity and state.inspector_input.error_id != 0:
        state.inspector_input.accept_transform(
            cmd.flags & (CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z),
            (cmd.flags & (CMD_FLAG_HAS_SCALE | CMD_FLAG_NON_UNIFORM_SCALE)) != 0,
            (cmd.flags & CMD_FLAG_HAS_YAW) != 0,
        )
    state.layout_dirty = 1
    return CommandResult.success(eid, entity_index(eid))


def _cmd_set_rotation(
    mut state: EditorWorldState, eid: UInt64, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> CommandResult:
    """Turns an object to the quaternion f0..f3, in the axes of the world, or of its parent if arg0 is 1."""
    guard finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    var turn = Quat(cmd.f0, cmd.f1, cmd.f2, cmd.f3)
    guard state.ecs.is_alive(Entity.from_raw(eid)) and turn.dot(turn) > 1e-12 else:
        return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
    turn = turn.normalized()
    if cmd.arg0 == 1:
        turn = ecs_parent_frame(state.ecs.raw(), eid).turn.mul(turn)
    guard turn_object(state.ecs, eid, turn) else:
        return CommandResult.fail()
    if state.mode == EDITOR_MODE_EDIT:
        guard record_edit(state, eid, alloc_fn, free_fn, cmd.merge_key, cmd.kind) else:
            return CommandResult.fail(CMD_ERR_HISTORY)
    state.layout_dirty = 1
    return CommandResult.success(eid, entity_index(eid))


def refresh_morphs(mut state: EditorWorldState, cid: Int):
    """Gives edited morph weights to the skin, as paused Play has no tick to do it."""
    if cid == rhi_lookup_scene_comp_ids(state.ecs).morphs_cid:
        sim_sync_skins(state.ecs, state.skin, state.clock.blend, take_triggers=False)


def _cmd_scene_choice_or_reset(
    mut state: EditorWorldState, eid: UInt64, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> CommandResult:
    var cid = Int(cmd.arg0)
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    var first = 0
    var count = 0
    guard cmd.kind == CMD_SET_SCENE_CHOICE or has_numeric_defaults(cid, ids) else:
        return CommandResult.fail()
    guard ecs_get_component_field_range(state.ecs.raw(), cid, first, count) else:
        return CommandResult.fail()
    var changed = False
    for i in range(count):
        var fd = state.ecs.raw().field_descs()[unsafe_offset=first + i]
        var options = choice_count(cid, ids, fd)
        if cmd.kind == CMD_SET_SCENE_CHOICE:
            if i == Int(cmd.arg1) and Int(cmd.flags) < options:
                changed = write_choice(state.ecs, eid, cid, i, UInt32(cmd.flags))
            continue
        if (fd.flags & FIELD_FLAG_UI_READONLY) != 0:
            continue
        if fd.dtype_code == DTYPE_F32:
            var stored = field_value[DType.float32](state.ecs, eid, cid, fd)
            var value = numeric_default(cid, ids, fd)
            if stored and stored.value() != value:
                changed |= inspector_write_field_f32(state.ecs, eid, cid, i, value, resetting_section=True)
        elif cid == ids.light_cid and i == 11:
            changed |= write_light_flag(state.ecs, eid, cid, LIGHT_FLAG_ENABLED, 1)
            changed |= write_light_flag(state.ecs, eid, cid, LIGHT_FLAG_CAST_SHADOWS, 1)
        elif options > 0:
            var stored = field_value[DType.uint32](state.ecs, eid, cid, fd)
            if stored and stored.value() < UInt32(options):
                changed |= write_choice(state.ecs, eid, cid, i, choice_default(cid, ids))
    guard changed else:
        return CommandResult.fail()
    if state.mode == EDITOR_MODE_EDIT:
        guard record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind) else:
            return CommandResult.fail(CMD_ERR_HISTORY)
    if eid == state.inspector_entity and cmd.kind == CMD_RESET_PROPERTIES:
        state.inspector_input.accept_numeric(cid)
    refresh_morphs(state, cid)
    state.layout_dirty = 1
    return CommandResult.success(eid)


def _cmd_spawn_primitive(
    mut state: EditorWorldState, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> CommandResult:
    guard cmd.arg0 != 0 and cmd.arg0 <= 11 and (cmd.arg0 > 6 or state.meshes.available(cmd.arg0)) else:
        return CommandResult.fail()
    guard finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    var cids = rhi_register_scene_components(state.ecs, alloc_fn, free_fn)
    var px = cmd.f0 if (cmd.flags & CMD_FLAG_HAS_X) != 0 else Float32(0.0)
    var py = cmd.f1 if (cmd.flags & CMD_FLAG_HAS_Y) != 0 else Float32(1.25)
    var pz = cmd.f2 if (cmd.flags & CMD_FLAG_HAS_Z) != 0 else Float32(0.0)
    var root = scene_root(state.ecs)
    var sp = ecs_spawn_primitive(
        state.ecs, cids, cmd.arg0, px, py, pz, alloc_fn, free_fn, root
    )
    guard sp != INVALID_ENTITY else:
        return CommandResult.fail(CMD_ERR_FAILED)
    if state.meshes.published and cmd.arg0 <= 6:
        _ = change_mesh(state.ecs, sp, Int(state.meshes.slots[Int(cmd.arg0) - 1]))
        _ = ecs_set_authored_mesh(state.ecs, alloc_fn, free_fn, sp, cmd.arg0)
    if tree_parent(state.ecs, sp) != root or state.ecs.raw().wave_slot_of(Int(entity_index(sp))) == 0:
        _ = state.ecs.despawn_recursive(Entity.from_raw(sp))
        return CommandResult.fail()
    _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    editor_set_expanded(state, root, True)
    state.selected_entity_id = sp
    if state.mode == EDITOR_MODE_EDIT and cmd.arg1 == 0:
        guard record_edit(state, sp, alloc_fn, free_fn, cmd.merge_key, cmd.kind) else:
            return CommandResult.fail(CMD_ERR_HISTORY)
    state.layout_dirty = 1
    editor_set_status(state, "Object created")
    return CommandResult.success(sp, entity_index(sp))


def dispatch_scene_command(
    mut state: EditorWorldState,
    eid: UInt64,
    cmd: EditorCommand,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Optional[CommandResult]:
    """Handles entity, transform, hierarchy, material, and inspector property commands."""
    if cmd.kind == CMD_SPAWN:
        return _cmd_spawn(state, cmd, alloc_fn, free_fn)
    if cmd.kind == CMD_SPAWN_CHILD:
        var parent = eid if state.ecs.is_alive(Entity.from_raw(eid)) else scene_root(state.ecs)
        var pf_id = UInt32((Int(state.spawn_cursor) % 3) + 1)
        state.spawn_cursor += 1
        var child = scene_spawn_from_prefab(state.ecs, alloc_fn, free_fn, pf_id, parent, 0.85, 0.45, 0.0, 0.35)
        guard child != INVALID_ENTITY else:
            return CommandResult.fail(CMD_ERR_FAILED)
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(child))]
        var r = Int(rec.row_in_slab)
        slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = 0.55
        slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = 0.55
        slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = 0.55
        # In place, so that it turns with its parent if that is turned.
        _ = turn_object(state.ecs, child, ecs_frame(state.ecs.raw(), child).turn)
        editor_set_expanded(state, parent, True)
        state.selected_entity_id = child
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, child, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Spawned child entity")
        return CommandResult.success(child, entity_index(child))
    # A person who names no object means the whole selection. The rows are read from the list, not from the
    # primary object, which may go first.
    var picked = 1
    if cmd.entity_id == INVALID_ENTITY and cmd.source == CMD_SRC_HUMAN:
        picked = selection_count(state.tree_selection, state.ecs, eid)
    if cmd.kind == CMD_DUPLICATE:
        var clone = INVALID_ENTITY
        var made = 0
        for i in range(keep_topmost(state) if picked > 1 else 1):
            var src = eid if picked == 1 else state.tree_selection.ids()[unsafe_offset=i]
            var copy = _cmd_duplicate_entity(state, src) if src != scene_root(state.ecs) else INVALID_ENTITY
            if copy == INVALID_ENTITY:
                continue
            if picked > 1:
                state.tree_selection.ids()[unsafe_offset=made] = copy
            made += 1
            if clone == INVALID_ENTITY or src == eid:
                clone = copy
        guard clone != INVALID_ENTITY else:
            if picked > 1:
                state.tree_selection.clear()  # keep_topmost moved its rows.
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        state.selected_entity_id = clone
        if picked > 1:
            state.tree_selection.count = made
            state.tree_selection.primary = clone
            state.tree_selection.primary_slot = state.tree_selection.find(clone)
            state.tree_selection.anchor = clone
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, clone, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Duplicated entity" if picked == 1 else "Duplicated selection")
        return CommandResult.success(clone, entity_index(clone))
    if cmd.kind == CMD_DELETE:
        var root = scene_root(state.ecs)
        var deleted = False
        for i in range(picked):
            var victim = eid if picked == 1 else state.tree_selection.ids()[unsafe_offset=i]
            # A row that already went with its parent deletes nothing
            if victim != root and state.ecs.despawn_recursive(Entity.from_raw(victim)) != 0:
                deleted = True
        guard deleted else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        state.selected_entity_id = root
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, state.selected_entity_id, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Deleted entity subtree" if picked == 1 else "Deleted selection")
        return CommandResult.success(state.selected_entity_id)
    if cmd.kind == CMD_SET_ROTATION:
        return _cmd_set_rotation(state, eid, cmd, alloc_fn, free_fn)
    if cmd.kind == CMD_SET_TRANSFORM:
        return _cmd_set_transform(state, eid, cmd, alloc_fn, free_fn)
    if cmd.kind == CMD_ALIGN or cmd.kind == CMD_DISTRIBUTE:
        if arrange_selection(state, cmd.kind, Int(cmd.arg0), alloc_fn, free_fn):
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail()
    if cmd.kind == CMD_GROUP or cmd.kind == CMD_UNGROUP:
        if scene_group(state, cmd.kind == CMD_UNGROUP, alloc_fn, free_fn, cmd.kind):
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail()
    if cmd.kind == CMD_REPARENT:
        var parent = UInt64(cmd.arg0) | (UInt64(cmd.arg1) << 32)
        if scene_reparent(state, eid, parent, (cmd.flags & 1) != 0, alloc_fn, free_fn):
            return CommandResult.success(eid)
        return CommandResult.fail()
    if cmd.kind == CMD_SET_LIGHT_FLAG:
        var cid = rhi_lookup_scene_comp_ids(state.ecs).light_cid
        guard write_light_flag(state.ecs, eid, cid, cmd.arg0, cmd.arg1) else:
            return CommandResult.fail()
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        return CommandResult.success(eid)
    if cmd.kind == CMD_SET_SCENE_CHOICE or cmd.kind == CMD_RESET_PROPERTIES:
        return _cmd_scene_choice_or_reset(state, eid, cmd, alloc_fn, free_fn)
    if cmd.kind == CMD_SET_FIELD_F32 or cmd.kind == CMD_SET_COLOR:
        var key = cmd.merge_key
        if cmd.kind == CMD_SET_COLOR:
            var ids = rhi_lookup_scene_comp_ids(state.ecs)
            guard write_scene_color(state.ecs, eid, ids, cmd.arg0, cmd.arg1) else:
                return CommandResult.fail(CMD_ERR_FAILED)
            key = 0
        elif not inspector_write_field_f32(state.ecs, eid, Int(cmd.arg0), Int(cmd.arg1), cmd.f0):
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, eid, alloc_fn, free_fn, key, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        if eid == state.inspector_entity and state.inspector_input.error_id != 0:
            if cmd.kind == CMD_SET_COLOR:
                var channels = _rgb_location(rhi_lookup_scene_comp_ids(state.ecs), cmd.arg0)
                state.inspector_input.accept_numeric(channels[0], channels[1], 3)
            else:
                state.inspector_input.accept_numeric(Int(cmd.arg0), Int(cmd.arg1))
        if cmd.kind == CMD_SET_FIELD_F32: refresh_morphs(state, Int(cmd.arg0))
        state.layout_dirty = 1
        return CommandResult.success(eid)
    if cmd.kind == CMD_TOGGLE_VELOCITY or cmd.kind == CMD_TOGGLE_DATA:
        guard state.ecs.is_alive(Entity.from_raw(eid)) else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        var mask = state.ecs.raw().archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask
        var comp_bit = COMP_VELOCITY if cmd.kind == CMD_TOGGLE_VELOCITY else COMP_DATA
        var remove_flag: UInt32 = 1 if (mask & comp_bit) != 0 else 0
        guard ecs_transition_component(state.ecs.raw_mut(), alloc_fn, free_fn, eid, comp_bit, remove_flag) else:
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        return CommandResult.success(eid)
    if cmd.kind == CMD_CYCLE_MATERIAL:
        guard state.ecs.is_alive(Entity.from_raw(eid)) else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        var hdr = slab_header(rec.slab_ptr)[]
        guard slab_has_col(hdr, COL_PACKED_META) else:
            return CommandResult.fail(CMD_ERR_FAILED)
        var r = Int(rec.row_in_slab)
        var cur_meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=r]
        var cur_m = unpack_material_id(cur_meta)
        var nxt_m = state.materials.resolve(cur_m, cmd.arg0)
        guard nxt_m != 0 else:
            return CommandResult.fail()
        if nxt_m == cur_m:
            return CommandResult.success(eid, cur_m)
        var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)
        meta[unsafe_offset=r] = (cur_meta & 0xFFFF0000) | nxt_m
        if state.mode == EDITOR_MODE_EDIT:
            if not undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0, cmd.kind):
                meta[unsafe_offset=r] = cur_meta
                return CommandResult.fail()
        slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
        state.layout_dirty = 1
        return CommandResult.success(eid, nxt_m)
    if cmd.kind == CMD_SET_SELECTION:
        if cmd.entity_id == INVALID_ENTITY:
            state.tree_selection.clear()
            state.selected_entity_id = INVALID_ENTITY
            state.layout_dirty = 1
            return CommandResult.success(INVALID_ENTITY, 0)
        guard state.ecs.is_alive(Entity.from_raw(eid)) else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        state.selected_entity_id = eid
        state.layout_dirty = 1
        return CommandResult.success(eid, entity_index(eid))
    if cmd.kind == CMD_SET_VISIBILITY:
        guard state.ecs.is_alive(Entity.from_raw(eid)) else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        var hidden = (state.ecs.raw().archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_DISABLED) != 0
        var want = cmd.arg0  # 0=hide, 1=show, 2=toggle
        var need = (want == 2) or (want == 1 and hidden) or (want == 0 and not hidden)
        if need:
            guard ecs_transition_component(state.ecs.raw_mut(), alloc_fn, free_fn, eid, COMP_DISABLED, UInt32(1) if hidden else UInt32(0)) else:
                return CommandResult.fail(CMD_ERR_FAILED)
            if state.mode == EDITOR_MODE_EDIT:
                guard record_edit(state, state.selected_entity_id, alloc_fn, free_fn, 0, cmd.kind) else:
                    return CommandResult.fail(CMD_ERR_HISTORY)
            state.layout_dirty = 1
            editor_set_status(state, "Entity shown" if hidden else "Entity hidden")
        return CommandResult.success(eid)
    if cmd.kind == CMD_REPLACE_MESH:
        if replace_mesh(state, eid, cmd.arg0, alloc_fn, free_fn):
            return CommandResult.success(eid)
        return CommandResult.fail()
    if cmd.kind == CMD_SPAWN_PRIMITIVE:
        return _cmd_spawn_primitive(state, cmd, alloc_fn, free_fn)
    if cmd.kind == CMD_ATTACH_SCENE_COMP:
        guard state.ecs.is_alive(Entity.from_raw(eid)) else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        if cmd.arg0 == 4:
            # The renderer reads one Environment per scene.
            var ids = rhi_register_scene_components(state.ecs, alloc_fn, free_fn)
            var owner = _environment_owner(state.ecs, ids.env_cid)
            if owner != 0 and owner != Int(entity_index(eid)):
                var rec = state.ecs.raw().entities()[unsafe_offset=owner]
                var prefab = pair_target_id(state.ecs.raw().archetypes()[unsafe_offset=Int(rec.archetype_idx)].prefab_pair)
                var owner_id = make_entity_id(UInt32(owner), state.ecs.raw().generation_of(owner))
                var name = prefab_display_name(prefab) if prefab != 0 else symbol_name(scene_symbol(state.ecs, ids, owner_id, state.meshes))
                # Fixed buffer: the freestanding Win64 core does not link the String allocator.
                var text = LabelText[96]()
                text.text("Environment is already on ")
                text.text(name)
                text.text(" #")
                text.u64(UInt64(owner))
                editor_set_status(state, StringSpan(unsafe_from_utf8=text.span()), LOG_WARN)
                return CommandResult.fail(CMD_ERR_FAILED)
        guard attach_scene_component(state.ecs, eid, cmd.arg0, alloc_fn, free_fn) else:
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Attached scene component")
        return CommandResult.success(eid, cmd.arg0)
    if cmd.kind == CMD_REMOVE_COMPONENT:
        guard remove_component(state.ecs, eid, Int(cmd.arg0), alloc_fn, free_fn) else:
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        var ids = rhi_lookup_scene_comp_ids(state.ecs)
        refresh_morphs(state, ids.morphs_cid if Int(cmd.arg0) == ids.animator_cid else Int(cmd.arg0))  # It takes them along.
        state.layout_dirty = 1
        editor_set_status(state, "Removed component")
        return CommandResult.success(eid, cmd.arg0)
    if cmd.kind == CMD_BIND_ROLE or cmd.kind == CMD_UNBIND_ROLE:
        var role = (UInt64(cmd.arg1) << 32) | UInt64(cmd.arg0)
        var bind = cmd.kind == CMD_BIND_ROLE
        guard role != 0 and (not bind or state.ecs.is_alive(Entity.from_raw(eid))) else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        if bind and not ecs_bind_role(state.ecs, alloc_fn, free_fn, role, eid):
            editor_set_status(state, "Role not bound. A scene holds eight of them", LOG_WARN)
            return CommandResult.fail(CMD_ERR_FAILED)
        if not bind and not ecs_unbind_role(state.ecs, alloc_fn, free_fn, role):
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            guard record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Bound entity role" if bind else "Freed entity role")
        return CommandResult.success(eid)
    return None
