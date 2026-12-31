"""Joints against analytic references."""
from std.ffi import external_call
from std.math import atan2, cos, sin, sqrt
from std.memory import OpaquePointer, bitcast
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite

from math import Quat, Vec3f
from physics import *
from physics.joint_strips import CLOSING_COLORS, part_starts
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


def _net_totals(w: PhysicsWorld, ids: List[UInt64]) -> Tuple[Vec3f, Vec3f]:
    var p = Vec3f(0, 0, 0)
    var l = Vec3f(0, 0, 0)
    for i in range(0, len(ids), 2):
        var pair = _totals(w, ids[i], 1 + Float32(i % 3), ids[i + 1], 1 + Float32((i + 1) % 3))
        p = p + pair[0]
        l = l + pair[1]
    return p, l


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
    for late in [False, True]:  # From the start, or once the bob has hung from a rigid joint
        var w, bank = rig(-9.81)
        var top = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 5, 0), Vec3f(0.1, 0.1, 0.1)))
        var bob = physics_spawn_body(w, box(Vec3f(0, 4, 0), Vec3f(0.1, 0.1, 0.1), 1))
        var stiffness = Float32(1.0) if late else Float32(0.1)
        var k = physics_joint_add(bank, JOINT_DISTANCE, top, bob, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 1.0, stiffness, 0.0)
        if late:
            for _ in range(60):
                physics_step(w, bank, DT)
            assert_true(physics_joint_set_spring(bank, k, 0.1, 0.0))
        var lowest = Float32(4)
        var when = 0
        for i in range(1200):
            physics_step(w, bank, DT)
            var y = physics_get_position(w, bob).y
            if y < lowest:
                lowest = y
                when = i + 1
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


def test_a_disabled_or_removed_joint_wakes_its_bodies() raises:
    for removed in [False, True]:
        var w, bank = rig(-9.81)
        w.sleep_delay_sec = 0.45
        var top = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 5, 0), Vec3f(0.1, 0.1, 0.1)))
        var bob = physics_spawn_body(w, box(Vec3f(0, 4, 0), Vec3f(0.1, 0.1, 0.1), 1))
        var k = physics_joint_add(bank, JOINT_DISTANCE, top, bob, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 1.0, 1.0)
        for _ in range(120):
            assert_true(physics_joint_set_spring(bank, k, 1.0, 0.25))  # As it is
            physics_step(w, bank, DT)
        assert_true(physics_is_sleeping(w, bob))
        if removed:
            assert_true(physics_joint_remove(w, bank, k))
            assert_false(physics_joint_remove(w, bank, k))
            assert_equal(bank.joint_count, 0)
        else:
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


def test_loops_conserve_momentum_and_stay_closed() raises:
    """A free net of uneven plates tumbles. Its hinges and rods are solved one by one."""
    for mixed in [False, True]:
        var w, bank = rig(0)
        var ids = List[UInt64]()
        for i in range(36):
            var x = Float32(i % 6)
            var y = Float32(i // 6)
            ids.append(physics_spawn_body(w, box(Vec3f(x, y, 0), Vec3f(0.4, 0.3, 0.05), 1 + Float32(i % 3))))
            physics_set_velocity(w, ids[i], Vec3f(-y, x, 0.5 * x))
            physics_set_angular_velocity(w, ids[i], Vec3f(0, -0.5, 1))
            for side in range(2):
                if (x if side == 0 else y) == 0:
                    continue
                var arm = Vec3f(0.5, 0, 0) if side == 0 else Vec3f(0, 0.5, 0)
                var before = ids[i - 1 if side == 0 else i - 6]
                if mixed and i % 14 == 9:
                    _ = physics_joint_add(bank, JOINT_HINGE, before, ids[i], arm, arm * -1.0, 0.0, 1.0)
                elif mixed and i % 14 == 13:
                    _ = physics_joint_add(bank, JOINT_DISTANCE, before, ids[i], Vec3f(0, 0, 0), Vec3f(0, 0, 0), 1.0, 1.0)
                else:
                    _ = physics_joint_add(bank, JOINT_DISTANCE, before, ids[i], arm, arm * -1.0, 0.0, 1.0)
        var start = _net_totals(w, ids)
        for _ in range(300):
            physics_step(w, bank, DT)
            for k in range(bank.joint_count):
                assert_almost_equal(_gap(w, bank, k), bank.joints()[unsafe_offset=k].rest_length, atol=2e-3)
        var end = _net_totals(w, ids)
        assert_true((end[0] - start[0]).length() < start[0].length() * Float32(1e-4))
        assert_true((end[1] - start[1]).length() < start[1].length() * Float32(1e-3))


def test_springs_of_a_loop_sag_by_their_load() raises:
    """Two bobs hang by springs from a third one, which is held, and the spring between them carries nothing."""
    var w, bank = rig(-9.81)
    var hook = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 6, 0), Vec3f(0.1, 0.1, 0.1)))
    var bobs = List[UInt64]()
    for _ in range(3):
        bobs.append(physics_spawn_body(w, box(Vec3f(0, 5, 0), Vec3f(0.1, 0.1, 0.1), 1)))
    var center = Vec3f(0, 0, 0)
    _ = physics_joint_add(bank, JOINT_DISTANCE, hook, bobs[0], Vec3f(0, -1, 0), center, 0.0, 1.0)
    for i in range(3):
        _ = physics_joint_add(bank, JOINT_DISTANCE, bobs[i], bobs[(i + 1) % 3], center, center, 0.0, 0.1, 0.5)
    for _ in range(600):
        physics_step(w, bank, DT)
    # 3.333 Hz against the reduced mass of 0.5 kg: 2 g / w^2
    for i in range(1, 3):
        assert_almost_equal(5 - physics_get_position(w, bobs[i]).y, Float32(0.044728), atol=5e-5)


