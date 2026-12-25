"""Workbench splines, light-volume handles and split viewport layouts."""

from std.math import atan
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true
from math.vec import PI, Vec3f
from math.xform import Quat
from workbench.splines import (
    SPLINE_MAX_POINTS,
    LightVolume,
    LightVolumeDrag,
    LightVolumeKind,
    LightVolumeLimits,
    SplineControlPoint,
    SplineCurve,
    SplineFrame,
    SplineKind,
    light_handle,
    light_handle_count,
    pick_light_handle,
)
from workbench.viewport_split import (
    VIEWPORT_LAYOUT_BYTES,
    SplitViewportLayout,
    SplitterHit,
    ViewportProjection,
    ViewportShading,
    ViewportSplitMode,
)


def near(a: Vec3f, b: Vec3f, tol: Float32) raises:
    assert_true(a.distance(b) <= tol, String(a.x, " ", a.y, " ", a.z, " vs ", b.x, " ", b.y, " ", b.z))


def same(a: Vec3f, b: Vec3f) raises:
    assert_equal(a.x, b.x)
    assert_equal(a.y, b.y)
    assert_equal(a.z, b.z)


def orthonormal(f: SplineFrame) raises:
    assert_almost_equal(f.tangent.length(), 1.0, atol=1e-5)
    assert_almost_equal(f.normal.length(), 1.0, atol=1e-5)
    assert_almost_equal(f.binormal.length(), 1.0, atol=1e-5)
    assert_almost_equal(f.tangent.dot(f.normal), 0.0, atol=1e-5)
    assert_almost_equal(f.tangent.dot(f.normal.cross(f.binormal)), 1.0, atol=1e-5)


def build(kind: SplineKind, closed: Bool) raises -> SplineCurve:
    """Five knots with a vertical run, uneven spacing and smooth Bezier handles."""
    var pos = [
        Vec3f(0.0, 0.0, 0.0), Vec3f(2.0, 0.5, 1.0), Vec3f(2.0, 4.0, 1.0), Vec3f(-1.0, 5.0, 3.0), Vec3f(-6.0, 1.0, -2.0),
    ]
    var handle = [
        Vec3f(1.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), Vec3f(0.0, 1.0, 0.0), Vec3f(-1.0, 0.0, 1.0), Vec3f(0.0, -2.0, -1.0),
    ]
    var curve = SplineCurve(kind, closed)
    for i in range(5):
        assert_true(curve.append_point(SplineControlPoint(pos[i], -handle[i], handle[i], 0.0, Float32(i + 1))))
    return curve^


def check_knots_and_closure() raises:
    for kind in [SplineKind.catmull_rom, SplineKind.cubic_bezier, SplineKind.linear]:
        for closed in [False, True]:
            var curve = build(kind, closed)
            var n = curve.segment_count()
            assert_equal(n, 5 if closed else 4)
            for i in range(curve.count):
                near(curve.eval_position(Float32(i) / Float32(n)), curve.points[i].pos, 1e-5)
        var open_curve = build(kind, False)
        for i in range(5):
            same(open_curve.eval_position(Float32(i) * 0.25), open_curve.points[i].pos)
        same(open_curve.eval_position(7.0), open_curve.points[4].pos)
        var loop = build(kind, True)
        same(loop.eval_position(0.0), loop.eval_position(1.0))
        near(loop.eval_position(0.99999), loop.eval_position(0.0), 1e-3)
        if kind != SplineKind.linear:
            near(loop.eval_tangent(0.99999), loop.eval_tangent(0.0), 1e-3)
            near(loop.eval_frame(0.99999).normal, loop.eval_frame(0.0).normal, 2e-3)

    # Interior values worked out by hand.
    var arch = SplineCurve(SplineKind.cubic_bezier)
    _ = arch.append_point(SplineControlPoint(Vec3f(0, 0, 0), Vec3f(0, 0, 0), Vec3f(0, 4, 0), 0.0, 1.0))
    _ = arch.append_point(SplineControlPoint(Vec3f(4, 0, 0), Vec3f(0, 4, 0), Vec3f(0, 0, 0), 0.0, 3.0))
    near(arch.eval_position(0.5), Vec3f(2, 3, 0), 1e-6)
    near(arch.eval_tangent(0.5), Vec3f(1, 0, 0), 1e-6)
    near(arch.eval_tangent(0.0), Vec3f(0, 1, 0), 1e-6)
    assert_almost_equal(arch.eval_frame(0.5).width, 2.0, atol=1e-6)
    var bump = SplineCurve(SplineKind.catmull_rom)
    for p in [Vec3f(0, 0, 0), Vec3f(1, 1, 0), Vec3f(2, 1, 0), Vec3f(3, 0, 0)]:
        _ = bump.append_point(SplineControlPoint.at(p))
    near(bump.eval_position(0.5), Vec3f(1.5, 1.125, 0), 1e-6)

    # Zero handles leave no derivative at the knots.
    var sharp = SplineCurve(SplineKind.cubic_bezier)
    _ = sharp.append_point(SplineControlPoint.at(Vec3f(0, 0, 0)))
    _ = sharp.append_point(SplineControlPoint.at(Vec3f(3, 0, 4)))
    near(sharp.eval_tangent(0.0), Vec3f(0.6, 0, 0.8), 1e-6)
    near(sharp.eval_tangent(1.0), Vec3f(0.6, 0, 0.8), 1e-6)
    near(sharp.sample_at_distance(1.25).pos, Vec3f(0.75, 0, 1.0), 1e-3)


