"""Static meshes against a search over all their triangles, edges whose bend is known, and bodies on them."""
from std.ffi import external_call
from std.math import cos, sin
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from math import Quat, Vec3f
from physics import *
from physics.contact import ContactSet
from physics.narrowphase import collide_bodies
from physics.mesh import EDGE_BENDS, EDGE_PLACE, MESH_INVALID, MESH_OK, MeshTriangle, NO_TRIANGLE, NearTriangles, TrianglesOnWay

comptime DT: Float32 = 1.0 / 60.0


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def free(ptr: OpaquePointer[MutUntrackedOrigin], n: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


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

    def point(mut self, size: Float32) -> Vec3f:
        return Vec3f(self.between(-size, size), self.between(-size, size), self.between(-size, size))


struct Soup:
    """Vertices, and three indices for each triangle."""
    var vertices: List[Vec3f]
    var indices: List[UInt32]

    def __init__(out self):
        self.vertices = List[Vec3f]()
        self.indices = List[UInt32]()

    def add(mut self, a: Vec3f, b: Vec3f, c: Vec3f):
        """A triangle with vertices of its own."""
        for p in [a, b, c]:
            self.indices.append(UInt32(len(self.vertices)))
            self.vertices.append(p)

    def build(self, mut mesh: PhysicsMesh) -> Int32:
        return physics_mesh_build(
            mesh, alloc, free, Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(self.vertices.unsafe_ptr())), len(self.vertices),
            Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(self.indices.unsafe_ptr())), len(self.indices) // 3,
        )


def box_of(t: MeshTriangle) -> Tuple[Vec3f, Vec3f]:
    return (
        Vec3f(min(t.a.x, min(t.b.x, t.c.x)), min(t.a.y, min(t.b.y, t.c.y)), min(t.a.z, min(t.b.z, t.c.z))),
        Vec3f(max(t.a.x, max(t.b.x, t.c.x)), max(t.a.y, max(t.b.y, t.c.y)), max(t.a.z, max(t.b.z, t.c.z))),
    )


