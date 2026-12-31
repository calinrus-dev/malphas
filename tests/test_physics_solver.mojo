"""Contacts, sleep and continuous collision against analytic values."""
from std.ffi import external_call
from std.math import cos, exp, log, sin, sqrt
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite

from math import Quat, Vec3f
from physics import *
from physics.world import body_inv_inertia, load_vec3

comptime DT: Float32 = 1.0 / 60.0
comptime G: Float32 = 9.81


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def free(ptr: OpaquePointer[MutUntrackedOrigin], n: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


def world(cap: Int = 64, floor: Bool = True, e: Float32 = 0.0, mu: Float32 = 0.6) -> PhysicsWorld:
    """A world without sleep, with a floor plane at y = 0 as body 0."""
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, alloc, cap)
    w.sleep_delay_sec = 1e9
    if floor:
        _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), e, mu))
    return w^


def solid(shape: UInt32, p: Vec3f, r: Float32 = 0.5, m: Float32 = 1.0, e: Float32 = 0.0, mu: Float32 = 0.6) -> BodyDesc:
    """An undamped body `2 r` high."""
    var d = BodyDesc.dynamic_box(p, Vec3f(r, r, r), m, e, mu)
    if shape == SHAPE_SPHERE:
        d = BodyDesc.dynamic_sphere(p, r, m, e, mu)
    elif shape == SHAPE_CAPSULE:
        d = BodyDesc.dynamic_capsule(p, r * 0.5, r * 0.5, m, e, mu)
    d.linear_damping = 0.0
    d.angular_damping = 0.0
    return d


def near(value: Float32, expected: Float32, share: Float32 = 0.01) raises:
    assert_almost_equal(value, expected, atol=Float64(abs(expected) * share))


def steps(mut w: PhysicsWorld, n: Int, dt: Float32 = DT):
    for _ in range(n):
        physics_step(w, dt)


def tilt(p: Vec3f, angle: Float32) -> Vec3f:
    """Point `p` of a slope that falls towards +X, in world axes."""
    return Vec3f(p.x * cos(angle) + p.y * sin(angle), p.y * cos(angle) - p.x * sin(angle), p.z)


def test_rebound_speed_is_restitution_times_impact() raises:
    for shape in [SHAPE_SPHERE, SHAPE_BOX, SHAPE_CAPSULE]:
        for e in [Float32(1.0), Float32(0.5)]:
            for v in [Float32(1), Float32(8)]:
                var w = world(e=e)
                w.gravity_y = 0
                var b = physics_spawn_body(w, solid(shape, Vec3f(0, 0.8, 0), e=e))
                physics_set_velocity(w, b, Vec3f(0, -v, 0))
                steps(w, 40)
                near(physics_get_velocity(w, b).y, e * v)
                physics_world_destroy(w, free)
    # A drop of about 3 m rebounds to e^2 of its height, wherever in a substep it lands
    for e in [Float32(1.0), Float32(0.5)]:
        var w = world(e=e)
        for i in range(40):
            _ = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(Float32(2 * i), 3.5 + 0.001 * Float32(i), 0), e=e))
        var top = Array[Float32, 41](fill=0)
        for k in range(120):
            physics_step(w, DT)
            for i in range(1, 41):
                if k > 48:
                    top[i] = max(top[i], w.f32_col(w.off_py)[unsafe_offset=i] - 0.5)
        for i in range(1, 41):
            near(top[i], (3 + 0.001 * Float32(i - 1)) * e * e)
        physics_world_destroy(w, free)


def test_flat_landing_stays_flat() raises:
    # Nothing in the scene points sideways, so neither may the box
    for e in [Float32(0), Float32(0.35)]:
        var w = world(floor=False)
        _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.5, 0.5, 0.5), e, 0.6))
        var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 1.5, 0), e=e))
        steps(w, 120)
        assert_almost_equal(physics_get_position(w, b).x, Float32(0), atol=1e-5)
        assert_almost_equal(physics_get_position(w, b).z, Float32(0), atol=1e-5)
        assert_almost_equal(abs(physics_get_orientation(w, b).w), Float32(1), atol=1e-6)
        physics_world_destroy(w, free)


def test_slopes_slide_hold_and_roll() raises:
    var angle = Float32(0.4)
    # Friction above tan(0.4) = 0.42 holds a box, below it the box slides
    for mu in [Float32(0.5), Float32(0.2), Float32(0.0)]:
        var w = world(floor=False)
        var n = tilt(Vec3f(0, 1, 0), angle)
        _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), n, 0, mu))
        var b = physics_spawn_body(w, solid(SHAPE_BOX, tilt(Vec3f(0, 0.5, 0), angle), mu=mu))
        physics_set_orientation(w, b, Quat.from_axis_angle(Vec3f(0, 0, 1), -angle))
        var along = tilt(Vec3f(1, 0, 0), angle)
        steps(w, 60)
        var v = physics_get_velocity(w, b).dot(along)
        if mu > Float32(0.42):
            var at = physics_get_position(w, b)
            steps(w, 540)
            assert_true((physics_get_position(w, b) - at).length() < Float32(1e-4))
        else:
            var a = G * (sin(angle) - mu * cos(angle))
            near(v, a)
        physics_world_destroy(w, free)
    var w = world(floor=False)
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), tilt(Vec3f(0, 1, 0), angle), 0, 0.6))
    var ball = physics_spawn_body(w, solid(SHAPE_SPHERE, tilt(Vec3f(0, 0.5, 0), angle)))
    steps(w, 60)
    var v = physics_get_velocity(w, ball).length()
    var expected = Float32(5.0 / 7.0) * G * sin(angle)
    near(v, expected)
    near(physics_get_angular_velocity(w, ball).z, -v / 0.5)
    physics_world_destroy(w, free)


