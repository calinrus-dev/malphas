"""Raycasts, sphere casts, overlaps and static triangle-mesh tests."""

from std.bit import count_trailing_zeros
from std.math import sqrt
from std.memory import pack_bits
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import Quat, TileBool, TileU32
from .bounds import _core_and_round, load_col3
from .distance import ConvexCore, _wide, core_distance
from .geometry import (
    ray_vs_oriented_box, ray_vs_oriented_capsule, ray_vs_rounded_obb, ray_vs_sphere, sphere_overlaps_oriented_shape,
)
from .hull_bodies import body_core, ray_vs_hull, sweep_core_hull
from .mesh import _across_ray, _edge_side
from .mesh_bodies import mesh_overlaps_ball, ray_vs_mesh, sweep_core_mesh
from .types import (
    ALL_LAYERS, BODY_FLAG_ALIVE, INVALID_BODY, SHAPE_BOX, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_MESH, SHAPE_PLANE, SHAPE_SPHERE,
    RaycastHit, _f32_finite, _vec3_finite, body_handle_make,
)
from .world import NO_BODY, PhysicsWorld, _entity_chain, body_quat


comptime TINY: Float32 = 1.1754944e-38  # Smallest divisor that keeps a degenerate triangle finite


@always_inline
def _point() -> ConvexCore:
    return ConvexCore.of(SHAPE_SPHERE, Vec3f(0.0, 0.0, 0.0), Quat.identity())


@always_inline
def _seen(world: PhysicsWorld, i: Int, mask: UInt32) -> TileBool:
    """The living ones of eight bodies in a layer of `mask`."""
    var flags = world.u32_col(world.off_flags).unsafe_load[width=TILE_WIDTH](i)
    var layers = world.u32_col(world.off_layers).unsafe_load[width=TILE_WIDTH](i)
    return (flags & BODY_FLAG_ALIVE).ne(0) & (layers & mask).ne(0)


@always_inline
def _balls_around(world: PhysicsWorld, i: Int, p: Vec3f) -> Tuple[Vec3Tile, TileF32]:
    """Centers of eight bodies from `p`, and radii of balls that hold them. The balls have room for the rounding
    of the exact tests, which grows with the coordinates."""
    var at = load_col3(world, world.off_px, world.off_py, world.off_pz, i)
    var c = Vec3Tile(at.x - p.x, at.y - p.y, at.z - p.z)
    var core, margin = _core_and_round(world, i)
    var far = abs(at.x) + abs(at.y) + abs(at.z) + (abs(p.x) + abs(p.y) + abs(p.z))
    return c, (sqrt(core.dot(core)) + margin) * Float32(1.0001) + far * Float32(1e-5)


@always_inline
def _on_way(world: PhysicsWorld, i: Int, origin: Vec3f, dir: Vec3f, radius: Float32, until: Float32) -> TileBool:
    """Those of eight bodies that a ball can meet on its way along the unit vector `dir` before `until`. Planes and
    meshes always pass, and so do hulls: their exact tests can hit a little outside the box around the vertices."""
    var c, r = _balls_around(world, i, origin)
    var reach = r + radius
    var along = c.x * dir.x + c.y * dir.y + c.z * dir.z
    var side = Vec3Tile(c.x - along * dir.x, c.y - along * dir.y, c.z - along * dir.z)
    var kind = world.u32_col(world.off_shape).unsafe_load[width=TILE_WIDTH](i)
    return (
        side.dot(side).le(reach * reach) & along.ge(-reach) & (along - reach).le(TileF32(until))
    ) | kind.eq(TileU32(SHAPE_PLANE)) | kind.eq(TileU32(SHAPE_HULL)) | kind.eq(TileU32(SHAPE_MESH))


@no_inline
def _cast_on_ball(
    origin: Vec3f, dir: Vec3f, until: Float32, center: Vec3f, radius: Float32, mut t: Float32, mut normal: Vec3f
) -> Bool:
    """Not inlined: which products the compiler fuses, and so the last bits of `t`, would depend on the loop around it."""
    return ray_vs_sphere(origin, dir, until, center, radius, False, t, normal)


