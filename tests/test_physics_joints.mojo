"""Joints against analytic references."""
from std.ffi import external_call
from std.math import atan2, cos, sin, sqrt
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite

from math import Quat, Vec3f
from physics import *
from physics.world import body_inv_inertia


comptime DT: Float32 = 1.0 / 60.0


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)

def rig(g: Float32, cap: Int = 64) -> Tuple[PhysicsWorld, PhysicsJointBank]:
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, alloc, cap)
    w.gravity_y = g
    w.sleep_delay_sec = 1e9
    var b = PhysicsJointBank.empty()
    _ = physics_joint_bank_init(b, alloc, cap, 16)
    return (w^, b^)

def box(p: Vec3f, h: Vec3f, m: Float32) -> BodyDesc:
    var d = BodyDesc.dynamic_box(p, h, m)
    d.linear_damping = 0.0
    d.angular_damping = 0.0
    return d

def spin_momentum(world: PhysicsWorld, i: Int, q: Quat, w: Vec3f) -> Vec3f:
    var inv = body_inv_inertia(world, i)
    var l = q.conjugate().rotate_vec3(w)
    return q.rotate_vec3(Vec3f(l.x / inv.x, l.y / inv.y, l.z / inv.z))

def _totals(w: PhysicsWorld, a: UInt64, ma: Float32, b: UInt64, mb: Float32) -> Tuple[Vec3f, Vec3f]:
    var va = physics_get_velocity(w, a) * ma
    var vb = physics_get_velocity(w, b) * mb
    var l = physics_get_position(w, a).cross(va) + physics_get_position(w, b).cross(vb)
    l = l + spin_momentum(w, body_handle_index(a), physics_get_orientation(w, a), physics_get_angular_velocity(w, a))
    l = l + spin_momentum(w, body_handle_index(b), physics_get_orientation(w, b), physics_get_angular_velocity(w, b))
    return va + vb, l


def _gap(w: PhysicsWorld, bank: PhysicsJointBank, k: Int) -> Float32:
    var j = bank.joints()[unsafe_offset=k]
    var a = physics_get_position(w, j.body_a) + physics_get_orientation(w, j.body_a).rotate_vec3(Vec3f(j.anchor_ax, j.anchor_ay, j.anchor_az))
    var b = physics_get_position(w, j.body_b) + physics_get_orientation(w, j.body_b).rotate_vec3(Vec3f(j.anchor_bx, j.anchor_by, j.anchor_bz))
    return (b - a).length()


def test_linked_pair_falls_and_drifts_freely() raises:
    var w, bank = rig(-9.81)
    var a = physics_spawn_body(w, box(Vec3f(0, 100, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var b = physics_spawn_body(w, box(Vec3f(1, 100, 0), Vec3f(0.1, 0.1, 0.1), 1))
    _ = physics_joint_add(bank, JOINT_DISTANCE, a, b, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 1.0, 0.85, 1.0)
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_almost_equal(physics_get_velocity(w, a).y, Float32(-9.81), atol=1e-3)
    w.gravity_y = 0
    physics_set_velocity(w, a, Vec3f(5, 0, 0))
    physics_set_velocity(w, b, Vec3f(5, 0, 0))
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_almost_equal(physics_get_velocity(w, b).x, Float32(5), atol=1e-3)


def test_isolated_pair_conserves_momentum() raises:
    for kind in [JOINT_FIXED, JOINT_HINGE, JOINT_DISTANCE]:
        var w, bank = rig(0)
        var a = physics_spawn_body(w, box(Vec3f(0, 0, 0), Vec3f(0.2, 0.1, 0.3), 2))
        var b = physics_spawn_body(w, box(Vec3f(0.6, 0, 0), Vec3f(0.2, 0.2, 0.1), 1))
        _ = physics_joint_add(bank, kind, a, b, Vec3f(0.3, 0.2, 0), Vec3f(-0.3, 0.2, 0), 0.0, 1.0)
        physics_set_velocity(w, b, Vec3f(0, 1, 0.5))
        physics_set_angular_velocity(w, a, Vec3f(1, 2, -1))
        var p0, l0 = _totals(w, a, 2, b, 1)
        for _ in range(600):
            physics_step(w, bank, DT)
            assert_true(_gap(w, bank, 0) < Float32(1e-5))
        var p1, l1 = _totals(w, a, 2, b, 1)
        assert_true((p1 - p0).length() < Float32(1e-4) * p0.length())
        assert_true((l1 - l0).length() < Float32(1e-3) * l0.length())


def test_compound_pendulum_period() raises:
    var w, bank = rig(-9.81)
    var pivot = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 2, 0), Vec3f(0.1, 0.1, 0.1)))
    var swing = Float32(0.05)
    var arm = physics_spawn_body(w, box(Vec3f(sin(swing), 2 - cos(swing), 0), Vec3f(0.1, 0.2, 0.1), 1))
    physics_set_orientation(w, arm, Quat.from_axis_angle(Vec3f(0, 0, 1), swing))
    _ = physics_joint_add(bank, JOINT_HINGE, pivot, arm, Vec3f(0, 0, 0), Vec3f(0, 1, 0))
    var before = swing
    var first = Float64(-1)
    var last = Float64(0)
    var periods = 0
    for k in range(60 * 22):
        physics_step(w, bank, DT)
        var p = physics_get_position(w, arm)
        var now = atan2(p.x, 2 - p.y)
        if before > 0 and now <= 0:
            last = (Float64(k) + Float64(before) / Float64(before - now)) / 60.0
            if first < 0:
                first = last
            else:
                periods += 1
        before = now
    # T = 2 pi sqrt((L^2 + k^2) / (g L)) (1 + a^2 / 16), k^2 = (0.1^2 + 0.2^2) / 3
    var expected = 6.283185307179586 * sqrt((1.0 + 0.05 / 3.0) / 9.81) * (1.0 + 0.0025 / 16.0)
    assert_equal(periods, 10)
    assert_almost_equal((last - first) / 10.0, expected, atol=expected * 1e-4)


