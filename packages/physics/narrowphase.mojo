"""Freestanding narrowphase contact generation for planes, spheres, oriented boxes, and oriented capsules."""

from std.math import sqrt
from math.vec import Vec3f
from .types import (
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_SPHERE,
    ContactManifold,
)
from .inertia import is_identity_quat
from .world import PhysicsWorld, body_quat
from .geometry import closest_points_segments, sphere_vs_obb_contact


def _plane_contact(world: PhysicsWorld, a: Int, plane_idx: Int) -> Tuple[Float32, Vec3f, Vec3f]:
    var pos = Vec3f(
        world.f32_col(world.off_px)[unsafe_offset=a],
        world.f32_col(world.off_py)[unsafe_offset=a],
        world.f32_col(world.off_pz)[unsafe_offset=a],
    )
    var hx = world.f32_col(world.off_hx)[unsafe_offset=a]
    var hy = world.f32_col(world.off_hy)[unsafe_offset=a]
    var hz = world.f32_col(world.off_hz)[unsafe_offset=a]
    var shape = world.u32_col(world.off_shape)[unsafe_offset=a]

    var p0 = Vec3f(
        world.f32_col(world.off_px)[unsafe_offset=plane_idx],
        world.f32_col(world.off_py)[unsafe_offset=plane_idx],
        world.f32_col(world.off_pz)[unsafe_offset=plane_idx],
    )
    var pn = Vec3f(
        world.f32_col(world.off_hx)[unsafe_offset=plane_idx],
        world.f32_col(world.off_hy)[unsafe_offset=plane_idx],
        world.f32_col(world.off_hz)[unsafe_offset=plane_idx],
    )

    var dist = (pos - p0).dot(pn)
    var support: Float32 = hx
    if shape == SHAPE_BOX:
        var q = body_quat(world, a)
        if is_identity_quat(q):
            support = abs(pn.x) * hx + abs(pn.y) * hy + abs(pn.z) * hz
        else:
            var ex = q.rotate_vec3(Vec3f(hx, 0.0, 0.0))
            var ey = q.rotate_vec3(Vec3f(0.0, hy, 0.0))
            var ez = q.rotate_vec3(Vec3f(0.0, 0.0, hz))
            support = abs(ex.dot(pn)) + abs(ey.dot(pn)) + abs(ez.dot(pn))
    elif shape == SHAPE_CAPSULE:
        var q = body_quat(world, a)
        var u = Vec3f(0.0, 1.0, 0.0) if is_identity_quat(q) else q.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
        support = hx + abs(u.dot(pn)) * hy

    # Normal points from A into the plane.
    return support - dist, -pn, pos - pn * support


