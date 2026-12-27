"""Viewport ground plane, camera orientation and transform constraints."""

from std.math import sqrt
from ecs import Entity
from ecs.archetype import make_entity_id
from ecs.query import sincos_tile
from ecs.world import ecs_frame, ecs_get_telemetry
from ecs.world_hierarchy import _is_ancestor_of
from scene.scene_state import CAM_DIST_MAX, scene_set_camera, scene_state_get, scene_state_set
from workbench.play_session import build_mscene_camera
from workbench.inspector import inspector_read_field_f32
from workbench.mesh_sources import object_mesh
from math.vec import TileF32
from ui.ui import (
    UI_BTN_LEFT, UI_CURSOR_POINTER, UI_MOD_CTRL, UiRect, rgba8_with_alpha,
    ui_button, ui_hit_test, ui_id, ui_label, ui_line_2d, ui_overlay_begin, ui_overlay_end, ui_panel, ui_toggle_pill, ui_tooltip,
)
from workbench.state import (
    EDITOR_MODE_EDIT, GIZMO_AXIS_NONE, GIZMO_MODE_MOVE, GIZMO_MODE_ROTATE,
    GIZMO_MODE_SCALE, VIEW_MODE_3D, EditorWorldState, ViewportDrag,
)


@always_inline
def snap_value(value: Float32, step: Float32) -> Float32:
    if step <= 0.0 or abs(value / step) >= 16777216.0:
        return value
    var ticks = Int(value / step + (Float32(0.5) if value >= 0.0 else Float32(-0.5)))
    return Float32(ticks) * step


def gizmo_step(state: EditorWorldState) -> Float32:
    if not state.snap_enabled and (state.ui_ctx.input.modifiers & UI_MOD_CTRL) == 0:
        return 0
    var level = state.snap_level
    if state.gizmo_mode == GIZMO_MODE_ROTATE:
        var degrees = Float32(5.0) if level == 0 else (Float32(15.0) if level == 1 else Float32(45.0))
        return degrees * Float32(0.01745329252)
    if state.gizmo_mode == GIZMO_MODE_SCALE:
        return Float32(0.05 if level == 0 else (0.1 if level == 1 else 0.25))
    return Float32(0.1 if level == 0 else (0.5 if level == 1 else 1.0))


def _step_label(mode: UInt32, level: UInt32) -> String:
    if mode == GIZMO_MODE_ROTATE:
        return String("5 deg") if level == 0 else (String("15 deg") if level == 1 else String("45 deg"))
    if mode == GIZMO_MODE_SCALE:
        return String("0.05x") if level == 0 else (String("0.1x") if level == 1 else String("0.25x"))
    return String("0.1 u") if level == 0 else (String("0.5 u") if level == 1 else String("1 u"))


# Built-in Render field descriptors in ecs/world_core.
comptime RENDER: Int = 3
comptime YAW: Int = 3


def read_render_transform(
    state: EditorWorldState, eid: UInt64,
    mut x: Float32, mut y: Float32, mut z: Float32, mut yaw: Float32,
) -> Bool:
    return (
        inspector_read_field_f32(state.ecs, eid, RENDER, 0, x)
        and inspector_read_field_f32(state.ecs, eid, RENDER, 1, y)
        and inspector_read_field_f32(state.ecs, eid, RENDER, 2, z)
        and inspector_read_field_f32(state.ecs, eid, RENDER, YAW, yaw)
    )


