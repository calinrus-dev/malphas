"""Box against box: 15 separating axes, face clipping, edge crossings, and the four-point manifold."""

from std.bit import count_trailing_zeros, pop_count
from std.math import sqrt
from std.memory import pack_bits
from math.vec import TileF32, Vec3f
from math.xform import Quat
from .contact import MAX_PATCH_POINTS, ContactSet, PatchF32, PatchU32

# An axis must win by this share of the thinnest half extent to replace a preferred one, so the
# rounding and wobble of two parallel faces cannot swap the reference from one step to the next.
comptime AXIS_BIAS: Float32 = 2e-3
# Rounding error of a projected extent per unit of size. It is charged against every cross axis,
# which also retires the axis of two parallel edges without a threshold.
comptime AXIS_NOISE: Float32 = 1e-6
# Side planes sit this share outside the reference face, so flush faces keep their own vertices.
comptime CLIP_SLACK: Float32 = 1e-3
# Faces that share less than this part of the reference face graze each other. As the levels of a stacked
# block sink, each box overlaps its diagonal neighbors by such a sliver.
comptime GRAZE: Float32 = 1e-2

# Feature ids name the geometry, not the algorithm: a point keeps its id when the reference
# changes sides or when a face clip turns into an edge crossing.
comptime ID_VERTEX_A: UInt32 = 0x100  # | corner sign bits x, y, z
comptime ID_VERTEX_B: UInt32 = 0x200
comptime ID_CROSSING: UInt32 = 0x300  # | edge of A << 4 | edge of B; edge = axis | sign bits << 2


@fieldwise_init
struct ShapeAxes(TrivialRegisterPassable):
    """Local axes of a shape in world coordinates, and the same matrix by rows."""

    var x: PatchF32
    var y: PatchF32
    var z: PatchF32
    var row_x: PatchF32
    var row_y: PatchF32
    var row_z: PatchF32

    @staticmethod
    @always_inline
    def of(q: Quat) -> Self:
        var x2 = q.x + q.x; var y2 = q.y + q.y; var z2 = q.z + q.z
        var xx = q.x * x2; var yy = q.y * y2; var zz = q.z * z2
        var xy = q.x * y2; var xz = q.x * z2; var yz = q.y * z2
        var wx = q.w * x2; var wy = q.w * y2; var wz = q.w * z2
        var m00 = Float32(1.0) - (yy + zz); var m01 = xy - wz; var m02 = xz + wy
        var m10 = xy + wz; var m11 = Float32(1.0) - (xx + zz); var m12 = yz - wx
        var m20 = xz - wy; var m21 = yz + wx; var m22 = Float32(1.0) - (xx + yy)
        return Self(
            PatchF32(m00, m10, m20, 0.0), PatchF32(m01, m11, m21, 0.0), PatchF32(m02, m12, m22, 0.0),
            PatchF32(m00, m01, m02, 0.0), PatchF32(m10, m11, m12, 0.0), PatchF32(m20, m21, m22, 0.0),
        )

    @always_inline
    def to_local(self, v: PatchF32) -> PatchF32:
        return self.row_x * v[0] + self.row_y * v[1] + self.row_z * v[2]

    @always_inline
    def to_world(self, v: PatchF32) -> PatchF32:
        return self.x * v[0] + self.y * v[1] + self.z * v[2]

    @always_inline
    def axis(self, i: Int) -> PatchF32:
        return self.x if i == 0 else (self.y if i == 1 else self.z)


@always_inline
def _dot3(a: PatchF32, b: PatchF32) -> Float32:
    var p = a * b
    return p[0] + p[1] + p[2]


@always_inline
def _signs(v: PatchF32) -> PatchF32:
    """-1 where `v` is negative, +1 elsewhere, zero included."""
    return v.lt(PatchF32(0.0)).select(PatchF32(-1.0), PatchF32(1.0))


@always_inline
def _cycle(v: PatchF32, i: Int) -> PatchF32:
    """(v[i + 1], v[i + 2], v[i]) with the indices modulo three."""
    if i == 0:
        return v.shuffle[1, 2, 0, 3]()
    if i == 1:
        return v.shuffle[2, 0, 1, 3]()
    return v


@always_inline
def _best_axis(sep: PatchF32) -> Tuple[Int, Float32]:
    var i = 0
    var s = sep[0]
    if sep[1] > s:
        i = 1
        s = sep[1]
    if sep[2] > s:
        i = 2
        s = sep[2]
    return i, s


