"""Closest distance between convex cores and time of impact of a translating body.

A core is the shape without its round margin: a point, a segment or a box. Each one is a center
plus up to three half-extent vectors, so the Minkowski difference of two cores is again a center
plus the vectors of both, and its support point is a sum of signs. GJK runs on that difference in
Float64: positions enter in Float32, and the simplex products no longer cancel at any distance.
"""

from std.math import sqrt
from math.vec import Vec3f
from math.xform import Quat
from .types import SHAPE_BOX, SHAPE_CAPSULE

comptime Vec3d = SIMD[DType.float64, 4]

comptime GJK_ITERATIONS: Int = 48
comptime GJK_TOLERANCE: Float64 = 1e-12  # Relative, on the squared distance
comptime TOI_ITERATIONS: Int = 48
comptime NEVER: Float64 = 2.0            # A touch time past the end of any motion


@always_inline
def _dot(a: Vec3d, b: Vec3d) -> Float64:
    return (a * b).reduce_add()


@always_inline
def _cross(a: Vec3d, b: Vec3d) -> Vec3d:
    return a.shuffle[1, 2, 0, 3]() * b.shuffle[2, 0, 1, 3]() - a.shuffle[2, 0, 1, 3]() * b.shuffle[1, 2, 0, 3]()


@always_inline
def _wide(v: Vec3f) -> Vec3d:
    return Vec3d(Float64(v.x), Float64(v.y), Float64(v.z), 0.0)


@fieldwise_init
struct ConvexCore(TrivialRegisterPassable):
    """Half-extent vectors of a core in world axes, and the round margin around it."""
    var a: Vec3d
    var b: Vec3d
    var c: Vec3d
    var radius: Float64

    @staticmethod
    def of(shape: UInt32, half: Vec3f, q: Quat) -> Self:
        """Core of a sphere, capsule or box; `half` is laid out as in `BodyDesc.half_extents`."""
        var zero = Vec3d(0.0)
        if shape == SHAPE_BOX:
            return Self(
                _wide(q.rotate_vec3(Vec3f(half.x, 0.0, 0.0))),
                _wide(q.rotate_vec3(Vec3f(0.0, half.y, 0.0))),
                _wide(q.rotate_vec3(Vec3f(0.0, 0.0, half.z))),
                0.0,
            )
        if shape == SHAPE_CAPSULE:
            return Self(_wide(q.rotate_vec3(Vec3f(0.0, half.y, 0.0))), zero, zero, Float64(half.x))
        return Self(zero, zero, zero, Float64(half.x))

    @always_inline
    def reach(self, n: Vec3d) -> Float64:
        """Largest extent of the core along `n`."""
        return abs(_dot(self.a, n)) + abs(_dot(self.b, n)) + abs(_dot(self.c, n))


@fieldwise_init
struct CoreDistance(TrivialRegisterPassable):
    """Closest points of two cores relative to the center of A. `distance` is 0 when they overlap,
    and then the points and the normal say nothing."""
    var distance: Float64
    var normal: Vec3d  # Unit, from A to B
    var on_a: Vec3d
    var on_b: Vec3d


