"""Limits, motors, cones and sliders against the place or the speed they have to keep."""
from std.ffi import external_call
from std.math import asin, atan2
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_false, assert_true

from math import Quat, Vec3f
from physics import *

comptime DT: Float32 = 1.0 / 60.0
comptime Z = Vec3f(0, 0, 1)


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def rig(g: Float32) -> Tuple[PhysicsWorld, PhysicsJointBank]:
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, alloc, 64)
    w.gravity_y = g
    w.sleep_delay_sec = 1e9
    var b = PhysicsJointBank.empty()
    _ = physics_joint_bank_init(b, alloc, 32, 16)
    return (w^, b^)


def box(p: Vec3f, h: Vec3f, m: Float32) -> BodyDesc:
    var d = BodyDesc.dynamic_box(p, h, m)
    d.linear_damping = 0.0
    d.angular_damping = 0.0
    return d


def ball(p: Vec3f, r: Float32, m: Float32, bounce: Float32) -> BodyDesc:
    var d = BodyDesc.dynamic_sphere(p, r, m, bounce, 0)
    d.linear_damping = 0.0
    d.angular_damping = 0.0
    return d


def arm(mut w: PhysicsWorld, mut bank: PhysicsJointBank, swapped: Bool, bounce: Float32 = 0.25) -> Tuple[UInt64, Int32]:
    """A bar of 2 kg and 1 m, level, on a hinge at its end. The hinge counts the turn of B against A."""
    var wall = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.05, 0.05, 0.05)))
    var desc = box(Vec3f(0.5, 0, 0), Vec3f(0.5, 0.05, 0.05), 2)
    desc.restitution = bounce
    var bar = physics_spawn_body(w, desc)
    var k = physics_joint_add(bank, JOINT_HINGE, bar, wall, Vec3f(-0.5, 0, 0), Vec3f(0, 0, 0), axis=Z) if swapped else (
        physics_joint_add(bank, JOINT_HINGE, wall, bar, Vec3f(0, 0, 0), Vec3f(-0.5, 0, 0), axis=Z)
    )
    return bar, k


def height(w: PhysicsWorld, bar: UInt64) -> Float32:
    """Of the free end over the hinge: the sine of its angle."""
    return physics_get_position(w, bar).y * 2


def test_a_hinge_stops_at_its_limits_from_both_sides() raises:
    for swapped in [False, True]:
        var w, bank = rig(-9.81)
        var bar, k = arm(w, bank, swapped)
        assert_true(physics_joint_set_limits(bank, k, -0.5, 0.5))
        for turn in range(2):
            var past = Float32(0)
            for _ in range(240):
                physics_step(w, bank, DT)
                past = max(past, abs(physics_joint_travel(bank, k)) - 0.5)
            # It falls on the limit without passing it, stays, and shows the angle with the sign of B against A
            assert_true(past < 2e-3)
            var up = Float32(1) if turn == 1 else Float32(-1)
            assert_almost_equal(asin(height(w, bar)), 0.5 * up, atol=1e-3)
            assert_almost_equal(physics_joint_travel(bank, k), 0.5 * up * (Float32(-1) if swapped else Float32(1)), atol=1e-3)
            assert_true(physics_get_angular_velocity(w, bar).length() < 1e-3)
            w.gravity_y = 9.81


def test_a_motor_goes_on_once_its_limit_is_gone() raises:
    var w, bank = rig(0)
    var bar, k = arm(w, bank, False)
    assert_true(physics_joint_set_limits(bank, k, -0.5, 0))
    assert_true(physics_joint_set_motor(bank, k, -1, 50))
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_almost_equal(physics_joint_travel(bank, k), Float32(-0.5), atol=1e-3)
    assert_true(physics_joint_set_limits(bank, k, 1, -1))
    for _ in range(30):
        physics_step(w, bank, DT)
    assert_almost_equal(physics_joint_travel(bank, k), Float32(-1), atol=0.02)
    assert_almost_equal(physics_get_angular_velocity(w, bar).z, Float32(-1), atol=0.02)