@fieldwise_init
struct _JointJob(TrivialRegisterPassable):
    var function: UInt64
    var context: UInt64
    var index: UInt32
    var end: UInt32


def _run_joint_job(arg: UInt64) abi("C") -> UInt64:
    var item = Pointer[_JointJob, MutUntrackedOrigin](unsafe_from_address=Int(arg))[]
    var callback = Pointer(to=item.function).unsafe_bitcast[def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None]()[]
    callback(item.context, item.index, item.end, 0)
    return 0


def _dispatch_8t(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    var list = Array[_JointJob, 16](fill=_JointJob(function, context, 0, 0))
    var ids = Array[UInt64, 16](fill=0)
    var run: def(UInt64) thin abi("C") -> UInt64 = _run_joint_job
    for i in range(Int(items)):
        list[i] = _JointJob(function, context, UInt32(i), UInt32(i + 1))
        var arg = UInt64(Int(Pointer(to=list[i])))
        if i < 7:
            _ = external_call["pthread_create", Int32](
                UInt64(Int(Pointer(to=ids[i]))), UInt64(0), Pointer(to=run).unsafe_bitcast[UInt64]()[], arg
            )
        else:
            _ = _run_joint_job(arg)
    for i in range(min(7, Int(items))):
        _ = external_call["pthread_join", Int32](ids[i], UInt64(0))
    _ = list[0].end


def _finite3(v: Vec3f) -> Bool:
    return (
        v.x == v.x and abs(v.x) <= Float32.max_finite
        and v.y == v.y and abs(v.y) <= Float32.max_finite
        and v.z == v.z and abs(v.z) <= Float32.max_finite
    )


def _finite_q(q: Quat) -> Bool:
    return (
        q.x == q.x and abs(q.x) <= Float32.max_finite
        and q.y == q.y and abs(q.y) <= Float32.max_finite
        and q.z == q.z and abs(q.z) <= Float32.max_finite
        and q.w == q.w and abs(q.w) <= Float32.max_finite
    )


def _build_star_and_tree() -> Tuple[PhysicsWorld, PhysicsJointBank, List[UInt64]]:
    # 17 star joints sharing one dynamic hub + 3 static anchors (closing loops) + 4 tree joints = 24 == joint_cap.
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, alloc, 48)
    w.gravity_y = -9.81
    w.sleep_delay_sec = 1e9
    var bank = PhysicsJointBank.empty()
    _ = physics_joint_bank_init(bank, alloc, 24, 16)
    var ids = List[UInt64]()
    var hub = physics_spawn_body(w, box(Vec3f(0, 6, 0), Vec3f(0.15, 0.15, 0.15), 2))
    ids.append(hub)
    var leaves = List[UInt64]()
    for i in range(8):
        var a = Float32(i) * Float32(6.2831853 / 8.0)
        var pos = Vec3f(cos(a), 6.0 + 0.1 * Float32(i % 3), sin(a))
        var leaf = physics_spawn_body(w, box(pos, Vec3f(0.1, 0.1, 0.1), 1))
        leaves.append(leaf)
        ids.append(leaf)
    # 17 ball joints in cycles sharing the single dynamic hub force >= 17 SIMD tiles.
    for i in range(17):
        var leaf_idx = i % 8
        var a = Float32(leaf_idx) * Float32(6.2831853 / 8.0)
        var off = Vec3f(0.0, 0.04 * Float32(i // 8 - 1), 0.0)
        _ = physics_joint_add(bank, JOINT_DISTANCE, hub, leaves[leaf_idx], off, Vec3f(-cos(a), off.y, -sin(a)), 0.0, 1.0)
    for k in [0, 3, 6]:
        var a = Float32(k) * Float32(6.2831853 / 8.0)
        var anchor = physics_spawn_body(w, BodyDesc.static_box(Vec3f(cos(a) * 1.4, 7.0, sin(a) * 1.4), Vec3f(0.1, 0.1, 0.1)))
        ids.append(anchor)
        _ = physics_joint_add(bank, JOINT_DISTANCE, anchor, leaves[k], Vec3f(0, -1, 0), Vec3f(0, 0, 0), 0.0, 1.0)
    var prev = leaves[1]
    for step in range(4):
        var node = physics_spawn_body(w, box(Vec3f(0.8 + 0.25 * Float32(step), 5.0 - 0.3 * Float32(step), 0.2), Vec3f(0.08, 0.08, 0.08), 0.5))
        ids.append(node)
        var kind = JOINT_HINGE if step == 1 else (JOINT_FIXED if step == 2 else JOINT_DISTANCE)
        _ = physics_joint_add(bank, kind, prev, node, Vec3f(0, -0.1, 0), Vec3f(0, 0.1, 0), 0.0, 1.0)
        prev = node
    return (w^, bank^, ids^)


def _bits(v: Float32) -> UInt32:
    return bitcast[DType.uint32](v)


def test_star_17_and_tree_at_joint_cap_1t_eq_8t() raises:
    var w1, b1, ids1 = _build_star_and_tree()
    var w8, b8, ids8 = _build_star_and_tree()
    assert_equal(b1.joint_count, b1.joint_cap)
    assert_equal(b8.joint_count, b8.joint_cap)
    for _ in range(120):
        physics_step(w1, b1, DT)
        physics_step(w8, b8, DT, _dispatch_8t)
    assert_true(b1.tile_count >= 17)
    assert_equal(b1.tile_count, b8.tile_count)
    assert_equal(b1.single_joints, b8.single_joints)
    for i in range(len(ids1)):
        var p1 = physics_get_position(w1, ids1[i])
        var p8 = physics_get_position(w8, ids8[i])
        var v1 = physics_get_velocity(w1, ids1[i])
        var v8 = physics_get_velocity(w8, ids8[i])
        var o1 = physics_get_orientation(w1, ids1[i])
        var o8 = physics_get_orientation(w8, ids8[i])
        var a1 = physics_get_angular_velocity(w1, ids1[i])
        var a8 = physics_get_angular_velocity(w8, ids8[i])
        assert_true(_finite3(p1) and _finite3(v1) and _finite_q(o1) and _finite3(a1))
        assert_true(_bits(p1.x) == _bits(p8.x) and _bits(p1.y) == _bits(p8.y) and _bits(p1.z) == _bits(p8.z))
        assert_true(_bits(v1.x) == _bits(v8.x) and _bits(v1.y) == _bits(v8.y) and _bits(v1.z) == _bits(v8.z))
        assert_true(_bits(o1.x) == _bits(o8.x) and _bits(o1.y) == _bits(o8.y) and _bits(o1.z) == _bits(o8.z) and _bits(o1.w) == _bits(o8.w))
        assert_true(_bits(a1.x) == _bits(a8.x) and _bits(a1.y) == _bits(a8.y) and _bits(a1.z) == _bits(a8.z))


def _ball(p: Vec3f, r: Float32, m: Float32) -> BodyDesc:
    var d = BodyDesc.dynamic_sphere(p, r, m)
    d.linear_damping = 0.0
    d.angular_damping = 0.0
    return d


def test_a_large_net_falls_with_closed_joints() raises:
    """The net of bench/physics/scenes.c. Its joints by color alone would open by 0.85 mm."""
    var w, bank = rig(-9.81, 1800)
    var ids = List[UInt64]()
    for i in range(900):
        var p = Vec3f(Float32(i % 30), 0, Float32(i // 30))
        ids.append(physics_spawn_body(w, BodyDesc.static_sphere(p, 0.25) if i < 30 else _ball(p, 0.25, 1)))
        if i >= 30:
            _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 30], ids[i], Vec3f(0, 0, 0.5), Vec3f(0, 0, -0.5))
            if i % 30 > 0:
                _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 1], ids[i], Vec3f(0.5, 0, 0), Vec3f(-0.5, 0, 0))
    var worst = Float32(0)
    for _ in range(120):
        physics_step(w, bank, DT)
        for k in range(bank.joint_count):
            worst = max(worst, _gap(w, bank, k))
    assert_true(worst < Float32(0.35e-3), String("worst joint in m: ", worst))