def test_fast_top_precesses_level() raises:
    # A disk that spins about its arm goes round at m g r / (I spin) and stays at its height.
    for spin in [Float32(50), Float32(200)]:
        var w, bank = rig(-9.81)
        var pivot = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.01, 0.01, 0.01)))
        var top = physics_spawn_body(w, box(Vec3f(1, 0, 0), Vec3f(0.05, 0.5, 0.5), 2))
        _ = physics_joint_add(bank, JOINT_DISTANCE, pivot, top, Vec3f(0, 0, 0), Vec3f(-1, 0, 0), 0.0, 1.0)
        var rate = 9.81 * 2 * body_inv_inertia(w, body_handle_index(top)).x / spin
        physics_set_velocity(w, top, Vec3f(0, 0, -rate))
        physics_set_angular_velocity(w, top, Vec3f(spin, rate, 0))
        var turned = Float32(0)
        var before = Vec3f(1, 0, 0)
        for _ in range(300):
            physics_step(w, bank, DT)
            var p = physics_get_position(w, top)
            turned += atan2(before.cross(p).y, before.dot(p))
            before = p
            assert_true(abs(p.y) < Float32(0.01))
        assert_almost_equal(turned / (5 * rate), Float32(1), atol=2e-3)


def test_still_chain_does_not_stretch() raises:
    for kind in [JOINT_DISTANCE, JOINT_HINGE]:
        var w, bank = rig(-9.81)
        var above = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 10, 0), Vec3f(0.05, 0.05, 0.05)))
        var anchor = Vec3f(0, 0, 0)
        for i in range(10):
            var link = physics_spawn_body(w, box(Vec3f(0, 9.75 - 0.5 * Float32(i), 0), Vec3f(0.05, 0.25, 0.05), 1))
            _ = physics_joint_add(bank, kind, above, link, anchor, Vec3f(0, 0.25, 0))
            above = link
            anchor = Vec3f(0, -0.25, 0)
        for _ in range(600):
            physics_step(w, bank, DT)
        for k in range(10):
            assert_true(_gap(w, bank, k) < Float32(1e-4))
        assert_almost_equal(physics_get_position(w, above).y, Float32(5.25), atol=1e-4)


def test_a_light_chain_carries_a_thousand_times_its_links() raises:
    """100 kg swing on links of 0.1 kg, by every kind of joint, and no anchor leaves its place."""
    for kind in [JOINT_DISTANCE, JOINT_HINGE, JOINT_FIXED]:
        var w, bank = rig(-9.81)
        var last = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0.05, 0), Vec3f(0.05, 0.05, 0.05)))
        for i in range(10):
            var link = physics_spawn_body(w, box(Vec3f(0, -0.2 * Float32(i) - 0.1, 0), Vec3f(0.03, 0.1, 0.03), 0.1))
            _ = physics_joint_add(bank, kind, last, link, Vec3f(0, -0.05 if i == 0 else Float32(-0.1), 0), Vec3f(0, 0.1, 0))
            last = link
        var load = physics_spawn_body(w, box(Vec3f(0, -2.3, 0), Vec3f(0.3, 0.3, 0.3), 100))
        _ = physics_joint_add(bank, kind, last, load, Vec3f(0, -0.1, 0), Vec3f(0, 0.3, 0))
        physics_set_velocity(w, load, Vec3f(3, 0, 0))
        for _ in range(300):
            physics_step(w, bank, DT)
            for k in range(bank.joint_count):
                assert_true(_gap(w, bank, k) < 1e-3)


