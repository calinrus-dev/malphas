"""Character moves whose path is known: stairs, slopes, corners, platforms and low ceilings."""
from std.ffi import external_call
from std.math import cos, inf, isfinite, nan, sin
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from math import Quat, Vec3f
from physics import *

comptime DT: Float32 = 1.0 / 60.0
comptime STEPS: Int = 6
comptime TREAD: Float32 = 0.3
comptime DEGREE: Float32 = 0.017453293
comptime GRAVITY: Float32 = -0.01  # Way down in one tick
comptime UP = Vec3f(0, 1, 0)


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def free(ptr: OpaquePointer[MutUntrackedOrigin], n: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


struct Quads:
    """Quads whose corners run counterclockwise seen from the front."""
    var vertices: List[Vec3f]
    var indices: List[UInt32]

    def __init__(out self):
        self.vertices = List[Vec3f]()
        self.indices = List[UInt32]()

    def add(mut self, a: Vec3f, b: Vec3f, c: Vec3f, d: Vec3f):
        var first = UInt32(len(self.vertices))
        for p in [a, b, c, d]:
            self.vertices.append(p)
        for k in [0, 1, 2, 0, 2, 3]:
            self.indices.append(first + UInt32(k))

    def strip(mut self, p: Vec3f, q: Vec3f):
        """Front to the left of the way from `p` to `q` in the xy plane, 4 m wide."""
        var side = Vec3f(0, 0, 2)
        self.add(p - side, p + side, q + side, q - side)

    def build(self, mut mesh: PhysicsMesh) -> Int32:
        return physics_mesh_build(
            mesh, alloc, free, Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(self.vertices.unsafe_ptr())),
            len(self.vertices), Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(self.indices.unsafe_ptr())),
            len(self.indices) // 3,
        )


def world(floor: Bool = True) raises -> PhysicsWorld:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, alloc, 64), Int32(0))
    if floor:
        _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), UP))
    return w^


def add_stairs(mut w: PhysicsWorld, mut mesh: PhysicsMesh, riser: Float32, count: Int, of_mesh: Bool) raises:
    """Steps from x = 1 on, and 3 m of landing behind the last one."""
    var end = 1 + TREAD * Float32(count) + 3
    if not of_mesh:
        for i in range(count):
            var x = 1 + TREAD * Float32(i)
            var top = riser * Float32(i + 1)
            _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f((x + end) / 2, top / 2, 0), Vec3f((end - x) / 2, top / 2, 2)))
        return
    var quads = Quads()
    for i in range(count):
        var x = 1 + TREAD * Float32(i)
        var top = riser * Float32(i + 1)
        quads.strip(Vec3f(x, top - riser, 0), Vec3f(x, top, 0))
        quads.strip(Vec3f(x, top, 0), Vec3f(end if i == count - 1 else x + TREAD, top, 0))
    assert_equal(quads.build(mesh), Int32(0))
    assert_true(physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0)) != INVALID_BODY)


def slab(mut w: PhysicsWorld, on: Vec3f, turn: Quat, half: Vec3f) -> UInt64:
    """Static box whose top, turned by `turn`, has its middle at `on`."""
    var b = physics_spawn_body(w, BodyDesc.static_box(on - turn.rotate_vec3(Vec3f(0, half.y, 0)), half))
    physics_set_orientation(w, b, turn)
    return b


def foot(cfg: CharacterConfig) -> Float32:
    return cfg.radius + cfg.half_height


def standing(cfg: CharacterConfig, x: Float32, y: Float32 = 0) -> CharacterState:
    return CharacterState(Vec3f(x, y + foot(cfg) + cfg.skin_width, 0), Vec3f(0, 0, 0), 1, UP, INVALID_BODY)


