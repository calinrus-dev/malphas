"""Bodies with the shape of a static mesh: how they enter a world, and sweeps, rays and overlaps against them.

A triangle is met from the side of its face only, but rays stop on both."""

from std.memory import Pointer
from math.vec import Vec3f
from math.xform import Quat
from .distance import NEVER, ConvexCore, TouchTime, Vec3d, _wide, core_distance, core_touch_time
from .mesh import MeshTriangle, NearTriangles, PhysicsMesh, TrianglesOnWay, mesh_ray
from .types import (
    BODY_DYNAMIC, BODY_STATIC, HULL_VERTICES, INVALID_BODY, SHAPE_MESH, SHAPE_SPHERE, BodyDesc, body_handle_index,
)
from .world import PhysicsWorld, _refresh_body_aabb, body_quat, load_vec3, physics_set_orientation, physics_spawn_body


def physics_spawn_mesh(
    mut world: PhysicsWorld, mesh: PhysicsMesh, pos: Vec3f, turn: Quat = Quat.identity(), restitution: Float32 = 0.2,
    friction: Float32 = 0.5, motion_type: UInt32 = BODY_STATIC, user_entity_id: UInt64 = 0,
) -> UInt64:
    """Spawns a fixed or kinematic body with the shape of `mesh`, which has to stay at its address while the
    body lives and while a snapshot with the body can be loaded.

    `pos` and `turn` place the axes the mesh was built in. Bodies touch the side of a triangle from which
    its corners run counterclockwise, and pass through the other one.
    """
    if motion_type == BODY_DYNAMIC or mesh.triangle_count == 0:
        return INVALID_BODY
    var root = mesh.nodes()[]
    var thin = Float32(1e-3)  # A flat mesh has a box all the same
    var half = Vec3f(
        max(max(abs(root.lo.x.reduce_min()), abs(root.hi.x.reduce_max())), thin),
        max(max(abs(root.lo.y.reduce_min()), abs(root.hi.y.reduce_max())), thin),
        max(max(abs(root.lo.z.reduce_min()), abs(root.hi.z.reduce_max())), thin),
    )
    var desc = BodyDesc.static_box(pos, half, restitution, friction, user_entity_id)
    desc.motion_type = motion_type
    var handle = physics_spawn_body(world, desc)
    if handle == INVALID_BODY:
        return handle
    var i = body_handle_index(handle)
    world.u32_col(world.off_shape)[unsafe_offset=i] = SHAPE_MESH
    world.u64_col(world.off_hull)[unsafe_offset=i] = UInt64(Int(Pointer(to=mesh)))
    world.f32_col(world.off_inner)[unsafe_offset=i] = 1e30  # The other body sets the margin of a contact
    world.mesh_count += 1
    physics_set_orientation(world, handle, turn.normalized())
    _refresh_body_aabb(world, i)
    return handle


@always_inline
def body_mesh(world: PhysicsWorld, i: Int) -> Pointer[PhysicsMesh, ImmUntrackedOrigin]:
    return Pointer[PhysicsMesh, ImmUntrackedOrigin](unsafe_from_address=Int(world.u64_col(world.off_hull)[unsafe_offset=i]))


struct _Corners:
    """A triangle as the vertices of a hull, which `ConvexCore` reads from memory."""
    var x: Array[Float32, 3 * HULL_VERTICES]

    def __init__(out self, t: MeshTriangle):
        self.x = Array[Float32, 3 * HULL_VERTICES](uninitialized=True)
        for k in range(8):
            var p = t.corner(min(k, 2))
            self.x[k] = p.x
            self.x[HULL_VERTICES + k] = p.y
            self.x[2 * HULL_VERTICES + k] = p.z

    @always_inline
    def core(self, q: Quat) -> ConvexCore:
        return ConvexCore.of_corners(UInt64(Int(self.x.unsafe_ptr())), 3, q)


