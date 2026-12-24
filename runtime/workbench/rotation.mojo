"""Rotation of an object for the gizmo, the inspector and the agent tools."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.registry import MAX_COMPONENTS
from ecs.slab import (
    COL_YAW, DIRTY_CH_EDITOR, DIRTY_CH_RENDER, DIRTY_CH_XFORM, slab_col_f32, slab_has_col, slab_header,
    slab_mark_row_epoch,
)
from ecs.world import (
    EcsWorld, ecs_basis_component, ecs_frame, ecs_get_rotation, ecs_has_component, ecs_is_alive, ecs_parent_frame,
    ecs_place_entity, ecs_query_relation_sources,
)
from math.vec import Vec3f
from math.xform import Quat
from scene.scene_state import scene_root
from workbench.hierarchy_move import tree_parent

# Past the last component. The fields of this section are three angles in degrees, not a quaternion.
comptime ROTATION_ID: Int = MAX_COMPONENTS
comptime DEGREES: Float32 = 57.2957795


def object_yaw(world: EcsWorld, eid: UInt64) -> Float32:
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    if not slab_has_col(slab_header(rec.slab_ptr)[], COL_YAW):
        return 0
    return slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)]


def turns_alone(world: EcsWorld, eid: UInt64) -> Bool:
    """Whether a yaw is all the rotation of an object, and turns nothing else."""
    var basis = ecs_basis_component(world)
    if ecs_has_component(world, eid, basis) or ecs_has_component(world, tree_parent(world, eid), basis):
        return False
    var child = INVALID_ENTITY
    var ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=child)))
    if world.childof_rel_id != 0 and ecs_query_relation_sources(world, world.childof_rel_id, eid, ptr, 1) != 0:
        return False
    return slab_has_col(slab_header(world.entities()[unsafe_offset=Int(entity_index(eid))].slab_ptr)[], COL_YAW)


def object_angles(world: EcsWorld, eid: UInt64) -> Vec3f:
    """Pitch, yaw and roll of a live object in its parent, in radians."""
    var turn = ecs_get_rotation(world, eid)
    return turn.value().normalized().angles() if turn else Vec3f(0.0, object_yaw(world, eid), 0.0)


def turn_object(mut world: EcsWorld, eid: UInt64, turn: Quat) -> Bool:
    """Gives an object a rotation in the world. What hangs from it turns with it."""
    if not ecs_is_alive(world, eid) or eid == scene_root(world) or world.free_fn_addr == 0:
        return False
    var alloc_fn = Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
    var free_fn = Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
    world.waves_dirty = 1
    return ecs_place_entity(world, alloc_fn, free_fn, eid, ecs_frame(world, eid).at, turn)


def write_angle(mut world: EcsWorld, eid: UInt64, axis: Int, radians: Float32) -> Bool:
    """Sets the pitch (0), the yaw (1) or the roll (2) of an object in its parent."""
    if not ecs_is_alive(world, eid) or axis < 0 or axis > 2:
        return False
    if axis == 1 and turns_alone(world, eid):
        var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
        slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)] = radians
        slab_mark_row_epoch(
            rec.slab_ptr, Int(rec.row_in_slab), world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
        )
        world.waves_dirty = 1
        return True
    var a = object_angles(world, eid)
    if axis == 0: a.x = radians
    elif axis == 1: a.y = radians
    else: a.z = radians
    return turn_object(world, eid, ecs_parent_frame(world, eid).turn.mul(Quat.from_angles(a.x, a.y, a.z)))
