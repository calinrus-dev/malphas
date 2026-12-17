from std.sys import size_of
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from audio import audio_bake_room_fdtd, audio_trigger_modal_impact
from math.vec import Vec3f
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.registry import (
    DTYPE_F32,
    FIELD_FLAG_UI_READONLY,
)
from ecs.slab import (
    COL_PACKED_META,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_YAW,
    COMP_DATA,
    COMP_DISABLED,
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
    ecs_despawn_recursive,
    ecs_get_component_field_range, ecs_get_planar_leaf_ptr,
    ecs_get_telemetry,
    ecs_is_alive, ecs_propagate_waves,
    ecs_set_local_pos,
    ecs_spawn_from_prefab,
    ecs_spawn_next_workbench_entity,
    ecs_transition_component,
)
from scene.scene_components import (
    LIGHT_FLAG_ENABLED, LIGHT_FLAG_CAST_SHADOWS,
    ecs_spawn_primitive,
    rhi_register_scene_components,
    rhi_lookup_scene_comp_ids,
)
from anim_runtime.skin_anim_graph import SKIN_BONE_AUTO, SKIN_IK_LOOK_AT, SKIN_IK_TWO_BONE
from anim_runtime.skin_runtime import (
    skin_runtime_clear_ik,
    skin_runtime_crossfade_clip,
    skin_runtime_fsm_trigger,
    skin_runtime_get_slot,
    skin_runtime_set_layer,
    skin_runtime_set_look_at_ik,
    skin_runtime_set_morph_weight,
    skin_runtime_set_playback,
    skin_runtime_set_two_bone_ik,
)
from ui.ui import ui_set_theme
from vfs.vfs import VFS_OK, VFS_ERR_DUPLICATE
from workbench.inspector_values import (
    attach_scene_component, choice_count, choice_default, has_numeric_defaults, numeric_default, write_choice,
    field_address, finite_value, inspector_write_field_f32, write_light_flag,
)
from workbench.scene_color import _rgb_location, write_scene_color
from workbench.mesh_sources import change_mesh
from workbench.mesh_edits import CMD_REPLACE_MESH, replace_mesh, _cmd_duplicate_entity
from workbench.arrange import CMD_ALIGN, CMD_DISTRIBUTE, arrange_selection
from workbench.hierarchy_move import scene_reparent, tree_parent
from workbench.hierarchy_groups import scene_group
from workbench.play_session import (
    OPEN_SCENE_ACTION, build_mscene_camera, restore_scene_camera,
    pie_enter,
    pie_stop,
    pie_toggle_pause,
    document_dirty, open_project, scene_create_empty, scene_load_default,
    scene_save_default,
)
from workbench.state import (
    EDITOR_MODE_EDIT,
    LOG_WARN,
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    VIEW_MODE_UI,
    EditorWorldState,
    editor_set_custom_accent,
    editor_set_expanded,
    editor_set_status,
)
from workbench.undo import (
    checkpoint_restore_by_id,
    checkpoint_save_named,
    checkpoint_save_pre_agent,
    undo_apply_redo,
    undo_apply_undo,
    record_edit, undo_push,
)

# =========================================================================
# Bilingual Human + Agent Command Bus (Single Authoritative Mutation Path)
# =========================================================================
comptime CMD_SRC_HUMAN: UInt8 = 0
comptime CMD_SRC_AGENT: UInt8 = 1
comptime CMD_SRC_TEST: UInt8 = 2

comptime CMD_NONE: UInt16 = 0
comptime CMD_SPAWN: UInt16 = 1
comptime CMD_SPAWN_CHILD: UInt16 = 2
comptime CMD_DUPLICATE: UInt16 = 3
comptime CMD_DELETE: UInt16 = 4
comptime CMD_SET_TRANSFORM: UInt16 = 5
comptime CMD_SET_FIELD_F32: UInt16 = 6
comptime CMD_TOGGLE_VELOCITY: UInt16 = 7
comptime CMD_TOGGLE_DATA: UInt16 = 8
comptime CMD_CYCLE_MATERIAL: UInt16 = 9
comptime CMD_SET_SELECTION: UInt16 = 10
comptime CMD_SET_VISIBILITY: UInt16 = 11
comptime CMD_SET_CAMERA: UInt16 = 12
comptime CMD_FOCUS_SELECTED: UInt16 = 13
comptime CMD_SET_VIEW_MODE: UInt16 = 14
comptime CMD_SET_THEME: UInt16 = 15
comptime CMD_UNDO: UInt16 = 16
comptime CMD_REDO: UInt16 = 17
comptime CMD_CHECKPOINT_SAVE: UInt16 = 18
comptime CMD_CHECKPOINT_RESTORE: UInt16 = 19
comptime CMD_PLAY_TOGGLE: UInt16 = 20
comptime CMD_PLAY_STOP: UInt16 = 21
comptime CMD_SAVE_SCENE: UInt16 = 22
comptime CMD_LOAD_SCENE: UInt16 = OPEN_SCENE_ACTION
comptime CMD_SET_SIRIUS_GI: UInt16 = 24
comptime CMD_AUDIO_IMPACT: UInt16 = 25
comptime CMD_AUDIO_BAKE_FDTD: UInt16 = 26
comptime CMD_SPAWN_PRIMITIVE: UInt16 = 27
comptime CMD_ATTACH_SCENE_COMP: UInt16 = 28
comptime CMD_SET_ANIM: UInt16 = 29
comptime CMD_SET_SCENE_CHOICE: UInt16 = 40
comptime CMD_RESET_PROPERTIES: UInt16 = 41
comptime CMD_REPARENT: UInt16 = 42
comptime CMD_GROUP: UInt16 = 43
comptime CMD_UNGROUP: UInt16 = 44
comptime CMD_SET_COLOR: UInt16 = 48
comptime CMD_SET_LIGHT_FLAG: UInt16 = 49
comptime CMD_NEW_SCENE: UInt16 = 50
comptime CMD_SET_MATERIAL_PREVIEW: UInt16 = 51
comptime CMD_SET_INSPECTOR_SECTION: UInt16 = 52
comptime CMD_SET_SCENE_ICONS: UInt16 = 54
comptime CMD_OPEN_PROJECT: UInt16 = 53

