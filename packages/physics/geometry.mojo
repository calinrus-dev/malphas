"""Freestanding analytical narrowphase geometry for rays, sweeps, capsules, rounded boxes, and overlaps."""

from std.math import sqrt
from math.vec import Vec3f
from math.xform import Quat
from .types import SHAPE_BOX, SHAPE_CAPSULE, SHAPE_PLANE, SHAPE_SPHERE
from .inertia import is_identity_quat


@always_inline
def _safe_normal(v: Vec3f, fallback: Vec3f) -> Vec3f:
    var l2 = v.length_sq()
    if l2 > Float32(1e-12):
        return v * (Float32(1.0) / sqrt(l2))
    var fl2 = fallback.length_sq()
    if fl2 > Float32(1e-12):
        return fallback * (Float32(1.0) / sqrt(fl2))
    return Vec3f(0.0, 1.0, 0.0)


def ray_vs_aabb(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    lo: Vec3f,
    hi: Vec3f,
    allow_inside: Bool,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Exact ray/segment intersection against axis-aligned box [lo, hi] for t in [0, max_t)."""
    var tmin = Float32(0.0)
    var tmax = max_t
    var hit_axis = -1
    var hit_sign = Float32(1.0)

    for ax in range(3):
        var ro = origin.x if ax == 0 else (origin.y if ax == 1 else origin.z)
        var rd = delta.x if ax == 0 else (delta.y if ax == 1 else delta.z)
        var b0 = lo.x if ax == 0 else (lo.y if ax == 1 else lo.z)
        var b1 = hi.x if ax == 0 else (hi.y if ax == 1 else hi.z)
        if abs(rd) < Float32(1e-7):
            if ro < b0 or ro > b1:
                return False
        else:
            var inv_d = Float32(1.0) / rd
            var t1 = (b0 - ro) * inv_d
            var t2 = (b1 - ro) * inv_d
            var s = Float32(-1.0)
            if t1 > t2:
                var tmp = t1
                t1 = t2
                t2 = tmp
                s = Float32(1.0)
            if t1 > tmin:
                tmin = t1
                hit_axis = ax
                hit_sign = s
            if t2 < tmax:
                tmax = t2
            if tmin > tmax:
                return False

    if tmin < Float32(0.0) or tmin >= max_t:
        return False
    out_t = tmin
    if hit_axis == 0:
        out_n = Vec3f(hit_sign, 0.0, 0.0)
    elif hit_axis == 1:
        out_n = Vec3f(0.0, hit_sign, 0.0)
    elif hit_axis == 2:
        out_n = Vec3f(0.0, 0.0, hit_sign)
    elif allow_inside:
        # Origin starts inside box: pick outward normal of shallowest face
        var dx0 = abs(origin.x - lo.x)
        var dx1 = abs(hi.x - origin.x)
        var dy0 = abs(origin.y - lo.y)
        var dy1 = abs(hi.y - origin.y)
        var dz0 = abs(origin.z - lo.z)
        var dz1 = abs(hi.z - origin.z)
        var m = dx0
        out_n = Vec3f(-1.0, 0.0, 0.0)
        if dx1 < m: m = dx1; out_n = Vec3f(1.0, 0.0, 0.0)
        if dy0 < m: m = dy0; out_n = Vec3f(0.0, -1.0, 0.0)
        if dy1 < m: m = dy1; out_n = Vec3f(0.0, 1.0, 0.0)
        if dz0 < m: m = dz0; out_n = Vec3f(0.0, 0.0, -1.0)
        if dz1 < m: out_n = Vec3f(0.0, 0.0, 1.0)
    else:
        out_n = Vec3f(0.0, 1.0, 0.0)
    return True


def ray_vs_sphere(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    center: Vec3f,
    radius: Float32,
    allow_inside: Bool,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Exact ray/segment intersection against sphere (center, radius) for t in [0, max_t)."""
    var m = origin - center
    var a = delta.dot(delta)
    var b = m.dot(delta)
    if m.dot(m) <= radius * radius:
        if allow_inside:
            out_t = Float32(0.0)
            out_n = _safe_normal(m, -delta)
            return True
        return False
    if a <= Float32(1e-12) or b > Float32(0.0):
        return False
    # Half the chord from the point of the ray nearest to the center. `b^2 - a c` would subtract
    # squares of the distance to the origin, which leaves nothing of a small sphere 1 km away.
    var middle = -b / a
    var side = m + delta * middle
    var chord = radius * radius - side.dot(side)
    if chord < Float32(0.0):
        return False
    var t = middle - sqrt(chord / a)
    if t < Float32(0.0) or t >= max_t:
        return False
    out_t = t
    var hp = origin + delta * t
    out_n = _safe_normal(hp - center, -delta)
    return True


def _ray_vs_axis_cylinder(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    axis: Int,
    cu: Float32,
    cv: Float32,
    w_min: Float32,
    w_max: Float32,
    radius: Float32,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Tests ray against finite cylinder parallel to axis (0=X, 1=Y, 2=Z) of radius `radius`."""
    var ou: Float32
    var ov: Float32
    var ow: Float32
    var du: Float32
    var dv: Float32
    var dw: Float32
    if axis == 0:
        ou = origin.y - cu; ov = origin.z - cv; ow = origin.x
        du = delta.y; dv = delta.z; dw = delta.x
    elif axis == 1:
        ou = origin.x - cu; ov = origin.z - cv; ow = origin.y
        du = delta.x; dv = delta.z; dw = delta.y
    else:
        ou = origin.x - cu; ov = origin.y - cv; ow = origin.z
        du = delta.x; dv = delta.y; dw = delta.z

    var a = du * du + dv * dv
    if a <= Float32(1e-12):
        return False
    var b = ou * du + ov * dv
    if ou * ou + ov * ov > radius * radius and b > Float32(0.0):
        return False
    var middle = -b / a
    var su = ou + du * middle
    var sv = ov + dv * middle
    var chord = radius * radius - (su * su + sv * sv)
    if chord < Float32(0.0):
        return False
    var t = middle - sqrt(chord / a)
    if t < Float32(0.0) or t >= max_t:
        return False
    var hw = ow + dw * t
    if hw < w_min or hw > w_max:
        return False
    var nu = ou + du * t
    var nv = ov + dv * t
    var nlen = sqrt(nu * nu + nv * nv)
    var inv_n = Float32(1.0) / nlen if nlen > Float32(1e-7) else Float32(0.0)
    nu *= inv_n
    nv *= inv_n
    out_t = t
    if axis == 0:
        out_n = Vec3f(0.0, nu, nv)
    elif axis == 1:
        out_n = Vec3f(nu, 0.0, nv)
    else:
        out_n = Vec3f(nu, nv, 0.0)
    return True


def ray_vs_vertical_capsule(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    center: Vec3f,
    radius: Float32,
    half_h: Float32,
    allow_inside: Bool,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Exact ray/segment intersection against vertical capsule (Y segment +-half_h, radius)."""
    if half_h <= Float32(1e-6):
        return ray_vs_sphere(origin, delta, max_t, center, radius, allow_inside, out_t, out_n)

    var y_lo = center.y - half_h
    var y_hi = center.y + half_h
    var cy = min(max(origin.y, y_lo), y_hi)
    var d0 = origin - Vec3f(center.x, cy, center.z)
    if d0.length_sq() <= radius * radius:
        if allow_inside:
            out_t = Float32(0.0)
            out_n = _safe_normal(d0, -delta)
            return True
        return False

    var best_t = max_t
    var best_n = Vec3f(0.0, 1.0, 0.0)
    var hit = False
    var t_tmp = Float32(0.0)
    var n_tmp = Vec3f(0.0, 1.0, 0.0)

    if _ray_vs_axis_cylinder(origin, delta, best_t, 1, center.x, center.z, y_lo, y_hi, radius, t_tmp, n_tmp):
        best_t = t_tmp
        best_n = n_tmp
        hit = True

    if ray_vs_sphere(origin, delta, best_t, Vec3f(center.x, y_lo, center.z), radius, False, t_tmp, n_tmp):
        best_t = t_tmp
        best_n = n_tmp
        hit = True

    if ray_vs_sphere(origin, delta, best_t, Vec3f(center.x, y_hi, center.z), radius, False, t_tmp, n_tmp):
        best_t = t_tmp
        best_n = n_tmp
        hit = True

    if hit:
        out_t = best_t
        out_n = best_n
    return hit


def ray_vs_rounded_box(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    center: Vec3f,
    hx: Float32,
    hy: Float32,
    hz: Float32,
    radius: Float32,
    allow_inside: Bool,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Exact ray/segment intersection against Minkowski sum of AABB (center, hx/hy/hz) and sphere(radius)."""
    var lo = Vec3f(center.x - hx, center.y - hy, center.z - hz)
    var hi = Vec3f(center.x + hx, center.y + hy, center.z + hz)
    if radius <= Float32(1e-6):
        return ray_vs_aabb(origin, delta, max_t, lo, hi, allow_inside, out_t, out_n)

    # Fast outer AABB rejection
    var t_aabb = Float32(0.0)
    var n_aabb = Vec3f(0.0, 1.0, 0.0)
    var exp_lo = Vec3f(lo.x - radius, lo.y - radius, lo.z - radius)
    var exp_hi = Vec3f(hi.x + radius, hi.y + radius, hi.z + radius)
    if not ray_vs_aabb(origin, delta, max_t, exp_lo, exp_hi, True, t_aabb, n_aabb):
        return False

    # Check if origin starts inside the exact rounded box
    var cp = Vec3f(
        min(max(origin.x, lo.x), hi.x),
        min(max(origin.y, lo.y), hi.y),
        min(max(origin.z, lo.z), hi.z),
    )
    var d0 = origin - cp
    if d0.length_sq() <= radius * radius:
        if allow_inside:
            out_t = Float32(0.0)
            if d0.length_sq() > Float32(1e-12):
                out_n = d0.normalized()
            else:
                # Inside inner box: reuse shallowest-face normal from outer AABB check
                _ = ray_vs_aabb(origin, delta, max_t, lo, hi, True, t_aabb, n_aabb)
                out_n = n_aabb
            return True
        return False

    var best_t = max_t
    var best_n = Vec3f(0.0, 1.0, 0.0)
    var hit = False

    # 1. Six shifted flat face rectangles (exact planar boundary regions)
    if delta.x > Float32(1e-7):
        var t = (lo.x - radius - origin.x) / delta.x
        if t >= Float32(0.0) and t < best_t:
            var py = origin.y + delta.y * t
            var pz = origin.z + delta.z * t
            if py >= lo.y and py <= hi.y and pz >= lo.z and pz <= hi.z:
                best_t = t; best_n = Vec3f(-1.0, 0.0, 0.0); hit = True
    elif delta.x < Float32(-1e-7):
        var t = (hi.x + radius - origin.x) / delta.x
        if t >= Float32(0.0) and t < best_t:
            var py = origin.y + delta.y * t
            var pz = origin.z + delta.z * t
            if py >= lo.y and py <= hi.y and pz >= lo.z and pz <= hi.z:
                best_t = t; best_n = Vec3f(1.0, 0.0, 0.0); hit = True

    if delta.y > Float32(1e-7):
        var t = (lo.y - radius - origin.y) / delta.y
        if t >= Float32(0.0) and t < best_t:
            var px = origin.x + delta.x * t
            var pz = origin.z + delta.z * t
            if px >= lo.x and px <= hi.x and pz >= lo.z and pz <= hi.z:
                best_t = t; best_n = Vec3f(0.0, -1.0, 0.0); hit = True
    elif delta.y < Float32(-1e-7):
        var t = (hi.y + radius - origin.y) / delta.y
        if t >= Float32(0.0) and t < best_t:
            var px = origin.x + delta.x * t
            var pz = origin.z + delta.z * t
            if px >= lo.x and px <= hi.x and pz >= lo.z and pz <= hi.z:
                best_t = t; best_n = Vec3f(0.0, 1.0, 0.0); hit = True

    if delta.z > Float32(1e-7):
        var t = (lo.z - radius - origin.z) / delta.z
        if t >= Float32(0.0) and t < best_t:
            var px = origin.x + delta.x * t
            var py = origin.y + delta.y * t
            if px >= lo.x and px <= hi.x and py >= lo.y and py <= hi.y:
                best_t = t; best_n = Vec3f(0.0, 0.0, -1.0); hit = True
    elif delta.z < Float32(-1e-7):
        var t = (hi.z + radius - origin.z) / delta.z
        if t >= Float32(0.0) and t < best_t:
            var px = origin.x + delta.x * t
            var py = origin.y + delta.y * t
            if px >= lo.x and px <= hi.x and py >= lo.y and py <= hi.y:
                best_t = t; best_n = Vec3f(0.0, 0.0, 1.0); hit = True

    # 2. Twelve edge cylinders (4 along X, 4 along Y, 4 along Z)
    var t_tmp = Float32(0.0)
    var n_tmp = Vec3f(0.0, 1.0, 0.0)
    for i in range(2):
        var ey = lo.y if i == 0 else hi.y
        for j in range(2):
            var ez = lo.z if j == 0 else hi.z
            if _ray_vs_axis_cylinder(origin, delta, best_t, 0, ey, ez, lo.x, hi.x, radius, t_tmp, n_tmp):
                best_t = t_tmp; best_n = n_tmp; hit = True
    for i in range(2):
        var ex = lo.x if i == 0 else hi.x
        for j in range(2):
            var ez = lo.z if j == 0 else hi.z
            if _ray_vs_axis_cylinder(origin, delta, best_t, 1, ex, ez, lo.y, hi.y, radius, t_tmp, n_tmp):
                best_t = t_tmp; best_n = n_tmp; hit = True
    for i in range(2):
        var ex = lo.x if i == 0 else hi.x
        for j in range(2):
            var ey = lo.y if j == 0 else hi.y
            if _ray_vs_axis_cylinder(origin, delta, best_t, 2, ex, ey, lo.z, hi.z, radius, t_tmp, n_tmp):
                best_t = t_tmp; best_n = n_tmp; hit = True

    # 3. Eight corner spheres
    for ix in range(2):
        var cx = lo.x if ix == 0 else hi.x
        for iy in range(2):
            var cy = lo.y if iy == 0 else hi.y
            for iz in range(2):
                var cz = lo.z if iz == 0 else hi.z
                if ray_vs_sphere(origin, delta, best_t, Vec3f(cx, cy, cz), radius, False, t_tmp, n_tmp):
                    best_t = t_tmp; best_n = n_tmp; hit = True

    if hit:
        out_t = best_t
        out_n = best_n
    return hit


def sphere_overlaps_shape(
    center: Vec3f,
    radius: Float32,
    shape_kind: UInt32,
    bp: Vec3f,
    hx: Float32,
    hy: Float32,
    hz: Float32,
) -> Bool:
    """Exact narrowphase overlap test between query sphere and Sphere/Capsule/Box body."""
    if shape_kind == SHAPE_PLANE:
        return False
    if shape_kind == SHAPE_SPHERE:
        var r_sum = hx + radius
        var d = center - bp
        return d.length_sq() <= r_sum * r_sum
    if shape_kind == SHAPE_CAPSULE:
        var cy = min(max(center.y, bp.y - hy), bp.y + hy)
        var d = center - Vec3f(bp.x, cy, bp.z)
        var r_sum = hx + radius
        return d.length_sq() <= r_sum * r_sum
    var dx = max(abs(center.x - bp.x) - hx, Float32(0.0))
    var dy = max(abs(center.y - bp.y) - hy, Float32(0.0))
    var dz = max(abs(center.z - bp.z) - hz, Float32(0.0))
    return dx * dx + dy * dy + dz * dz <= radius * radius


def sphere_overlaps_oriented_shape(
    center: Vec3f,
    radius: Float32,
    shape_kind: UInt32,
    bp: Vec3f,
    q: Quat,
    hx: Float32,
    hy: Float32,
    hz: Float32,
) -> Bool:
    """Exact narrowphase overlap between query sphere and oriented Sphere/Capsule/OBB body."""
    if shape_kind == SHAPE_PLANE:
        return False
    if shape_kind == SHAPE_SPHERE or is_identity_quat(q):
        return sphere_overlaps_shape(center, radius, shape_kind, bp, hx, hy, hz)
    var local_c = q.conjugate().rotate_vec3(center - bp)
    return sphere_overlaps_shape(local_c, radius, shape_kind, Vec3f(0.0, 0.0, 0.0), hx, hy, hz)


def ray_vs_oriented_box(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    bp: Vec3f,
    q: Quat,
    hx: Float32,
    hy: Float32,
    hz: Float32,
    allow_inside: Bool,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Exact ray/segment intersection against oriented bounding box (fast-path when q is identity)."""
    if is_identity_quat(q):
        return ray_vs_aabb(
            origin,
            delta,
            max_t,
            Vec3f(bp.x - hx, bp.y - hy, bp.z - hz),
            Vec3f(bp.x + hx, bp.y + hy, bp.z + hz),
            allow_inside,
            out_t,
            out_n,
        )
    var qi = q.conjugate()
    var lo_o = qi.rotate_vec3(origin - bp)
    var lo_d = qi.rotate_vec3(delta)
    var n_loc = Vec3f(0.0, 1.0, 0.0)
    if not ray_vs_aabb(
        lo_o,
        lo_d,
        max_t,
        Vec3f(-hx, -hy, -hz),
        Vec3f(hx, hy, hz),
        allow_inside,
        out_t,
        n_loc,
    ):
        return False
    out_n = q.rotate_vec3(n_loc)
    return True


def ray_vs_oriented_capsule(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    bp: Vec3f,
    q: Quat,
    radius: Float32,
    half_h: Float32,
    allow_inside: Bool,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Exact ray/segment intersection against oriented capsule (fast-path when q is identity)."""
    if is_identity_quat(q):
        return ray_vs_vertical_capsule(origin, delta, max_t, bp, radius, half_h, allow_inside, out_t, out_n)
    var qi = q.conjugate()
    var lo_o = qi.rotate_vec3(origin - bp)
    var lo_d = qi.rotate_vec3(delta)
    var n_loc = Vec3f(0.0, 1.0, 0.0)
    if not ray_vs_vertical_capsule(
        lo_o, lo_d, max_t, Vec3f(0.0, 0.0, 0.0), radius, half_h, allow_inside, out_t, n_loc
    ):
        return False
    out_n = q.rotate_vec3(n_loc)
    return True


def ray_vs_rounded_obb(
    origin: Vec3f,
    delta: Vec3f,
    max_t: Float32,
    bp: Vec3f,
    q: Quat,
    hx: Float32,
    hy: Float32,
    hz: Float32,
    radius: Float32,
    allow_inside: Bool,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Exact ray/segment intersection against Minkowski sum of OBB and sphere(radius)."""
    if is_identity_quat(q):
        return ray_vs_rounded_box(origin, delta, max_t, bp, hx, hy, hz, radius, allow_inside, out_t, out_n)
    var qi = q.conjugate()
    var lo_o = qi.rotate_vec3(origin - bp)
    var lo_d = qi.rotate_vec3(delta)
    var n_loc = Vec3f(0.0, 1.0, 0.0)
    if not ray_vs_rounded_box(
        lo_o, lo_d, max_t, Vec3f(0.0, 0.0, 0.0), hx, hy, hz, radius, allow_inside, out_t, n_loc
    ):
        return False
    out_n = q.rotate_vec3(n_loc)
    return True


def closest_points_segments(
    p1: Vec3f,
    q1: Vec3f,
    p2: Vec3f,
    q2: Vec3f,
) -> Tuple[Vec3f, Vec3f]:
    """Exact closest points (c1, c2) between two 3D line segments [p1, q1] and [p2, q2]."""
    var d1 = q1 - p1
    var d2 = q2 - p2
    var r = p1 - p2
    var a = d1.dot(d1)
    var e = d2.dot(d2)
    var f = d2.dot(r)
    var s: Float32 = 0.0
    var t: Float32 = 0.0
    if a <= Float32(1e-12) and e <= Float32(1e-12):
        return p1, p2
    if a <= Float32(1e-12):
        t = min(max(f / e, Float32(0.0)), Float32(1.0))
    else:
        var c = d1.dot(r)
        if e <= Float32(1e-12):
            s = min(max(-c / a, Float32(0.0)), Float32(1.0))
        else:
            var b = d1.dot(d2)
            var denom = a * e - b * b
            if denom > Float32(1e-12):
                s = min(max((b * f - c * e) / denom, Float32(0.0)), Float32(1.0))
            else:
                s = Float32(0.0)
            t = (b * s + f) / e
            if t < Float32(0.0):
                t = Float32(0.0)
                s = min(max(-c / a, Float32(0.0)), Float32(1.0))
            elif t > Float32(1.0):
                t = Float32(1.0)
                s = min(max((b - c) / a, Float32(0.0)), Float32(1.0))
    return p1 + d1 * s, p2 + d2 * t


def sphere_vs_obb_contact(
    sp: Vec3f,
    sr: Float32,
    bp: Vec3f,
    bq: Quat,
    ex: Float32,
    ey: Float32,
    ez: Float32,
    mut out_s2b: Vec3f,
    mut out_pen: Float32,
    mut out_cp: Vec3f,
) -> Bool:
    """Exact narrowphase Sphere-vs-OBB contact returning normal (sphere->box), penetration, and world contact point."""
    var id_q = is_identity_quat(bq)
    var local = (sp - bp) if id_q else bq.conjugate().rotate_vec3(sp - bp)
    var clx = min(max(local.x, -ex), ex)
    var cly = min(max(local.y, -ey), ey)
    var clz = min(max(local.z, -ez), ez)
    var dx = local.x - clx
    var dy = local.y - cly
    var dz = local.z - clz
    var d2 = dx * dx + dy * dy + dz * dz
    if d2 >= sr * sr:
        return False
    var s2b_loc: Vec3f
    if d2 > Float32(1e-10):
        var d = sqrt(d2)
        var inv_d = Float32(1.0) / d
        s2b_loc = Vec3f(-dx * inv_d, -dy * inv_d, -dz * inv_d)
        out_pen = sr - d
    else:
        var ox = ex - abs(local.x)
        var oy = ey - abs(local.y)
        var oz = ez - abs(local.z)
        if ox <= oy and ox <= oz:
            s2b_loc = Vec3f(Float32(-1.0) if local.x >= 0.0 else Float32(1.0), 0.0, 0.0)
            out_pen = ox + sr
        elif oy <= oz:
            s2b_loc = Vec3f(0.0, Float32(-1.0) if local.y >= 0.0 else Float32(1.0), 0.0)
            out_pen = oy + sr
        else:
            s2b_loc = Vec3f(0.0, 0.0, Float32(-1.0) if local.z >= 0.0 else Float32(1.0))
            out_pen = oz + sr
    var cl = Vec3f(clx, cly, clz)
    out_s2b = s2b_loc if id_q else bq.rotate_vec3(s2b_loc)
    out_cp = (bp + cl) if id_q else (bp + bq.rotate_vec3(cl))
    return True
