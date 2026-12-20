"""Freestanding analytical narrowphase geometry for rays, sweeps, capsules, rounded boxes, and overlaps."""

from std.math import sqrt
from math.vec import Vec3f
from .types import SHAPE_BOX, SHAPE_CAPSULE, SHAPE_PLANE, SHAPE_SPHERE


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
    var c = m.dot(m) - radius * radius
    if c <= Float32(0.0):
        if allow_inside:
            out_t = Float32(0.0)
            out_n = _safe_normal(m, -delta)
            return True
        return False
    if a <= Float32(1e-12) or b > Float32(0.0):
        return False
    var disc = b * b - a * c
    if disc < Float32(0.0):
        return False
    var t = (-b - sqrt(disc)) / a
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
    var c = ou * ou + ov * ov - radius * radius
    if c > Float32(0.0) and b > Float32(0.0):
        return False
    var disc = b * b - a * c
    if disc < Float32(0.0):
        return False
    var t = (-b - sqrt(disc)) / a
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
