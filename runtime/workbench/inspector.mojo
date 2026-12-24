from abi.host import (
    AllocPagesFn,
    FrameState,
    FreePagesFn,
    VK_CAP_ASYNC_TRANSFER,
    VK_CAP_REBAR,
    VK_CAP_UMA_COHERENT,
    VkCaps,
)
from ecs.archetype import entity_index
from ecs.registry import (
    DTYPE_BOOL,
    DTYPE_F32,
    DTYPE_I32,
    DTYPE_U32,
    FIELD_FLAG_UI_CHECKBOX,
    FIELD_FLAG_UI_READONLY,
    FIELD_FLAG_UI_VEC3_GROUP,
    FIELD_LEAF_SHIFT,
    MAX_COMPONENTS,
    STORAGE_SPARSE_SET,
    CompMask256,
    FieldDesc,
)
from ecs.slab import (
    COL_GPU_SLOT,
    COL_PACKED_META,
    unpack_material_id,
)
from ecs.planar_meta import schema_hash_of
from ecs.world_storage import ecs_find_component_by_hash
from ecs.world import (
    EcsWorld,
    LocalRotation,
    ecs_basis_component,
    ecs_get_comp_name,
    ecs_get_component_field_range,
    ecs_get_sparse_component,
    ecs_get_telemetry,
    ecs_is_alive,
)
from scene.scene_components import SceneCompIds, rhi_lookup_scene_comp_ids, LIGHT_FLAG_ENABLED, LIGHT_FLAG_CAST_SHADOWS
from anim_runtime.skin_runtime import skin_runtime_get_slot
from scene.scene_state import scene_root
from sirius.light_guide import LightGuideCell
from ui.ui import (
    ICON_CAMERA, ICON_CUBE, ICON_GIZMO_ROTATE,
    ICON_SEARCH,
    UI_KEY_ESC,
    ui_text_input,
    ui_toggle_pill,
    ICON_CARET_DOWN,
    ICON_CARET_RIGHT,
    ICON_GPU_SLOT,
    ICON_LIGHT,
    ICON_MATERIAL,
    ICON_PANEL_RIGHT,
    ICON_RENDER,
    ICON_SIRIUS,
    ICON_TRANSFORM,
    ICON_VELOCITY,
    ICON_WORLD,
    UI_BTN_LEFT,
    UI_CURSOR_POINTER,
    UiRect,
    ui_button,
    ui_checkbox,
    ui_context_menu_item,
    ui_emit_icon_ctx,
    ui_float_scrubber,
    ui_hit_test,
    ui_icon_button,
    ui_id,
    ui_id_u64,
    ui_label,
    ui_measure_bytes_ctx,
    ui_next_rect,
    ui_overlay_begin,
    ui_overlay_end,
    ui_panel,
    ui_scroll_begin,
    ui_scroll_end,
)
from workbench.commands import (
    CMD_SET_INSPECTOR_SECTION, CMD_ATTACH_SCENE_COMP,
    CMD_SET_ANIM, CMD_SET_LIGHT_FLAG,
    CMD_RESET_PROPERTIES,
    CMD_SRC_HUMAN,
    CMD_TOGGLE_DATA,
    CMD_TOGGLE_VELOCITY,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.state import (
    EDITOR_MODE_EDIT,
    EditorWorldState,
    fmt_bytes,
    fmt_f32,
    fmt_str,
    fmt_string,
    fmt_u64,
    fmt_i32,
    ui_label_bytes,
)
from workbench.material_menu import draw_property_menu
from workbench.color_dialog import draw_color_row
from workbench.mesh_sources import object_mesh
from workbench.inspector_sections import parent_link, property_group, section_bar, section_id, group_field
from workbench.material_preview import draw_material_preview
from workbench.scene_color import COLOR_ALBEDO, COLOR_EMISSION, COLOR_LIGHT
from workbench.state_fmt import ascii_contains_ci
from workbench.inspector_values import (
    attachment_id,
    PropertyRange, field_address, mark_field_dirty, inspector_write_field_f32,
    choice_count, choice_default, has_numeric_defaults, numeric_default, numeric_range,
)
from workbench.property_names import field_named, inspector_field_name, inspector_section_title
from workbench.rotation import DEGREES, ROTATION_ID, object_angles
from workbench.position import draw_numeric_field, NumericTraversal, cancel_inspector_text
from workbench.scene_tree import editor_entity_icon_and_name
from workbench.selection_bar import draw_selection_bar
from workbench.undo import record_edit


def inspector_read_field_f32(
    world: EcsWorld, eid: UInt64, comp_id: Int, field_idx: Int, mut out_val: Float32
) -> Bool:
    """Public FieldDesc-driven f32 reader (supports core cid 0..7 and registered user PlanarSchema[T])."""
    if comp_id == ROTATION_ID:
        if not ecs_is_alive(world, eid) or field_idx < 0 or field_idx > 2:
            return False
        var a = object_angles(world, eid) * DEGREES
        out_val = a.x if field_idx == 0 else (a.y if field_idx == 1 else a.z)
        return True
    var start = 0
    var count = 0
    if not ecs_get_component_field_range(world, comp_id, start, count) or field_idx < 0 or field_idx >= count:
        return False
    var fd = world.field_descs()[unsafe_offset=start + field_idx]
    if fd.dtype_code != DTYPE_F32:
        return False
    var addr = field_address(world, eid, comp_id, fd)
    if addr == 0:
        return False
    out_val = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(addr))[]
    return True


