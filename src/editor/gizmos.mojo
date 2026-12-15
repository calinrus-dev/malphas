from std.math import sqrt
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.query import sincos_tile
from ecs.slab import (
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_YAW,
    COMP_RENDER,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
)
from ecs.world import EcsWorld, ecs_get_telemetry, ecs_is_alive, ecs_set_local_pos
from math.vec import TileF32
from rhi.planner import project_world_to_screen
from ui.ui import (
    UI_BTN_LEFT,
    UI_BTN_MIDDLE,
    UI_BTN_RIGHT,
    UI_CURSOR_GRAB,
    UI_CURSOR_GRABBING,
    UI_CURSOR_POINTER,
    UI_MOD_ALT,
    UI_MOD_SHIFT,
    UIPrimitive,
    UiRect,
    rgba8_with_alpha,
    ui_id_u64,
    ui_label,
    ui_line_2d,
    ui_panel,
    ui_push_prim,
)
from editor.commands import (
    CMD_FLAG_HAS_X,
    CMD_FLAG_HAS_Y,
    CMD_FLAG_HAS_YAW,
    CMD_FLAG_HAS_Z,
    CMD_FLAG_NON_UNIFORM_SCALE,
    CMD_SET_TRANSFORM,
    CMD_SRC_HUMAN,
    EditorCommand,
    editor_dispatch_command,
)
from editor.state import (
    EDITOR_MODE_EDIT,
    FLY_KEY_A,
    FLY_KEY_D,
    FLY_KEY_E,
    FLY_KEY_Q,
    FLY_KEY_S,
    FLY_KEY_W,
    GIZMO_AXIS_NONE,
    GIZMO_AXIS_X,
    GIZMO_AXIS_Y,
    GIZMO_AXIS_Z,
    GIZMO_MODE_MOVE,
    GIZMO_MODE_ROTATE,
    GIZMO_MODE_SCALE,
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    VIEW_MODE_UI,
    VIS_ENTITY_EDITOR_GIZMO_BIT,
    VIS_ENTITY_GPU_SWARM_BIT,
    VIS_ENTITY_ID_MASK,
    VP_DRAG_NONE,
    VP_DRAG_ORBIT,
    VP_DRAG_PAN,
    EditorWorldState,
    editor_set_status,
    fmt_str,
    fmt_u64,
    ui_label_bytes,
)
from editor.undo import undo_push, undo_seal_coalesce


@always_inline
def is_picked_gpu_swarm(raw_picked: UInt64) -> Bool:
    return (UInt32(raw_picked & 0xFFFFFFFF) & VIS_ENTITY_GPU_SWARM_BIT) != 0