def test_a_motor_keeps_its_speed_within_its_torque() raises:
    """The weight asks for up to 9.81 N m. With 20 the bar reaches 2 rad/s in 0.13 s and goes round. With 5 it sinks to where
    cos(a) = 5 / 9.81 and hangs there, held by the motor."""
    var w, bank = rig(-9.81)
    var bar, k = arm(w, bank, False)
    assert_true(physics_joint_set_motor(bank, k, 2, 20))
    for i in range(300):
        physics_step(w, bank, DT)
        if i > 9:
            assert_almost_equal(physics_get_angular_velocity(w, bar).z, Float32(2), atol=2e-3)
    var w2, bank2 = rig(-9.81)
    var bar2, k2 = arm(w2, bank2, False)
    assert_true(physics_joint_set_motor(bank2, k2, 0, 5))
    for _ in range(1200):
        physics_step(w2, bank2, DT)
    var a = asin(height(w2, bar2))
    assert_true(physics_get_angular_velocity(w2, bar2).length() < 0.05)
    assert_true(physics_get_position(w2, bar2).x * 2 * 9.81 <= 5.05 and a < -0.9)


def test_a_slider_lifts_a_load_and_stops_at_the_top() raises:
    """An elevator of 10 kg with a passenger off its middle, driven at 1 m/s up to 2 m."""
    for force in [Float32(400), Float32(100)]:
        var w, bank = rig(-9.81)
        var rail = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, -5, 0), Vec3f(0.1, 0.1, 0.1)))
        var cabin = physics_spawn_body(w, box(Vec3f(0, 0, 0), Vec3f(1, 0.1, 1), 10))
        var rider = physics_spawn_body(w, box(Vec3f(0.7, 0.3, 0), Vec3f(0.2, 0.2, 0.2), 20))
        var k = physics_joint_add(bank, JOINT_SLIDER, rail, cabin, Vec3f(0, 5, 0), Vec3f(0, 0, 0), axis=Vec3f(0, 1, 0))
        assert_true(physics_joint_set_limits(bank, k, 0, 2))
        assert_true(physics_joint_set_motor(bank, k, 1, force))
        for _ in range(60):
            physics_step(w, bank, DT)
        # 30 kg weigh 294.3 N, more than the second motor gives. The first one speeds up at 3.52 m/s^2
        assert_almost_equal(physics_get_position(w, cabin).y, Float32(0.858) if force > 294 else Float32(0), atol=5e-3)
        for _ in range(180):
            physics_step(w, bank, DT)
        assert_almost_equal(physics_get_position(w, cabin).y, Float32(2) if force > 294 else Float32(0), atol=2e-3)
        assert_almost_equal(physics_get_position(w, rider).x, Float32(0.7), atol=0.03)  # It hops when the lift stops
        var q = physics_get_orientation(w, cabin)
        assert_true(abs(q.w) > 0.999999)


def test_a_cone_holds_a_swinging_limb() raises:
    var w, bank = rig(-9.81)
    var hip = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.05, 0.05, 0.05)))
    var leg = physics_spawn_body(w, box(Vec3f(0, 0.5, 0), Vec3f(0.05, 0.5, 0.05), 3))
    var k = physics_joint_add(bank, JOINT_DISTANCE, hip, leg, Vec3f(0, 0, 0), Vec3f(0, -0.5, 0), axis=Vec3f(0, 1, 0))
    assert_true(physics_joint_set_cone(bank, k, 0.6))
    assert_false(physics_joint_set_limits(bank, k, 0, 1))
    physics_set_velocity(w, leg, Vec3f(1, 0, 0.5))
    var past = Float32(0)
    for _ in range(600):
        physics_step(w, bank, DT)
        past = max(past, physics_joint_travel(bank, k) - 0.6)
    assert_true(past < 5e-3)
    # Upright it is not stable: it leans on the cone
    assert_almost_equal(physics_get_position(w, leg).y / 0.5, Float32(0.825336), atol=5e-3)
    var rope = physics_joint_add(bank, JOINT_DISTANCE, hip, leg, Vec3f(0, 0, 0), Vec3f(0, 0.5, 0), 2)
    assert_false(physics_joint_set_cone(bank, rope, 0.6))