comptime CMD_FLAG_CREATE_ONLY: UInt8 = 1  # CMD_SAVE_SCENE
comptime CMD_FLAG_HAS_X: UInt8 = 1 << 0
comptime CMD_FLAG_HAS_Y: UInt8 = 1 << 1
comptime CMD_FLAG_HAS_Z: UInt8 = 1 << 2
comptime CMD_FLAG_HAS_SCALE: UInt8 = 1 << 3
comptime CMD_FLAG_HAS_YAW: UInt8 = 1 << 4
comptime CMD_FLAG_HAS_LIGHT: UInt8 = 1 << 5
comptime CMD_FLAG_HAS_ACCENT: UInt8 = 1 << 6
comptime CMD_FLAG_NON_UNIFORM_SCALE: UInt8 = 1 << 7

comptime CMD_ERR_NONE: UInt32 = 0
comptime CMD_ERR_WRITES_LOCKED: UInt32 = 1
comptime CMD_ERR_PIE_ACTIVE: UInt32 = 2
comptime CMD_ERR_INVALID_ENTITY: UInt32 = 3
comptime CMD_ERR_NON_FINITE: UInt32 = 4
comptime CMD_ERR_FAILED: UInt32 = 5
comptime CMD_ERR_HISTORY: UInt32 = 6
comptime CMD_ERR_UNSAVED: UInt32 = 7
comptime CMD_ERR_FILE_EXISTS: UInt32 = 8
comptime CMD_ERR_SCENE_NAME: UInt32 = 9


@fieldwise_init
struct EditorCommand(TrivialRegisterPassable):
    """64-byte POD command shared identically by Human UI widgets, Shortcuts, AI/IPC Agents, and Tests."""
    var kind: UInt16
    var source: UInt8
    var flags: UInt8
    var arg0: UInt32
    var arg1: UInt32
    var tag_len: UInt32
    var entity_id: UInt64
    var merge_key: UInt64
    var f0: Float32
    var f1: Float32
    var f2: Float32
    var f3: Float32
    var f4: Float32
    var f5: Float32
    var tag: StaticTuple[UInt8, 8]

    @staticmethod
    @always_inline
    def make(kind: UInt16, source: UInt8 = CMD_SRC_HUMAN) -> Self:
        return Self(
            kind, source, 0, 0, 0, 0, INVALID_ENTITY, 0,
            0.0, 0.0, 0.0, 0.0, 0.0, 0.0, StaticTuple[UInt8, 8](fill=0),
        )

    def set_camera_zoom(mut self, zoom: Float32):
        """Keep f0..f5 for orbit and target. Store zoom losslessly in the spare arg0 word."""
        var value = zoom
        self.arg0 = Pointer(to=value).unsafe_bitcast[UInt32]()[]
        self.flags |= CMD_FLAG_HAS_YAW

    def camera_zoom(self) -> Float32:
        var bits = self.arg0
        return Pointer(to=bits).unsafe_bitcast[Float32]()[]


@fieldwise_init
struct CommandResult(TrivialRegisterPassable):
    var ok: Bool
    var entity_id: UInt64
    var val_u32: UInt32
    var err_code: UInt32

    @staticmethod
    @always_inline
    def success(eid: UInt64 = INVALID_ENTITY, val: UInt32 = 0) -> Self:
        return Self(True, eid, val, CMD_ERR_NONE)

    @staticmethod
    @always_inline
    def fail(err: UInt32 = CMD_ERR_FAILED) -> Self:
        return Self(False, INVALID_ENTITY, 0, err)


@always_inline
def _cmd_is_scene_mutation(kind: UInt16) -> Bool:
    return (
        kind == CMD_SPAWN or kind == CMD_SPAWN_CHILD or kind == CMD_DUPLICATE
        or kind == CMD_SPAWN_PRIMITIVE or kind == CMD_ATTACH_SCENE_COMP or kind == CMD_SET_COLOR
        or kind == CMD_SET_SCENE_CHOICE or kind == CMD_RESET_PROPERTIES or kind == CMD_REPARENT
        or kind == CMD_GROUP or kind == CMD_UNGROUP or kind == CMD_SET_LIGHT_FLAG
        or kind == CMD_ALIGN or kind == CMD_DISTRIBUTE or kind == CMD_REPLACE_MESH
        or kind == CMD_DELETE or kind == CMD_SET_TRANSFORM or kind == CMD_SET_FIELD_F32
        or kind == CMD_TOGGLE_VELOCITY or kind == CMD_TOGGLE_DATA or kind == CMD_CYCLE_MATERIAL
        or kind == CMD_SET_VISIBILITY or kind == CMD_LOAD_SCENE or kind == CMD_SAVE_SCENE or kind == CMD_NEW_SCENE or kind == CMD_OPEN_PROJECT
        or kind == CMD_UNDO or kind == CMD_REDO or kind == CMD_CHECKPOINT_RESTORE
    )