def check_arc_length() raises:
    for kind in [SplineKind.catmull_rom, SplineKind.cubic_bezier, SplineKind.linear]:
        for closed in [False, True]:
            var curve = build(kind, closed)
            var total: Float64 = 0.0
            var prev = curve.eval_position(0.0)
            for i in range(1, 20001):
                var p = curve.eval_position(Float32(i) / 20000.0)
                total += Float64(p.distance(prev))
                prev = p
            assert_almost_equal(Float64(curve.length()), total, rtol=1e-3)

            # Integrate the curve between equidistant samples; every piece must have the same length.
            var step = curve.length() / 32.0
            for i in range(32):
                var t0 = curve.t_at_distance(step * Float32(i))
                var t1 = curve.t_at_distance(step * Float32(i + 1)) if i < 31 else Float32(1.0)
                var piece: Float32 = 0.0
                prev = curve.eval_position(t0)
                for j in range(1, 201):
                    var p = curve.eval_position(t0 + (t1 - t0) * Float32(j) / 200.0)
                    piece += p.distance(prev)
                    prev = p
                assert_almost_equal(piece, step, rtol=0.01)
    var loop = build(SplineKind.catmull_rom, True)
    near(loop.sample_at_distance(loop.length() + 1.0).pos, loop.sample_at_distance(1.0).pos, 1e-4)
    near(loop.sample_at_distance(-1.0).pos, loop.sample_at_distance(loop.length() - 1.0).pos, 1e-4)


def check_frames() raises:
    for kind in [SplineKind.catmull_rom, SplineKind.cubic_bezier, SplineKind.linear]:
        for closed in [False, True]:
            var curve = build(kind, closed)
            var prev = curve.eval_frame(0.0)
            for i in range(1001):
                var f = curve.eval_frame(Float32(i) / 1000.0)
                orthonormal(f)
                if kind != SplineKind.linear and i < 1000:
                    assert_true(f.normal.dot(prev.normal) > 0.98)
                prev = f

    # Projecting the normal in tiny steps converges to the same transport by another route.
    var bent = build(SplineKind.catmull_rom, False)
    var reference = bent.eval_frame(0.0).normal
    for i in range(1, 20001):
        var tangent = bent.eval_tangent(Float32(i) / 20000.0)
        reference = (reference - tangent * reference.dot(tangent)).normalized()
        if i % 2500 == 0:
            near(bent.eval_frame(Float32(i) / 20000.0).normal, reference, 2e-3)

    # A vertical loop passes through both poles; a planar curve must not twist at all.
    var loop = SplineCurve(SplineKind.catmull_rom, True)
    for p in [Vec3f(0, -1, 0), Vec3f(1, 0, 0), Vec3f(0, 1, 0), Vec3f(-1, 0, 0)]:
        _ = loop.append_point(SplineControlPoint.at(p))
    for i in range(101):
        assert_almost_equal(loop.eval_frame(Float32(i) / 100.0).binormal.z, loop.eval_frame(0.0).binormal.z, atol=1e-4)

    # The normal turns with a right-angle corner that points the path along it.
    var elbow = SplineCurve(SplineKind.linear)
    for p in [Vec3f(0, 0, 0), Vec3f(1, 0, 0), Vec3f(1, 1, 0)]:
        _ = elbow.append_point(SplineControlPoint.at(p))
    near(elbow.eval_frame(0.0).normal, Vec3f(0, 1, 0), 1e-6)
    near(elbow.eval_frame(1.0).normal, Vec3f(-1, 0, 0), 1e-5)

    # A 180 degree corner and coincident knots.
    var back = SplineCurve(SplineKind.linear)
    for p in [Vec3f(0, 0, 0), Vec3f(2, 0, 0), Vec3f(2, 0, 0), Vec3f(0, 0, 0)]:
        _ = back.append_point(SplineControlPoint.at(p))
    for i in range(101):
        orthonormal(back.eval_frame(Float32(i) / 100.0))

    var rolled = SplineCurve(SplineKind.linear)
    _ = rolled.append_point(SplineControlPoint.at(Vec3f(0, 0, 0)))
    var end = SplineControlPoint.at(Vec3f(0, 0, 4))
    end.roll_rad = PI * 0.5
    _ = rolled.append_point(end)
    near(rolled.eval_frame(0.0).normal, Vec3f(0, 1, 0), 1e-6)
    near(rolled.eval_frame(1.0).normal, Vec3f(-1, 0, 0), 1e-5)


