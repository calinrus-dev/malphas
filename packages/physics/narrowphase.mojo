"""Narrowphase: contact points between two placed shapes, or between a shape and a plane.

Shapes are given as in `BodyDesc`: sphere (r, r, r), box half extents, capsule (r, half_h, r) with
its segment along local Y. Every function works relative to the center of body A.
"""

from std.math import sqrt
from math.vec import TileF32, Vec3f
from math.xform import Quat
from .box_contact import (
    AXIS_BIAS, AXIS_NOISE, CLIP_SLACK, ID_VERTEX_A, ShapeAxes, _best_axis, _corner_bits, _dot3, _vec3, collide_boxes,
)
from .contact import ContactSet, PatchF32, tangent_basis
from .hull_bodies import collide_hull_bodies
from .mesh_contact import collide_mesh_bodies
from .types import SHAPE_BOX, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_MESH, SHAPE_PLANE, SHAPE_SPHERE
from .world import PhysicsWorld, body_quat, load_vec3

# Two round shapes side by side touch along a line. Its half length is where the lateral offset of
# the axes reaches this share of the summed radii, so it shrinks to a point as they turn apart.
comptime LINE_SPREAD: Float32 = 0.05
comptime LINE_MIN: Float32 = 0.2  # Shorter lines, as a share of the radii, are one point

comptime ID_POINT: UInt32 = 1  # Single point of a round shape
comptime ID_LOW: UInt32 = 2    # Lower and upper end of a line contact, along the capsule axis
comptime ID_HIGH: UInt32 = 3


@always_inline
def _capsule_axis(q: Quat) -> Vec3f:
    return q.rotate_vec3(Vec3f(0.0, 1.0, 0.0))


@always_inline
def _clamp(x: Float32, lo: Float32, hi: Float32) -> Float32:
    return min(max(x, lo), hi)


@always_inline
def _push_round(mut out: ContactSet, core: Vec3f, sep: Float32, id: UInt32):
    """Point of round shape A whose core touches B at `core`, halfway between both surfaces."""
    out.push(core + out.normal * (out.radius_a + Float32(0.5) * sep), sep, id)


def _collide_points(core_a: Vec3f, ra: Float32, core_b: Vec3f, rb: Float32, fallback: Vec3f, margin: Float32, mut out: ContactSet):
    """Two balls around core points. `fallback` is the unit normal of coincident ones."""
    var v = core_b - core_a
    var dist = v.length()
    var sep = dist - ra - rb
    if sep > margin:
        return
    out.normal = v * (Float32(1.0) / dist) if dist > Float32(1e-18) else fallback
    out.radius_a = ra
    out.radius_b = rb
    _push_round(out, core_a, sep, ID_POINT)


def _collide_sphere_box(r: Float32, box: ShapeAxes, e: PatchF32, d: Vec3f, margin: Float32, mut out: ContactSet):
    """Sphere A at the origin, box B at `d`."""
    var local = box.to_local(PatchF32(-d.x, -d.y, -d.z, 0.0))
    var off = local - min(max(local, -e), e)
    var dist2 = _dot3(off, off)
    var dist: Float32
    var outward: PatchF32
    if dist2 > Float32(1e-30):
        dist = sqrt(dist2)
        outward = off * (Float32(1.0) / dist)
    else:
        # Center inside the box: leave through the nearest face.
        var i, depth = _best_axis(abs(local) - e)
        dist = depth
        outward = PatchF32(0.0)
        outward[i] = Float32(-1.0) if local[i] < Float32(0.0) else Float32(1.0)
    var sep = dist - r
    if sep > margin:
        return
    out.normal = -_vec3(box.to_world(outward))
    out.radius_a = r
    _push_round(out, Vec3f(0.0, 0.0, 0.0), sep, ID_POINT)


@always_inline
def _push_line(
    mut out: ContactSet, u: Vec3f, lo: Float32, sep_lo: Float32, hi: Float32, sep_hi: Float32, margin: Float32
):
    if sep_lo <= margin:
        _push_round(out, u * lo, sep_lo, ID_LOW)
    if sep_hi <= margin:
        _push_round(out, u * hi, sep_hi, ID_HIGH)