def _frame_group(mut state: EditorWorldState, vp: UiRect):
    """Fit the selected subtree independently of the visible or filtered rows."""
    var root = state.selected_entity_id
    if not state.ecs.is_alive(Entity.from_raw(root)):
        return
    var x0: Float32 = 1e30
    var y0 = x0
    var z0 = x0
    var x1 = -x0
    var y1 = -x0
    var z1 = -x0
    ref raw = state.ecs.raw()
    for i in range(1, Int(raw.next_entity_index)):
        var rec = raw.entities()[unsafe_offset=i]
        if not rec.is_alive():
            continue
        var eid = make_entity_id(UInt32(i), raw.generation_of(i))
        if not _is_ancestor_of(raw, root, eid):
            continue
        var t = ecs_get_telemetry(raw, eid)
        var ex: Float32 = 0
        var ey: Float32 = 0
        var ez: Float32 = 0
        if object_mesh(state.ecs, eid) >= 0:
            var f = ecs_frame(raw, eid)
            ex = (abs(f.x.x) + abs(f.y.x) + abs(f.z.x)) * Float32(0.5)
            ey = (abs(f.x.y) + abs(f.y.y) + abs(f.z.y)) * Float32(0.5)
            ez = (abs(f.x.z) + abs(f.y.z) + abs(f.z.z)) * Float32(0.5)
        x0 = min(x0, t.world_x - ex)
        x1 = max(x1, t.world_x + ex)
        y0 = min(y0, t.world_y - ey)
        y1 = max(y1, t.world_y + ey)
        z0 = min(z0, t.world_z - ez)
        z1 = max(z1, t.world_z + ez)
    # A sphere around the rotated boxes fits at any camera orientation.
    var dx = x1 - x0
    var dy = y1 - y0
    var dz = z1 - z0
    var radius = Float32(0.5) * sqrt(dx * dx + dy * dy + dz * dz)
    var tangent = Float32(0.41421356) * min(vp.w / vp.h, Float32(1))
    var dist = radius * Float32(1.08) * sqrt(1 + tangent * tangent) / tangent
    var st = scene_state_get(state.ecs.raw())
    st.cam_target_x = (x0 + x1) * Float32(0.5)
    st.cam_target_y = (y0 + y1) * Float32(0.5)
    st.cam_target_z = (z0 + z1) * Float32(0.5)
    st.cam_dist = min(max(dist, Float32(1.5)), CAM_DIST_MAX)
    scene_state_set(state.ecs.raw_mut(), st)
    state.cam_anim_active = 0
    state.layout_dirty = 1


