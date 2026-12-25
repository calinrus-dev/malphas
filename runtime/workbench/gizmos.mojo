from std.math import atan2, sqrt
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.query import sincos_tile
from ecs.world import EcsWorld, EntityFrame, ecs_frame, ecs_get_telemetry
from math.vec import TileF32, Vec3f
from math.xform import Quat
from renderer.planner import CameraDataGPU, ScreenProj, project_world_to_screen
from scene.scene_state import CAM_DIST_MAX, scene_root, scene_state_get, scene_state_set
from ui.ui import (
    UI_BTN_LEFT,
    UI_BTN_MIDDLE,
    UI_BTN_RIGHT,
    UI_CURSOR_GRABBING,
    UI_CURSOR_POINTER,
    UI_MOD_ALT,
    UI_KEY_ESC,
    UI_MOD_SHIFT,
    UIPrimitive,
    UiRect,
    rgba8_with_alpha,
    ui_label,
    ui_line_2d,
    ui_panel,
    ui_push_prim,
)
from workbench.rotation import turns_alone
from workbench.spatial import draw_ground_grid, draw_spatial_controls, read_render_transform
from workbench.spatial_drag import finish_drag, preview_drag
from workbench.state import (
    EDITOR_MODE_EDIT,
    FLY_KEY_A,
    FLY_KEY_D,
    FLY_KEY_E,
    FLY_KEY_Q,
    FLY_KEY_S,
    FLY_KEY_W,
    GIZMO_AXIS_NONE,
    GIZMO_AXIS_UNIFORM,
    GIZMO_AXIS_X,
    GIZMO_AXIS_XY,
    GIZMO_AXIS_XZ,
    GIZMO_AXIS_Y,
    GIZMO_AXIS_YZ,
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
    ViewportDrag,
    EditorWorldState,
    editor_set_status,
    fmt_f32,
    fmt_str,
    ui_label_bytes,
)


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
    return make_entity_id(UInt32(idx), ecs.generation_of(idx))


