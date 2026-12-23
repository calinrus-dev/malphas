"""Broadphase pairs against an exhaustive reference."""

from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal

from math import Vec3f
from physics.broadphase import find_pairs
from physics.types import (
    BODY_FLAG_ALIVE, BODY_FLAG_DYNAMIC, BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING, BODY_FLAG_TRIGGER,
    INVALID_BODY, SHAPE_PLANE, BodyDesc, body_handle_index,
)
from physics.world import PhysicsWorld, physics_spawn_body, physics_world_destroy, physics_world_init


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
    for a in range(w.high_water):
        var ra = _role(w, a)
        for b in range(w.high_water):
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
    var count = find_pairs(w, dropped)
    assert_equal(count + Int(dropped), len(want))
    if dropped == 0:
        var got = w.u64_col(w.arrays.pairs)
        for i in range(count):
            assert_equal(got[unsafe_offset=i], want[i])


def test_pairs_match_exhaustive_reference() raises:
    """Random worlds: every role, planes, wide floors, aligned grids, equal positions, far origins."""
    for seed in range(120):
        var r = Random(UInt64(seed))
        var w = PhysicsWorld.empty()
        assert_equal(physics_world_init(w, _test_alloc, 1024), Int32(0))
        var n = [5, 40, 300, 700][seed % 4]
        var span = [Float32(0.0), 0.5, 3.0, 10.0, 100.0, 5000.0][r.below(6)]
        var origin = [Float32(0.0), 1000.0, -30000.0][r.below(3)]
        var aligned = r.below(4) == 0
        var share_moving = r.between(0.0, 1.0)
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
            if r.below(20) == 0:
                flags[unsafe_offset=idx] |= BODY_FLAG_TRIGGER
            if (flags[unsafe_offset=idx] & BODY_FLAG_DYNAMIC) != 0 and r.below(4) == 0:
                flags[unsafe_offset=idx] |= BODY_FLAG_SLEEPING
            if r.below(30) == 0 and w.u32_col(w.off_shape)[unsafe_offset=idx] != SHAPE_PLANE:
                flags[unsafe_offset=idx] = 0
        _check_pairs(w)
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
