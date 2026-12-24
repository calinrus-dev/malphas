"""Convex hulls: built once from a cloud of points into a buffer of the caller, then read by any body.

The vertices are stored around the center of mass and along the principal axes, so a hull turns like
any other body, with three moments of inertia. Faces are whole polygons: a cube has six, however
many points lie on them.
"""

from std.math import sqrt
from std.memory import Pointer
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import Quat
from .distance import Vec3d, _dot, _wide
from .types import HULL_VERTICES, _vec3_finite

comptime HULL_FACES: Int = 2 * HULL_VERTICES - 4
comptime HULL_EDGES: Int = 3 * HULL_VERTICES - 6
comptime HULL_SLACK: Float64 = 1e-4  # Points this close to a face are on it, as a share of the size

comptime HULL_OK: Int32 = 0
comptime HULL_FLAT: Int32 = -1      # No volume, or so thin that opposite faces lie on one plane
comptime HULL_INVALID: Int32 = -2   # Fewer than four points, or one that is not finite

comptime NO_FACE: UInt8 = 255


@fieldwise_init
struct HullEdge(TrivialRegisterPassable):
    """From vertex `a` to `b`, counterclockwise around `left` seen from outside, clockwise around `right`."""
    var a: UInt8
    var b: UInt8
    var left: UInt8
    var right: UInt8


struct PhysicsHull:
    """Eight-lane columns, padded with copies of the last vertex and with planes that nothing reaches.
    The first three columns follow each other, which `ConvexCore` relies on."""
    var x: Array[Float32, HULL_VERTICES]
    var y: Array[Float32, HULL_VERTICES]
    var z: Array[Float32, HULL_VERTICES]
    var nx: Array[Float32, HULL_FACES + 4]  # Outward unit normals, and the offset of each plane
    var ny: Array[Float32, HULL_FACES + 4]
    var nz: Array[Float32, HULL_FACES + 4]
    var offset: Array[Float32, HULL_FACES + 4]
    var edges: Array[HullEdge, HULL_EDGES]
    var loop: Array[UInt8, 2 * HULL_EDGES]  # Vertices of each face, counterclockwise from outside
    var first: Array[UInt16, HULL_FACES + 1]  # Of each face in `loop`
    var vertex_count: Int
    var face_count: Int
    var edge_count: Int
    var center: Vec3f    # Where the center of mass was in the cloud, and how the axes were turned
    var turn: Quat
    var volume: Float32
    var inertia: Vec3f   # Moments of a mass of 1
    var half: Vec3f      # Of the box around the vertices, which need not be centered
    var inner: Float32   # Distance from the center to the nearest face

    def __init__(out self):
        self.x = Array[Float32, HULL_VERTICES](fill=0.0)
        self.y = Array[Float32, HULL_VERTICES](fill=0.0)
        self.z = Array[Float32, HULL_VERTICES](fill=0.0)
        self.nx = Array[Float32, HULL_FACES + 4](fill=0.0)
        self.ny = Array[Float32, HULL_FACES + 4](fill=0.0)
        self.nz = Array[Float32, HULL_FACES + 4](fill=0.0)
        self.offset = Array[Float32, HULL_FACES + 4](fill=1e30)
        self.edges = Array[HullEdge, HULL_EDGES](fill=HullEdge(0, 0, 0, 0))
        self.loop = Array[UInt8, 2 * HULL_EDGES](fill=0)
        self.first = Array[UInt16, HULL_FACES + 1](fill=0)
        self.vertex_count = 0
        self.face_count = 0
        self.edge_count = 0
        self.center = Vec3f(0.0, 0.0, 0.0)
        self.turn = Quat.identity()
        self.volume = 0.0
        self.inertia = Vec3f(0.0, 0.0, 0.0)
        self.half = Vec3f(0.0, 0.0, 0.0)
        self.inner = 0.0