def check_picking() raises:
    var eye = Vec3f(3.0, 2.0, 20.0)
    for kind in [SplineKind.catmull_rom, SplineKind.cubic_bezier, SplineKind.linear]:
        for closed in [False, True]:
            var curve = build(kind, closed)
            for i in range(21):
                var target = curve.eval_position(Float32(i) / 20.0)
                var hit = curve.closest_point_on_spline(eye, (target - eye) * 3.0).value()
                assert_true(hit.distance < 2e-3)
                near(curve.eval_position(hit.t), hit.pos, 1e-5)
                assert_almost_equal(hit.ray_distance, target.distance(eye), atol=0.05)

    var line = SplineCurve(SplineKind.linear)
    assert_false(line.closest_point_on_spline(eye, Vec3f(0, 0, -1)))
    _ = line.append_point(SplineControlPoint.at(Vec3f(0, 0, 0)))
    assert_almost_equal(line.closest_point_on_spline(Vec3f(3, 0, 9), Vec3f(0, 0, -1)).value().distance, 3.0, atol=1e-5)
    _ = line.append_point(SplineControlPoint.at(Vec3f(10, 0, 0)))
    var hit = line.closest_point_on_spline(Vec3f(4, 2, 5), Vec3f(0, 0, -1)).value()
    assert_almost_equal(hit.t, 0.4, atol=1e-3)
    assert_almost_equal(hit.distance, 2.0, atol=1e-5)
    # Facing away, the nearest point of the ray is its origin.
    hit = line.closest_point_on_spline(Vec3f(4, 0, 5), Vec3f(0, 0, 1)).value()
    assert_almost_equal(hit.distance, 5.0, atol=1e-5)
    assert_equal(hit.ray_distance, 0.0)


def check_editing() raises:
    for kind in [SplineKind.cubic_bezier, SplineKind.linear]:
        var before = build(kind, True)
        var curve = before.copy()
        assert_equal(curve.insert_on_curve(0.9).value(), 5)
        assert_equal(curve.count, 6)
        assert_almost_equal(curve.length(), before.length(), rtol=1e-4)
        for i in range(20):
            var d = before.length() * Float32(i) / 20.0
            near(curve.sample_at_distance(d).pos, before.sample_at_distance(d).pos, 2e-3)
        assert_false(curve.insert_on_curve(0.0))

    var curve = SplineCurve(SplineKind.linear)
    for x in [0, 1, 3]:
        assert_true(curve.append_point(SplineControlPoint.at(Vec3f(Float32(x), 0, 0))))
    assert_true(curve.insert_point(2, SplineControlPoint.at(Vec3f(2, 0, 0))))
    assert_false(curve.insert_point(5, SplineControlPoint.at(Vec3f(2, 0, 0))))
    for i in range(4):
        assert_equal(curve.points[i].pos.x, Float32(i))
    assert_true(curve.move_point(3, Vec3f(2, 5, 0)))
    assert_almost_equal(curve.length(), 7.0, atol=1e-5)
    assert_true(curve.remove_point(0))
    assert_almost_equal(curve.length(), 6.0, atol=1e-5)
    assert_false(curve.remove_point(3) or curve.move_point(-1, Vec3f(0, 0, 0)))
    while curve.count > 0:
        assert_true(curve.remove_point(curve.count - 1))
    assert_equal(curve.length(), 0.0)
    orthonormal(curve.sample_at_distance(1.0))
    for i in range(SPLINE_MAX_POINTS):
        assert_true(curve.append_point(SplineControlPoint.at(Vec3f(Float32(i), 0, 0))))
    assert_false(curve.append_point(SplineControlPoint.at(Vec3f(0, 0, 0))))
    curve.set_shape(SplineKind.linear, True)
    assert_almost_equal(curve.length(), Float32(2 * (SPLINE_MAX_POINTS - 1)), rtol=1e-5)