@fieldwise_init
struct TriMeshTriangle(Copyable, Movable, TrivialRegisterPassable):
    """36-byte static triangle collider (v0, v1, v2)."""
    var v0: Vec3f
    var v1: Vec3f
    var v2: Vec3f


def physics_body_of(world: PhysicsWorld, user_entity_id: UInt64) -> UInt64:
    """Handle of the live body that was spawned with `user_entity_id`, or INVALID_BODY, in the same time for any number of
    bodies. An id of 0 names no body, and of several with one id it is any."""
    if world.storage_ptr == 0 or user_entity_id == 0:
        return INVALID_BODY
    var entities = world.u64_col(world.off_entity)
    var links = world.u32_col(world.off_entity_links)
    var b = links[unsafe_offset=_entity_chain(world, user_entity_id)]
    while b != NO_BODY and entities[unsafe_offset=Int(b)] != user_entity_id:
        b = links[unsafe_offset=world.capacity + Int(b)]
    return body_handle_make(b, world.u32_col(world.off_gen)[unsafe_offset=Int(b)]) if b != NO_BODY else INVALID_BODY


def physics_raycast(
    world: PhysicsWorld,
    origin: Vec3f,
    dir: Vec3f,
    max_dist: Float32,
    mask: UInt32 = ALL_LAYERS,
) -> RaycastHit:
    """Exact 3D raycast against all alive Sphere, Box, Capsule, and Plane bodies."""
    var best = RaycastHit.miss()
    if (
        world.storage_ptr == 0
        or not (_vec3_finite(origin) and _vec3_finite(dir) and _f32_finite(max_dist))
        or max_dist <= 0.0
        or dir.length_sq() <= Float32(1e-12)
    ):
        return best
    var d = dir.normalized()
    var best_t = max_dist
    var shape = world.u32_col(world.off_shape)
    var gen = world.u32_col(world.off_gen)
    var ent = world.u64_col(world.off_entity)
    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
    var hx = world.f32_col(world.off_hx)
    var hy = world.f32_col(world.off_hy)
    var hz = world.f32_col(world.off_hz)

    var first = 0
    var left = UInt32(0)
    while True:
        while left == 0 and first < world.high_water:
            left = UInt32(pack_bits(_seen(world, first, mask) & _on_way(world, first, origin, d, 0.0, best_t)))
            first += TILE_WIDTH
        if left == 0:
            break
        var idx = first - TILE_WIDTH + Int(count_trailing_zeros(left))
        left &= left - 1
        var sk = shape[unsafe_offset=idx]
        var c = Vec3f(px[unsafe_offset=idx], py[unsafe_offset=idx], pz[unsafe_offset=idx])
        var hit_t: Float32 = -1.0
        var hit_n = Vec3f(0.0, 1.0, 0.0)

        if sk == SHAPE_PLANE:
            var n = Vec3f(hx[unsafe_offset=idx], hy[unsafe_offset=idx], hz[unsafe_offset=idx])
            var denom = d.dot(n)
            if abs(denom) > 1e-6:
                var diff = Vec3f(c.x - origin.x, c.y - origin.y, c.z - origin.z)
                var t = diff.dot(n) / denom
                if t >= 0.0 and t < best_t:
                    hit_t = t
                    hit_n = n if denom < 0.0 else Vec3f(-n.x, -n.y, -n.z)
        elif sk == SHAPE_SPHERE:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if _cast_on_ball(origin, d, best_t, c, hx[unsafe_offset=idx], t_tmp, n_tmp):
                hit_t = t_tmp
                hit_n = n_tmp
        elif sk == SHAPE_CAPSULE:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if ray_vs_oriented_capsule(
                origin, d, best_t, c, body_quat(world, idx), hx[unsafe_offset=idx], hy[unsafe_offset=idx], False, t_tmp, n_tmp
            ):
                hit_t = t_tmp
                hit_n = n_tmp
        elif sk == SHAPE_HULL:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if ray_vs_hull(world, idx, origin, d, best_t, t_tmp, n_tmp):
                hit_t = t_tmp
                hit_n = n_tmp
        elif sk == SHAPE_MESH:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if ray_vs_mesh(world, idx, origin, d, best_t, t_tmp, n_tmp):
                hit_t = t_tmp
                hit_n = n_tmp
        else:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if ray_vs_oriented_box(
                origin,
                d,
                best_t,
                c,
                body_quat(world, idx),
                hx[unsafe_offset=idx],
                hy[unsafe_offset=idx],
                hz[unsafe_offset=idx],
                False,
                t_tmp,
                n_tmp,
            ):
                hit_t = t_tmp
                hit_n = n_tmp

        if hit_t >= 0.0 and hit_t < best_t:
            best_t = hit_t
            best = RaycastHit(
                body_handle_make(UInt32(idx), gen[unsafe_offset=idx]),
                ent[unsafe_offset=idx],
                Vec3f(origin.x + d.x * hit_t, origin.y + d.y * hit_t, origin.z + d.z * hit_t),
                hit_n,
                hit_t,
                1,
            )
    return best