@always_inline
def _edge_axes(
    t: PatchF32, ea: PatchF32, r: PatchF32, q: PatchF32,
    q_next: PatchF32, q_prev: PatchF32, e_next: Float32, e_prev: Float32, noise: Float32,
) -> PatchF32:
    """Separation along (x, y, z of A) x (one axis of B), `r` being that axis in the frame of A."""
    var r1 = r.shuffle[1, 2, 0, 3]()
    var r2 = r.shuffle[2, 0, 1, 3]()
    var gap = abs(t.shuffle[2, 0, 1, 3]() * r1 - t.shuffle[1, 2, 0, 3]() * r2)
    var reach = (
        ea.shuffle[1, 2, 0, 3]() * q.shuffle[2, 0, 1, 3]()
        + ea.shuffle[2, 0, 1, 3]() * q.shuffle[1, 2, 0, 3]()
        + q_prev * e_next
        + q_next * e_prev
    )
    var len2 = max(r1 * r1 + r2 * r2, PatchF32(1e-16))
    return (gap - reach - noise) / sqrt(len2)


@always_inline
def _corner_bits(s: PatchF32) -> UInt32:
    return UInt32(pack_bits(s.gt(PatchF32(0.0)))) & 7


@always_inline
def _edge_code(axis: Int, corner: UInt32) -> UInt32:
    """Names the box edge parallel to `axis` that passes through a corner."""
    var next = (axis + 1) % 3
    var prev = (axis + 2) % 3
    return UInt32(axis) | (((corner >> UInt32(next)) & 1) << 2) | (((corner >> UInt32(prev)) & 1) << 3)


comptime _U_SIGN = PatchF32(-1.0, 1.0, 1.0, -1.0)  # Face corners in cyclic order, first axis
comptime _V_SIGN = PatchF32(-1.0, -1.0, 1.0, 1.0)  # Face corners in cyclic order, second axis
comptime _SIDE_VERTEX: UInt32 = 4                  # The edge starts inside: the point is its corner


struct _Polygon:
    """Incident face cut by the reference face, in reference face coordinates.

    Slots 0..3 hold the start of each incident edge inside the reference face, 4..7 its end when a
    side plane cuts it, and 8..11 the reference corners under the incident face. `mask` marks the
    slots in use, at most eight. `side` is the side plane (-x, +x, -y, +y) that made slots 0..7.
    """

    var x: Array[Float32, 16]
    var y: Array[Float32, 16]
    var depth: Array[Float32, 16]
    var side: Array[UInt32, 8]
    var mask: UInt32

    @always_inline
    def __init__(out self):
        self.x = Array[Float32, 16](uninitialized=True)
        self.y = Array[Float32, 16](uninitialized=True)
        self.depth = Array[Float32, 16](uninitialized=True)
        self.side = Array[UInt32, 8](uninitialized=True)
        self.mask = 0

    @always_inline
    def store(mut self, group: Int, x: PatchF32, y: PatchF32, depth: PatchF32, on: SIMD[DType.bool, 4]):
        self.x.unsafe_ptr().unsafe_store[width=4](group * 4, x)
        self.y.unsafe_ptr().unsafe_store[width=4](group * 4, y)
        self.depth.unsafe_ptr().unsafe_store[width=4](group * 4, depth)
        self.mask |= UInt32(pack_bits(on)) << UInt32(group * 4)

    def keep_four(mut self, tie: Float32):
        """Drops points until four are left: the deepest one, and the three that span the largest
        support area with it. Points within `tie` of the deepest count as equally deep, and the
        extreme one of them is taken, so the choice does not follow the rounding of the depths."""
        var slot = Array[Int, 8](fill=0)
        var x = TileF32(0.0)
        var y = TileF32(0.0)
        var depth = TileF32(3.0e38)
        var n = 0
        var left = self.mask
        while left != 0:
            var k = Int(count_trailing_zeros(left))
            left &= left - 1
            slot[n] = k
            x[n] = self.x[k]
            y[n] = self.y[k]
            depth[n] = self.depth[k]
            n += 1
        var near = depth.le(TileF32(depth.reduce_min() + tie))
        var reach = near.select(x + y * TileF32(0.61803399), TileF32(-3.0e38))
        var first = _lane_of(reach, reach.reduce_max())
        # Unused lanes sit on the first point and span no area.
        var used = depth.lt(TileF32(3.0e38))
        var dx = used.select(x - TileF32(x[first]), TileF32(0.0))
        var dy = used.select(y - TileF32(y[first]), TileF32(0.0))
        var best_area = Float32(-1.0)
        var across = first
        var left_side = first
        var right_side = first
        for j in range(n):
            if j == first:
                continue
            var area = dy * TileF32(dx[j]) - dx * TileF32(dy[j])
            var hi = area.reduce_max()
            var lo = area.reduce_min()
            if hi - lo > best_area:
                best_area = hi - lo
                across = j
                left_side = _lane_of(area, hi)
                right_side = _lane_of(area, lo)
        self.mask = (
            (UInt32(1) << UInt32(slot[first])) | (UInt32(1) << UInt32(slot[across]))
            | (UInt32(1) << UInt32(slot[left_side])) | (UInt32(1) << UInt32(slot[right_side]))
        )


