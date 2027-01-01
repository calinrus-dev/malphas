"""Piles, fast shots, joint chains and slot churn, checked against geometry and for repeatable bits."""
from std.ffi import external_call
from std.math import cos, floor
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import perf_counter_ns

from math import Quat, Vec3f
from physics import *
from physics.hull import HULL_OK
from physics.mesh import MESH_OK

comptime DT: Float32 = 1.0 / 60.0
comptime QUARTER_TURN: Float32 = 1.5707963

comptime BOWL_CELLS = 24
comptime BOWL_HALF: Float32 = 12
comptime PILE_BODIES = 512
comptime PILE_TICKS = 240
comptime PILE_INNER: Float32 = 0.2  # Radius of the ball inside every shape of the pile


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def filled_alloc[word: UInt64](n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Memory with known contents, so that state read before it is written changes the result."""
    var p = alloc(n, a)
    if p:
        var words = p.value().unsafe_bitcast[UInt64]()
        for i in range(Int(n) // 8):
            words[unsafe_offset=i] = word
    return p


def free(ptr: OpaquePointer[MutUntrackedOrigin], n: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


struct Random:
    """SplitMix64."""
    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next(mut self) -> UInt64:
        self.state += 0x9E3779B97F4A7C15
        var z = self.state
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        return z ^ (z >> 31)

    def between(mut self, lo: Float32, hi: Float32) -> Float32:
        return lo + (hi - lo) * Float32(Float64(self.next() >> 11) / Float64(1 << 53))

    def turn(mut self) -> Quat:
        return Quat(self.between(-1, 1), self.between(-1, 1), self.between(-1, 1), self.between(0.1, 1)).normalized()


def finite(v: Vec3f) -> Bool:
    return v.length_sq() < Float32(1e30)  # False for NaN too


def pose_hash(w: PhysicsWorld, bodies: List[UInt64]) -> UInt64:
    """FNV-1a over the bytes of every position and rotation."""
    var h = UInt64(0xCBF29CE484222325)
    for b in bodies:
        var p = physics_get_position(w, b)
        var q = physics_get_orientation(w, b)
        for value in [p.x, p.y, p.z, q.x, q.y, q.z, q.w]:
            var bits = value.to_bits[DType.uint32]()
            for k in range(4):
                h = (h ^ UInt64((bits >> UInt32(8 * k)) & 0xFF)) * 0x100000001B3
    return h


def cuboctahedron(mut hull: PhysicsHull, r: Float32) -> Int32:
    """12 vertices around a ball of radius r."""
    var cloud = List[Vec3f]()
    for x in [-r, r]:
        for y in [-r, r]:
            cloud.append(Vec3f(x, y, 0))
            cloud.append(Vec3f(0, x, y))
            cloud.append(Vec3f(y, 0, x))
    var rc = physics_hull_build(hull, Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(cloud.unsafe_ptr())), len(cloud))
    _ = len(cloud)
    return rc


def spawn_mixed(mut w: PhysicsWorld, hull: PhysicsHull, i: Int, at: Vec3f, turn: Quat) -> UInt64:
    """A sphere, a box, a capsule or a hull, by `i`, with a ball of PILE_INNER inside."""
    var b: UInt64
    if i % 4 == 0:
        b = physics_spawn_body(w, BodyDesc.dynamic_sphere(at, PILE_INNER, 1, 0.1, 0.6, UInt64(i)))
    elif i % 4 == 1:
        b = physics_spawn_body(w, BodyDesc.dynamic_box(at, Vec3f(0.25, PILE_INNER, 0.3), 2, 0.1, 0.6, UInt64(i)))
    elif i % 4 == 2:
        b = physics_spawn_body(w, BodyDesc.dynamic_capsule(at, PILE_INNER, 0.15, 1.5, 0.1, 0.6, UInt64(i)))
    else:
        return physics_spawn_hull(w, hull, at, turn, 1.5, 0.1, 0.6, user_entity_id=UInt64(i))
    physics_set_orientation(w, b, turn)
    return b


struct Sheet:
    """A square grid of triangles over y = curve (x^2 + z^2), whose faces look up."""
    var cells: Int
    var half: Float32
    var curve: Float32

    def __init__(out self, cells: Int, half: Float32, curve: Float32):
        self.cells = cells
        self.half = half
        self.curve = curve

    def corner(self, i: Int, k: Int) -> Vec3f:
        var x = self.half * (2 * Float32(i) / Float32(self.cells) - 1)
        var z = self.half * (2 * Float32(k) / Float32(self.cells) - 1)
        return Vec3f(x, self.curve * (x * x + z * z), z)

    def build(self, mut mesh: PhysicsMesh) -> Int32:
        var n = self.cells + 1
        var vertices = List[Vec3f]()
        var indices = List[UInt32]()
        for i in range(n):
            for k in range(n):
                vertices.append(self.corner(i, k))
        for i in range(self.cells):
            for k in range(self.cells):
                var a = i * n + k
                for v in [a, a + 1, a + n + 1, a, a + n + 1, a + n]:
                    indices.append(UInt32(v))
        var rc = physics_mesh_build(
            mesh, alloc, free, Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(vertices.unsafe_ptr())), len(vertices),
            Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(indices.unsafe_ptr())), len(indices) // 3,
        )
        _ = len(vertices)
        _ = len(indices)
        return rc

    def height(self, x: Float32, z: Float32) -> Float32:
        """Height of the triangle over (x, z), not of the curve."""
        var u = (x / self.half + 1) * 0.5 * Float32(self.cells)
        var v = (z / self.half + 1) * 0.5 * Float32(self.cells)
        var i = min(max(Int(floor(u)), 0), self.cells - 1)
        var k = min(max(Int(floor(v)), 0), self.cells - 1)
        var fu = u - Float32(i)
        var fv = v - Float32(k)
        var a = self.corner(i, k).y
        var c = self.corner(i + 1, k + 1).y
        if fv > fu:
            var b = self.corner(i, k + 1).y
            return a + fv * (b - a) + fu * (c - b)
        var d = self.corner(i + 1, k).y
        return a + fu * (d - a) + fv * (c - d)


def run_pile(
    bowl: Sheet, mesh: PhysicsMesh, hull: PhysicsHull, memory: PhysicsAllocFn, mut hashes: List[UInt64]
) raises:
    """Drops the pile, checks it at every tick and appends the hash of its poses at each."""
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, memory, PILE_BODIES + 1), 0)
    assert_true(physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), restitution=0.1, friction=0.6) != INVALID_BODY)
    var r = Random(17)
    var bodies = List[UInt64]()
    for i in range(PILE_BODIES):
        var at = Vec3f(Float32(i % 8) - 3.5, 1.5 + 0.8 * Float32(i // 64), Float32((i // 8) % 8) - 3.5)
        # The shift gives every column all four shapes
        bodies.append(spawn_mixed(w, hull, i + i // 8 + i // 64, at, r.turn()))
        assert_true(bodies[i] != INVALID_BODY)
    var spent = UInt64(0)
    var slowest = UInt64(0)
    var energy = Float32(0)
    var slow = 0
    for _ in range(PILE_TICKS):
        var start = perf_counter_ns()
        physics_step(w, DT)
        var took = UInt64(perf_counter_ns() - start)
        spent += took
        slowest = max(slowest, took)
        assert_equal(w.stats.dropped_pairs, 0)
        energy = 0
        slow = 0
        for b in bodies:
            var p = physics_get_position(w, b)
            var v = physics_get_velocity(w, b)
            var q = physics_get_orientation(w, b)
            assert_true(finite(p) and finite(v) and finite(physics_get_angular_velocity(w, b)))
            assert_true(abs(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w - 1) < 1e-3)
            assert_true(max(abs(p.x), abs(p.z)) < BOWL_HALF)
            assert_true(p.y - bowl.height(p.x, p.z) > 0.9 * PILE_INNER)
            energy += 0.5 * v.length_sq()
            slow += Int(v.length() < 0.1)
        hashes.append(pose_hash(w, bodies))
    # Spheres roll on in the gaps of the pile and keep its island awake, so only bodies apart from it sleep by now
    print(
        "pile: hash", hex(hashes[PILE_TICKS - 1]), "ms/tick mean", Float64(spent) / Float64(PILE_TICKS) / 1e6,
        "max", Float64(slowest) / 1e6, "J/kg", energy, "slow", slow, "asleep", w.stats.sleeping_count,
    )
    assert_true(energy < 0.01 * PILE_BODIES)
    assert_true(slow > PILE_BODIES * 9 // 10)
    assert_true(w.stats.sleeping_count > 0)
    physics_world_destroy(w, free)


def test_a_mixed_pile_settles_in_a_mesh_bowl_with_the_same_bits() raises:
    var bowl = Sheet(BOWL_CELLS, BOWL_HALF, 0.04)
    var mesh = PhysicsMesh.empty()
    assert_equal(bowl.build(mesh), MESH_OK)
    var hull = PhysicsHull()
    assert_equal(cuboctahedron(hull, PILE_INNER), HULL_OK)
    var first = List[UInt64]()
    var second = List[UInt64]()
    run_pile(bowl, mesh, hull, filled_alloc[0], first)
    run_pile(bowl, mesh, hull, filled_alloc[0xA5A5A5A5A5A5A5A5], second)
    for tick in range(PILE_TICKS):
        assert_equal(first[tick], second[tick])
    _ = hull.vertex_count
    physics_mesh_destroy(mesh, free)


def test_shots_at_200_m_s_stop_at_thin_walls() raises:
    """A shot covers 3.3 m a step. The box wall is 2 cm thick and the mesh wall has no thickness."""
    var sheet = Sheet(8, 20, 0)
    var mesh = PhysicsMesh.empty()
    assert_equal(sheet.build(mesh), MESH_OK)
    var hull = PhysicsHull()
    assert_equal(cuboctahedron(hull, PILE_INNER), HULL_OK)
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, alloc, 64), 0)
    w.gravity_y = 0
    var walls = [
        physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, -30), Vec3f(0.01, 20, 20), 0, 0.5)),
        physics_spawn_mesh(w, mesh, Vec3f(0, 0, 30), Quat.from_axis_angle(Vec3f(0, 0, 1), QUARTER_TURN), restitution=0),
    ]
    var r = Random(23)
    var shots = List[UInt64]()
    var struck = List[Bool](length=32, fill=False)
    for i in range(32):
        # Every shot meets its wall at another share of a step, up to 25 degrees off the normal
        var goal = Vec3f(0, 4 * Float32(i // 2 % 4) - 6, (30 if i % 2 == 1 else Float32(-30)) + 4 * Float32(i // 8) - 6)
        var way = Vec3f(1, r.between(-0.3, 0.3), r.between(-0.3, 0.3)).normalized()
        shots.append(spawn_mixed(w, hull, i // 2 + i // 8, goal - way * r.between(8, 20), r.turn()))
        physics_set_velocity(w, shots[i], way * 200)
    for _ in range(12):
        physics_step(w, DT)
        for k in range(Int(w.stats.contact_count)):
            var contact = w.contacts_ptr()[unsafe_offset=k]
            for i in range(32):
                var shot = body_handle_index(shots[i])
                var wall = body_handle_index(walls[i % 2])
                var a = Int(contact.body_a)
                var b = Int(contact.body_b)
                struck[i] = struck[i] or (a == shot and b == wall) or (a == wall and b == shot)
        for shot in shots:
            assert_true(physics_get_position(w, shot).x < 0)
    for i in range(32):
        assert_true(struck[i])
        assert_true(physics_get_velocity(w, shots[i]).x < 1)
    physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)
    _ = hull.vertex_count


def test_a_chain_of_hinges_and_cones_survives_a_fall_and_a_strike() raises:
    comptime LINKS = 8
    comptime SWING: Float32 = 0.6
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, alloc, 64), 0)
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bank, alloc, 16, 16), 0)
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    var tilt = Quat.from_axis_angle(Vec3f(0, 0, 1), 0.5)
    var end = Vec3f(0.2, 0, 0)
    var links = List[UInt64]()
    for i in range(LINKS):
        var at = Vec3f(0, 3, 0) + tilt.rotate_vec3(Vec3f(0.4 * Float32(i) - 1.4, 0, 0))
        links.append(physics_spawn_body(w, BodyDesc.dynamic_box(at, Vec3f(0.17, 0.06, 0.06), 1, 0.1, 0.6)))
        physics_set_orientation(w, links[i], tilt)
    for i in range(LINKS - 1):
        if i % 2 == 0:
            assert_equal(physics_joint_add(bank, JOINT_HINGE, links[i], links[i + 1], end, -end, axis=Vec3f(0, 0, 1)), Int32(i))
        else:
            assert_equal(physics_joint_add(bank, JOINT_DISTANCE, links[i], links[i + 1], end, -end, axis=Vec3f(1, 0, 0)), Int32(i))
            assert_true(physics_joint_set_cone(bank, Int32(i), SWING))
    var hit = False
    var gap = Float32(0)
    var spin = Float32(0)
    var hinge = Float32(1)
    var cone = Float32(1)
    for tick in range(240):
        if tick == 100:
            var middle = physics_get_position(w, links[3])
            var ball = physics_spawn_body(w, BodyDesc.dynamic_sphere(middle + Vec3f(0, 0.1, 2), 0.15, 4, 0.1, 0.5))
            physics_set_velocity(w, ball, Vec3f(0, 0, -15))
        physics_step(w, bank, DT)
        for link in links:
            var p = physics_get_position(w, link)
            var turning = physics_get_angular_velocity(w, link)
            assert_true(finite(p) and finite(turning) and finite(physics_get_velocity(w, link)))
            assert_true(p.y > 0.04 and p.length() < 15)
            spin = max(spin, turning.length())
            hit = hit or (tick >= 100 and abs(physics_get_velocity(w, link).z) > 2)
        for i in range(LINKS - 1):
            var qa = physics_get_orientation(w, links[i])
            var qb = physics_get_orientation(w, links[i + 1])
            var a = physics_get_position(w, links[i]) + qa.rotate_vec3(end)
            var b = physics_get_position(w, links[i + 1]) - qb.rotate_vec3(end)
            gap = max(gap, (a - b).length())
            if i % 2 == 0:
                hinge = min(hinge, qa.rotate_vec3(Vec3f(0, 0, 1)).dot(qb.rotate_vec3(Vec3f(0, 0, 1))))
            else:
                cone = min(cone, qa.rotate_vec3(Vec3f(1, 0, 0)).dot(qb.rotate_vec3(Vec3f(1, 0, 0))))
    var rest = Float32(0)
    for link in links:
        rest = max(rest, physics_get_velocity(w, link).length())
    assert_true(hit)
    assert_true(gap < 1e-3)
    assert_true(spin < 100)
    assert_true(hinge > 0.9999)
    assert_true(cone > cos(SWING + 0.02))
    assert_true(rest < 0.05)
    physics_joint_bank_destroy(bank, free)
    physics_world_destroy(w, free)


def test_slot_churn_leaves_no_trace_of_removed_bodies() raises:
    comptime WAVES = 40
    comptime WAVE = 50
    comptime CAPACITY = 128
    var hull = PhysicsHull()
    assert_equal(cuboctahedron(hull, PILE_INNER), HULL_OK)
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, alloc, CAPACITY), 0)
    var ground = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    var r = Random(31)
    var live = List[UInt64]()
    var retired = List[UInt64]()
    var found = Array[UInt64, CAPACITY](fill=0)
    var out = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(found.unsafe_ptr()))
    for wave in range(WAVES + 2):
        # The bodies of two waves live at a time. The last two rounds only remove
        if wave >= 2:
            for _ in range(WAVE):
                var k = Int(r.next() % UInt64(len(live)))
                var gone = live[k]
                live[k] = live[len(live) - 1]
                _ = live.pop()
                assert_true(physics_despawn_body(w, gone))
                retired.append(gone)
        if wave < WAVES:
            for i in range(WAVE):
                var at = Vec3f(r.between(-4, 4), r.between(0.5, 4), r.between(-4, 4))
                live.append(spawn_mixed(w, hull, wave + i, at, r.turn()))
                assert_true(live[len(live) - 1] != INVALID_BODY)
        assert_equal(w.body_count, len(live) + 1)
        assert_true(w.high_water <= 2 * WAVE + 1)

        var before = pose_hash(w, live)
        for gone in retired:
            assert_false(physics_is_alive(w, gone))
            assert_false(physics_despawn_body(w, gone))
            physics_set_position(w, gone, Vec3f(0, 50, 0))
            physics_set_velocity(w, gone, Vec3f(0, 1e4, 0))
        assert_equal(pose_hash(w, live), before)
        for b in live:
            assert_true(physics_get_velocity(w, b).y < 1e3)

        for _ in range(6):
            physics_step(w, DT)
            assert_equal(w.stats.dropped_pairs, 0)
            for k in range(Int(w.stats.contact_count)):
                var contact = w.contacts_ptr()[unsafe_offset=k]
                for i in [contact.body_a, contact.body_b]:
                    assert_true(w.flags_span()[Int(i)] & BODY_FLAG_ALIVE != 0)

        # The big sphere reaches every body. Overlaps leave out planes
        var count = physics_overlap_sphere(w, Vec3f(0, 0, 0), 1000, out, CAPACITY)
        assert_equal(count, len(live))
        for i in range(count):
            assert_true(found[i] in live)
            for k in range(i):
                assert_true(found[i] != found[k])
        for b in live:
            var p = physics_get_position(w, b)
            count = physics_overlap_sphere(w, p, 0.01, out, CAPACITY)
            var itself = False
            for i in range(count):
                assert_true(found[i] in live)
                itself = itself or found[i] == b
            assert_true(itself)
            var ray = physics_raycast(w, Vec3f(p.x, 100, p.z), Vec3f(0, -1, 0), 200)
            assert_true(ray.body_handle in live)
            assert_true(ray.point.y > p.y)
    assert_equal(len(retired), WAVES * WAVE)
    assert_equal(w.body_count, 1)
    assert_equal(w.stats.contact_count, 0)
    for _ in range(100):
        var ray = physics_raycast(w, Vec3f(r.between(-5, 5), 100, r.between(-5, 5)), Vec3f(0, -1, 0), 200)
        assert_equal(ray.body_handle, ground)
    physics_world_destroy(w, free)
    _ = hull.vertex_count


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