def _comp_icon(comp_id: Int, cids: SceneCompIds) -> UInt32:
    if comp_id == 0:
        return ICON_TRANSFORM
    if comp_id == 1:
        return ICON_VELOCITY
    if comp_id == 2:
        return ICON_WORLD
    if comp_id == 3:
        return ICON_RENDER
    if comp_id == cids.light_cid:
        return ICON_LIGHT
    if comp_id == cids.material_cid or comp_id == cids.coverage_cid:
        return ICON_MATERIAL
    if comp_id == cids.camera_cid:
        return ICON_CAMERA
    if comp_id == cids.env_cid:
        return ICON_SIRIUS
    if comp_id == cids.animator_cid:
        return ICON_VELOCITY
    if comp_id == cids.collider_cid:
        return ICON_CUBE
    return ICON_GPU_SLOT


def _draw_comp_header(
    mut state: EditorWorldState,
    comp_id: Int,
    cids: SceneCompIds,
    rect: UiRect,
    collapsed: Bool,
) -> Bool:
    var id = ui_id_u64(ui_id("insp_hdr"), UInt64(comp_id))
    var hov = ui_hit_test(state.ui_ctx, rect)
    var toggled = False
    if hov:
        state.ui_ctx.input.hot_id = id
        state.ui_ctx.input.hover_consumed = True
        state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
        if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
            toggled = True

    var bg = state.ui_ctx.theme.bg_hover if hov else state.ui_ctx.theme.bg_header
    ui_panel(state.ui_ctx, rect, bg, state.ui_ctx.theme.border_subtle, state.ui_ctx.theme.radius_sm, 1)
    var cl = state.ui_ctx.clip.current().intersect(rect)
    var pad = state.ui_ctx.theme.pad_xs
    var cs = state.ui_ctx.theme.scaled(11.0)
    _ = ui_emit_icon_ctx(
        state.ui_ctx, rect.x + pad, rect.y + (rect.h - cs) * 0.5, cs,
        ICON_CARET_RIGHT if collapsed else ICON_CARET_DOWN,
        state.ui_ctx.theme.text_muted, cl,
    )
    var ics = state.ui_ctx.theme.scaled(14.0)
    var icx = rect.x + pad + cs + pad
    _ = ui_emit_icon_ctx(
        state.ui_ctx, icx, rect.y + (rect.h - ics) * 0.5, ics,
        _comp_icon(comp_id, cids), state.ui_ctx.theme.accent, cl,
    )

    var title_x = icx + ics + pad
    var title_r = UiRect(title_x, rect.y, max(rect.x1() - title_x, Float32(0)), rect.h)
    var title = inspector_section_title(comp_id, cids)
    if len(title.as_bytes()) > 0:
        ui_label(state.ui_ctx, title_r, title, state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_md)
    else:
        var buf = Array[UInt8, 32](fill=0)
        var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
        var n = ecs_get_comp_name(state.ecs, comp_id, ptr, 31)
        ui_label_bytes(state.ui_ctx, title_r, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr)), n)
        _ = buf.unsafe_ptr()
    return toggled


def _matches(state: EditorWorldState, ptr: Pointer[UInt8, ImmAnyOrigin], length: Int) -> Bool:
    var query = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.inspector_input.search)))
    return ascii_contains_ci(ptr, length, query, Int(state.inspector_input.length))


def _field_changed(state: EditorWorldState, eid: UInt64, cid: Int, ids: SceneCompIds, fd: FieldDesc) -> Bool:
    if (fd.flags & FIELD_FLAG_UI_READONLY) != 0 or not has_numeric_defaults(cid, ids):
        return False
    var addr = field_address(state.ecs, eid, cid, fd)
    if addr == 0:
        return False
    if fd.dtype_code == DTYPE_F32:
        return Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(addr))[] != numeric_default(cid, ids, fd)
    if cid == ids.light_cid and field_named(fd, "flags"):
        var mask = LIGHT_FLAG_ENABLED | LIGHT_FLAG_CAST_SHADOWS
        return (Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(addr))[] & mask) != mask
    var options = choice_count(cid, ids, fd)
    if options == 0:
        return False
    var value = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(addr))[]
    return value < UInt32(options) and value != choice_default(cid, ids)


