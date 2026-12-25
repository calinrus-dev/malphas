"""Camera rig smoothing, pitch limits, arm collision, shake and frustum planes."""

from std.math import inf, isfinite, nan, sqrt
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from math import Vec3f
from scene.camera_rig import (
    CAMERA_MAX_PITCH, CameraRigConfig, CameraRigMode, CameraRigState, CameraTrauma,
    frustum_contains_aabb, frustum_contains_sphere,
)

comptime NAN: Float32 = nan[DType.float32]()
comptime INF: Float32 = inf[DType.float32]()
comptime ORIGIN = Vec3f(0.0, 0.0, 0.0)


def _assert_vec(a: Vec3f, b: Vec3f, tolerance: Float64) raises:
    assert_almost_equal(a.x, b.x, atol=tolerance)
    assert_almost_equal(a.y, b.y, atol=tolerance)
    assert_almost_equal(a.z, b.z, atol=tolerance)


def _assert_view_valid(rig: CameraRigState, aspect: Float32) raises:
    """Every matrix entry is finite and the camera is upright."""
    var m = rig.compute_view_proj(aspect)
    for c in [m.c0, m.c1, m.c2, m.c3]:
        assert_true(isfinite(c.x) and isfinite(c.y) and isfinite(c.z) and isfinite(c.w))
    assert_true(rig.rotation().rotate_vec3(Vec3f(0.0, 1.0, 0.0)).y > 0.0)
    var f = rig.extract_frustum_planes(aspect)
    for i in range(6):
        var length = sqrt(f.nx[i] * f.nx[i] + f.ny[i] * f.ny[i] + f.nz[i] * f.nz[i])
        assert_almost_equal(length, 1.0, atol=1e-5)
        assert_true(isfinite(f.d[i]))