def gizmo_focus_selected(mut state: EditorWorldState):
    """Centers orbit camera target on the selected entity ('F' shortcut / tree double-click)."""
    var tel = ecs_get_telemetry(state.ecs, state.selected_entity_id)
    if tel.alive == 0:
        return
    var st = scene_state_get(state.ecs)
    st.cam_target_x = tel.world_x
    st.cam_target_y = tel.world_y
    st.cam_target_z = tel.world_z
    st.cam_dist = min(max(st.cam_dist, Float32(2.6)), Float32(5.5))
    scene_state_set(state.ecs, st)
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
    draw_spatial_controls(state, vp)
    if state.gizmo_drag_axis != GIZMO_AXIS_NONE:
        return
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
            state.vp_drag_mode = ViewportDrag.pan
            state.vp_drag_last_x = mx
            state.vp_drag_last_y = my
            state.layout_dirty = 1
        elif state.ui_ctx.input.mouse_pressed(UI_BTN_RIGHT) or (
            state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and (mods & UI_MOD_ALT) != 0
        ):
            state.vp_drag_mode = ViewportDrag.pan if is_2d else ViewportDrag.orbit
            state.vp_drag_last_x = mx
            state.vp_drag_last_y = my
            state.layout_dirty = 1

    # End drag on button release
    var held = state.ui_ctx.input.mouse_down(UI_BTN_RIGHT) or state.ui_ctx.input.mouse_down(UI_BTN_LEFT)
    match state.vp_drag_mode:
        case ViewportDrag.none: pass
        case ViewportDrag.orbit:
            if not held:
                state.vp_drag_mode = ViewportDrag.none
        case ViewportDrag.pan:
            if not held and not state.ui_ctx.input.mouse_down(UI_BTN_MIDDLE):
                state.vp_drag_mode = ViewportDrag.none

    # Apply active orbit / pan mouse delta
    if state.vp_drag_mode != ViewportDrag.none:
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
            elif state.vp_drag_mode == ViewportDrag.orbit:
                var st = scene_state_get(state.ecs)
                st.cam_yaw -= dx * Float32(0.0075)
                st.cam_pitch = min(
                    max(st.cam_pitch + dy * Float32(0.006), Float32(-1.35)), Float32(1.569)
                )
                scene_state_set(state.ecs, st)
            else:
                var st = scene_state_get(state.ecs)
                var fx: Float32 = 0.0; var fy: Float32 = 0.0; var fz: Float32 = 0.0
                var sx: Float32 = 0.0; var sz: Float32 = 0.0
                var ux: Float32 = 0.0; var uy: Float32 = 0.0; var uz: Float32 = 0.0
                _camera_basis(st.cam_yaw, st.cam_pitch, fx, fy, fz, sx, sz, ux, uy, uz)
                var scale = max(st.cam_dist, Float32(1.0)) * Float32(0.0018)
                st.cam_target_x += (-dx * sx + dy * ux) * scale
                st.cam_target_y += (dy * uy) * scale
                st.cam_target_z += (-dx * sz + dy * uz) * scale
                scene_state_set(state.ecs, st)
            state.layout_dirty = 1

    # Scroll dolly / 2D zoom inside viewport
    if in_vp and abs(state.ui_ctx.input.scroll_y) > 1e-4:
        var factor = Float32(1.0) - state.ui_ctx.input.scroll_y * Float32(0.12)
        if state.view_mode != VIEW_MODE_3D:
            state.ortho_zoom = min(max(state.ortho_zoom * factor, Float32(0.4)), Float32(30.0))
        else:
            var st = scene_state_get(state.ecs)
            st.cam_dist = min(max(st.cam_dist * factor, Float32(1.5)), CAM_DIST_MAX)
            scene_state_set(state.ecs, st)
        state.ui_ctx.input.hover_consumed = True
        state.layout_dirty = 1

    # WASD + QE fly camera when RMB held (Godot/Unreal style)
    if (
        state.vp_drag_mode == ViewportDrag.orbit
        and state.keys_held_mask != 0
        and not state.ui_ctx.input.keyboard_consumed
    ):
        var st = scene_state_get(state.ecs)
        var fx: Float32 = 0.0; var fy: Float32 = 0.0; var fz: Float32 = 0.0
        var sx: Float32 = 0.0; var sz: Float32 = 0.0
        var ux: Float32 = 0.0; var uy: Float32 = 0.0; var uz: Float32 = 0.0
        _camera_basis(st.cam_yaw, st.cam_pitch, fx, fy, fz, sx, sz, ux, uy, uz)
        var dt = min(max(dt_seconds, Float32(0.004)), Float32(0.05))
        var spd = max(st.cam_dist * Float32(0.85), Float32(3.5)) * dt
        if (mods & UI_MOD_SHIFT) != 0:
            spd *= Float32(2.2)
        var fwd: Float32 = (Float32(1.0) if (state.keys_held_mask & FLY_KEY_W) != 0 else Float32(0.0)) - (Float32(1.0) if (state.keys_held_mask & FLY_KEY_S) != 0 else Float32(0.0))
        var strf: Float32 = (Float32(1.0) if (state.keys_held_mask & FLY_KEY_D) != 0 else Float32(0.0)) - (Float32(1.0) if (state.keys_held_mask & FLY_KEY_A) != 0 else Float32(0.0))
        var vert: Float32 = (Float32(1.0) if (state.keys_held_mask & FLY_KEY_E) != 0 else Float32(0.0)) - (Float32(1.0) if (state.keys_held_mask & FLY_KEY_Q) != 0 else Float32(0.0))
        if abs(fwd) > 0.0 or abs(strf) > 0.0 or abs(vert) > 0.0:
            st.cam_target_x += (fx * fwd + sx * strf) * spd
            st.cam_target_y += (fy * fwd + vert) * spd
            st.cam_target_z += (fz * fwd + sz * strf) * spd
            scene_state_set(state.ecs, st)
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