def test_stairs_of_boxes_and_of_triangles_up_and_down() raises:
    var riser = Float32(0.18)
    var cfg = CharacterConfig.humanoid()
    for of_mesh in [False, True]:
        for speed in [Float32(0.0077), Float32(0.01), Float32(0.05), Float32(0.13)]:
            var w = world()
            var mesh = PhysicsMesh.empty()
            add_stairs(w, mesh, riser, STEPS, of_mesh)
            var state = standing(cfg, 0)
            var ticks = Int(4 / speed)
            for way in [Float32(1), Float32(-1)]:
                cfg.snap_down_distance = 0 if way > 0 else 0.35  # Only the way down needs it
                for _ in range(ticks):
                    var before = state.position
                    physics_move_character(w, cfg, state, Vec3f(speed * way, GRAVITY, 0))
                    var moved = state.position - before
                    assert_equal(state.grounded, UInt32(1))
                    assert_true(moved.x * way > speed * 0.45 and moved.x * way < speed - GRAVITY)
                    assert_true(moved.y * way >= -1e-3 and moved.y * way < riser + 0.01)
                    assert_almost_equal(state.position.z, Float32(0), atol=1e-4)
                var top = riser * Float32(STEPS) if way > 0 else Float32(0)
                assert_almost_equal(state.position.y, top + foot(cfg) + cfg.skin_width, atol=2e-3)
            physics_world_destroy(w, free)
            if of_mesh:
                physics_mesh_destroy(mesh, free)


def test_one_long_move_climbs_several_steps() raises:
    var cfg = CharacterConfig.humanoid()
    var w = world()
    var mesh = PhysicsMesh.empty()
    add_stairs(w, mesh, 0.18, 3, False)
    var state = standing(cfg, 0)
    physics_move_character(w, cfg, state, Vec3f(3, GRAVITY, 0))
    assert_almost_equal(state.position.x, Float32(3), atol=0.02)
    assert_almost_equal(state.position.y, 0.54 + foot(cfg) + cfg.skin_width, atol=2e-3)
    physics_world_destroy(w, free)


def test_high_risers_and_low_ceilings_stop_a_step() raises:
    var cfg = CharacterConfig.humanoid()
    var tall = 2 * foot(cfg)
    # Riser, room over the step (0 for open sky), whether it climbs
    var cases = [
        (Float32(0.34), Float32(0), True), (Float32(0.36), Float32(0), False), (Float32(0.5), Float32(0), False),
        (Float32(0.2), tall + 0.05, True), (Float32(0.2), tall - 0.05, False), (Float32(0.2), Float32(1), False),
    ]
    for of_mesh in [False, True]:
        for c in cases:
            var riser, room, climbs = c
            var w = world()
            var mesh = PhysicsMesh.empty()
            add_stairs(w, mesh, riser, 1, of_mesh)
            if room > 0:
                _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(3, riser + room + 0.5, 0), Vec3f(2, 0.5, 2)))
            var state = standing(cfg, 0)
            for _ in range(60):
                physics_move_character(w, cfg, state, Vec3f(0.04, GRAVITY, 0))
                assert_equal(state.grounded, UInt32(1))
            var top = riser if climbs else Float32(0)
            assert_almost_equal(state.position.y, top + foot(cfg) + cfg.skin_width, atol=2e-3)
            assert_true(state.position.x > 1.8 if climbs else state.position.x < 0.75)
            physics_world_destroy(w, free)
            if of_mesh:
                physics_mesh_destroy(mesh, free)


def test_an_acute_corner_holds_without_jitter() raises:
    var cfg = CharacterConfig.humanoid()
    var half_angle = 22.5 * DEGREE
    # Walls that meet at x = 4 with 45 degrees between them. Their fronts look at the axis.
    var a = Vec3f(-sin(half_angle), 0, -cos(half_angle))
    var b = Vec3f(-sin(half_angle), 0, cos(half_angle))
    var tip = Vec3f(4, 0, 0)
    for of_mesh in [False, True]:
        for sideways in [Float32(0), Float32(0.03), Float32(-0.1)]:
            var w = world()
            var mesh = PhysicsMesh.empty()
            if of_mesh:
                var quads = Quads()
                for n in [a, b]:
                    var along = UP.cross(n) * 6
                    quads.add(tip - along, tip + along, tip + along + UP * 4, tip - along + UP * 4)
                assert_equal(quads.build(mesh), Int32(0))
                _ = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0))
            else:
                for n in [a, b]:
                    var wall = physics_spawn_body(w, BodyDesc.static_box(tip - n * 0.1 + UP, Vec3f(6, 2, 0.1)))
                    physics_set_orientation(w, wall, Quat.from_axes(UP.cross(n), UP))
            var state = standing(cfg, 0)
            var settled = Vec3f(0, 0, 0)
            for tick in range(240):
                physics_move_character(w, cfg, state, Vec3f(0.1, GRAVITY, sideways))
                for n in [a, b]:
                    assert_true((state.position - tip).dot(n) - cfg.radius > -1e-3)
                if tick == 119:
                    settled = state.position
            assert_true((state.position - settled).length() < 1e-3)
            assert_almost_equal(state.position.x, 4 - (cfg.radius + cfg.skin_width) / sin(half_angle), atol=0.03)
            assert_equal(state.grounded, UInt32(1))
            physics_world_destroy(w, free)
            if of_mesh:
                physics_mesh_destroy(mesh, free)