def physics_overlap_sphere(
    world: PhysicsWorld,
    center: Vec3f,
    radius: Float32,
    out_handles: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int,
    mask: UInt32 = ALL_LAYERS,
) -> Int:
    """Returns up to `max_out` body handles overlapping the query sphere (exact narrowphase)."""
    if world.storage_ptr == 0 or not (_vec3_finite(center) and _f32_finite(radius)) or radius < 0.0 or max_out <= 0:
        return 0
    var count = 0
    var shape = world.u32_col(world.off_shape)
    var gen = world.u32_col(world.off_gen)
    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
    var hx = world.f32_col(world.off_hx)
    var hy = world.f32_col(world.off_hy)
    var hz = world.f32_col(world.off_hz)

    var first = 0
    var left = UInt32(0)
    while count < max_out:
        while left == 0 and first < world.high_water:
            var c, r = _balls_around(world, first, center)
            var reach = r + radius
            var kind = shape.unsafe_load[width=TILE_WIDTH](first)
            var near = c.dot(c).le(reach * reach) | kind.eq(TileU32(SHAPE_MESH))
            left = UInt32(pack_bits(_seen(world, first, mask) & near))
            first += TILE_WIDTH
        if left == 0:
            break
        var idx = first - TILE_WIDTH + Int(count_trailing_zeros(left))
        left &= left - 1
        var sk = shape[unsafe_offset=idx]
        var bp = Vec3f(px[unsafe_offset=idx], py[unsafe_offset=idx], pz[unsafe_offset=idx])
        if sk == SHAPE_HULL:
            if core_distance(_point(), body_core(world, idx), _wide(bp) - _wide(center)).distance <= Float64(radius):
                out_handles[unsafe_offset=count] = body_handle_make(UInt32(idx), gen[unsafe_offset=idx])
                count += 1
        elif sk == SHAPE_MESH:
            if mesh_overlaps_ball(world, idx, center, radius):
                out_handles[unsafe_offset=count] = body_handle_make(UInt32(idx), gen[unsafe_offset=idx])
                count += 1
        elif sphere_overlaps_oriented_shape(
            center,
            radius,
            sk,
            bp,
            body_quat(world, idx),
            hx[unsafe_offset=idx],
            hy[unsafe_offset=idx],
            hz[unsafe_offset=idx],
        ):
            out_handles[unsafe_offset=count] = body_handle_make(UInt32(idx), gen[unsafe_offset=idx])
            count += 1
    return count