def test_joints_that_repeat_each_other_share_the_load() raises:
    """A door on two fixed joints that ask for places 1 cm apart settles between them."""
    var w, bank = rig(-9.81)
    var frame = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.05, 1, 0.05)))
    var door = physics_spawn_body(w, box(Vec3f(0.5, 0, 0), Vec3f(0.45, 0.9, 0.02), 20))
    _ = physics_joint_add(bank, JOINT_FIXED, frame, door, Vec3f(0, 0.8, 0), Vec3f(-0.5, 0.8, 0))
    _ = physics_joint_add(bank, JOINT_FIXED, frame, door, Vec3f(0.01, -0.8, 0), Vec3f(-0.5, -0.8, 0))
    for _ in range(300):
        physics_step(w, bank, DT)
    assert_true(physics_get_velocity(w, door).length() < 1e-3)
    assert_almost_equal(_gap(w, bank, 0), _gap(w, bank, 1), atol=1e-3)


def test_fixed_joint_keeps_relative_orientation_under_load() raises:
    var w, bank = rig(-9.81)
    var wall = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 2, 0), Vec3f(0.1, 0.1, 0.1)))
    var beam = physics_spawn_body(w, box(Vec3f(1, 2, 0), Vec3f(0.1, 0.9, 0.1), 1))
    physics_set_orientation(w, beam, Quat.from_axis_angle(Vec3f(0, 0, 1), 1.5707963))
    _ = physics_joint_add(bank, JOINT_FIXED, wall, beam, Vec3f(0.1, 0, 0), Vec3f(0, 0.9, 0))
    for _ in range(600):
        physics_step(w, bank, DT)
    var along = physics_get_orientation(w, beam).rotate_vec3(Vec3f(0, 1, 0))
    assert_almost_equal(along.x, Float32(-1), atol=1e-5)
    assert_almost_equal(physics_get_position(w, beam).y, Float32(2), atol=1e-4)


def test_spring_sag_and_first_dip() raises:
    # stiffness 0.1 is 30 * 0.1 / 0.9 = 3.333 Hz: sag g / w^2 = 22.364 mm, half period 0.15 s
    var w, bank = rig(-9.81)
    var top = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 5, 0), Vec3f(0.1, 0.1, 0.1)))
    var bob = physics_spawn_body(w, box(Vec3f(0, 4, 0), Vec3f(0.1, 0.1, 0.1), 1))
    _ = physics_joint_add(bank, JOINT_DISTANCE, top, bob, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 1.0, 0.1, 0.0)
    var lowest = Float32(4)
    var when = 0
    for k in range(1200):
        physics_step(w, bank, DT)
        var y = physics_get_position(w, bob).y
        if y < lowest:
            lowest = y
            when = k + 1
    assert_almost_equal(4 - physics_get_position(w, bob).y, Float32(0.022364), atol=2e-5)
    assert_equal(when, 9)
    assert_true(4 - lowest > Float32(0.04) and 4 - lowest < Float32(0.0448))


def test_projection_assembles_and_lets_joints_sleep() raises:
    var w, bank = rig(0)
    var wall = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 2, 0), Vec3f(0.1, 0.1, 0.1)))
    var arm = physics_spawn_body(w, box(Vec3f(1, 2, 0), Vec3f(0.2, 0.1, 0.1), 1))
    var k = physics_joint_add(bank, JOINT_HINGE, wall, arm, Vec3f(0, 0, 0), Vec3f(-1, 0, 0))
    physics_solve_joints(w, bank, DT)
    var flags = w.u32_col(w.off_flags)
    var idx = body_handle_index(arm)
    flags[unsafe_offset=idx] |= BODY_FLAG_SLEEPING
    physics_solve_joints(w, bank, DT)
    assert_true(physics_is_sleeping(w, arm))
    w.f32_col(w.off_px)[unsafe_offset=idx] = 1.2
    w.f32_col(w.off_py)[unsafe_offset=idx] = 2.1
    physics_solve_joints(w, bank, DT, 8)
    assert_false(physics_is_sleeping(w, arm))
    assert_true(_gap(w, bank, Int(k)) < Float32(1e-4))


