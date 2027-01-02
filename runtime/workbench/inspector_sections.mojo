"""Selection-aware property navigation. Search always spans every component."""

from abi.host import FrameState, AllocPagesFn, FreePagesFn
from ecs import Entity
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.registry import CompMask256
from ecs.world import ecs_get_telemetry, ecs_has_component
from scene.scene_components import JOINT_COMP_DISTANCE, JOINT_COMP_HINGE, SceneCompIds
from scene.scene_refs import MAX_SCENE_ROLE_SLOTS, ecs_role_bindings
from sim_runtime import joint_holder, sim_has_body, sim_joint_travel
from ui.ui import (
    ICON_CAMERA, ICON_CHILD, ICON_LIGHT, ICON_MATERIAL, ICON_GRID, ICON_COLOR_PICK, ICON_SPHERE,
    ICON_KEYS, ICON_RENDER, ICON_TRANSFORM, ICON_VELOCITY, UiRect, ui_button, ui_emit_icon_ctx, ui_id, ui_id_u64,
    UI_BTN_LEFT, UI_CURSOR_POINTER, ui_hit_test, ui_label, ui_next_rect, ui_panel, ui_toggle_pill, ui_tooltip,
)
from workbench.commands import (
    CMD_BIND_ROLE, CMD_SET_FIELD_F32, CMD_SET_SELECTION, CMD_SET_INSPECTOR_SECTION, CMD_UNBIND_ROLE, EditorCommand,
    editor_dispatch_command,
)
from workbench.hierarchy import editor_entity_icon_and_name
from workbench.hierarchy_move import tree_parent
from workbench.joints import JOINT_TARGET, joint_of
from workbench.role_names import ROLE_NAME_SLOTS
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState
from workbench.state_fmt import LabelText, text_span, ui_label_span, ui_text_field