def test_rays_along_the_axes_stop_at_the_rims_of_a_cube() raises:
    var soup = Soup()
    for axis in range(3):
        for end in [Float32(-1), Float32(1)]:
            var p = Array[Vec3f, 4](fill=Vec3f(0, 0, 0))
            for i in range(4):
                p[i] = turned(Vec3f(Float32(Int(i == 1 or i == 2) * 2 - 1), Float32(Int(i > 1) * 2 - 1), end), axis)
            soup.add(p[0], p[1], p[2])
            soup.add(p[0], p[2], p[3])
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    for axis in range(3):
        for end in [Float32(-1), Float32(1)]:
            for i in range(25):
                var from_ = turned(Vec3f(Float32(i % 5 - 2) / 2, Float32(i // 5 - 2) / 2, -3 * end), axis)
                assert_almost_equal(physics_mesh_raycast(mesh, from_, turned(Vec3f(0, 0, end), axis), 9).distance, 2)


def turned(p: Vec3f, axis: Int) -> Vec3f:
    return p if axis == 0 else (Vec3f(p.y, p.z, p.x) if axis == 1 else Vec3f(p.z, p.x, p.y))


def test_the_tree_finds_what_a_search_over_all_finds() raises:
    var r = Random(3)
    var hits = 0
    for count in [1, 2, 7, 8, 9, 63, 65, 700]:
        var soup = Soup()
        var list = List[TriMeshTriangle]()
        for _ in range(count):
            var at = r.point(3)
            var a = at + r.point(1); var b = at + r.point(1); var c = at + r.point(1)
            soup.add(a, b, c)
            list.append(TriMeshTriangle(a, b, c))
        var mesh = PhysicsMesh.empty()
        assert_equal(soup.build(mesh), MESH_OK)
        assert_equal(mesh.triangle_count, count)
        var all = Pointer[TriMeshTriangle, ImmAnyOrigin](unsafe_from_address=Int(list.unsafe_ptr()))
        for _ in range(300):
            var from_ = r.point(5)
            var way = r.point(1)
            var want = physics_trimesh_raycast(all, count, from_, way, 12)
            var got = physics_mesh_raycast(mesh, from_, way, 12)
            assert_equal(got.hit, want.hit)
            assert_equal(got.body_handle, want.body_handle)
            assert_almost_equal(got.distance, want.distance, atol=1e-5)
            hits += Int(got.hit)
        for _ in range(100):
            var lo = r.point(6)
            var hi = lo + r.point(1) + Vec3f(1, 1, 1)
            var want = 0
            for place in range(count):
                var least, most = box_of(mesh.triangles()[unsafe_offset=place])
                want += Int(
                    least.x <= hi.x and least.y <= hi.y and least.z <= hi.z and most.x >= lo.x and most.y >= lo.y and most.z >= lo.z
                )
            var near = NearTriangles(lo, hi)
            while near.next(mesh) >= 0:
                want -= 1
            assert_equal(want, 0)
        for _ in range(100):
            var from_ = r.point(5)
            var way = r.point(6)
            var size = Vec3f(r.between(0, 0.5), r.between(0, 0.5), r.between(0, 0.5))
            var found = List[Bool](length=count, fill=False)
            var near = TrianglesOnWay(from_, way, size)
            while True:
                var place = near.next(mesh, 0.8)
                if place < 0:
                    break
                assert_false(found[place])
                found[place] = True
            for place in range(count):
                var lo, hi = box_of(mesh.triangles()[unsafe_offset=place])
                var met = False
                for step in range(41):
                    var at = from_ + way * (0.02 * Float32(step))
                    met = met or (
                        lo.x <= at.x + size.x and lo.y <= at.y + size.y and lo.z <= at.z + size.z and hi.x >= at.x - size.x
                        and hi.y >= at.y - size.y and hi.z >= at.z - size.z
                    )
                assert_true(found[place] or not met)
        var most = Vec3f(3.4e38, 3.4e38, 3.4e38)
        var everywhere = NearTriangles(-most, most)
        for _ in range(count):
            assert_true(everywhere.next(mesh) >= 0)
        assert_equal(everywhere.next(mesh), -1)
        _ = len(list)
        physics_mesh_destroy(mesh, free)
    assert_true(hits > 100)


def bends(soup: Soup) raises -> Tuple[Int, Int, Int]:
    """Edges that a body can touch between two triangles, those it cannot, and those at the border."""
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var sharp = 0; var smooth = 0; var border = 0
    for i in range(mesh.triangle_count):
        var t = mesh.triangles()[unsafe_offset=i]
        for k in range(3):
            var beyond = Int(t.over[k] & EDGE_PLACE)
            if beyond == Int(NO_TRIANGLE):
                border += 1
                continue
            var other = mesh.triangles()[unsafe_offset=beyond]
            var back = False
            for j in range(3):
                back = back or (Int(other.over[j] & EDGE_PLACE) == i and (other.over[j] ^ t.over[k]) & EDGE_BENDS == 0)
            assert_true(back)
            if t.over[k] & EDGE_BENDS != 0:
                sharp += 1
            else:
                smooth += 1
    physics_mesh_destroy(mesh, free)
    return sharp // 2, smooth // 2, border


def quad(mut soup: Soup, a: Vec3f, b: Vec3f, c: Vec3f, d: Vec3f):
    soup.add(a, b, c)
    soup.add(a, c, d)


def test_edges_know_whether_the_surface_bends_away() raises:
    var floor = Soup()
    for x in range(4):
        for z in range(5):
            var p = Vec3f(Float32(x) * 0.1, 0, Float32(z) * 0.1)
            quad(floor, p, p + Vec3f(0, 0, 0.1), p + Vec3f(0.1, 0, 0.1), p + Vec3f(0.1, 0, 0))
    var sharp, smooth, border = bends(floor)
    assert_equal((sharp, smooth, border), (0, 20 + 15 + 16, 18))
    # A roof and a valley, whose slopes meet along z
    for height in [Float32(0.5), Float32(-0.5)]:
        var slopes = Soup()
        quad(slopes, Vec3f(-1, 0, 0), Vec3f(-1, 0, 1), Vec3f(0, height, 1), Vec3f(0, height, 0))
        quad(slopes, Vec3f(0, height, 0), Vec3f(0, height, 1), Vec3f(1, 0, 1), Vec3f(1, 0, 0))
        sharp, smooth, border = bends(slopes)
        assert_equal((sharp, smooth, border), (1 if height > 0 else 0, 2 if height > 0 else 3, 6))
    var cube = Soup()
    for axis in range(3):
        for side in [Float32(-1), Float32(1)]:
            var at = [Vec3f(-side, -1, 0), Vec3f(side, -1, 0), Vec3f(side, 1, 0), Vec3f(-side, 1, 0)]
            for i in range(4):
                var p = at[i] + Vec3f(0, 0, side)
                at[i] = p if axis == 0 else (Vec3f(p.y, p.z, p.x) if axis == 1 else Vec3f(p.z, p.x, p.y))
            quad(cube, at[0], at[1], at[2], at[3])
    sharp, smooth, border = bends(cube)
    assert_equal((sharp, smooth, border), (12, 6, 0))


def test_bad_lists_are_refused() raises:
    var mesh = PhysicsMesh.empty()
    var soup = Soup()
    assert_equal(soup.build(mesh), MESH_INVALID)
    soup.add(Vec3f(0, 0, 0), Vec3f(1, 0, 0), Vec3f(2, 0, 0))
    assert_equal(soup.build(mesh), MESH_INVALID)  # Without an area
    soup.add(Vec3f(0, 0, 0), Vec3f(0, 0, 1), Vec3f(1, 0, 0))
    assert_equal(soup.build(mesh), MESH_OK)
    assert_equal(mesh.triangle_count, 1)
    assert_equal(physics_mesh_raycast(mesh, Vec3f(0.2, 1, 0.2), Vec3f(0, -1, 0), 5).body_handle, 1)
    physics_mesh_destroy(mesh, free)
    for index in [UInt32(6), UInt32(0xFFFFFFFF)]:  # There are six vertices
        soup.indices[5] = index
        assert_equal(soup.build(mesh), MESH_INVALID)
    soup.indices[5] = 5
    var inf = Float32(1.0) / Float32(0.0)
    for y in [inf, -inf, inf - inf, Float32(2e6)]:
        soup.vertices[4].y = y
        assert_equal(soup.build(mesh), MESH_INVALID)
    assert_equal(mesh.storage_ptr, 0)
    assert_equal(physics_mesh_raycast(mesh, Vec3f(0.2, 1, 0.2), Vec3f(0, -1, 0), 5).hit, 0)
    var w = world()
    assert_equal(physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0)), INVALID_BODY)
    physics_world_destroy(w, free)


def test_slivers_are_left_out_at_any_scale() raises:
    for size in [Float32(1e-3), Float32(1), Float32(1e4)]:
        var soup = Soup()
        soup.add(Vec3f(0, 0, 0), Vec3f(size, 0, 0), Vec3f(size / 2, 0, size * 5e-7))
        soup.add(Vec3f(size, 0, 0), Vec3f(size, 0, 0), Vec3f(0, size, 0))  # Two corners in one place
        var mesh = PhysicsMesh.empty()
        assert_equal(soup.build(mesh), MESH_INVALID)
        soup.add(Vec3f(0, 0, 0), Vec3f(size, 0, 0), Vec3f(size / 2, 0, size * 2e-6))
        assert_equal(soup.build(mesh), MESH_OK)
        assert_equal(mesh.triangle_count, 1)
        assert_equal(mesh.triangles()[].over[3], 2)  # Its place in the list
        assert_almost_equal(mesh.triangles()[].normal.y, -1, atol=1e-6)
        physics_mesh_destroy(mesh, free)


def world(cap: Int = 64) -> PhysicsWorld:
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, alloc, cap)
    w.sleep_delay_sec = 1e9
    return w^


