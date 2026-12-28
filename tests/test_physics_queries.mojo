"""Broadphase pairs, rays, sweeps and mesh tests against exact references."""

from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_true

from math import Quat, Vec3f
from physics.broadphase import sort_pairs, sweep_pairs
from physics.character import physics_sweep_capsule
from physics.queries import (
    TriMeshTriangle, physics_raycast, physics_spherecast, physics_trimesh_raycast, physics_trimesh_resolve_sphere,
)
from physics.solver import physics_step
from physics.types import (
    BODY_FLAG_ALIVE, BODY_FLAG_CCD, BODY_FLAG_DYNAMIC, BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING, BODY_FLAG_TRIGGER,
    INVALID_BODY, SHAPE_PLANE, BodyDesc, body_handle_index,
)
from physics.world import (
    PhysicsWorld, physics_get_position, physics_is_sleeping, physics_set_layers, physics_set_orientation,
    physics_set_velocity, physics_spawn_body, physics_world_destroy, physics_world_init,
    physics_world_reset,
)


def _test_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(max(align_bytes, UInt32(64))), Int((size_bytes + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _test_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C") -> None:
    _ = size_bytes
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

    def below(mut self, n: Int) -> Int:
        return Int(self.next() % UInt64(n))

    def between(mut self, lo: Float32, hi: Float32) -> Float32:
        return lo + (hi - lo) * Float32(Float64(self.next() >> 11) / Float64(1 << 53))

    def direction(mut self) -> Vec3f:
        return Vec3f(self.between(-1, 1), self.between(-1, 1), self.between(-1, 1)).normalized()

    def turn(mut self) -> Quat:
        return Quat(self.between(-1, 1), self.between(-1, 1), self.between(-1, 1), self.between(-1, 1)).normalized()


def _is_plane(w: PhysicsWorld, i: Int) -> Bool:
    var solid = (w.u32_col(w.off_flags)[unsafe_offset=i] & (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER)) == BODY_FLAG_ALIVE
    return solid and w.u32_col(w.off_shape)[unsafe_offset=i] == SHAPE_PLANE


def _role(w: PhysicsWorld, i: Int) -> Int:
    """-1 absent, else bit 0 dynamic and bit 1 moving."""
    var f = w.u32_col(w.off_flags)[unsafe_offset=i]
    if (f & (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER)) != BODY_FLAG_ALIVE:
        return -1
    if w.u32_col(w.off_shape)[unsafe_offset=i] == SHAPE_PLANE:
        return -1
    if (f & BODY_FLAG_DYNAMIC) != 0:
        return 1 if (f & BODY_FLAG_SLEEPING) != 0 else 3
    var moving = (f & BODY_FLAG_KINEMATIC) != 0 and w.f32_col(w.off_vy)[unsafe_offset=i] != 0
    return 2 if moving else 0


def _reference_pairs(w: PhysicsWorld) -> List[UInt64]:
    var out = List[UInt64]()
    var layers = w.u32_col(w.off_layers)
    var mask = w.u32_col(w.off_mask)
    for a in range(w.high_water):
        var ra = _role(w, a)
        for b in range(w.high_water):
            if (layers[unsafe_offset=a] & mask[unsafe_offset=b]) == 0 or (layers[unsafe_offset=b] & mask[unsafe_offset=a]) == 0:
                continue
            if _is_plane(w, b):
                # The planes of this test face +Y
                if ra == 3 and w.f32_col(w.off_min_y)[unsafe_offset=a] <= w.f32_col(w.off_py)[unsafe_offset=b]:
                    out.append((UInt64(a) << 32) | UInt64(b))
                continue
            var rb = _role(w, b)
            if a == b or ra < 0 or rb < 0 or (ra | rb) != 3:
                continue
            var first = a < b if ra == 3 and rb == 3 else (ra == 3 or (rb != 3 and (ra & 1) != 0))
            if not first:
                continue
            var apart = False
            for bounds in [(w.off_min_x, w.off_max_x), (w.off_min_y, w.off_max_y), (w.off_min_z, w.off_max_z)]:
                var lo = w.f32_col(bounds[0])
                var hi = w.f32_col(bounds[1])
                if lo[unsafe_offset=a] > hi[unsafe_offset=b] or hi[unsafe_offset=a] < lo[unsafe_offset=b]:
                    apart = True
            if not apart:
                out.append((UInt64(a) << 32) | UInt64(b))
    return out^


def _check_pairs(w: PhysicsWorld) raises:
    var want = _reference_pairs(w)
    var dropped = UInt32(0)
    var count = sweep_pairs(w, dropped)
    sort_pairs(w, count)
    assert_equal(count + Int(dropped), len(want))
    if dropped == 0:
        var got = w.u64_col(w.arrays.pairs)
        for i in range(count):
            assert_equal(got[unsafe_offset=i], want[i])


def test_pairs_match_exhaustive_reference() raises:
    """Random worlds: every role, layers, planes, wide floors, aligned grids, equal positions, far origins."""
    for seed in range(120):
        var r = Random(UInt64(seed))
        var w = PhysicsWorld.empty()
        assert_equal(physics_world_init(w, _test_alloc, 1024), Int32(0))
        var n = [5, 40, 300, 700][seed % 4]
        var span = [Float32(0.0), 0.5, 3.0, 10.0, 100.0, 5000.0][r.below(6)]
        var origin = [Float32(0.0), 1000.0, -30000.0][r.below(3)]
        var aligned = r.below(4) == 0
        var share_moving = r.between(0.0, 1.0)
        var layered = r.below(3) == 0
        for i in range(n):
            var p = Vec3f(r.between(-span, span) + origin, r.between(-span, span), r.between(-span, span) - origin)
            var h = Vec3f(r.between(0.01, 0.5), r.between(0.01, 0.5), r.between(0.01, 0.5))
            if aligned:
                p = Vec3f(Float32(i % 8) * 0.5, Float32((i // 8) % 8) * 0.5, Float32(i // 64) * 0.5)
                h = Vec3f(0.25, 0.25, 0.25)
            if r.below(40) == 0:
                h = Vec3f(r.between(5.0, 100.0), r.between(0.1, 1.0), r.between(5.0, 100.0))
            var desc = BodyDesc.static_box(p, h)
            if r.between(0.0, 1.0) < share_moving:
                desc = BodyDesc.dynamic_box(p, h)
            elif r.below(2) == 0:
                desc = BodyDesc.kinematic_box(p, h)
                desc.vel.y = Float32(r.below(2))
            if r.below(100) == 0:
                desc = BodyDesc.static_plane(p, Vec3f(0.0, 1.0, 0.0))
            var handle = physics_spawn_body(w, desc)
            if handle == INVALID_BODY:
                continue  # More planes than the world takes
            var flags = w.u32_col(w.off_flags)
            var idx = body_handle_index(handle)
            if layered:
                assert_true(physics_set_layers(w, handle, UInt32(1 << r.below(4)), UInt32(r.below(16))))
            if r.below(20) == 0:
                flags[unsafe_offset=idx] |= BODY_FLAG_TRIGGER
            if (flags[unsafe_offset=idx] & BODY_FLAG_DYNAMIC) != 0 and r.below(4) == 0:
                flags[unsafe_offset=idx] |= BODY_FLAG_SLEEPING
            if r.below(30) == 0 and w.u32_col(w.off_shape)[unsafe_offset=idx] != SHAPE_PLANE:
                flags[unsafe_offset=idx] = 0
        _check_pairs(w)
        physics_world_destroy(w, _test_free)


def test_layers_decide_what_a_body_and_a_ray_meet() raises:
    """Debris falls through a shelf in another layer, slow or as a bullet, and rests on the floor."""
    comptime FLOOR = UInt32(1)
    comptime SHELF = UInt32(2)
    comptime DEBRIS = UInt32(4)
    for shelf_moves in [False, True]:
        var w = PhysicsWorld.empty()
        assert_equal(physics_world_init(w, _test_alloc, 64), Int32(0))
        var floor = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
        var half = Vec3f(2, 0.01, 2)
        var shelf = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 2, 0), half))
        if shelf_moves:
            shelf = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(10, 2, 0), half))
        var x = Float32(10) if shelf_moves else Float32(0)
        assert_true(physics_set_layers(w, shelf, SHELF, FLOOR))
        var debris = [
            physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(x - 1, 4, 0), Vec3f(0.1, 0.1, 0.1), 1, 0)),
            physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(x + 1, 4, 0), Vec3f(0.1, 0.1, 0.1), 1, 0)),
        ]
        for i in range(2):
            assert_true(physics_set_layers(w, debris[i], DEBRIS, FLOOR | DEBRIS))
        w.u32_col(w.off_flags)[unsafe_offset=body_handle_index(debris[1])] |= BODY_FLAG_CCD
        physics_set_velocity(w, debris[1], Vec3f(0, -200, 0))
        var down = Vec3f(0, -1, 0)
        assert_equal(physics_raycast(w, Vec3f(x, 5, 0), down, 10, SHELF).body_handle, shelf)
        assert_equal(physics_raycast(w, Vec3f(x, 5, 0), down, 10, FLOOR).body_handle, floor)
        assert_equal(physics_raycast(w, Vec3f(x, 5, 0), down, 10, 8).hit, 0)
        for _ in range(180):
            physics_step(w, 1.0 / 60.0)
        for i in range(2):
            assert_almost_equal(physics_get_position(w, debris[i]).y, 0.1, atol=2e-3)
            assert_true(physics_is_sleeping(w, debris[i]))
        assert_true(physics_set_layers(w, debris[0], DEBRIS, FLOOR | DEBRIS))
        assert_true(physics_is_sleeping(w, debris[0]))
        # A floor that lets go wakes what sleeps on it
        assert_true(physics_set_layers(w, floor, FLOOR, SHELF))
        for _ in range(30):
            physics_step(w, 1.0 / 60.0)
        assert_true(physics_get_position(w, debris[0]).y < -0.5)
        physics_world_destroy(w, _test_free)