def _collide_capsules(
    ra: Float32, ha: Float32, ua: Vec3f, rb: Float32, hb: Float32, ub: Vec3f, d: Vec3f, margin: Float32, mut out: ContactSet
):
    """Capsule A at the origin, capsule B at `d`: closest points of the segments, or both ends of
    their common stretch while the axes stay close to parallel."""
    var radii = ra + rb
    var cross = ua.cross(ub)
    var sin2 = cross.length_sq()
    var b = ua.dot(ub)
    var da = d.dot(ua)
    var db = d.dot(ub)

    # Stretch of A next to B, in the parameter of A.
    var lo = max(-ha, da - hb * abs(b))
    var hi = min(ha, da + hb * abs(b))
    var s = (lo + hi) * Float32(0.5)
    if sin2 > Float32(1e-10):
        s = (da - b * db) / sin2
    s = _clamp(s, -ha, ha)
    var t = _clamp(b * s - db, -hb, hb)
    s = _clamp(da + b * t, -ha, ha)

    var v = d + ub * t - ua * s
    var dist = v.length()
    if dist - radii > margin:
        return
    if dist > Float32(1e-6) * radii:
        out.normal = v * (Float32(1.0) / dist)
    elif sin2 > Float32(1e-10):
        out.normal = cross * (Float32(1.0) / sqrt(sin2))
    else:
        out.normal = tangent_basis(ua)[0]
    out.radius_a = ra
    out.radius_b = rb

    var spread = LINE_SPREAD * radii / sqrt(max(sin2, Float32(1e-20)))
    lo = max(lo, s - spread)
    hi = min(hi, s + spread)
    if hi - lo > LINE_MIN * radii:
        for k in range(2):
            var sk = lo if k == 0 else hi
            var tk = _clamp((sk - da) / b, -hb, hb)
            var gap = d + ub * tk - ua * sk
            var sep = gap.dot(out.normal) - radii
            if sep <= margin:
                # The axes lean apart by less than the spread: halve what is left of it.
                var side = gap - out.normal * (sep + radii)
                _push_round(out, ua * sk + side * Float32(0.5), sep, ID_LOW if k == 0 else ID_HIGH)
        if out.count > 0:
            return
    _push_round(out, ua * s, dist - radii, ID_POINT)


@always_inline
def _segment_slope(t: TileF32, c: PatchF32, u: PatchF32, e: PatchF32) -> TileF32:
    """Half the derivative of the squared distance from the point c + u t to the box."""
    var g = TileF32(0.0)
    for i in range(3):
        var p = t * TileF32(u[i]) + TileF32(c[i])
        g += (p - min(max(p, TileF32(-e[i])), TileF32(e[i]))) * TileF32(u[i])
    return g


def _closest_on_segment(c: PatchF32, u: PatchF32, h: Float32, e: PatchF32) -> Float32:
    """Exact minimizer over |t| <= h of the distance from c + u t to the box |x| <= e.

    The squared distance is convex and piecewise quadratic, so its slope is linear between the
    six parameters where the line crosses a face plane. Its sign at those and at both ends
    brackets the root, and one linear interpolation finds it.
    """
    var safe = abs(u).lt(PatchF32(1e-20)).select(PatchF32(1e-20), u)
    var a = (-e - c) / safe
    var b = (e - c) / safe
    var t = min(max(TileF32(a[0], a[1], a[2], -h, b[0], b[1], b[2], h), TileF32(-h)), TileF32(h))
    var g = _segment_slope(t, c, u, e)
    var flat = g.eq(TileF32(0.0))
    if flat.reduce_or():
        var first = flat.select(t, TileF32(h)).reduce_min()
        var last = flat.select(t, TileF32(-h)).reduce_max()
        return (first + last) * Float32(0.5)
    var falling = g.lt(TileF32(0.0))
    var lo = falling.select(t, TileF32(-h)).reduce_max()
    var hi = falling.select(TileF32(h), t).reduce_min()
    if lo >= hi:
        return lo
    var ends = _segment_slope(TileF32(lo, hi, hi, hi, hi, hi, hi, hi), c, u, e)
    if ends[1] <= ends[0]:
        return (lo + hi) * Float32(0.5)
    return _clamp(lo - ends[0] * (hi - lo) / (ends[1] - ends[0]), lo, hi)