def _spin_net_with_hub() -> Tuple[PhysicsWorld, PhysicsJointBank, List[UInt64]]:
    """A free net of 17 by 19 balls that turns in its plane, and a hub above it that is tied to 41 of them. The first
    of these joints carries the hub and 40 close loops, more than there are colors."""
    var w, bank = rig(0, 800)
    var ids = List[UInt64]()
    var spin = Vec3f(0, 0.3, 0)
    for i in range(324):
        var p = Vec3f(Float32(i % 19) - 9, 0, Float32(i // 19) - 8) if i < 323 else Vec3f(0, 2, 0)
        ids.append(physics_spawn_body(w, _ball(p, 0.25, 1 + Float32(i % 3))))
        physics_set_velocity(w, ids[i], Vec3f(1, 0, 0) + spin.cross(p))
        physics_set_angular_velocity(w, ids[i], spin)
        if i < 323 and i >= 19:
            _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 19], ids[i], Vec3f(0, 0, 0.5), Vec3f(0, 0, -0.5), 0.0, 1.0)
        if i < 323 and i % 19 > 0:
            _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 1], ids[i], Vec3f(0.5, 0, 0), Vec3f(-0.5, 0, 0), 0.0, 1.0)
    for i in range(41):
        var x = i % 7 - 3
        var z = i // 7 - 3
        var arm = Vec3f(Float32(x), -2, Float32(z))
        _ = physics_joint_add(bank, JOINT_DISTANCE, ids[323], ids[(z + 8) * 19 + x + 9], arm, Vec3f(0, 0, 0), 0.0, 1.0)
    return (w^, bank^, ids^)