def test_far_body_hides_no_pair() raises:
    # One body at the coordinate limit makes the sweep cells 0.24 m wide, a quarter of a box
    for seed in range(30):
        var r = Random(UInt64(seed))
        var w = PhysicsWorld.empty()
        assert_equal(physics_world_init(w, _test_alloc, 1024), Int32(0))
        for i in range(700):
            var p = Vec3f(r.between(-12.0, 12.0), r.between(0.0, 6.0), r.between(-12.0, 12.0))
            var h = Vec3f(0.5, 0.5, 0.5)
            _ = physics_spawn_body(w, BodyDesc.static_box(p, h) if i % 3 == 0 else BodyDesc.dynamic_box(p, h))
        _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(1e6, 0.0, 1e6), Vec3f(0.5, 0.5, 0.5)))
        _check_pairs(w)
        physics_world_destroy(w, _test_free)


def test_long_rays_find_small_bodies() raises:
    # Rays that pass 5 % inside or outside of a surface 10 cm around
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, _test_alloc, 8)
    var rng = Random(1)
    for dist in [Float32(10), Float32(300), Float32(3000)]:
        for i in range(400):
            var d = rng.direction()
            var aside = d.cross(rng.direction()).normalized()
            var capsule = i % 2 == 0
            if capsule:
                d = Vec3f(d.x, 0, d.z).normalized()
                aside = Vec3f(-d.z, 0, d.x)
            var inside = i % 4 < 2
            var at = d * dist + aside * (Float32(0.095) if inside else Float32(0.105))
            physics_world_reset(w)
            _ = physics_spawn_body(w, BodyDesc.static_capsule(at, 0.1, 1) if capsule else BodyDesc.static_sphere(at, 0.1))
            var hit = physics_raycast(w, Vec3f(0, 0, 0), d, 2 * dist)
            assert_equal(hit.hit != 0, inside)
            if inside:
                assert_almost_equal(hit.distance, dist - Float32(0.0312), atol=0.004)  # sqrt(0.1^2 - 0.095^2)
    physics_world_destroy(w, _test_free)