@always_inline
def _slab(c: Float32, u: Float32, e: Float32, mut lo: Float32, mut hi: Float32):
    """Cuts [lo, hi] down to the parameters where |c + u t| <= e."""
    if abs(u) < Float32(1e-20):
        return
    var inv = Float32(1.0) / u
    var a = (-e - c) * inv
    var b = (e - c) * inv
    lo = max(lo, min(a, b))
    hi = min(hi, max(a, b))


def _collide_capsule_box(
    r: Float32, h: Float32, ua: Vec3f, box: ShapeAxes, e: PatchF32, d: Vec3f, margin: Float32, mut out: ContactSet
):
    """Capsule A at the origin with unit axis `ua`, box B at `d`. The work is done in the box frame,
    where `side` points from the box towards the capsule."""
    var c = box.to_local(PatchF32(-d.x, -d.y, -d.z, 0.0))
    var u = box.to_local(PatchF32(ua.x, ua.y, ua.z, 0.0))
    var size = e[0] + e[1] + e[2] + h + abs(c[0]) + abs(c[1]) + abs(c[2])
    var noise = AXIS_NOISE * size

    var t = _closest_on_segment(c, u, h, e)
    var p = c + u * t
    var off = p - min(max(p, -e), e)
    var dist = sqrt(_dot3(off, off))
    if dist - r > margin:
        return
    out.radius_a = r

    var axis = -1  # Face axis, or the edge direction of a line along an edge
    var on_face = False
    var side = PatchF32(0.0)
    var apart = dist > Float32(8.0) * noise
    if apart:
        side = off * (Float32(1.0) / dist)
        var clear = abs(side).gt(PatchF32(1e-4))
        var outside = (1 if clear[0] else 0) + (1 if clear[1] else 0) + (1 if clear[2] else 0)
        if outside == 1:
            axis = 0 if clear[0] else (1 if clear[1] else 2)
            on_face = True
        elif outside == 2:
            axis = 0 if not clear[0] else (1 if not clear[1] else 2)
    else:
        # The segment reaches into the box: least overlap over its faces and edge crossings.
        var face, depth = _best_axis(abs(c) - e - abs(u) * h)
        var u1 = u.shuffle[1, 2, 0, 3]()
        var u2 = u.shuffle[2, 0, 1, 3]()
        var gap = c.shuffle[1, 2, 0, 3]() * u2 - c.shuffle[2, 0, 1, 3]() * u1
        var reach = e.shuffle[1, 2, 0, 3]() * abs(u2) + e.shuffle[2, 0, 1, 3]() * abs(u1)
        var len2 = max(u1 * u1 + u2 * u2, PatchF32(1e-16))
        var edge, cut = _best_axis((abs(gap) - reach - PatchF32(noise)) / sqrt(len2))
        var bias = AXIS_BIAS * min(min(e[0], e[1]), min(e[2], r)) + Float32(2.0) * noise
        if cut > depth + bias:
            var i1 = 1 if edge == 0 else (2 if edge == 1 else 0)
            var i2 = 2 if edge == 0 else (0 if edge == 1 else 1)
            var inv = Float32(1.0) / sqrt(len2[edge])
            if gap[edge] < Float32(0.0):
                inv = -inv
            side[i1] = u[i2] * inv
            side[i2] = -u[i1] * inv
            # Parameter where the segment passes the box edge that reaches furthest along `side`.
            var x1 = (e[i1] if side[i1] >= Float32(0.0) else -e[i1]) - c[i1]
            var x2 = (e[i2] if side[i2] >= Float32(0.0) else -e[i2]) - c[i2]
            t = _clamp((x1 * side[i2] - x2 * side[i1]) / (u[i1] * side[i2] - u[i2] * side[i1]), -h, h)
            dist = (
                (c[i1] + u[i1] * t) * side[i1] + (c[i2] + u[i2] * t) * side[i2]
                - e[i1] * abs(side[i1]) - e[i2] * abs(side[i2])
            )
        else:
            axis = face
            on_face = True

    var lo = t
    var hi = t
    var sep_lo = dist
    var sep_hi = dist
    if on_face:
        var i1 = 1 if axis == 0 else (2 if axis == 1 else 0)
        var i2 = 2 if axis == 0 else (0 if axis == 1 else 1)
        var towards = side[axis] if apart else c[axis]
        var s = Float32(-1.0) if towards < Float32(0.0) else Float32(1.0)
        side = PatchF32(0.0)
        side[axis] = s
        lo = -h
        hi = h
        _slab(c[i1], u[i1], e[i1], lo, hi)
        _slab(c[i2], u[i2], e[i2], lo, hi)
        if lo > hi:
            # Rounding left no common stretch: the closest point stands for it.
            lo = t
            hi = t
        sep_lo = (c[axis] + u[axis] * lo) * s - e[axis]
        sep_hi = (c[axis] + u[axis] * hi) * s - e[axis]
    elif axis >= 0:
        var sin2 = Float32(1.0) - u[axis] * u[axis]
        var spread = LINE_SPREAD * r / sqrt(max(sin2, Float32(1e-20)))
        lo = max(-h, t - spread)
        hi = min(h, t + spread)
        _slab(c[axis], u[axis], e[axis], lo, hi)
        var bend = _dot3(u, side)
        sep_lo = dist + bend * (lo - t)
        sep_hi = dist + bend * (hi - t)

    out.normal = -_vec3(box.to_world(side))
    if hi - lo > LINE_MIN * r:
        _push_line(out, ua, lo, sep_lo - r, hi, sep_hi - r, margin)
        if out.count > 0:
            return
    if on_face:
        # A short stretch is one point, at its closer end.
        t = lo if sep_lo <= sep_hi else hi
        dist = min(sep_lo, sep_hi)
    _push_round(out, ua * t, dist - r, ID_POINT)