def test_piles_stand_for_ten_seconds() raises:
    # A column of ten, a wall of 10 + 9 + ... + 1, and a light box under one a hundred times heavier
    for kind in range(3):
        var w = world(128)
        var bodies = List[UInt64]()
        if kind == 1:
            for row in range(10):
                for k in range(10 - row):
                    var x = (Float32(k) - Float32(9 - row) * 0.5) * 1.1
                    bodies.append(physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(x, 0.5 + Float32(row), 0))))
        else:
            for k in range(10 if kind == 0 else 2):
                var m = Float32(100) if kind == 2 and k == 1 else Float32(1)
                bodies.append(physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0.5 + Float32(k), 0), m=m)))
        var start = List[Vec3f]()
        for b in bodies:
            start.append(physics_get_position(w, b))
        steps(w, 600)
        # Less than 1 mm per contact between a body and the floor
        for k in range(len(bodies)):
            assert_true((physics_get_position(w, bodies[k]) - start[k]).length() < Float32(0.01))
            assert_true(physics_get_velocity(w, bodies[k]).length() < Float32(1e-3))
        physics_world_destroy(w, free)


def column(count: Int, angle: Float32 = 0, offset: Float32 = 0, kick: Float32 = 0) -> PhysicsWorld:
    """Cubes of 0.5 m on a slab that falls towards +X, each up to `offset` out of line on both axes. The top one starts
    at `kick` m/s. The offsets are those of `noise` in bench/physics/scenes.c."""
    var w = world(floor=False)
    var turn = Quat.from_axis_angle(Vec3f(0, 0, 1), -angle)
    var slab = physics_spawn_body(w, BodyDesc.static_box(tilt(Vec3f(0, -1, 0), angle), Vec3f(100, 1, 100), 0, 0.6))
    physics_set_orientation(w, slab, turn)
    var seed = UInt32(7)
    for i in range(count):
        var out = Array[Float32, 2](fill=0)
        for k in range(2):
            seed = seed * 1664525 + 1013904223
            out[k] = offset * (Float32(Int(seed >> 8)) / 8388608 - 1)
        var p = tilt(Vec3f(0, 0.25 + 0.5 * Float32(i), 0), angle) + Vec3f(out[0], 0, out[1])
        var b = physics_spawn_body(w, solid(SHAPE_BOX, p, 0.25))
        physics_set_orientation(w, b, turn)
        if i == count - 1:
            physics_set_velocity(w, b, Vec3f(kick, 0, 0))
    return w^


def places(w: PhysicsWorld) -> List[Vec3f]:
    var out = List[Vec3f]()
    for i in range(w.high_water):
        out.append(load_vec3(w, w.off_px, w.off_py, w.off_pz, i))
    return out^


def farthest(w: PhysicsWorld, start: List[Vec3f], up: Float32 = 1) -> Float32:
    """How far the worst body is from its start, with `up` times its vertical motion."""
    var most = Float32(0)
    var now = places(w)
    for i in range(len(start)):
        var d = now[i] - start[i]
        most = max(most, Vec3f(d.x, d.y * up, d.z).length())
    return most


def test_columns_of_40_boxes_stand() raises:
    # Straight, out of line, and with a push at the top. On springs of 60 Hz alone more than 19 buckle.
    for offset, kick in [(Float32(0), Float32(0)), (Float32(0.005), Float32(0)), (Float32(0), Float32(0.2))]:
        var w = column(40, offset=offset, kick=kick)
        var start = places(w)
        for _ in range(1200):
            physics_step(w, DT)
            assert_true(farthest(w, start, 0) < Float32(0.25))
        if offset == 0 and kick == 0:
            assert_true(farthest(w, start) <= Float32(0.12))
            assert_true(farthest(w, start, 0) <= Float32(0.005))
        physics_world_destroy(w, free)


def softness(h: Vec3f, x: Float32, z: Float32) -> Float32:
    """Share of the four corners of a face of half sizes `x` and `z` in how far a body of half sizes `h` gives way."""
    return 1 + 3 * z * z / (h.y * h.y + h.z * h.z) + 3 * x * x / (h.x * h.x + h.y * h.y)


def expected_sag(half: List[Vec3f], mass: List[Float32]) -> Float32:
    """How far the top of a column sinks on contact springs of 60 Hz, or 120 Hz against the fixed floor."""
    var w2 = Float32(142122.3)  # (2 pi 60)^2
    var load = Float32(0)
    var sag = Float32(0)
    for i in range(len(half) - 1, -1, -1):
        load += mass[i] * G
        if i == 0:
            sag += load * softness(half[0], half[0].x, half[0].z) / mass[0] / (16 * w2)
            continue
        var x = min(half[i].x, half[i - 1].x)
        var z = min(half[i].z, half[i - 1].z)
        sag += load * (softness(half[i], x, z) / mass[i] + softness(half[i - 1], x, z) / mass[i - 1]) / (4 * w2)
    return sag