def test_steep_slopes_stop_and_ramps_carry() raises:
    var cfg = CharacterConfig.humanoid()
    for angle in [Float32(60), Float32(25)]:
        for sideways in [Float32(0), Float32(0.03)]:
            var w = world()
            _ = slab(w, Vec3f(1, 0, 0), Quat.from_axis_angle(Vec3f(0, 0, 1), angle * DEGREE), Vec3f(8, 0.5, 20))
            var state = standing(cfg, -1)
            for _ in range(120):
                physics_move_character(w, cfg, state, Vec3f(0.05, GRAVITY, sideways))
                assert_equal(state.grounded, UInt32(1))
            if angle > 45:
                assert_almost_equal(state.position.y, foot(cfg) + cfg.skin_width, atol=2e-3)
                assert_almost_equal(state.position.z, sideways * 120, atol=0.02)
            else:
                assert_true(state.position.y > foot(cfg) + 1)
                assert_almost_equal(state.ground_normal.y, cos(angle * DEGREE), atol=1e-4)
            physics_world_destroy(w, free)


def test_a_steep_slope_lets_a_fall_slide_down() raises:
    var cfg = CharacterConfig.humanoid()
    var w = world()
    _ = slab(w, Vec3f(0, 0, 0), Quat.from_axis_angle(Vec3f(0, 0, 1), 60 * DEGREE), Vec3f(8, 0.5, 20))
    var state = CharacterState.at(Vec3f(1, 4, 0))
    for _ in range(300):
        physics_move_character(w, cfg, state, Vec3f(0, -0.05, 0))
    assert_equal(state.grounded, UInt32(1))
    assert_almost_equal(state.position.y, foot(cfg) + cfg.skin_width, atol=2e-3)
    physics_world_destroy(w, free)


def test_snap_follows_a_ramp_down_but_not_a_jump_or_a_cliff() raises:
    var w = world(False)
    var turn = Quat.from_axis_angle(Vec3f(0, 0, 1), -25 * DEGREE)
    _ = slab(w, Vec3f(0, 0, 0), turn, Vec3f(8, 0.5, 2))
    for snap in [Float32(0.3), Float32(0)]:
        var cfg = CharacterConfig.humanoid()
        cfg.snap_down_distance = snap
        var n = turn.rotate_vec3(UP)
        var over = Vec3f(0, cfg.half_height, 0) + n * (cfg.radius + cfg.skin_width)
        var state = CharacterState(turn.rotate_vec3(Vec3f(-5, 0, 0)) + over, Vec3f(0, 0, 0), 1, n, INVALID_BODY)
        var airborne = 0
        for _ in range(30):
            physics_move_character(w, cfg, state, Vec3f(0.25, 0, 0))
            airborne += Int(state.grounded == 0)
            if snap > 0:
                assert_almost_equal((state.position - over).dot(n), Float32(0), atol=1e-3)
        assert_equal(airborne == 0, snap > 0)
        if snap > 0:
            var before = state.position.y
            var jump = state
            physics_move_character(w, cfg, jump, Vec3f(0, 0.2, 0))
            assert_equal(jump.grounded, UInt32(0))
            assert_almost_equal(jump.position.y, before + 0.2, atol=1e-4)
            for _ in range(20):
                physics_move_character(w, cfg, state, Vec3f(0.25, 0, 0))
            assert_equal(state.grounded, UInt32(0))
    physics_world_destroy(w, free)