def collide_shapes(
    kind_a: UInt32,
    ha: Vec3f,
    qa: Quat,
    kind_b: UInt32,
    hb: Vec3f,
    qb: Quat,
    d: Vec3f,
    margin: Float32,
    mut out: ContactSet,
    least: Float32 = CLIP_SLACK,
) -> Bool:
    """Contact of shape A at the origin with shape B at `d`, both in world axes.

    Reports the points closer than `margin`; `out` is overwritten. Neither shape may be a plane. `least` is
    that of `collide_boxes`.
    """
    out = ContactSet.empty()
    var origin = Vec3f(0.0, 0.0, 0.0)
    var up = Vec3f(0.0, 1.0, 0.0)
    if kind_a == SHAPE_BOX and kind_b == SHAPE_BOX:
        collide_boxes(ha, qa, hb, qb, d, margin, out, least)
    elif kind_a == SHAPE_SPHERE:
        if kind_b == SHAPE_SPHERE:
            _collide_points(origin, ha.x, d, hb.x, up, margin, out)
        elif kind_b == SHAPE_CAPSULE:
            var u = _capsule_axis(qb)
            var s = _clamp(-d.dot(u), -hb.y, hb.y)
            _collide_points(origin, ha.x, d + u * s, hb.x, tangent_basis(u)[0], margin, out)
        else:
            _collide_sphere_box(ha.x, ShapeAxes.of(qb), PatchF32(hb.x, hb.y, hb.z, 0.0), d, margin, out)
    elif kind_b == SHAPE_SPHERE or (kind_a == SHAPE_BOX and kind_b == SHAPE_CAPSULE):
        # Rounder shape first, then exchange the roles.
        if kind_a == SHAPE_CAPSULE:
            var u = _capsule_axis(qa)
            var s = _clamp(d.dot(u), -ha.y, ha.y)
            _collide_points(origin, hb.x, u * s - d, ha.x, tangent_basis(u)[0], margin, out)
        elif kind_b == SHAPE_SPHERE:
            _collide_sphere_box(hb.x, ShapeAxes.of(qa), PatchF32(ha.x, ha.y, ha.z, 0.0), -d, margin, out)
        else:
            _collide_capsule_box(
                hb.x, hb.y, _capsule_axis(qb), ShapeAxes.of(qa), PatchF32(ha.x, ha.y, ha.z, 0.0), -d, margin, out
            )
        out.flip(d)
    elif kind_b == SHAPE_CAPSULE:
        _collide_capsules(ha.x, ha.y, _capsule_axis(qa), hb.x, hb.y, _capsule_axis(qb), d, margin, out)
    else:
        _collide_capsule_box(ha.x, ha.y, _capsule_axis(qa), ShapeAxes.of(qb), PatchF32(hb.x, hb.y, hb.z, 0.0), d, margin, out)
    return out.count > 0