def undamped(var d: BodyDesc) -> BodyDesc:
    d.linear_damping = 0
    d.angular_damping = 0
    return d


def height(x: Float32, z: Float32, slope: Float32) -> Float32:
    return slope * abs(x)


def field(
    mut soup: Soup, mut r: Random, x0: Float32, x1: Float32, z0: Float32, z1: Float32, cell: Float32, slope: Float32 = 0,
    crack: Float32 = 0,
):
    """Uneven cells, cut along either diagonal, over y = slope |x|. There are always corners at x = 0. A crack goes
    around every cell."""
    var xs: List[Float32] = [x0]
    while xs[len(xs) - 1] < x1:
        var next = min(xs[len(xs) - 1] + cell * r.between(0.6, 1.4), x1)
        xs.append(Float32(0) if xs[len(xs) - 1] < 0 and next > 0 else next)
    var zs: List[Float32] = [z0]
    while zs[len(zs) - 1] < z1:
        zs.append(min(zs[len(zs) - 1] + cell * r.between(0.6, 1.4), z1))
    for i in range(len(xs) - 1):
        for k in range(len(zs) - 1):
            var x = xs[i] + crack
            var z = zs[k] + crack
            var a = Vec3f(x, height(x, z, slope), z)
            var b = Vec3f(x, height(x, zs[k + 1], slope), zs[k + 1])
            var c = Vec3f(xs[i + 1], height(xs[i + 1], zs[k + 1], slope), zs[k + 1])
            var d = Vec3f(xs[i + 1], height(xs[i + 1], z, slope), z)
            if r.between(0, 1) < 0.5:
                quad(soup, a, b, c, d)
            else:
                quad(soup, b, c, d, a)