def test_platforms_carry_what_stands_on_them() raises:
    var cfg = CharacterConfig.humanoid()
    # Velocity and spin. The last one goes down faster than the ground probe reaches in one tick.
    var cases = [
        (Vec3f(1.5, 0, 0.5), Vec3f(0, 0, 0)), (Vec3f(0, 0, 0), Vec3f(0, 1.5, 0)), (Vec3f(1, 1, -1), Vec3f(0, -2, 0)),
        (Vec3f(0.5, -2, 0), Vec3f(0, 1, 0)), (Vec3f(0, -9, 0), Vec3f(0, 0, 0)),
    ]
    for of_mesh in [False, True]:
        for c in cases:
            var velocity, spin = c
            var w = world(False)
            var mesh = PhysicsMesh.empty()
            var lift: UInt64
            if of_mesh:
                var quads = Quads()
                quads.strip(Vec3f(-2, 0.25, 0), Vec3f(2, 0.25, 0))
                assert_equal(quads.build(mesh), Int32(0))
                lift = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), motion_type=BODY_KINEMATIC)
            else:
                lift = physics_spawn_body(w, BodyDesc.kinematic_box(Vec3f(0, 0, 0), Vec3f(2, 0.25, 2)))
            var start = Vec3f(1.2, 0.25 + foot(cfg) + cfg.skin_width, 0.7)
            # A state that names its ground but has no pose of it yet stays where it is
            var state = CharacterState(start, Vec3f(0, 0, 0), 1, UP, lift)
            physics_move_character(w, cfg, state, Vec3f(0, GRAVITY, 0))
            assert_true((state.position - start).length() < 1e-4)
            assert_equal(state.ground_body, lift)
            var pinned = state.position
            physics_set_velocity(w, lift, velocity)
            physics_set_angular_velocity(w, lift, spin)
            for _ in range(120):
                physics_step(w, DT)
                physics_move_character(w, cfg, state, Vec3f(0, GRAVITY, 0))
                assert_equal(state.grounded, UInt32(1))
                assert_equal(state.ground_body, lift)
                var at = state.position - physics_get_position(w, lift)
                var seen = physics_get_orientation(w, lift).conjugate().rotate_vec3(at)
                assert_true((seen - pinned).length() < 2e-3)
            assert_true((physics_get_position(w, lift) - velocity * 2).length() < 0.05)
            physics_world_destroy(w, free)
            if of_mesh:
                physics_mesh_destroy(mesh, free)


def test_a_wall_holds_back_a_carried_character() raises:
    var cfg = CharacterConfig.humanoid()
    var w = world(False)
    var lift = physics_spawn_body(w, BodyDesc.kinematic_box(Vec3f(0, 0, 0), Vec3f(4, 0.25, 2)))
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(1.5, 2, 0), Vec3f(0.1, 1.5, 4)))
    var state = CharacterState.at(Vec3f(0, 0.25 + foot(cfg) + cfg.skin_width, 0))
    physics_move_character(w, cfg, state, Vec3f(0, GRAVITY, 0))
    physics_set_velocity(w, lift, Vec3f(1.5, 0, 0))
    for _ in range(120):
        physics_step(w, DT)
        physics_move_character(w, cfg, state, Vec3f(0, GRAVITY, 0))
        assert_true(state.position.x <= 1.4 - cfg.radius)
    assert_equal(state.ground_body, lift)
    # A platform that is gone carries nobody
    var before = state.position
    assert_true(physics_despawn_body(w, lift))
    physics_move_character(w, cfg, state, Vec3f(0, GRAVITY, 0))
    assert_equal(state.grounded, UInt32(0))
    assert_almost_equal(state.position.y, before.y + GRAVITY, atol=1e-5)
    physics_world_destroy(w, free)