def _draw_rotation(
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


def _draw_component_fields(
    mut state: EditorWorldState, mut traversal: NumericTraversal, match_title: Bool,
    mut frame: FrameState,
    eid: UInt64,
    comp_id: Int,
    cids: SceneCompIds,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    var f_start = 0
    var f_count = 0
    if not ecs_get_component_field_range(state.ecs, comp_id, f_start, f_count):
        return

    var th = state.ui_ctx.theme
    var row_h = th.scaled(22.0)
    var fds = state.ecs.field_descs()
    var i = 0
    while i < f_count:
        var fd = fds[unsafe_offset=f_start + i]
        var is_ro = (fd.flags & FIELD_FLAG_UI_READONLY) != 0
        var leaf = Int((fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)
        var scene_field = comp_id == cids.light_cid or comp_id == cids.camera_cid or comp_id == cids.env_cid
        # The renderer does not read these three yet.
        var unread = comp_id == cids.env_cid and (
            field_named(fd, "bloom_threshold") or field_named(fd, "bloom_strength") or field_named(fd, "fog_height")
        )
        if state.profiler_open == 0 and (
            unread or (comp_id == 3 and leaf == COL_GPU_SLOT)
            or (scene_field and (field_named(fd, "pad0") or (comp_id != cids.light_cid and field_named(fd, "flags")) or field_named(fd, "bookmark_slot")))
        ):
            i += 1
            continue

        group_field(state, cids, comp_id, i)
        var rgb = not state.inspector_input.filtering and (
            (comp_id == cids.material_cid and (i == 0 or i == 6)) or (comp_id == cids.light_cid and i == 1)
        )
        if rgb:
            var target = COLOR_LIGHT if comp_id == cids.light_cid else (COLOR_ALBEDO if i == 0 else COLOR_EMISSION)
            draw_color_row(state, eid, cids, target)
        if rgb or (
            (fd.flags & FIELD_FLAG_UI_VEC3_GROUP) != 0
            and fd.dtype_code == DTYPE_F32
            and i + 2 < f_count
            and (fds[unsafe_offset=f_start + i + 1].flags & FIELD_FLAG_UI_VEC3_GROUP) != 0
            and (fds[unsafe_offset=f_start + i + 2].flags & FIELD_FLAG_UI_VEC3_GROUP) != 0
            and fds[unsafe_offset=f_start + i + 1].dtype_code == DTYPE_F32
            and fds[unsafe_offset=f_start + i + 2].dtype_code == DTYPE_F32
        ):
            var vx: Float32 = 0.0; var vy: Float32 = 0.0; var vz: Float32 = 0.0
            _ = inspector_read_field_f32(state.ecs, eid, comp_id, i, vx)
            _ = inspector_read_field_f32(state.ecs, eid, comp_id, i + 1, vy)
            _ = inspector_read_field_f32(state.ecs, eid, comp_id, i + 2, vz)
            if (not match_title and state.inspector_input.length > 0) or (
                state.inspector_input.changed_only and not (
                    _field_changed(state, eid, comp_id, cids, fd)
                    or _field_changed(state, eid, comp_id, cids, fds[unsafe_offset=f_start + i + 1])
                    or _field_changed(state, eid, comp_id, cids, fds[unsafe_offset=f_start + i + 2])
                )
            ):
                i += 3
                continue
            var r = ui_next_rect(state.ui_ctx, 0.0, row_h)
            var grp_lbl = String("Position") if comp_id == 0 else (String("Velocity") if comp_id == 1 else (String("World") if comp_id == 2 else (String("Scale") if comp_id == 3 else String("Vector"))))

            if is_ro:
                var rbuf = Array[UInt8, 48](fill=0)
                var rp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(rbuf.unsafe_ptr()))
                var rn = 0
                fmt_string(rp, rn, 48, grp_lbl)
                fmt_str(rp, rn, 48, ": ")
                fmt_f32(rp, rn, 48, vx, 2); fmt_str(rp, rn, 48, ", ")
                fmt_f32(rp, rn, 48, vy, 2); fmt_str(rp, rn, 48, ", ")
                fmt_f32(rp, rn, 48, vz, 2)
                ui_label_bytes(
                    state.ui_ctx, r,
                    Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(rp)),
                    rn, state.ui_ctx.theme.text_muted, state.ui_ctx.theme.font_sm,
                )
                _ = rbuf.unsafe_ptr()
            else:
                var base = ui_id_u64(ui_id("insp_vec3"), UInt64(comp_id * 64 + i) ^ eid)
                var width = max((r.w - th.pad_xs * 2) / 3, Float32(0))
                # Keep the sign and fractional digits clear of the reset icon on narrow docks.
                var stacked = width < th.scaled(87)
                for axis in range(3):
                    var part = UiRect(r.x + Float32(axis) * (width + th.pad_xs), r.y, width, r.h)
                    if stacked:
                        part = r if axis == 0 else ui_next_rect(state.ui_ctx, 0, row_h)
                    var color = th.axis_x if axis == 0 else (th.axis_y if axis == 1 else th.axis_z)
                    var label = String("X") if axis == 0 else (String("Y") if axis == 1 else String("Z"))
                    if rgb:
                        label = String("R") if axis == 0 else (String("G") if axis == 1 else String("B"))
                    draw_numeric_field(state, frame, traversal, eid, comp_id, i + axis,
                        ui_id_u64(base, UInt64(axis + 1)), part, label, color,
                        vx if axis == 0 else (vy if axis == 1 else vz),
                        numeric_default(comp_id, cids, fds[unsafe_offset=f_start + i + axis]), numeric_range(comp_id, cids, fd),
                        has_numeric_defaults(comp_id, cids), alloc_fn, free_fn)
            i += 3
            continue

        var turns = comp_id == 3 and field_named(fd, "yaw") and eid != scene_root(state.ecs)

        # Single FieldDesc entry (100% freestanding zero-alloc byte buffers)
        var fnbuf = Array[UInt8, 32](fill=0)
        var fnp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(fnbuf.unsafe_ptr()))
        var fn_len = inspector_field_name(fd, fnp, comp_id == cids.light_cid)
        var fn_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(fnp))

        if (not match_title and not _matches(state, fn_im, fn_len)) or (
            state.inspector_input.changed_only and not _field_changed(state, eid, comp_id, cids, fd)
        ):
            i += 1
            continue
        if turns:
            _draw_rotation(state, traversal, frame, eid, alloc_fn, free_fn)
            i += 1
            continue
        if comp_id == cids.material_cid and field_named(fd, "albedo_r"):
            draw_color_row(state, eid, cids, COLOR_ALBEDO)
        elif comp_id == cids.material_cid and field_named(fd, "emissive_r"):
            draw_color_row(state, eid, cids, COLOR_EMISSION)
        elif comp_id == cids.light_cid and field_named(fd, "color_r"):
            draw_color_row(state, eid, cids, COLOR_LIGHT)
        var r = ui_next_rect(state.ui_ctx, 0.0, th.scaled(25) if comp_id >= 8 else row_h)
        var fid = ui_id_u64(ui_id("insp_f"), UInt64(comp_id * 64 + i) ^ eid)

        if fd.dtype_code == DTYPE_F32:
            var fv: Float32 = 0.0
            _ = inspector_read_field_f32(state.ecs, eid, comp_id, i, fv)
            if is_ro:
                var vbuf = Array[UInt8, 48](fill=0)
                var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(vbuf.unsafe_ptr()))
                var vn = 0
                fmt_bytes(vp, vn, 48, fn_im, fn_len); fmt_str(vp, vn, 48, ": "); fmt_f32(vp, vn, 48, fv, 2)
                ui_label_bytes(state.ui_ctx, r, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(vp)), vn, state.ui_ctx.theme.text_muted)
                _ = vbuf.unsafe_ptr()
            else:
                var label_size = ui_measure_bytes_ctx(state.ui_ctx, fn_im, fn_len, th.font_sm)
                var lbl_w = min(max(label_size + th.pad_xs, r.w * Float32(0.42)), r.w * Float32(0.58))
                ui_label_bytes(state.ui_ctx, UiRect(r.x, r.y, lbl_w, r.h), fn_im, fn_len, th.text_secondary, th.font_sm)
                var field = UiRect(r.x + lbl_w, r.y, r.w - lbl_w, r.h)
                draw_numeric_field(state, frame, traversal, eid, comp_id, i, fid, field, String(""), 0,
                    fv, numeric_default(comp_id, cids, fd), numeric_range(comp_id, cids, fd),
                    has_numeric_defaults(comp_id, cids), alloc_fn, free_fn,
                    direction_axis=comp_id == cids.light_cid and 6 <= i <= 8,
                    cone=comp_id == cids.light_cid and (i == 9 or i == 10))
        elif fd.dtype_code == DTYPE_BOOL or (fd.flags & FIELD_FLAG_UI_CHECKBOX) != 0:
            var addr = field_address(state.ecs, eid, comp_id, fd)
            if addr != 0:
                var p_b = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(addr))
                var chk = p_b[] != 0
                if ui_checkbox(state.ui_ctx, fid, r, String(""), chk, not is_ro):
                    p_b[] = UInt8(1 if chk else 0)
                    mark_field_dirty(state.ecs, eid, comp_id)
                    if state.mode == EDITOR_MODE_EDIT:
                        _ = record_edit(state, eid, alloc_fn, free_fn, 0)
                    state.layout_dirty = 1
                var box_off = min(r.h - 4.0, state.ui_ctx.theme.scaled(16.0)) + state.ui_ctx.theme.pad_sm + 2.0
                ui_label_bytes(state.ui_ctx, UiRect(r.x + box_off, r.y, max(r.w - box_off, Float32(0.0)), r.h), fn_im, fn_len, state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_sm)
        elif fd.dtype_code == DTYPE_U32 or fd.dtype_code == DTYPE_I32:
            var addr = field_address(state.ecs, eid, comp_id, fd)
            if addr != 0:
                var uval = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[]
                var col = Int((fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)
                var material = comp_id == 3 and col == COL_PACKED_META
                var options = 10 if material else choice_count(comp_id, cids, fd)
                if comp_id == cids.light_cid and field_named(fd, "flags"):
                    var split = r.w * Float32(0.43)
                    for k in range(2):
                        var bit = LIGHT_FLAG_ENABLED if k == 0 else LIGHT_FLAG_CAST_SHADOWS
                        var enabled = (uval & bit) != 0
                        var slot = UiRect(r.x, r.y, split, r.h) if k == 0 else UiRect(r.x + split, r.y, r.w - split, r.h)
                        var label = String("Enabled") if k == 0 else String("Cast shadows")
                        if ui_checkbox(state.ui_ctx, ui_id_u64(fid, UInt64(bit)), slot, label, enabled, not is_ro):
                            var cmd = EditorCommand.make(CMD_SET_LIGHT_FLAG)
                            cmd.entity_id = eid
                            cmd.arg0 = bit
                            cmd.arg1 = 1 if enabled else 0
                            _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
                elif options > 0:
                    draw_property_menu(state, frame, eid, fid, r, unpack_material_id(uval) if material else uval,
                                       comp_id, i, fd, options, fn_im, fn_len, alloc_fn, free_fn)
                else:
                    var gico = state.ui_ctx.theme.scaled(12.0)
                    var gcl = state.ui_ctx.clip.current().intersect(r)
                    _ = ui_emit_icon_ctx(state.ui_ctx, r.x, r.y + (r.h - gico) * 0.5, gico, ICON_GPU_SLOT, state.ui_ctx.theme.text_muted, gcl)
                    var vbuf = Array[UInt8, 48](fill=0)
                    var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(vbuf.unsafe_ptr()))
                    var vn = 0
                    if comp_id == 3 and col == COL_GPU_SLOT:
                        fmt_str(vp, vn, 48, "GPU Slot: ")
                    else:
                        fmt_bytes(vp, vn, 48, fn_im, fn_len); fmt_str(vp, vn, 48, ": ")
                    if fd.dtype_code == DTYPE_I32:
                        fmt_i32(vp, vn, 48, Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[])
                    else:
                        fmt_u64(vp, vn, 48, UInt64(uval))
                    var gx = r.x + gico + state.ui_ctx.theme.pad_xs
                    ui_label_bytes(state.ui_ctx, UiRect(gx, r.y, max(r.x1() - gx, Float32(20.0)), r.h), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(vp)), vn, state.ui_ctx.theme.text_muted)
                    _ = vbuf.unsafe_ptr()
        _ = fnbuf.unsafe_ptr()
        i += 1