def _collide_plane(
    world: PhysicsWorld,
    a: Int,
    plane_idx: Int,
    out_contacts: Pointer[ContactManifold, MutUntrackedOrigin],
    mut contact_count: Int,
):
    if contact_count >= world.contact_cap:
        return
    var shape = world.u32_col(world.off_shape)[unsafe_offset=a]
    var rest = min(
        world.f32_col(world.off_restitution)[unsafe_offset=a],
        world.f32_col(world.off_restitution)[unsafe_offset=plane_idx],
    )
    var fric = sqrt(
        world.f32_col(world.off_friction)[unsafe_offset=a]
        * world.f32_col(world.off_friction)[unsafe_offset=plane_idx]
    )

    if shape == SHAPE_SPHERE:
        var pen, normal, point = _plane_contact(world, a, plane_idx)
        if pen <= Float32(0.0):
            return
        out_contacts[unsafe_offset=contact_count] = ContactManifold(
            UInt32(a), UInt32(plane_idx),
            normal.x, normal.y, normal.z, pen,
            point.x, point.y, point.z, 0.0, rest, fric,
        )
        contact_count += 1
        return

    var pos = Vec3f(
        world.f32_col(world.off_px)[unsafe_offset=a],
        world.f32_col(world.off_py)[unsafe_offset=a],
        world.f32_col(world.off_pz)[unsafe_offset=a],
    )
    var hx = world.f32_col(world.off_hx)[unsafe_offset=a]
    var hy = world.f32_col(world.off_hy)[unsafe_offset=a]
    var hz = world.f32_col(world.off_hz)[unsafe_offset=a]
    var p0 = Vec3f(
        world.f32_col(world.off_px)[unsafe_offset=plane_idx],
        world.f32_col(world.off_py)[unsafe_offset=plane_idx],
        world.f32_col(world.off_pz)[unsafe_offset=plane_idx],
    )
    var pn = Vec3f(
        world.f32_col(world.off_hx)[unsafe_offset=plane_idx],
        world.f32_col(world.off_hy)[unsafe_offset=plane_idx],
        world.f32_col(world.off_hz)[unsafe_offset=plane_idx],
    )
    var n_a2b = -pn
    var q = body_quat(world, a)

    if shape == SHAPE_CAPSULE:
        var u = Vec3f(0.0, 1.0, 0.0) if is_identity_quat(q) else q.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
        for side in range(2):
            if contact_count >= world.contact_cap:
                break
            var s = Float32(-1.0) if side == 0 else Float32(1.0)
            var end_c = pos + u * (hy * s)
            var pen = hx - (end_c - p0).dot(pn)
            if pen > Float32(0.0):
                var pt = end_c - pn * hx
                out_contacts[unsafe_offset=contact_count] = ContactManifold(
                    UInt32(a), UInt32(plane_idx),
                    n_a2b.x, n_a2b.y, n_a2b.z, pen,
                    pt.x, pt.y, pt.z, 0.0, rest, fric,
                )
                contact_count += 1
        return

    # SHAPE_BOX: test all 8 rotated OBB corners against plane and keep up to 4 deepest contacts
    var ex = Vec3f(hx, 0.0, 0.0) if is_identity_quat(q) else q.rotate_vec3(Vec3f(hx, 0.0, 0.0))
    var ey = Vec3f(0.0, hy, 0.0) if is_identity_quat(q) else q.rotate_vec3(Vec3f(0.0, hy, 0.0))
    var ez = Vec3f(0.0, 0.0, hz) if is_identity_quat(q) else q.rotate_vec3(Vec3f(0.0, 0.0, hz))
    var best_pen = SIMD[DType.float32, 4](0.0, 0.0, 0.0, 0.0)
    var best_x = SIMD[DType.float32, 4](0.0, 0.0, 0.0, 0.0)
    var best_y = SIMD[DType.float32, 4](0.0, 0.0, 0.0, 0.0)
    var best_z = SIMD[DType.float32, 4](0.0, 0.0, 0.0, 0.0)
    var found = 0

    for ix in range(2):
        var cx = ex if ix == 1 else -ex
        for iy in range(2):
            var cy = ey if iy == 1 else -ey
            for iz in range(2):
                var cz = ez if iz == 1 else -ez
                var corner = pos + cx + cy + cz
                var pen = (p0 - corner).dot(pn)
                if pen <= Float32(0.0):
                    continue
                if found < 4:
                    best_pen[found] = pen
                    best_x[found] = corner.x
                    best_y[found] = corner.y
                    best_z[found] = corner.z
                    found += 1
                else:
                    var min_k = 0
                    for k in range(1, 4):
                        if best_pen[k] < best_pen[min_k]:
                            min_k = k
                    if pen > best_pen[min_k]:
                        best_pen[min_k] = pen
                        best_x[min_k] = corner.x
                        best_y[min_k] = corner.y
                        best_z[min_k] = corner.z

    for k in range(found):
        if contact_count >= world.contact_cap:
            break
        out_contacts[unsafe_offset=contact_count] = ContactManifold(
            UInt32(a), UInt32(plane_idx),
            n_a2b.x, n_a2b.y, n_a2b.z, best_pen[k],
            best_x[k], best_y[k], best_z[k], 0.0, rest, fric,
        )
        contact_count += 1


@always_inline
def _aabb_overlap(world: PhysicsWorld, a: Int, b: Int) -> Bool:
    return not (
        world.f32_col(world.off_max_x)[unsafe_offset=a] < world.f32_col(world.off_min_x)[unsafe_offset=b]
        or world.f32_col(world.off_min_x)[unsafe_offset=a] > world.f32_col(world.off_max_x)[unsafe_offset=b]
        or world.f32_col(world.off_max_y)[unsafe_offset=a] < world.f32_col(world.off_min_y)[unsafe_offset=b]
        or world.f32_col(world.off_min_y)[unsafe_offset=a] > world.f32_col(world.off_max_y)[unsafe_offset=b]
        or world.f32_col(world.off_max_z)[unsafe_offset=a] < world.f32_col(world.off_min_z)[unsafe_offset=b]
        or world.f32_col(world.off_min_z)[unsafe_offset=a] > world.f32_col(world.off_max_z)[unsafe_offset=b]
    )