def drag(start: LightVolume, index: Int, by: Float32) raises -> LightVolume:
    """Grabs a handle a little off centre and pulls it `by` metres along its axis, seen from an oblique camera."""
    var handle = light_handle(start, index)
    var eye = start.center + Vec3f(17.0, 23.0, 31.0)
    var grab = handle.pos + handle.dir * 0.05
    var grip = LightVolumeDrag.begin(start, index, eye, grab - eye).value()
    var volume = start
    assert_true(grip.update(volume, eye, grab + handle.dir * by - eye, LightVolumeLimits.default()))
    return volume


def check_light_volumes() raises:
    var turn = Quat.from_angles(0.4, 0.9, -0.3)
    var center = Vec3f(3.0, -2.0, 5.0)
    var limits = LightVolumeLimits.default()
    for kind in [LightVolumeKind.box_probe, LightVolumeKind.area_rect]:
        var start = LightVolume(kind, center, turn, Vec3f(1.0, 2.0, 3.0), 4.0, 0.5)
        assert_equal(light_handle_count(kind), 6 if kind == LightVolumeKind.box_probe else 4)
        for i in range(light_handle_count(kind)):
            var pulled = drag(start, i, 1.0)
            near(light_handle(pulled, i).pos, light_handle(start, i).pos + light_handle(start, i).dir, 1e-3)
            near(light_handle(pulled, i ^ 1).pos, light_handle(start, i ^ 1).pos, 1e-3)
            var crushed = drag(start, i, -12.0)
            var h = crushed.half_extents
            assert_equal(min(h.x, min(h.y, h.z)), limits.min_size)
            near(light_handle(crushed, i ^ 1).pos, light_handle(start, i ^ 1).pos, 1e-3)

    var sphere = LightVolume(LightVolumeKind.sphere_probe, center, turn, Vec3f(1, 1, 1), 4.0, 0.5)
    for i in range(light_handle_count(sphere.kind)):
        var pulled = drag(sphere, i, 1.5)
        assert_almost_equal(pulled.radius, 5.5, atol=1e-3)
        same(pulled.center, center)
        assert_equal(drag(sphere, i, -9.0).radius, limits.min_size)

    var cone = sphere
    cone.kind = LightVolumeKind.spot_cone
    for i in range(4):
        var rim = light_handle(cone, i).pos.distance(light_handle(cone, 4).pos)
        var pulled = drag(cone, i, 1.0)
        assert_almost_equal(pulled.cone_half_angle, atan((rim + 1.0) / Float32(4.0)), atol=1e-3)
        assert_equal(pulled.radius, cone.radius)
        assert_equal(drag(cone, i, -9.0).cone_half_angle, limits.min_half_angle)
        assert_equal(drag(cone, i, 90.0).cone_half_angle, limits.max_half_angle)
    assert_almost_equal(drag(cone, 4, 2.0).radius, 6.0, atol=1e-3)
    assert_equal(drag(cone, 4, 2.0).cone_half_angle, cone.cone_half_angle)

    var flat = LightVolume(LightVolumeKind.box_probe, Vec3f(0, 0, 0), Quat.identity(), Vec3f(1, 1, 1), 1.0, 0.5)
    var eye = Vec3f(0, 0, 10)
    # Looking down the axis of the +Z face gives no drag plane.
    assert_false(LightVolumeDrag.begin(flat, 4, eye, Vec3f(0, 0, -1)))
    var grip = LightVolumeDrag.begin(flat, 0, eye, Vec3f(1, 0, -10)).value()
    var volume = flat
    assert_false(grip.update(volume, eye, Vec3f(0, 0, 1), limits))
    assert_equal(volume.half_extents.x, 1.0)
    assert_true(grip.update(volume, eye, Vec3f(9000, 0, -10), limits))
    assert_equal(volume.half_extents.x, limits.max_size)
    assert_equal(pick_light_handle(flat, eye, Vec3f(1.02, 0, -10), 0.01).value(), 0)
    assert_false(pick_light_handle(flat, eye, Vec3f(0.5, 0.5, -10), 0.01))


