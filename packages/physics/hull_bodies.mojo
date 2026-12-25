"""Bodies with the shape of a convex hull: how they enter a world, touch the other shapes and meet rays."""

from std.memory import Pointer
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import Quat
from .box_contact import ShapeAxes, _vec3
from .contact import ContactSet, PatchF32
from .distance import ConvexCore, _wide, core_touch_time
from .hull import PhysicsHull
from .hull_contact import BoxFaces, Faces, collide_plane_polyhedron, collide_polyhedra, collide_round_polyhedron, faces_of
from .types import (
    BODY_DYNAMIC, INVALID_BODY, SHAPE_BOX, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_PLANE, SHAPE_SPHERE, BodyDesc,
    body_handle_index,
)
from .world import (
    PhysicsWorld, _refresh_body_aabb, _store_vec3, body_quat, even_out_inertia, load_vec3, physics_set_orientation,
    physics_spawn_body,
)


def physics_spawn_hull(
    mut world: PhysicsWorld, hull: PhysicsHull, pos: Vec3f, turn: Quat = Quat.identity(), mass: Float32 = 1.0,
    restitution: Float32 = 0.2, friction: Float32 = 0.5, motion_type: UInt32 = BODY_DYNAMIC, user_entity_id: UInt64 = 0,
) -> UInt64:
    """Spawns a body with the shape of `hull`, which has to stay at its address while the body lives and
    while a snapshot with the body can be loaded.

    `pos` and `turn` place the cloud the hull was built from. The body itself sits at the center of
    mass, along the principal axes: its position is `pos + turn * hull.center` and its orientation
    `turn * hull.turn`.
    """
    var q = turn.normalized()
    var desc = BodyDesc.dynamic_box(pos + q.rotate_vec3(hull.center), hull.half, mass, restitution, friction, user_entity_id)
    desc.motion_type = motion_type
    var handle = physics_spawn_body(world, desc)
    if handle == INVALID_BODY:
        return handle
    var i = body_handle_index(handle)
    world.u32_col(world.off_shape)[unsafe_offset=i] = SHAPE_HULL
    world.u64_col(world.off_hull)[unsafe_offset=i] = UInt64(Int(Pointer(to=hull)))
    world.f32_col(world.off_inner)[unsafe_offset=i] = hull.inner
    var inv_m = world.f32_col(world.off_inv_mass)[unsafe_offset=i]
    var inv_i = even_out_inertia(Vec3f(inv_m / hull.inertia.x, inv_m / hull.inertia.y, inv_m / hull.inertia.z))
    _store_vec3(world, i, world.off_inv_ix, world.off_inv_iy, world.off_inv_iz, inv_i)
    physics_set_orientation(world, handle, q.mul(hull.turn))
    _refresh_body_aabb(world, i)
    return handle


@always_inline
def body_hull(world: PhysicsWorld, i: Int) -> Pointer[PhysicsHull, ImmUntrackedOrigin]:
    return Pointer[PhysicsHull, ImmUntrackedOrigin](unsafe_from_address=Int(world.u64_col(world.off_hull)[unsafe_offset=i]))


def body_core(world: PhysicsWorld, i: Int, inset: Float32 = 0.0) -> ConvexCore:
    """The shape of a body for distances and sweeps, in world axes around its center. The faces of a
    box or a hull come in by `inset` at least."""
    var kind = world.u32_col(world.off_shape)[unsafe_offset=i]
    var q = body_quat(world, i)
    if kind != SHAPE_HULL:
        var half = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, i)
        return ConvexCore.of(kind, half - Vec3f(inset, inset, inset) if kind == SHAPE_BOX else half, q)
    ref hull = body_hull(world, i)[]
    var core = ConvexCore.of_corners(UInt64(Int(hull.x.unsafe_ptr())), hull.vertex_count, q)
    var scale = 1.0 - Float64(inset) / Float64(hull.inner)
    core.a = core.a * scale
    core.b = core.b * scale
    core.c = core.c * scale
    return core


@always_inline
def _reach(world: PhysicsWorld, i: Int, kind: UInt32, half: Vec3f, q: Quat, way: Vec3f) -> Float32:
    """How far a body reaches from its center along the unit vector `way`."""
    if kind == SHAPE_SPHERE:
        return half.x
    var u = q.conjugate().rotate_vec3(way)
    if kind == SHAPE_CAPSULE:
        return half.x + half.y * abs(u.y)
    if kind == SHAPE_BOX:
        return half.x * abs(u.x) + half.y * abs(u.y) + half.z * abs(u.z)
    var f = faces_of(body_hull(world, i)[])
    var far = TileF32(-3e38)
    for k in range(0, f.vertex_count, TILE_WIDTH):
        far = max(far, (
            f.x.unsafe_load[width=TILE_WIDTH](k) * u.x + f.y.unsafe_load[width=TILE_WIDTH](k) * u.y
            + f.z.unsafe_load[width=TILE_WIDTH](k) * u.z
        ))
    return far.reduce_max()


