"""A read-only timeline keyed by revision, with the same commands as the toolbar."""

from ecs.archetype import entity_index, INVALID_ENTITY
from ui.ui import UiRect, ui_scroll_begin, ui_scroll_end, ui_id, ui_next_rect
from workbench.arrange import CMD_ALIGN, CMD_DISTRIBUTE
from workbench.commands import (
    CMD_SPAWN, CMD_SPAWN_CHILD, CMD_SPAWN_PRIMITIVE, CMD_DUPLICATE, CMD_DELETE, CMD_IMPORT_GLB,
    CMD_SET_TRANSFORM, CMD_SET_ROTATION, CMD_SET_FIELD_F32, CMD_SET_SCENE_CHOICE, CMD_RESET_PROPERTIES,
    CMD_SET_COLOR, CMD_CYCLE_MATERIAL, CMD_TOGGLE_VELOCITY, CMD_TOGGLE_DATA, CMD_SET_VISIBILITY,
    CMD_CHECKPOINT_RESTORE, CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_ATTACH_SCENE_COMP, CMD_REPARENT,
    CMD_GROUP, CMD_UNGROUP, CMD_REPLACE_MESH, CMD_SET_LIGHT_FLAG,
    CMD_SET_ANIM,
)
from workbench.state import EditorWorldState, UndoEntry, fmt_str, fmt_u64, ui_label_bytes


def describe_edit(action: UInt16) -> StaticString:
    if action == CMD_SPAWN or action == CMD_SPAWN_PRIMITIVE:
        return "Create object"
    if action == CMD_IMPORT_GLB:
        return "Import .glb"
    if action == CMD_SPAWN_CHILD:
        return "Create child"
    if action == CMD_REPLACE_MESH:
        return "Replace mesh"
    if action == CMD_DUPLICATE:
        return "Duplicate"
    if action == CMD_DELETE:
        return "Delete"
    if action == CMD_SET_TRANSFORM or action == CMD_SET_ROTATION:
        return "Transform"
    if action == CMD_SET_FIELD_F32 or action == CMD_SET_SCENE_CHOICE:
        return "Edit property"
    if action == CMD_RESET_PROPERTIES:
        return "Reset properties"
    if action == CMD_TOGGLE_VELOCITY or action == CMD_TOGGLE_DATA:
        return "Toggle component"
    if action == CMD_ATTACH_SCENE_COMP:
        return "Add component"
    if action == CMD_SET_COLOR:
        return "Edit color"
    if action == CMD_CYCLE_MATERIAL:
        return "Change material"
    if action == CMD_SET_LIGHT_FLAG:
        return "Edit light"
    if action == CMD_SET_ANIM:
        return "Edit animation"
    if action == CMD_SET_VISIBILITY:
        return "Change visibility"
    if action == CMD_CHECKPOINT_RESTORE:
        return "Restore checkpoint"
    if action == CMD_NEW_SCENE:
        return "New scene"
    if action == CMD_LOAD_SCENE:
        return "Open scene"
    if action == CMD_REPARENT:
        return "Change parent"
    if action == CMD_GROUP:
        return "Group selection"
    if action == CMD_UNGROUP:
        return "Ungroup"
    if action == CMD_ALIGN:
        return "Align selection"
    if action == CMD_DISTRIBUTE:
        return "Space selection"
    return "Scene edit"


def draw_history(mut state: EditorWorldState, rect: UiRect):
    var th = state.ui_ctx.theme
    _ = ui_scroll_begin(state.ui_ctx, ui_id("history_scroll"), rect, state.history_scroll, 0, th.pad_sm)
    for j in range(Int(state.undo.count)):
        var i = Int(state.undo.count) - j - 1
        var row = ui_next_rect(state.ui_ctx, 0, th.scaled(23))
        if not state.ui_ctx.clip.rect_visible(row):
            continue
        # A runtime index into a StaticTuple copies the whole tuple.
        ref item = Pointer(to=state.undo.entries).unsafe_bitcast[UndoEntry]()[unsafe_offset=i]
        var buf = Array[UInt8, 96](fill=0)
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
        var n = 0
        var active = i == Int(state.undo.cursor) and not state.undo.failed
        if active:
            fmt_str(p, n, 96, "Current    ")
        elif i > Int(state.undo.cursor):
            fmt_str(p, n, 96, "Redo    ")
        if item.revision == 0:
            fmt_str(p, n, 96, "Initial scene")
        else:
            fmt_str(p, n, 96, describe_edit(item.action))
            if item.source == 1:
                fmt_str(p, n, 96, "  [AI]")
            if item.selected_eid != INVALID_ENTITY:
                fmt_str(p, n, 96, "    Selection #")
                fmt_u64(p, n, 96, UInt64(entity_index(item.selected_eid)))
            if not state.document.untitled and item.revision == state.document.saved:
                fmt_str(p, n, 96, "    Saved")
        var color = th.accent if active else (th.text_muted if i > Int(state.undo.cursor) else th.text_primary)
        ui_label_bytes(state.ui_ctx, row, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p)), n, color, th.font_sm)
        _ = buf.unsafe_ptr()
    ui_scroll_end(state.ui_ctx, state.history_scroll)