def _swap_open_document(mut state: EditorWorldState, mut frame: FrameState, i: Int):
    # Cross the boundary only after the world restore succeeds. Ordinary edits
    # keep the current destination, including a later Save As.
    var action = state.undo.entries[i].action
    if action == CMD_LOAD_SCENE or action == CMD_NEW_SCENE:
        var previous = state.undo.entries[i].other_document
        state.undo.entries[i].other_document = state.document
        var camera = state.undo.entries[i].other_camera
        state.undo.entries[i].other_camera = build_mscene_camera(state)
        restore_scene_camera(state, camera)
        state.document = previous
        frame.sirius_guiding_enabled = previous.guiding


def editor_dispatch_command(
    mut state: EditorWorldState,
    mut frame: FrameState,
    cmd: EditorCommand,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> CommandResult:
    """
    Single Authoritative Bilingual Command Chokepoint:
    1. Enforces real writes_locked kill-switch & PIE guard for Agent commands.
    2. Sanitizes all numeric inputs against NaN/Inf/degenerate scales.
    3. Captures un-evictable Slot 0 ('auto:pre-agent') RAM checkpoint before agent mutation bursts.
    4. Executes mutation once, records atomic Undo (with merge-key coalescing), marks layout dirty.
    """
    comptime assert size_of[EditorCommand]() == 64, "EditorCommand must be 64 bytes (1 cache line)"
    var is_mut = _cmd_is_scene_mutation(cmd.kind)

    # 1. Agent kill-switch & PIE guard
    if cmd.source == CMD_SRC_AGENT:
        if state.ai.writes_locked != 0 and (is_mut or cmd.kind == CMD_SET_THEME or cmd.kind == CMD_SET_SCENE_ICONS or cmd.kind == CMD_SET_MATERIAL_PREVIEW or cmd.kind == CMD_SET_INSPECTOR_SECTION or cmd.kind == CMD_SET_CAMERA or cmd.kind == CMD_SET_VIEW_MODE or cmd.kind == CMD_PLAY_TOGGLE):
            return CommandResult.fail(CMD_ERR_WRITES_LOCKED)
        if state.mode != EDITOR_MODE_EDIT and is_mut and cmd.kind != CMD_PLAY_TOGGLE and cmd.kind != CMD_PLAY_STOP:
            return CommandResult.fail(CMD_ERR_PIE_ACTIVE)
    if state.mode != EDITOR_MODE_EDIT and (cmd.kind == CMD_SAVE_SCENE or cmd.kind == CMD_LOAD_SCENE or cmd.kind == CMD_NEW_SCENE or cmd.kind == CMD_OPEN_PROJECT):
        editor_set_status(state, "Stop playback first", LOG_WARN)
        return CommandResult.fail(CMD_ERR_PIE_ACTIVE)

    if cmd.kind == CMD_NEW_SCENE or cmd.kind == CMD_OPEN_PROJECT:
        if state.file_mode != 0 or state.gizmo_drag_axis != 0 or state.asset_drag_active != 0:
            return CommandResult.fail()
        if document_dirty(state):
            editor_set_status(state, "Save changes before changing documents", LOG_WARN)
            return CommandResult.fail(CMD_ERR_UNSAVED)
    if cmd.source == CMD_SRC_AGENT:
        # Auto-capture un-evictable Slot 0 before first agent mutation in a burst
        if is_mut and cmd.kind != CMD_CHECKPOINT_RESTORE and cmd.kind != CMD_UNDO and state.ai.agent_burst_armed != 0:
            if checkpoint_save_pre_agent(
                state.checkpoints, state.ecs, state.selected_entity_id, state.view_mode, state.now_s, alloc_fn, free_fn
            ) == 0:
                editor_set_status(state, "Edit blocked. Could not capture a recovery checkpoint", LOG_WARN)
                return CommandResult.fail()
            state.ai.agent_burst_armed = 0
    elif cmd.source == CMD_SRC_HUMAN and is_mut:
        state.ai.agent_burst_armed = 1

    var eid = cmd.entity_id if cmd.entity_id != INVALID_ENTITY else state.selected_entity_id

    # 2. Execute typed command deterministically
    if cmd.kind == CMD_SPAWN:
        if not (finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) and finite_value(cmd.f4)):
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        var pf_id = cmd.arg0
        var has_pos = (cmd.flags & (CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z)) != 0
        var px = cmd.f0 if (cmd.flags & CMD_FLAG_HAS_X) != 0 else Float32(0.0)
        var py = cmd.f1 if (cmd.flags & CMD_FLAG_HAS_Y) != 0 else Float32(0.72)
        var pz = cmd.f2 if (cmd.flags & CMD_FLAG_HAS_Z) != 0 else Float32(0.0)
        var yaw = cmd.f4 if (cmd.flags & CMD_FLAG_HAS_YAW) != 0 else Float32(0.0)
        var sp = ecs_spawn_from_prefab(state.ecs, alloc_fn, free_fn, pf_id, state.ecs.root_entity_id, px, py, pz, yaw) if pf_id != 0 else ecs_spawn_next_workbench_entity(state.ecs, alloc_fn, free_fn)
        if sp == INVALID_ENTITY:
            return CommandResult.fail(CMD_ERR_FAILED)
        if has_pos and pf_id == 0:
            ecs_set_local_pos(state.ecs, sp, px, py, pz)
            state.ecs.waves_dirty = 1
        if (cmd.flags & CMD_FLAG_HAS_SCALE) != 0:
            var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(sp))]
            var hdr = slab_header(rec.slab_ptr)[]
            if (hdr.comp_mask & COMP_RENDER) != 0 and slab_has_col(hdr, COL_SCALE_X):
                var r = Int(rec.row_in_slab)
                var sv = min(max(cmd.f3, Float32(0.08)), Float32(100.0))
                slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = sv
                slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = sv
                slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = sv
                slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
        state.selected_entity_id = sp
        if state.mode == EDITOR_MODE_EDIT and cmd.arg1 == 0:
            if not record_edit(state, sp, alloc_fn, free_fn, cmd.merge_key, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Spawned entity")
        return CommandResult.success(sp, entity_index(sp))

    if cmd.kind == CMD_SPAWN_CHILD:
        var parent = eid if ecs_is_alive(state.ecs, eid) else state.ecs.root_entity_id
        var pf_id = UInt32((Int(state.ecs.spawn_cursor) % 3) + 1)
        state.ecs.spawn_cursor += 1
        var child = ecs_spawn_from_prefab(state.ecs, alloc_fn, free_fn, pf_id, parent, 0.85, 0.45, 0.0, 0.35)
        if child == INVALID_ENTITY:
            return CommandResult.fail(CMD_ERR_FAILED)
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(child))]
        var r = Int(rec.row_in_slab)
        slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = 0.55
        slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = 0.55
        slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = 0.55
        editor_set_expanded(state, parent, True)
        state.selected_entity_id = child
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, child, alloc_fn, free_fn, 0, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Spawned child entity")
        return CommandResult.success(child, entity_index(child))

    if cmd.kind == CMD_DUPLICATE:
        var clone = _cmd_duplicate_entity(state, eid, alloc_fn, free_fn)
        if clone == INVALID_ENTITY:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        state.selected_entity_id = clone
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, clone, alloc_fn, free_fn, 0, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Duplicated entity")
        return CommandResult.success(clone, entity_index(clone))

    if cmd.kind == CMD_DELETE:
        if not ecs_is_alive(state.ecs, eid) or eid == state.ecs.root_entity_id:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        if ecs_despawn_recursive(state.ecs, eid) == 0:
            return CommandResult.fail(CMD_ERR_FAILED)
        state.selected_entity_id = state.ecs.root_entity_id
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, state.selected_entity_id, alloc_fn, free_fn, 0, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Deleted entity subtree")
        return CommandResult.success(state.selected_entity_id)

    if cmd.kind == CMD_SET_TRANSFORM:
        if not (finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) and finite_value(cmd.f4) and finite_value(cmd.f5)):
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        var tel = ecs_get_telemetry(state.ecs, eid)
        if tel.alive == 0:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        if (cmd.flags & (CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z)) != 0:
            var nx = cmd.f0 if (cmd.flags & CMD_FLAG_HAS_X) != 0 else tel.local_x
            var ny = cmd.f1 if (cmd.flags & CMD_FLAG_HAS_Y) != 0 else tel.local_y
            var nz = cmd.f2 if (cmd.flags & CMD_FLAG_HAS_Z) != 0 else tel.local_z
            ecs_set_local_pos(state.ecs, eid, nx, ny, nz)
            state.ecs.waves_dirty = 1
        if (cmd.flags & (CMD_FLAG_HAS_SCALE | CMD_FLAG_HAS_YAW | CMD_FLAG_NON_UNIFORM_SCALE)) != 0:
            var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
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
                if (cmd.flags & CMD_FLAG_HAS_YAW) != 0:
                    slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=r] = cmd.f4
                slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
                state.ecs.waves_dirty = 1
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, eid, alloc_fn, free_fn, cmd.merge_key, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        if eid == state.inspector_entity and state.inspector_input.error_id != 0:
            state.inspector_input.accept_transform(cmd.flags & (CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z),
                (cmd.flags & (CMD_FLAG_HAS_SCALE | CMD_FLAG_NON_UNIFORM_SCALE)) != 0, (cmd.flags & CMD_FLAG_HAS_YAW) != 0)
        state.layout_dirty = 1
        return CommandResult.success(eid, entity_index(eid))

    if cmd.kind == CMD_ALIGN or cmd.kind == CMD_DISTRIBUTE:
        if cmd.source == CMD_SRC_HUMAN and arrange_selection(state, cmd.kind, Int(cmd.arg0), alloc_fn, free_fn):
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail()
    if cmd.kind == CMD_GROUP or cmd.kind == CMD_UNGROUP:
        if cmd.source == CMD_SRC_HUMAN and scene_group(state, cmd.kind == CMD_UNGROUP, alloc_fn, free_fn, cmd.kind):
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail()
    if cmd.kind == CMD_REPARENT:
        var parent = UInt64(cmd.arg0) | (UInt64(cmd.arg1) << 32)
        if scene_reparent(state, eid, parent, (cmd.flags & 1) != 0, alloc_fn, free_fn):
            return CommandResult.success(eid)
        return CommandResult.fail()
    if cmd.kind == CMD_SET_LIGHT_FLAG:
        var cid = rhi_lookup_scene_comp_ids(state.ecs).light_cid
        if not write_light_flag(state.ecs, eid, cid, cmd.arg0, cmd.arg1):
            return CommandResult.fail()
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        return CommandResult.success(eid)
    if cmd.kind == CMD_SET_SCENE_CHOICE or cmd.kind == CMD_RESET_PROPERTIES:
        var cid = Int(cmd.arg0)
        var ids = rhi_lookup_scene_comp_ids(state.ecs)
        var first = 0
        var count = 0
        if not has_numeric_defaults(cid, ids) or not ecs_get_component_field_range(state.ecs, cid, first, count):
            return CommandResult.fail()
        var changed = False
        for i in range(count):
            var fd = state.ecs.field_descs()[unsafe_offset=first + i]
            var options = choice_count(cid, ids, fd)
            if cmd.kind == CMD_SET_SCENE_CHOICE:
                if i == Int(cmd.arg1) and Int(cmd.flags) < options:
                    changed = write_choice(state.ecs, eid, cid, i, UInt32(cmd.flags))
                continue
            var addr = field_address(state.ecs, eid, cid, fd)
            if addr == 0 or (fd.flags & FIELD_FLAG_UI_READONLY) != 0:
                continue
            if fd.dtype_code == DTYPE_F32:
                var value = numeric_default(cid, ids, fd)
                if Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(addr))[] != value:
                    changed |= inspector_write_field_f32(state.ecs, eid, cid, i, value, resetting_section=True)
            elif cid == ids.light_cid and i == 11:
                changed |= write_light_flag(state.ecs, eid, cid, LIGHT_FLAG_ENABLED, 1)
                changed |= write_light_flag(state.ecs, eid, cid, LIGHT_FLAG_CAST_SHADOWS, 1)
            elif options > 0 and Pointer[UInt32, ImmutAnyOrigin](unsafe_from_address=Int(addr))[] < UInt32(options):
                changed |= write_choice(state.ecs, eid, cid, i, choice_default(cid, ids))
        if not changed:
            return CommandResult.fail()
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        if eid == state.inspector_entity and cmd.kind == CMD_RESET_PROPERTIES:
            state.inspector_input.accept_numeric(cid)
        state.layout_dirty = 1
        return CommandResult.success(eid)

    if cmd.kind == CMD_SET_FIELD_F32 or cmd.kind == CMD_SET_COLOR:
        var key = cmd.merge_key
        if cmd.kind == CMD_SET_COLOR:
            var ids = rhi_lookup_scene_comp_ids(state.ecs)
            if not write_scene_color(state.ecs, eid, ids, cmd.arg0, cmd.arg1):
                return CommandResult.fail(CMD_ERR_FAILED)
            key = 0
        elif not inspector_write_field_f32(state.ecs, eid, Int(cmd.arg0), Int(cmd.arg1), cmd.f0):
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, eid, alloc_fn, free_fn, key, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        if eid == state.inspector_entity and state.inspector_input.error_id != 0:
            if cmd.kind == CMD_SET_COLOR:
                var channels = _rgb_location(rhi_lookup_scene_comp_ids(state.ecs), cmd.arg0)
                state.inspector_input.accept_numeric(channels[0], channels[1], 3)
            else:
                state.inspector_input.accept_numeric(Int(cmd.arg0), Int(cmd.arg1))
        state.layout_dirty = 1
        return CommandResult.success(eid)

    if cmd.kind == CMD_TOGGLE_VELOCITY or cmd.kind == CMD_TOGGLE_DATA:
        if not ecs_is_alive(state.ecs, eid):
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        var mask = state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask
        var comp_bit = COMP_VELOCITY if cmd.kind == CMD_TOGGLE_VELOCITY else COMP_DATA
        var remove_flag: UInt32 = 1 if (mask & comp_bit) != 0 else 0
        if not ecs_transition_component(state.ecs, alloc_fn, free_fn, eid, comp_bit, remove_flag):
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        return CommandResult.success(eid)

    if cmd.kind == CMD_CYCLE_MATERIAL:
        if not ecs_is_alive(state.ecs, eid):
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        var hdr = slab_header(rec.slab_ptr)[]
        if not slab_has_col(hdr, COL_PACKED_META):
            return CommandResult.fail(CMD_ERR_FAILED)
        var r = Int(rec.row_in_slab)
        var cur_meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=r]
        var cur_m = unpack_material_id(cur_meta)
        var nxt_m = state.materials.resolve(cur_m, cmd.arg0)
        if nxt_m == 0:
            return CommandResult.fail()
        if nxt_m == cur_m:
            return CommandResult.success(eid, cur_m)
        var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)
        meta[unsafe_offset=r] = (cur_meta & 0xFFFF0000) | nxt_m
        if state.mode == EDITOR_MODE_EDIT:
            if not undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0, cmd.kind):
                meta[unsafe_offset=r] = cur_meta
                return CommandResult.fail()
        slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
        state.layout_dirty = 1
        return CommandResult.success(eid, nxt_m)

    if cmd.kind == CMD_SET_SELECTION:
        if cmd.entity_id == INVALID_ENTITY:
            state.tree_selection.clear()
            state.selected_entity_id = INVALID_ENTITY
            state.layout_dirty = 1
            return CommandResult.success(INVALID_ENTITY, 0)
        if not ecs_is_alive(state.ecs, eid):
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        state.selected_entity_id = eid
        state.layout_dirty = 1
        return CommandResult.success(eid, entity_index(eid))

    if cmd.kind == CMD_SET_VISIBILITY:
        if not ecs_is_alive(state.ecs, eid):
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        var hidden = (state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_DISABLED) != 0
        var want = cmd.arg0  # 0=hide, 1=show, 2=toggle
        var need = (want == 2) or (want == 1 and hidden) or (want == 0 and not hidden)
        if need:
            if not ecs_transition_component(state.ecs, alloc_fn, free_fn, eid, COMP_DISABLED, UInt32(1) if hidden else UInt32(0)):
                return CommandResult.fail(CMD_ERR_FAILED)
            if state.mode == EDITOR_MODE_EDIT:
                if not record_edit(state, state.selected_entity_id, alloc_fn, free_fn, 0, cmd.kind):
                    return CommandResult.fail(CMD_ERR_HISTORY)
            state.layout_dirty = 1
            editor_set_status(state, "Entity shown" if hidden else "Entity hidden")
        return CommandResult.success(eid)

    if cmd.kind == CMD_SET_CAMERA:
        if not (finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) and finite_value(cmd.f4) and finite_value(cmd.f5)):
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        var zoom = cmd.camera_zoom()
        if (cmd.flags & CMD_FLAG_HAS_YAW) != 0 and not finite_value(zoom):
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        if (cmd.flags & CMD_FLAG_HAS_X) != 0: state.ecs.cam_yaw = cmd.f0
        if (cmd.flags & CMD_FLAG_HAS_Y) != 0: state.ecs.cam_pitch = min(max(cmd.f1, Float32(-1.45)), Float32(1.45))
        if (cmd.flags & CMD_FLAG_HAS_Z) != 0: state.ecs.cam_dist = min(max(cmd.f2, Float32(0.5)), Float32(250.0))
        if (cmd.flags & CMD_FLAG_HAS_SCALE) != 0:
            state.ecs.cam_target_x = cmd.f3; state.ecs.cam_target_y = cmd.f4; state.ecs.cam_target_z = cmd.f5
        if (cmd.flags & CMD_FLAG_HAS_YAW) != 0:
            state.ortho_zoom = min(max(zoom, Float32(0.4)), Float32(30.0))
        state.layout_dirty = 1
        return CommandResult.success()

    if cmd.kind == CMD_FOCUS_SELECTED:
        var tel = ecs_get_telemetry(state.ecs, eid)
        if tel.alive == 0:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var target_dist = min(max(state.ecs.cam_dist, Float32(2.6)), Float32(5.5))
        if cmd.source == CMD_SRC_HUMAN and cmd.arg0 == 0:
            state.cam_anim_goal_tx = tel.world_x
            state.cam_anim_goal_ty = tel.world_y
            state.cam_anim_goal_tz = tel.world_z
            state.cam_anim_goal_dist = target_dist
            state.cam_anim_active = 1
        else:
            state.ecs.cam_target_x = tel.world_x
            state.ecs.cam_target_y = tel.world_y
            state.ecs.cam_target_z = tel.world_z
            state.ecs.cam_dist = target_dist
            state.cam_anim_active = 0
        state.layout_dirty = 1
        editor_set_status(state, "Camera focused on selection")
        return CommandResult.success(eid)

    if cmd.kind == CMD_SET_INSPECTOR_SECTION:
        if cmd.arg0 > 3:
            return CommandResult.fail()
        if cmd.arg0 != 0:
            var ids = rhi_lookup_scene_comp_ids(state.ecs)
            var cid = ids.material_cid if cmd.arg0 == 1 else (ids.light_cid if cmd.arg0 == 2 else ids.camera_cid)
            if cid < 0 or ecs_get_planar_leaf_ptr(state.ecs, state.selected_entity_id, cid, 0) == 0:
                return CommandResult.fail()
            state.inspector_input.collapsed[cid >> 6] &= ~(UInt64(1) << UInt64(cid & 63))
        state.inspector_section = cmd.arg0
        state.insp_scroll.scroll_y = 0
        state.mat_picker.open = False
        state.inspector_input.filtering = False
        state.inspector_input.changed_only = False
        state.inspector_input.length = 0
        state.layout_dirty = 1
        return CommandResult.success(INVALID_ENTITY, cmd.arg0)

    if cmd.kind == CMD_SET_MATERIAL_PREVIEW or cmd.kind == CMD_SET_SCENE_ICONS:
        if cmd.arg0 > UInt32(1 if cmd.kind == CMD_SET_SCENE_ICONS else 3):
            return CommandResult.fail()
        if cmd.kind == CMD_SET_SCENE_ICONS:
            state.scene_icons = cmd.arg0 == 1
        else:
            state.material_preview = cmd.arg0
        state.layout_dirty = 1
        return CommandResult.success(INVALID_ENTITY, cmd.arg0)

    if cmd.kind == CMD_SET_VIEW_MODE:
        state.view_mode = cmd.arg0 if cmd.arg0 <= VIEW_MODE_UI else VIEW_MODE_3D
        state.layout_dirty = 1
        editor_set_status(state, "View: 3D Perspective" if state.view_mode == VIEW_MODE_3D else ("View: 2D Orthographic" if state.view_mode == VIEW_MODE_2D else "View: UI Canvas"))
        return CommandResult.success(INVALID_ENTITY, state.view_mode)

    if cmd.kind == CMD_SET_THEME:
        if (cmd.flags & CMD_FLAG_HAS_LIGHT) != 0:
            ui_set_theme(state.ui_ctx, cmd.arg0 != 0, state.ui_ctx.theme.accent_id, state.custom_accent_rgba)
        if (cmd.flags & CMD_FLAG_HAS_ACCENT) != 0:
            editor_set_custom_accent(state, cmd.arg1)
        state.layout_dirty = 1
        return CommandResult.success()

    if cmd.kind == CMD_UNDO:
        var before = Int(state.undo.cursor)
        if state.mode == EDITOR_MODE_EDIT and undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
            if before != Int(state.undo.cursor):
                _swap_open_document(state, frame, before)
            state.layout_dirty = 1
            state.tree_selection.clear()
            editor_set_status(state, "Undo")
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail(CMD_ERR_FAILED)

    if cmd.kind == CMD_REDO:
        if state.mode == EDITOR_MODE_EDIT and undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
            _swap_open_document(state, frame, Int(state.undo.cursor))
            state.layout_dirty = 1
            state.tree_selection.clear()
            editor_set_status(state, "Redo")
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail(CMD_ERR_FAILED)

    if cmd.kind == CMD_CHECKPOINT_SAVE:
        var tlen = min(Int(cmd.tag_len), 8)
        var tbuf = cmd.tag
        var cid = checkpoint_save_named(
            state.checkpoints, state.ecs, state.selected_entity_id, state.view_mode, state.now_s,
            Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=tbuf))), tlen,
            alloc_fn, free_fn,
        )
        _ = tbuf[0]
        if cid == 0:
            return CommandResult.fail(CMD_ERR_FAILED)
        state.layout_dirty = 1
        editor_set_status(state, "Saved RAM checkpoint")
        return CommandResult.success(state.selected_entity_id, cid)

    if cmd.kind == CMD_CHECKPOINT_RESTORE:
        if state.mode != EDITOR_MODE_EDIT:
            return CommandResult.fail(CMD_ERR_PIE_ACTIVE)
        if not checkpoint_restore_by_id(state.checkpoints, cmd.arg0, state.ecs, state.selected_entity_id, state.view_mode, alloc_fn, free_fn):
            return CommandResult.fail(CMD_ERR_FAILED)
        if not record_edit(state, state.selected_entity_id, alloc_fn, free_fn, 0, cmd.kind):
            return CommandResult.fail(CMD_ERR_HISTORY)
        state.ai.agent_burst_armed = 1
        state.layout_dirty = 1
        editor_set_status(state, "Restored pre-agent checkpoint" if cmd.arg0 == 0 else "Restored RAM checkpoint")
        return CommandResult.success(state.selected_entity_id, cmd.arg0)

    if cmd.kind == CMD_PLAY_TOGGLE:
        if state.mode == EDITOR_MODE_EDIT:
            if not pie_enter(state, alloc_fn, free_fn):
                return CommandResult.fail()
        else:
            pie_toggle_pause(state)
        return CommandResult.success()

    if cmd.kind == CMD_PLAY_STOP:
        if not pie_stop(state, alloc_fn, free_fn):
            return CommandResult.fail()
        return CommandResult.success()

    if cmd.kind == CMD_NEW_SCENE:
        if not scene_create_empty(state, frame, cmd.kind, alloc_fn, free_fn):
            editor_set_status(state, "New scene failed. Current scene kept", LOG_WARN)
            return CommandResult.fail()
        return CommandResult.success(state.selected_entity_id)

    if cmd.kind == CMD_SAVE_SCENE:
        var rc = scene_save_default(state, frame, alloc_fn, free_fn, (cmd.flags & CMD_FLAG_CREATE_ONLY) != 0)
        if rc == VFS_ERR_DUPLICATE:
            return CommandResult.fail(CMD_ERR_FILE_EXISTS)
        if rc == VFS_OK: state.layout_dirty = 1
        return CommandResult.success() if rc == VFS_OK else CommandResult.fail()

    if cmd.kind == CMD_OPEN_PROJECT:
        if open_project(state, frame, Int(cmd.arg0), alloc_fn, free_fn):
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail(CMD_ERR_FAILED)

    if cmd.kind == CMD_LOAD_SCENE:
        var loaded = scene_load_default(state, frame, alloc_fn, free_fn) == VFS_OK
        if loaded: state.layout_dirty = 1
        return CommandResult.success() if loaded else CommandResult.fail(CMD_ERR_FAILED)

    if cmd.kind == CMD_SET_SIRIUS_GI:
        frame.sirius_guiding_enabled = cmd.arg0 if cmd.arg0 <= 1 else (UInt32(0) if frame.sirius_guiding_enabled != 0 else UInt32(1))
        state.document.guiding = frame.sirius_guiding_enabled
        state.layout_dirty = 1
        editor_set_status(state, "Sirius GI ON" if frame.sirius_guiding_enabled != 0 else "Sirius GI OFF")
        return CommandResult.success(INVALID_ENTITY, frame.sirius_guiding_enabled)

    if cmd.kind == CMD_AUDIO_IMPACT:
        var vel = cmd.f3 if cmd.f3 > Float32(0.0) else Float32(0.85)
        var ps = cmd.f4 if cmd.f4 > Float32(0.0) else Float32(1.0)
        var m = audio_trigger_modal_impact(state.audio, Int32(cmd.arg0), Vec3f(cmd.f0, cmd.f1, cmd.f2), vel, ps)
        if m < 0:
            return CommandResult.fail(CMD_ERR_FAILED)
        editor_set_status(state, "Audio: Modal impact triggered")
        return CommandResult.success(INVALID_ENTITY, UInt32(m))

    if cmd.kind == CMD_AUDIO_BAKE_FDTD:
        var aud_tbl_ptr: UInt64 = 0
        if frame.io_table_ptr != 0:
            aud_tbl_ptr = Pointer[HostIoTable, ImmutAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[].audio_table_ptr
        var steps = Int(cmd.arg0) if cmd.arg0 >= 64 and cmd.arg0 <= 2048 else 512
        var brc = audio_bake_room_fdtd(state.audio, alloc_fn, free_fn, aud_tbl_ptr, 48, 48, 1, 24000, steps)
        if brc != 0:
            return CommandResult.fail(CMD_ERR_FAILED)
        editor_set_status(state, "Audio: Baked GPU FDTD IR" if state.audio.fdtd_used_gpu != 0 else "Audio: Baked CPU FDTD IR")
        return CommandResult.success(INVALID_ENTITY, state.audio.fdtd_ir_len)

    if cmd.kind == CMD_REPLACE_MESH:
        if replace_mesh(state, eid, cmd.arg0, alloc_fn, free_fn):
            return CommandResult.success(eid)
        return CommandResult.fail()
    if cmd.kind == CMD_SPAWN_PRIMITIVE:
        if cmd.arg0 == 0 or cmd.arg0 > 11 or (cmd.arg0 <= 6 and not state.meshes.available(cmd.arg0)):
            return CommandResult.fail()
        if not (finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2)):
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        var cids = rhi_register_scene_components(state.ecs, alloc_fn, free_fn)
        var px = cmd.f0 if (cmd.flags & CMD_FLAG_HAS_X) != 0 else Float32(0.0)
        var py = cmd.f1 if (cmd.flags & CMD_FLAG_HAS_Y) != 0 else Float32(1.25)
        var pz = cmd.f2 if (cmd.flags & CMD_FLAG_HAS_Z) != 0 else Float32(0.0)
        var sp = ecs_spawn_primitive(
            state.ecs, cids, cmd.arg0, px, py, pz, alloc_fn, free_fn, state.ecs.root_entity_id
        )
        if sp == INVALID_ENTITY:
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.meshes.published and cmd.arg0 <= 6:
            _ = change_mesh(state.ecs, sp, Int(state.meshes.slots[Int(cmd.arg0) - 1]))
        if tree_parent(state.ecs, sp) != state.ecs.root_entity_id or state.ecs.wave_slots()[unsafe_offset=Int(entity_index(sp))] == 0:
            _ = ecs_despawn_recursive(state.ecs, sp)
            return CommandResult.fail()
        # A following group or focus command can read the world position before the next tick.
        _ = ecs_propagate_waves(state.ecs, True)
        editor_set_expanded(state, state.ecs.root_entity_id, True)
        state.selected_entity_id = sp
        if state.mode == EDITOR_MODE_EDIT and cmd.arg1 == 0:
            if not record_edit(state, sp, alloc_fn, free_fn, cmd.merge_key, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Object created")
        return CommandResult.success(sp, entity_index(sp))

    if cmd.kind == CMD_ATTACH_SCENE_COMP:
        if not ecs_is_alive(state.ecs, eid):
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        if not attach_scene_component(state.ecs, eid, cmd.arg0, alloc_fn, free_fn):
            return CommandResult.fail(CMD_ERR_FAILED)
        if state.mode == EDITOR_MODE_EDIT:
            if not record_edit(state, eid, alloc_fn, free_fn, 0, cmd.kind):
                return CommandResult.fail(CMD_ERR_HISTORY)
        state.layout_dirty = 1
        editor_set_status(state, "Attached scene component")
        return CommandResult.success(eid, cmd.arg0)

    if cmd.kind == CMD_SET_ANIM:
        if not (finite_value(cmd.f0) and finite_value(cmd.f1)):
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        var slot = Int(cmd.arg0)
        if slot < 0 or slot >= Int(state.skin.slot_count):
            return CommandResult.fail(CMD_ERR_FAILED)
        var sl = skin_runtime_get_slot(state.skin, slot)
        if cmd.arg1 == 0:
            skin_runtime_set_playback(state.skin, slot, sl.speed, cmd.f0 > Float32(0.5))
            editor_set_status(state, "Animation: Playing" if cmd.f0 > Float32(0.5) else "Animation: Paused")
        elif cmd.arg1 == 1:
            var tgt = UInt32(max(Int(cmd.f0), 0))
            var dur = cmd.f1 if cmd.f1 >= Float32(0.0) else Float32(0.25)
            skin_runtime_crossfade_clip(state.skin, slot, tgt, dur)
            editor_set_status(state, "Animation: Crossfade clip")
        elif cmd.arg1 == 2:
            skin_runtime_set_playback(state.skin, slot, cmd.f0, sl.playing != 0)
            editor_set_status(state, "Animation: Speed updated")
        elif cmd.arg1 == 3:
            skin_runtime_set_morph_weight(state.skin, slot, Int(cmd.f0), cmd.f1)
            editor_set_status(state, "Animation: Morph weight updated")
        elif cmd.arg1 == 4:
            skin_runtime_fsm_trigger(state.skin, slot, UInt32(max(Int(cmd.f0), 0)))
            editor_set_status(state, "Animation: FSM trigger fired")
        elif cmd.arg1 == 5:
            skin_runtime_set_layer(state.skin, slot, UInt32(max(Int(cmd.f0), 0)), UInt32(max(Int(cmd.f2), 0)), cmd.f1, cmd.f3 > Float32(0.5))
            editor_set_status(state, "Animation: Layer updated")
        elif cmd.arg1 == 6:
            var ikm = UInt32(max(Int(cmd.f0), 0))
            var ikb = UInt32(max(Int(cmd.f1), 0))
            var ikw = cmd.f2 if cmd.f2 > Float32(0.0) else Float32(1.0)
            var tgt = Vec3f(cmd.f3, cmd.f4, cmd.f5)
            if ikm == SKIN_IK_LOOK_AT:
                skin_runtime_set_look_at_ik(state.skin, slot, ikb, tgt, ikw)
            elif ikm == SKIN_IK_TWO_BONE:
                skin_runtime_set_two_bone_ik(state.skin, slot, SKIN_BONE_AUTO, SKIN_BONE_AUTO, ikb, tgt, Vec3f(0.0, 0.0, 1.0), ikw)
            else:
                skin_runtime_clear_ik(state.skin, slot)
            editor_set_status(state, "Animation: IK updated")
        else:
            return CommandResult.fail(CMD_ERR_FAILED)
        state.layout_dirty = 1
        return CommandResult.success(INVALID_ENTITY, cmd.arg0)

    return CommandResult.fail(CMD_ERR_FAILED)