def collide_hull_bodies(world: PhysicsWorld, a: Int, b: Int, d: Vec3f, margin: Float32, mut out: ContactSet) -> Bool:
    """Contact of two bodies of which one at least is a hull, B being at `d` from A."""
    out = ContactSet.empty()
    var kind_a = world.u32_col(world.off_shape)[unsafe_offset=a]
    var kind_b = world.u32_col(world.off_shape)[unsafe_offset=b]
    var ha = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, a)
    var hb = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, b)
    var qa = body_quat(world, a)
    var qb = body_quat(world, b)
    if kind_b != SHAPE_PLANE:
        # The bounds of a hull are those of the box around it, so most pairs do not touch. The way between the
        # centers parts nearly all of these.
        var dist = d.length()
        var way = d * (Float32(1.0) / max(dist, Float32(1e-18)))
        if dist - _reach(world, a, kind_a, ha, qa, way) - _reach(world, b, kind_b, hb, qb, -way) > margin:
            return False
    if kind_b == SHAPE_PLANE:
        collide_plane_polyhedron(faces_of(body_hull(world, a)[]), qa, -d.dot(hb), hb, margin, out)
    elif kind_a == SHAPE_SPHERE or kind_a == SHAPE_CAPSULE:
        var u = qa.rotate_vec3(Vec3f(0.0, ha.y if kind_a == SHAPE_CAPSULE else Float32(0.0), 0.0))
        collide_round_polyhedron(u, ha.x, faces_of(body_hull(world, b)[]), qb, body_core(world, b), d, margin, out)
    elif kind_b == SHAPE_SPHERE or kind_b == SHAPE_CAPSULE:
        var u = qb.rotate_vec3(Vec3f(0.0, hb.y if kind_b == SHAPE_CAPSULE else Float32(0.0), 0.0))
        collide_round_polyhedron(u, hb.x, faces_of(body_hull(world, a)[]), qa, body_core(world, a), -d, margin, out)
        out.flip(d)
    else:
        var box = BoxFaces(ha if kind_a == SHAPE_BOX else hb)
        var fa = box.faces() if kind_a == SHAPE_BOX else faces_of(body_hull(world, a)[])
        var fb = box.faces() if kind_b == SHAPE_BOX else faces_of(body_hull(world, b)[])
        collide_polyhedra(fa, qa, fb, qb, d, margin, out)
        _ = box.half
    return out.count > 0


def ray_vs_hull(
    world: PhysicsWorld, i: Int, origin: Vec3f, dir: Vec3f, max_t: Float32, mut out_t: Float32, mut out_n: Vec3f
) -> Bool:
    """First point of a hull on a ray. A ray that starts inside hits at once, as with the other shapes."""
    var q = body_quat(world, i)
    var back = q.conjugate()
    var o = back.rotate_vec3(origin - load_vec3(world, world.off_px, world.off_py, world.off_pz, i))
    var d = back.rotate_vec3(dir)
    var f = faces_of(body_hull(world, i)[])
    var enter = Float32(0.0)
    var leave = max_t
    var face = -1
    for k in range(f.face_count):
        var n = f.normal(k)
        var room = f.offset[unsafe_offset=k] - n.dot(o)
        var speed = n.dot(d)
        if speed == Float32(0.0):
            if room < Float32(0.0):
                return False
        elif speed < Float32(0.0):
            if room / speed > enter:
                enter = room / speed
                face = k
        else:
            leave = min(leave, room / speed)
    if enter > leave or enter >= max_t:
        return False
    out_t = enter
    out_n = q.rotate_vec3(f.normal(face)) if face >= 0 else Vec3f(0.0, 1.0, 0.0)
    return True


def sweep_core_hull(
    world: PhysicsWorld, i: Int, core: ConvexCore, start: Vec3f, delta: Vec3f, gap: Float32, mut t: Float32, mut n: Vec3f
) -> Bool:
    """First touch before share `t` of the way `delta` of a core with a round margin and hull `i`."""
    var apart = _wide(load_vec3(world, world.off_px, world.off_py, world.off_pz, i)) - _wide(start)
    var touch = core_touch_time(core, body_core(world, i), apart, _wide(delta), Float64(gap), Float64(t))
    if touch.t >= Float64(t):
        return False
    t = Float32(touch.t)
    n = -Vec3f(Float32(touch.normal[0]), Float32(touch.normal[1]), Float32(touch.normal[2]))
    if n.length_sq() == Float32(0.0):
        n = hull_way_out(world, i, start)
    return True


def hull_way_out(world: PhysicsWorld, i: Int, p: Vec3f) -> Vec3f:
    """Normal of the face nearest to a point inside a hull."""
    var q = body_quat(world, i)
    var o = q.conjugate().rotate_vec3(p - load_vec3(world, world.off_px, world.off_py, world.off_pz, i))
    var f = faces_of(body_hull(world, i)[])
    var best = 0
    var least = Float32(3e38)
    for k in range(f.face_count):
        var depth = f.offset[unsafe_offset=k] - f.normal(k).dot(o)
        if depth < least:
            least = depth
            best = k
    return q.rotate_vec3(f.normal(best))
