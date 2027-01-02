"""Raycasts, overlaps and the body of an entity."""

from std.bit import count_trailing_zeros
from std.math import sqrt
from std.memory import pack_bits
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import Quat, TileBool, TileU32
from .bounds import _core_and_round, load_col3
from .distance import ConvexCore, _wide, core_distance
from .geometry import ray_vs_oriented_box, ray_vs_oriented_capsule, ray_vs_sphere, sphere_overlaps_oriented_shape
from .hull_bodies import body_core, ray_vs_hull
from .mesh_bodies import mesh_overlaps_ball, ray_vs_mesh
from .types import (
    ALL_LAYERS, BODY_FLAG_ALIVE, INVALID_BODY, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_MESH, SHAPE_PLANE, SHAPE_SPHERE,
    RaycastHit, _f32_finite, _vec3_finite, body_handle_make,
)
from .world import NO_BODY, PhysicsWorld, _entity_chain, body_quat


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
def _on_way(world: PhysicsWorld, i: Int, origin: Vec3f, dir: Vec3f, until: Float32) -> TileBool:
    """Those of eight bodies that a ray can meet along the unit vector `dir` before `until`. Planes and meshes always
    pass, and so do hulls: their exact tests can hit a little outside the box around the vertices."""
    var c, reach = _balls_around(world, i, origin)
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
            left = UInt32(pack_bits(_seen(world, first, mask) & _on_way(world, first, origin, d, best_t)))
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