@always_inline
def _lane_of(v: TileF32, value: Float32) -> Int:
    return Int(count_trailing_zeros(UInt32(pack_bits(v.eq(TileF32(value))))))


@always_inline
def _finite_divisor(v: PatchF32) -> PatchF32:
    return abs(v).lt(PatchF32(1e-20)).select(PatchF32(1e-20), v)


def _collide_faces(
    frame: ShapeAxes, origin: PatchF32, half: PatchF32,
    inc_half: PatchF32, c: PatchF32, m0: PatchF32, m1: PatchF32, m2: PatchF32,
    i: Int, sep: Float32, margin: Float32, tie: Float32, least: Float32, reference_is_a: Bool, mut out: ContactSet,
):
    """Clips the incident box against face `i` of the reference box.

    `frame`, `origin` and `half` place the reference box relative to the center of A. `c` and
    `m0..m2` are the center and the axes of the incident box in the reference frame.
    """
    var i1 = 1 if i == 0 else (2 if i == 1 else 0)
    var i2 = 2 if i == 0 else (0 if i == 1 else 1)
    var s = Float32(1.0) if c[i] >= Float32(0.0) else Float32(-1.0)
    var along = PatchF32(m0[i], m1[i], m2[i], 0.0)
    var k = _best_axis(abs(along))[0]
    var k1 = 1 if k == 0 else (2 if k == 1 else 0)
    var k2 = 2 if k == 0 else (0 if k == 1 else 1)
    var mk = m0 if k == 0 else (m1 if k == 1 else m2)
    var mk1 = m1 if k == 0 else (m2 if k == 1 else m0)
    var mk2 = m2 if k == 0 else (m0 if k == 1 else m1)
    var sk = Float32(-1.0) if s * along[k] > Float32(0.0) else Float32(1.0)

    # Reference face coordinates: (axis i1, axis i2, axis i).
    var h = _cycle(half, i)
    var u = _cycle(mk1, i) * inc_half[k1]
    var v = _cycle(mk2, i) * inc_half[k2]
    var f = _cycle(c, i) + _cycle(mk, i) * (sk * inc_half[k])
    var slack_x = h[0] * CLIP_SLACK
    var slack_y = h[1] * CLIP_SLACK

    # Faces that meet only along an edge or at a corner carry nothing, and a box inside a stacked
    # block has 18 such neighbors. They touch once they share `least` of the face or overlap by more than the slack.
    var gap = abs(f) - abs(u) - abs(v) - h
    if (gap[0] >= -h[0] * least and sep > -(slack_x + tie)) or (gap[1] >= -h[1] * least and sep > -(slack_y + tie)):
        out.grazes = gap[0] < -slack_x and gap[1] < -slack_y
        out.normal = _vec3(frame.axis(i) * (s if reference_is_a else -s))
        return

    var x = _U_SIGN * u[0] + (_V_SIGN * v[0] + f[0])
    var y = _U_SIGN * u[1] + (_V_SIGN * v[1] + f[1])
    var depth = (_U_SIGN * u[2] + (_V_SIGN * v[2] + f[2])) * s - h[2]
    var dx = PatchF32(u[0], v[0], -u[0], -v[0]) * Float32(2.0)
    var dy = PatchF32(u[1], v[1], -u[1], -v[1]) * Float32(2.0)
    var dd = PatchF32(u[2], v[2], -u[2], -v[2]) * (Float32(2.0) * s)

    # Part [t0, t1] of each incident edge between both pairs of side planes.
    var inv_x = PatchF32(1.0) / _finite_divisor(dx)
    var inv_y = PatchF32(1.0) / _finite_divisor(dy)
    var xa = (PatchF32(-h[0] - slack_x) - x) * inv_x
    var xb = (PatchF32(h[0] + slack_x) - x) * inv_x
    var ya = (PatchF32(-h[1] - slack_y) - y) * inv_y
    var yb = (PatchF32(h[1] + slack_y) - y) * inv_y
    var x_in = min(xa, xb)
    var y_in = min(ya, yb)
    var x_out = max(xa, xb)
    var y_out = max(ya, yb)
    var zero = PatchF32(0.0)
    var one = PatchF32(1.0)
    var t0 = max(max(x_in, y_in), zero)
    var t1 = min(min(x_out, y_out), one)

    var poly = _Polygon()
    var limit = PatchF32(margin)
    var d0 = dd * t0 + depth
    var d1 = dd * t1 + depth
    poly.store(0, dx * t0 + x, dy * t0 + y, d0, t0.le(t1) & t0.lt(one) & d0.le(limit))
    poly.store(1, dx * t1 + x, dy * t1 + y, d1, t0.lt(t1) & t1.lt(one) & d1.le(limit))
    var rising_x = inv_x.gt(zero)
    var rising_y = inv_y.gt(zero)
    var enter = x_in.ge(y_in).select(
        rising_x.select(PatchU32(0), PatchU32(1)), rising_y.select(PatchU32(2), PatchU32(3))
    )
    var leave = x_out.le(y_out).select(
        rising_x.select(PatchU32(1), PatchU32(0)), rising_y.select(PatchU32(3), PatchU32(2))
    )
    poly.side.unsafe_ptr().unsafe_store[width=4](0, t0.gt(zero).select(enter, PatchU32(_SIDE_VERTEX)))
    poly.side.unsafe_ptr().unsafe_store[width=4](4, leave)

    # Reference corners under the incident face. The slack mirrors the one of the side planes, so
    # a corner is counted exactly when no clipped edge already stands for it.
    var det = u[0] * v[1] - u[1] * v[0]
    var cx = _U_SIGN * h[0]
    var cy = _V_SIGN * h[1]
    var px = cx - f[0]
    var py = cy - f[1]
    var na = px * v[1] - py * v[0]
    var nb = py * u[0] - px * u[1]
    var room_a = abs(det) - (slack_x * abs(v[1]) + slack_y * abs(v[0]))
    var room_b = abs(det) - (slack_x * abs(u[1]) + slack_y * abs(u[0]))
    var inv_det = Float32(1.0) / det if abs(det) > Float32(1e-30) else Float32(0.0)
    var d2 = ((na * u[2] + nb * v[2]) * inv_det + f[2]) * s - h[2]
    poly.store(2, cx, cy, d2, abs(na).lt(PatchF32(room_a)) & abs(nb).lt(PatchF32(room_b)) & d2.le(limit))

    var face_bits = (UInt32(1) << UInt32(i)) if s > Float32(0.0) else UInt32(0)
    var inc_bits = (UInt32(1) << UInt32(k)) if sk > Float32(0.0) else UInt32(0)
    out.normal = _vec3(frame.axis(i) * (s if reference_is_a else -s))

    if poly.mask == 0:
        if sep > Float32(0.0):
            return
        # The boxes overlap, but outside the clipped incident face: keep the deepest corner.
        var corner = _signs(along * -s)
        var p = c + m0 * (corner[0] * inc_half[0]) + m1 * (corner[1] * inc_half[1]) + m2 * (corner[2] * inc_half[2])
        var q = _cycle(p, i)
        var lx = min(max(q[0], -h[0]), h[0])
        var ly = min(max(q[1], -h[1]), h[1])
        var w = frame.axis(i1) * lx + frame.axis(i2) * ly + frame.axis(i) * (s * (h[2] + Float32(0.5) * sep))
        out.push(_vec3(w + origin), sep, (ID_VERTEX_B if reference_is_a else ID_VERTEX_A) | _corner_bits(corner))
        return

    if Int(pop_count(poly.mask)) > MAX_PATCH_POINTS:
        poly.keep_four(tie)

    # The names of all slots, since which ones are left is hard to predict
    var ring_x = PatchU32(0, 1, 1, 0)
    var ring_y = PatchU32(0, 0, 1, 1)
    var ref_kind = ID_VERTEX_A if reference_is_a else ID_VERTEX_B
    var inc_kind = ID_VERTEX_B if reference_is_a else ID_VERTEX_A
    var inc_corner = (ring_x << UInt32(k1)) | (ring_y << UInt32(k2)) | inc_bits
    var inc_high = inc_bits >> UInt32(k)
    var ref_high = face_bits >> UInt32(i)
    var inc_edge = PatchU32(UInt32(k1), UInt32(k2), UInt32(k1), UInt32(k2)) | PatchU32(
        inc_high << 3, (inc_high << 2) | 8, (inc_high << 3) | 4, inc_high << 2
    )
    var names = Array[UInt32, 12](uninitialized=True)
    comptime for g in range(2):
        var side = poly.side.unsafe_ptr().unsafe_load[width=4](4 * g)
        var high = side & 1
        var ref_edge = side.lt(PatchU32(2)).select(
            (high << 3) | (UInt32(i2) | (ref_high << 2)), (high << 2) | (UInt32(i1) | (ref_high << 3))
        )
        var crossing = (ref_edge << 4) | inc_edge if reference_is_a else (inc_edge << 4) | ref_edge
        names.unsafe_ptr().unsafe_store[width=4](
            4 * g, side.eq(PatchU32(_SIDE_VERTEX)).select(inc_corner | inc_kind, crossing | ID_CROSSING)
        )
    names.unsafe_ptr().unsafe_store[width=4](8, (ring_x << UInt32(i1)) | (ring_y << UInt32(i2)) | (ref_kind | face_bits))

    var left = poly.mask
    var n = Int(pop_count(left))
    var slot = Array[Int, 4](uninitialized=True)
    var ids = PatchU32(0)
    comptime for a in range(4):
        slot[a] = Int(count_trailing_zeros(left)) if left != 0 else 0
        ids[a] = names[slot[a]] if left != 0 else 0
        left &= left - 1
    var fx = PatchF32(poly.x[slot[0]], poly.x[slot[1]], poly.x[slot[2]], poly.x[slot[3]])
    var fy = PatchF32(poly.y[slot[0]], poly.y[slot[1]], poly.y[slot[2]], poly.y[slot[3]])
    var fd = PatchF32(poly.depth[slot[0]], poly.depth[slot[1]], poly.depth[slot[2]], poly.depth[slot[3]])
    var fz = (fd * Float32(0.5) + h[2]) * s
    var ax = frame.axis(i1)
    var ay = frame.axis(i2)
    var az = frame.axis(i)
    out.x = fx * ax[0] + fy * ay[0] + fz * az[0] + origin[0]
    out.y = fx * ax[1] + fy * ay[1] + fz * az[1] + origin[1]
    out.z = fx * ax[2] + fy * ay[2] + fz * az[2] + origin[2]
    out.sep = fd
    out.id = ids
    out.count = n