@always_inline
def _sincos_f32(ang: Float32, mut out_s: Float32, mut out_c: Float32):
    var sc = sincos_tile(TileF32(ang, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    out_s = sc[0][0]
    out_c = sc[1][0]


def _project(cam: CameraDataGPU, vp: UiRect, f: EntityFrame, x: Float32, y: Float32, z: Float32) -> ScreenProj:
    """A point given along the axes of `f`, on the screen."""
    var at = f.at + f.carry(Vec3f(x, y, z))
    return project_world_to_screen(cam, at.x, at.y, at.z, vp.x, vp.y, vp.w, vp.h)


struct _Circle[segs: Int]:
    """Sine and cosine at the ends of `segs` equal arcs, computed one tile at a time."""
    var sines: Array[Float32, Self.segs + 8]
    var cosines: Array[Float32, Self.segs + 8]

    def __init__(out self):
        comptime STEP: Float32 = 6.283185307179586 / Float32(Self.segs)
        self.sines = Array[Float32, Self.segs + 8](uninitialized=True)
        self.cosines = Array[Float32, Self.segs + 8](uninitialized=True)
        for base in range(0, Self.segs + 1, 8):
            var sc = sincos_tile((TileF32(0, 1, 2, 3, 4, 5, 6, 7) + Float32(base)) * STEP)
            self.sines.unsafe_ptr().unsafe_store(base, sc[0])
            self.cosines.unsafe_ptr().unsafe_store(base, sc[1])


@always_inline
def _ring_point(
    cam: CameraDataGPU, vp: UiRect, f: EntityFrame, axis: UInt32, rad: Float32, sa: Float32, ca: Float32
) -> ScreenProj:
    """A point of the ring that turns about one axis of `f`."""
    if axis == GIZMO_AXIS_X: return _project(cam, vp, f, 0, rad * ca, rad * sa)
    if axis == GIZMO_AXIS_Y: return _project(cam, vp, f, rad * ca, 0, rad * sa)
    return _project(cam, vp, f, rad * ca, rad * sa, 0)


@no_inline
def _dist_to_rotate_ring(
    cam: CameraDataGPU, vp: UiRect, f: EntityFrame, axis: UInt32, rad: Float32, mx: Float32, my: Float32
) -> Float32:
    comptime SEGS: Int = 28
    var circle = _Circle[SEGS]()
    var best: Float32 = 1e9
    var prev = _ring_point(cam, vp, f, axis, rad, 0, 1)
    for i in range(1, SEGS + 1):
        var cur = _ring_point(cam, vp, f, axis, rad, circle.sines[i], circle.cosines[i])
        if prev.visible and cur.visible:
            best = min(best, _dist_point_to_seg(mx, my, prev.sx, prev.sy, cur.sx, cur.sy))
        prev = cur
    return best


def _draw_arrow_tip(
    mut state: EditorWorldState,
    ox: Float32, oy: Float32, tx: Float32, ty: Float32,
    head_len: Float32, head_w: Float32, thickness: UInt8, col: UInt32,
):
    var dx = tx - ox
    var dy = ty - oy
    var l = sqrt(dx * dx + dy * dy)
    if l < Float32(4.0):
        return
    var ux = dx / l; var uy = dy / l
    var px = -uy; var py = ux
    var bx = tx - ux * head_len; var by = ty - uy * head_len
    ui_line_2d(state.ui_ctx, tx, ty, bx + px * head_w, by + py * head_w, thickness, col)
    ui_line_2d(state.ui_ctx, tx, ty, bx - px * head_w, by - py * head_w, thickness, col)
    ui_line_2d(state.ui_ctx, bx + px * head_w, by + py * head_w, bx - px * head_w, by - py * head_w, max(UInt8(1), thickness - 1), col)


def _draw_plane_handle(
    mut state: EditorWorldState,
    p0: ScreenProj, p1: ScreenProj, p2: ScreenProj, p3: ScreenProj,
    col: UInt32, hot: Bool,
):
    if not (p0.visible and p1.visible and p2.visible and p3.visible):
        return
    var alpha = UInt8(230) if hot else UInt8(140)
    var line_col = rgba8_with_alpha(col, alpha)
    var lw = UInt8(3) if hot else UInt8(2)
    ui_line_2d(state.ui_ctx, p0.sx, p0.sy, p1.sx, p1.sy, lw, line_col)
    ui_line_2d(state.ui_ctx, p1.sx, p1.sy, p2.sx, p2.sy, lw, line_col)
    ui_line_2d(state.ui_ctx, p2.sx, p2.sy, p3.sx, p3.sy, lw, line_col)
    ui_line_2d(state.ui_ctx, p3.sx, p3.sy, p0.sx, p0.sy, lw, line_col)
    # Center translucent fill square for crisp plane readability
    var cx = (p0.sx + p1.sx + p2.sx + p3.sx) * Float32(0.25)
    var cy = (p0.sy + p1.sy + p2.sy + p3.sy) * Float32(0.25)
    var hr = state.ui_ctx.theme.scaled(Float32(5.5) if hot else Float32(4.0))
    var cl = state.ui_ctx.clip.current()
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
        cx - hr, cy - hr, cx + hr, cy + hr, cl.x, cl.y, cl.x1(), cl.y1(),
        rgba8_with_alpha(col, UInt8(120) if hot else UInt8(64)), 0, UInt8(1), 0,
    ))