@fieldwise_init
struct _Simplex(TrivialRegisterPassable):
    """Up to four support points of A - B with the point of A behind each and its weight."""
    var w0: Vec3d
    var w1: Vec3d
    var w2: Vec3d
    var w3: Vec3d
    var a0: Vec3d
    var a1: Vec3d
    var a2: Vec3d
    var a3: Vec3d
    var weight: Vec3d
    var count: Int

    @staticmethod
    @always_inline
    def empty() -> Self:
        var z = Vec3d(0.0)
        return Self(z, z, z, z, z, z, z, z, z, 0)

    @always_inline
    def push(mut self, w: Vec3d, a: Vec3d):
        if self.count == 0:
            self.w0 = w; self.a0 = a
        elif self.count == 1:
            self.w1 = w; self.a1 = a
        elif self.count == 2:
            self.w2 = w; self.a2 = a
        else:
            self.w3 = w; self.a3 = a
        self.count += 1

    @always_inline
    def holds(self, w: Vec3d) -> Bool:
        return (
            (self.count > 0 and _same(self.w0, w))
            or (self.count > 1 and _same(self.w1, w))
            or (self.count > 2 and _same(self.w2, w))
            or (self.count > 3 and _same(self.w3, w))
        )

    def closest(mut self) -> Vec3d:
        """Point of the simplex nearest to the origin. Drops the vertices it does not need."""
        var u: Vec3d
        if self.count == 1:
            u = Vec3d(1.0, 0.0, 0.0, 0.0)
        elif self.count == 2:
            var s = _segment_weights(self.w0, self.w1)
            u = Vec3d(s[0], s[1], 0.0, 0.0)
        elif self.count == 3:
            u = _triangle_weights(self.w0, self.w1, self.w2)
        else:
            u = _tetra_weights(self.w0, self.w1, self.w2, self.w3)
        var v = self.w0 * u[0] + self.w1 * u[1] + self.w2 * u[2] + self.w3 * u[3]
        var kept = Self.empty()
        var kept_weight = Vec3d(0.0)
        for k in range(self.count):
            if u[k] > 0.0:
                kept_weight[kept.count] = u[k]
                kept.push(
                    self.w0 if k == 0 else (self.w1 if k == 1 else (self.w2 if k == 2 else self.w3)),
                    self.a0 if k == 0 else (self.a1 if k == 1 else (self.a2 if k == 2 else self.a3)),
                )
        kept.weight = kept_weight
        self = kept
        return v


@always_inline
def _same(a: Vec3d, b: Vec3d) -> Bool:
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2]


@always_inline
def _segment_weights(a: Vec3d, b: Vec3d) -> Tuple[Float64, Float64]:
    var ab = b - a
    var l2 = _dot(ab, ab)
    if not l2 > 0.0:
        return 1.0, 0.0
    var t = min(max(-_dot(a, ab) / l2, 0.0), 1.0)
    return 1.0 - t, t


def _triangle_weights(a: Vec3d, b: Vec3d, c: Vec3d) -> Vec3d:
    """Barycentric weights of the point of a triangle nearest to the origin."""
    var n = _cross(b - a, c - a)
    # Weight of each vertex: the sub-triangle opposite to it, seen from the origin.
    var wa = _dot(_cross(b, c), n)
    var wb = _dot(_cross(c, a), n)
    var wc = _dot(_cross(a, b), n)
    if wa > 0.0 and wb > 0.0 and wc > 0.0:
        var inv = 1.0 / (wa + wb + wc)
        return Vec3d(wa * inv, wb * inv, wc * inv, 0.0)
    # Outside or degenerate: the nearest point lies on an edge.
    var ab = _segment_weights(a, b)
    var bc = _segment_weights(b, c)
    var ca = _segment_weights(c, a)
    var pab = a * ab[0] + b * ab[1]
    var pbc = b * bc[0] + c * bc[1]
    var pca = c * ca[0] + a * ca[1]
    var dab = _dot(pab, pab)
    var dbc = _dot(pbc, pbc)
    var dca = _dot(pca, pca)
    if dab <= dbc and dab <= dca:
        return Vec3d(ab[0], ab[1], 0.0, 0.0)
    if dbc <= dca:
        return Vec3d(0.0, bc[0], bc[1], 0.0)
    return Vec3d(ca[1], 0.0, ca[0], 0.0)


def _tetra_weights(a: Vec3d, b: Vec3d, c: Vec3d, d: Vec3d) -> Vec3d:
    """Barycentric weights of the point of a tetrahedron nearest to the origin."""
    var bcd = _dot(b, _cross(c, d))
    var acd = -_dot(a, _cross(c, d))
    var abd = _dot(a, _cross(b, d))
    var abc = -_dot(a, _cross(b, c))
    var volume = bcd + acd + abd + abc
    if volume != 0.0:
        var inside = Vec3d(bcd, acd, abd, abc) * (1.0 / volume)
        if inside[0] > 0.0 and inside[1] > 0.0 and inside[2] > 0.0 and inside[3] > 0.0:
            return inside
    # Outside or flat: the nearest point lies on a face.
    var u = _triangle_weights(a, b, c)
    var p = a * u[0] + b * u[1] + c * u[2]
    var best = u
    var best_d = _dot(p, p)
    u = _triangle_weights(a, b, d)
    p = a * u[0] + b * u[1] + d * u[2]
    if _dot(p, p) < best_d:
        best_d = _dot(p, p)
        best = Vec3d(u[0], u[1], 0.0, u[2])
    u = _triangle_weights(a, c, d)
    p = a * u[0] + c * u[1] + d * u[2]
    if _dot(p, p) < best_d:
        best_d = _dot(p, p)
        best = Vec3d(u[0], 0.0, u[1], u[2])
    u = _triangle_weights(b, c, d)
    p = b * u[0] + c * u[1] + d * u[2]
    if _dot(p, p) < best_d:
        best = Vec3d(0.0, u[0], u[1], u[2])
    return best