def depth(w: PhysicsWorld, a: UInt64, b: UInt64) -> Float32:
    """Least separation of the contact of two bodies, or 9 without one."""
    var contact = ContactSet.empty()
    var least = Float32(9)
    if collide_bodies(w, body_handle_index(a), body_handle_index(b), 0.01, contact):
        for k in range(contact.count):
            least = min(least, contact.sep[k])
    return least


def triangle_box(half: Vec3f) -> Soup:
    """A box of 108 triangles."""
    var soup = Soup()
    for axis in range(3):
        for side in [Float32(-1), Float32(1)]:
            for cell in range(9):
                var p = Array[Vec3f, 4](fill=Vec3f(0, 0, 0))
                for k in range(4):
                    var u = (Float32(cell % 3 + (1 if k == 1 or k == 2 else 0)) / 1.5 - 1) * side
                    var v = Float32(cell // 3 + k // 2) / 1.5 - 1
                    var q = Vec3f(u, v, side) if axis == 0 else (Vec3f(v, side, u) if axis == 1 else Vec3f(side, u, v))
                    p[k] = Vec3f(q.x * half.x, q.y * half.y, q.z * half.z)
                if cell % 2 == 0:
                    quad(soup, p[0], p[1], p[2], p[3])
                else:
                    quad(soup, p[1], p[2], p[3], p[0])
    return soup^


def test_a_box_of_triangles_is_as_deep_as_a_box() raises:
    """For bodies on its faces, over its edges and at its corners, where most triangles have no way out of their own."""
    var half = Vec3f(0.6, 0.4, 0.5)
    var soup = triangle_box(half)
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var w = world()
    var solid = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), half))
    var hollow = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0))
    var r = Random(5)
    for kind in range(4):
        var b = physics_spawn_body(w, [
            BodyDesc.dynamic_sphere(Vec3f(0, 0, 0), 0.2, 1, 0, 0), BodyDesc.dynamic_capsule(Vec3f(0, 0, 0), 0.1, 0.2, 1, 0, 0),
            BodyDesc.dynamic_box(Vec3f(0, 0, 0), Vec3f(0.2, 0.15, 0.25), 1, 0, 0),
            BodyDesc.dynamic_box(Vec3f(0, 0, 0), Vec3f(0.3, 0.02, 0.1), 1, 0, 0),
        ][kind])
        var most = [Float32(0.05), 0.04, 0.05, 0.01][kind]  # Deeper ones may leave another way
        var met = 0
        for trial in range(1500):
            var at = Vec3f(r.between(-1.1, 1.1), r.between(-0.9, 0.9), r.between(-1, 1))
            var turn = Quat(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized()
            if abs(at.x) < half.x and abs(at.y) < half.y and abs(at.z) < half.z:
                continue
            physics_set_position(w, b, at)
            physics_set_orientation(w, b, turn if trial % 4 != 0 else Quat.identity())
            var want = depth(w, b, solid)
            if want < -most or want > 0.002:
                continue
            assert_almost_equal(depth(w, b, hollow), want, atol=1e-3)
            met += 1
        assert_true(met > 20)
        assert_true(physics_despawn_body(w, b))
    physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def test_a_turned_mesh_is_met_like_a_turned_box() raises:
    var half = Vec3f(0.6, 0.4, 0.5)
    var soup = triangle_box(half)
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var r = Random(17)
    var hits = 0
    var touches = 0
    for _ in range(40):
        var at = r.point(50)
        var q = Quat(r.between(-1, 1), r.between(-1, 1), r.between(-1, 1), r.between(-1, 1)).normalized()
        var a = world()
        var b = world()
        var solid = physics_spawn_body(a, BodyDesc.static_box(at, half))
        physics_set_orientation(a, solid, q)
        var hollow = physics_spawn_mesh(b, mesh, at, q)
        for _ in range(50):
            var start = at + r.point(1).normalized() * 3
            var way = (at + r.point(0.7) - start).normalized()
            for kind in range(2):
                var want = physics_raycast(a, start, way, 9) if kind == 0 else physics_spherecast(a, start, way, 0.2, 9)
                var got = physics_raycast(b, start, way, 9) if kind == 0 else physics_spherecast(b, start, way, 0.2, 9)
                assert_equal(got.hit, want.hit)
                if want.hit != 0:
                    assert_almost_equal(got.distance, want.distance, atol=1e-3)
                    assert_true(got.normal.dot(want.normal) > 0.999)
                    hits += 1
            var want = physics_sweep_capsule(a, start, start + way * 6, 0.1, 0.2)
            var got = physics_sweep_capsule(b, start, start + way * 6, 0.1, 0.2)
            assert_equal(got.hit, want.hit)
            if want.hit != 0:
                assert_almost_equal(got.toi, want.toi, atol=2e-4)
        # A ball over each face, its overlap and normal known
        var ball_in_a = physics_spawn_body(a, BodyDesc.dynamic_sphere(at, 0.1, 1, 0, 0))
        var ball_in_b = physics_spawn_body(b, BodyDesc.dynamic_sphere(at, 0.1, 1, 0, 0))
        for axis in range(3):
            var out = turned(Vec3f(0, 0, 1), axis)
            var side = q.rotate_vec3(out)
            var p = at + side * (abs(out.dot(half)) + 0.095) + q.rotate_vec3(turned(Vec3f(0.13, 0.07, 0), axis))
            physics_set_position(a, ball_in_a, p)
            physics_set_position(b, ball_in_b, p)
            assert_almost_equal(depth(b, ball_in_b, hollow), depth(a, ball_in_a, solid), atol=1e-4)
            for swapped in [False, True]:
                var contact = ContactSet.empty()
                var first = hollow if swapped else ball_in_b
                var second = ball_in_b if swapped else hollow
                assert_true(collide_bodies(b, body_handle_index(first), body_handle_index(second), 0.01, contact))
                assert_almost_equal(contact.normal.dot(side), Float32(1) if swapped else Float32(-1), atol=1e-4)
                assert_almost_equal(contact.sep[0], -0.005, atol=1e-4)
                touches += 1
        physics_world_destroy(a, free)
        physics_world_destroy(b, free)
    assert_true(hits > 2000 and touches == 240)
    physics_mesh_destroy(mesh, free)


def test_a_box_slides_a_hundred_meters_without_a_jump() raises:
    """Over one surface, and over cells with a gap of 0.1 mm around each."""
    for run in range(4):
        var round_ = run % 2 == 1
        var r = Random(5)
        var soup = Soup()
        field(soup, r, -1, 104, -2, 2, 0.4, crack=Float32(1e-4) * Float32(run // 2))
        var mesh = PhysicsMesh.empty()
        assert_equal(soup.build(mesh), MESH_OK)
        var w = world()
        _ = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), friction=0)
        var desc = undamped(BodyDesc.dynamic_capsule(Vec3f(0, 0.1, 0), 0.1, 0.4, 1, 0, 0) if round_ else BodyDesc.dynamic_box(Vec3f(0, 0.1, 0), Vec3f(0.4, 0.1, 0.25), 1, 0, 0))
        var b = physics_spawn_body(w, desc)
        # The box lies at an angle to the cells, the capsule on its side across the way
        physics_set_orientation(w, b, Quat.from_axis_angle(Vec3f(1, 0, 0), 1.5707963) if round_ else Quat.from_axis_angle(Vec3f(0, 1, 0), 0.3))
        for _ in range(60):
            physics_step(w, DT)
        var rest = physics_get_position(w, b)
        physics_set_velocity(w, b, Vec3f(10, 0, 0))
        var off = Float32(0)
        for _ in range(600):
            physics_step(w, DT)
            off = max(off, abs(physics_get_position(w, b).y - rest.y))
        assert_almost_equal(physics_get_position(w, b).x - rest.x, Float32(100), atol=0.02)
        assert_true(off < 1e-3)
        assert_true(physics_get_angular_velocity(w, b).length() < 1e-2)
        physics_world_destroy(w, free)
        physics_mesh_destroy(mesh, free)


def test_bodies_slide_down_a_turned_floor_of_strips() raises:
    """The cells of one strip end where those of the next go on, with slivers in the seams. Without friction every
    shape gains g sin(0.3) and never leaves the slope."""
    var soup = Soup()
    var r = Random(21)
    var seams: List[Float32] = [-2, -0.13, 0.08, 2]
    for i in range(3):
        field(soup, r, -1, 16, seams[i], seams[i + 1], 0.3)
    var whole = len(soup.indices) // 3
    for i in range(16):
        var p = Vec3f(Float32(i), 0, seams[1 + i % 2])
        soup.add(p, p + Vec3f(1, 0, 0), p + Vec3f(0.5, 5e-7, 0))  # A wall, were it let in
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    assert_equal(mesh.triangle_count, whole)
    var q = Quat.from_axis_angle(Vec3f(0, 1, 0), 0.7).mul(Quat.from_axis_angle(Vec3f(0, 0, 1), -0.3))
    var at = Vec3f(12, -7, 30)
    for kind in range(3):
        var w = world()
        _ = physics_spawn_mesh(w, mesh, at, q, restitution=0, friction=0)
        var start = at + q.rotate_vec3(Vec3f(0, 0.1, 0))
        var b = physics_spawn_body(w, undamped([
            BodyDesc.dynamic_sphere(start, 0.1, 1, 0, 0), BodyDesc.dynamic_capsule(start, 0.1, 0.3, 1, 0, 0),
            BodyDesc.dynamic_box(start, Vec3f(0.3, 0.1, 0.25), 1, 0, 0),
        ][kind]))
        physics_set_orientation(w, b, q.mul(Quat.from_axis_angle(Vec3f(1, 0, 0), 1.5707963)) if kind == 1 else q)
        for _ in range(180):
            physics_step(w, DT)
            assert_almost_equal(q.conjugate().rotate_vec3(physics_get_position(w, b) - at).y, 0.1, atol=2e-3)
        var p = q.conjugate().rotate_vec3(physics_get_position(w, b) - at)
        assert_almost_equal(p.x, 0.5 * 9.81 * sin(Float32(0.3)) * 9, atol=0.03)
        assert_almost_equal(p.z, 0, atol=2e-3)
        assert_true(physics_get_angular_velocity(w, b).length() < 1e-2)
        physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def test_a_ball_stands_on_a_tip_far_from_the_origin() raises:
    """At 4 km two neighboring Float32 are a quarter of a millimeter apart."""
    var tip = Vec3f(4000.3, 0.5, 3000.7)
    var base = [tip + Vec3f(1, -1, 1), tip + Vec3f(1, -1, -1), tip + Vec3f(-1, -1, -1), tip + Vec3f(-1, -1, 1)]
    var soup = Soup()
    for i in range(4):
        soup.add(tip, base[i], base[(i + 1) % 4])
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var w = world()
    var peak = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0))
    var b = physics_spawn_body(w, BodyDesc.dynamic_sphere(tip, 0.1, 1, 0, 0))
    var r = Random(13)
    for _ in range(300):
        physics_set_position(w, b, tip + Vec3f(r.between(-0.3, 0.3), 1, r.between(-0.3, 0.3)).normalized() * 0.0995)
        var want = (physics_get_position(w, b) - tip).length() - 0.1
        assert_almost_equal(depth(w, b, peak), want, atol=3e-4)
    physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def energy(w: PhysicsWorld, b: UInt64, r: Float32) -> Float32:
    """Of a ball of 1 kg."""
    var v = physics_get_velocity(w, b)
    var spin = physics_get_angular_velocity(w, b) * r
    return 0.5 * v.dot(v) + 0.2 * spin.dot(spin) + 9.81 * physics_get_position(w, b).y