def _draw_rotate_gizmo(
    mut state: EditorWorldState, vp: UiRect, f: EntityFrame, p_o: ScreenProj, axis_len: Float32, active_ax: UInt32,
):
    comptime SEGS: Int = 64
    var circle = _Circle[SEGS]()
    var ticks = _Circle[8]()
    var rad = axis_len * Float32(0.92)
    var s = state.ui_ctx.theme.dpi_scale
    var th_front = UInt8(min(max(Int(Float32(2.6) * s + 0.5), 2), 10))
    var th_hot = UInt8(min(max(Int(Float32(4.4) * s + 0.5), 4), 14))
    var th_back = UInt8(min(max(Int(Float32(1.4) * s + 0.5), 1), 6))
    var gold = state.ui_ctx.theme.sirius_gold

    # Subtle outer trackball silhouette circle around pivot in screen space
    var p_ref = project_world_to_screen(state.last_cam, f.at.x + rad, f.at.y, f.at.z, vp.x, vp.y, vp.w, vp.h)
    var screen_r = max(sqrt((p_ref.sx - p_o.sx) * (p_ref.sx - p_o.sx) + (p_ref.sy - p_o.sy) * (p_ref.sy - p_o.sy)), state.ui_ctx.theme.scaled(42.0)) * Float32(1.14)
    var rim_col = rgba8_with_alpha(state.ui_ctx.theme.border, 110)
    var rim_px = p_o.sx + screen_r; var rim_py = p_o.sy
    for i in range(1, SEGS + 1):
        var rx = p_o.sx + circle.cosines[i] * screen_r
        var ry = p_o.sy + circle.sines[i] * screen_r
        ui_line_2d(state.ui_ctx, rim_px, rim_py, rx, ry, UInt8(1), rim_col)
        rim_px = rx; rim_py = ry

    for axis in range(1, 4):
        var ax = UInt32(axis)
        var is_hot = active_ax == ax
        var th = state.ui_ctx.theme
        var base_col = th.axis_x if ax == GIZMO_AXIS_X else (th.axis_y if ax == GIZMO_AXIS_Y else th.axis_z)
        var front_col = gold if is_hot else rgba8_with_alpha(base_col, 242)
        var back_col = rgba8_with_alpha(gold if is_hot else base_col, 88)
        var prev = _ring_point(state.last_cam, vp, f, ax, rad, 0, 1)
        for i in range(1, SEGS + 1):
            var cur = _ring_point(state.last_cam, vp, f, ax, rad, circle.sines[i], circle.cosines[i])
            if prev.visible and cur.visible:
                var mid_z = (prev.ndc_z + cur.ndc_z) * Float32(0.5)
                var is_front = mid_z <= p_o.ndc_z + Float32(0.0015)
                var lw = (th_hot if is_hot else th_front) if is_front else th_back
                ui_line_2d(state.ui_ctx, prev.sx, prev.sy, cur.sx, cur.sy, lw, front_col if is_front else back_col)
            prev = cur
        # Tick marks every 45 degrees.
        for tk in range(8):
            var pi = _ring_point(state.last_cam, vp, f, ax, rad * Float32(0.90), ticks.sines[tk], ticks.cosines[tk])
            var po = _ring_point(state.last_cam, vp, f, ax, rad * Float32(1.06), ticks.sines[tk], ticks.cosines[tk])
            if pi.visible and po.visible and pi.ndc_z <= p_o.ndc_z + Float32(0.002):
                ui_line_2d(state.ui_ctx, pi.sx, pi.sy, po.sx, po.sy, UInt8(2), front_col)
        var sa: Float32 = 0.0
        var ca: Float32 = 1.0
        _sincos_f32(0.55, sa, ca)
        var pb_lbl = _ring_point(state.last_cam, vp, f, ax, rad * Float32(1.06), sa, ca)
        if pb_lbl.visible:
            var lbl = String("X") if ax == GIZMO_AXIS_X else (String("Y") if ax == GIZMO_AXIS_Y else String("Z"))
            var ls = state.ui_ctx.theme.scaled(16.0)
            var cl = state.ui_ctx.clip.current()
            var br = state.ui_ctx.theme.scaled(8.5)
            ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
                pb_lbl.sx - br, pb_lbl.sy - br, pb_lbl.sx + br, pb_lbl.sy + br,
                cl.x, cl.y, cl.x1(), cl.y1(), state.ui_ctx.theme.bg_overlay, front_col, UInt8(min(Int(br), 16)), 1,
            ))
            ui_label(state.ui_ctx, UiRect(pb_lbl.sx - ls * 0.5, pb_lbl.sy - ls * 0.5, ls, ls), lbl, front_col, state.ui_ctx.theme.font_sm, False, True)