def collide_plane(
    kind_a: UInt32, ha: Vec3f, qa: Quat, height: Float32, n: Vec3f, margin: Float32, mut out: ContactSet
) -> Bool:
    """Contact of shape A, whose center is `height` above the plane, with the half-space under it.

    `n` is the unit plane normal, pointing out of the solid. `out` is overwritten.
    """
    out = ContactSet.empty()
    out.normal = -n
    if kind_a == SHAPE_BOX:
        # The face most opposed to the normal holds the deepest corner and its neighbours.
        var axes = ShapeAxes.of(qa)
        var h = PatchF32(ha.x, ha.y, ha.z, 0.0)
        var slope = axes.to_local(PatchF32(n.x, n.y, n.z, 0.0))
        var k = _best_axis(abs(slope))[0]
        var k1 = 1 if k == 0 else (2 if k == 1 else 0)
        var k2 = 2 if k == 0 else (0 if k == 1 else 1)
        for i in range(4):
            var corner = PatchF32(0.0)
            corner[k] = Float32(1.0) if slope[k] < Float32(0.0) else Float32(-1.0)
            corner[k1] = Float32(1.0) if i == 1 or i == 2 else Float32(-1.0)
            corner[k2] = Float32(1.0) if i >= 2 else Float32(-1.0)
            var p = corner * h
            var sep = height + _dot3(p, slope)
            if sep <= margin:
                out.push(_vec3(axes.to_world(p)) - n * (Float32(0.5) * sep), sep, ID_VERTEX_A | _corner_bits(corner))
        return out.count > 0

    out.radius_a = ha.x
    var u = _capsule_axis(qa) * ha.y if kind_a == SHAPE_CAPSULE else Vec3f(0.0, 0.0, 0.0)
    var rise = u.dot(n)
    if kind_a == SHAPE_CAPSULE and ha.y > LINE_MIN * Float32(0.5) * ha.x:
        _push_line(out, u, Float32(-1.0), height - rise - ha.x, Float32(1.0), height + rise - ha.x, margin)
        return out.count > 0
    var sep = height - abs(rise) - ha.x
    if sep <= margin:
        _push_round(out, u * (Float32(-1.0) if rise > Float32(0.0) else Float32(1.0)), sep, ID_POINT)
    return out.count > 0


def collide_bodies(
    world: PhysicsWorld, a: Int, b: Int, margin: Float32, mut out: ContactSet, least: Float32 = CLIP_SLACK
) -> Bool:
    """Contact points of two bodies. Only `b` may be a plane. A mesh gives its deepest patch. `least` is that
    of `collide_boxes`."""
    var shape = world.u32_col(world.off_shape)
    var ha = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, a)
    var hb = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, b)
    var d = load_vec3(world, world.off_px, world.off_py, world.off_pz, b) - load_vec3(
        world, world.off_px, world.off_py, world.off_pz, a
    )
    if shape[unsafe_offset=a] == SHAPE_MESH or shape[unsafe_offset=b] == SHAPE_MESH:
        return collide_mesh_bodies(world, a, b, d, margin, out)
    if shape[unsafe_offset=a] == SHAPE_HULL or shape[unsafe_offset=b] == SHAPE_HULL:
        return collide_hull_bodies(world, a, b, d, margin, out)
    var qa = body_quat(world, a)
    if shape[unsafe_offset=b] == SHAPE_PLANE:
        return collide_plane(shape[unsafe_offset=a], ha, qa, -d.dot(hb), hb, margin, out)
    return collide_shapes(shape[unsafe_offset=a], ha, qa, shape[unsafe_offset=b], hb, body_quat(world, b), d, margin, out, least)