def draw_spatial_controls(mut state: EditorWorldState, vp: UiRect):
    """Claim pointer input before camera navigation or scene picking."""
    var th = state.ui_ctx.theme
    if state.mode != EDITOR_MODE_EDIT or state.view_mode != VIEW_MODE_3D or vp.h < th.scaled(150.0):
        return
    var gap = th.pad_xs
    var bar_w = min(vp.w, th.scaled(220.0))
    if vp.w < th.scaled(219.0):
        return
    # Keep the grid behind the controls while preserving earlier popups.
    var overlay = state.ui_ctx.overlay_count == 0 and not state.ui_ctx.input.hover_consumed
    if overlay:
        ui_overlay_begin(state.ui_ctx)
    else:
        state.ui_ctx.clip.push(vp)
    var y = vp.y1() - th.scaled(32.0) if vp.w >= th.scaled(440.0) else vp.y + th.pad_sm
    var r = UiRect(vp.x1() - bar_w, y, th.scaled(44.0), th.scaled(24.0))
    if ui_toggle_pill(state.ui_ctx, ui_id("vp_grid"), r, String("Grid"), state.grid_visible):
        state.grid_visible = not state.grid_visible
    ui_tooltip(state.ui_ctx, r, String("Ground grid"))
    r.x += r.w + gap
    r.w = th.scaled(56.0)
    if state.gizmo_mode != GIZMO_MODE_SCALE:
        var space = String("Local") if state.gizmo_local else String("World")
        if ui_toggle_pill(state.ui_ctx, ui_id("vp_space"), r, space, state.gizmo_local):
            state.gizmo_local = not state.gizmo_local
        ui_tooltip(state.ui_ctx, r, String("Switch between world and object axes"))
    else:
        if ui_hit_test(state.ui_ctx, r):
            state.ui_ctx.input.hover_consumed = True
        ui_panel(state.ui_ctx, r, th.bg_overlay, th.border_subtle, th.radius_sm, 1)
        ui_label(state.ui_ctx, r, String("Local"), th.text_secondary, th.font_sm, False, True)
    r.x += r.w + gap
    r.w = th.scaled(48.0)
    if ui_toggle_pill(state.ui_ctx, ui_id("vp_snap"), r, String("Snap"), gizmo_step(state) > 0):
        state.snap_enabled = not state.snap_enabled
    ui_tooltip(state.ui_ctx, r, String("Snap transforms  |  Hold Ctrl temporarily"))
    r.x += r.w + gap
    r.w = th.scaled(56.0)
    if ui_button(state.ui_ctx, ui_id("vp_step"), r, _step_label(state.gizmo_mode, state.snap_level), False):
        state.snap_level = (state.snap_level + 1) % 3
    ui_tooltip(state.ui_ctx, r, String("Cycle snap interval"))

    var home = UiRect(vp.x + th.scaled(92.0), vp.y1() - th.scaled(32.0), th.scaled(56.0), th.scaled(24.0))
    if state.has_previous_orbit:
        var back = UiRect(home.x, home.y - home.h - gap, home.w, home.h)
        if ui_button(state.ui_ctx, ui_id("vp_back"), back, String("Back"), False):
            var orbit = state.previous_orbit
            state.cam_anim_active = 0
            scene_set_camera(
                state.ecs.raw_mut(), orbit.yaw, orbit.pitch, orbit.dist,
                orbit.target_x, orbit.target_y, orbit.target_z,
            )
            state.has_previous_orbit = False
            state.layout_dirty = 1
        ui_tooltip(state.ui_ctx, back, String("Return to the camera before switching axes"))
    if ui_button(state.ui_ctx, ui_id("vp_home"), home, String("Home"), False):
        state.has_previous_orbit = False
        # Keep in sync with SceneState.default()'s default orbit.
        state.cam_anim_active = 0
        scene_set_camera(state.ecs.raw_mut(), -0.22, 0.17, 6.70, 0.08, 1.06, -0.35)
        state.layout_dirty = 1
    ui_tooltip(state.ui_ctx, home, String("Reset orbit camera"))
    home.x += home.w + gap
    home.w = th.scaled(44.0)
    if ui_button(state.ui_ctx, ui_id("vp_fit"), home, String("Fit"), False):
        _frame_group(state, vp)
    ui_tooltip(state.ui_ctx, home, String("Frame selection and its children"))

    # Signs match the Y-flipped Vulkan projection in build_orbit_camera_gpu.
    var cam_st = scene_state_get(state.ecs.raw())
    var sc = sincos_tile(TileF32(cam_st.cam_pitch, cam_st.cam_yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var unit = th.scaled(28.0)
    var cx = vp.x + th.scaled(45.0)
    var cy = vp.y1() - th.scaled(45.0)
    for k in range(3):
        var dx = unit * (sc[1][1] if k == 0 else (Float32(0) if k == 1 else -sc[0][1]))
        var dy = unit * (sc[0][1] * sc[0][0] if k == 0 else (-sc[1][0] if k == 1 else sc[1][1] * sc[0][0]))
        var col = th.axis_x if k == 0 else (th.axis_y if k == 1 else th.axis_z)
        var label = String("X") if k == 0 else (String("Y") if k == 1 else String("Z"))
        ui_line_2d(state.ui_ctx, cx, cy, cx + dx, cy + dy, 2, col)
        var size = th.scaled(19.0)
        var tag = UiRect(cx + dx - size * 0.5, cy + dy - size * 0.5, size, size)
        var hovered = not state.ui_ctx.input.hover_consumed and ui_hit_test(state.ui_ctx, tag)
        ui_panel(state.ui_ctx, tag, th.bg_hover if hovered else th.bg_overlay, col, th.radius_lg, UInt8(1) if hovered else UInt8(0))
        ui_label(state.ui_ctx, tag, label, col, th.font_md, False, True)
        if hovered:
            state.ui_ctx.input.hover_consumed = True
            state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
            ui_tooltip(state.ui_ctx, tag, String("Side view") if k == 0 else (String("Top view") if k == 1 else String("Front view")))
            if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and state.gizmo_drag_axis == GIZMO_AXIS_NONE and state.vp_drag_mode == ViewportDrag.none:
                if not state.has_previous_orbit:
                    var orbit = build_mscene_camera(state)
                    state.previous_orbit = orbit
                    state.has_previous_orbit = True
                state.cam_anim_active = 0
                var vst = scene_state_get(state.ecs.raw())
                vst.cam_yaw = Float32(1.570796327) if k == 0 else Float32(0)
                vst.cam_pitch = Float32(1.569) if k == 1 else Float32(0)
                scene_state_set(state.ecs.raw_mut(), vst)
                state.layout_dirty = 1
    if overlay:
        ui_overlay_end(state.ui_ctx)
    else:
        state.ui_ctx.clip.pop()


@always_inline
def _clip_plane(a: Float32, b: Float32, mut lo: Float32, mut hi: Float32) -> Bool:
    if a < 0 and b < 0:
        return False
    if a < 0:
        lo = max(lo, a / (a - b))
    elif b < 0:
        hi = min(hi, a / (a - b))
    return lo < hi


def _ground_line(mut state: EditorWorldState, vp: UiRect, x: Float32, z: Float32, dx: Float32, dz: Float32, col: UInt32):
    # Clip before the perspective divide, including edges that run behind the eye.
    var cam = state.last_cam
    var ax = cam.m0 * x + cam.m8 * z + cam.m12
    var ay = cam.m1 * x + cam.m9 * z + cam.m13
    var aw = cam.m3 * x + cam.m11 * z + cam.m15
    var bx = ax + cam.m0 * dx + cam.m8 * dz
    var by = ay + cam.m1 * dx + cam.m9 * dz
    var bw = aw + cam.m3 * dx + cam.m11 * dz
    var lo: Float32 = 0
    var hi: Float32 = 1
    if not (
        _clip_plane(aw - 0.1, bw - 0.1, lo, hi)
        and _clip_plane(aw + ax, bw + bx, lo, hi) and _clip_plane(aw - ax, bw - bx, lo, hi)
        and _clip_plane(aw + ay, bw + by, lo, hi) and _clip_plane(aw - ay, bw - by, lo, hi)
    ):
        return
    var w0 = aw + lo * (bw - aw)
    var w1 = aw + hi * (bw - aw)
    var x0 = vp.x + vp.w * 0.5 * (1 + (ax + lo * (bx - ax)) / w0)
    var y0 = vp.y + vp.h * 0.5 * (1 + (ay + lo * (by - ay)) / w0)
    var x1 = vp.x + vp.w * 0.5 * (1 + (ax + hi * (bx - ax)) / w1)
    var y1 = vp.y + vp.h * 0.5 * (1 + (ay + hi * (by - ay)) / w1)
    ui_line_2d(state.ui_ctx, x0, y0, x1, y1, 1, col)


def grid_line_alpha(position: Float32, spacing: Float32, distance: Int) -> UInt8:
    # Anchor major divisions to world coordinates while the grid follows the orbit target.
    var major = snap_value(position, spacing * 5) == position
    var intensity = 60 if major else 32
    return UInt8(intensity * (12 - min(abs(distance), 10)) // 12)


def draw_ground_grid(mut state: EditorWorldState, vp: UiRect):
    if not state.grid_visible or abs(state.last_cam.cam_local_y) < 0.01:
        return
    var th = state.ui_ctx.theme
    var st = scene_state_get(state.ecs.raw())
    var d = st.cam_dist
    var spacing = Float32(0.25) if d < 3 else (Float32(0.5) if d < 7 else (Float32(1) if d < 14 else (Float32(2) if d < 28 else (Float32(5) if d < 70 else Float32(20)))))
    var cx = snap_value(st.cam_target_x, spacing)
    var cz = snap_value(st.cam_target_z, spacing)
    var half = spacing * 10
    for i in range(-10, 11):
        var x = cx + spacing * Float32(i)
        var z = cz + spacing * Float32(i)
        var x_color = rgba8_with_alpha(th.text_primary, grid_line_alpha(x, spacing, i))
        var z_color = rgba8_with_alpha(th.text_primary, grid_line_alpha(z, spacing, i))
        _ground_line(state, vp, x, cz - half, 0, half * 2, rgba8_with_alpha(th.axis_z, 116) if x == 0 else x_color)
        _ground_line(state, vp, cx - half, z, half * 2, 0, rgba8_with_alpha(th.axis_x, 116) if z == 0 else z_color)
