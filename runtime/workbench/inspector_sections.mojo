"""Selection-aware property navigation. Search always spans every component."""

from abi.host import FrameState, AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.registry import CompMask256
from ecs.world import ecs_get_telemetry
from scene.scene_components import SceneCompIds
from ui.ui import (
    ICON_CAMERA, ICON_LIGHT, ICON_MATERIAL, ICON_GRID, ICON_COLOR_PICK, ICON_SPHERE,
    ICON_RENDER, ICON_TRANSFORM, UiRect, ui_emit_icon_ctx, ui_id, ui_id_u64,
    UI_BTN_LEFT, UI_CURSOR_POINTER, ui_hit_test, ui_label, ui_next_rect, ui_panel, ui_toggle_pill, ui_tooltip,
)
from workbench.commands import (
    CMD_SET_SELECTION, CMD_SET_INSPECTOR_SECTION, EditorCommand, editor_dispatch_command,
)
from workbench.hierarchy import editor_entity_icon_and_name
from workbench.hierarchy_move import tree_parent
from workbench.state import EditorWorldState, fmt_str, fmt_u64, ui_label_bytes


def parent_link(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64, cids: SceneCompIds,
    crumb: UiRect, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Return true when navigation invalidates the current inspector contents."""
    var th = state.ui_ctx.theme
    var sbuf = Array[UInt8, 64](fill=0)
    var sp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(sbuf.unsafe_ptr()))
    var sn = 0
    var parent = tree_parent(state.ecs, eid)
    var link_color = th.text_secondary
    if parent != INVALID_ENTITY:
        var parent_tel = ecs_get_telemetry(state.ecs, parent)
        var parent_name = editor_entity_icon_and_name(state.ecs, cids, parent, parent_tel.prefab_id, state.meshes)
        fmt_str(sp, sn, 64, "Parent  /  ")
        fmt_str(sp, sn, 64, parent_name[1])
        fmt_str(sp, sn, 64, "  #")
        fmt_u64(sp, sn, 64, UInt64(entity_index(parent)))
        link_color = th.text_primary if th.custom_accent != 0 else th.accent
        var id = ui_id_u64(ui_id("insp_parent"), eid)
        var hovered = state.add_comp_open == 0 and not state.mat_picker.open and ui_hit_test(state.ui_ctx, crumb)
        if hovered:
            state.ui_ctx.input.hot_id = id
            state.ui_ctx.input.hover_consumed = True
            state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
            ui_panel(state.ui_ctx, crumb, th.accent_soft, 0, th.radius_sm, 0)
            ui_tooltip(state.ui_ctx, crumb, String("Select parent"))
            if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
                state.ui_ctx.input.active_id = id
        if state.ui_ctx.input.active_id == id and state.ui_ctx.input.mouse_released(UI_BTN_LEFT):
            state.ui_ctx.input.active_id = 0
            if hovered:
                var select = EditorCommand.make(CMD_SET_SELECTION)
                select.entity_id = parent
                if editor_dispatch_command(state, frame, select, alloc_fn, free_fn).ok:
                    state.tree_selection.clear()
                    state.pending_pick_click = 0
                    _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_SET_INSPECTOR_SECTION), alloc_fn, free_fn)
                    return True
    else:
        fmt_str(sp, sn, 64, "Scene root")
    ui_label_bytes(state.ui_ctx, crumb, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(sp)), sn, link_color, th.font_sm)
    _ = sbuf.unsafe_ptr()
    return False


def section_id(ids: SceneCompIds, section: UInt32) -> Int:
    if section == 1: return ids.material_cid
    if section == 2: return ids.light_cid
    if section == 3: return ids.camera_cid
    return -1


def section_bar(
    mut state: EditorWorldState, mut frame: FrameState, mask: CompMask256, ids: SceneCompIds,
    rect: UiRect, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Float32:
    var count = 1
    var valid = state.inspector_section == 0
    for i in range(1, 4):
        var cid = section_id(ids, UInt32(i))
        if cid >= 0 and mask.has(cid):
            count += 1
            if state.inspector_section == UInt32(i): valid = True
    if not valid: state.inspector_section = 0
    if count == 1 or state.inspector_input.filtering:
        return 0
    var th = state.ui_ctx.theme
    var x = rect.x + th.pad_sm
    var w = (rect.w - 2 * th.pad_sm - Float32(count - 1) * th.pad_xs) / Float32(count)
    var h = th.scaled(28)
    for i in range(4):
        var mode = UInt32(i)
        var cid = section_id(ids, mode)
        if i != 0 and (cid < 0 or not mask.has(cid)): continue
        var label = String("All")
        var icon = ICON_GRID
        if i == 1: label = String("Material"); icon = ICON_MATERIAL
        if i == 2: label = String("Light"); icon = ICON_LIGHT
        if i == 3: label = String("Camera"); icon = ICON_CAMERA
        var tab = UiRect(x, rect.y + th.pad_xs, w, h)
        if ui_toggle_pill(state.ui_ctx, ui_id_u64(ui_id("section"), UInt64(i)), tab, label,
                          mode == state.inspector_section, icon if w >= th.scaled(95) else UInt32(0)):
            var cmd = EditorCommand.make(CMD_SET_INSPECTOR_SECTION)
            cmd.arg0 = mode
            _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
        x += w + th.pad_xs
    return h + th.pad_xs * 2


def property_group(mut state: EditorWorldState, label: String, icon: UInt32):
    var th = state.ui_ctx.theme
    var row = ui_next_rect(state.ui_ctx, 0, th.scaled(26))
    var d = th.scaled(14)
    var y = row.y + row.h * 0.6
    _ = ui_emit_icon_ctx(state.ui_ctx, row.x, y - d / 2, d, icon, th.accent,
                         state.ui_ctx.clip.current().intersect(row))
    var x = row.x + d + th.pad_sm
    ui_label(state.ui_ctx, UiRect(x, row.y + th.pad_xs, row.w - d, row.h - th.pad_xs),
             label, th.text_primary, th.font_md)
    var line = x + th.scaled(106)
    if row.x1() > line:
        ui_panel(state.ui_ctx, UiRect(line, y, row.x1() - line, 1), th.border, 0, 0, 0)


def group_field(mut state: EditorWorldState, ids: SceneCompIds, cid: Int, index: Int):
    if state.inspector_input.filtering:
        return
    if cid == ids.material_cid:
        if index == 0: property_group(state, String("Base color"), ICON_COLOR_PICK)
        if index == 3: property_group(state, String("Reflection"), ICON_SPHERE)
        if index == 6: property_group(state, String("Emission"), ICON_LIGHT)
        if index == 10: property_group(state, String("Finish and UV"), ICON_GRID)
    elif cid == ids.light_cid:
        if index == 1: property_group(state, String("Light output"), ICON_LIGHT)
        if index == 6: property_group(state, String("Direction"), ICON_TRANSFORM)
        if index == 9: property_group(state, String("Spot cone"), ICON_RENDER)
    elif cid == ids.camera_cid:
        if index == 2: property_group(state, String("Clipping"), ICON_CAMERA)
        if index == 4: property_group(state, String("Lens"), ICON_CAMERA)
        if index == 6: property_group(state, String("Orbit"), ICON_TRANSFORM)