def test_a_ball_crosses_a_crest_and_a_valley() raises:
    """Never inside the slopes, no higher than its own flight over the crest, and with no energy from nowhere."""
    for slope in [Float32(-0.15), Float32(0.15)]:
        var r = Random(7)
        var soup = Soup()
        field(soup, r, -6, 6, -1, 1, 0.3, slope)
        var mesh = PhysicsMesh.empty()
        assert_equal(soup.build(mesh), MESH_OK)
        var w = world()
        _ = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), friction=1)
        var lift = Float32(0.25) * Float32(1.0112)  # Height of the center over the slope: r sqrt(1 + slope^2)
        var b = physics_spawn_body(w, undamped(BodyDesc.dynamic_sphere(Vec3f(-3, 3 * slope + lift, 0), 0.25, 1, 0, 1)))
        physics_set_velocity(w, b, Vec3f(1, -slope, 0).normalized() * 4)
        physics_set_angular_velocity(w, b, Vec3f(0, 0, -16))
        for _ in range(3):
            physics_step(w, DT)
        var start = energy(w, b, 0.25)
        for _ in range(90):
            physics_step(w, DT)
            var p = physics_get_position(w, b)
            # On the edge of the crest its center is 3 mm lower than on both slopes. It leaves it at 3.1 m/s, 17 degrees up
            var over = p.y - slope * abs(p.x) - lift
            assert_true(over > (Float32(-0.006) if slope < 0 else Float32(-0.003)) and over < (Float32(0.05) if slope < 0 else Float32(0.01)))
            assert_true(energy(w, b, 0.25) < start + 0.02)
        assert_true(physics_get_position(w, b).x > 2)
        physics_world_destroy(w, free)
        physics_mesh_destroy(mesh, free)