@always_inline
def _cross(a: Vec3d, b: Vec3d) -> Vec3d:
    return a.shuffle[1, 2, 0, 3]() * b.shuffle[2, 0, 1, 3]() - a.shuffle[2, 0, 1, 3]() * b.shuffle[1, 2, 0, 3]()


struct _Builder:
    """Triangles over the chosen points. `across[a][b]` is the triangle with the edge from a to b."""
    var points: Array[Vec3d, HULL_VERTICES]
    var count: Int
    var corners: Array[SIMD[DType.uint8, 4], HULL_FACES]
    var normal: Array[Vec3d, HULL_FACES]  # Unit, with the offset in the last lane
    var alive: Array[Bool, HULL_FACES]
    var across: Array[UInt8, HULL_VERTICES * HULL_VERTICES]
    var slack: Float64

    def __init__(out self, slack: Float64):
        self.points = Array[Vec3d, HULL_VERTICES](fill=Vec3d(0.0))
        self.count = 0
        self.corners = Array[SIMD[DType.uint8, 4], HULL_FACES](fill=SIMD[DType.uint8, 4](0))
        self.normal = Array[Vec3d, HULL_FACES](fill=Vec3d(0.0))
        self.alive = Array[Bool, HULL_FACES](fill=False)
        self.across = Array[UInt8, HULL_VERTICES * HULL_VERTICES](fill=NO_FACE)
        self.slack = slack

    @always_inline
    def height(self, f: Int, p: Vec3d) -> Float64:
        """Of a point over the plane of a triangle."""
        var n = self.normal[f]
        return n[0] * p[0] + n[1] * p[1] + n[2] * p[2] - n[3]

    def add_triangle(mut self, a: Int, b: Int, c: Int):
        var f = 0
        while self.alive[f]:
            f += 1
        var n = _cross(self.points[b] - self.points[a], self.points[c] - self.points[a])
        n = n / max(sqrt(_dot(n, n)), 1e-300)
        n[3] = _dot(n, self.points[a])
        self.normal[f] = n
        self.corners[f] = SIMD[DType.uint8, 4](UInt8(a), UInt8(b), UInt8(c), 0)
        self.alive[f] = True
        self.across[a * HULL_VERTICES + b] = UInt8(f)
        self.across[b * HULL_VERTICES + c] = UInt8(f)
        self.across[c * HULL_VERTICES + a] = UInt8(f)

    def add_point(mut self, p: Vec3d, seen_from: Int):
        """Replaces the triangles that `p` sees, starting from one of them, by a fan over their rim."""
        var seen = Array[Bool, HULL_FACES](fill=False)
        var stack = Array[UInt8, HULL_FACES](fill=0)
        var depth = 1
        stack[0] = UInt8(seen_from)
        seen[seen_from] = True
        var rim_a = Array[UInt8, HULL_EDGES](fill=0)
        var rim_b = Array[UInt8, HULL_EDGES](fill=0)
        var rim = 0
        while depth > 0:
            depth -= 1
            var f = Int(stack[depth])
            for k in range(3):
                var a = Int(self.corners[f][k])
                var b = Int(self.corners[f][(k + 1) % 3])
                var g = Int(self.across[b * HULL_VERTICES + a])
                if seen[g]:
                    continue
                if self.height(g, p) > 0.0:
                    seen[g] = True
                    stack[depth] = UInt8(g)
                    depth += 1
        for f in range(HULL_FACES):
            if not seen[f]:
                continue
            for k in range(3):
                var a = Int(self.corners[f][k])
                var b = Int(self.corners[f][(k + 1) % 3])
                if not seen[Int(self.across[b * HULL_VERTICES + a])]:
                    rim_a[rim] = UInt8(a)
                    rim_b[rim] = UInt8(b)
                    rim += 1
        for f in range(HULL_FACES):
            if seen[f]:
                self.alive[f] = False
        var i = self.count
        self.points[i] = p
        self.count += 1
        for k in range(rim):
            self.add_triangle(Int(rim_a[k]), Int(rim_b[k]), i)