def check_partition(layout: SplitViewportLayout, visible: Int) raises:
    """Exact area, and one owner for every pixel of an odd-sized window."""
    var area: Float64 = 0.0
    var shown = 0
    for i in range(4):
        var a = layout.panes[i]
        area += Float64(a.w) * Float64(a.h)
        shown += Int(a.visible())
        for j in range(i):
            var b = layout.panes[j]
            var overlap_w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
            var overlap_h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
            assert_true(overlap_w <= 0.0 or overlap_h <= 0.0)
        assert_equal(a.active, i == layout.active)
    assert_equal(area, 1.0)
    assert_equal(shown, visible)
    for y in range(37):
        for x in range(53):
            assert_true(layout.pane_at_pixel(Float32(x), Float32(y), 53.0, 37.0))
    for p in [(-1, 5), (53, 5), (5, -1), (5, 37)]:
        assert_false(layout.pane_at_pixel(Float32(p[0]), Float32(p[1]), 53.0, 37.0))


def all_modes() -> List[ViewportSplitMode]:
    return [
        ViewportSplitMode.single, ViewportSplitMode.vertical_2, ViewportSplitMode.horizontal_2,
        ViewportSplitMode.quad_4, ViewportSplitMode.three_left_main, ViewportSplitMode.three_top_main,
    ]


def check_split_modes() raises:
    var counts = [1, 2, 2, 4, 3, 3]
    # Owners of the top-left, top-right, bottom-left and bottom-right pixels.
    var corners = [[0, 0, 0, 0], [0, 1, 0, 1], [0, 0, 1, 1], [0, 1, 2, 3], [0, 1, 0, 2], [0, 0, 1, 2]]
    var modes = all_modes()
    for m in range(6):
        var layout = SplitViewportLayout(modes[m])
        assert_equal(layout.pane_count(), counts[m])
        for drag_to in [Float32(0.5), 0.0, 1.0, 0.333, 0.7071]:
            layout.drag_split_x(drag_to * 1920.0, 1920.0)
            layout.drag_split_y((1.0 - drag_to) * 1080.0, 1080.0)
            check_partition(layout, counts[m])
        for c in range(4):
            var px = Float32(1919 * (c & 1))
            var py = Float32(1079 * (c >> 1))
            assert_equal(layout.pane_at_pixel(px, py, 1920.0, 1080.0).value(), corners[m][c])


def check_splitters_and_focus() raises:
    var layout = SplitViewportLayout(ViewportSplitMode.quad_4)
    layout.drag_split_x(500.0, 2000.0)
    layout.drag_split_y(750.0, 1000.0)
    assert_equal(layout.split_x, 0.25)
    assert_equal(layout.split_y, 0.75)
    assert_true(layout.splitter_at_pixel(502.0, 100.0, 2000.0, 1000.0, 4.0) == SplitterHit.split_x)
    assert_true(layout.splitter_at_pixel(900.0, 747.0, 2000.0, 1000.0, 4.0) == SplitterHit.split_y)
    assert_true(layout.splitter_at_pixel(500.0, 750.0, 2000.0, 1000.0, 4.0) == SplitterHit.both)
    assert_true(layout.splitter_at_pixel(900.0, 100.0, 2000.0, 1000.0, 4.0) == SplitterHit.none)
    layout.set_mode(ViewportSplitMode.three_left_main)
    assert_true(layout.splitter_at_pixel(100.0, 750.0, 2000.0, 1000.0, 4.0) == SplitterHit.none)

    for px in [Float32(-5000.0), 0.0, 299.0]:
        layout.drag_split_x(px, 2000.0)
        assert_true(layout.split_x >= 0.15)
        assert_almost_equal(layout.split_x, 0.15, atol=2e-5)
    for py in [Float32(851.0), 1000.0, 9000.0]:
        layout.drag_split_y(py, 1000.0)
        assert_true(layout.split_y <= 0.85)
        assert_almost_equal(layout.split_y, 0.85, atol=2e-5)
    layout.drag_split_y(0.0, 0.0)
    assert_almost_equal(layout.split_y, 0.85, atol=2e-5)

    for expected in [1, 2, 0]:
        layout.cycle_focus()
        assert_equal(layout.active, expected)
    layout.cycle_focus(backwards=True)
    assert_equal(layout.active, 2)
    assert_false(layout.focus_pane(3))
    layout.set_mode(ViewportSplitMode.vertical_2)
    assert_equal(layout.active, 0)