def gizmo_interact_and_draw(
    mut state: EditorWorldState,
    mut frame: FrameState,
    vp: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Preview a transform and commit one command when the pointer is released."""
    state.gizmo_hover_axis = GIZMO_AXIS_NONE
    if state.gizmo_drag_axis != GIZMO_AXIS_NONE:
        var cancel = (
            state.ui_ctx.input.key_pressed(UI_KEY_ESC) or state.mode != EDITOR_MODE_EDIT
            or state.gizmo_drag_entity != state.selected_entity_id
            or state.gizmo_drag_mode != state.gizmo_mode or vp.is_empty()
        )
        if cancel or not state.ui_ctx.input.mouse_down(UI_BTN_LEFT):
            finish_drag(state, frame, cancel, alloc_fn, free_fn)
    if vp.is_empty() or state.mode != EDITOR_MODE_EDIT:
        return

    state.ui_ctx.clip.push(vp)
    if state.view_mode == VIEW_MODE_3D:
        draw_ground_grid(state, vp)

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

    var sx: Float32 = 1
    var sy: Float32 = 1
    var sz: Float32 = 1
    var yaw: Float32 = 0
    var renderable = tel.alive != 0 and read_render_transform(state, eid, sx, sy, sz, yaw)
    # The whole scene hangs from its root, which can move but not turn.
    var turnable = state.gizmo_mode == GIZMO_MODE_ROTATE and eid != scene_root(state.ecs)
    if tel.alive != 0 and (state.gizmo_mode == GIZMO_MODE_MOVE or turnable or (renderable and state.gizmo_mode == GIZMO_MODE_SCALE)):
        var stands = ecs_frame(state.ecs, eid)
        var axes = EntityFrame.turned(Vec3f(tel.world_x, tel.world_y, tel.world_z), Quat.identity())
        if state.view_mode == VIEW_MODE_3D and (state.gizmo_local or state.gizmo_mode == GIZMO_MODE_SCALE):
            # A drag keeps the axes that it began with.
            var dragging = state.gizmo_drag_axis != GIZMO_AXIS_NONE and state.gizmo_mode == GIZMO_MODE_ROTATE
            axes = EntityFrame.turned(axes.at, state.gizmo_drag_from.turn if dragging else stands.turn)
        var axis_len = max(scene_state_get(state.ecs).cam_dist * Float32(0.18), Float32(0.45))

        var p_o = _project(state.last_cam, vp, axes, 0, 0, 0)
        var p_x = _project(state.last_cam, vp, axes, axis_len, 0, 0)
        var p_y = _project(state.last_cam, vp, axes, 0, axis_len, 0)
        var p_z = _project(state.last_cam, vp, axes, 0, 0, axis_len)

        # Dual-axis plane quad corners for Move mode (0.24..0.46 of axis_len)
        var pa = axis_len * Float32(0.24)
        var pb = axis_len * Float32(0.46)
        var p_xy0 = _project(state.last_cam, vp, axes, pa, pa, 0)
        var p_xy1 = _project(state.last_cam, vp, axes, pb, pa, 0)
        var p_xy2 = _project(state.last_cam, vp, axes, pb, pb, 0)
        var p_xy3 = _project(state.last_cam, vp, axes, pa, pb, 0)
        var p_xz0 = _project(state.last_cam, vp, axes, pa, 0, pa)
        var p_xz1 = _project(state.last_cam, vp, axes, pb, 0, pa)
        var p_xz2 = _project(state.last_cam, vp, axes, pb, 0, pb)
        var p_xz3 = _project(state.last_cam, vp, axes, pa, 0, pb)
        var p_yz0 = _project(state.last_cam, vp, axes, 0, pa, pa)
        var p_yz1 = _project(state.last_cam, vp, axes, 0, pb, pa)
        var p_yz2 = _project(state.last_cam, vp, axes, 0, pb, pb)
        var p_yz3 = _project(state.last_cam, vp, axes, 0, pa, pb)

        if p_o.visible:
            var mx = state.ui_ctx.input.mouse_x
            var my = state.ui_ctx.input.mouse_y
            var hit_thresh = state.ui_ctx.theme.scaled(12.0)
            var best_d = hit_thresh
            var best_axis = GIZMO_AXIS_NONE

            if vp.contains(mx, my) and not state.ui_ctx.input.hover_consumed and state.vp_drag_mode == ViewportDrag.none:
                if state.gizmo_mode == GIZMO_MODE_ROTATE:
                    # Two rings cross at each axis. The upright one wins there.
                    for k in range(3):
                        var axis = GIZMO_AXIS_Y if k == 0 else (GIZMO_AXIS_X if k == 1 else GIZMO_AXIS_Z)
                        var dr = _dist_to_rotate_ring(state.last_cam, vp, axes, axis, axis_len * Float32(0.92), mx, my)
                        if dr < best_d - Float32(0 if best_axis == GIZMO_AXIS_NONE else 1):
                            best_d = dr
                            best_axis = axis
                else:
                    # Scale center uniform-scale cube handle gets priority near pivot
                    if state.gizmo_mode == GIZMO_MODE_SCALE:
                        var dc = sqrt((mx - p_o.sx) * (mx - p_o.sx) + (my - p_o.sy) * (my - p_o.sy))
                        if dc < state.ui_ctx.theme.scaled(11.0):
                            best_d = dc
                            best_axis = GIZMO_AXIS_UNIFORM
                    if best_axis == GIZMO_AXIS_NONE:
                        if p_x.visible:
                            var dx = _dist_point_to_seg(mx, my, p_o.sx, p_o.sy, p_x.sx, p_x.sy)
                            if dx < best_d:
                                best_d = dx; best_axis = GIZMO_AXIS_X
                        if p_y.visible:
                            var dy = _dist_point_to_seg(mx, my, p_o.sx, p_o.sy, p_y.sx, p_y.sy)
                            if dy < best_d:
                                best_d = dy; best_axis = GIZMO_AXIS_Y
                        if p_z.visible:
                            var dz = _dist_point_to_seg(mx, my, p_o.sx, p_o.sy, p_z.sx, p_z.sy)
                            if dz < best_d:
                                best_d = dz; best_axis = GIZMO_AXIS_Z
                    if state.gizmo_mode == GIZMO_MODE_MOVE and best_axis == GIZMO_AXIS_NONE:
                        var pr = state.ui_ctx.theme.scaled(13.0)
                        var cxy_x = (p_xy0.sx + p_xy2.sx) * Float32(0.5); var cxy_y = (p_xy0.sy + p_xy2.sy) * Float32(0.5)
                        var cxz_x = (p_xz0.sx + p_xz2.sx) * Float32(0.5); var cxz_y = (p_xz0.sy + p_xz2.sy) * Float32(0.5)
                        var cyz_x = (p_yz0.sx + p_yz2.sx) * Float32(0.5); var cyz_y = (p_yz0.sy + p_yz2.sy) * Float32(0.5)
                        var dxy = sqrt((mx - cxy_x) * (mx - cxy_x) + (my - cxy_y) * (my - cxy_y))
                        var dxz = sqrt((mx - cxz_x) * (mx - cxz_x) + (my - cxz_y) * (my - cxz_y))
                        var dyz = sqrt((mx - cyz_x) * (mx - cyz_x) + (my - cyz_y) * (my - cyz_y))
                        if dxy < pr:
                            pr = dxy; best_axis = GIZMO_AXIS_XY
                        if dxz < pr:
                            pr = dxz; best_axis = GIZMO_AXIS_XZ
                        if dyz < pr:
                            best_axis = GIZMO_AXIS_YZ

            state.gizmo_hover_axis = best_axis
            if best_axis != GIZMO_AXIS_NONE:
                state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
                if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
                    state.cam_anim_active = 0
                    state.gizmo_drag_entity = eid
                    state.gizmo_drag_mode = state.gizmo_mode
                    state.gizmo_drag_axis = best_axis
                    state.gizmo_drag_start_mx = mx
                    state.gizmo_drag_start_my = my
                    state.gizmo_drag_angle = atan2(my - p_o.sy, mx - p_o.sx)
                    state.gizmo_drag_turn = 0
                    state.gizmo_drag_from = stands
                    if state.gizmo_mode == GIZMO_MODE_MOVE:
                        state.gizmo_drag_start_x = tel.local_x
                        state.gizmo_drag_start_y = tel.local_y
                        state.gizmo_drag_start_z = tel.local_z
                    else:
                        state.gizmo_drag_start_x = sx
                        state.gizmo_drag_start_y = sy
                        state.gizmo_drag_start_z = sz
                        state.gizmo_drag_start_yaw = yaw if turns_alone(state.ecs, eid) else stands.turn.angles().y
                    if best_axis == GIZMO_AXIS_XY:
                        state.gizmo_axis_sx = (p_x.sx - p_o.sx) / axis_len; state.gizmo_axis_sy = (p_x.sy - p_o.sy) / axis_len
                        state.gizmo_axis2_sx = (p_y.sx - p_o.sx) / axis_len; state.gizmo_axis2_sy = (p_y.sy - p_o.sy) / axis_len
                    elif best_axis == GIZMO_AXIS_XZ:
                        state.gizmo_axis_sx = (p_x.sx - p_o.sx) / axis_len; state.gizmo_axis_sy = (p_x.sy - p_o.sy) / axis_len
                        state.gizmo_axis2_sx = (p_z.sx - p_o.sx) / axis_len; state.gizmo_axis2_sy = (p_z.sy - p_o.sy) / axis_len
                    elif best_axis == GIZMO_AXIS_YZ:
                        state.gizmo_axis_sx = (p_y.sx - p_o.sx) / axis_len; state.gizmo_axis_sy = (p_y.sy - p_o.sy) / axis_len
                        state.gizmo_axis2_sx = (p_z.sx - p_o.sx) / axis_len; state.gizmo_axis2_sy = (p_z.sy - p_o.sy) / axis_len
                    else:
                        var tip = p_x if best_axis == GIZMO_AXIS_X else (p_y if best_axis == GIZMO_AXIS_Y else p_z)
                        state.gizmo_axis_sx = (tip.sx - p_o.sx) / axis_len
                        state.gizmo_axis_sy = (tip.sy - p_o.sy) / axis_len
                    state.ui_ctx.input.hover_consumed = True
                    state.layout_dirty = 1

            var drag_readout_active = state.gizmo_drag_axis != GIZMO_AXIS_NONE
            var drag_val: Float32 = 0
            if drag_readout_active:
                state.ui_ctx.input.hover_consumed = True
                state.ui_ctx.input.cursor_shape = UI_CURSOR_GRABBING
                drag_val = preview_drag(state, p_o, axes)

            # Draw mode-distinct 3D Gizmo: Move (arrows + planes) | Rotate (rings) | Scale (stems + cubes)
            var active_ax = state.gizmo_drag_axis if state.gizmo_drag_axis != GIZMO_AXIS_NONE else state.gizmo_hover_axis
            var s = state.ui_ctx.theme.dpi_scale
            var th_idle = UInt8(min(max(Int(Float32(2.6) * s + 0.5), 2), 12))
            var th_hot = UInt8(min(max(Int(Float32(4.4) * s + 0.5), 4), 16))
            var cl = state.ui_ctx.clip.current()
            var gold = state.ui_ctx.theme.sirius_gold

            if state.gizmo_mode == GIZMO_MODE_ROTATE:
                _draw_rotate_gizmo(state, vp, axes, p_o, axis_len, active_ax)
            else:
                if state.gizmo_mode == GIZMO_MODE_MOVE:
                    _draw_plane_handle(state, p_xy0, p_xy1, p_xy2, p_xy3, gold if active_ax == GIZMO_AXIS_XY else state.ui_ctx.theme.axis_z, active_ax == GIZMO_AXIS_XY)
                    _draw_plane_handle(state, p_xz0, p_xz1, p_xz2, p_xz3, gold if active_ax == GIZMO_AXIS_XZ else state.ui_ctx.theme.axis_y, active_ax == GIZMO_AXIS_XZ)
                    _draw_plane_handle(state, p_yz0, p_yz1, p_yz2, p_yz3, gold if active_ax == GIZMO_AXIS_YZ else state.ui_ctx.theme.axis_x, active_ax == GIZMO_AXIS_YZ)

                for a in range(1, 4):
                    var tip = p_x if a == 1 else (p_y if a == 2 else p_z)
                    if not tip.visible:
                        continue
                    var is_hot = active_ax == UInt32(a)
                    var base_col = state.ui_ctx.theme.axis_x if a == 1 else (state.ui_ctx.theme.axis_y if a == 2 else state.ui_ctx.theme.axis_z)
                    var col = gold if is_hot else base_col
                    ui_line_2d(state.ui_ctx, p_o.sx, p_o.sy, tip.sx, tip.sy, th_hot if is_hot else th_idle, col)
                    if state.gizmo_mode == GIZMO_MODE_MOVE:
                        var h_len = state.ui_ctx.theme.scaled(Float32(13.0) if is_hot else Float32(10.5))
                        var h_w = state.ui_ctx.theme.scaled(Float32(5.2) if is_hot else Float32(4.2))
                        _draw_arrow_tip(state, p_o.sx, p_o.sy, tip.sx, tip.sy, h_len, h_w, th_hot if is_hot else th_idle, col)
                    else:
                        # Crisp sharp-cornered cube handle at Scale axis tip
                        var hr = state.ui_ctx.theme.scaled(Float32(7.5) if is_hot else Float32(6.0))
                        ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
                            tip.sx - hr, tip.sy - hr, tip.sx + hr, tip.sy + hr,
                            cl.x, cl.y, cl.x1(), cl.y1(), col, state.ui_ctx.theme.bg_chrome, UInt8(1), 2,
                        ))
                    var lbl = String("X") if a == 1 else (String("Y") if a == 2 else String("Z"))
                    var ls = state.ui_ctx.theme.scaled(16.0)
                    var off = state.ui_ctx.theme.scaled(9.0)
                    ui_label(
                        state.ui_ctx,
                        UiRect(tip.sx + off, tip.sy - ls * 0.5, ls, ls),
                        lbl, col, state.ui_ctx.theme.font_sm,
                    )

            # Center pivot handle (Scale mode renders larger interactive Uniform-Scale Cube)
            var is_uni_hot = state.gizmo_mode == GIZMO_MODE_SCALE and active_ax == GIZMO_AXIS_UNIFORM
            var rp = state.ui_ctx.theme.scaled(Float32(7.5) if is_uni_hot else (Float32(6.5) if state.gizmo_mode == GIZMO_MODE_SCALE else Float32(4.5)))
            var pivot_bg = gold if is_uni_hot else state.ui_ctx.theme.text_on_accent
            var pivot_rad = UInt8(1) if state.gizmo_mode == GIZMO_MODE_SCALE else state.ui_ctx.theme.radius_sm
            ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
                p_o.sx - rp, p_o.sy - rp, p_o.sx + rp, p_o.sy + rp,
                cl.x, cl.y, cl.x1(), cl.y1(),
                pivot_bg, state.ui_ctx.theme.accent, pivot_rad, UInt8(2) if state.gizmo_mode == GIZMO_MODE_SCALE else UInt8(1),
            ))

            # Floating live transform readout pill while actively dragging gizmo
            if drag_readout_active:
                var rb = Array[UInt8, 32](fill=0)
                var rptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(rb.unsafe_ptr()))
                var rn = 0
                if state.gizmo_mode == GIZMO_MODE_MOVE:
                    fmt_str(rptr, rn, 32, "MOVE "); fmt_f32(rptr, rn, 32, drag_val, 2); fmt_str(rptr, rn, 32, " u")
                elif state.gizmo_mode == GIZMO_MODE_ROTATE:
                    if active_ax == GIZMO_AXIS_X: fmt_str(rptr, rn, 32, "TURN X ")
                    elif active_ax == GIZMO_AXIS_Y: fmt_str(rptr, rn, 32, "TURN Y ")
                    else: fmt_str(rptr, rn, 32, "TURN Z ")
                    fmt_f32(rptr, rn, 32, drag_val, 1); fmt_str(rptr, rn, 32, " deg")
                else:
                    fmt_str(rptr, rn, 32, "SCALE "); fmt_f32(rptr, rn, 32, drag_val, 2); fmt_str(rptr, rn, 32, "x")
                var pill = UiRect(
                    mx + state.ui_ctx.theme.scaled(14.0), my - state.ui_ctx.theme.scaled(26.0),
                    min(vp.w, state.ui_ctx.theme.scaled(142.0)), state.ui_ctx.theme.scaled(22.0),
                )
                pill.x = min(max(pill.x, vp.x), vp.x1() - pill.w)
                pill.y = min(max(pill.y, vp.y), vp.y1() - pill.h)
                ui_panel(state.ui_ctx, pill, state.ui_ctx.theme.bg_overlay, gold, state.ui_ctx.theme.radius_sm, 1, state.ui_ctx.theme.shadow_px)
                ui_label_bytes(state.ui_ctx, pill, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(rptr)), rn, state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_sm, False, True)
                _ = rb.unsafe_ptr()

    var pad = state.ui_ctx.theme.pad_sm
    if state.document.lobes != 0:
        var gh = state.ui_ctx.theme.scaled(22.0)
        var gr = UiRect(vp.x + pad, vp.y1() - Float32(126.0) - gh - pad, state.ui_ctx.theme.scaled(148.0), gh)
        ui_panel(
            state.ui_ctx, gr,
            state.ui_ctx.theme.bg_overlay,
            state.ui_ctx.theme.border, state.ui_ctx.theme.radius_sm, 1, state.ui_ctx.theme.shadow_px,
        )
        ui_label(state.ui_ctx, gr.inset_xy(pad, 0.0), String("SIRIUS 4X4 GUIDE"), state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_sm, False, True)

    state.ui_ctx.clip.pop()