def test_a_body_runs_into_a_slope_without_sinking() raises:
    """It covers 6 cm a step, the ball also 11, so the contact has to be there before the body is over the slope."""
    var r = Random(9)
    var soup = Soup()
    field(soup, r, -3, 3, -1, 1, 0.3, 0.15)
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var along = Vec3f(1, -0.15, 0).normalized()
    var up = Vec3f(0.15, 1, 0).normalized()
    var lie = Quat.from_axis_angle(Vec3f(0, 0, 1), -0.14888995)
    for run in range(16):
        var kind = max(run % 4 - 1, 0)
        var w = world()
        var m = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), friction=0)
        var at = Vec3f(-1.5, 0.225, 0) + along * (Float32(0.015) * Float32(run // 4)) + up * (Float32(0.25) if kind == 0 else Float32(0.1))
        var b = physics_spawn_body(w, undamped(
            BodyDesc.dynamic_sphere(at, 0.25, 1, 0, 0) if kind == 0 else (
                BodyDesc.dynamic_box(at, Vec3f(0.25, 0.1, 0.25), 1, 0, 0) if kind == 1 else
                BodyDesc.dynamic_capsule(at, 0.1, 0.2, 1, 0, 0)
            )
        ))
        physics_set_orientation(w, b, lie if kind < 2 else lie.mul(Quat.from_axis_angle(Vec3f(0, 0, 1), 1.5707963)))
        physics_set_velocity(w, b, along * (Float32(6) if run % 4 == 0 else Float32(2.9)))
        var least = Float32(9)
        for _ in range(36):
            physics_step(w, DT)
            least = min(least, depth(w, b, m))
        assert_true(physics_get_position(w, b).x > 0.2)
        assert_true(least > -0.003)
        physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def test_a_capsule_that_falls_over_lands_on_both_ends() raises:
    """The end in the air comes down 5 cm a step while the other one stands."""
    var r = Random(4)
    var soup = Soup()
    field(soup, r, -1, 1, -1, 1, 0.3)
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    for i in range(6):
        var w = world()
        var m = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0))
        var slant = 0.2 + 0.02 * Float32(i)
        var b = physics_spawn_body(w, undamped(BodyDesc.dynamic_capsule(Vec3f(0, 0.1 + 0.2 * sin(slant), 0), 0.1, 0.2, 1, 0, 0)))
        physics_set_orientation(w, b, Quat.from_axis_angle(Vec3f(0, 0, 1), 1.5707963 - slant))
        physics_set_velocity(w, b, Vec3f(0, -1.6 * cos(slant), 0))
        physics_set_angular_velocity(w, b, Vec3f(0, 0, 8))
        var least = Float32(9)
        for _ in range(10):
            physics_step(w, DT)
            least = min(least, depth(w, b, m))
        assert_true(least > -0.003)
        physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def test_a_floor_ends_at_its_wall() raises:
    """Boxes fall along the outside of a wall of 2 cm, 1 cm from it, past the floor on the other side."""
    var soup = Soup()
    quad(soup, Vec3f(-1, 0, -1), Vec3f(-1, 0, 1), Vec3f(0, 0, 1), Vec3f(0, 0, -1))
    quad(soup, Vec3f(0, 0, -1), Vec3f(0, 0, 1), Vec3f(0, 0.5, 1), Vec3f(0, 0.5, -1))
    quad(soup, Vec3f(0, 0.5, -1), Vec3f(0, 0.5, 1), Vec3f(0.02, 0.5, 1), Vec3f(0.02, 0.5, -1))
    quad(soup, Vec3f(0.02, 0.5, -1), Vec3f(0.02, 0.5, 1), Vec3f(0.02, -1, 1), Vec3f(0.02, -1, -1))
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var w = world()
    _ = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0))
    var boxes = List[UInt64]()
    for i in range(4):
        var at = Vec3f(0.13, 0.6 + 0.02 * Float32(i), 0.5 * Float32(i) - 0.75)
        boxes.append(physics_spawn_body(w, undamped(BodyDesc.dynamic_box(at, Vec3f(0.1, 0.1, 0.1), 1, 0, 0))))
        physics_set_velocity(w, boxes[i], Vec3f(0, -5, 0))
    for _ in range(12):
        physics_step(w, DT)
    for i in range(4):
        assert_almost_equal(physics_get_velocity(w, boxes[i]).y, Float32(-5 - 9.81 * 0.2), atol=0.01)
    physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def test_a_pile_stands_on_a_mesh_as_on_a_plane() raises:
    var r = Random(9)
    var soup = Soup()
    field(soup, r, -2, 2, -2, 2, 0.35)
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var top = List[Vec3f]()
    for on_mesh in [False, True]:
        var w = world()
        if on_mesh:
            _ = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), restitution=0, friction=0.6)
        else:
            _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0, 0.6))
        var last = UInt64(0)
        for i in range(8):
            last = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0.01 * Float32(i % 2), 0.25 + 0.5 * Float32(i), 0), Vec3f(0.3, 0.25, 0.2), 1, 0, 0.6))
        for _ in range(300):
            physics_step(w, DT)
        assert_true(physics_get_velocity(w, last).length() < 1e-3)
        top.append(physics_get_position(w, last))
        physics_world_destroy(w, free)
    assert_true((top[0] - top[1]).length() < 1e-3)
    physics_mesh_destroy(mesh, free)