def _start(mut b: _Builder, cloud: Pointer[Vec3f, ImmAnyOrigin], n: Int) -> Bool:
    """A first tetrahedron of points that stand far apart. False if the cloud has no volume."""
    var low = 0
    var high = 0
    for i in range(1, n):  # First and last by x, then y, then z: always corners of the hull
        var p = cloud[unsafe_offset=i]
        var l = cloud[unsafe_offset=low]
        var h = cloud[unsafe_offset=high]
        if p.x < l.x or (p.x == l.x and (p.y < l.y or (p.y == l.y and p.z < l.z))):
            low = i
        if p.x > h.x or (p.x == h.x and (p.y > h.y or (p.y == h.y and p.z > h.z))):
            high = i
    var a = _wide(cloud[unsafe_offset=low])
    var along = _wide(cloud[unsafe_offset=high]) - a
    var length = sqrt(_dot(along, along))
    if length <= b.slack:
        return False
    var c = a
    var most = Float64(0.0)
    for i in range(n):
        var off = _cross(_wide(cloud[unsafe_offset=i]) - a, along)
        if _dot(off, off) > most:
            most = _dot(off, off)
            c = _wide(cloud[unsafe_offset=i])
    if sqrt(most) / length <= b.slack:
        return False
    var up = _cross(along, c - a)
    up = up / sqrt(_dot(up, up))
    var d = a
    most = 0.0
    for i in range(n):
        var height = _dot(_wide(cloud[unsafe_offset=i]) - a, up)
        if abs(height) > abs(most):
            most = height
            d = _wide(cloud[unsafe_offset=i])
    if abs(most) <= b.slack:
        return False
    b.points[0] = a
    b.points[1] = a + along if most < 0.0 else c  # Seen from outside, 0 1 2 turn counterclockwise
    b.points[2] = c if most < 0.0 else a + along
    b.points[3] = d
    b.count = 4
    b.add_triangle(0, 1, 2)
    b.add_triangle(0, 3, 1)
    b.add_triangle(1, 3, 2)
    b.add_triangle(2, 3, 0)
    return True


def _grow(mut b: _Builder, cloud: Pointer[Vec3f, ImmAnyOrigin], n: Int):
    """Adds the point that stands out most, again and again."""
    while b.count < HULL_VERTICES:
        var most = b.slack
        var best = -1
        var face = 0
        for i in range(n):
            var p = _wide(cloud[unsafe_offset=i])
            for f in range(HULL_FACES):
                if b.alive[f] and b.height(f, p) > most:
                    most = b.height(f, p)
                    best = i
                    face = f
        if best < 0:
            return
        b.add_point(_wide(cloud[unsafe_offset=best]), face)


def _merge(b: _Builder, flat: Float64, mut group: Array[UInt8, HULL_FACES]) -> Int:
    """Gives the same number to the triangles that lie within `flat` of one plane, from the largest one
    outwards."""
    var groups = 0
    while True:
        var seed = -1
        var most = Float64(-1.0)
        for f in range(HULL_FACES):
            if b.alive[f] and group[f] == NO_FACE:
                var c = b.corners[f]
                var n = _cross(b.points[Int(c[1])] - b.points[Int(c[0])], b.points[Int(c[2])] - b.points[Int(c[0])])
                if _dot(n, n) > most:
                    most = _dot(n, n)
                    seed = f
        if seed < 0:
            return groups
        group[seed] = UInt8(groups)
        var grew = True
        while grew:
            grew = False
            for f in range(HULL_FACES):
                if not b.alive[f] or group[f] != UInt8(groups):
                    continue
                for k in range(3):
                    var g = Int(b.across[Int(b.corners[f][(k + 1) % 3]) * HULL_VERTICES + Int(b.corners[f][k])])
                    if group[g] != NO_FACE or _dot(b.normal[g], b.normal[seed]) < 0.0:
                        continue
                    var level = True
                    for m in range(3):
                        level = level and abs(b.height(seed, b.points[Int(b.corners[g][m])])) <= flat
                    if level:
                        group[g] = UInt8(groups)
                        grew = True
        groups += 1