def test_uneven_columns_of_40_sag_by_their_springs() raises:
    """Slabs, pillars, cubes and slabs in turn, cubes of 5 kg and 1 kg in turn, 40 kg on cubes of 1 kg, and cube hulls."""
    var w = world(256, floor=False)
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, -1, 0), Vec3f(100, 1, 100), 0, 0.6))
    var cube = Vec3f(0.25, 0.25, 0.25)
    var slab = Vec3f(0.4, 0.1, 0.25)
    var corners = List[Vec3f]()
    for i in range(8):
        corners.append(Vec3f(Float32(0.25) if i & 1 == 0 else Float32(-0.25), Float32(0.25) if i & 2 == 0 else Float32(-0.25), Float32(0.25) if i & 4 == 0 else Float32(-0.25)))
    var hull = PhysicsHull()
    assert_equal(physics_hull_build(hull, Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(corners.unsafe_ptr())), 8), Int32(0))
    var expected = List[Float32]()
    var seed = UInt32(7)
    for kind in range(6):
        var half = List[Vec3f]()
        var mass = List[Float32]()
        var y = Float32(0)
        for i in range(40):
            half.append(slab if kind == 0 or (kind == 2 and i % 2 == 1) else (Vec3f(0.2, 0.4, 0.15) if kind == 1 else cube))
            mass.append(Float32(5) if kind == 3 and i % 2 == 0 else (Float32(40) if kind == 4 and i == 39 else Float32(1)))
            var out = Array[Float32, 2](fill=0)
            for k in range(2):
                seed = seed * 1664525 + 1013904223
                out[k] = 0.005 * (Float32(Int(seed >> 8)) / 8388608 - 1)
            var p = Vec3f(4 * Float32(kind) + out[0], y + half[i].y, out[1])
            y += 2 * half[i].y
            if kind == 5:
                _ = physics_spawn_hull(w, hull, p, mass=1, restitution=0, friction=0.6)
            else:
                var body = BodyDesc.dynamic_box(p, half[i], mass[i], 0, 0.6)
                body.linear_damping = 0
                body.angular_damping = 0
                _ = physics_spawn_body(w, body)
        expected.append(expected_sag(half, mass))
    var start = places(w)
    for _ in range(600):
        physics_step(w, DT)
        assert_true(farthest(w, start, 0) < Float32(0.25))
    var end = places(w)
    for kind in range(6):
        var top = 40 * (kind + 1)
        var sag = start[top].y - end[top].y
        assert_true(
            abs(sag - expected[kind]) < 0.03 * expected[kind], String("column ", kind, " sank ", sag, ", expected ", expected[kind])
        )
    physics_world_destroy(w, free)
    _ = (hull.vertex_count, len(corners))


def test_columns_on_a_slope_fall_past_their_balance() raises:
    # The center of ten boxes leaves their base at 5.7 degrees
    for degrees, seconds in [(3, 20), (7, 2)]:
        var w = column(10, angle=Float32(degrees) * 0.017453293)
        var start = places(w)
        var fell = False
        for _ in range(60 * seconds):
            physics_step(w, DT)
            fell = fell or farthest(w, start, 0) > Float32(0.25)
        assert_equal(fell, degrees == 7)
        physics_world_destroy(w, free)


def test_box_turned_45_degrees_rests_on_a_box() raises:
    var w = world(floor=False)
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.5, 0.5, 0.5), 0, 0.6))
    var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 1.1, 0)))
    var q = Quat.from_yaw(0.7853981)
    physics_set_orientation(w, b, q)
    steps(w, 300)
    assert_almost_equal(physics_get_position(w, b).y, Float32(1), atol=1e-3)
    assert_almost_equal(abs(physics_get_orientation(w, b).dot(q)), Float32(1), atol=1e-5)
    physics_world_destroy(w, free)