@always_inline
def is_picked_editor_gizmo(raw_picked: UInt64) -> Bool:
    return (UInt32(raw_picked & 0xFFFFFFFF) & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0


@always_inline
def resolve_picked_gizmo_axis(raw_picked: UInt64) -> UInt32:
    var raw = UInt32(raw_picked & 0xFFFFFFFF)
    if (raw & VIS_ENTITY_EDITOR_GIZMO_BIT) == 0:
        return GIZMO_AXIS_NONE
    var axis = raw & VIS_ENTITY_ID_MASK
    return axis if (axis >= GIZMO_AXIS_X and axis <= GIZMO_AXIS_Z) else GIZMO_AXIS_NONE


def resolve_picked_entity(ecs: EcsWorld, raw_picked_index: UInt64) -> UInt64:
    """Maps 0.00ms GPU Visibility Buffer entity_id back to live generational CPU_HOT handle.
    Cleanly filters out bit 31 (GPU_SWARM) and bit 30 (EDITOR_GIZMO) instances.
    """
    var raw = UInt32(raw_picked_index & 0xFFFFFFFF)
    if raw == 0 or (raw & (VIS_ENTITY_GPU_SWARM_BIT | VIS_ENTITY_EDITOR_GIZMO_BIT)) != 0:
        return INVALID_ENTITY
    var idx = Int(raw & VIS_ENTITY_ID_MASK)
    if idx <= 0 or idx >= Int(ecs.max_entities):
        return INVALID_ENTITY
    var rec = ecs.entities()[unsafe_offset=idx]
    if not rec.is_alive():
        return INVALID_ENTITY
    return make_entity_id(UInt32(idx), rec.generation)


def gizmo_focus_selected(mut state: EditorWorldState):
    """Centers orbit camera target on the selected entity ('F' shortcut / tree double-click)."""
    var tel = ecs_get_telemetry(state.ecs, state.selected_entity_id)
    if tel.alive == 0:
        return
    state.ecs.cam_target_x = tel.world_x
    state.ecs.cam_target_y = tel.world_y
    state.ecs.cam_target_z = tel.world_z
    state.ecs.cam_dist = min(max(state.ecs.cam_dist, Float32(2.6)), Float32(5.5))
    state.layout_dirty = 1
    editor_set_status(state, "Camera focused on selection")


def _camera_basis(
    yaw: Float32, pitch: Float32,
    mut fx: Float32, mut fy: Float32, mut fz: Float32,
    mut sx: Float32, mut sz: Float32,
    mut ux: Float32, mut uy: Float32, mut uz: Float32,
):
    var sc = sincos_tile(TileF32(pitch, yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var sp = sc[0][0]
    var cp = sc[1][0]
    var sy = sc[0][1]
    var cy = sc[1][1]
    fx = -(cp * sy)
    fy = -sp
    fz = -(cp * cy)
    sx = -fz
    sz = fx
    var sl = sqrt(max(sx * sx + sz * sz, Float32(1e-12)))
    sx /= sl
    sz /= sl
    ux = -(sz * fy)
    uy = sz * fx - sx * fz
    uz = sx * fy


def viewport_update_camera(mut state: EditorWorldState, vp: UiRect, dt_seconds: Float32):
    """Full 3D viewport navigation: RMB/Alt+LMB Orbit, MMB/Shift+RMB Pan, Wheel Dolly, WASD+QE Fly."""
    var mx = state.ui_ctx.input.mouse_x
    var my = state.ui_ctx.input.mouse_y
    var in_vp = vp.contains(mx, my) and not state.ui_ctx.input.hover_consumed
    var mods = state.ui_ctx.input.modifiers

    # Begin orbit or pan drag inside viewport (unless gizmo owns pointer)
    if state.gizmo_drag_axis == GIZMO_AXIS_NONE and in_vp:
        var is_2d = state.view_mode != VIEW_MODE_3D
        if state.ui_ctx.input.mouse_pressed(UI_BTN_MIDDLE) or (
            state.ui_ctx.input.mouse_pressed(UI_BTN_RIGHT) and ((mods & UI_MOD_SHIFT) != 0 or is_2d)
        ):
            state.vp_drag_mode = VP_DRAG_PAN
            state.vp_drag_last_x = mx
            state.vp_drag_last_y = my
            state.layout_dirty = 1
        elif state.ui_ctx.input.mouse_pressed(UI_BTN_RIGHT) or (
            state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and (mods & UI_MOD_ALT) != 0
        ):
            state.vp_drag_mode = VP_DRAG_PAN if is_2d else VP_DRAG_ORBIT
            state.vp_drag_last_x = mx
            state.vp_drag_last_y = my
            state.layout_dirty = 1

    # End drag on button release
    if state.vp_drag_mode == VP_DRAG_ORBIT:
        if not (state.ui_ctx.input.mouse_down(UI_BTN_RIGHT) or state.ui_ctx.input.mouse_down(UI_BTN_LEFT)):
            state.vp_drag_mode = VP_DRAG_NONE
    elif state.vp_drag_mode == VP_DRAG_PAN:
        if not (state.ui_ctx.input.mouse_down(UI_BTN_MIDDLE) or state.ui_ctx.input.mouse_down(UI_BTN_RIGHT) or state.ui_ctx.input.mouse_down(UI_BTN_LEFT)):
            state.vp_drag_mode = VP_DRAG_NONE

    # Apply active orbit / pan mouse delta
    if state.vp_drag_mode != VP_DRAG_NONE:
        var dx = mx - state.vp_drag_last_x
        var dy = my - state.vp_drag_last_y
        state.vp_drag_last_x = mx
        state.vp_drag_last_y = my
        state.ui_ctx.input.cursor_shape = UI_CURSOR_GRABBING
        state.ui_ctx.input.hover_consumed = True
        if abs(dx) > 1e-4 or abs(dy) > 1e-4:
            if state.view_mode != VIEW_MODE_3D:
                var units_per_px = (state.ortho_zoom * Float32(2.0)) / max(vp.h, Float32(1.0))
                state.ortho_pan_x -= dx * units_per_px
                state.ortho_pan_y += dy * units_per_px
            elif state.vp_drag_mode == VP_DRAG_ORBIT:
                state.ecs.cam_yaw -= dx * Float32(0.0075)
                state.ecs.cam_pitch = min(
                    max(state.ecs.cam_pitch + dy * Float32(0.006), Float32(-1.35)), Float32(1.42)
                )
            else:
                var fx: Float32 = 0.0; var fy: Float32 = 0.0; var fz: Float32 = 0.0
                var sx: Float32 = 0.0; var sz: Float32 = 0.0
                var ux: Float32 = 0.0; var uy: Float32 = 0.0; var uz: Float32 = 0.0
                _camera_basis(state.ecs.cam_yaw, state.ecs.cam_pitch, fx, fy, fz, sx, sz, ux, uy, uz)
                var scale = max(state.ecs.cam_dist, Float32(1.0)) * Float32(0.0018)
                state.ecs.cam_target_x += (-dx * sx + dy * ux) * scale
                state.ecs.cam_target_y += (dy * uy) * scale
                state.ecs.cam_target_z += (-dx * sz + dy * uz) * scale
            state.layout_dirty = 1

    # Scroll dolly / 2D zoom inside viewport
    if in_vp and abs(state.ui_ctx.input.scroll_y) > 1e-4:
        var factor = Float32(1.0) - state.ui_ctx.input.scroll_y * Float32(0.12)
        if state.view_mode != VIEW_MODE_3D:
            state.ortho_zoom = min(max(state.ortho_zoom * factor, Float32(0.4)), Float32(30.0))
        else:
            state.ecs.cam_dist = min(max(state.ecs.cam_dist * factor, Float32(1.5)), Float32(45.0))
        state.ui_ctx.input.hover_consumed = True
        state.layout_dirty = 1

    # WASD + QE fly camera when RMB held (Godot/Unreal style)
    if (
        state.vp_drag_mode == VP_DRAG_ORBIT
        and state.keys_held_mask != 0
        and not state.ui_ctx.input.keyboard_consumed
    ):
        var fx: Float32 = 0.0; var fy: Float32 = 0.0; var fz: Float32 = 0.0
        var sx: Float32 = 0.0; var sz: Float32 = 0.0
        var ux: Float32 = 0.0; var uy: Float32 = 0.0; var uz: Float32 = 0.0
        _camera_basis(state.ecs.cam_yaw, state.ecs.cam_pitch, fx, fy, fz, sx, sz, ux, uy, uz)
        var dt = min(max(dt_seconds, Float32(0.004)), Float32(0.05))
        var spd = max(state.ecs.cam_dist * Float32(0.85), Float32(3.5)) * dt
        if (mods & UI_MOD_SHIFT) != 0:
            spd *= Float32(2.2)
        var fwd: Float32 = (Float32(1.0) if (state.keys_held_mask & FLY_KEY_W) != 0 else Float32(0.0)) - (Float32(1.0) if (state.keys_held_mask & FLY_KEY_S) != 0 else Float32(0.0))
        var strf: Float32 = (Float32(1.0) if (state.keys_held_mask & FLY_KEY_D) != 0 else Float32(0.0)) - (Float32(1.0) if (state.keys_held_mask & FLY_KEY_A) != 0 else Float32(0.0))
        var vert: Float32 = (Float32(1.0) if (state.keys_held_mask & FLY_KEY_E) != 0 else Float32(0.0)) - (Float32(1.0) if (state.keys_held_mask & FLY_KEY_Q) != 0 else Float32(0.0))
        if abs(fwd) > 0.0 or abs(strf) > 0.0 or abs(vert) > 0.0:
            state.ecs.cam_target_x += (fx * fwd + sx * strf) * spd
            state.ecs.cam_target_y += (fy * fwd + vert) * spd
            state.ecs.cam_target_z += (fz * fwd + sz * strf) * spd
            state.layout_dirty = 1


@always_inline
def _dist_point_to_seg(px: Float32, py: Float32, ax: Float32, ay: Float32, bx: Float32, by: Float32) -> Float32:
    var pax = px - ax
    var pay = py - ay
    var bax = bx - ax
    var bay = by - ay
    var denom = bax * bax + bay * bay
    if denom < Float32(1e-4):
        return sqrt(pax * pax + pay * pay)
    var t = min(max((pax * bax + pay * bay) / denom, Float32(0.0)), Float32(1.0))
    var dx = pax - bax * t
    var dy = pay - bay * t
    return sqrt(dx * dx + dy * dy)


def _read_entity_render_scale_yaw(
    ecs: EcsWorld, eid: UInt64,
    mut sx: Float32, mut sy: Float32, mut sz: Float32, mut yaw: Float32,
) -> Bool:
    if not ecs_is_alive(ecs, eid):
        return False
    var rec = ecs.entities()[unsafe_offset=Int(entity_index(eid))]
    var hdr = slab_header(rec.slab_ptr)[]
    if (hdr.comp_mask & COMP_RENDER) == 0 or not slab_has_col(hdr, COL_SCALE_X):
        return False
    var r = Int(rec.row_in_slab)
    sx = slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r]
    sy = slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r]
    sz = slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r]
    yaw = slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=r]
    return True


