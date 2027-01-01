"""Roles and transforms for the systems of a project.

Components and state between ticks go through `World`: `insert`, `insert_resource`, `resource` and `resource_mut`.
`sim_spawn` in `spawn.mojo` creates objects.
"""

from std.math import floor, tau
from ecs import INVALID_ENTITY, Entity, LocalRotation, World
from ecs.archetype import EntityRecord
from ecs.slab import (
    COL_PACKED_META, COL_SCALE_X, COL_YAW, COMP_DISABLED, COMP_PREFAB, COMP_RENDER, DIRTY_CH_EDITOR, DIRTY_CH_RENDER,
    DIRTY_CH_XFORM, slab_col_f32, slab_col_u32, slab_has_col, slab_header, slab_mark_row_epoch, unpack_mesh_asset_id,
)
from ecs.world import ecs_get_pos_checked, ecs_get_rotation, ecs_set_local_pos
from math.vec import Vec3f
from math.xform import Quat
from scene.scene_refs import ecs_get_authored_mesh, ecs_has_role_binding, ecs_resolve_role, ecs_role_hash_bytes


def find_role(world: World, role: StringSpan, starter: UInt32 = 0, mesh: UInt32 = 0) -> Optional[Entity]:
    """The object that the scene binds to `role`, or None if it is deleted, disabled or not drawn.

    A scene without a binding for `role` gives the object at index `starter`, as long as it is still the first one
    there. With a `PRIM_*` in `mesh`, it also has to show that mesh.
    """
    var id = ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length())
    if ecs_has_role_binding(world, id):
        var bound = ecs_resolve_role(world, id)
        return Entity.from_raw(bound) if bound != INVALID_ENTITY else None
    var first = Entity.from_parts(starter, 0)
    if world.is_alive(first) and (mesh == 0 or _shows(world, first, mesh)):
        return first
    return None


def get_position(world: World, entity: Entity) -> Optional[Vec3f]:
    """The position of an entity in its parent. None for a dead entity."""
    var at = Vec3f(0.0, 0.0, 0.0)
    if not ecs_get_pos_checked(world.raw(), entity.raw(), at.x, at.y, at.z):
        return None
    return at


def set_position(mut world: World, entity: Entity, at: Vec3f):
    """Places an entity in its parent. Like the calls below, it does nothing to a dead entity."""
    ecs_set_local_pos(world.raw_mut(), entity.raw(), at.x, at.y, at.z)


def translate(mut world: World, entity: Entity, delta: Vec3f):
    """Moves an entity along the axes of its parent."""
    var at = get_position(world, entity)
    if at:
        set_position(world, entity, at.value() + delta)


def set_yaw(mut world: World, entity: Entity, radians: Float32):
    """Stands an entity upright and turns it to an angle about the Y axis of its parent."""
    if ecs_get_rotation(world.raw(), entity.raw()):
        _set_rotation(world, entity, Quat.from_yaw(radians))
        return
    var rec = _record_with(world, entity, COL_YAW)
    guard rec else:
        return
    slab_col_f32(rec.value().slab_ptr, COL_YAW)[unsafe_offset=Int(rec.value().row_in_slab)] = radians
    _mark(world, rec.value())


def rotate_y(mut world: World, entity: Entity, radians: Float32):
    """Turns an entity about the Y axis of its parent and keeps its tilt."""
    var turn = ecs_get_rotation(world.raw(), entity.raw())
    if turn:
        _set_rotation(world, entity, Quat.from_yaw(radians).mul(turn.value()))
        return
    var rec = _record_with(world, entity, COL_YAW)
    guard rec else:
        return
    var yaw = slab_col_f32(rec.value().slab_ptr, COL_YAW)[unsafe_offset=Int(rec.value().row_in_slab)] + radians
    set_yaw(world, entity, yaw - Float32(tau) * floor(yaw / Float32(tau)))


def set_scale(mut world: World, entity: Entity, scale: Vec3f):
    """Sets the size of an entity along its own axes, relative to its mesh."""
    var rec = _record_with(world, entity, COL_SCALE_X)
    guard rec else:
        return
    var row = Int(rec.value().row_in_slab)
    slab_col_f32(rec.value().slab_ptr, COL_SCALE_X)[unsafe_offset=row] = scale.x
    slab_col_f32(rec.value().slab_ptr, COL_SCALE_X + 1)[unsafe_offset=row] = scale.y
    slab_col_f32(rec.value().slab_ptr, COL_SCALE_X + 2)[unsafe_offset=row] = scale.z
    _mark(world, rec.value())


def _set_rotation(mut world: World, entity: Entity, turn: Quat):
    _ = world.set(entity, LocalRotation(turn.x, turn.y, turn.z, turn.w))


def _record_with(world: World, entity: Entity, column: Int) -> Optional[EntityRecord]:
    """Where a live entity keeps its row, if its slab has `column`."""
    if not world.is_alive(entity):
        return None
    var rec = world.raw().entities()[unsafe_offset=Int(entity.index())]
    if not slab_has_col(slab_header(rec.slab_ptr)[], column):
        return None
    return rec


def _mark(world: World, rec: EntityRecord):
    slab_mark_row_epoch(
        rec.slab_ptr, Int(rec.row_in_slab), world.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
    )


def _shows(world: World, entity: Entity, mesh: UInt32) -> Bool:
    """Whether a live entity is drawn with a `PRIM_*` mesh."""
    var rec = world.raw().entities()[unsafe_offset=Int(entity.index())]
    var mask = slab_header(rec.slab_ptr)[].comp_mask
    if (mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or (mask & COMP_RENDER) == 0:
        return False
    var authored = ecs_get_authored_mesh(world, entity.raw())
    if authored != 0:
        return authored == mesh
    # Without a record of its mesh, the slot in the built-in catalog tells. The cube, `PRIM_CUBE`, has slot 0.
    return unpack_mesh_asset_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]) == mesh - 1