def mesh_touch_time(
    world: PhysicsWorld, i: Int, at: Vec3f, core: ConvexCore, start: Vec3f, delta: Vec3f, gap: Float64, t_max: Float64,
    inner: Float64 = -1.0,
) -> TouchTime:
    """First time in `[0, t_max)` at which a core, from `start` on along `delta`, comes within `gap` of the
    front of mesh `i`, whose origin is `at`. The normal goes from the core to the mesh.

    With `inner`, a triangle that is that close from the start does not count, unless the ball of that radius
    inside the body gets to it later.
    """
    ref mesh = body_mesh(world, i)[]
    var q = body_quat(world, i)
    var back = q.conjugate()
    var origin = back.rotate_vec3(start - at)
    var way = back.rotate_vec3(delta)
    var from_core = _wide(at) - _wide(start)
    var x = _wide(q.rotate_vec3(Vec3f(1.0, 0.0, 0.0)))
    var y = _wide(q.rotate_vec3(Vec3f(0.0, 1.0, 0.0)))
    var z = _wide(q.rotate_vec3(Vec3f(0.0, 0.0, 1.0)))
    var g = max(gap, 0.0)
    var size = Vec3f(
        Float32((max(core.reach(x), core.reach(-x)) + g) * 1.0001), Float32((max(core.reach(y), core.reach(-y)) + g) * 1.0001),
        Float32((max(core.reach(z), core.reach(-z)) + g) * 1.0001),
    )
    var near = TrianglesOnWay(origin, way, size)
    var point = ConvexCore.of(SHAPE_SPHERE, Vec3f(0.0, 0.0, 0.0), Quat.identity())
    var best = TouchTime(t_max, Vec3d(0.0), Vec3d(0.0))
    while True:
        var place = near.next(mesh, Float32(best.t))
        if place < 0:
            break
        var t = mesh.triangles()[unsafe_offset=place]
        var n = _wide(q.rotate_vec3(t.normal))
        var high = t.normal.dot(origin - t.a)
        var low = Float64(high) + min(Float64(t.normal.dot(way)), 0.0) * best.t
        if high < Float32(0.0) or low - core.reach(-n) > gap:
            continue  # It starts behind the face, or stays over it
        var corners = _Corners(t)
        var triangle = corners.core(q)
        var touch = core_touch_time(core, triangle, from_core, _wide(delta), gap, best.t)
        if touch.t <= 0.0 and inner >= 0.0:
            touch = core_touch_time(point, triangle, from_core, _wide(delta), inner, best.t)
            if touch.t <= 0.0:
                continue
        _ = corners.x[0]
        if touch.t < best.t:
            if touch.normal[0] == 0.0 and touch.normal[1] == 0.0 and touch.normal[2] == 0.0:
                touch.normal = -n
            best = touch
    if best.t >= t_max:
        best.t = NEVER
    return best


def sweep_core_mesh(
    world: PhysicsWorld, i: Int, core: ConvexCore, start: Vec3f, delta: Vec3f, gap: Float32, mut t: Float32, mut n: Vec3f,
    mut on: Vec3f,
) -> Bool:
    """First touch before share `t` of the way `delta` of a core with a round margin and mesh `i`, at `on`."""
    var at = load_vec3(world, world.off_px, world.off_py, world.off_pz, i)
    var touch = mesh_touch_time(world, i, at, core, start, delta, Float64(gap), Float64(t))
    if touch.t >= Float64(t):
        return False
    t = Float32(touch.t)
    n = -Vec3f(Float32(touch.normal[0]), Float32(touch.normal[1]), Float32(touch.normal[2]))
    on = start + Vec3f(Float32(touch.on_b[0]), Float32(touch.on_b[1]), Float32(touch.on_b[2]))
    return True


def ray_vs_mesh(
    world: PhysicsWorld, i: Int, origin: Vec3f, dir: Vec3f, max_t: Float32, mut out_t: Float32, mut out_n: Vec3f
) -> Bool:
    """First triangle of a mesh on a ray, from either side."""
    ref mesh = body_mesh(world, i)[]
    var q = body_quat(world, i)
    var back = q.conjugate()
    var d = back.rotate_vec3(dir).normalized()
    var place = -1
    var start = back.rotate_vec3(origin - load_vec3(world, world.off_px, world.off_py, world.off_pz, i))
    var t = mesh_ray(mesh, start, d, max_t, place)
    if place < 0:
        return False
    var n = mesh.triangles()[unsafe_offset=place].normal
    out_t = t
    out_n = q.rotate_vec3(n if n.dot(d) <= Float32(0.0) else -n)
    return True


def mesh_overlaps_ball(world: PhysicsWorld, i: Int, center: Vec3f, radius: Float32) -> Bool:
    ref mesh = body_mesh(world, i)[]
    var q = body_quat(world, i)
    var at = q.conjugate().rotate_vec3(center - load_vec3(world, world.off_px, world.off_py, world.off_pz, i))
    var near = NearTriangles(at, at, radius)
    var point = ConvexCore.of(SHAPE_SPHERE, Vec3f(0.0, 0.0, 0.0), Quat.identity())
    while True:
        var place = near.next(mesh)
        if place < 0:
            return False
        var corners = _Corners(mesh.triangles()[unsafe_offset=place])
        var far = core_distance(point, corners.core(Quat.identity()), -_wide(at)).distance
        _ = corners.x[0]
        if far <= Float64(radius):
            return True