def test_a_low_ceiling_keeps_a_character_crouched() raises:
    var tall = CharacterConfig.humanoid()
    var low = tall
    low.half_height = 0.15
    # A box, a hull and a mesh as the ceiling over x in -1 .. 1, 1.3 m high
    for kind in [SHAPE_BOX, SHAPE_HULL, SHAPE_MESH]:
        var w = world()
        var mesh = PhysicsMesh.empty()
        var hull = PhysicsHull()
        if kind == SHAPE_BOX:
            _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 1.8, 0), Vec3f(1, 0.5, 2)))
        elif kind == SHAPE_HULL:
            var points = List[Vec3f]()
            for k in range(8):
                points.append(Vec3f(Float32(k & 1) * 2 - 1, 1.3 + Float32((k >> 1) & 1), Float32(k >> 2) * 4 - 2))
            var cloud = Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(points.unsafe_ptr()))
            assert_equal(physics_hull_build(hull, cloud, len(points)), Int32(0))
            _ = physics_spawn_hull(w, hull, Vec3f(0, 0, 0), motion_type=BODY_STATIC)
        else:
            var quads = Quads()
            quads.strip(Vec3f(1, 1.3, 0), Vec3f(-1, 1.3, 0))
            assert_equal(quads.build(mesh), Int32(0))
            _ = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0))
        var state = standing(low, 0)
        physics_move_character(w, low, state, Vec3f(0, GRAVITY, 0))
        assert_false(state.can_stand_up(w, low, tall.half_height))
        assert_true(state.can_stand_up(w, low, 0.25))  # 1.2 m still fit
        while state.position.x < 1.3:
            physics_move_character(w, low, state, Vec3f(0.05, GRAVITY, 0))
            assert_false(state.can_stand_up(w, low, tall.half_height))
        for _ in range(4):
            physics_move_character(w, low, state, Vec3f(0.05, GRAVITY, 0))
        assert_true(state.can_stand_up(w, low, tall.half_height))
        state.position.y += tall.half_height - low.half_height
        physics_move_character(w, tall, state, Vec3f(-0.5, GRAVITY, 0))
        assert_equal(state.grounded, UInt32(1))
        assert_almost_equal(state.position.y, foot(tall) + tall.skin_width, atol=1e-3)
        assert_true(state.position.x >= 1 + tall.radius)
        physics_world_destroy(w, free)
        if kind == SHAPE_MESH:
            physics_mesh_destroy(mesh, free)
        _ = hull.vertex_count



def test_character_invalid_config_and_extreme_move() raises:
    var w = world()
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 1.8, 0), Vec3f(2, 0.5, 2)))
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(10, 1, 0), Vec3f(0.5, 2, 2)))
    var low = CharacterConfig.humanoid()
    low.half_height = 0.15
    var state = standing(low, 0)
    assert_false(state.can_stand_up(w, low, nan[DType.float32]()))
    assert_false(state.can_stand_up(w, low, inf[DType.float32]()))
    assert_false(state.can_stand_up(w, low, -inf[DType.float32]()))
    assert_false(state.can_stand_up(w, low, Float32(-1.0)))
    assert_false(state.can_stand_up(w, low, Float32(0.55)))
    assert_true(state.can_stand_up(w, low, Float32(0.15)))

    var steep_cfg = CharacterConfig.humanoid()
    steep_cfg.max_slope_cos = 1.5
    var s_slope = standing(steep_cfg, 5)
    physics_move_character(w, steep_cfg, s_slope, Vec3f(0.1, GRAVITY, 0))
    assert_true(isfinite(s_slope.position.x) and isfinite(s_slope.position.y) and isfinite(s_slope.position.z))
    assert_equal(s_slope.grounded, UInt32(0))

    var neg_skin = CharacterConfig.humanoid()
    neg_skin.skin_width = Float32(-0.5)
    var s_neg = standing(CharacterConfig.humanoid(), 5)
    var before_neg = s_neg.position
    physics_move_character(w, neg_skin, s_neg, Vec3f(0.1, GRAVITY, 0))
    assert_equal(s_neg.position.x, before_neg.x)
    assert_equal(s_neg.position.y, before_neg.y)
    assert_equal(s_neg.position.z, before_neg.z)

    # A 1e20 move must stop at the wall instead of overflowing length() to +inf -> NaN sweep.
    var cfg = CharacterConfig.humanoid()
    for side in [Float32(0), Float32(1.0e20)]:
        var s_wall = standing(cfg, 8)
        physics_move_character(w, cfg, s_wall, Vec3f(Float32(1.0e20), 0, side))
        assert_true(isfinite(s_wall.position.x) and isfinite(s_wall.position.y) and isfinite(s_wall.position.z))
        assert_almost_equal(s_wall.position.x, Float32(9.5) - cfg.radius - cfg.skin_width, atol=1e-3)
        assert_equal(s_wall.grounded, UInt32(1))

    var s_open = standing(cfg, 12)
    physics_move_character(w, cfg, s_open, Vec3f(Float32(1.0e20), 0, 0))
    assert_true(isfinite(s_open.position.x) and isfinite(s_open.position.y) and isfinite(s_open.position.z))
    assert_true(s_open.position.x > Float32(1.0e19))
    physics_world_destroy(w, free)


