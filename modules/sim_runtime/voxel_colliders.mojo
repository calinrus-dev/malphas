"""The collider of a chunk of voxels: the faces between solid and empty ones, as a static triangle mesh of its entity."""

from std.math import isfinite
from std.sys import size_of
from ecs import Entity, World
from ecs.slab import COL_SCALE_X
from ecs.world import ecs_frame, ecs_has_component
from ecs.world_rotation import _vec3_at
from math.vec import Vec3f
from scene.scene_components import COLLIDER_NONE, COLLIDER_TRIMESH, Collider, LevelColliderRef
from sim_runtime.level_colliders import _alloc_of, _free_of, sim_drop_geometry, sim_own_geometry, sim_register_level_mesh
from sim_runtime.motion_resource import _VELOCITY_ID

comptime MAX_CHUNK_SIDE: Int = 1 << 20  # The product of three still fits in an `Int`
comptime FACE_BYTES: Int = 4 * size_of[Vec3f]() + 6 * size_of[UInt32]()


def sim_set_voxel_collider(mut world: World, entity: Entity, solid: Span[UInt8, _], nx: Int, ny: Int, nz: Int) -> Bool:
    """Gives a chunk of `nx` x `ny` x `nz` voxels its collider, in place of the one that an earlier call gave it.

    Voxel (x, y, z) is solid if bit `x + nx * (y + ny * z)` of `solid` is set, from the lowest bit of byte 0 on. The
    grid starts at the entity and grows along its axes, and the scale of the entity is the size of a voxel. Bodies and
    rays meet the new surface from the next physics step on, which wakes what rested on the old one. Without a solid
    voxel the entity has no collider. Call it again after a load, because the surface is not in the saved game.

    It takes time for each face, so set a chunk once per tick, after all of its edits. False, and no change, for a dead
    entity, one with Velocity, mirrored or with a negative scale, a side below 1, another length of `solid`, a scale that
    physics refuses, without memory or inside a loop over a query.
    """
    guard (
        world.is_alive(entity) and world.raw().readers == 0
        and 0 < nx <= MAX_CHUNK_SIDE and 0 < ny <= MAX_CHUNK_SIDE and 0 < nz <= MAX_CHUNK_SIDE
        and len(solid) == (nx * ny * nz + 7) // 8
        and not ecs_has_component(world.raw(), entity.raw(), _VELOCITY_ID)
    ) else:
        return False
    var axes = ecs_frame(world.raw(), entity.raw())
    var scale = Vec3f(axes.x.length(), axes.y.length(), axes.z.length())
    # The volume is negative for a mirrored entity, and 0 for one with a flat axis. Two negative axes keep it positive, but
    # the lengths lose their signs.
    if not isfinite(scale.x + scale.y + scale.z) or not (axes.x.cross(axes.y).dot(axes.z) > 0.0):
        return False
    var own = _vec3_at(world.raw(), entity.raw(), COL_SCALE_X, 1.0)
    if own.x < 0.0 or own.y < 0.0 or own.z < 0.0:
        return False
    var id = UInt32(0)
    var faces = _write_faces(solid, nx, ny, nz, None)
    if faces != 0:
        var bytes = UInt64(faces * FACE_BYTES)
        var pages = _alloc_of(world)(bytes, 64)
        if not pages:
            return False
        var points = pages.value().unsafe_bitcast[Vec3f]()
        _ = _write_faces(solid, nx, ny, nz, points)
        var indices = points.unsafe_offset(4 * faces).unsafe_bitcast[UInt32]()
        var corners: Array[UInt32, 6] = [0, 1, 2, 0, 2, 3]
        for i in range(6 * faces):
            indices[unsafe_offset=i] = UInt32(4 * (i // 6)) + corners[i % 6]
        id = sim_register_level_mesh(world, points.as_imm(), 4 * faces, indices.as_imm(), 2 * faces, scale)
        _free_of(world)(pages.value(), bytes)
        if id == 0:
            return False
    var look = world.get[Collider](entity).or_else(Collider(COLLIDER_TRIMESH, 1.0, 1.0, 1.0, 0.7, 0.2, 0.0))
    look.shape = COLLIDER_TRIMESH if id != 0 else COLLIDER_NONE
    look.size_x = 1.0
    look.size_y = 1.0
    look.size_z = 1.0
    # Only a component that the entity lacks needs memory. A reference without a collider changes nothing.
    var bound = world.get[LevelColliderRef](entity).or_else(LevelColliderRef(0, 0))
    if not (world.insert(entity, bound) and world.insert(entity, look)):
        if id != 0: sim_drop_geometry(world, id)
        return False
    sim_own_geometry(world, entity.raw(), id)
    return world.insert(entity, LevelColliderRef(id, 0))


@always_inline
def _is_solid(solid: Span[UInt8, _], voxel: Int) -> Bool:
    return (solid[voxel >> 3] >> UInt8(voxel & 7)) & 1 != 0


def _write_faces(
    solid: Span[UInt8, _], nx: Int, ny: Int, nz: Int, points: Optional[Pointer[Vec3f, MutUntrackedOrigin]]
) -> Int:
    """Writes the four corners of each open face, counterclockwise from outside, and returns how many faces there are.

    Every face stays a unit square. One merged from several would meet its neighbors in the middle of an edge, and
    physics only joins edges between the same two corners.
    """
    var sides: Array[Int, 3] = [nx, ny, nz]
    var strides: Array[Int, 3] = [1, nx, nx * ny]
    var units: Array[Vec3f, 3] = [Vec3f(1.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), Vec3f(0.0, 0.0, 1.0)]
    var faces = 0
    for voxel in range(nx * ny * nz):
        if not _is_solid(solid, voxel):
            continue
        var place: Array[Int, 3] = [voxel % nx, voxel // nx % ny, voxel // (nx * ny)]
        for axis in range(3):
            for side in range(2):
                var beyond = place[axis] + 2 * side - 1
                if 0 <= beyond < sides[axis] and _is_solid(solid, voxel + (2 * side - 1) * strides[axis]):
                    continue
                if points:
                    var a = Vec3f(Float32(place[0]), Float32(place[1]), Float32(place[2])) + units[axis] * Float32(side)
                    var u = units[(axis + 2 - side) % 3]
                    var v = units[(axis + 1 + side) % 3]
                    var face = points.value().unsafe_offset(4 * faces)
                    face[unsafe_offset=0] = a
                    face[unsafe_offset=1] = a + u
                    face[unsafe_offset=2] = a + u + v
                    face[unsafe_offset=3] = a + v
                faces += 1
    return faces