def _principal_axes(c: Array[Vec3d, 3], mut axes: Array[Vec3d, 3], mut spread: Vec3d):
    """Jacobi rotations of a symmetric matrix. `axes` keeps the columns, a right-handed frame."""
    var m = c.copy()
    for i in range(3):
        axes[i] = Vec3d(0.0)
        axes[i][i] = 1.0
    var size = m[0][0] + m[1][1] + m[2][2]
    for _ in range(16):
        var p = 0
        var q = 1
        if abs(m[0][2]) > abs(m[p][q]):
            q = 2
        if abs(m[1][2]) > abs(m[p][q]):
            p = 1
            q = 2
        if abs(m[p][q]) <= 1e-9 * size:
            break
        var theta = (m[q][q] - m[p][p]) / (2.0 * m[p][q])
        var t = (1.0 if theta >= 0.0 else -1.0) / (abs(theta) + sqrt(theta * theta + 1.0))
        var co = 1.0 / sqrt(t * t + 1.0)
        var si = t * co
        for k in range(3):  # m <- m R, then R^T m
            var row = m[k]
            var x = row[p]
            var y = row[q]
            row[p] = co * x - si * y
            row[q] = si * x + co * y
            m[k] = row
        var mp = m[p]
        m[p] = mp * co - m[q] * si
        m[q] = mp * si + m[q] * co
        var ap = axes[p]
        axes[p] = ap * co - axes[q] * si
        axes[q] = ap * si + axes[q] * co
    spread = Vec3d(m[0][0], m[1][1], m[2][2], 0.0)


def _quat_of(axes: Array[Vec3d, 3]) -> Quat:
    """Of the rotation whose columns are `axes`."""
    var xx = axes[0][0]; var yy = axes[1][1]; var zz = axes[2][2]
    var w = Float64(1.0) + xx + yy + zz
    var x = Float64(1.0) + xx - yy - zz
    var y = Float64(1.0) - xx + yy - zz
    var q: Vec3d
    if w >= x and w >= y and w >= 1.0:
        q = Vec3d(axes[1][2] - axes[2][1], axes[2][0] - axes[0][2], axes[0][1] - axes[1][0], w)
    elif x >= y and x >= 1.0:
        q = Vec3d(x, axes[0][1] + axes[1][0], axes[2][0] + axes[0][2], axes[1][2] - axes[2][1])
    elif y >= 1.0:
        q = Vec3d(axes[0][1] + axes[1][0], y, axes[1][2] + axes[2][1], axes[2][0] - axes[0][2])
    else:
        q = Vec3d(axes[2][0] + axes[0][2], axes[1][2] + axes[2][1], 1.0 - xx - yy + zz, axes[0][1] - axes[1][0])
    q = q / sqrt((q * q).reduce_add())
    return Quat(Float32(q[0]), Float32(q[1]), Float32(q[2]), Float32(q[3]))