def test_bullets_stay_in_front_of_a_thin_mesh() raises:
    var r = Random(11)
    var soup = Soup()
    field(soup, r, -3, 3, -3, 3, 0.2, 0.3)
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var turn = r.point(1)
    var q = Quat(turn.x, turn.y, turn.z, 0.4).normalized()
    var at = Vec3f(5, -3, 2)
    var w = world(80)
    w.gravity_y = 0
    _ = physics_spawn_mesh(w, mesh, at, q)
    var shots = List[UInt64]()
    for i in range(60):
        var goal = Vec3f(r.between(-2, 2), 0, r.between(-2, 2))
        goal.y = height(goal.x, goal.z, 0.3)
        var from_ = goal + Vec3f(r.between(-3, 3), r.between(4, 8), r.between(-3, 3))
        var d = BodyDesc.dynamic_sphere(at + q.rotate_vec3(from_), 0.01, 0.01, 0, 0.5) if i % 2 == 0 else (
            BodyDesc.dynamic_box(at + q.rotate_vec3(from_), Vec3f(0.01, 0.02, 0.01), 0.01, 0, 0.5)
        )
        shots.append(physics_spawn_body(w, d))
        physics_set_velocity(w, shots[i], q.rotate_vec3((goal - from_).normalized()) * r.between(50, 1000))
    for _ in range(30):
        physics_step(w, DT)
    for b in shots:
        var p = q.conjugate().rotate_vec3(physics_get_position(w, b) - at)
        assert_true(abs(p.x) > 3 or abs(p.z) > 3 or p.y > height(p.x, p.z, 0.3))
    physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def test_a_moving_mesh_carries_and_queries_meet_it() raises:
    var soup = Soup()
    quad(soup, Vec3f(-1, 0, -1), Vec3f(-1, 0, 1), Vec3f(1, 0, 1), Vec3f(1, 0, -1))
    var mesh = PhysicsMesh.empty()
    assert_equal(soup.build(mesh), MESH_OK)
    var w = world()
    assert_equal(physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), motion_type=BODY_DYNAMIC), INVALID_BODY)
    var lift = physics_spawn_mesh(w, mesh, Vec3f(0, 0, 0), motion_type=BODY_KINEMATIC, user_entity_id=7)
    var b = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0.2, 0.1, 0), Vec3f(0.2, 0.1, 0.2), 1, 0, 0.6))
    physics_set_velocity(w, lift, Vec3f(0.5, 1, 0))
    for _ in range(60):
        physics_step(w, DT)
    var p = physics_get_position(w, lift)
    assert_almost_equal(p.y, Float32(1), atol=1e-4)
    assert_true((physics_get_position(w, b) - p - Vec3f(0.2, 0.1, 0)).length() < 0.03)
    var down = physics_raycast(w, Vec3f(0, 3, 0.8), Vec3f(0, -1, 0), 9)
    assert_equal(down.user_entity_id, 7)
    assert_almost_equal(down.distance, 3 - p.y, atol=1e-4)
    var ball = physics_spherecast(w, Vec3f(0, 3, 0.8), Vec3f(0, -1, 0), 0.25, 9)
    assert_equal(ball.user_entity_id, 7)
    assert_almost_equal(ball.distance, 2.75 - p.y, atol=1e-4)
    var man = physics_sweep_capsule(w, Vec3f(0, 3, 0.8), Vec3f(0, -3, 0.8), 0.1, 0.3)
    assert_almost_equal(man.toi, (2.6 - p.y) / 6, atol=1e-4)
    assert_almost_equal(man.point.y, p.y, atol=1e-4)
    assert_equal(physics_sweep_capsule(w, Vec3f(0, -3, 0.8), Vec3f(0, 3, 0.8), 0.1, 0.3).hit, 0)  # From behind
    var found = Array[UInt64, 4](fill=0)
    var out = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(found.unsafe_ptr()))
    assert_equal(physics_overlap_sphere(w, Vec3f(-0.6, p.y + 0.1, 0.8), 0.2, out, 4), 1)
    assert_equal(physics_overlap_sphere(w, Vec3f(-0.6, p.y + 0.3, 0.8), 0.2, out, 4), 0)
    assert_equal(found[0], lift)
    assert_true(physics_despawn_body(w, lift) and w.mesh_count == 0)
    physics_world_destroy(w, free)
    physics_mesh_destroy(mesh, free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