@always_inline
def _signed(v: Vec3d, along: Float64) -> Vec3d:
    return v if along >= 0.0 else -v


def core_distance(a: ConvexCore, b: ConvexCore, d: Vec3d) -> CoreDistance:
    """Closest points of two cores, `d` being the center of B minus the center of A (GJK).

    Each new support point either brings the result closer or proves that it cannot improve by
    more than one part in 10^12, so the loop ends on touching, parallel and flat inputs too.
    """
    var none = Vec3d(0.0)
    var size2 = (
        _dot(a.a, a.a) + _dot(a.b, a.b) + _dot(a.c, a.c) + _dot(b.a, b.a) + _dot(b.b, b.b) + _dot(b.c, b.c)
    )
    var overlap2 = (size2 + _dot(d, d)) * 1e-24
    var s = _Simplex.empty()
    var v = -d if _dot(d, d) > 0.0 else Vec3d(1.0, 0.0, 0.0, 0.0)
    var vv = Float64(1e300)
    for _ in range(GJK_ITERATIONS):
        # Support of A - B against v.
        var pa = _signed(a.a, -_dot(a.a, v)) + _signed(a.b, -_dot(a.b, v)) + _signed(a.c, -_dot(a.c, v))
        var pb = _signed(b.a, _dot(b.a, v)) + _signed(b.b, _dot(b.b, v)) + _signed(b.c, _dot(b.c, v))
        var w = pa - d - pb
        if s.count > 0 and (vv - _dot(v, w) <= vv * GJK_TOLERANCE or s.holds(w)):
            break
        var before = s
        s.push(w, pa)
        var next = s.closest()
        var next2 = _dot(next, next)
        if s.count == 4 or next2 <= overlap2:
            return CoreDistance(0.0, none, none, none)
        if next2 >= vv:
            s = before
            break
        v = next
        vv = next2
    var on_a = s.a0 * s.weight[0] + s.a1 * s.weight[1] + s.a2 * s.weight[2] + s.a3 * s.weight[3]
    var distance = sqrt(vv)
    return CoreDistance(distance, v * (-1.0 / distance), on_a, on_a - v)


@fieldwise_init
struct TouchTime(TrivialRegisterPassable):
    """First time a translating core comes within a gap of another one, NEVER when it does not."""
    var t: Float64
    var normal: Vec3d  # Unit, from the moving core to the other; zero when the cores overlap at t = 0
    var on_b: Vec3d    # Closest point of the other core, relative to the start of the moving one


def core_touch_time(a: ConvexCore, b: ConvexCore, d: Vec3d, delta: Vec3d, gap: Float64, t_max: Float64) -> TouchTime:
    """Time in `[0, t_max)` at which core A, moved by `t * delta`, comes within `gap` of core B.

    Conservative advancement: the separation along the current closest direction bounds the true
    distance from below and falls linearly with t, so a step to its root never passes the first
    touch. The distance of two translating convex sets is convex in t, which makes this Newton's
    method from the safe side.
    """
    var miss = TouchTime(NEVER, Vec3d(0.0), Vec3d(0.0))
    var tolerance = (abs(d).reduce_max() + abs(delta).reduce_max() + gap) * 1e-9
    var t = Float64(0.0)
    var touch = TouchTime(0.0, Vec3d(0.0), Vec3d(0.0))
    for _ in range(TOI_ITERATIONS):
        var here = d - delta * t
        var c = core_distance(a, b, here)
        if c.distance <= 0.0:
            return touch
        touch = TouchTime(t, c.normal, delta * t + c.on_b)
        var room = _dot(c.normal, here) - a.reach(c.normal) - b.reach(c.normal) - gap
        if room <= tolerance:
            return touch
        var closing = _dot(c.normal, delta)
        if closing <= 0.0:
            return miss
        t += room / closing
        if t >= t_max:
            return miss
    return touch