def test_diagonal_up_under_overhang_and_thin_lip_snap() raises:
    # Overhang ceiling bottom at y=2.0 starting at x=1.0; moving diagonally up must stay underneath.
    var w = world()
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(3.0, 2.5, 0.0), Vec3f(2.0, 0.5, 2.0)))
    var cfg = CharacterConfig.humanoid()
    cfg.step_height = 0.35
    var state = standing(cfg, 0.5)
    for _ in range(12):
        physics_move_character(w, cfg, state, Vec3f(0.2, 0.15, 0.0))
        if state.position.x >= Float32(1.0):
            assert_true(state.position.y <= Float32(2.0) - foot(cfg) + 1e-3)
        assert_true(state.position.y <= Float32(1.2))
        assert_almost_equal(state.position.z, Float32(0.0), atol=1e-4)
    assert_true(state.position.x > Float32(2.0))
    physics_world_destroy(w, free)

    # Grounded snap_down_distance=0.35 descending a two-step staircase with 0.03 m thin lips.
    for of_mesh in [False, True]:
        var ws = world()
        var mesh = PhysicsMesh.empty()
        var riser = Float32(0.18)
        if of_mesh:
            var quads = Quads()
            for i in range(2):
                var x0 = 1 + TREAD * Float32(i)
                var top = riser * Float32(i + 1)
                quads.strip(Vec3f(x0, top - riser, 0), Vec3f(x0, top, 0))
                quads.strip(Vec3f(x0, top, 0), Vec3f(x0 + TREAD, top, 0))
                # 0.03 m thin lip overhanging slightly past each riser face (outward winding)
                quads.strip(Vec3f(x0, top - 0.02, 0), Vec3f(x0 - 0.03, top - 0.02, 0))
                quads.strip(Vec3f(x0 - 0.03, top - 0.02, 0), Vec3f(x0 - 0.03, top, 0))
                quads.strip(Vec3f(x0 - 0.03, top, 0), Vec3f(x0, top, 0))
            assert_equal(quads.build(mesh), Int32(0))
            _ = physics_spawn_mesh(ws, mesh, Vec3f(0, 0, 0))
        else:
            for i in range(2):
                var x0 = 1 + TREAD * Float32(i)
                var top = riser * Float32(i + 1)
                _ = physics_spawn_body(ws, BodyDesc.static_box(Vec3f(x0 + TREAD * 0.5, top * 0.5, 0), Vec3f(TREAD * 0.5, top * 0.5, 2)))
                _ = physics_spawn_body(ws, BodyDesc.static_box(Vec3f(x0 - 0.015, top - 0.01, 0), Vec3f(0.015, 0.01, 2)))
        var scfg = CharacterConfig.humanoid()
        scfg.snap_down_distance = 0.35
        var s = standing(scfg, 1.0 + TREAD * 1.5, riser * 2.0)
        for _ in range(40):
            physics_move_character(ws, scfg, s, Vec3f(-0.04, GRAVITY, 0.0))
            assert_true(isfinite(s.position.x) and isfinite(s.position.y) and isfinite(s.position.z))
            assert_equal(s.grounded, UInt32(1))
            assert_almost_equal(s.position.z, Float32(0.0), atol=1e-4)
        assert_almost_equal(s.position.y, foot(scfg) + scfg.skin_width, atol=2e-3)
        physics_world_destroy(ws, free)
        if of_mesh:
            physics_mesh_destroy(mesh, free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