def test_smoothing_matches_across_frame_rates() raises:
    var goal = Vec3f(8.0, -3.0, 5.0)
    # Compare in mid-flight as well as after a second, when every rate has settled.
    for ticks in [1, 3, 30]:
        var poses = List[CameraRigState]()
        for rate in [30, 60, 120, 240]:
            var rig = CameraRigState(CameraRigMode.third_person_spring)
            rig.apply_arm_hit(0.25)
            rig.apply_arm_hit(1.0)
            rig.add_look(2.0, 0.8)
            for _ in range(ticks * rate // 30):
                rig.step(goal, 1.0 / Float32(rate))
            poses.append(rig)
        for pose in poses:
            _assert_vec(pose.pivot, poses[0].pivot, 1e-4)
            _assert_vec(pose.eye_position(), poses[0].eye_position(), 1e-3)
            assert_almost_equal(pose.yaw, poses[0].yaw, atol=1e-4)
            assert_almost_equal(pose.arm_length, poses[0].arm_length, atol=1e-4)
        if ticks == 1:
            assert_true(poses[0].pivot.x > 0.5 and poses[0].pivot.x < 7.0)
        if ticks == 30:
            _assert_vec(poses[3].pivot, goal, 2e-3)

    # One half-life covers half of the distance.
    var rig = CameraRigState(CameraRigMode.third_person_spring)
    rig.step(goal, rig.config.pos_half_life_s)
    _assert_vec(rig.pivot, goal * 0.5, 1e-5)


def test_pitch_stays_clamped_and_upright() raises:
    var config = CameraRigConfig.default()
    config.pitch_min = -100.0
    config.pitch_max = 100.0
    for mode in [CameraRigMode.first_person, CameraRigMode.orbit_target]:
        var rig = CameraRigState(mode, config)
        rig.trauma.add_trauma(1.0)
        for delta in [Float32(1e30), -1e30, 5.0, -5.0, NAN, INF, -INF, 0.3]:
            rig.add_look(delta, delta)
            rig.step(ORIGIN, 1.0 / 60.0)
            assert_true(abs(rig.pitch) <= CAMERA_MAX_PITCH)
            _assert_view_valid(rig, 1.5)

    var rig = CameraRigState(CameraRigMode.first_person)
    rig.add_look(0.4, 0.2)
    rig.add_look(NAN, INF)
    rig.snap()
    assert_almost_equal(rig.yaw, 0.4, atol=1e-6)
    assert_almost_equal(rig.pitch, 0.2, atol=1e-6)
    rig.add_look(0.0, 9.0)
    rig.snap()
    assert_equal(rig.pitch, rig.config.pitch_max)


def test_arm_pulls_in_at_once_and_recovers() raises:
    var rig = CameraRigState(CameraRigMode.third_person_spring)
    _assert_vec(rig.arm_sweep_end(), Vec3f(0.0, 0.0, 4.0), 1e-6)
    rig.apply_arm_hit(0.25)
    assert_equal(rig.arm_length, 1.0)
    # The sweep still covers the full arm, so a steady wall gives a steady camera.
    for _ in range(10):
        rig.step(ORIGIN, 1.0 / 60.0)
        rig.apply_arm_hit(0.25)
        assert_equal(rig.arm_length, 1.0)
    rig.apply_arm_hit(NAN)
    assert_equal(rig.arm_length, 1.0)

    rig.apply_arm_hit(1.0)
    assert_equal(rig.arm_length, 1.0)
    var previous = rig.arm_length
    for _ in range(240):
        rig.step(ORIGIN, 1.0 / 60.0)
        rig.apply_arm_hit(1.0)
        assert_true(rig.arm_length >= previous and rig.arm_length <= 4.0)
        assert_true(rig.arm_length - previous < 0.15)
        previous = rig.arm_length
    assert_almost_equal(rig.arm_length, 4.0, atol=1e-3)

    rig.apply_arm_hit(-3.0)
    assert_equal(rig.arm_length, 0.0)
    rig.step(ORIGIN, 1e30)
    assert_equal(rig.arm_length, 0.0)


def test_modes_place_the_eye() raises:
    var goal = Vec3f(1.0, 2.0, 3.0)
    var rig = CameraRigState(CameraRigMode.first_person)
    rig.step(goal, 1.0 / 60.0)
    _assert_vec(rig.eye_position(), goal, 1e-6)

    rig.set_mode(CameraRigMode.orbit_target)
    rig.look_at(goal - Vec3f(5.0, 0.0, 0.0))
    rig.step(goal, 1e30)
    _assert_vec(rig.eye_position(), goal + Vec3f(4.0, 0.0, 0.0), 1e-5)

    # Free fly takes over at the eye, ignores the follow target and moves along the view (-X here).
    rig.set_mode(CameraRigMode.free_fly)
    rig.fly(Vec3f(0.0, 0.0, -2.0))
    rig.step(Vec3f(50.0, 50.0, 50.0), 1e30)
    _assert_vec(rig.eye_position(), goal + Vec3f(2.0, 0.0, 0.0), 1e-5)


def test_look_at_edge_targets() raises:
    var rig = CameraRigState(CameraRigMode.first_person)
    rig.add_look(3.0, 0.3)
    rig.snap()
    for point in [ORIGIN, Vec3f(NAN, 0.0, 0.0), Vec3f(0.0, INF, 0.0)]:
        rig.look_at(point)
        assert_almost_equal(rig.target_yaw, 3.0, atol=1e-6)
        assert_almost_equal(rig.target_pitch, 0.3, atol=1e-6)
    rig.look_at(Vec3f(0.0, 10.0, 0.0))
    assert_almost_equal(rig.target_yaw, 3.0, atol=1e-6)
    assert_equal(rig.target_pitch, rig.config.pitch_min)

    # From yaw 3.0 to -3.0 the short way crosses pi.
    rig.look_at(Vec3f(0.14112, 0.0, 0.98999))
    assert_almost_equal(abs(rig.target_yaw - rig.yaw), 0.28318, atol=1e-3)


def test_shake_scales_decays_and_repeats() raises:
    var full = CameraTrauma()
    var half = CameraTrauma()
    full.add_trauma(5.0)
    assert_equal(full.trauma, 1.0)
    half.add_trauma(0.5)
    half.add_trauma(NAN)
    half.add_trauma(-1.0)
    assert_equal(half.trauma, 0.5)
    var a = full.sample()
    var b = half.sample()
    assert_almost_equal(b.yaw, a.yaw * 0.25, atol=1e-7)
    assert_almost_equal(b.offset.x, a.offset.x * 0.25, atol=1e-7)

    var twin = full
    var peak: Float32 = 0.0
    var steps = 0
    while full.trauma > 0.0:
        full.step_trauma(1.0 / 60.0)
        twin.step_trauma(1.0 / 60.0)
        var s = full.sample()
        var t = twin.sample()
        assert_equal(s.yaw, t.yaw)
        assert_equal(s.offset.z, t.offset.z)
        var bound = full.trauma * full.trauma * 1.0001
        for angle in [s.yaw, s.pitch, s.roll]:
            assert_true(abs(angle) <= bound * full.max_angle)
        for shift in [s.offset.x, s.offset.y, s.offset.z]:
            assert_true(abs(shift) <= bound * full.max_offset)
        peak = max(peak, abs(s.yaw))
        steps += 1
    # Trauma 1 at 1.2 per second lasts 50 steps of 1/60 s, give or take the rounding of the last one.
    assert_true(steps >= 50 and steps <= 51)
    assert_true(peak > 0.2 * full.max_angle)
    var rest = full.sample()
    assert_equal(full.trauma, 0.0)
    assert_equal(rest.yaw, 0.0)
    assert_equal(rest.roll, 0.0)
    assert_equal(rest.offset.length(), 0.0)

    # The eye never leaves the swept sphere.
    var config = CameraRigConfig.default()
    config.probe_radius = 0.01
    var rig = CameraRigState(CameraRigMode.first_person, config)
    rig.trauma.add_trauma(1.0)
    for _ in range(30):
        assert_true(rig.eye_position().length() <= 0.010001)
        rig.step(ORIGIN, 1.0 / 60.0)


def test_non_finite_and_extreme_inputs() raises:
    var broken = CameraRigConfig(NAN, INF, -1.0, NAN, INF, NAN, -2.0, NAN, INF, -1.0, NAN)
    for config in [CameraRigConfig.default(), broken]:
        for mode in [
            CameraRigMode.first_person, CameraRigMode.third_person_spring,
            CameraRigMode.orbit_target, CameraRigMode.free_fly,
        ]:
            var rig = CameraRigState(mode, config, Vec3f(NAN, 0.0, 0.0))
            rig.trauma.add_trauma(0.8)
            for dt in [Float32(0.0), -1.0, NAN, 1e-30, 1e30, INF, 0.016]:
                for x in [Float32(2.0), NAN, INF, 1e38, -1e38]:
                    rig.fly(Vec3f(x, x, x))
                    rig.step(Vec3f(x, 0.0, x), dt)
                    for aspect in [Float32(0.0), -1.0, NAN, INF, 1e-30, 1e30, 1.7]:
                        _assert_view_valid(rig, aspect)

    # A paused frame moves nothing that eases.
    for dt in [Float32(0.0), -1.0, NAN]:
        var rig = CameraRigState(CameraRigMode.third_person_spring)
        rig.trauma.add_trauma(1.0)
        rig.add_look(1.0, 0.5)
        rig.step(Vec3f(9.0, 9.0, 9.0), dt)
        _assert_vec(rig.pivot, ORIGIN, 0.0)
        assert_equal(rig.yaw, 0.0)
        assert_equal(rig.trauma.trauma, 1.0)


def test_frustum_planes() raises:
    # 90 degrees, near 1, far 100, eye at the origin looking down -Z.
    var config = CameraRigConfig.default()
    config.fov_deg = 90.0
    config.near_z = 1.0
    config.far_z = 100.0
    var rig = CameraRigState(CameraRigMode.first_person, config)

    # At depth 10 the half height is 10 and, at aspect 2, the half width is 20.
    var points: List[Tuple[Vec3f, Bool]] = [
        (Vec3f(0.0, 0.0, -10.0), True),
        (Vec3f(19.9, 0.0, -10.0), True), (Vec3f(20.1, 0.0, -10.0), False),
        (Vec3f(-19.9, 0.0, -10.0), True), (Vec3f(-20.1, 0.0, -10.0), False),
        (Vec3f(0.0, 9.9, -10.0), True), (Vec3f(0.0, 10.1, -10.0), False),
        (Vec3f(0.0, -9.9, -10.0), True), (Vec3f(0.0, -10.1, -10.0), False),
        (Vec3f(0.0, 0.0, -1.01), True), (Vec3f(0.0, 0.0, -0.99), False),
        (Vec3f(0.0, 0.0, -99.99), True), (Vec3f(0.0, 0.0, -100.01), False),
        (Vec3f(0.0, 0.0, 10.0), False),
    ]
    # Turning and moving the camera must carry the same answers with it.
    for turn in range(3):
        rig.add_look(0.9 * Float32(turn), -0.4 * Float32(turn))
        rig.step(Vec3f(30.0, -7.0, 12.0) * Float32(turn), 1e30)
        var frustum = rig.extract_frustum_planes(2.0)
        var clip = rig.compute_view_proj(2.0)
        for item in points:
            var world = rig.eye_position() + rig.rotation().rotate_vec3(item[0])
            assert_equal(frustum_contains_sphere(frustum, world, 0.0), item[1])
            assert_equal(frustum_contains_aabb(frustum, world, world), item[1])
            var ndc = clip.transform_point(world)
            var inside = abs(ndc.x) <= 1.0 and abs(ndc.y) <= 1.0 and ndc.z >= 0.0 and ndc.z <= 1.0
            assert_equal(inside, item[1])

    rig = CameraRigState(CameraRigMode.first_person, config)
    var frustum = rig.extract_frustum_planes(2.0)
    # A point on the near and far planes touches them.
    assert_almost_equal(frustum.nz[4] * -1.0 + frustum.d[4], 0.0, atol=1e-5)
    assert_almost_equal(frustum.nz[5] * -100.0 + frustum.d[5], 0.0, atol=1e-5)
    assert_true(frustum_contains_sphere(frustum, Vec3f(0.0, 0.0, -100.0), 1e-4))

    # Spheres 1 unit outside each plane, by their distance along the plane normal.
    for i in range(6):
        var normal = Vec3f(frustum.nx[i], frustum.ny[i], frustum.nz[i])
        var on_plane = Vec3f(0.0, 0.0, -10.0)
        on_plane = on_plane - normal * (normal.dot(on_plane) + frustum.d[i])
        var center = on_plane - normal
        assert_true(frustum_contains_sphere(frustum, center, 1.01))
        assert_false(frustum_contains_sphere(frustum, center, 0.99))

    var unit = Vec3f(1.0, 1.0, 1.0)
    var boxes: List[Tuple[Vec3f, Bool]] = [
        (Vec3f(0.0, 0.0, -10.0), True),
        (Vec3f(0.0, 0.0, -0.5), True), (Vec3f(0.0, 0.0, 0.5), False),
        (Vec3f(0.0, 0.0, -100.5), True), (Vec3f(0.0, 0.0, -101.5), False),
        (Vec3f(22.0, 0.0, -10.0), True), (Vec3f(24.0, 0.0, -10.0), False),
        (Vec3f(-22.0, 0.0, -10.0), True), (Vec3f(-24.0, 0.0, -10.0), False),
        (Vec3f(0.0, 11.5, -10.0), True), (Vec3f(0.0, 12.5, -10.0), False),
        (Vec3f(0.0, -11.5, -10.0), True), (Vec3f(0.0, -12.5, -10.0), False),
    ]
    for item in boxes:
        assert_equal(frustum_contains_aabb(frustum, item[0] - unit, item[0] + unit), item[1])
    assert_true(frustum_contains_aabb(frustum, unit * -500.0, unit * 500.0))
    assert_false(frustum_contains_sphere(frustum, Vec3f(NAN, 0.0, -10.0), 1.0))


def test_far_plane_keeps_precision() raises:
    # With far / near = 1e5, w - z of the Float32 matrix misplaces this plane by several units.
    var config = CameraRigConfig.default()
    config.near_z = 0.01
    var rig = CameraRigState(CameraRigMode.first_person, config)
    rig.add_look(0.7, 0.5)
    rig.step(Vec3f(12.0, 3.0, -40.0), 1e30)
    var frustum = rig.extract_frustum_planes(1.6)
    var forward = rig.rotation().rotate_vec3(Vec3f(0.0, 0.0, -1.0))
    assert_true(frustum_contains_sphere(frustum, rig.eye_position() + forward * 999.99, 0.0))
    assert_false(frustum_contains_sphere(frustum, rig.eye_position() + forward * 1000.01, 0.0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