def test_a_cone_takes_another_axis() raises:
    """The cone of a level axis counts from the start too: a limb that fell off it may turn about its own length alone."""
    var w, bank = rig(-9.81)
    var hip = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.05, 0.05, 0.05)))
    var leg = physics_spawn_body(w, box(Vec3f(0, 0.5, 0), Vec3f(0.05, 0.5, 0.05), 3))
    var k = physics_joint_add(bank, JOINT_DISTANCE, hip, leg, Vec3f(0, 0, 0), Vec3f(0, -0.5, 0), axis=Vec3f(0, 1, 0))
    assert_true(physics_joint_set_cone(bank, k, 0.3))
    physics_set_velocity(w, leg, Vec3f(0, 0, 0.5))
    for _ in range(120):
        physics_step(w, bank, DT)
    assert_true(physics_get_position(w, leg).y > 0.45)
    assert_true(physics_joint_set_axis(bank, k, Vec3f(2, 0, 0)))
    var lowest = Float32(1)
    var past = Float32(0)
    for i in range(240):
        physics_step(w, bank, DT)
        lowest = min(lowest, physics_get_position(w, leg).y)
        if i > 30:
            past = max(past, physics_joint_travel(bank, k) - 0.3)
    assert_true(lowest < -0.4, String("lowest: ", lowest))
    assert_true(past < 5e-3, String("past the cone: ", past))
    var rope = physics_joint_add(bank, JOINT_DISTANCE, hip, leg, Vec3f(0, 0, 0), Vec3f(0, 0.5, 0), 2)
    var weld = physics_joint_add(bank, JOINT_FIXED, hip, leg, Vec3f(0, 0, 0), Vec3f(0, -0.5, 0))
    assert_false(physics_joint_set_axis(bank, rope, Vec3f(1, 0, 0)) or physics_joint_set_axis(bank, weld, Vec3f(1, 0, 0)))


def test_a_motor_wakes_its_door_only_when_it_changes() raises:
    var w, bank = rig(0)
    w.sleep_delay_sec = 0.45
    var door, k = arm(w, bank, False)
    for speed in [Float32(0), Float32(1)]:
        for _ in range(60):
            assert_true(physics_joint_set_motor(bank, k, 0, 50))
            physics_step(w, bank, DT)
        assert_true(physics_is_sleeping(w, door))
        assert_true(physics_joint_set_motor(bank, k, speed, 50))
        physics_step(w, bank, DT)
        assert_almost_equal(physics_get_angular_velocity(w, door).z, speed, atol=0.02)


def test_a_hinge_takes_another_axis_from_where_it_is() raises:
    """A bar that a motor has turned by 1 rad about Z goes on about X. The first turn neither comes back nor counts."""
    var w, bank = rig(0)
    var bar, k = arm(w, bank, False)
    assert_true(physics_joint_set_motor(bank, k, 1, 50))
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_almost_equal(physics_joint_travel(bank, k), Float32(1), atol=0.02)
    var before = physics_get_orientation(w, bar)
    for _ in range(30):
        assert_true(physics_joint_set_axis(bank, k, Vec3f(3, 0, 0)))  # Only the first call changes it
        physics_step(w, bank, DT)
    assert_almost_equal(physics_joint_travel(bank, k), Float32(0.5), atol=0.02)
    var turn = physics_get_orientation(w, bar).mul(before.conjugate())
    assert_almost_equal(2 * atan2(turn.x, turn.w), Float32(0.5), atol=0.02)
    assert_false(physics_joint_set_axis(bank, k, Vec3f(2e6, 0, 0)))