def test_fast_bodies_do_not_cross_thin_ones() raises:
    for shape in [SHAPE_SPHERE, SHAPE_BOX, SHAPE_CAPSULE]:
        for target in range(3):
            var w = world(floor=target == 1)
            w.gravity_y = 0
            var dir = Vec3f(0, -1, 0) if target == 1 else Vec3f(1, 0, 0)
            var start = Vec3f(0, 0, 0) - dir * 3.3
            if target == 0:
                _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.005, 5, 5)))
            elif target == 2:
                _ = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0, 0), 0.1, 1000))
            var b = physics_spawn_body(w, solid(shape, start, 0.05))
            if target == 2:
                w.u32_col(w.off_flags)[unsafe_offset=body_handle_index(b)] |= BODY_FLAG_CCD
            physics_set_velocity(w, b, dir * 400)
            physics_step(w, DT)
            assert_equal(w.stats.ccd_hits, UInt32(1))
            steps(w, 5)
            assert_true(physics_get_position(w, b).dot(dir) < Float32(0))
            assert_true(physics_get_velocity(w, b).dot(dir) < Float32(1))
            physics_world_destroy(w, free)
    # Nor while they spin, whatever the pose in which they reach the wall
    for seed in range(150):
        var g = Dice(seed)
        var w = world(floor=False)
        w.gravity_y = 0
        _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(0.01, 5, 5)))
        var p = Vec3f(-2 - g.share(), 0, 0)
        var b = physics_spawn_body(
            w, BodyDesc.dynamic_box(p, Vec3f(0.05, 0.02, 0.1)) if seed % 2 == 0 else BodyDesc.dynamic_capsule(p, 0.03, 0.1)
        )
        physics_set_orientation(w, b, g.turn().normalized())
        physics_set_velocity(w, b, Vec3f(Float32(50 if seed % 4 < 2 else 200), 0, 0))
        physics_set_angular_velocity(w, b, g.vec(30))
        steps(w, 8)
        assert_true(physics_get_position(w, b).x < Float32(0))
        physics_world_destroy(w, free)
    # With the flag, a body stops at what it meets but not at the one it is tied to
    for tied in [False, True]:
        var w = world(floor=False)
        w.gravity_y = 0
        var bank = PhysicsJointBank.empty()
        assert_equal(physics_joint_bank_init(bank, alloc, 4, 64), Int32(0))
        var a = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(-1, 0, 0), 0.1))
        var b = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(0, 0, 0), 0.1, 1000))
        w.u32_col(w.off_flags)[unsafe_offset=body_handle_index(a)] |= BODY_FLAG_CCD
        if tied:
            _ = physics_joint_add(bank, JOINT_DISTANCE, a, b, Vec3f(0, 1, 0), Vec3f(0, 1, 0), stiffness=0, damping=0, rest_length=1)
        physics_set_velocity(w, a, Vec3f(120, 0, 0))
        physics_step(w, bank, DT)
        assert_equal(physics_get_position(w, a).x > Float32(0.5), tied)
        physics_joint_bank_destroy(bank, free)
        physics_world_destroy(w, free)
    # A fast box sliding over flush tiles hits none of their edges
    var w = world(floor=False)
    for k in range(20):
        _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(Float32(k), -0.5, 0), Vec3f(0.5, 0.5, 2), 0, 0))
    var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0.2, 0), 0.2, mu=0))
    physics_set_velocity(w, b, Vec3f(30, 0, 0))
    steps(w, 36)
    assert_almost_equal(physics_get_velocity(w, b).x, Float32(30), atol=1e-2)
    physics_world_destroy(w, free)


def test_losing_the_support_wakes_the_island() raises:
    for mode in range(3):
        var w = world()
        w.sleep_delay_sec = 0.45
        var support = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 1, 0), Vec3f(2, 0.5, 2)))
        var top = support
        for k in range(3):
            top = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 2 + Float32(k), 0)))
        steps(w, 120)
        assert_equal(w.stats.sleeping_count, UInt32(3))
        if mode == 1:
            assert_true(physics_despawn_body(w, support))
        elif mode == 2:
            physics_set_position(w, support, Vec3f(50, 1, 0))
        steps(w, 300)
        assert_almost_equal(physics_get_position(w, top).y, Float32(4.0) if mode == 0 else Float32(2.5), atol=5e-3)
        assert_equal(w.stats.sleeping_count, UInt32(3))
        physics_world_destroy(w, free)


def test_kinematic_bodies_carry_and_push() raises:
    var w = world()
    w.sleep_delay_sec = 0.45
    var lift = physics_spawn_body(w, BodyDesc.kinematic_box(Vec3f(0, 1, 0), Vec3f(2, 0.5, 2), 0, 0.6))
    var rider = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 2, 0)))
    var pusher = physics_spawn_body(w, BodyDesc.kinematic_box(Vec3f(0, 0.5, 10), Vec3f(0.5, 0.4, 0.5), 0, 0.6))
    var pushed = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(1.1, 0.5, 10)))
    steps(w, 60)
    assert_true(physics_is_sleeping(w, rider) and physics_is_sleeping(w, pushed))
    physics_set_velocity(w, lift, Vec3f(1, 0, 0))
    physics_set_velocity(w, pusher, Vec3f(1, 0, 0))
    steps(w, 120)
    assert_almost_equal(physics_get_position(w, lift).x, Float32(2), atol=1e-3)
    assert_almost_equal(physics_get_velocity(w, rider).x, Float32(1), atol=1e-3)
    # The rider slips until friction has brought it to 1 m/s: v^2 / (2 mu g) behind
    assert_almost_equal(physics_get_position(w, rider).x, Float32(2) - 1 / (2 * 0.6 * G), atol=0.02)
    assert_almost_equal(physics_get_position(w, pushed).x, Float32(3), atol=5e-3)
    physics_world_destroy(w, free)


def test_flight_does_not_depend_on_the_step() raises:
    for hz in [30, 60, 144]:
        var w = world(floor=False)
        var b = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(0, 0, 0)))
        physics_set_velocity(w, b, Vec3f(3, 10, 0))
        steps(w, hz, Float32(1) / Float32(hz))
        var p = physics_get_position(w, b)
        assert_almost_equal(p.x, Float32(3), atol=1e-4)
        assert_almost_equal(p.y, 10 - G / 2, atol=1e-4)
        physics_world_destroy(w, free)