def physics_spherecast(
    world: PhysicsWorld,
    origin: Vec3f,
    direction: Vec3f,
    radius: Float32,
    max_dist: Float32,
    mask: UInt32 = ALL_LAYERS,
) -> RaycastHit:
    """Swept sphere-cast against all alive bodies (expanded Minkowski sum ray-vs-AABB/Sphere)."""
    var best = RaycastHit.miss()
    if (
        world.storage_ptr == 0
        or not (_vec3_finite(origin) and _vec3_finite(direction) and _f32_finite(radius) and _f32_finite(max_dist))
        or max_dist <= 0.0
        or radius < 0.0
        or direction.length_sq() <= Float32(1e-12)
    ):
        return best
    var d = direction.normalized()
    var r = max(radius, Float32(0.0))
    var best_t = max_dist
    var shp = world.u32_col(world.off_shape)
    var gen = world.u32_col(world.off_gen)
    var ent = world.u64_col(world.off_entity)
    var px = world.f32_col(world.off_px); var py = world.f32_col(world.off_py); var pz = world.f32_col(world.off_pz)
    var hx = world.f32_col(world.off_hx); var hy = world.f32_col(world.off_hy); var hz = world.f32_col(world.off_hz)

    var first = 0
    var left = UInt32(0)
    while True:
        while left == 0 and first < world.high_water:
            left = UInt32(pack_bits(_seen(world, first, mask) & _on_way(world, first, origin, d, r, best_t)))
            first += TILE_WIDTH
        if left == 0:
            break
        var i = first - TILE_WIDTH + Int(count_trailing_zeros(left))
        left &= left - 1
        var sk = shp[unsafe_offset=i]
        var bp = Vec3f(px[unsafe_offset=i], py[unsafe_offset=i], pz[unsafe_offset=i])
        var t_hit = Float32(0.0)
        var n_hit = Vec3f(0.0, 1.0, 0.0)
        var ok = False
        if sk == SHAPE_PLANE:
            var pn = Vec3f(hx[unsafe_offset=i], hy[unsafe_offset=i], hz[unsafe_offset=i]).normalized()
            var denom = d.dot(pn)
            if abs(denom) > Float32(1e-6):
                var d0 = (origin - bp).dot(pn) - r
                if d0 >= Float32(-1e-4) and denom < Float32(0.0):
                    var t = max(Float32(0.0), -d0 / denom)
                    if t < best_t:
                        t_hit = t; n_hit = pn; ok = True
        elif sk == SHAPE_SPHERE:
            ok = _cast_on_ball(origin, d, best_t, bp, hx[unsafe_offset=i] + r, t_hit, n_hit)
        elif sk == SHAPE_CAPSULE:
            ok = ray_vs_oriented_capsule(
                origin, d, best_t, bp, body_quat(world, i), hx[unsafe_offset=i] + r, hy[unsafe_offset=i], False, t_hit, n_hit
            )
        elif sk == SHAPE_BOX:
            ok = ray_vs_rounded_obb(
                origin, d, best_t, bp, body_quat(world, i), hx[unsafe_offset=i], hy[unsafe_offset=i], hz[unsafe_offset=i], r, False, t_hit, n_hit
            )
        elif sk == SHAPE_HULL:
            var share = Float32(1.0)
            ok = sweep_core_hull(world, i, _point(), origin, d * best_t, r, share, n_hit)
            t_hit = share * best_t
        elif sk == SHAPE_MESH:
            var share = Float32(1.0)
            var on = Vec3f(0.0, 0.0, 0.0)
            ok = sweep_core_mesh(world, i, _point(), origin, d * best_t, r, share, n_hit, on)
            t_hit = share * best_t
        if ok and t_hit >= Float32(0.0) and t_hit < best_t:
            best_t = t_hit
            var hp = Vec3f(origin.x + d.x * t_hit, origin.y + d.y * t_hit, origin.z + d.z * t_hit)
            best = RaycastHit(body_handle_make(UInt32(i), gen[unsafe_offset=i]), ent[unsafe_offset=i], hp, n_hit, t_hit, 1)
    return best


@always_inline
def _vsub(a: Vec3f, b: Vec3f) -> Vec3f:
    return Vec3f(a.x - b.x, a.y - b.y, a.z - b.z)