def _collide_pair(
    world: PhysicsWorld,
    a: Int,
    b: Int,
    out_contacts: Pointer[ContactManifold, MutUntrackedOrigin],
    mut contact_count: Int,
):
    if contact_count >= world.contact_cap or not _aabb_overlap(world, a, b):
        return

    var sa = world.u32_col(world.off_shape)[unsafe_offset=a]
    var sb = world.u32_col(world.off_shape)[unsafe_offset=b]
    var ax = world.f32_col(world.off_px)[unsafe_offset=a]
    var ay = world.f32_col(world.off_py)[unsafe_offset=a]
    var az = world.f32_col(world.off_pz)[unsafe_offset=a]
    var bx = world.f32_col(world.off_px)[unsafe_offset=b]
    var by = world.f32_col(world.off_py)[unsafe_offset=b]
    var bz = world.f32_col(world.off_pz)[unsafe_offset=b]
    var ahx = world.f32_col(world.off_hx)[unsafe_offset=a]
    var ahy = world.f32_col(world.off_hy)[unsafe_offset=a]
    var ahz = world.f32_col(world.off_hz)[unsafe_offset=a]
    var bhx = world.f32_col(world.off_hx)[unsafe_offset=b]
    var bhy = world.f32_col(world.off_hy)[unsafe_offset=b]
    var bhz = world.f32_col(world.off_hz)[unsafe_offset=b]

    var nx: Float32 = 0.0
    var ny: Float32 = 1.0
    var nz: Float32 = 0.0
    var pen: Float32
    var cx: Float32
    var cy: Float32
    var cz: Float32

    if sa == SHAPE_SPHERE and sb == SHAPE_SPHERE:
        var dx = bx - ax; var dy = by - ay; var dz = bz - az
        var rsum = ahx + bhx
        var d2 = dx * dx + dy * dy + dz * dz
        if d2 >= rsum * rsum:
            return
        var d = sqrt(max(d2, Float32(1e-12)))
        if d > 1e-5:
            var inv_d = Float32(1.0) / d
            nx = dx * inv_d; ny = dy * inv_d; nz = dz * inv_d
        pen = rsum - d
        cx = ax + nx * ahx; cy = ay + ny * ahx; cz = az + nz * ahx
    elif (sa == SHAPE_SPHERE and sb == SHAPE_BOX) or (sa == SHAPE_BOX and sb == SHAPE_SPHERE):
        var sp_is_a = sa == SHAPE_SPHERE
        var sp = Vec3f(ax, ay, az) if sp_is_a else Vec3f(bx, by, bz)
        var sr = ahx if sp_is_a else bhx
        var box_idx = b if sp_is_a else a
        var bp = Vec3f(bx, by, bz) if sp_is_a else Vec3f(ax, ay, az)
        var ex = bhx if sp_is_a else ahx
        var ey = bhy if sp_is_a else ahy
        var ez = bhz if sp_is_a else ahz
        var s2b = Vec3f(0.0, 1.0, 0.0)
        var cp_w = Vec3f(0.0, 0.0, 0.0)
        pen = Float32(0.0)
        if not sphere_vs_obb_contact(sp, sr, bp, body_quat(world, box_idx), ex, ey, ez, s2b, pen, cp_w):
            return
        var sign: Float32 = 1.0 if sp_is_a else -1.0
        nx = s2b.x * sign; ny = s2b.y * sign; nz = s2b.z * sign
        cx = cp_w.x; cy = cp_w.y; cz = cp_w.z
    elif sa == SHAPE_CAPSULE or sb == SHAPE_CAPSULE:
        # Oriented capsule segment vs sphere/OBB/capsule
        var ca_is_a = sa == SHAPE_CAPSULE
        var cap_idx = a if ca_is_a else b
        var oth_idx = b if ca_is_a else a
        var cap_p = Vec3f(ax, ay, az) if ca_is_a else Vec3f(bx, by, bz)
        var cr = ahx if ca_is_a else bhx
        var ch = ahy if ca_is_a else bhy
        var oth_p = Vec3f(bx, by, bz) if ca_is_a else Vec3f(ax, ay, az)
        var oshape = sb if ca_is_a else sa
        var ohx = bhx if ca_is_a else ahx
        var ohy = bhy if ca_is_a else ahy
        var ohz = bhz if ca_is_a else ahz
        var cq = body_quat(world, cap_idx)
        var cu = Vec3f(0.0, 1.0, 0.0) if is_identity_quat(cq) else cq.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
        var sign: Float32 = 1.0 if ca_is_a else -1.0

        if oshape == SHAPE_BOX:
            var bq = body_quat(world, oth_idx)
            var id_b = is_identity_quat(bq)
            var lp = (cap_p - oth_p) if id_b else bq.conjugate().rotate_vec3(cap_p - oth_p)
            var lu = cu if id_b else bq.conjugate().rotate_vec3(cu)
            var s_cl = min(max(-lp.dot(lu), -ch), ch)
            var seg_loc = lp + lu * s_cl
            var cl = Vec3f(
                min(max(seg_loc.x, -ohx), ohx),
                min(max(seg_loc.y, -ohy), ohy),
                min(max(seg_loc.z, -ohz), ohz),
            )
            s_cl = min(max((cl - lp).dot(lu), -ch), ch)
            seg_loc = lp + lu * s_cl
            var s2b = Vec3f(0.0, 1.0, 0.0)
            var cp_w = Vec3f(0.0, 0.0, 0.0)
            var seg_w = oth_p + (seg_loc if id_b else bq.rotate_vec3(seg_loc))
            pen = Float32(0.0)
            if not sphere_vs_obb_contact(seg_w, cr, oth_p, bq, ohx, ohy, ohz, s2b, pen, cp_w):
                return
            nx = s2b.x * sign; ny = s2b.y * sign; nz = s2b.z * sign
            cx = cp_w.x; cy = cp_w.y; cz = cp_w.z
        else:
            var seg_pt: Vec3f
            var oth_pt: Vec3f
            if oshape == SHAPE_CAPSULE:
                var oq = body_quat(world, oth_idx)
                var ou = Vec3f(0.0, 1.0, 0.0) if is_identity_quat(oq) else oq.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
                seg_pt, oth_pt = closest_points_segments(cap_p - cu * ch, cap_p + cu * ch, oth_p - ou * ohy, oth_p + ou * ohy)
            else:
                var t_s = min(max((oth_p - cap_p).dot(cu), -ch), ch)
                seg_pt = cap_p + cu * t_s
                oth_pt = oth_p
            var dv = oth_pt - seg_pt
            var rsum = cr + ohx
            var d2 = dv.length_sq()
            if d2 >= rsum * rsum:
                return
            var d = sqrt(max(d2, Float32(1e-12)))
            var n_c2o = (dv * (Float32(1.0) / d)) if d > Float32(1e-5) else Vec3f(0.0, 1.0, 0.0)
            nx = n_c2o.x * sign; ny = n_c2o.y * sign; nz = n_c2o.z * sign
            pen = rsum - d
            var cp_w = seg_pt + n_c2o * cr
            cx = cp_w.x; cy = cp_w.y; cz = cp_w.z
    else:
        # Box-Box minimum penetration axis (3-axis SAT) with overlap-center contact point
        var dx = bx - ax; var dy = by - ay; var dz = bz - az
        var ox = (ahx + bhx) - abs(dx)
        var oy = (ahy + bhy) - abs(dy)
        var oz = (ahz + bhz) - abs(dz)
        if ox <= 0.0 or oy <= 0.0 or oz <= 0.0:
            return
        if oy <= ox and oy <= oz:
            nx = 0.0; ny = Float32(1.0) if dy >= 0.0 else Float32(-1.0); nz = 0.0; pen = oy
        elif ox <= oz:
            nx = Float32(1.0) if dx >= 0.0 else Float32(-1.0); ny = 0.0; nz = 0.0; pen = ox
        else:
            nx = 0.0; ny = 0.0; nz = Float32(1.0) if dz >= 0.0 else Float32(-1.0); pen = oz
        cx = (max(ax - ahx, bx - bhx) + min(ax + ahx, bx + bhx)) * Float32(0.5)
        cy = (max(ay - ahy, by - bhy) + min(ay + ahy, by + bhy)) * Float32(0.5)
        cz = (max(az - ahz, bz - bhz) + min(az + ahz, bz + bhz)) * Float32(0.5)

    if pen <= 0.0:
        return
    var rest = min(
        world.f32_col(world.off_restitution)[unsafe_offset=a],
        world.f32_col(world.off_restitution)[unsafe_offset=b],
    )
    var fric = sqrt(
        world.f32_col(world.off_friction)[unsafe_offset=a]
        * world.f32_col(world.off_friction)[unsafe_offset=b]
    )
    out_contacts[unsafe_offset=contact_count] = ContactManifold(
        UInt32(a), UInt32(b), nx, ny, nz, pen, cx, cy, cz, 0.0, rest, fric
    )
    contact_count += 1