def blow(drive: Int, bounce: Float32, swapped: Bool) -> Float32:
    """The highest speed of a bar that rests until a ball of five times its mass hits its end from below."""
    var w, bank = rig(Float32(-1) if drive in (2, 4) else Float32(0))
    var _, k = arm(w, bank, swapped, bounce)
    if drive == 1:
        _ = physics_joint_set_motor(bank, k, 0, 0.01)
    elif drive == 2 or drive == 4:
        _ = physics_joint_set_limits(bank, k, -3, 0) if swapped else physics_joint_set_limits(bank, k, 0, 3)
        if drive == 4:  # The motor presses the bar on its limit
            _ = physics_joint_set_motor(bank, k, Float32(1) if swapped else Float32(-1), 0.01)
    elif drive == 3:
        _ = physics_joint_set_motor(bank, k, 0, 1e7)
    for _ in range(30):
        physics_step(w, bank, DT)
    var desc = BodyDesc.dynamic_sphere(Vec3f(0.9, -0.4, 0), 0.1, 10)
    desc.restitution = bounce
    physics_set_velocity(w, physics_spawn_body(w, desc), Vec3f(0, 5, 0))
    var most = Float32(0)
    for _ in range(12):
        var before = physics_joint_travel(bank, k)
        physics_step(w, bank, DT)
        most = max(most, abs(physics_joint_travel(bank, k) - before) / DT)
    return most


def test_a_blow_opens_a_limit_and_a_weak_brake() raises:
    for bounce in [Float32(0), Float32(0.5)]:
        for swapped in [False, True]:
            var loose = blow(0, bounce, swapped)
            assert_true(loose > 5)
            assert_almost_equal(blow(1, bounce, swapped), loose, atol=0.15)
            assert_almost_equal(blow(2, bounce, swapped), loose, atol=0.15)
            assert_almost_equal(blow(4, bounce, swapped), loose, atol=0.15)
            assert_true(blow(3, bounce, swapped) < 1e-3)


def test_a_motor_stays_within_its_force_in_a_bounce() raises:
    """A ball of 50 kg bounces off a bar that a brake holds, one substep at a time. Only the brake changes their angular
    momentum about the hinge."""
    comptime H = DT / 8
    for swapped in [False, True]:
        for torque in [Float32(20000), Float32(40000)]:
            var w, bank = rig(0)
            var bar, k = arm(w, bank, swapped, 0.5)
            assert_true(physics_joint_set_motor(bank, k, 0, torque))
            var hit = physics_spawn_body(w, ball(Vec3f(0.9, -0.155, 0), 0.1, 50, 0.5))
            physics_set_velocity(w, hit, Vec3f(0, 5, 0))
            var before = Float32(50 * 0.9 * 5)
            for _ in range(8):
                physics_step(w, bank, H)
                var turn = physics_get_position(w, hit).cross(physics_get_velocity(w, hit)).z * 50
                turn += physics_get_angular_velocity(w, bar).z * 2 * (1.01 / 12 + 0.25)
                assert_true(abs(turn - before) < torque * H * 1.001)
                before = turn
            assert_true(before < 0)  # It bounced


def test_a_limit_stops_a_bar_struck_from_both_sides() raises:
    """A light ball opens the limit from below and a heavy one closes it from above in the same substep. The bar cannot go
    further down, so each ball leaves with half its speed, as from a wall."""
    for swapped in [False, True]:
        for gravity in [Float32(0), Float32(-1)]:  # The bar is only at its limit, or pressed on it
            for speed in [Float32(10), Float32(20)]:
                var w, bank = rig(gravity)
                var bar, k = arm(w, bank, swapped, 0.5)
                _ = physics_joint_set_limits(bank, k, -3, 0) if swapped else physics_joint_set_limits(bank, k, 0, 3)
                physics_step(w, bank, DT)
                var below = physics_spawn_body(w, ball(Vec3f(0.9, -0.151, 0), 0.1, 0.3, 0.5))
                physics_set_velocity(w, below, Vec3f(0, speed, 0))
                var above = physics_spawn_body(w, ball(Vec3f(0.3, 0.151, 0), 0.1, 30, 0.5))
                physics_set_velocity(w, above, Vec3f(0, -4, 0))
                physics_step(w, bank, DT / 8)
                assert_almost_equal(physics_get_velocity(w, below).y, -speed / 2, atol=0.05)
                assert_almost_equal(physics_get_velocity(w, above).y, Float32(2), atol=0.05)
                assert_true(physics_get_angular_velocity(w, bar).length() < 0.01)