def test_a_hub_with_more_joints_than_colors_stays_closed() raises:
    var w1, b1, ids = _spin_net_with_hub()
    var w8, b8, ids8 = _spin_net_with_hub()
    assert_equal(len(ids), len(ids8))
    var start = _net_totals(w1, ids)
    var worst = Float32(0)
    var place = String()
    for step in range(120):
        physics_step(w1, b1, DT)
        physics_step(w8, b8, DT, _dispatch_8t)
        for k in range(b1.joint_count):
            var gap = _gap(w1, b1, k)
            if gap > worst:
                worst = gap
                place = String("worst joint in m: ", gap, ", joint ", k, " in step ", step)
    # The hub takes the 29 colors that its balls have left. The other 11 joints that close loops at it are the rest.
    assert_equal(b1.strips, 1)
    assert_equal(b1.seam_colors, CLOSING_COLORS)
    assert_equal(b1.tile_count - Int(part_starts(b1)[unsafe_offset=b1.strips + b1.seam_colors]), 11)
    assert_true(worst < Float32(3e-3), place)
    var end = _net_totals(w1, ids)
    assert_true((end[0] - start[0]).length() < start[0].length() * Float32(1e-4))
    assert_true((end[1] - start[1]).length() < start[1].length() * Float32(1e-3))
    for id in ids:
        for d in [
            physics_get_position(w1, id) - physics_get_position(w8, id),
            physics_get_velocity(w1, id) - physics_get_velocity(w8, id),
            physics_get_angular_velocity(w1, id) - physics_get_angular_velocity(w8, id),
        ]:
            assert_true(d.x == 0 and d.y == 0 and d.z == 0)


def test_a_ring_of_balls_with_one_stiffer_joint_stays_closed() raises:
    """A hinge or a fixed joint among ball joints. The fixed one reads the orientation of the balls in every substep."""
    for kind in [JOINT_HINGE, JOINT_FIXED]:
        var w, bank = rig(0)
        var ids = List[UInt64]()
        var at = List[Vec3f]()
        for i in range(8):
            var a = Float32(i) * Float32(6.2831853 / 8.0)
            at.append(Vec3f(cos(a), sin(a), 0))
            ids.append(physics_spawn_body(w, _ball(at[i], 0.2, 1)))
            var spin = Vec3f(0, 0.5, 2)
            physics_set_velocity(w, ids[i], spin.cross(at[i]) + Vec3f(0, 0, 0.3 if i == 2 else Float32(0)))
            physics_set_angular_velocity(w, ids[i], spin)
        for i in range(8):
            var next = (i + 1) % 8
            var arm = (at[next] - at[i]) * 0.5
            _ = physics_joint_add(bank, kind if i == 0 else JOINT_DISTANCE, ids[i], ids[next], arm, arm * -1.0, 0.0, 1.0)
        for _ in range(300):
            physics_step(w, bank, DT)
            for k in range(8):
                assert_true(_gap(w, bank, k) < Float32(2e-3))
            var qa = physics_get_orientation(w, ids[0])
            var qb = physics_get_orientation(w, ids[1])
            assert_true(qa.rotate_vec3(Vec3f(0, 0, 1)).dot(qb.rotate_vec3(Vec3f(0, 0, 1))) > Float32(0.9999))
            assert_true(kind == JOINT_HINGE or abs(qa.dot(qb)) > Float32(0.9999))