def test_mesh_has_no_gaps_and_holds_small_balls() raises:
    var rng = Random(2)
    for cell in [Float32(1), Float32(0.01), Float32(0.0001)]:
        var q = rng.turn()
        var up = q.rotate_vec3(Vec3f(0, 1, 0))
        var corner = [Vec3f(0, 0, 0) for _ in range(36)]
        for i in range(36):
            corner[i] = Vec3f(3, -2, 5) * cell + q.rotate_vec3(Vec3f(Float32(i % 6), 0, Float32(i // 6)) * cell)
        var tris = List[TriMeshTriangle]()
        for i in range(25):
            var k = i // 5 * 6 + i % 5
            tris.append(TriMeshTriangle(corner[k], corner[k + 1], corner[k + 6]))
            tris.append(TriMeshTriangle(corner[k + 1], corner[k + 7], corner[k + 6]))
        var mesh = Pointer[TriMeshTriangle, ImmAnyOrigin](unsafe_from_address=Int(tris.unsafe_ptr()))
        for _ in range(3000):
            # A point of an inner edge: along a row, along a column, or on a diagonal
            var k = (1 + rng.below(3)) * 6 + 1 + rng.below(3)
            var kind = rng.below(3)
            var a = corner[k + 6] if kind == 2 else corner[k]
            var b = corner[k + 6] if kind == 1 else corner[k + 1]
            var target = a + (b - a) * rng.between(0, 1)
            var origin = target + (up * 2 + rng.direction()) * (2 * cell)
            assert_equal(physics_trimesh_raycast(mesh, len(tris), origin, target - origin, 100).hit, UInt32(1))
        # Over the middle of a triangle, too small to reach its edges
        var ball = corner[14] + (corner[15] + corner[20] - corner[14] * 2) * Float32(1.0 / 3.0) + up * (0.1 * cell)
        _ = physics_trimesh_resolve_sphere(mesh, len(tris), ball, 0.2 * cell)
        assert_almost_equal((ball - corner[14]).dot(up) / cell, Float32(0.2), atol=1e-3)
        _ = tris


def test_capsule_sweep_stops_at_the_surface() raises:
    # A sweep of 65 balls along the axis is the reference; the gap between them is under 0.2 mm
    var w = PhysicsWorld.empty()
    _ = physics_world_init(w, _test_alloc, 8)
    var rng = Random(3)
    var hits = 0
    for i in range(400):
        physics_world_reset(w)
        var origin = Vec3f(0, 0, 0)
        var body = physics_spawn_body(
            w, BodyDesc.static_box(origin, Vec3f(1, 0.1, 0.5)) if i % 2 == 0 else BodyDesc.static_capsule(origin, 0.2, 1)
        )
        physics_set_orientation(w, body, rng.turn())
        var start = rng.direction() * 4
        var way = rng.direction() * 0.8 - start
        var first = way.length()
        for k in range(65):
            var ball = physics_spherecast(w, start + Vec3f(0, 0.6 * (Float32(k) / 32 - 1), 0), way, 0.3, first)
            if ball.hit != 0:
                first = ball.distance
        var hit = physics_sweep_capsule(w, start, start + way, 0.3, 0.6)
        assert_almost_equal(hit.toi * way.length(), first, atol=0.003)
        if hit.hit != 0:
            hits += 1
            # The point lies on the body, under the normal
            var surface = physics_raycast(w, hit.point + hit.normal * 0.1, -hit.normal, 0.2)
            assert_almost_equal(surface.distance, Float32(0.1), atol=0.003)
    assert_equal(hits > 200, True)
    physics_world_destroy(w, _test_free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