def _write_entity_render_scale_yaw(
    mut ecs: EcsWorld, eid: UInt64,
    sx: Float32, sy: Float32, sz: Float32, yaw: Float32,
):
    if not ecs_is_alive(ecs, eid):
        return
    var rec = ecs.entities()[unsafe_offset=Int(entity_index(eid))]
    var hdr = slab_header(rec.slab_ptr)[]
    if (hdr.comp_mask & COMP_RENDER) == 0 or not slab_has_col(hdr, COL_SCALE_X):
        return
    var r = Int(rec.row_in_slab)
    slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = max(sx, Float32(0.1))
    slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = max(sy, Float32(0.1))
    slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = max(sz, Float32(0.1))
    slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=r] = yaw
    slab_mark_row_epoch(rec.slab_ptr, r, ecs.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    ecs.waves_dirty = 1


def gizmo_interact_and_draw(
    mut state: EditorWorldState,
    mut frame: FrameState,
    vp: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Projects 3D X/Y/Z axis gizmo onto the viewport via ui_line_2d, handles hover/drag + Undo coalescing."""
    state.gizmo_hover_axis = GIZMO_AXIS_NONE
    if vp.is_empty():
        return

    state.ui_ctx.clip.push(vp)

    # 2D Orthographic coordinate grid & UI Canvas safe-frame guide
    if state.view_mode == VIEW_MODE_2D:
        var grid_col = rgba8_with_alpha(state.ui_ctx.theme.border, 96)
        for g in range(-8, 9):
            var gf = Float32(g)
            var gx0 = project_world_to_screen(state.last_cam, gf, -8.0, 0.0, vp.x, vp.y, vp.w, vp.h)
            var gx1 = project_world_to_screen(state.last_cam, gf, 8.0, 0.0, vp.x, vp.y, vp.w, vp.h)
            var gy0 = project_world_to_screen(state.last_cam, -8.0, gf, 0.0, vp.x, vp.y, vp.w, vp.h)
            var gy1 = project_world_to_screen(state.last_cam, 8.0, gf, 0.0, vp.x, vp.y, vp.w, vp.h)
            var cx_col = rgba8_with_alpha(state.ui_ctx.theme.axis_y, 180) if g == 0 else grid_col
            var cy_col = rgba8_with_alpha(state.ui_ctx.theme.axis_x, 180) if g == 0 else grid_col
            var lw = UInt8(2) if g == 0 else UInt8(1)
            ui_line_2d(state.ui_ctx, gx0.sx, gx0.sy, gx1.sx, gx1.sy, lw, cx_col)
            ui_line_2d(state.ui_ctx, gy0.sx, gy0.sy, gy1.sx, gy1.sy, lw, cy_col)
    elif state.view_mode == VIEW_MODE_UI:
        var pad_u = min(vp.w, vp.h) * Float32(0.08)
        var cw = min(vp.w - pad_u * 2.0, (vp.h - pad_u * 2.0) * Float32(16.0 / 9.0))
        var ch = cw * Float32(9.0 / 16.0)
        var cx = vp.x + (vp.w - cw) * 0.5
        var cy = vp.y + (vp.h - ch) * 0.5
        ui_panel(state.ui_ctx, UiRect(cx, cy, cw, ch), 0, rgba8_with_alpha(state.ui_ctx.theme.accent, 200), 2, 2)
        ui_label(state.ui_ctx, UiRect(cx + 6.0, cy + 4.0, state.ui_ctx.theme.scaled(160.0), state.ui_ctx.theme.scaled(18.0)), String("UI CANVAS 16:9 SAFE"), state.ui_ctx.theme.accent, state.ui_ctx.theme.font_sm)

    var eid = state.selected_entity_id
    var tel = ecs_get_telemetry(state.ecs, eid)

    if tel.alive != 0:
        var ox = tel.world_x
        var oy = tel.world_y
        var oz = tel.world_z
        var axis_len = max(state.ecs.cam_dist * Float32(0.18), Float32(0.45))

        var p_o = project_world_to_screen(state.last_cam, ox, oy, oz, vp.x, vp.y, vp.w, vp.h)
        var p_x = project_world_to_screen(state.last_cam, ox + axis_len, oy, oz, vp.x, vp.y, vp.w, vp.h)
        var p_y = project_world_to_screen(state.last_cam, ox, oy + axis_len, oz, vp.x, vp.y, vp.w, vp.h)
        var p_z = project_world_to_screen(state.last_cam, ox, oy, oz + axis_len, vp.x, vp.y, vp.w, vp.h)

        if p_o.visible:
            var mx = state.ui_ctx.input.mouse_x
            var my = state.ui_ctx.input.mouse_y
            var hit_thresh = state.ui_ctx.theme.scaled(11.0)
            var best_d = hit_thresh
            var best_axis = GIZMO_AXIS_NONE

            if vp.contains(mx, my) and not state.ui_ctx.input.hover_consumed and state.vp_drag_mode == VP_DRAG_NONE:
                if p_x.visible:
                    var dx = _dist_point_to_seg(mx, my, p_o.sx, p_o.sy, p_x.sx, p_x.sy)
                    if dx < best_d:
                        best_d = dx
                        best_axis = GIZMO_AXIS_X
                if p_y.visible:
                    var dy = _dist_point_to_seg(mx, my, p_o.sx, p_o.sy, p_y.sx, p_y.sy)
                    if dy < best_d:
                        best_d = dy
                        best_axis = GIZMO_AXIS_Y
                if p_z.visible:
                    var dz = _dist_point_to_seg(mx, my, p_o.sx, p_o.sy, p_z.sx, p_z.sy)
                    if dz < best_d:
                        best_axis = GIZMO_AXIS_Z

            state.gizmo_hover_axis = best_axis
            if best_axis != GIZMO_AXIS_NONE:
                state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
                if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
                    state.gizmo_drag_axis = best_axis
                    state.gizmo_drag_start_mx = mx
                    state.gizmo_drag_start_my = my
                    if state.gizmo_mode == GIZMO_MODE_MOVE:
                        state.gizmo_drag_start_x = tel.local_x
                        state.gizmo_drag_start_y = tel.local_y
                        state.gizmo_drag_start_z = tel.local_z
                    else:
                        var sx: Float32 = 1.0; var sy: Float32 = 1.0; var sz: Float32 = 1.0; var yaw: Float32 = 0.0
                        _ = _read_entity_render_scale_yaw(state.ecs, eid, sx, sy, sz, yaw)
                        state.gizmo_drag_start_x = sx
                        state.gizmo_drag_start_y = sy
                        state.gizmo_drag_start_z = sz
                        state.gizmo_drag_start_yaw = yaw
                    var tip = p_x if best_axis == GIZMO_AXIS_X else (p_y if best_axis == GIZMO_AXIS_Y else p_z)
                    state.gizmo_axis_sx = (tip.sx - p_o.sx) / axis_len
                    state.gizmo_axis_sy = (tip.sy - p_o.sy) / axis_len
                    state.ui_ctx.input.hover_consumed = True
                    state.layout_dirty = 1

            # Active axis-constrained drag
            if state.gizmo_drag_axis != GIZMO_AXIS_NONE:
                if state.ui_ctx.input.mouse_down(UI_BTN_LEFT):
                    state.ui_ctx.input.hover_consumed = True
                    state.ui_ctx.input.cursor_shape = UI_CURSOR_GRABBING
                    var mdx = mx - state.gizmo_drag_start_mx
                    var mdy = my - state.gizmo_drag_start_my
                    var ax_sx = state.gizmo_axis_sx
                    var ax_sy = state.gizmo_axis_sy
                    var len2 = max(ax_sx * ax_sx + ax_sy * ax_sy, Float32(16.0))
                    var delta_w = (mdx * ax_sx + mdy * ax_sy) / len2
                    if (state.ui_ctx.input.modifiers & UI_MOD_SHIFT) != 0:
                        delta_w *= Float32(0.25)

                    var mkey = ui_id_u64(eid, UInt64(0x6120 + state.gizmo_drag_axis + state.gizmo_mode * 8))
                    var gcmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
                    gcmd.entity_id = eid
                    gcmd.merge_key = mkey if (abs(mdx) > 1.0 or abs(mdy) > 1.0) else 0
                    if state.gizmo_mode == GIZMO_MODE_MOVE:
                        gcmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
                        gcmd.f0 = state.gizmo_drag_start_x + (delta_w if state.gizmo_drag_axis == GIZMO_AXIS_X else Float32(0.0))
                        gcmd.f1 = state.gizmo_drag_start_y + (delta_w if state.gizmo_drag_axis == GIZMO_AXIS_Y else Float32(0.0))
                        gcmd.f2 = state.gizmo_drag_start_z + (delta_w if state.gizmo_drag_axis == GIZMO_AXIS_Z else Float32(0.0))
                    elif state.gizmo_mode == GIZMO_MODE_SCALE:
                        gcmd.flags = CMD_FLAG_NON_UNIFORM_SCALE
                        gcmd.f0 = state.gizmo_drag_start_x + (delta_w * 0.5 if state.gizmo_drag_axis == GIZMO_AXIS_X else Float32(0.0))
                        gcmd.f1 = state.gizmo_drag_start_y + (delta_w * 0.5 if state.gizmo_drag_axis == GIZMO_AXIS_Y else Float32(0.0))
                        gcmd.f2 = state.gizmo_drag_start_z + (delta_w * 0.5 if state.gizmo_drag_axis == GIZMO_AXIS_Z else Float32(0.0))
                    else:
                        gcmd.flags = CMD_FLAG_HAS_YAW
                        gcmd.f4 = state.gizmo_drag_start_yaw + mdx * Float32(0.015)
                    _ = editor_dispatch_command(state, frame, gcmd, alloc_fn, free_fn)
                else:
                    if state.mode == EDITOR_MODE_EDIT:
                        undo_seal_coalesce(state.undo)
                    state.gizmo_drag_axis = GIZMO_AXIS_NONE
                    state.layout_dirty = 1

            # Draw 3D axis lines + tip badges via UI_KIND_LINE_SDF (DPI-scaled)
            var active_ax = state.gizmo_drag_axis if state.gizmo_drag_axis != GIZMO_AXIS_NONE else state.gizmo_hover_axis
            var s = state.ui_ctx.theme.dpi_scale
            var th_idle = UInt8(min(max(Int(Float32(2.5) * s + 0.5), 2), 12))
            var th_hot = UInt8(min(max(Int(Float32(4.2) * s + 0.5), 4), 16))
            var cl = state.ui_ctx.clip.current()
            var gold = state.ui_ctx.theme.sirius_gold

            for a in range(1, 4):
                var tip = p_x if a == 1 else (p_y if a == 2 else p_z)
                if not tip.visible:
                    continue
                var is_hot = active_ax == UInt32(a)
                var base_col = state.ui_ctx.theme.axis_x if a == 1 else (state.ui_ctx.theme.axis_y if a == 2 else state.ui_ctx.theme.axis_z)
                var col = gold if is_hot else base_col
                ui_line_2d(state.ui_ctx, p_o.sx, p_o.sy, tip.sx, tip.sy, th_hot if is_hot else th_idle, col)
                var r_tip = state.ui_ctx.theme.scaled(Float32(6.5) if is_hot else Float32(5.0))
                var tip_rad = UInt8(min(max(Int(r_tip), 4), 24))
                ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
                    tip.sx - r_tip, tip.sy - r_tip, tip.sx + r_tip, tip.sy + r_tip,
                    cl.x, cl.y, cl.x1(), cl.y1(), col, state.ui_ctx.theme.bg_chrome, tip_rad, 1,
                ))
                var lbl = String("X") if a == 1 else (String("Y") if a == 2 else String("Z"))
                var ls = state.ui_ctx.theme.scaled(16.0)
                ui_label(
                    state.ui_ctx,
                    UiRect(tip.sx + r_tip + state.ui_ctx.theme.pad_xs, tip.sy - ls * 0.5, ls, ls),
                    lbl, col, state.ui_ctx.theme.font_sm,
                )

            # Center pivot handle
            var rp = state.ui_ctx.theme.scaled(4.5)
            ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
                p_o.sx - rp, p_o.sy - rp, p_o.sx + rp, p_o.sy + rp,
                cl.x, cl.y, cl.x1(), cl.y1(),
                state.ui_ctx.theme.text_on_accent, state.ui_ctx.theme.accent, state.ui_ctx.theme.radius_sm, 1,
            ))

    # Viewport overlay HUD pill (view mode + transform mode + pick readout)
    var pad = state.ui_ctx.theme.pad_sm
    var hud_r = UiRect(vp.x + pad, vp.y + pad, state.ui_ctx.theme.scaled(268.0), state.ui_ctx.theme.scaled(24.0))
    ui_panel(
        state.ui_ctx, hud_r,
        state.ui_ctx.theme.bg_overlay,
        state.ui_ctx.theme.border, state.ui_ctx.theme.radius_sm, 1, state.ui_ctx.theme.shadow_px,
    )
    var hbuf = Array[UInt8, 64](fill=0)
    var hp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(hbuf.unsafe_ptr()))
    var hn = 0
    fmt_str(hp, hn, 64, "3D | " if state.view_mode == VIEW_MODE_3D else ("2D | " if state.view_mode == VIEW_MODE_2D else "UI | "))
    fmt_str(hp, hn, 64, "MOVE" if state.gizmo_mode == GIZMO_MODE_MOVE else ("ROT" if state.gizmo_mode == GIZMO_MODE_ROTATE else "SCALE"))
    fmt_str(hp, hn, 64, " | PICK #")
    var disp_id = state.hovered_entity_id if state.hovered_entity_id != INVALID_ENTITY else state.selected_entity_id
    fmt_u64(hp, hn, 64, UInt64(entity_index(disp_id)))
    fmt_str(hp, hn, 64, " | RMB Orbit" if state.view_mode == VIEW_MODE_3D else " | RMB Pan")
    var im_hp = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(hp))
    ui_label_bytes(state.ui_ctx, hud_r.inset_xy(pad, 0.0), im_hp, hn, state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)
    _ = hbuf.unsafe_ptr()

    if state.show_light_guide_lobes != 0:
        var gh = state.ui_ctx.theme.scaled(22.0)
        var gr = UiRect(vp.x + pad, vp.y1() - Float32(126.0) - gh - pad, state.ui_ctx.theme.scaled(148.0), gh)
        ui_panel(
            state.ui_ctx, gr,
            state.ui_ctx.theme.bg_overlay,
            state.ui_ctx.theme.border, state.ui_ctx.theme.radius_sm, 1, state.ui_ctx.theme.shadow_px,
        )
        ui_label(state.ui_ctx, gr.inset_xy(pad, 0.0), String("SIRIUS 4X4 GUIDE"), state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_sm, False, True)

    state.ui_ctx.clip.pop()