def _join_faces(b: _Builder, flat: Float64, mut made: PhysicsHull, mut name: Array[UInt8, HULL_VERTICES]) -> Bool:
    """Gives `made` its faces, each a polygon of the triangles within `flat` of one plane, and its vertices their
    numbers. A vertex stays where three faces meet: others lie on an edge or inside a face. False if a polygon
    cannot be a face."""
    var group = Array[UInt8, HULL_FACES](fill=NO_FACE)
    var groups = _merge(b, flat, group)
    var follows = Array[UInt8, HULL_VERTICES * HULL_VERTICES](fill=NO_FACE)  # Face on the left of a -> b
    var meet = Array[Int, HULL_VERTICES](fill=0)
    for f in range(HULL_FACES):
        if not b.alive[f]:
            continue
        for k in range(3):
            var v = Int(b.corners[f][k])
            var w = Int(b.corners[f][(k + 1) % 3])
            if group[Int(b.across[w * HULL_VERTICES + v])] != group[f]:
                follows[v * HULL_VERTICES + w] = group[f]
                meet[v] += 1
    for v in range(HULL_VERTICES):
        name[v] = NO_FACE
        if v < b.count and meet[v] >= 3:
            name[v] = UInt8(made.vertex_count)
            made.vertex_count += 1
    var used = 0
    for g in range(groups):
        var start = -1
        for v in range(b.count):
            if start >= 0 or name[v] == NO_FACE:
                continue
            for w in range(b.count):
                if follows[v * HULL_VERTICES + w] == UInt8(g):
                    start = v
        if start < 0:
            return False
        made.first[made.face_count] = UInt16(used)
        var ring = Array[Int, HULL_VERTICES](fill=0)
        var corners = 0
        var v = start
        for _ in range(b.count):
            if name[v] != NO_FACE:
                ring[corners] = v
                corners += 1
                made.loop[used] = name[v]
                used += 1
            for w in range(b.count):
                if follows[v * HULL_VERTICES + w] == UInt8(g):
                    v = w
                    break
            if v == start:
                break
        if not _is_face(b, ring, corners):
            return False
        made.face_count += 1
    made.first[made.face_count] = UInt16(used)
    return True


def _is_face(b: _Builder, ring: Array[Int, HULL_VERTICES], n: Int) -> Bool:
    """Whether a polygon is convex and no point of the hull stands out of its plane, but for the slack. Joining
    triangles can leave a thin polygon, whose plane tilts away from theirs."""
    var up = Vec3d(0.0)
    for i in range(1, n - 1):
        up = up + _cross(b.points[ring[i]] - b.points[ring[0]], b.points[ring[i + 1]] - b.points[ring[0]])
    var area = sqrt(_dot(up, up))
    if n < 3 or area == 0.0:
        return False
    var top = _dot(up, b.points[0])
    for v in range(1, b.count):
        top = max(top, _dot(up, b.points[v]))
    for i in range(n):
        var p = b.points[ring[i]]
        if top - _dot(up, p) > 4.0 * b.slack * area:
            return False
        var way = b.points[ring[(i + 1) % n]] - p
        var side = _cross(up, way)  # Points into the polygon
        var limit = -b.slack * area * sqrt(_dot(way, way))
        for k in range(n):
            if _dot(b.points[ring[k]] - p, side) < limit:
                return False
    return True


def physics_hull_build(mut hull: PhysicsHull, cloud: Pointer[Vec3f, ImmAnyOrigin], n: Int) -> Int32:
    """Fills `hull` with the convex hull of `n` points, or leaves it as it was if the result is not HULL_OK.
    The cost grows with `n`; it is meant for loading."""
    if n < 4:
        return HULL_INVALID
    var lo = cloud[]
    var hi = cloud[]
    for i in range(n):
        var p = cloud[unsafe_offset=i]
        if not _vec3_finite(p):
            return HULL_INVALID
        lo = Vec3f(min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z))
        hi = Vec3f(max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z))
    var size = hi - lo
    var b = _Builder(HULL_SLACK * Float64(max(size.x, max(size.y, size.z))))
    if not _start(b, cloud, n):
        return HULL_FLAT
    _grow(b, cloud, n)

    # Two faces almost on one plane can share a crooked border. Then less counts as one plane, until every
    # polygon can be a face: at the latest when each triangle stands alone.
    var flat = 2.0 * b.slack
    var name = Array[UInt8, HULL_VERTICES](fill=NO_FACE)
    var made = PhysicsHull()
    while not _join_faces(b, flat, made, name):
        if flat < 0.0:
            return HULL_FLAT
        flat = flat * 0.25 if flat > 0.01 * b.slack else -1.0
        made = PhysicsHull()
    var left = Array[UInt8, HULL_VERTICES * HULL_VERTICES](fill=NO_FACE)
    for f in range(made.face_count):
        for i in range(Int(made.first[f]), Int(made.first[f + 1])):
            left[Int(made.loop[i]) * HULL_VERTICES + Int(made.loop[_next(made, f, i)])] = UInt8(f)
    for f in range(made.face_count):
        for i in range(Int(made.first[f]), Int(made.first[f + 1])):
            var v = made.loop[i]
            var w = made.loop[_next(made, f, i)]
            var right = left[Int(w) * HULL_VERTICES + Int(v)]
            if right == NO_FACE:
                return HULL_FLAT
            if v < w:
                made.edges[made.edge_count] = HullEdge(v, w, UInt8(f), right)
                made.edge_count += 1
    _weigh(made, b, name)
    hull = made^
    return HULL_OK