def text_of(layout: SplitViewportLayout) raises -> List[UInt8]:
    var text = List[UInt8](length=VIEWPORT_LAYOUT_BYTES, fill=0)
    assert_true(layout.serialize(Span(text)))
    return text^


def edited_layout(mode: ViewportSplitMode) raises -> SplitViewportLayout:
    var layout = SplitViewportLayout(mode)
    layout.drag_split_x(613.0, 1777.0)
    layout.drag_split_y(601.0, 997.0)
    assert_true(layout.focus_pane(layout.pane_count() - 1))
    layout.panes[0].camera.target = Vec3f(0.1, -1e-30, 1.0 / 3.0)
    layout.panes[0].camera.yaw = -2.7182817
    layout.panes[1].shading = ViewportShading.wireframe
    layout.panes[2].projection = ViewportProjection.camera_entity
    layout.panes[2].camera.entity = 0xFEDCBA9876543210
    layout.panes[3].camera.ortho_height = 123.456
    return layout^


def check_maximize_and_text() raises:
    for mode in all_modes():
        var layout = edited_layout(mode)
        var split = text_of(layout)
        layout.toggle_maximize()
        check_partition(layout, 1)
        assert_true(layout.panes[layout.active].visible())
        assert_equal(layout.pane_at_pixel(3.0, 3.0, 1777.0, 997.0).value(), layout.active)
        var maximized = text_of(layout)

        var restored = SplitViewportLayout.parse(Span(maximized)).value().copy()
        assert_true(restored.maximized)
        assert_true(text_of(restored) == maximized)
        restored.toggle_maximize()
        assert_true(text_of(restored) == split)
        layout.toggle_maximize()
        assert_true(text_of(layout) == split)
        for i in range(4):
            assert_equal(restored.panes[i].x, layout.panes[i].x)
            assert_equal(restored.panes[i].h, layout.panes[i].h)
            assert_equal(restored.panes[i].camera.target.y, layout.panes[i].camera.target.y)
            assert_equal(restored.panes[i].camera.entity, layout.panes[i].camera.entity)
            assert_true(restored.panes[i].projection == layout.panes[i].projection)
            assert_true(restored.panes[i].shading == layout.panes[i].shading)

    var layout = edited_layout(ViewportSplitMode.quad_4)
    var text = text_of(layout)
    for i in range(len(text)):
        assert_true(text[i] == 0x0A or (text[i] >= 0x20 and text[i] < 0x7F))
        var damaged = text.copy()
        damaged[i] ^= 1
        assert_false(SplitViewportLayout.parse(Span(damaged)))
    assert_false(SplitViewportLayout.parse(Span(text)[0:len(text) - 1]))
    var short = List[UInt8](length=VIEWPORT_LAYOUT_BYTES - 1, fill=0)
    assert_false(layout.serialize(Span(short)))
    # A value out of range fails under a valid hash too.
    layout.panes[0].camera.distance = Float32.max * 2.0
    assert_false(SplitViewportLayout.parse(Span(text_of(layout))))
    layout = edited_layout(ViewportSplitMode.quad_4)
    layout.split_x = 0.05
    assert_false(SplitViewportLayout.parse(Span(text_of(layout))))


def main() raises:
    check_knots_and_closure()
    check_arc_length()
    check_frames()
    check_picking()
    check_editing()
    check_light_volumes()
    check_split_modes()
    check_splitters_and_focus()
    check_maximize_and_text()
    print("Workbench spline and split viewport checks passed")
