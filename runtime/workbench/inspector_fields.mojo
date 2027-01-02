"""Draw one component from its FieldDesc entries. The dtype and UI flags choose each row's widget."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs import World
from ecs.registry import (
    DTYPE_BOOL, DTYPE_F32, DTYPE_I32, DTYPE_I64, DTYPE_U32, FIELD_FLAG_UI_CHECKBOX, FIELD_FLAG_UI_READONLY,
    FIELD_FLAG_UI_VEC3_GROUP, FIELD_LEAF_SHIFT, FieldDesc,
)
from ecs.slab import COL_GPU_SLOT, COL_PACKED_META, unpack_material_id
from ecs.world import ecs_get_component_field_range
from physics.joint_bank import MIN_LENGTH
from scene.scene_components import (
    JOINT_COMP_DISTANCE, JOINT_COMP_HINGE, SceneCompIds, LIGHT_FLAG_ENABLED, LIGHT_FLAG_CAST_SHADOWS,
)
from scene.scene_state import scene_root
from ui.ui import (
    ICON_GPU_SLOT, UiRect, ui_checkbox, ui_emit_icon_ctx, ui_id, ui_id_u64, ui_measure_bytes_ctx, ui_next_rect,
)
from workbench.color_dialog import draw_color_row
from workbench.commands import CMD_SET_FIELD_F32, CMD_SET_LIGHT_FLAG, EditorCommand, editor_dispatch_command
from workbench.inspector_sections import group_field
from workbench.joints import JOINT_TARGET, joint_of
from workbench.inspector_values import (
    PropertyRange, choice_count, choice_default, field_value, has_numeric_defaults, inspector_read_field_f32,
    numeric_default, numeric_range, typed_whole,
)
from workbench.material_menu import draw_property_menu
from workbench.position import NumericTraversal, draw_numeric_field
from workbench.property_names import field_named, inspector_field_name
from workbench.rotation import ROTATION_ID
from workbench.scene_color import COLOR_ALBEDO, COLOR_EMISSION, COLOR_LIGHT
from workbench.state import EditorWorldState
from workbench.state_fmt import LabelText, ascii_contains_ci, text_ptr, ui_label_span


enum FieldWidget(TrivialRegisterPassable, Equatable):
    case vector
    case number
    case checkbox
    case integer
    case unsupported


def _is_vector_axis(fd: FieldDesc) -> Bool:
    return fd.dtype_code == DTYPE_F32 and (fd.flags & FIELD_FLAG_UI_VEC3_GROUP) != 0


def field_widget(world: World, start: Int, count: Int, index: Int) -> FieldWidget:
    """A vector covers `index` and the two fields after it."""
    var fds = world.raw().field_descs()
    var fd = fds[unsafe_offset=start + index]
    if fd.dtype_code == DTYPE_F32:
        if (
            index + 2 < count and _is_vector_axis(fd)
            and _is_vector_axis(fds[unsafe_offset=start + index + 1])
            and _is_vector_axis(fds[unsafe_offset=start + index + 2])
        ):
            return FieldWidget.vector
        return FieldWidget.number
    if fd.dtype_code == DTYPE_BOOL or (fd.flags & FIELD_FLAG_UI_CHECKBOX) != 0:
        return FieldWidget.checkbox
    if fd.dtype_code == DTYPE_U32 or fd.dtype_code == DTYPE_I32 or fd.dtype_code == DTYPE_I64:
        return FieldWidget.integer
    return FieldWidget.unsupported


@fieldwise_init
struct FieldRow(Copyable, Movable):
    var eid: UInt64
    var cid: Int
    var index: Int
    var fd: FieldDesc
    var ids: SceneCompIds

    def read_only(self) -> Bool:
        return (self.fd.flags & FIELD_FLAG_UI_READONLY) != 0

    def leaf(self) -> Int:
        return Int((self.fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)

    def widget_id(self, kind: String) -> UInt64:
        return ui_id_u64(ui_id(kind), UInt64(self.cid * 64 + self.index) ^ self.eid)


def search_matches(state: EditorWorldState, text: Span[UInt8, _]) -> Bool:
    return ascii_contains_ci(
        text.unsafe_ptr().as_imm(), len(text), text_ptr(state.inspector_input.search), Int(state.inspector_input.length),
    )


def field_label(fd: FieldDesc, light: Bool) -> LabelText[32]:
    var name = LabelText[32]()
    name.length = inspector_field_name(fd, name.buffer(), light)
    return name^


def field_changed(state: EditorWorldState, eid: UInt64, cid: Int, ids: SceneCompIds, fd: FieldDesc) -> Bool:
    if (fd.flags & FIELD_FLAG_UI_READONLY) != 0 or not has_numeric_defaults(cid, ids):
        return False
    if fd.dtype_code == DTYPE_F32:
        var number = field_value[DType.float32](state.ecs, eid, cid, fd)
        return Bool(number) and number.value() != numeric_default(cid, ids, fd)
    var light_flags = cid == ids.light_cid and field_named(fd, "flags")
    var options = choice_count(cid, ids, fd)
    if not light_flags and options == 0:
        return False
    var stored = field_value[DType.uint32](state.ecs, eid, cid, fd)
    if not stored:
        return False
    var value = stored.value()
    if light_flags:
        var mask = LIGHT_FLAG_ENABLED | LIGHT_FLAG_CAST_SHADOWS
        return (value & mask) != mask
    return value < UInt32(options) and value != choice_default(cid, ids)


def draw_rotation(
    mut state: EditorWorldState, mut traversal: NumericTraversal, mut frame: FrameState, eid: UInt64,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """Pitch, yaw and roll in degrees, on one row like the scale."""
    var th = state.ui_ctx.theme
    var r = ui_next_rect(state.ui_ctx, 0.0, th.scaled(22.0))
    var width = max((r.w - th.pad_xs * 2) / 3, Float32(0))
    var stacked = width < th.scaled(87)
    for axis in range(3):
        var part = UiRect(r.x + Float32(axis) * (width + th.pad_xs), r.y, width, r.h)
        if stacked:
            part = r if axis == 0 else ui_next_rect(state.ui_ctx, 0, th.scaled(22.0))
        var degrees: Float32 = 0
        _ = inspector_read_field_f32(state.ecs, eid, ROTATION_ID, axis, degrees)
        var limit = Float32(90 if axis == 0 else 180)
        draw_numeric_field(
            state, frame, traversal, eid, ROTATION_ID, axis, ui_id_u64(ui_id("insp_turn"), UInt64(axis) ^ eid), part,
            String("RX") if axis == 0 else (String("RY") if axis == 1 else String("RZ")),
            th.axis_x if axis == 0 else (th.axis_y if axis == 1 else th.axis_z),
            degrees, 0, PropertyRange(-limit, limit, 0.5), True, alloc_fn, free_fn,
        )


def _hidden(state: EditorWorldState, row: FieldRow) -> Bool:
    """The profiler view shows every field."""
    if state.profiler_open != 0:
        return False
    if row.cid == 3:
        return row.leaf() == COL_GPU_SLOT
    if row.cid == row.ids.acoustic_cid:
        return field_named(row.fd, "flags")
    if row.cid == row.ids.joint_cid:
        var joint = joint_of(state.ecs, row.eid)
        var kind = joint.value().kind if joint else UInt32(0)
        if field_named(row.fd, "rest_length"):
            return kind != JOINT_COMP_DISTANCE
        # A hinge and a slider have a free axis, with its limits and motor. A distance joint of length 0 is a ball joint,
        # whose cone takes the axis and the high limit.
        var ball = kind == JOINT_COMP_DISTANCE and joint and joint.value().rest_length <= MIN_LENGTH
        var of_axis = 9 <= row.index <= 11 or row.index >= 15
        var of_cone = 9 <= row.index <= 11 or row.index == 16
        return field_named(row.fd, "flags") or (kind < JOINT_COMP_HINGE and of_axis and not (ball and of_cone))
    var light = row.cid == row.ids.light_cid
    var env = row.cid == row.ids.env_cid
    if not light and not env and row.cid != row.ids.camera_cid:
        return False
    if field_named(row.fd, "pad0") or field_named(row.fd, "bookmark_slot"):
        return True
    # The renderer does not read these three yet.
    if env and (
        field_named(row.fd, "bloom_threshold") or field_named(row.fd, "bloom_strength") or field_named(row.fd, "fog_height")
    ):
        return True
    return not light and field_named(row.fd, "flags")


def _draw_vector(
    mut state: EditorWorldState, mut traversal: NumericTraversal, mut frame: FrameState, row: FieldRow, start: Int, rgb: Bool,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var th = state.ui_ctx.theme
    var row_h = th.scaled(22.0)
    var r = ui_next_rect(state.ui_ctx, 0.0, row_h)
    var v = Array[Float32, 3](fill=0)
    for axis in range(3):
        _ = inspector_read_field_f32(state.ecs, row.eid, row.cid, row.index + axis, v[axis])
    if row.read_only():
        var text = LabelText[48]()
        text.text("Position" if row.cid == 0 else ("Velocity" if row.cid == 1 else ("World" if row.cid == 2 else ("Scale" if row.cid == 3 else "Vector"))))
        for axis in range(3):
            text.text(": " if axis == 0 else ", ")
            text.f32(v[axis])
        ui_label_span(state.ui_ctx, r, text.span(), th.text_muted, th.font_sm)
        return
    var base = row.widget_id("insp_vec3")
    var width = max((r.w - th.pad_xs * 2) / 3, Float32(0))
    # Keep the sign and fractional digits clear of the reset icon on narrow docks.
    var stacked = width < th.scaled(87)
    var limits = numeric_range(row.cid, row.ids, row.fd)
    var fds = state.ecs.raw().field_descs()
    for axis in range(3):
        var part = UiRect(r.x + Float32(axis) * (width + th.pad_xs), r.y, width, r.h)
        if stacked:
            part = r if axis == 0 else ui_next_rect(state.ui_ctx, 0, row_h)
        var color = th.axis_x if axis == 0 else (th.axis_y if axis == 1 else th.axis_z)
        var label = String("X") if axis == 0 else (String("Y") if axis == 1 else String("Z"))
        if rgb:
            label = String("R") if axis == 0 else (String("G") if axis == 1 else String("B"))
        draw_numeric_field(state, frame, traversal, row.eid, row.cid, row.index + axis,
            ui_id_u64(base, UInt64(axis + 1)), part, label, color, v[axis],
            numeric_default(row.cid, row.ids, fds[unsafe_offset=start + row.index + axis]), limits,
            has_numeric_defaults(row.cid, row.ids), alloc_fn, free_fn)


def _draw_number(
    mut state: EditorWorldState, mut traversal: NumericTraversal, mut frame: FrameState, row: FieldRow,
    r: UiRect, name: LabelText[32], alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var th = state.ui_ctx.theme
    var value: Float32 = 0.0
    _ = inspector_read_field_f32(state.ecs, row.eid, row.cid, row.index, value)
    if row.read_only():
        var text = LabelText[48]()
        text.text(name.span()); text.text(": "); text.f32(value)
        ui_label_span(state.ui_ctx, r, text.span(), th.text_muted)
        return
    var label_size = ui_measure_bytes_ctx(state.ui_ctx, name.ptr(), name.length, th.font_sm)
    var lbl_w = min(max(label_size + th.pad_xs, r.w * Float32(0.42)), r.w * Float32(0.58))
    ui_label_span(state.ui_ctx, UiRect(r.x, r.y, lbl_w, r.h), name.span(), th.text_secondary, th.font_sm)
    var light = row.cid == row.ids.light_cid
    draw_numeric_field(state, frame, traversal, row.eid, row.cid, row.index, row.widget_id("insp_f"),
        UiRect(r.x + lbl_w, r.y, r.w - lbl_w, r.h), String(""), 0, value,
        numeric_default(row.cid, row.ids, row.fd), numeric_range(row.cid, row.ids, row.fd),
        has_numeric_defaults(row.cid, row.ids), alloc_fn, free_fn,
        direction_axis=light and 6 <= row.index <= 8, cone=light and (row.index == 9 or row.index == 10),
        whole=row.fd.dtype_code != DTYPE_F32)


def _draw_checkbox(
    mut state: EditorWorldState, mut frame: FrameState, row: FieldRow, r: UiRect, name: LabelText[32],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var th = state.ui_ctx.theme
    var checked = field_value[DType.uint8](state.ecs, row.eid, row.cid, row.fd).or_else(0) != 0
    if ui_checkbox(state.ui_ctx, row.widget_id("insp_f"), r, String(""), checked, not row.read_only()):
        var cmd = EditorCommand.make(CMD_SET_FIELD_F32)
        cmd.entity_id = row.eid
        cmd.arg0 = UInt32(row.cid)
        cmd.arg1 = UInt32(row.index)
        cmd.f0 = 1 if checked else 0
        _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    var box = min(r.h - 4.0, th.scaled(16.0)) + th.pad_sm + 2.0
    ui_label_span(state.ui_ctx, UiRect(r.x + box, r.y, max(r.w - box, Float32(0.0)), r.h), name.span(), th.text_primary, th.font_sm)


def _draw_integer(
    mut state: EditorWorldState, mut frame: FrameState, row: FieldRow, r: UiRect, name: LabelText[32],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var stored = field_value[DType.uint32](state.ecs, row.eid, row.cid, row.fd)
    if not stored:
        return
    var value = stored.value()
    var id = row.widget_id("insp_f")
    if row.cid == row.ids.light_cid and field_named(row.fd, "flags"):
        var split = r.w * Float32(0.43)
        for k in range(2):
            var bit = LIGHT_FLAG_ENABLED if k == 0 else LIGHT_FLAG_CAST_SHADOWS
            var enabled = (value & bit) != 0
            var slot = UiRect(r.x, r.y, split, r.h) if k == 0 else UiRect(r.x + split, r.y, r.w - split, r.h)
            var label = String("Enabled") if k == 0 else String("Cast shadows")
            if ui_checkbox(state.ui_ctx, ui_id_u64(id, UInt64(bit)), slot, label, enabled, not row.read_only()):
                var cmd = EditorCommand.make(CMD_SET_LIGHT_FLAG)
                cmd.entity_id = row.eid
                cmd.arg0 = bit
                cmd.arg1 = 1 if enabled else 0
                _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
        return
    var material = row.cid == 3 and row.leaf() == COL_PACKED_META
    var options = 10 if material else choice_count(row.cid, row.ids, row.fd)
    if options > 0:
        draw_property_menu(state, frame, row.eid, id, r, unpack_material_id(value) if material else value,
                           row.cid, row.index, row.fd, options, name.span(), alloc_fn, free_fn)
        return
    var th = state.ui_ctx.theme
    var icon = th.scaled(12.0)
    _ = ui_emit_icon_ctx(state.ui_ctx, r.x, r.y + (r.h - icon) * 0.5, icon, ICON_GPU_SLOT, th.text_muted,
                         state.ui_ctx.clip.current().intersect(r))
    var text = LabelText[48]()
    if row.cid == 3 and row.leaf() == COL_GPU_SLOT:
        text.text("GPU Slot")
    else:
        text.text(name.span())
    text.text(": ")
    if row.fd.dtype_code == DTYPE_I32:
        text.i32(Int32(value))
    else:
        text.u64(UInt64(value))
    var x = r.x + icon + th.pad_xs
    ui_label_span(state.ui_ctx, UiRect(x, r.y, max(r.x1() - x, Float32(20.0)), r.h), text.span(), th.text_muted)


def draw_component_fields(
    mut state: EditorWorldState, mut traversal: NumericTraversal, match_title: Bool, mut frame: FrameState,
    eid: UInt64, comp_id: Int, cids: SceneCompIds, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var start = 0
    var count = 0
    if not ecs_get_component_field_range(state.ecs.raw(), comp_id, start, count):
        return
    var th = state.ui_ctx.theme
    var fds = state.ecs.raw().field_descs()
    var light = comp_id == cids.light_cid
    var material = comp_id == cids.material_cid
    var i = 0
    while i < count:
        var fd = fds[unsafe_offset=start + i]
        var row = FieldRow(eid, comp_id, i, fd, cids)
        if _hidden(state, row):
            i += 1
            continue
        group_field(state, eid, cids, comp_id, i)
        var widget = field_widget(state.ecs, start, count, i)
        var rgb = not state.inspector_input.filtering and ((material and (i == 0 or i == 6)) or (light and i == 1))
        if rgb:
            draw_color_row(state, eid, cids, COLOR_LIGHT if light else (COLOR_ALBEDO if i == 0 else COLOR_EMISSION))
            widget = FieldWidget.vector
        if comp_id == cids.joint_cid and i == JOINT_TARGET or widget == FieldWidget.integer and typed_whole(cids, comp_id, fd):
            widget = FieldWidget.number
        elif comp_id == cids.joint_cid and not state.inspector_input.filtering and (i == 3 or i == 6 or i == 9):
            widget = FieldWidget.vector  # The anchors and the axis are plain fields of the component.
        if widget == FieldWidget.vector:
            var changed = not state.inspector_input.changed_only
            for axis in range(3):
                changed = changed or field_changed(state, eid, comp_id, cids, fds[unsafe_offset=start + i + axis])
            if (match_title or state.inspector_input.length == 0) and changed:
                _draw_vector(state, traversal, frame, row, start, rgb, alloc_fn, free_fn)
            i += 3
            continue
        i += 1
        var name = field_label(fd, light)
        if (not match_title and not search_matches(state, name.span())) or (
            state.inspector_input.changed_only and not field_changed(state, eid, comp_id, cids, fd)
        ):
            continue
        if comp_id == 3 and field_named(fd, "yaw") and eid != scene_root(state.ecs):
            draw_rotation(state, traversal, frame, eid, alloc_fn, free_fn)
            continue
        if material and field_named(fd, "albedo_r"):
            draw_color_row(state, eid, cids, COLOR_ALBEDO)
        elif material and field_named(fd, "emissive_r"):
            draw_color_row(state, eid, cids, COLOR_EMISSION)
        elif light and field_named(fd, "color_r"):
            draw_color_row(state, eid, cids, COLOR_LIGHT)
        var r = ui_next_rect(state.ui_ctx, 0.0, th.scaled(Float32(25 if comp_id >= 8 else 22)))
        match widget:
            case FieldWidget.number: _draw_number(state, traversal, frame, row, r, name, alloc_fn, free_fn)
            case FieldWidget.checkbox: _draw_checkbox(state, frame, row, r, name, alloc_fn, free_fn)
            case FieldWidget.integer: _draw_integer(state, frame, row, r, name, alloc_fn, free_fn)
            case FieldWidget.vector | FieldWidget.unsupported: pass