def lost_momentum(mut w: PhysicsWorld, n: Int) -> Tuple[Float32, Float32]:
    """Share of the linear momentum, and of the angular one about the origin, that moving cubes lose in `n` steps."""
    var p = Array[Vec3f, 2](fill=Vec3f(0, 0, 0))
    var l = Array[Vec3f, 2](fill=Vec3f(0, 0, 0))
    for when in range(2):
        for i in range(w.high_water):
            var v = load_vec3(w, w.off_vx, w.off_vy, w.off_vz, i) * (1 / w.f32_col(w.off_inv_mass)[unsafe_offset=i])
            var spin = load_vec3(w, w.off_wx, w.off_wy, w.off_wz, i) * (1 / body_inv_inertia(w, i).x)
            p[when] = p[when] + v
            l[when] = l[when] + load_vec3(w, w.off_px, w.off_py, w.off_pz, i).cross(v) + spin
        if when == 0:
            steps(w, n)
    return ((p[1] - p[0]).length() / p[0].length(), (l[1] - l[0]).length() / l[0].length())


def test_free_collision_conserves_momentum() raises:
    var w = world(floor=False)
    w.gravity_y = 0
    var a = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0, 0), 0.5, 2, 0.5))
    var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(2, 0.3, 0.2), 0.4, 1, 0.5))
    physics_set_velocity(w, a, Vec3f(3, 0, 0))
    physics_set_angular_velocity(w, b, Vec3f(1, 2, 0.5))
    var linear, angular = lost_momentum(w, 60)
    assert_true(physics_get_velocity(w, b).x > Float32(2))
    assert_true(linear < Float32(1e-4) and angular < Float32(1e-3))
    physics_world_destroy(w, free)


def test_faces_that_slide_past_each_other_conserve_momentum() raises:
    var w = world(floor=False)
    w.gravity_y = 0
    var a = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0, 0), 0.5, 2))
    var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0.95, 0, 0), 0.4, 1))
    physics_set_velocity(w, a, Vec3f(0.5, 0, 0))
    physics_set_velocity(w, b, Vec3f(0, 0.3, 0))
    var linear, angular = lost_momentum(w, 120)
    assert_true(linear < Float32(1e-4) and angular < Float32(1e-4))
    assert_true(physics_get_velocity(w, b).x > Float32(0.2))  # Else the faces never met
    physics_world_destroy(w, free)


def test_crowded_world_keeps_its_floor_and_repeats() raises:
    # 56 overlapping boxes between four walls, more contacts than a world of 64 bodies stores.
    # The second run starts in the memory the first one left and must end in the same bits.
    var first = List[Vec3f]()
    for run in range(2):
        var w = world()
        for n in [Vec3f(1, 0, 0), Vec3f(-1, 0, 0), Vec3f(0, 0, 1), Vec3f(0, 0, -1)]:
            _ = physics_spawn_body(w, BodyDesc.static_plane(n * -2, n))
        var bodies = List[UInt64]()
        for i in range(56):
            var j = Float32((i // 16) % 2) * 0.1
            bodies.append(physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(
                Float32(i % 4) * 0.85 - 1.3 + j, 0.5 + Float32(i // 16) * 0.85, Float32((i // 4) % 4) * 0.85 - 1.3 + j
            ))))
        physics_step(w, DT)
        assert_true(w.stats.dropped_pairs > 0)
        steps(w, 300)
        for i in range(56):
            var at = physics_get_position(w, bodies[i])
            assert_true(at.y > Float32(0.45))
            if run == 0:
                first.append(at)
            assert_equal((at - first[i]).length(), Float32(0))
        physics_world_destroy(w, free)


def test_solid_block_does_not_move() raises:
    # Every box also meets up to 18 others along an edge or at a corner, where nothing holds it
    var w = world(72)
    var bodies = List[UInt64]()
    var start = List[Vec3f]()
    for i in range(64):
        start.append(Vec3f(Float32(i % 4), 0.5 + Float32(i // 16), Float32((i // 4) % 4)))
        bodies.append(physics_spawn_body(w, solid(SHAPE_BOX, start[i])))
    physics_step(w, DT)
    assert_equal(w.stats.dropped_pairs, UInt32(0))
    steps(w, 300)
    for i in range(64):
        assert_true((physics_get_position(w, bodies[i]) - start[i]).length() < Float32(2e-3))
    physics_world_destroy(w, free)


def test_grazing_boxes_meet_only_under_load() raises:
    # The levels of a stack sink, and each box then overlaps its diagonal neighbors by a sliver that holds nothing
    var w = world()
    for i in range(40):
        _ = physics_spawn_body(
            w, solid(SHAPE_BOX, Vec3f(Float32(i % 2) * 0.5, 0.25 + Float32(i // 4) * 0.5, Float32((i // 2) % 2) * 0.5), 0.25)
        )
    steps(w, 120)
    assert_equal(w.arrays.patch_count, 80)  # Four sides and four bases per level
    physics_world_destroy(w, free)

    # A plank held by 2 mm at each end, on fixed supports and on others that stand on the floor
    for mass in [Float32(0), Float32(5)]:
        w = world()
        for side in [Float32(-1), Float32(1)]:
            var support = solid(SHAPE_BOX, Vec3f(side * 0.998, 0.5, 0), 0.5, max(mass, Float32(1)))
            if mass == 0:
                support.motion_type = BODY_STATIC
            _ = physics_spawn_body(w, support)
        var plank = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 1.5, 0)))
        for _ in range(120):
            physics_step(w, DT)
            assert_almost_equal(physics_get_position(w, plank).y, Float32(1.5), atol=5e-4)
        physics_world_destroy(w, free)

    # A ball between a wall and a box presses the box against a step 3 mm high
    w = world(mu=0)
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(1, -0.497, 0), Vec3f(0.5, 0.5, 0.5), 0, 0))
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(-1.1, 0, 0), Vec3f(1, 0, 0), 0, 0))
    var box = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0.5, 0), m=20, mu=0))
    _ = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(-0.7, 1.35, 0), 0.4, mu=0))
    steps(w, 60)
    for _ in range(120):
        physics_step(w, DT)
        assert_almost_equal(physics_get_position(w, box).x, Float32(0), atol=3e-4)
    physics_world_destroy(w, free)


