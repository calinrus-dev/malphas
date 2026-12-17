from abi.host import (
    AllocPagesFn,
    FrameState,
    FreePagesFn,
    VK_CAP_ASYNC_TRANSFER,
    VK_CAP_REBAR,
    VK_CAP_UMA_COHERENT,
    VkCaps,
)
from ecs.archetype import INVALID_ENTITY, RESIDENCY_GPU_SWARM, entity_index
from ecs.registry import (
    DTYPE_BOOL,
    DTYPE_F32,
    DTYPE_I32,
    DTYPE_U32,
    FIELD_FLAG_UI_ANGLE,
    FIELD_FLAG_UI_CHECKBOX,
    FIELD_FLAG_UI_READONLY,
    FIELD_FLAG_UI_VEC3_GROUP,
    FIELD_LEAF_SHIFT,
    MAX_COMPONENTS,
    STORAGE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    CompMask256,
    FieldDesc,
)
from ecs.slab import (
    COL_GPU_SLOT,
    COL_PACKED_META,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COMP_DATA,
    COMP_VELOCITY,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    pack_render_meta,
    slab_col_f32,
    slab_col_u32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
    unpack_material_id,
)
from ecs.world import (
    EcsWorld,
    ecs_get_comp_name,
    ecs_get_component_field_range,
    ecs_get_dynamic_blob,
    ecs_get_planar_leaf_ptr,
    ecs_get_sparse_component,
    ecs_get_telemetry,
    ecs_is_alive,
    ecs_set_local_pos,
    ecs_transition_component,
)
from scene.scene_components import SceneCompIds, rhi_lookup_scene_comp_ids
from anim_runtime.skin_runtime import skin_runtime_get_slot
from sirius.light_guide import LightGuideCell
from ui.ui import (
    ICON_CAMERA,
    ICON_CARET_DOWN,
    ICON_CARET_RIGHT,
    ICON_COLOR_PICK,
    ICON_GPU_SLOT,
    ICON_LIGHT,
    ICON_MATERIAL,
    ICON_PANEL_RIGHT,
    ICON_PLUS,
    ICON_RENDER,
    ICON_SIRIUS,
    ICON_TRANSFORM,
    ICON_VELOCITY,
    ICON_WORLD,
    ICON_YAW,
    UI_BTN_LEFT,
    UI_CURSOR_POINTER,
    UiRect,
    ui_begin_row,
    ui_button,
    ui_checkbox,
    ui_color_picker,
    ui_context_menu_item,
    ui_emit_icon_ctx,
    ui_end_container,
    ui_float_scrubber,
    ui_hit_test,
    ui_icon_button,
    ui_id,
    ui_id_u64,
    ui_label,
    ui_next_rect,
    ui_overlay_begin,
    ui_overlay_end,
    ui_panel,
    ui_scroll_begin,
    ui_scroll_end,
    ui_vec3_row,
)
from workbench.commands import (
    CMD_ATTACH_SCENE_COMP,
    CMD_CYCLE_MATERIAL,
    CMD_FLAG_HAS_X,
    CMD_FLAG_HAS_Y,
    CMD_FLAG_HAS_Z,
    CMD_SET_ANIM,
    CMD_SET_FIELD_F32,
    CMD_SET_TRANSFORM,
    CMD_SRC_HUMAN,
    CMD_TOGGLE_DATA,
    CMD_TOGGLE_VELOCITY,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.state import (
    EDITOR_MODE_EDIT,
    EditorWorldState,
    editor_set_status,
    fmt_bytes,
    fmt_f32,
    fmt_str,
    fmt_string,
    fmt_u64,
    fmt_i32,
    slab_tier_name,
    ui_label_bytes,
)
from workbench.position import draw_position_row, editor_cancel_position_text
from workbench.scene_tree import editor_entity_icon_and_name
from workbench.undo import undo_push, undo_seal_coalesce


def _field_ptr(world: EcsWorld, eid: UInt64, comp_id: Int, fd: FieldDesc) -> UInt64:
    """Resolves the exact raw memory address of a FieldDesc on entity `eid` across all storage kinds."""
    if not ecs_is_alive(world, eid) or comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return 0
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var row = Int(rec.row_in_slab)
    if comp_id < 8:
        var col = Int((fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)
        var hdr = slab_header(rec.slab_ptr)[]
        if not slab_has_col(hdr, col):
            return 0
        return UInt64(Int(slab_col_f32(rec.slab_ptr, col)) + row * 4)

    var cd = world.comp_descs()[unsafe_offset=comp_id]
    if cd.storage_kind == STORAGE_TABLE_PLANAR_SOA:
        var leaf_idx = Int((fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)
        return ecs_get_planar_leaf_ptr(world, eid, comp_id, leaf_idx)
    if cd.storage_kind == STORAGE_SPARSE_SET:
        var sp = ecs_get_sparse_component(world, eid, comp_id)
        return sp + UInt64(fd.byte_offset) if sp != 0 else 0
    var base = ecs_get_dynamic_blob(world, eid, comp_id)
    return base + UInt64(fd.byte_offset) if base != 0 else 0


def _mark_entity_field_dirty(mut world: EcsWorld, eid: UInt64, comp_id: Int):
    if not ecs_is_alive(world, eid):
        return
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var ch = DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
    slab_mark_row_epoch(rec.slab_ptr, Int(rec.row_in_slab), world.change_epoch, ch)
    if comp_id == 0 or comp_id == 3:
        world.waves_dirty = 1


def inspector_read_field_f32(
    world: EcsWorld, eid: UInt64, comp_id: Int, field_idx: Int, mut out_val: Float32
) -> Bool:
    """Public FieldDesc-driven f32 reader (supports core cid 0..7 and registered user PlanarSchema[T])."""
    var start = 0
    var count = 0
    if not ecs_get_component_field_range(world, comp_id, start, count) or field_idx < 0 or field_idx >= count:
        return False
    var fd = world.field_descs()[unsafe_offset=start + field_idx]
    if fd.dtype_code != DTYPE_F32:
        return False
    var addr = _field_ptr(world, eid, comp_id, fd)
    if addr == 0:
        return False
    out_val = Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(addr))[]
    return True


def inspector_write_field_f32(
    mut world: EcsWorld, eid: UInt64, comp_id: Int, field_idx: Int, new_val: Float32
) -> Bool:
    """Public FieldDesc-driven f32 writer with dirty-mask propagation and observer hooks."""
    var start = 0
    var count = 0
    if not ecs_get_component_field_range(world, comp_id, start, count) or field_idx < 0 or field_idx >= count:
        return False
    var fd = world.field_descs()[unsafe_offset=start + field_idx]
    if fd.dtype_code != DTYPE_F32 or (fd.flags & FIELD_FLAG_UI_READONLY) != 0:
        return False
    if comp_id == 0 and field_idx < 3:
        var tel = ecs_get_telemetry(world, eid)
        if tel.alive == 0:
            return False
        var nx = new_val if field_idx == 0 else tel.local_x
        var ny = new_val if field_idx == 1 else tel.local_y
        var nz = new_val if field_idx == 2 else tel.local_z
        ecs_set_local_pos(world, eid, nx, ny, nz)
        world.waves_dirty = 1
        return True
    var addr = _field_ptr(world, eid, comp_id, fd)
    if addr == 0:
        return False
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = new_val
    _mark_entity_field_dirty(world, eid, comp_id)
    return True


def _fd_name_to_buf(fd: FieldDesc, out_buf: Pointer[UInt8, MutUntrackedOrigin]) -> Int:
    var n = min(Int(fd.name_len), 24)
    for i in range(n):
        out_buf[unsafe_offset=i] = fd.name_byte(i)
    out_buf[unsafe_offset=n] = 0
    return n


def _storage_badge(kind: UInt8) -> String:
    if kind == STORAGE_PLANAR_SOA:
        return String("SOA")
    if kind == STORAGE_TABLE_PLANAR_SOA:
        return String("PLANAR")
    if kind == STORAGE_TABLE_BLOB:
        return String("BLOB")
    if kind == STORAGE_TABLE_COLD:
        return String("COLD")
    if kind == STORAGE_SPARSE_SET:
        return String("SPARSE")
    return String("TAG")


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
    if comp_id == cids.material_cid:
        return ICON_MATERIAL
    if comp_id == cids.camera_cid:
        return ICON_CAMERA
    if comp_id == cids.env_cid:
        return ICON_SIRIUS
    if comp_id == cids.animator_cid:
        return ICON_VELOCITY
    return ICON_GPU_SLOT


def _draw_comp_header(
    mut state: EditorWorldState,
    comp_id: Int,
    cids: SceneCompIds,
    rect: UiRect,
    collapsed: Bool,
    storage_kind: UInt8,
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

    if comp_id == 0:
        var title_x = icx + ics + pad
        ui_label(state.ui_ctx, UiRect(title_x, rect.y, max(rect.x1() - title_x, Float32(0)), rect.h),
                 String("Local position (units)"), state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_sm)
        return toggled

    var nbuf = Array[UInt8, 32](fill=0)
    var np = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(nbuf.unsafe_ptr()))
    var nlen = ecs_get_comp_name(state.ecs, comp_id, np, 31)
    var im_np = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(np))
    var lbl_x = icx + ics + pad
    var bw = state.ui_ctx.theme.scaled(42.0)
    var bh_pad = state.ui_ctx.theme.scaled(4.0)
    ui_label_bytes(
        state.ui_ctx, UiRect(lbl_x, rect.y, max(rect.x1() - lbl_x - bw - pad * 2.0, Float32(20.0)), rect.h),
        im_np, nlen, state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_sm,
    )
    _ = nbuf.unsafe_ptr()

    var badge_r = UiRect(rect.x1() - bw - pad, rect.y + bh_pad, bw, max(rect.h - bh_pad * 2.0, Float32(12.0)))
    ui_panel(state.ui_ctx, badge_r, state.ui_ctx.theme.bg_input, 0, state.ui_ctx.theme.radius_sm, 0)
    ui_label(state.ui_ctx, badge_r, _storage_badge(storage_kind), state.ui_ctx.theme.text_muted, state.ui_ctx.theme.font_sm * Float32(0.80), False, True)
    return toggled


def _draw_component_fields(
    mut state: EditorWorldState,
    mut frame: FrameState,
    eid: UInt64,
    comp_id: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    var f_start = 0
    var f_count = 0
    if not ecs_get_component_field_range(state.ecs, comp_id, f_start, f_count):
        return

    var row_h = state.ui_ctx.theme.scaled(22.0)
    var fds = state.ecs.field_descs()
    var i = 0
    while i < f_count:
        var fd = fds[unsafe_offset=f_start + i]
        var is_ro = (fd.flags & FIELD_FLAG_UI_READONLY) != 0

        # Group consecutive 3x DTYPE_F32 FIELD_FLAG_UI_VEC3_GROUP into a Godot-style X/Y/Z row
        if (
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
            var r = ui_next_rect(state.ui_ctx, 0.0, row_h)
            if comp_id == 0 and i == 0 and not is_ro:
                draw_position_row(state, frame, eid, r, vx, vy, vz, alloc_fn, free_fn)
                i += 3
                continue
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
                    Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(rp)),
                    rn, state.ui_ctx.theme.text_muted, state.ui_ctx.theme.font_sm,
                )
                _ = rbuf.unsafe_ptr()
            else:
                var mn_v = Float32(0.08) if comp_id == 3 else Float32(-1000.0)
                var bid = ui_id_u64(ui_id("insp_vec3"), UInt64(comp_id * 64 + i) ^ eid)
                var sres = ui_vec3_row(state.ui_ctx, bid, r, grp_lbl, vx, vy, vz, 0.02, mn_v, 1000.0, 2)
                if sres.changed:
                    var c0 = EditorCommand.make(CMD_SET_FIELD_F32, CMD_SRC_HUMAN); c0.entity_id = eid; c0.arg0 = UInt32(comp_id); c0.arg1 = UInt32(i); c0.f0 = vx; c0.merge_key = bid
                    var c1 = EditorCommand.make(CMD_SET_FIELD_F32, CMD_SRC_HUMAN); c1.entity_id = eid; c1.arg0 = UInt32(comp_id); c1.arg1 = UInt32(i + 1); c1.f0 = vy; c1.merge_key = bid
                    var c2 = EditorCommand.make(CMD_SET_FIELD_F32, CMD_SRC_HUMAN); c2.entity_id = eid; c2.arg0 = UInt32(comp_id); c2.arg1 = UInt32(i + 2); c2.f0 = vz; c2.merge_key = bid
                    _ = editor_dispatch_command(state, frame, c0, alloc_fn, free_fn)
                    _ = editor_dispatch_command(state, frame, c1, alloc_fn, free_fn)
                    _ = editor_dispatch_command(state, frame, c2, alloc_fn, free_fn)
                if sres.committed and state.mode == EDITOR_MODE_EDIT:
                    undo_seal_coalesce(state.undo)
                    state.layout_dirty = 1
            i += 3
            continue

        # Single FieldDesc entry (100% freestanding zero-alloc byte buffers)
        var fnbuf = Array[UInt8, 32](fill=0)
        var fnp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(fnbuf.unsafe_ptr()))
        var fn_len = _fd_name_to_buf(fd, fnp)
        var fn_im = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(fnp))

        var r = ui_next_rect(state.ui_ctx, 0.0, row_h)
        var fid = ui_id_u64(ui_id("insp_f"), UInt64(comp_id * 64 + i) ^ eid)

        if fd.dtype_code == DTYPE_F32:
            var fv: Float32 = 0.0
            _ = inspector_read_field_f32(state.ecs, eid, comp_id, i, fv)
            if is_ro:
                var vbuf = Array[UInt8, 48](fill=0)
                var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(vbuf.unsafe_ptr()))
                var vn = 0
                fmt_bytes(vp, vn, 48, fn_im, fn_len); fmt_str(vp, vn, 48, ": "); fmt_f32(vp, vn, 48, fv, 2)
                ui_label_bytes(state.ui_ctx, r, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(vp)), vn, state.ui_ctx.theme.text_muted)
                _ = vbuf.unsafe_ptr()
            else:
                var is_ang = (fd.flags & FIELD_FLAG_UI_ANGLE) != 0
                var spd = Float32(0.025) if is_ang else Float32(0.02)
                var lbl_w = min(r.w * Float32(0.38), state.ui_ctx.theme.scaled(96.0))
                var lx = r.x
                if is_ang:
                    var fico = state.ui_ctx.theme.scaled(12.0)
                    var rcl = state.ui_ctx.clip.current().intersect(r)
                    _ = ui_emit_icon_ctx(state.ui_ctx, lx, r.y + (r.h - fico) * 0.5, fico, ICON_YAW, state.ui_ctx.theme.text_muted, rcl)
                    lx += fico + state.ui_ctx.theme.pad_xs
                    ui_label(state.ui_ctx, UiRect(lx, r.y, max(lbl_w - (lx - r.x), Float32(16.0)), r.h), String("Yaw"), state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)
                else:
                    ui_label_bytes(state.ui_ctx, UiRect(lx, r.y, lbl_w, r.h), fn_im, fn_len, state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)
                var sc_r = UiRect(r.x + lbl_w + 4.0, r.y, max(r.w - lbl_w - 4.0, Float32(36.0)), r.h)
                var sres = ui_float_scrubber(state.ui_ctx, fid, sc_r, String(""), fv, spd, -1000.0, 1000.0, 0, 2)
                if sres.changed:
                    var fcmd = EditorCommand.make(CMD_SET_FIELD_F32, CMD_SRC_HUMAN)
                    fcmd.entity_id = eid; fcmd.arg0 = UInt32(comp_id); fcmd.arg1 = UInt32(i); fcmd.f0 = fv; fcmd.merge_key = fid
                    _ = editor_dispatch_command(state, frame, fcmd, alloc_fn, free_fn)
                if sres.committed and state.mode == EDITOR_MODE_EDIT:
                    undo_seal_coalesce(state.undo)
                    state.layout_dirty = 1
        elif fd.dtype_code == DTYPE_BOOL or (fd.flags & FIELD_FLAG_UI_CHECKBOX) != 0:
            var addr = _field_ptr(state.ecs, eid, comp_id, fd)
            if addr != 0:
                var p_b = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(addr))
                var chk = p_b[] != 0
                if ui_checkbox(state.ui_ctx, fid, r, String(""), chk, not is_ro):
                    p_b[] = UInt8(1 if chk else 0)
                    _mark_entity_field_dirty(state.ecs, eid, comp_id)
                    if state.mode == EDITOR_MODE_EDIT:
                        _ = undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0)
                    state.layout_dirty = 1
                var box_off = min(r.h - 4.0, state.ui_ctx.theme.scaled(16.0)) + state.ui_ctx.theme.pad_sm + 2.0
                ui_label_bytes(state.ui_ctx, UiRect(r.x + box_off, r.y, max(r.w - box_off, Float32(0.0)), r.h), fn_im, fn_len, state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_sm)
        elif fd.dtype_code == DTYPE_U32 or fd.dtype_code == DTYPE_I32:
            var addr = _field_ptr(state.ecs, eid, comp_id, fd)
            if addr != 0:
                var uval = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[]
                var col = Int((fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)
                if comp_id == 3 and col == COL_PACKED_META:
                    var mat_id = unpack_material_id(uval)
                    var lbl_w = min(r.w * Float32(0.48), state.ui_ctx.theme.scaled(118.0))
                    var mico = state.ui_ctx.theme.scaled(12.0)
                    var mcl = state.ui_ctx.clip.current().intersect(r)
                    _ = ui_emit_icon_ctx(state.ui_ctx, r.x, r.y + (r.h - mico) * 0.5, mico, ICON_MATERIAL, state.ui_ctx.theme.text_muted, mcl)
                    var mbuf = Array[UInt8, 24](fill=0)
                    var mp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(mbuf.unsafe_ptr()))
                    var mn = 0
                    fmt_str(mp, mn, 24, "Material #"); fmt_u64(mp, mn, 24, UInt64(mat_id))
                    var mx = r.x + mico + state.ui_ctx.theme.pad_xs
                    ui_label_bytes(state.ui_ctx, UiRect(mx, r.y, max(lbl_w - (mx - r.x), Float32(20.0)), r.h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(mp)), mn, state.ui_ctx.theme.text_secondary)
                    _ = mbuf.unsafe_ptr()
                    if ui_button(state.ui_ctx, fid, UiRect(r.x + lbl_w + 4.0, r.y, max(r.w - lbl_w - 4.0, Float32(48.0)), r.h), String("Cycle Mat")):
                        var mcmd = EditorCommand.make(CMD_CYCLE_MATERIAL, CMD_SRC_HUMAN)
                        mcmd.entity_id = eid
                        _ = editor_dispatch_command(state, frame, mcmd, alloc_fn, free_fn)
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
                    ui_label_bytes(state.ui_ctx, UiRect(gx, r.y, max(r.x1() - gx, Float32(20.0)), r.h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(vp)), vn, state.ui_ctx.theme.text_muted)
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
    """Right docked panel: Dynamic FieldDesc Inspector + Component transitions + Color Picker + Sirius 32B telemetry."""
    var eid = state.selected_entity_id
    if eid != state.inspector_entity:
        editor_cancel_position_text(state)
        state.inspector_entity = eid
        state.insp_scroll.scroll_y = 0
        state.add_comp_open = 0
    if rect.w <= 1.0 or rect.h <= 1.0:
        editor_cancel_position_text(state)
        return
    ui_panel(state.ui_ctx, rect, state.ui_ctx.theme.bg_panel, 0, 0, 0)
    var th = state.ui_ctx.theme
    var pad = th.pad_sm
    var gap = th.pad_xs
    var hdr_h = min(rect.h, th.scaled(48.0))
    var hdr_r = UiRect(rect.x, rect.y, rect.w, hdr_h)
    ui_panel(state.ui_ctx, hdr_r, th.bg_card, th.border_subtle, 0, 1)
    var bsz = state.ui_ctx.theme.scaled(22.0)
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
        var identity = editor_entity_icon_and_name(state.ecs, cids, eid, tel.prefab_id)
        var icon = th.scaled(16.0)
        _ = ui_emit_icon_ctx(state.ui_ctx, rect.x + pad, rect.y + (hdr_h - icon) * 0.5,
                             icon, identity[0], th.accent, state.ui_ctx.clip.current().intersect(hdr_r))
        var tx = rect.x + pad * 2.0 + icon
        var tw = max(rect.x1() - tx - bsz - pad * 2.0, Float32(0.0))
        var tbuf = Array[UInt8, 48](fill=0)
        var tp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(tbuf.unsafe_ptr()))
        var tn = 0
        fmt_str(tp, tn, 48, "#"); fmt_u64(tp, tn, 48, UInt64(entity_index(eid)))
        fmt_str(tp, tn, 48, " ")
        fmt_string(tp, tn, 48, identity[1])
        ui_label_bytes(state.ui_ctx, UiRect(tx, rect.y + gap, tw, th.scaled(21.0)),
                       Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(tp)), tn, th.text_primary, th.font_lg)
        _ = tbuf.unsafe_ptr()

        var sbuf = Array[UInt8, 64](fill=0)
        var sp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(sbuf.unsafe_ptr()))
        var sn = 0
        fmt_str(sp, sn, 64, "Inspector  |  A"); fmt_u64(sp, sn, 64, UInt64(tel.archetype_idx))
        fmt_str(sp, sn, 64, " | "); fmt_string(sp, sn, 64, slab_tier_name(tel.slab_bytes))
        if cids.light_cid >= 0 and mask256.has(cids.light_cid):
            fmt_str(sp, sn, 64, " | Light")
        if cids.camera_cid >= 0 and mask256.has(cids.camera_cid):
            fmt_str(sp, sn, 64, " | Cam")
        if cids.env_cid >= 0 and mask256.has(cids.env_cid):
            fmt_str(sp, sn, 64, " | Env")
        if cids.material_cid >= 0 and mask256.has(cids.material_cid):
            fmt_str(sp, sn, 64, " | PBR")
        if arch.residency == RESIDENCY_GPU_SWARM:
            fmt_str(sp, sn, 64, " | SWARM")
        ui_label_bytes(state.ui_ctx, UiRect(tx, rect.y + th.scaled(25.0), tw, th.scaled(18.0)),
                       Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(sp)), sn, th.text_secondary, th.font_sm)
        _ = sbuf.unsafe_ptr()

    if state.add_comp_open != 0:
        state.ui_ctx.input.hover_consumed = True
    var scroll_vp = UiRect(rect.x, rect.y + hdr_h, rect.w, max(rect.h - hdr_h, Float32(0.0)))
    _ = ui_scroll_begin(state.ui_ctx, ui_id("insp_scroll"), scroll_vp, state.insp_scroll, gap, pad)

    if tel.alive != 0:
        # Dynamic FieldDesc-driven Component Cards (core cid 0..7 + SceneLight/PbrMaterial/SceneCamera/SceneEnvironment)
        var descs = state.ecs.comp_descs()
        var lim = min(Int(state.ecs.comp_count), MAX_COMPONENTS)
        for cid in range(lim):
            var cd = descs[unsafe_offset=cid]
            if cd.name_hash == 0 or cd.field_desc_count == 0:
                continue
            var present = mask256.has(cid)
            if not present and cd.storage_kind == STORAGE_SPARSE_SET:
                present = ecs_get_sparse_component(state.ecs, eid, cid) != 0
            if not present:
                continue
            var cbit = UInt64(1) << UInt64(cid & 63)
            var is_col = (state.comp_collapsed_mask & cbit) != 0
            var ch_r = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(24.0))
            if cid == 0:
                var reset_w = th.scaled(54.0)
                var reset = UiRect(ch_r.x1() - reset_w, ch_r.y, reset_w, ch_r.h)
                ch_r.w = max(ch_r.w - reset_w - gap, Float32(0.0))
                if tel.local_x == 0 and tel.local_y == 0 and tel.local_z == 0:
                    ui_label(state.ui_ctx, reset, String("Reset"), th.text_muted, th.font_sm, False, True)
                elif ui_button(state.ui_ctx, ui_id("insp_reset_pos"), reset, String("Reset")):
                    var cmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
                    cmd.entity_id = eid
                    cmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
                    _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
            if _draw_comp_header(state, cid, cids, ch_r, is_col, cd.storage_kind):
                state.comp_collapsed_mask ^= cbit
                state.layout_dirty = 1
                is_col = not is_col
                if cid == 0:
                    editor_cancel_position_text(state)
            if not is_col:
                _draw_component_fields(state, frame, eid, cid, alloc_fn, free_fn)

        # Clean "+ Add Component" Trigger + Data-Oriented Popover (all transitions via EditorCommand)
        var add_r = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(26.0))
        if ui_button(state.ui_ctx, ui_id("insp_add_comp"), add_r, String("+ Add / Toggle Component")):
            state.add_comp_open = 0 if state.add_comp_open != 0 else 1
            state.layout_dirty = 1

        if state.add_comp_open != 0:
            ui_overlay_begin(state.ui_ctx)
            var mw = min(rect.w - pad * 2.0, th.scaled(232.0))
            var ih = th.scaled(25.0)
            var mh = ih * 7.0 + th.pad_xs * 2.0
            var mx = rect.x + (rect.w - mw) * 0.5
            var my = min(add_r.y1() + 4.0, max(state.ui_ctx.fb_height - mh - 8.0, Float32(8.0)))
            var mr = UiRect(mx, my, mw, mh)
            ui_panel(state.ui_ctx, mr, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)
            var ix = mr.x + th.pad_xs
            var iy = mr.y + th.pad_xs
            var iw = mr.w - th.pad_xs * 2.0
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_light"), UiRect(ix, iy, iw, ih), String("SceneLight (Point)"), String("48B SoA"), ICON_LIGHT):
                var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN); c.entity_id = eid; c.arg0 = 1
                _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.add_comp_open = 0
            iy += ih
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_mat"), UiRect(ix, iy, iw, ih), String("PbrMaterial"), String("48B SoA"), ICON_MATERIAL):
                var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN); c.entity_id = eid; c.arg0 = 2
                _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.add_comp_open = 0
            iy += ih
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_cam"), UiRect(ix, iy, iw, ih), String("SceneCamera"), String("48B SoA"), ICON_CAMERA):
                var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN); c.entity_id = eid; c.arg0 = 3
                _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.add_comp_open = 0
            iy += ih
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_env"), UiRect(ix, iy, iw, ih), String("SceneEnvironment"), String("48B SoA"), ICON_SIRIUS):
                var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN); c.entity_id = eid; c.arg0 = 4
                _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.add_comp_open = 0
            iy += ih
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_anim"), UiRect(ix, iy, iw, ih), String("SceneAnimator"), String("64B SoA"), ICON_VELOCITY):
                var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN); c.entity_id = eid; c.arg0 = 5
                _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.add_comp_open = 0
            iy += ih
            var has_vel = mask256.has(1)
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_vel"), UiRect(ix, iy, iw, ih), String("Remove Velocity") if has_vel else String("Velocity"), String("SOA"), ICON_VELOCITY):
                var vcmd = EditorCommand.make(CMD_TOGGLE_VELOCITY, CMD_SRC_HUMAN); vcmd.entity_id = eid
                _ = editor_dispatch_command(state, frame, vcmd, alloc_fn, free_fn); state.add_comp_open = 0
            iy += ih
            var has_data = mask256.has(7)
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_data"), UiRect(ix, iy, iw, ih), String("Remove Custom Data") if has_data else String("Custom Data"), String("SOA"), ICON_GPU_SLOT):
                var dcmd = EditorCommand.make(CMD_TOGGLE_DATA, CMD_SRC_HUMAN); dcmd.entity_id = eid
                _ = editor_dispatch_command(state, frame, dcmd, alloc_fn, free_fn); state.add_comp_open = 0
            if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not mr.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
                state.add_comp_open = 0
                state.layout_dirty = 1
            ui_overlay_end(state.ui_ctx)

        # Material / Albedo Tint Color Picker (#RRGGBB + Visual HSV)
        var col_card = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(56.0))
        ui_panel(state.ui_ctx, col_card, state.ui_ctx.theme.bg_card, state.ui_ctx.theme.border_subtle, state.ui_ctx.theme.radius_md, 1)
        var ccl = state.ui_ctx.clip.current().intersect(col_card)
        var cico = state.ui_ctx.theme.scaled(13.0)
        _ = ui_emit_icon_ctx(state.ui_ctx, col_card.x + pad, col_card.y + state.ui_ctx.theme.scaled(6.0), cico, ICON_COLOR_PICK, state.ui_ctx.theme.accent, ccl)
        var al_x = col_card.x + pad + cico + gap
        ui_label(state.ui_ctx, UiRect(al_x, col_card.y + state.ui_ctx.theme.scaled(4.0), state.ui_ctx.theme.scaled(90.0), state.ui_ctx.theme.scaled(16.0)), String("Albedo Tint"), state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)
        ui_label(state.ui_ctx, UiRect(al_x + state.ui_ctx.theme.scaled(74.0), col_card.y + state.ui_ctx.theme.scaled(4.0), max(col_card.x1() - al_x - state.ui_ctx.theme.scaled(82.0), Float32(40.0)), state.ui_ctx.theme.scaled(16.0)), String("#Hex / HSV"), state.ui_ctx.theme.text_muted, state.ui_ctx.theme.font_sm * Float32(0.88), True, False)
        var pr = UiRect(col_card.x + pad, col_card.y + state.ui_ctx.theme.scaled(25.0), max(col_card.w - pad * 2.0, Float32(80.0)), state.ui_ctx.theme.scaled(24.0))
        if ui_color_picker(state.ui_ctx, ui_id_u64(ui_id("insp_mat_col"), eid), pr, state.mat_tint_rgba, state.mat_picker):
            state.layout_dirty = 1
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
            sc.arg0 = 0; sc.arg1 = 2; sc.f0 = sp_v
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

    # Live Sirius 32B RCPG + Planar ECS Telemetry Card
    var live_samples: UInt64 = 0
    var live_age: UInt64 = 0
    if frame.light_guides_ptr != 0:
        var cells = Pointer[LightGuideCell, ImmutAnyOrigin](unsafe_from_address=Int(frame.light_guides_ptr))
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
    ui_label_bytes(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(28.0), tel_r.w - pad * 2.0, tl_h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p1)), n1, state.ui_ctx.theme.text_secondary)
    _ = l1.unsafe_ptr()

    var l2 = Array[UInt8, 64](fill=0)
    var p2 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(l2.unsafe_ptr()))
    var n2 = 0
    fmt_str(p2, n2, 64, "ARCH "); fmt_u64(p2, n2, 64, UInt64(state.ecs.archetype_count))
    fmt_str(p2, n2, 64, " | PROMO "); fmt_u64(p2, n2, 64, UInt64(state.ecs.total_promotions))
    fmt_str(p2, n2, 64, " | FLUSH "); fmt_u64(p2, n2, 64, UInt64(state.ecs.last_flushed_tiles))
    ui_label_bytes(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(50.0), tel_r.w - pad * 2.0, tl_h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p2)), n2, state.ui_ctx.theme.text_secondary)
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
    ui_label_bytes(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(72.0), tel_r.w - pad * 2.0, tl_h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p3)), n3, state.ui_ctx.theme.text_muted)
    _ = l3.unsafe_ptr()

    _ = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(10.0))
    ui_scroll_end(state.ui_ctx, state.insp_scroll)
