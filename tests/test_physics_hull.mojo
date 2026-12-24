"""Convex hulls against bodies whose faces, volume and moments are known, and against boxes of their shape."""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_true

from math import Quat, Vec3f
from physics import *
from physics.box_contact import collide_boxes
from physics.contact import ContactSet
from physics.hull import HULL_FLAT, HULL_INVALID, HULL_OK, HULL_VERTICES
from physics.hull_contact import BoxFaces, collide_polyhedra, faces_of


struct Random:
    """SplitMix64."""
    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def between(mut self, lo: Float32, hi: Float32) -> Float32:
        self.state += 0x9E3779B97F4A7C15
        var z = self.state
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        return lo + (hi - lo) * Float32(Float64((z ^ (z >> 31)) >> 11) / Float64(1 << 53))


def build(mut hull: PhysicsHull, cloud: List[Vec3f]) -> Int32:
    var at = Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(cloud.unsafe_ptr()))
    return physics_hull_build(hull, at, len(cloud))


def check(hull: PhysicsHull, cloud: List[Vec3f], slack: Float32) raises:
    """Closed, convex, and around every point of the cloud."""
    assert_equal(hull.vertex_count - hull.edge_count + hull.face_count, 2)
    var back = hull.turn.conjugate()
    for f in range(hull.face_count):
        var n = Vec3f(hull.nx[f], hull.ny[f], hull.nz[f])
        assert_almost_equal(n.length(), Float32(1), atol=1e-6)
        for i in range(len(cloud)):
            assert_true(back.rotate_vec3(cloud[i] - hull.center).dot(n) <= hull.offset[f] + slack)
        var first = Int(hull.first[f])
        var end = Int(hull.first[f + 1])
        assert_true(end - first >= 3)
        for i in range(first, end):
            var a = Int(hull.loop[i])
            var b = Int(hull.loop[i + 1 if i + 1 < end else first])
            var p = Vec3f(hull.x[a], hull.y[a], hull.z[a])
            var side = n.cross(Vec3f(hull.x[b], hull.y[b], hull.z[b]) - p)  # Points into the face
            assert_almost_equal(p.dot(n), hull.offset[f], atol=Float64(slack))
            for j in range(first, end):
                var c = Int(hull.loop[j])
                assert_true((Vec3f(hull.x[c], hull.y[c], hull.z[c]) - p).dot(side) >= -slack)