def test_extreme_state_stays_with_its_body() raises:
    # An impulse past the float range moves neither the plane nor the other bodies
    var w = world()
    var wild = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(0, 0.49, 0)))
    physics_step(w, DT)
    physics_apply_impulse(w, wild, Vec3f(3e38, -3e38, 3e38))
    physics_apply_impulse(w, wild, Vec3f(3e38, -3e38, 3e38))
    physics_step(w, DT)
    var calm = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(20, 1, 0)))
    steps(w, 300)
    assert_almost_equal(physics_get_position(w, calm).y, Float32(0.5), atol=1e-3)
    assert_true(physics_get_position(w, wild).y > Float32(0))

    # The size limit is part of the body contract; bounds past it cost a pair, not the sweep
    var limit = Float32(1e6)
    assert_equal(physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(2 * limit, 1, 1))), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0, -2 * limit, 0), 1)), INVALID_BODY)
    var wide = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 4.5, 0), Vec3f(limit, 0.5, limit)))
    var above = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(3, 5.6, 0)))
    var zero = Float32(0)
    for huge in [Float32(3e38), zero / zero]:
        var odd = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 30, 0), Vec3f(1, 1, 1)))
        w.f32_col(w.off_hx)[unsafe_offset=body_handle_index(odd)] = huge
        physics_set_position(w, odd, Vec3f(0, 30, 0))
        steps(w, 60)
        assert_almost_equal(physics_get_position(w, above).y, Float32(5.5), atol=1e-3)
    assert_true(physics_is_alive(w, wide))

    # A handle from before a reset stays dead
    physics_world_reset(w)
    assert_false(physics_is_alive(w, wild))
    var reborn = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(0, 1, 0)))
    assert_equal(body_handle_index(reborn), 0)
    assert_true(physics_is_alive(w, reborn))
    physics_world_destroy(w, free)


def test_new_contacts_between_steps() raises:
    var w = world()
    var ball = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(0, 0.51, 0)))
    physics_set_velocity(w, ball, Vec3f(0, -2, 0))
    for began in [True, False]:
        physics_step(w, DT)
        assert_equal(w.stats.contact_count, UInt32(1))
        assert_equal(physics_contact_began(w, 0), began)

    physics_world_destroy(w, free)


def test_character_leaves_a_floor_it_starts_in() raises:
    var w = world()
    var cfg = CharacterConfig.humanoid()
    var foot = cfg.radius + cfg.half_height
    for depth in [Float32(0.01), Float32(0.1)]:
        var state = CharacterState.at(Vec3f(0, foot - depth, 0))
        for _ in range(60):
            physics_move_character(w, cfg, state, Vec3f(0, -0.1, 0))
        assert_equal(state.grounded, UInt32(1))
        assert_true(state.position.y >= foot)
    physics_world_destroy(w, free)


def test_embedded_body_leaves_the_floor_before_it_sleeps() raises:
    for depth in [Float32(0.7), Float32(2)]:
        var w = world()
        w.sleep_delay_sec = 0.45
        var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0.5 - depth, 0)))
        steps(w, 600)
        assert_true(physics_is_sleeping(w, b))
        assert_almost_equal(physics_get_position(w, b).y, Float32(0.5), atol=1e-3)
        physics_world_destroy(w, free)


def test_nothing_sleeps_in_the_air() raises:
    """Under weak gravity a thrown pair is slow for a second at the top. Without gravity it may rest there."""
    for g in [Float32(-0.05), Float32(0)]:
        var w = world()
        w.sleep_delay_sec = 0.45
        w.gravity_y = g
        var bank = PhysicsJointBank.empty()
        _ = physics_joint_bank_init(bank, alloc, 16, 16)
        var a = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(0, 1, 0)))
        var b = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(2, 1, 0)))
        _ = physics_joint_add(bank, JOINT_DISTANCE, a, b, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 2)
        if g != 0:
            physics_set_velocity(w, a, Vec3f(0, 0.1, 0))
            physics_set_velocity(w, b, Vec3f(0, 0.1, 0))
        for _ in range(900):
            physics_step(w, bank, DT)
        assert_true(physics_is_sleeping(w, a))
        assert_almost_equal(physics_get_position(w, a).y, Float32(0.5) if g != 0 else Float32(1), atol=2e-3)