def test_soft_spring_loop_mixed_bodies_and_nonzero_rest_scalar() raises:
    var w, bank = rig(-9.81, 32)
    var bodies = List[UInt64]()
    bodies.append(physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 8, 0), Vec3f(0.15, 0.15, 0.15))))
    for i in range(1, 9):
        var a = Float32(i) * Float32(6.2831853 / 9.0)
        var pos = Vec3f(cos(a) * 1.8, 7.0 + 0.3 * sin(a), 0.2 * cos(2.0 * a))
        var b: UInt64
        if i % 2 == 1:
            var sd = BodyDesc.dynamic_sphere(pos, 0.18, 1.0)
            sd.linear_damping = 0.0
            sd.angular_damping = 0.0
            b = physics_spawn_body(w, sd)
        else:
            b = physics_spawn_body(w, box(pos, Vec3f(0.45, 0.04, 0.04), 1.0))
        physics_set_angular_velocity(w, b, Vec3f(12.0, -9.0 * Float32(1 if i % 2 == 0 else -1), 7.0))
        bodies.append(b)
    _ = physics_joint_add(bank, JOINT_DISTANCE, bodies[0], bodies[1], Vec3f(0, -0.5, 0), Vec3f(0, 0, 0), 0.0, 1.0)
    for i in range(8):
        var b0 = bodies[1 + i]
        var b1 = bodies[1 + ((i + 1) % 8)]
        var arm = Vec3f(0.15, 0, 0) if i % 2 == 0 else Vec3f(0.35, 0, 0)
        _ = physics_joint_add(bank, JOINT_DISTANCE, b0, b1, arm, arm * -1.0, 0.0, 0.25, 0.5)
    for _ in range(300):
        physics_step(w, bank, DT)
    assert_true(bank.tile_count > 0)
    assert_equal(bank.single_joints, 0)
    for i in range(len(bodies)):
        var pos = physics_get_position(w, bodies[i])
        var vel = physics_get_velocity(w, bodies[i])
        var ang = physics_get_angular_velocity(w, bodies[i])
        var q = physics_get_orientation(w, bodies[i])
        assert_true(_finite3(pos) and _finite3(vel) and _finite3(ang) and _finite_q(q))
        var qlen = sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
        assert_true(abs(qlen - Float32(1.0)) < Float32(1e-4))

    # Non-zero rest_length distance joint inside a closed loop stays on the scalar path.
    var ws, bs = rig(-9.81, 16)
    var s0 = physics_spawn_body(ws, BodyDesc.static_box(Vec3f(0, 5, 0), Vec3f(0.1, 0.1, 0.1)))
    var s1 = physics_spawn_body(ws, box(Vec3f(0.0, 4.5, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var s2 = physics_spawn_body(ws, box(Vec3f(0.75, 4.5, 0), Vec3f(0.1, 0.1, 0.1), 1))
    var s3 = physics_spawn_body(ws, box(Vec3f(0.0, 4.0, 0), Vec3f(0.1, 0.1, 0.1), 1))
    _ = physics_joint_add(bs, JOINT_DISTANCE, s0, s1, Vec3f(0, -0.5, 0), Vec3f(0, 0, 0), 0.0, 1.0)
    _ = physics_joint_add(bs, JOINT_DISTANCE, s1, s2, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 0.75, 0.9, 0.25)
    _ = physics_joint_add(bs, JOINT_DISTANCE, s2, s3, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 0.75, 1.0)
    _ = physics_joint_add(bs, JOINT_DISTANCE, s3, s1, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 0.0, 1.0)
    for _ in range(60):
        physics_step(ws, bs, DT)
    assert_true(bs.single_joints >= 1)
    assert_almost_equal(_gap(ws, bs, 1), Float32(0.75), atol=5e-3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