def test_a_grid_of_points_makes_a_box() raises:
    """With points inside, on the faces and along the edges, placed and turned at will."""
    for turned in [False, True]:
        var q = Quat(0.3, -0.5, 0.2, 0.79).normalized() if turned else Quat.identity()
        var at = Vec3f(3, -20, 7) if turned else Vec3f(0, 0, 0)
        var cloud = List[Vec3f]()
        for i in range(125):
            var p = Vec3f(Float32(i % 5) * 0.5 - 1, Float32(i // 5 % 5) - 2, Float32(i // 25) * 1.5 - 3)
            cloud.append(at + q.rotate_vec3(p))
        var hull = PhysicsHull()
        assert_equal(build(hull, cloud), HULL_OK)
        assert_equal(hull.vertex_count, 8)
        assert_equal(hull.face_count, 6)
        assert_equal(hull.edge_count, 12)
        assert_almost_equal(hull.volume, Float32(48), atol=1e-3)
        assert_true((hull.center - at).length() < 1e-4)
        var i = hull.inertia
        assert_almost_equal(max(i.x, max(i.y, i.z)), Float32(52.0 / 12.0), atol=1e-3)
        assert_almost_equal(min(i.x, min(i.y, i.z)), Float32(20.0 / 12.0), atol=1e-3)
        assert_almost_equal(i.x + i.y + i.z, Float32(112.0 / 12.0), atol=1e-3)
        assert_almost_equal(hull.inner, Float32(1), atol=1e-3)
        check(hull, cloud, 2e-3)


def test_random_clouds_are_wrapped() raises:
    for seed in range(60):
        var r = Random(UInt64(seed))
        var n = [4, 6, 12, 40, 64][seed % 5]
        var cloud = List[Vec3f]()
        for _ in range(n):
            cloud.append(Vec3f(r.between(-1, 1), r.between(-1, 1), r.between(-0.2, 0.2)))
        var hull = PhysicsHull()
        assert_equal(build(hull, cloud), HULL_OK)
        check(hull, cloud, 1.5e-3)


def test_a_sheet_is_wrapped_whole_or_refused() raises:
    """Close to the slack of a face, both sides of a sheet can end on one plane. The hull then stays as it was."""
    var tetrahedron: List[Vec3f] = [Vec3f(0, 0, 0), Vec3f(1, 0, 0), Vec3f(0, 1, 0), Vec3f(0, 0, 1)]
    var refused = 0
    for seed in range(100):
        var r = Random(UInt64(seed))
        var thick = [Float32(7e-5), 3e-4, 1e-3][seed % 3]
        var cloud = List[Vec3f]()
        for _ in range(40):
            cloud.append(Vec3f(r.between(-1, 1), r.between(-1, 1), r.between(-thick, thick)))
        var hull = PhysicsHull()
        assert_equal(build(hull, tetrahedron), HULL_OK)
        var inner = hull.inner
        if build(hull, cloud) != HULL_OK:
            refused += 1
            assert_true(hull.vertex_count == 4 and hull.face_count == 4 and hull.inner == inner)
            continue
        assert_equal(hull.vertex_count - hull.edge_count + hull.face_count, 2)
        assert_true(hull.volume > 0)
        for f in range(hull.face_count):
            assert_true(hull.first[f + 1] - hull.first[f] >= 3)
    assert_true(refused > 0 and refused < 100)


def test_a_rich_ball_keeps_its_size() raises:
    """2000 points on a ball of 1 m leave 64 vertices, and close to its volume and moments."""
    var r = Random(5)
    var cloud = List[Vec3f]()
    while len(cloud) < 2000:
        var p = Vec3f(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1))
        if p.length() > 0.1 and p.length() < 1:
            cloud.append(p.normalized())
    var hull = PhysicsHull()
    assert_equal(build(hull, cloud), HULL_OK)
    assert_equal(hull.vertex_count, HULL_VERTICES)
    assert_true(hull.volume > 0.85 * 4.18879 and hull.volume < 4.18879)
    assert_true(hull.inertia.x > 0.36 and hull.inertia.z < 0.4)


def test_clouds_without_a_volume_are_refused() raises:
    var hull = PhysicsHull()
    var flat = List[Vec3f]()
    for i in range(16):
        flat.append(Vec3f(Float32(i % 4), 2, Float32(i // 4)))
    assert_equal(build(hull, flat), HULL_FLAT)
    assert_equal(build(hull, [Vec3f(1, 1, 1), Vec3f(1, 1, 1), Vec3f(1, 1, 1), Vec3f(1, 1, 1)]), HULL_FLAT)
    assert_equal(build(hull, [Vec3f(0, 0, 0), Vec3f(1, 0, 0), Vec3f(0, 1, 0)]), HULL_INVALID)
    flat[3].x = Float32(1.0) / Float32(0.0)
    assert_equal(build(hull, flat), HULL_INVALID)


def deepest(c: ContactSet) -> Float32:
    var low = c.sep[0]
    for k in range(1, c.count):
        low = min(low, c.sep[k])
    return low


def test_a_box_meets_the_same_as_a_box_or_as_a_polyhedron() raises:
    var r = Random(11)
    var met = 0
    var same = 0
    for _ in range(3000):
        var ha = Vec3f(r.between(0.1, 1), r.between(0.1, 1), r.between(0.1, 1))
        var hb = Vec3f(r.between(0.1, 1), r.between(0.1, 1), r.between(0.1, 1))
        var qa = Quat(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized()
        var qb = Quat(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized()
        var d = Vec3f(r.between(-1.5, 1.5), r.between(-1.5, 1.5), r.between(-1.5, 1.5))
        var want = ContactSet.empty()
        var got = ContactSet.empty()
        collide_boxes(ha, qa, hb, qb, d, 0.05, want)
        var a = BoxFaces(ha)
        var b = BoxFaces(hb)
        collide_polyhedra(a.faces(), qa, b.faces(), qb, d, 0.05, got)
        _ = a.half
        _ = b.half
        if want.count == 0:
            continue  # The boxes leave out some pairs that touch at an edge or a corner
        met += 1
        assert_true(got.count > 0)
        if want.normal.dot(got.normal) > 0.999:
            same += 1
            assert_almost_equal(deepest(want), deepest(got), atol=2e-3)
        for k in range(got.count):
            assert_true(got.sep[k] <= 0.0501)
    assert_true(met > 1200)
    assert_equal(same, met)


def test_no_separating_axis_is_missed() raises:
    """Against every face and every pair of edges of random hulls, without the Gauss map."""
    var r = Random(3)
    var by_edges = 0
    for _ in range(400):
        var clouds = [List[Vec3f](), List[Vec3f]()]
        for c in range(2):
            for _ in range(10):
                clouds[c].append(Vec3f(r.between(-1, 1), r.between(-0.5, 0.5), r.between(-0.7, 0.7)))
        var a = PhysicsHull()
        var b = PhysicsHull()
        assert_equal(build(a, clouds[0]), HULL_OK)
        assert_equal(build(b, clouds[1]), HULL_OK)
        var qa = Quat(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized()
        var qb = Quat(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized()
        var d = Vec3f(r.between(-1.5, 1.5), r.between(-1, 1), r.between(-1, 1))
        var va = List[Vec3f]()
        var vb = List[Vec3f]()
        for i in range(a.vertex_count):
            va.append(qa.rotate_vec3(Vec3f(a.x[i], a.y[i], a.z[i])))
        for i in range(b.vertex_count):
            vb.append(d + qb.rotate_vec3(Vec3f(b.x[i], b.y[i], b.z[i])))
        var axes = List[Vec3f]()
        for f in range(a.face_count):
            axes.append(qa.rotate_vec3(Vec3f(a.nx[f], a.ny[f], a.nz[f])))
        for f in range(b.face_count):
            axes.append(-qb.rotate_vec3(Vec3f(b.nx[f], b.ny[f], b.nz[f])))
        var faces = len(axes)
        for i in range(a.edge_count):
            for j in range(b.edge_count):
                var n = (va[Int(a.edges[i].b)] - va[Int(a.edges[i].a)]).cross(vb[Int(b.edges[j].b)] - vb[Int(b.edges[j].a)])
                if n.length() > 1e-3:
                    axes.append(n.normalized())
                    axes.append(-n.normalized())
        var most = Float32(-1e30)
        var most_face = Float32(-1e30)
        for k in range(len(axes)):
            var hi = Float32(-1e30)
            var lo = Float32(1e30)
            for i in range(len(va)):
                hi = max(hi, va[i].dot(axes[k]))
            for i in range(len(vb)):
                lo = min(lo, vb[i].dot(axes[k]))
            most = max(most, lo - hi)
            if k < faces:
                most_face = max(most_face, lo - hi)
        var got = ContactSet.empty()
        collide_polyhedra(faces_of(a), qa, faces_of(b), qb, d, 0.02, got)
        if most > 0.0201:
            assert_equal(got.count, 0)
        elif most < 0:  # Overlap: along the axis of the least one, up to the preference for faces
            assert_true(got.count > 0)
            var hi = Float32(-1e30)
            var lo = Float32(1e30)
            for i in range(len(va)):
                hi = max(hi, va[i].dot(got.normal))
            for i in range(len(vb)):
                lo = min(lo, vb[i].dot(got.normal))
            assert_almost_equal(lo - hi, most, atol=4e-3)
            assert_true(deepest(got) >= lo - hi - 1e-4 and deepest(got) < 0.02)
            by_edges += Int(most > most_face + 5e-3)
    assert_true(by_edges > 20)


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def prism(sides: Int, radius: Float32, half: Float32) raises -> PhysicsHull:
    """An upright prism over a regular polygon."""
    var cloud = List[Vec3f]()
    for i in range(sides):
        var q = Quat.from_axis_angle(Vec3f(0, 1, 0), 6.2831853 * Float32(i) / Float32(sides))
        for y in [-half, half]:
            cloud.append(q.rotate_vec3(Vec3f(radius, 0, 0)) + Vec3f(0, y, 0))
    var hull = PhysicsHull()
    assert_equal(build(hull, cloud), HULL_OK)
    return hull^


def test_queries_see_a_hull_as_the_box_it_wraps() raises:
    var half = Vec3f(0.7, 0.2, 0.4)
    var cloud = List[Vec3f]()
    for i in range(8):
        cloud.append(Vec3f(half.x if (i & 1) != 0 else -half.x, half.y if (i & 2) != 0 else -half.y, half.z if (i & 4) != 0 else -half.z))
    var hull = PhysicsHull()
    assert_equal(build(hull, cloud), HULL_OK)
    var r = Random(21)
    var hits = 0
    for _ in range(400):
        var q = Quat(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized()
        var a = PhysicsWorld.empty()
        var b = PhysicsWorld.empty()
        assert_equal(physics_world_init(a, alloc, 64), 0)
        assert_equal(physics_world_init(b, alloc, 64), 0)
        physics_set_orientation(a, physics_spawn_body(a, BodyDesc.static_box(Vec3f(1, 2, 3), half)), q)
        _ = physics_spawn_hull(b, hull, Vec3f(1, 2, 3), q, motion_type=BODY_STATIC)
        var start = Vec3f(1, 2, 3) + Vec3f(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized() * 3
        var way = (Vec3f(1, 2, 3) - start + Vec3f(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1))).normalized()
        var ray = physics_raycast(a, start, way, 10)
        var ray2 = physics_raycast(b, start, way, 10)
        assert_equal(ray.hit, ray2.hit)
        assert_almost_equal(ray.distance, ray2.distance, atol=1e-4)
        var cast = physics_spherecast(a, start, way, 0.3, 10)
        var cast2 = physics_spherecast(b, start, way, 0.3, 10)
        assert_equal(cast.hit, cast2.hit)
        assert_almost_equal(cast.distance, cast2.distance, atol=1e-3)
        var sweep = physics_sweep_capsule(a, start, start + way * 6, 0.3, 0.5)
        var sweep2 = physics_sweep_capsule(b, start, start + way * 6, 0.3, 0.5)
        assert_equal(sweep.hit, sweep2.hit)
        assert_almost_equal(sweep.toi, sweep2.toi, atol=2e-4)
        if ray.hit != 0 and sweep.hit != 0:
            hits += 1
            assert_true(ray.normal.dot(ray2.normal) > 0.999)
    assert_true(hits > 100)
    _ = hull.inner


def test_a_fixed_hull_stops_what_it_meets() raises:
    """Off the middle of a wall that is thin along its first axis, where a ball of that size is not."""
    var cloud = List[Vec3f]()
    for i in range(8):
        cloud.append(Vec3f(Float32(i & 1) * 0.2 - 0.1, Float32(i & 2) * 2 - 2, Float32(i & 4) - 2))
    var wall = PhysicsHull()
    assert_equal(build(wall, cloud), HULL_OK)
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, alloc, 64), 0)
    w.gravity_y = 0
    _ = physics_spawn_hull(w, wall, Vec3f(0, 0, 0), motion_type=BODY_STATIC)
    var ball = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(-1, 1.5, 0), 0.2, 1, 0))
    physics_set_velocity(w, ball, Vec3f(3, 0, 0))
    for _ in range(60):
        physics_step(w, 1.0 / 60.0)
    assert_almost_equal(physics_get_position(w, ball).x, Float32(-0.3), atol=1e-2)
    _ = wall.inner


def test_hulls_stand_carry_and_stop() raises:
    """A column of prisms, a ball and a lying capsule on another one, and a prism shot at a thin wall."""
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, alloc, 64), 0)
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0, 0.6))
    var small = prism(8, 0.3, 0.2)
    var table = prism(5, 2, 0.25)
    var column = List[UInt64]()
    for i in range(6):
        column.append(physics_spawn_hull(w, small, Vec3f(0, 0.2 + 0.4 * Float32(i), 0), restitution=0))
    _ = physics_spawn_hull(w, table, Vec3f(10, 0.25, 0), mass=50, restitution=0)
    var ball = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(9.3, 1, 0), 0.2, 1, 0))
    var lying = BodyDesc.dynamic_capsule(Vec3f(10.5, 1, 0), 0.1, 0.4, 1, 0)
    var log = physics_spawn_body(w, lying)
    physics_set_orientation(w, log, Quat.from_axis_angle(Vec3f(1, 0, 0), 1.5707963))
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(30, 1, 0), Vec3f(0.01, 1, 1)))
    var shot = physics_spawn_hull(w, small, Vec3f(20, 1, 0))
    physics_set_velocity(w, shot, Vec3f(200, 0, 0))
    physics_set_angular_velocity(w, shot, Vec3f(5, 9, 3))
    for i in range(600):
        physics_step(w, 1.0 / 60.0)
        assert_true(physics_get_position(w, shot).x < 30 or physics_get_position(w, shot).y < 0.5)
    for i in range(6):
        assert_true((physics_get_position(w, column[i]) - Vec3f(0, 0.2 + 0.4 * Float32(i), 0)).length() < 5e-3)
        assert_true(physics_is_sleeping(w, column[i]))
    assert_almost_equal(physics_get_position(w, ball).y, Float32(0.7), atol=5e-3)
    assert_almost_equal(physics_get_position(w, log).y, Float32(0.6), atol=5e-3)
    _ = small.inner
    _ = table.inner


def test_a_block_of_hulls_keeps_its_shape() raises:
    """Its bodies touch 18 neighbors only along an edge or at a corner."""
    var cloud = List[Vec3f]()
    for i in range(8):
        cloud.append(Vec3f(0.25 if i & 1 else Float32(-0.25), 0.25 if i & 2 else Float32(-0.25), 0.25 if i & 4 else Float32(-0.25)))
    var cube = PhysicsHull()
    assert_equal(build(cube, cloud), HULL_OK)
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, alloc, 65), 0)
    w.sleep_delay_sec = 1e9
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    var bodies = List[UInt64]()
    var places = List[Vec3f]()
    for i in range(64):
        places.append(Vec3f(Float32(i % 4) * 0.5, 0.25 + 0.5 * Float32(i // 16), Float32((i // 4) % 4) * 0.5))
        bodies.append(physics_spawn_hull(w, cube, places[i], restitution=0))
    for _ in range(300):
        physics_step(w, 1.0 / 60.0)
    for i in range(64):
        assert_true((physics_get_position(w, bodies[i]) - places[i]).length() < 0.01)
    _ = cube.vertex_count


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