def test_trigger_changes_and_new_walls_wake_sleepers() raises:
    for mode in range(3):
        var w = world()
        w.sleep_delay_sec = 0.45
        var wall = BodyDesc.static_box(Vec3f(0.7, 1.5, 0), Vec3f(0.5, 0.5, 0.5))
        var ghost = INVALID_BODY
        if mode == 1:
            ghost = physics_spawn_body(w, wall)
            _ = physics_set_trigger(w, ghost, True)
        var slab = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0.5, 0), Vec3f(2, 0.5, 2)))
        var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 1.5, 0)))
        steps(w, 120)
        assert_true(physics_is_sleeping(w, b))
        if mode == 0:
            _ = physics_set_trigger(w, slab, True)
        elif mode == 1:
            _ = physics_set_trigger(w, ghost, False)
        else:
            _ = physics_spawn_body(w, wall)
        steps(w, 180)
        assert_almost_equal(physics_get_position(w, b).y, Float32(0.5) if mode == 0 else Float32(1.5), atol=2e-3)
        assert_almost_equal(physics_get_position(w, b).x, Float32(0) if mode == 0 else Float32(-0.3), atol=2e-3)
        physics_world_destroy(w, free)


def test_event_names_the_body_of_its_step() raises:
    var w = world()
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bank, alloc, 16, 64), Int32(0))
    var d = solid(SHAPE_SPHERE, Vec3f(0, 0.5, 0))
    d.user_entity_id = 77
    var gone = physics_spawn_body(w, d)
    physics_step(w, DT)
    _ = physics_despawn_body(w, gone)
    d.user_entity_id = 99
    assert_equal(body_handle_index(physics_spawn_body(w, d)), body_handle_index(gone))
    assert_equal(physics_collect_events(w, bank), 1)
    var event = bank.events()[unsafe_offset=0]
    assert_equal(max(event.entity_a, event.entity_b), UInt64(77))
    physics_joint_bank_destroy(bank, free)
    physics_world_destroy(w, free)


def test_limits_hold_at_the_entry_points() raises:
    var w = world()
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bank, alloc, 16, 64), Int32(0))
    assert_equal(physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 1, 0), 1e-6)), INVALID_BODY)
    assert_equal(physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 1, 0), m=1e13)), INVALID_BODY)
    var b = physics_spawn_body(w, solid(SHAPE_BOX, Vec3f(0, 0.5, 0)))
    physics_set_position(w, b, Vec3f(1e20, 0, 0))
    assert_equal(physics_get_position(w, b).x, Float32(0))
    var far = Vec3f(3e38, 0, 0)
    var zero = Vec3f(0, 0, 0)
    assert_equal(physics_joint_add(bank, JOINT_FIXED, b, UInt64(0), far, zero), Int32(-1))
    # The fastest body a step accepts, against the floor
    physics_set_velocity(w, b, Vec3f(1e6, -1e6, 1e6))
    physics_set_angular_velocity(w, b, Vec3f(1e6, 1e6, -1e6))
    steps(w, 10)
    var e = energy(w)
    assert_equal(e, e)
    physics_joint_bank_destroy(bank, free)
    physics_world_destroy(w, free)


struct Dice:
    """A seeded sequence of numbers in [0, 1)."""
    var state: UInt64

    def __init__(out self, seed: Int):
        self.state = UInt64(seed) * 0x9E3779B97F4A7C15 + 0x1234567

    def share(mut self) -> Float32:
        self.state = self.state * 6364136223846793005 + 1442695040888963407
        return Float32(Int((self.state >> 40) & 0xFFFFFF)) / 16777216.0

    def scale(mut self, lo: Float32, hi: Float32) -> Float32:
        """Between `lo` and `hi`, each decade as likely as the next."""
        return lo * exp(self.share() * log(hi / lo))

    def vec(mut self, m: Float32) -> Vec3f:
        return Vec3f(2 * self.share() - 1, 2 * self.share() - 1, 2 * self.share() - 1) * m

    def turn(mut self) -> Quat:
        var v = self.vec(1)
        return Quat(v.x, v.y, v.z, 1)

    def body(mut self, p: Vec3f, thin: Float32) -> BodyDesc:
        """A ball, box or capsule from `thin` to 0.8 m, or a rod 1 m long and `thin` to 3 `thin` wide."""
        var h = Vec3f(self.scale(thin, 0.8), self.scale(thin, 0.8), self.scale(thin, 0.8))
        var m = self.scale(0.1, 10)
        var kind = Int(self.share() * 5)
        if kind > 2:
            h = Vec3f(self.scale(thin, 3 * thin), 0.5, self.scale(thin, 3 * thin))
        var d = BodyDesc.dynamic_box(p, h, m)
        if kind == 0:
            d = BodyDesc.dynamic_sphere(p, h.x, m)
        elif kind % 2 == 1:
            d = BodyDesc.dynamic_capsule(p, h.x, h.y, m)
        d.restitution = max(2 * self.share() - 1, 0)
        d.friction = self.share()
        return d