def parent_link(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64, cids: SceneCompIds,
    crumb: UiRect, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Return true when navigation invalidates the current inspector contents."""
    var th = state.ui_ctx.theme
    var label = LabelText[96]()
    var parent = tree_parent(state.ecs, eid)
    var link_color = th.text_secondary
    if parent != INVALID_ENTITY:
        var parent_tel = ecs_get_telemetry(state.ecs.raw(), parent)
        var parent_name = editor_entity_icon_and_name(state.ecs, cids, parent, parent_tel.prefab_id, state.meshes, frame.render_table())
        label.text("Parent  /  ")
        label.text(parent_name[1])
        label.text("  #")
        label.u64(UInt64(entity_index(parent)))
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
        label.text("Scene root")
    ui_label_span(state.ui_ctx, crumb, label.span(), link_color, th.font_sm)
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


def group_field(mut state: EditorWorldState, eid: UInt64, ids: SceneCompIds, cid: Int, index: Int):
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
    elif cid == ids.joint_cid:
        if index == 3: property_group(state, String("Other anchor"), ICON_CHILD)
        if index == 6: property_group(state, String("Own anchor"), ICON_CHILD)
        if index == 9: property_group(state, String("Axis"), ICON_TRANSFORM)
        if index == 13: property_group(state, String("Spring"), ICON_GRID)
        if index == 15: property_group(state, String("Limits"), ICON_GRID)
        if index == 16 and joint_of(state.ecs, eid).value().kind == JOINT_COMP_DISTANCE:
            property_group(state, String("Cone"), ICON_GRID)
        if index == 17: property_group(state, String("Motor"), ICON_VELOCITY)


def draw_joint_status(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64, ids: SceneCompIds,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """What a joint holds on to, or why it does nothing. In Edit it can be anchored again after a move, and Play shows how
    far it went."""
    var joint = joint_of(state.ecs, eid)
    if not joint:
        return
    var th = state.ui_ctx.theme
    var target = joint.value().target_entity
    var holder = joint_holder(state.ecs, eid, target)
    var other = holder != INVALID_ENTITY
    ref raw = state.ecs.raw()
    var problem = StaticString("")
    if other and not state.ecs.is_alive(Entity.from_raw(holder)):
        problem = "The other object is gone"
    elif not sim_has_body(state.ecs, eid):
        problem = "This object has no body"
    elif other and not sim_has_body(state.ecs, holder):
        problem = "The other object has no body"
    elif not ecs_has_component(raw, eid, 1) and not (other and ecs_has_component(raw, holder, 1)):
        problem = "Neither object has Velocity"
    var text = LabelText[96]()
    if problem.byte_length() > 0:
        text.text(problem)
    elif not other:
        text.text("Holds on to the ground")
    else:
        var prefab = ecs_get_telemetry(raw, holder).prefab_id
        text.text("Holds on to ")
        text.text(editor_entity_icon_and_name(state.ecs, ids, holder, prefab, state.meshes, frame.render_table())[1])
        text.text(" #")
        text.u64(UInt64(entity_index(holder)))
    var row = ui_next_rect(state.ui_ctx, 0, th.scaled(22))
    if state.mode == EDITOR_MODE_EDIT and problem.byte_length() == 0:
        var w = min(th.scaled(96), row.w)
        row.w -= w
        if ui_button(state.ui_ctx, ui_id("joint_anchor"), UiRect(row.x1(), row.y, w, row.h), String("Anchor here")):
            var cmd = EditorCommand.make(CMD_SET_FIELD_F32)
            cmd.entity_id = eid
            cmd.arg0 = UInt32(ids.joint_cid)
            cmd.arg1 = UInt32(JOINT_TARGET)
            cmd.f0 = Float32(entity_index(target))
            _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    ui_label_span(state.ui_ctx, row, text.span(), th.warning if problem.byte_length() > 0 else th.text_secondary, th.font_sm)
    if state.mode != EDITOR_MODE_EDIT and joint.value().kind >= JOINT_COMP_HINGE:
        var hinge = joint.value().kind == JOINT_COMP_HINGE
        var way = LabelText[32]()
        way.text("Angle " if hinge else "Travel ")
        way.f32(sim_joint_travel(state.ecs, eid), 3)
        way.text(" rad" if hinge else " m")
        ui_label_span(state.ui_ctx, ui_next_rect(state.ui_ctx, 0, th.scaled(18)), way.span(), th.text_primary, th.font_sm)


def _set_role(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64, role: UInt64, bind: Bool,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var cmd = EditorCommand.make(CMD_BIND_ROLE if bind else CMD_UNBIND_ROLE)
    cmd.entity_id = eid
    cmd.arg0 = UInt32(role & 0xFFFFFFFF)
    cmd.arg1 = UInt32(role >> 32)
    _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)


def shows_roles(state: EditorWorldState, eid: UInt64) -> Bool:
    """Whether an object has a role, or the user asked for its roles."""
    var bindings = ecs_role_bindings(state.ecs)
    for i in range(MAX_SCENE_ROLE_SLOTS):
        if bindings.get_role(i) != 0 and bindings.get_target(i) == eid:
            return True
    return state.inspector_input.role_open


def draw_roles(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """The names by which project systems find an object. Those it has are lit, and a click gives or takes one."""
    var bindings = ecs_role_bindings(state.ecs)
    var roles = Array[UInt64, ROLE_NAME_SLOTS + MAX_SCENE_ROLE_SLOTS](fill=0)
    var count = state.role_names.count
    for i in range(count):
        roles[i] = state.role_names.names[i].role
    for i in range(MAX_SCENE_ROLE_SLOTS):
        if bindings.get_target(i) == eid and bindings.get_role(i) != 0 and state.role_names.find(bindings.get_role(i)) < 0:
            roles[count] = bindings.get_role(i)
            count += 1
    var th = state.ui_ctx.theme
    property_group(state, String("Role"), ICON_KEYS)
    var row = UiRect.empty()
    for i in range(count):
        if i % 3 == 0:
            row = ui_next_rect(state.ui_ctx, 0, th.scaled(23))
        var w = (row.w - 2 * th.pad_xs) / 3
        var pill = UiRect(row.x + Float32(i % 3) * (w + th.pad_xs), row.y, w, row.h)
        var slot = bindings.find_slot(roles[i])
        var lit = slot >= 0 and bindings.get_target(slot) == eid
        var clicked = ui_toggle_pill(state.ui_ctx, ui_id_u64(ui_id("role"), roles[i]), pill, String(""), lit)
        var label = LabelText[32]()
        if i < state.role_names.count:
            label.text(state.role_names.text(i))
        else:
            label.text("Unnamed")
        ui_label_span(state.ui_ctx, pill.inset_xy(th.pad_xs, 0), label.span(), th.text_primary, th.font_sm, False, True)
        if clicked:
            _set_role(state, frame, eid, roles[i], not lit, alloc_fn, free_fn)
            return

    # As in the numeric fields, a click on another object ends the edit on this one.
    var id = ui_id_u64(ui_id("insp_role"), eid)
    var editing = state.ui_ctx.input.focused_id == id and state.ui_ctx.input.text_edit.active
    var field = ui_text_field(
        state.ui_ctx, id, ui_next_rect(state.ui_ctx, 0, th.scaled(24)), state.inspector_input.role,
        state.inspector_input.role_length, String("New role, then Enter"),
    )
    if field.editing:
        state.inspector_input.text_owner = id
        state.inspector_input.modified |= state.ui_ctx.input.text_edit.changed
    elif editing:
        var length = Int(state.inspector_input.role_length) if field.committed else 0
        state.inspector_input.role_length = 0
        state.inspector_input.text_owner = 0
        state.inspector_input.modified = False
        if length > 0:
            var role = state.role_names.add(text_span(state.inspector_input.role, length))
            _set_role(state, frame, eid, role, True, alloc_fn, free_fn)