def physics_trimesh_raycast(
    tris: Pointer[TriMeshTriangle, ImmAnyOrigin],
    tri_count: Int,
    origin: Vec3f,
    direction: Vec3f,
    max_dist: Float32,
) -> RaycastHit:
    """Watertight ray against the triangles of a static level (Woop, Benthin and Wald 2013).

    The ray becomes an axis, and each edge a line in the plane across it. Two triangles that share
    an edge see the ray on opposite sides of it, or on it: products of Float32 are exact in Float64.
    """
    var best = RaycastHit.miss()
    if tri_count <= 0 or max_dist <= 0.0:
        return best
    var d = direction.normalized()
    var along = 0 if abs(d.x) > max(abs(d.y), abs(d.z)) else (1 if abs(d.y) > abs(d.z) else 2)
    var best_t = max_dist
    for i in range(tri_count):
        var tri = tris[unsafe_offset=i]
        var a = _across_ray(tri.v0 - origin, d, along)
        var b = _across_ray(tri.v1 - origin, d, along)
        var c = _across_ray(tri.v2 - origin, d, along)
        var u = _edge_side(c, b)
        var v = _edge_side(a, c)
        var w = _edge_side(b, a)
        if min(u, v, w) < 0.0 and max(u, v, w) > 0.0:
            continue
        var area = u + v + w
        if area == 0.0:
            continue
        var t = Float32((u * Float64(a.z) + v * Float64(b.z) + w * Float64(c.z)) / area)
        if t > Float32(1e-5) and t < best_t:
            best_t = t
            var n = (tri.v1 - tri.v0).cross(tri.v2 - tri.v0).normalized()
            if n.dot(d) > 0.0:
                n = -n
            best = RaycastHit(UInt64(i), UInt64(i), origin + d * t, n, t, 1)
    return best


@always_inline
def _closest_point_on_tri(p: Vec3f, a: Vec3f, b: Vec3f, c: Vec3f) -> Vec3f:
    var ab = _vsub(b, a); var ac = _vsub(c, a); var ap = _vsub(p, a)
    var d1 = ab.dot(ap); var d2 = ac.dot(ap)
    if d1 <= 0.0 and d2 <= 0.0:
        return a
    var bp = _vsub(p, b)
    var d3 = ab.dot(bp); var d4 = ac.dot(bp)
    if d3 >= 0.0 and d4 <= d3:
        return b
    var vc = d1 * d4 - d3 * d2
    if vc <= 0.0 and d1 >= 0.0 and d3 <= 0.0:
        var v = d1 / max(d1 - d3, TINY)
        return Vec3f(a.x + ab.x * v, a.y + ab.y * v, a.z + ab.z * v)
    var cp = _vsub(p, c)
    var d5 = ab.dot(cp); var d6 = ac.dot(cp)
    if d6 >= 0.0 and d5 <= d6:
        return c
    var vb = d5 * d2 - d1 * d6
    if vb <= 0.0 and d2 >= 0.0 and d6 <= 0.0:
        var w = d2 / max(d2 - d6, TINY)
        return Vec3f(a.x + ac.x * w, a.y + ac.y * w, a.z + ac.z * w)
    var va = d3 * d6 - d5 * d4
    if va <= 0.0 and (d4 - d3) >= 0.0 and (d5 - d6) >= 0.0:
        var w = (d4 - d3) / max((d4 - d3) + (d5 - d6), TINY)
        var bc = _vsub(c, b)
        return Vec3f(b.x + bc.x * w, b.y + bc.y * w, b.z + bc.z * w)
    var denom = Float32(1.0) / max(va + vb + vc, TINY)
    var v = vb * denom; var w = vc * denom
    return Vec3f(a.x + ab.x * v + ac.x * w, a.y + ab.y * v + ac.y * w, a.z + ab.z * v + ac.z * w)


def physics_trimesh_resolve_sphere(
    tris: Pointer[TriMeshTriangle, ImmAnyOrigin],
    tri_count: Int,
    mut center: Vec3f,
    radius: Float32,
) -> Int:
    """Pushes a sphere out of penetrating static TriMesh triangles; returns contact count."""
    var hits = 0
    var r2 = radius * radius
    for i in range(tri_count):
        var tri = tris[unsafe_offset=i]
        var cp = _closest_point_on_tri(center, tri.v0, tri.v1, tri.v2)
        var diff = _vsub(center, cp)
        var d2 = diff.dot(diff)
        if d2 < r2 and d2 > Float32(1e-12):
            var dist = sqrt(d2)
            var pen = radius - dist
            var inv = pen / dist
            center = Vec3f(center.x + diff.x * inv, center.y + diff.y * inv, center.z + diff.z * inv)
            hits += 1
    return hits


def verify_trimesh_layout():
    comptime assert size_of[TriMeshTriangle]() == 36, "TriMeshTriangle must be 36 bytes"