@always_inline
def _next(hull: PhysicsHull, f: Int, i: Int) -> Int:
    """The place in `loop` after `i`, around face `f`."""
    return i + 1 if i + 1 < Int(hull.first[f + 1]) else Int(hull.first[f])


def _weigh(mut hull: PhysicsHull, b: _Builder, name: Array[UInt8, HULL_VERTICES]):
    """Mass properties, and the vertices and planes seen from the center of mass."""
    var at = Array[Vec3d, HULL_VERTICES](fill=Vec3d(0.0))
    var middle = Vec3d(0.0)
    for v in range(b.count):
        if name[v] != NO_FACE:
            at[Int(name[v])] = b.points[v]
            middle = middle + b.points[v] / Float64(hull.vertex_count)
    var volume = Float64(0.0)  # Six times
    var sum = Vec3d(0.0)
    var second = Array[Vec3d, 3](fill=Vec3d(0.0))
    for f in range(hull.face_count):
        var first = Int(hull.first[f])
        var p = at[Int(hull.loop[first])] - middle
        for i in range(first + 1, Int(hull.first[f + 1]) - 1):
            var q = at[Int(hull.loop[i])] - middle
            var r = at[Int(hull.loop[i + 1])] - middle
            var six = _dot(p, _cross(q, r))
            var all = p + q + r
            volume += six
            sum = sum + all * six
            for k in range(3):
                second[k] = second[k] + (all * all[k] + p * p[k] + q * q[k] + r * r[k]) * six
    var center = sum / (4.0 * volume)
    for k in range(3):
        second[k] = second[k] / (20.0 * volume) - center * center[k]
    var axes = Array[Vec3d, 3](fill=Vec3d(0.0))
    var spread = Vec3d(0.0)
    _principal_axes(second, axes, spread)
    center = center + middle
    hull.volume = Float32(volume / 6.0)
    hull.center = Vec3f(Float32(center[0]), Float32(center[1]), Float32(center[2]))
    hull.turn = _quat_of(axes)
    hull.inertia = Vec3f(Float32(spread[1] + spread[2]), Float32(spread[2] + spread[0]), Float32(spread[0] + spread[1]))
    var last = hull.vertex_count - 1
    for v in range(HULL_VERTICES):
        var p = at[min(v, last)] - center
        hull.x[v] = Float32(_dot(p, axes[0]))
        hull.y[v] = Float32(_dot(p, axes[1]))
        hull.z[v] = Float32(_dot(p, axes[2]))
        hull.half = Vec3f(max(hull.half.x, abs(hull.x[v])), max(hull.half.y, abs(hull.y[v])), max(hull.half.z, abs(hull.z[v])))
    hull.inner = Float32(1e30)
    for f in range(hull.face_count):
        var n = Vec3d(0.0)
        for i in range(Int(hull.first[f]), Int(hull.first[f + 1])):
            n = n + _cross(at[Int(hull.loop[i])] - middle, at[Int(hull.loop[_next(hull, f, i)])] - middle)
        n = n / sqrt(_dot(n, n))
        var offset = Float64(-1e300)
        for v in range(hull.vertex_count):
            offset = max(offset, _dot(n, at[v] - center))
        hull.nx[f] = Float32(_dot(n, axes[0]))
        hull.ny[f] = Float32(_dot(n, axes[1]))
        hull.nz[f] = Float32(_dot(n, axes[2]))
        hull.offset[f] = Float32(offset)
        hull.inner = min(hull.inner, Float32(offset))