def test_equal_limits_hold_a_bar_against_a_ball_from_either_side() raises:
    for side in [Float32(-1), Float32(1)]:
        var w, bank = rig(0)
        var _, k = arm(w, bank, False, 0.5)
        assert_true(physics_joint_set_limits(bank, k, 0, 0))
        physics_step(w, bank, DT)
        var hit = physics_spawn_body(w, ball(Vec3f(0.9, 0.16 * side, 0), 0.1, 1, 0.5))
        physics_set_velocity(w, hit, Vec3f(0, -10 * side, 0))
        physics_step(w, bank, DT)
        assert_almost_equal(physics_get_velocity(w, hit).y, 5 * side, atol=0.1)


def test_a_driven_crank_turns_a_loop() raises:
    """Four bars side by side: the motor sits in a loop, where every joint is solved on its own."""
    var w, bank = rig(0)
    var ground = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.05, 0.05, 0.05)))
    var crank = physics_spawn_body(w, box(Vec3f(0, 0.25, 0), Vec3f(0.03, 0.25, 0.03), 1))
    var rod = physics_spawn_body(w, box(Vec3f(1, 0.5, 0.2), Vec3f(1, 0.03, 0.03), 1))
    var rocker = physics_spawn_body(w, box(Vec3f(2, 0.0, 0), Vec3f(0.03, 0.5, 0.03), 1))
    var k = physics_joint_add(bank, JOINT_HINGE, ground, crank, Vec3f(0, 0, 0), Vec3f(0, -0.25, 0), axis=Z)
    _ = physics_joint_add(bank, JOINT_HINGE, crank, rod, Vec3f(0, 0.25, 0.2), Vec3f(-1, 0, 0), axis=Z)
    _ = physics_joint_add(bank, JOINT_HINGE, rod, rocker, Vec3f(1, 0, 0), Vec3f(0, 0.5, 0.2), axis=Z)
    var link = physics_spawn_body(w, box(Vec3f(1, -0.5, -0.2), Vec3f(1, 0.03, 0.03), 1))
    _ = physics_joint_add(bank, JOINT_HINGE, rocker, link, Vec3f(0, -0.5, -0.2), Vec3f(1, 0, 0), axis=Z)
    _ = physics_joint_add(bank, JOINT_HINGE, link, crank, Vec3f(-1, 0, 0), Vec3f(0, -0.75, -0.2), axis=Z)
    assert_true(physics_joint_set_motor(bank, k, 3, 500))
    for i in range(240):
        physics_step(w, bank, DT)
        if i > 60:
            assert_almost_equal(physics_get_angular_velocity(w, crank).z, Float32(3), atol=0.02)
        if i < 20:  # Before all bars are in line
            var turn = physics_get_orientation(w, crank).conjugate().mul(physics_get_orientation(w, rod))
            assert_almost_equal(physics_joint_travel(bank, k + 1), 2 * atan2(turn.z, turn.w), atol=0.02)


def test_a_foot_pressed_into_a_plane_slides_on() raises:
    """The motor sinks the foot by a quarter of its radius. If the sweep then sent the bodies back to where it touched the
    plane, they would repeat the same step for ever."""
    var w, bank = rig(-9.81)
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    var rail = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 5, 0), Vec3f(0.1, 0.1, 0.1)))
    var cart = physics_spawn_body(w, box(Vec3f(0, 1, 0), Vec3f(0.1, 0.1, 0.1), 10))
    var foot = physics_spawn_body(w, ball(Vec3f(0, 0.02, 0), 0.02, 0.1, 0))
    var along = physics_joint_add(bank, JOINT_SLIDER, rail, cart, Vec3f(0, -4, 0), Vec3f(0, 0, 0), axis=Vec3f(1, 0, 0))
    var down = physics_joint_add(bank, JOINT_SLIDER, cart, foot, Vec3f(0, -0.98, 0), Vec3f(0, 0, 0), axis=Vec3f(0, 1, 0))
    assert_true(physics_joint_set_motor(bank, along, 1, 1000))
    assert_true(physics_joint_set_motor(bank, down, -1, 300))
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_almost_equal(physics_get_position(w, cart).x, Float32(1), atol=0.01)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