def energy(w: PhysicsWorld) -> Float64:
    var sum = Float64(0)
    for i in range(w.high_water):
        var inv_m = w.f32_col(w.off_inv_mass)[unsafe_offset=i]
        if inv_m > 0:
            var body = body_handle_make(UInt32(i), w.u32_col(w.off_gen)[unsafe_offset=i])
            var v = physics_get_velocity(w, body)
            var o = physics_get_orientation(w, body).conjugate().rotate_vec3(physics_get_angular_velocity(w, body))
            var inv = body_inv_inertia(w, i)
            var height = -2 * w.gravity_y * physics_get_position(w, body).y
            sum += Float64((v.length_sq() + height) / inv_m + o.x * o.x / inv.x + o.y * o.y / inv.y + o.z * o.z / inv.z)
    return sum / 2


def test_random_impacts_and_chains_never_gain_energy() raises:
    # Five bodies thrown at each other over a floor, or linked and overlapping in free space
    var w = world(floor=False)
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bank, alloc, 16, 64), Int32(0))
    for linked in [False, True]:
        for speed in [Float32(5), Float32(30), Float32(100), Float32(300)]:
            for seed in range(60):
                var g = Dice(seed)
                physics_world_reset(w)
                bank.joint_count = 0
                w.gravity_y = 0 if linked else -G
                if not linked:
                    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
                var last = UInt64(0)
                var end = Vec3f(0, 0, 0)  # Of the last link: in the world, and in its own axes
                var tip = Vec3f(0, 0, 0)
                for i in range(5):
                    var d = g.body(Vec3f(Float32(i % 2) * 2.5, 1.5 + 2.5 * Float32(i // 2), 0), Float32(0.01) if linked else Float32(0.001))
                    var q = g.turn().normalized()
                    var root = g.vec(0.5)
                    if linked:
                        d.pos = end - q.rotate_vec3(root)
                    var b = physics_spawn_body(w, d)
                    physics_set_orientation(w, b, q)
                    _ = physics_set_trigger(w, b, linked)
                    var aim = Vec3f(0, 0, 0) if linked else (Vec3f(1.2, 2.5, 0) - d.pos) * speed
                    physics_set_velocity(w, b, aim + g.vec(speed))
                    physics_set_angular_velocity(w, b, g.vec(speed))
                    if linked and i > 0:
                        _ = physics_joint_add(bank, UInt32(Int(g.share() * 3)), last, b, tip, root, axis=g.vec(1))
                    last = b
                    tip = g.vec(0.5)
                    end = d.pos + q.rotate_vec3(tip)
                var most = energy(w) * 1.01
                for _ in range(120):
                    physics_step(w, bank, DT)
                    if not energy(w) <= most:
                        raise Error(t"linked {linked} speed {speed} seed {seed}: {energy(w)} J of {most} J")
    physics_joint_bank_destroy(bank, free)
    physics_world_destroy(w, free)


def test_blows_pass_along_and_crowds_never_gain_energy() raises:
    # A ball stops at a row of five and the last one leaves with its speed
    var w = world(floor=False)
    w.gravity_y = 0
    for i in range(6):
        var b = physics_spawn_body(w, solid(SHAPE_SPHERE, Vec3f(Float32(i) if i > 0 else -0.5, 0, 0), e=1))
        if i == 0:
            physics_set_velocity(w, b, Vec3f(5, 0, 0))
    steps(w, 30)
    near(w.f32_col(w.off_vx)[unsafe_offset=5], 5)
    assert_almost_equal(energy(w), 12.5, atol=0.1)
    # 27 bodies with little room in a closed box
    for shape in [SHAPE_SPHERE, SHAPE_BOX, SHAPE_CAPSULE]:
        var g = Dice(1)
        physics_world_reset(w)
        w.gravity_y = 0
        for i in range(6):
            var side = Float32(1 - 2 * (i % 2))
            var inward = Vec3f(0, 0, side)
            if i < 4:
                inward = Vec3f(side, 0, 0) if i < 2 else Vec3f(0, side, 0)
            _ = physics_spawn_body(w, BodyDesc.static_plane(inward * -1.6, inward, 1, 0))
        for i in range(27):
            var d = solid(shape, Vec3f(Float32(i % 3 - 1), Float32(i // 3 % 3 - 1), Float32(i // 9 - 1)) * 1.05, e=1)
            d.vel = g.vec(5)
            _ = physics_spawn_body(w, d)
        var most = energy(w) * 1.001
        for _ in range(60):
            physics_step(w, DT)
            assert_true(energy(w) <= most)
    physics_world_destroy(w, free)


def test_subnormal_speeds_end_and_the_caller_keeps_its_own() raises:
    """Operations with them are a hundred times slower. Outside the step they still count."""
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, alloc, 64)
    w.gravity_y = 0
    var b = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0, 0, 0), 0.5, 1))
    physics_set_velocity(w, b, Vec3f(1e-39, 1, 0))
    physics_step(w, 1.0 / 60.0)
    assert_equal(physics_get_velocity(w, b).x, Float32(0))
    assert_true(physics_get_velocity(w, b).y * Float32(1e-39) > 0)
    physics_world_destroy(w, free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