def test_dead_bodies_drop_their_joints_and_free_the_slot() raises:
    var w, bank = rig(0)
    var gone = physics_spawn_body(w, box(Vec3f(2, 0, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var a = physics_spawn_body(w, box(Vec3f(0, 0, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var b = physics_spawn_body(w, box(Vec3f(1, 0, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var z = Vec3f(0, 0, 0)
    for k in range(3):
        assert_equal(physics_joint_add(bank, JOINT_DISTANCE, a, gone if k == 1 else b, z, z, 1.0), Int32(k))
    _ = physics_despawn_body(w, gone)
    physics_step(w, bank, DT)
    assert_equal(bank.joint_count, 3)
    assert_equal(physics_joint_add(bank, JOINT_DISTANCE, a, b, z, z, 1.0), Int32(1))
    assert_equal(physics_joint_add(bank, JOINT_FIXED, a, a, z, z), Int32(-1))
    _ = physics_despawn_body(w, b)
    physics_step(w, bank, DT)
    assert_equal(bank.joint_count, 0)


def test_joined_bodies_do_not_collide() raises:
    # Six links that overlap their neighbours, at rest without gravity
    var w, bank = rig(0)
    var last = physics_spawn_body(w, box(Vec3f(0, 0, 0), Vec3f(0.05, 0.25, 0.05), 1))
    for i in range(1, 6):
        var link = physics_spawn_body(w, box(Vec3f(0, -0.4 * Float32(i), 0), Vec3f(0.05, 0.25, 0.05), 1))
        _ = physics_joint_add(bank, JOINT_DISTANCE, last, link, Vec3f(0, -0.2, 0), Vec3f(0, 0.2, 0))
        last = link
    for _ in range(120):
        physics_step(w, bank, DT)
        assert_equal(w.stats.contact_count, UInt32(0))
    assert_almost_equal(physics_get_position(w, last).y, Float32(-2), atol=1e-4)


def test_rope_opens_from_coincident_anchors() raises:
    var w, bank = rig(0)
    var a = physics_spawn_body(w, box(Vec3f(0, 0, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var b = physics_spawn_body(w, box(Vec3f(0, 0, 0), Vec3f(0.1, 0.1, 0.1), 1))
    _ = physics_joint_add(bank, JOINT_DISTANCE, a, b, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 1.0, 1.0)
    for _ in range(240):
        physics_step(w, bank, DT)
    assert_almost_equal(_gap(w, bank, 0), Float32(1), atol=1e-3)


def test_disabled_joint_wakes_its_bodies() raises:
    var w, bank = rig(-9.81)
    w.sleep_delay_sec = 0.45
    var top = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 5, 0), Vec3f(0.1, 0.1, 0.1)))
    var bob = physics_spawn_body(w, box(Vec3f(0, 4, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var k = physics_joint_add(bank, JOINT_DISTANCE, top, bob, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 1.0, 1.0)
    for _ in range(120):
        physics_step(w, bank, DT)
    assert_true(physics_is_sleeping(w, bob))
    bank.joints()[unsafe_offset=Int(k)].flags = 0
    for _ in range(60):
        physics_step(w, bank, DT)
    # 4 - g / 2
    assert_almost_equal(physics_get_position(w, bob).y, Float32(-0.905), atol=0.1)


def test_a_joint_holds_while_one_end_hits_the_floor() raises:
    """A body that crosses the floor in one step goes back to it, but not without what it is joined to."""
    for speed in [Float32(6), Float32(12), Float32(24)]:
        var w, bank = rig(-9.81)
        _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, -1, 0), Vec3f(10, 1, 10)))
        var shin = physics_spawn_body(w, box(Vec3f(0, 1.3, 0), Vec3f(0.05, 0.2, 0.05), 4))
        var foot = physics_spawn_body(w, box(Vec3f(0, 1.05, 0.05), Vec3f(0.05, 0.04, 0.12), 1))
        _ = physics_joint_add(bank, JOINT_DISTANCE, shin, foot, Vec3f(0, -0.21, 0), Vec3f(0, 0.04, -0.05))
        for body in [shin, foot]:
            physics_set_velocity(w, body, Vec3f(1, -speed, 0))
        for _ in range(60):
            physics_step(w, bank, DT)
            assert_true(_gap(w, bank, 0) < Float32(0.02))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