def draw_inspector_panel(
    mut state: EditorWorldState,
    mut frame: FrameState,
    caps: VkCaps,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Draw selection, editable scene fields, world values and optional telemetry."""
    var eid = state.selected_entity_id
    if (
        state.inspector_input.modified and state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT)
        and ecs_is_alive(state.ecs, state.inspector_entity)
    ):
        # The tree draws first and may have changed the selection on this click. The typed value still
        # belongs to the previous object, whose field accepts it on a click outside.
        eid = state.inspector_entity
        state.layout_dirty = 1
    if eid != state.inspector_entity:
        cancel_inspector_text(state)
        state.inspector_entity = eid
        state.mat_picker.open = False
        state.insp_scroll.scroll_y = 0
        state.add_comp_open = 0
    if rect.w <= 1.0 or rect.h <= 1.0:
        state.mat_picker.open = False
        state.add_comp_open = 0
        cancel_inspector_text(state)
        return
    ui_panel(state.ui_ctx, rect, state.ui_ctx.theme.bg_panel, 0, 0, 0)
    var th = state.ui_ctx.theme
    var pad = th.pad_sm
    var gap = th.pad_xs
    var hdr_h = min(rect.h, th.scaled(48.0))
    var hdr_r = UiRect(rect.x, rect.y, rect.w, hdr_h)
    ui_panel(state.ui_ctx, hdr_r, th.bg_card, th.border_subtle, 0, 1)
    var bsz = state.ui_ctx.theme.scaled(22.0)
    var filter_r = UiRect(rect.x1() - pad - bsz * 2 - gap, rect.y + (hdr_h - bsz) * 0.5, bsz, bsz)
    if ui_icon_button(state.ui_ctx, ui_id("insp_filter"), filter_r, ICON_SEARCH, state.inspector_input.filtering, 0, String("Filter properties")):
        state.inspector_input.filtering = not state.inspector_input.filtering
        state.inspector_input.length = 0
        state.inspector_input.changed_only = False
        state.insp_scroll.scroll_y = 0
        state.layout_dirty = 1
    if ui_icon_button(state.ui_ctx, ui_id("insp_hide"), UiRect(rect.x1() - pad - bsz, rect.y + (hdr_h - bsz) * 0.5, bsz, bsz), ICON_PANEL_RIGHT, False, 0, String("Hide Inspector  Ctrl+2")):
        state.right_collapsed = 1
        state.layout_dirty = 1

    var tel = ecs_get_telemetry(state.ecs, eid)
    var cids = rhi_lookup_scene_comp_ids(state.ecs)
    var mask256 = CompMask256.zero()
    if tel.alive != 0:
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        var arch = state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
        mask256 = arch.mask256()

        # Keep the tree identity visible while the component list scrolls.
        var identity = editor_entity_icon_and_name(state.ecs, cids, eid, tel.prefab_id, state.meshes)
        var icon = th.scaled(16.0)
        _ = ui_emit_icon_ctx(state.ui_ctx, rect.x + pad, rect.y + (hdr_h - icon) * 0.5,
                             icon, identity[0], th.accent, state.ui_ctx.clip.current().intersect(hdr_r))
        var tx = rect.x + pad * 2.0 + icon
        var tw = max(filter_r.x - tx - pad, Float32(0.0))
        var tbuf = Array[UInt8, 48](fill=0)
        var tp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(tbuf.unsafe_ptr()))
        var tn = 0
        fmt_str(tp, tn, 48, "#"); fmt_u64(tp, tn, 48, UInt64(entity_index(eid)))
        fmt_str(tp, tn, 48, " ")
        fmt_str(tp, tn, 48, identity[1])
        ui_label_bytes(state.ui_ctx, UiRect(tx, rect.y + gap, tw, th.scaled(21.0)),
                       Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(tp)), tn, th.text_primary, th.font_lg)
        _ = tbuf.unsafe_ptr()

        var crumb = UiRect(tx, rect.y + th.scaled(25.0), tw, th.scaled(18.0))
        if parent_link(state, frame, eid, cids, crumb, alloc_fn, free_fn):
            return

    if state.add_comp_open != 0:
        state.ui_ctx.input.hover_consumed = True
    if state.inspector_input.filtering:
        var h = th.scaled(24)
        var w = min(rect.w * Float32(0.35), th.scaled(88))
        var sr = UiRect(rect.x + pad, rect.y + hdr_h + gap, max(rect.w - 2 * pad - gap - w, Float32(0)), h)
        var query = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.inspector_input.search)))
        if ui_text_input(state.ui_ctx, ui_id("insp_search"), sr, query, state.inspector_input.length, 48, String("Search properties")).changed:
            state.insp_scroll.scroll_y = 0
            state.layout_dirty = 1
        if ui_toggle_pill(state.ui_ctx, ui_id("insp_changed"), UiRect(sr.x1() + gap, sr.y, w, h), String("Changed"), state.inspector_input.changed_only):
            state.inspector_input.changed_only = not state.inspector_input.changed_only
            state.insp_scroll.scroll_y = 0
            state.layout_dirty = 1
        hdr_h += h + gap
    if tel.alive != 0:
        hdr_h += section_bar(state, frame, mask256, cids, UiRect(rect.x, rect.y + hdr_h, rect.w, 0), alloc_fn, free_fn)
    var section = section_id(cids, state.inspector_section) if not state.inspector_input.filtering else -1
    var traversal = NumericTraversal()
    var scroll_vp = UiRect(rect.x, rect.y + hdr_h, rect.w, max(rect.h - hdr_h, Float32(0.0)))
    _ = ui_scroll_begin(state.ui_ctx, ui_id("insp_scroll"), scroll_vp, state.insp_scroll, gap, pad)
    if draw_selection_bar(state, frame, alloc_fn, free_fn):
        ui_scroll_end(state.ui_ctx, state.insp_scroll)
        return

    if tel.alive != 0:
        # Dynamic FieldDesc-driven Component Cards (core cid 0..7 + SceneLight/PbrMaterial/SceneCamera/SceneEnvironment)
        var descs = state.ecs.comp_descs()
        var lim = min(Int(state.ecs.comp_count), MAX_COMPONENTS)
        var basis_cid = ecs_basis_component(state.ecs)
        var rotation_cid = ecs_find_component_by_hash(state.ecs, schema_hash_of[LocalRotation]())
        for cid in range(lim):
            if section >= 0 and cid != section and not (section == cids.material_cid and cid == cids.coverage_cid):
                continue
            var cd = descs[unsafe_offset=cid]
            if cd.name_hash == 0 or cd.field_desc_count == 0:
                continue
            # The three angles show these.
            if state.profiler_open == 0 and (cid == basis_cid or cid == rotation_cid):
                continue
            var present = mask256.has(cid)
            if not present and cd.storage_kind == STORAGE_SPARSE_SET:
                present = ecs_get_sparse_component(state.ecs, eid, cid) != 0
            if not present:
                continue
            var title = inspector_section_title(cid, cids)
            var tb = title.as_bytes()
            var match_title = _matches(state, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(tb.unsafe_ptr())), len(tb))
            var changed = False
            var match_field = False
            for i in range(Int(cd.field_desc_count)):
                var fd = state.ecs.field_descs()[unsafe_offset=Int(cd.field_desc_start) + i]
                var different = _field_changed(state, eid, cid, cids, fd)
                changed |= different
                if not match_title and (not state.inspector_input.changed_only or different):
                    var name = Array[UInt8, 32](fill=0)
                    var np = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(name.unsafe_ptr()))
                    var count = inspector_field_name(fd, np, cid == cids.light_cid)
                    match_field |= _matches(state, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(np)), count)
                    _ = name.unsafe_ptr()
            if (not match_title and not match_field) or (state.inspector_input.changed_only and not changed):
                continue
            var cbit = UInt64(1) << UInt64(cid & 63)
            var bits = state.comp_collapsed_mask if cid < 64 else state.inspector_input.collapsed[cid >> 6]
            var is_col = (bits & cbit) != 0
            if cid >= 8 and section != cid:
                _ = ui_next_rect(state.ui_ctx, 0, th.scaled(4))
            var ch_r = ui_next_rect(state.ui_ctx, 0.0, th.scaled(28) if cid >= 8 else th.scaled(24))
            if has_numeric_defaults(cid, cids):
                var reset_w = min(th.scaled(54.0), ch_r.w)
                var reset = UiRect(ch_r.x1() - reset_w, ch_r.y, reset_w, ch_r.h)
                ch_r.w = max(ch_r.w - reset_w - gap, Float32(0.0))
                if not changed:
                    ui_label(state.ui_ctx, reset, String("Reset"), th.text_muted, th.font_sm, False, True)
                elif ui_button(state.ui_ctx, ui_id_u64(ui_id("insp_reset"), UInt64(cid)), reset, String("Reset")):
                    var cmd = EditorCommand.make(CMD_RESET_PROPERTIES)
                    cmd.entity_id = eid
                    cmd.arg0 = UInt32(cid)
                    _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
            if _draw_comp_header(state, cid, cids, ch_r, is_col):
                if cid < 64:
                    state.comp_collapsed_mask ^= cbit
                else:
                    state.inspector_input.collapsed[cid >> 6] ^= cbit
                state.layout_dirty = 1
                is_col = not is_col
                cancel_inspector_text(state)
                state.mat_picker.open = False
            if not is_col:
                if cid == cids.material_cid and not state.inspector_input.filtering:
                    draw_material_preview(state, frame, eid, alloc_fn, free_fn)
                _draw_component_fields(state, traversal, match_title, frame, eid, cid, cids, alloc_fn, free_fn)
        if section < 0 and not state.inspector_input.filtering and not mask256.has(3) and eid != scene_root(state.ecs):
            # Groups and lights have no scale section. They turn what they hold, or aim.
            property_group(state, String("Rotation"), ICON_GIZMO_ROTATE)
            _draw_rotation(state, traversal, frame, eid, alloc_fn, free_fn)
        if section < 0 and not state.inspector_input.filtering and cids.material_cid >= 0:
            if not mask256.has(cids.material_cid) and object_mesh(state.ecs, eid) >= 0:
                var row = ui_next_rect(state.ui_ctx, 0, th.scaled(28))
                if ui_button(state.ui_ctx, ui_id("insp_add_mat"), row, String("+ Edit material")):
                    var attach = EditorCommand.make(CMD_ATTACH_SCENE_COMP)
                    attach.entity_id = eid
                    attach.arg0 = 2
                    if editor_dispatch_command(state, frame, attach, alloc_fn, free_fn).ok:
                        var focus = EditorCommand.make(CMD_SET_INSPECTOR_SECTION)
                        focus.arg0 = 1
                        _ = editor_dispatch_command(state, frame, focus, alloc_fn, free_fn)
        if (section < 0 or section == cids.material_cid) and cids.material_cid >= 0 and mask256.has(cids.material_cid) and cids.coverage_cid >= 0:
            if not mask256.has(cids.coverage_cid) and not state.inspector_input.changed_only:
                var alpha_row = ui_next_rect(state.ui_ctx, 0.0, th.scaled(26.0))
                if ui_button(state.ui_ctx, ui_id("insp_add_alpha"), alpha_row, String("+ Alpha and transmission")):
                    var attach = EditorCommand.make(CMD_ATTACH_SCENE_COMP)
                    attach.entity_id = eid
                    attach.arg0 = 6
                    _ = editor_dispatch_command(state, frame, attach, alloc_fn, free_fn)
        traversal.finish(state, scroll_vp)

        # Clean "+ Add Component" Trigger + Data-Oriented Popover (all transitions via EditorCommand)
        var add_r = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(26.0))
        # XCB can deliver both edges of a click in one frame. Route input to
        # the popover only if it was already open before the button ran.
        var was_open = state.add_comp_open != 0
        if ui_button(state.ui_ctx, ui_id("insp_add_comp"), add_r, String("+ Components")):
            state.add_comp_open = 0 if was_open else 1
            state.layout_dirty = 1

        if state.add_comp_open != 0:
            state.ui_ctx.input.keyboard_consumed = True
            if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
                state.add_comp_open = 0
                state.layout_dirty = 1
        if was_open and state.add_comp_open != 0:
            ui_overlay_begin(state.ui_ctx)
            var mw = min(rect.w - pad * 2.0, th.scaled(232.0))
            var ih = th.scaled(25.0)
            var items = 2
            for kind in range(1, 8):
                if kind == 6: continue  # The material section adds it.
                var cid = attachment_id(state.ecs, eid, cids, UInt32(kind))
                if cid >= 0 and not mask256.has(cid):
                    items += 1
            var mh = ih * Float32(items) + th.pad_xs * 2.0
            var mx = rect.x + (rect.w - mw) * 0.5
            var my = min(add_r.y1() + 4.0, max(state.ui_ctx.fb_height - mh - 8.0, Float32(8.0)))
            var mr = UiRect(mx, my, mw, mh)
            ui_panel(state.ui_ctx, mr, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)
            var ix = mr.x + th.pad_xs
            var iy = mr.y + th.pad_xs
            var iw = mr.w - th.pad_xs * 2.0
            for kind in range(1, 8):
                if kind == 6: continue
                var cid = attachment_id(state.ecs, eid, cids, UInt32(kind))
                if cid < 0 or mask256.has(cid): continue
                var label = String("Point light")
                var icon = ICON_LIGHT
                if kind == 2: label = String("Surface properties"); icon = ICON_MATERIAL
                if kind == 3: label = String("Camera"); icon = ICON_CAMERA
                if kind == 4: label = String("Environment"); icon = ICON_SIRIUS
                if kind == 5: label = String("Animation"); icon = ICON_VELOCITY
                if kind == 7: label = String("Collider"); icon = ICON_CUBE
                if ui_context_menu_item(state.ui_ctx, ui_id_u64(ui_id("attach"), UInt64(kind)), UiRect(ix, iy, iw, ih), label, String(""), icon):
                    var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN)
                    c.entity_id = eid
                    c.arg0 = UInt32(kind)
                    _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn)
                    state.add_comp_open = 0
                iy += ih
            var has_vel = mask256.has(1)
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_vel"), UiRect(ix, iy, iw, ih), String("Remove Velocity") if has_vel else String("Velocity"), String(""), ICON_VELOCITY):
                var vcmd = EditorCommand.make(CMD_TOGGLE_VELOCITY, CMD_SRC_HUMAN); vcmd.entity_id = eid
                _ = editor_dispatch_command(state, frame, vcmd, alloc_fn, free_fn); state.add_comp_open = 0
            iy += ih
            var has_data = mask256.has(7)
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_data"), UiRect(ix, iy, iw, ih), String("Remove Custom Data") if has_data else String("Custom Data"), String(""), ICON_GPU_SLOT):
                var dcmd = EditorCommand.make(CMD_TOGGLE_DATA, CMD_SRC_HUMAN); dcmd.entity_id = eid
                _ = editor_dispatch_command(state, frame, dcmd, alloc_fn, free_fn); state.add_comp_open = 0
            if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not mr.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
                state.add_comp_open = 0
                state.layout_dirty = 1
            ui_overlay_end(state.ui_ctx)

    else:
        ui_label(state.ui_ctx, ui_next_rect(state.ui_ctx, 0.0, 24.0), String("No entity selected"), state.ui_ctx.theme.text_muted)

    # Skeletal Animation & Morph Targets Card (bilingual CMD_SET_ANIM)
    if state.skin.slot_count > 0:
        var sl = skin_runtime_get_slot(state.skin, 0)
        var n_clips = min(Int(sl.desc.clip_count) if sl.desc.clip_count > 0 else 1, 4)
        var n_morphs = min(Int(sl.desc.morph_target_count), 4)
        var row_h = state.ui_ctx.theme.scaled(22.0)
        var card_h = state.ui_ctx.theme.scaled(56.0) + (row_h + gap if n_clips > 1 else Float32(0.0)) + Float32(n_morphs) * (row_h + gap)
        var ar = ui_next_rect(state.ui_ctx, 0.0, card_h)
        ui_panel(state.ui_ctx, ar, state.ui_ctx.theme.bg_card, state.ui_ctx.theme.border_subtle, state.ui_ctx.theme.radius_md, 1)
        var ay = ar.y + state.ui_ctx.theme.scaled(5.0)
        var aw = max(ar.w - pad * 2.0, Float32(80.0))
        ui_label(state.ui_ctx, UiRect(ar.x + pad, ay, aw, state.ui_ctx.theme.scaled(16.0)), String("Animation & Morphs"), state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)
        ay += state.ui_ctx.theme.scaled(21.0)
        var play_w = state.ui_ctx.theme.scaled(58.0)
        if ui_button(state.ui_ctx, ui_id("anim_play"), UiRect(ar.x + pad, ay, play_w, row_h), String("Pause") if sl.playing != 0 else String("Play")):
            var ac = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
            ac.arg0 = 0; ac.arg1 = 0; ac.f0 = Float32(0.0) if sl.playing != 0 else Float32(1.0)
            _ = editor_dispatch_command(state, frame, ac, alloc_fn, free_fn)
        var sp_v = sl.speed
        var sp_r = UiRect(ar.x + pad + play_w + gap, ay, max(aw - play_w - gap, Float32(44.0)), row_h)
        if ui_float_scrubber(state.ui_ctx, ui_id("anim_spd"), sp_r, String("x"), sp_v, 0.02, 0.0, 3.0, 0, 2).changed:
            var sc = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
            sc.arg0 = 0; sc.arg1 = 2; sc.f0 = sp_v; sc.merge_key = ui_id("anim_spd")
            _ = editor_dispatch_command(state, frame, sc, alloc_fn, free_fn)
        ay += row_h + gap
        if n_clips > 1:
            var cw = (aw - gap * Float32(n_clips - 1)) / Float32(n_clips)
            for ci in range(n_clips):
                var lbl = String("C0") if ci == 0 else (String("C1") if ci == 1 else (String("C2") if ci == 2 else String("C3")))
                if ui_button(state.ui_ctx, ui_id_u64(ui_id("anim_c"), UInt64(ci)), UiRect(ar.x + pad + Float32(ci) * (cw + gap), ay, cw, row_h), lbl, sl.active_clip == UInt32(ci)):
                    var cc = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
                    cc.arg0 = 0; cc.arg1 = 1; cc.f0 = Float32(ci); cc.f1 = Float32(0.25)
                    _ = editor_dispatch_command(state, frame, cc, alloc_fn, free_fn)
            ay += row_h + gap
        for mi in range(n_morphs):
            var mw = sl.get_morph(mi)
            var ml = String("M0") if mi == 0 else (String("M1") if mi == 1 else (String("M2") if mi == 2 else String("M3")))
            if ui_float_scrubber(state.ui_ctx, ui_id_u64(ui_id("anim_m"), UInt64(mi)), UiRect(ar.x + pad, ay, aw, row_h), ml, mw, 0.02, -1.0, 1.5, 0, 2).changed:
                var mc = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
                mc.arg0 = 0; mc.arg1 = 3; mc.f0 = Float32(mi); mc.f1 = mw
                _ = editor_dispatch_command(state, frame, mc, alloc_fn, free_fn)
            ay += row_h + gap

    if state.profiler_open == 0:
        ui_scroll_end(state.ui_ctx, state.insp_scroll)
        return

    # Live Sirius 32B RCPG + Planar ECS Telemetry Card
    var live_samples: UInt64 = 0
    var live_age: UInt64 = 0
    if frame.light_guides_ptr != 0:
        var cells = Pointer[LightGuideCell, ImmAnyOrigin](unsafe_from_address=Int(frame.light_guides_ptr))
        var probe = Int(entity_index(eid) & 3)
        live_samples = UInt64(cells[unsafe_offset=probe].sample_count)
        live_age = UInt64(cells[unsafe_offset=probe].frame_age)

    var tel_r = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(98.0))
    var tl_h = state.ui_ctx.theme.scaled(19.0)
    var ico_s = state.ui_ctx.theme.scaled(14.0)
    ui_panel(state.ui_ctx, tel_r, state.ui_ctx.theme.bg_card, state.ui_ctx.theme.border_subtle, state.ui_ctx.theme.radius_md, 1)
    var cl = state.ui_ctx.clip.current().intersect(tel_r)
    _ = ui_emit_icon_ctx(state.ui_ctx, tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(7.0), ico_s, ICON_SIRIUS, state.ui_ctx.theme.accent, cl)
    ui_label(state.ui_ctx, UiRect(tel_r.x + pad + ico_s + state.ui_ctx.theme.pad_xs, tel_r.y + state.ui_ctx.theme.scaled(5.0), tel_r.w - pad * 2.0 - ico_s - state.ui_ctx.theme.pad_xs, tl_h), String("Sirius GI & ECS"), state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)

    var l1 = Array[UInt8, 64](fill=0)
    var p1 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(l1.unsafe_ptr()))
    var n1 = 0
    fmt_str(p1, n1, 64, "GI: "); fmt_str(p1, n1, 64, "ON" if frame.sirius_guiding_enabled != 0 else "OFF")
    fmt_str(p1, n1, 64, " | SG "); fmt_u64(p1, n1, 64, UInt64(caps.subgroup_size))
    fmt_str(p1, n1, 64, " | SMP "); fmt_u64(p1, n1, 64, live_samples)
    fmt_str(p1, n1, 64, " | AGE "); fmt_u64(p1, n1, 64, live_age)
    ui_label_bytes(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(28.0), tel_r.w - pad * 2.0, tl_h), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p1)), n1, state.ui_ctx.theme.text_secondary)
    _ = l1.unsafe_ptr()

    var l2 = Array[UInt8, 64](fill=0)
    var p2 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(l2.unsafe_ptr()))
    var n2 = 0
    fmt_str(p2, n2, 64, "ARCH "); fmt_u64(p2, n2, 64, UInt64(state.ecs.archetype_count))
    fmt_str(p2, n2, 64, " | PROMO "); fmt_u64(p2, n2, 64, UInt64(state.ecs.total_promotions))
    fmt_str(p2, n2, 64, " | FLUSH "); fmt_u64(p2, n2, 64, UInt64(state.ecs.last_flushed_tiles))
    ui_label_bytes(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(50.0), tel_r.w - pad * 2.0, tl_h), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p2)), n2, state.ui_ctx.theme.text_secondary)
    _ = l2.unsafe_ptr()

    var l3 = Array[UInt8, 64](fill=0)
    var p3 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(l3.unsafe_ptr()))
    var n3 = 0
    fmt_str(p3, n3, 64, "XFER: ")
    if (caps.transfer_caps & VK_CAP_UMA_COHERENT) != 0:
        fmt_str(p3, n3, 64, "UMA ")
    if (caps.transfer_caps & VK_CAP_REBAR) != 0:
        fmt_str(p3, n3, 64, "ReBAR ")
    if (caps.transfer_caps & VK_CAP_ASYNC_TRANSFER) != 0:
        fmt_str(p3, n3, 64, "ASYNC")
    if caps.transfer_caps == 0:
        fmt_str(p3, n3, 64, "STAGED")
    fmt_str(p3, n3, 64, " | RQ "); fmt_u64(p3, n3, 64, UInt64(caps.hw_ray_query))
    ui_label_bytes(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(72.0), tel_r.w - pad * 2.0, tl_h), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p3)), n3, state.ui_ctx.theme.text_muted)
    _ = l3.unsafe_ptr()

    _ = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(10.0))
    ui_scroll_end(state.ui_ctx, state.insp_scroll)