@always_inline
def _vec3(v: PatchF32) -> Vec3f:
    return Vec3f(v[0], v[1], v[2])


def _collide_edges(
    frame: ShapeAxes, ha: PatchF32, hb: PatchF32, t: PatchF32,
    r0: PatchF32, r1: PatchF32, r2: PatchF32, i: Int, j: Int, margin: Float32, mut out: ContactSet,
):
    """One point where edge direction `i` of A crosses edge direction `j` of B, worked in the frame of A."""
    var i1 = 1 if i == 0 else (2 if i == 1 else 0)
    var i2 = 2 if i == 0 else (0 if i == 1 else 1)
    var w = r0 if j == 0 else (r1 if j == 1 else r2)
    var n = PatchF32(0.0)
    n[i1] = -w[i2]
    n[i2] = w[i1]
    var len2 = w[i1] * w[i1] + w[i2] * w[i2]
    var inv = Float32(1.0) / sqrt(len2)
    n = n * (inv if _dot3(t, n) >= Float32(0.0) else -inv)

    # Center of the edge of each box that reaches furthest towards the other one.
    var corner_a = _signs(n)
    var corner_b = -_signs(PatchF32(_dot3(n, r0), _dot3(n, r1), _dot3(n, r2), 0.0))
    var pa = corner_a * ha
    pa[i] = 0.0
    var eb = corner_b * hb
    eb[j] = 0.0
    var pb = t + r0 * eb[0] + r1 * eb[1] + r2 * eb[2]
    var d = pb - pa
    var sep = _dot3(d, n)
    if sep > margin:
        return

    var b = w[i]
    var du = d[i]
    var dw = _dot3(d, w)
    var sa = (du - b * dw) / len2
    var sb = (b * du - dw) / len2
    var ea = ha[i]
    var ew = hb[j]
    if abs(sa) > ea or abs(sb) > ew:
        # Separated edges that do not cross are not the closest features.
        if sep > Float32(0.0) and (abs(sa) > ea * (Float32(1.0) + CLIP_SLACK) or abs(sb) > ew * (Float32(1.0) + CLIP_SLACK)):
            return
        sa = min(max(sa, -ea), ea)
        sb = min(max(sa * b - dw, -ew), ew)
        sa = min(max(sb * b + du, -ea), ea)
    pa[i] = sa
    var mid = (pa + pb + w * sb) * Float32(0.5)
    out.normal = _vec3(frame.to_world(n))
    out.push(
        _vec3(frame.to_world(mid)), sep,
        ID_CROSSING | (_edge_code(i, _corner_bits(corner_a)) << 4) | _edge_code(j, _corner_bits(corner_b)),
    )


def collide_boxes(
    ha: Vec3f, qa: Quat, hb: Vec3f, qb: Quat, d: Vec3f, margin: Float32, mut out: ContactSet, least: Float32 = CLIP_SLACK
):
    """Fills an empty `out` with the contact of box A at the origin and box B at `d`. Faces that share less than
    `least` of the reference face have none."""
    var a = ShapeAxes.of(qa)
    var b = ShapeAxes.of(qb)
    var ea = PatchF32(ha.x, ha.y, ha.z, 0.0)
    var eb = PatchF32(hb.x, hb.y, hb.z, 0.0)
    var shift = PatchF32(d.x, d.y, d.z, 0.0)
    var unused = PatchF32(0.0, 0.0, 0.0, 3.0e38)

    # Faces of A: B's center and axes in the frame of A.
    var t = a.to_local(shift)
    var r0 = a.to_local(b.x)
    var r1 = a.to_local(b.y)
    var r2 = a.to_local(b.z)
    var q0 = abs(r0)
    var q1 = abs(r1)
    var q2 = abs(r2)
    var sep_a = abs(t) - ea - (q0 * eb[0] + q1 * eb[1] + q2 * eb[2]) - unused
    var ia, face_a = _best_axis(sep_a)
    if face_a > margin:
        return

    # Faces of B.
    var tb = PatchF32(_dot3(t, r0), _dot3(t, r1), _dot3(t, r2), 0.0)
    var sep_b = abs(tb) - eb - PatchF32(_dot3(q0, ea), _dot3(q1, ea), _dot3(q2, ea), 0.0) - unused
    var ib, face_b = _best_axis(sep_b)
    if face_b > margin:
        return

    var size_a = ha.x + ha.y + ha.z
    var size_b = hb.x + hb.y + hb.z
    var noise = AXIS_NOISE * (size_a + size_b + abs(t[0]) + abs(t[1]) + abs(t[2]))
    var thinnest = min(min(min(ha.x, ha.y), ha.z), min(min(hb.x, hb.y), hb.z))
    var bias = AXIS_BIAS * thinnest + Float32(2.0) * noise

    # Edge pairs.
    var sep_x = _edge_axes(t, ea, r0, q0, q1, q2, eb[1], eb[2], noise) - unused
    var sep_y = _edge_axes(t, ea, r1, q1, q2, q0, eb[2], eb[0], noise) - unused
    var sep_z = _edge_axes(t, ea, r2, q2, q0, q1, eb[0], eb[1], noise) - unused
    var ex, edge = _best_axis(sep_x)
    var j = 0
    var ey, sy = _best_axis(sep_y)
    if sy > edge:
        ex = ey
        edge = sy
        j = 1
    var ez, sz = _best_axis(sep_z)
    if sz > edge:
        ex = ez
        edge = sz
        j = 2
    if edge > margin:
        return

    # The larger box is preferred as the reference, whichever comes first in the pair.
    var use_a = face_b <= face_a + bias if size_a >= size_b else face_a > face_b + bias
    var face = face_a if use_a else face_b
    if edge > face + bias:
        _collide_edges(a, ea, eb, t, r0, r1, r2, ex, j, margin, out)
    elif use_a:
        _collide_faces(a, PatchF32(0.0), ea, eb, t, r0, r1, r2, ia, face_a, margin, bias, least, True, out)
    else:
        # A in the frame of B: the transposed rotation and the opposite offset.
        _collide_faces(
            b, shift, eb, ea, -tb,
            PatchF32(r0[0], r1[0], r2[0], 0.0), PatchF32(r0[1], r1[1], r2[1], 0.0), PatchF32(r0[2], r1[2], r2[2], 0.0),
            ib, face_b, margin, bias, least, False, out,
        )
