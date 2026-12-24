"""Turns entities about any axis. `world_basis` holds the components, and what the hierarchy does with them."""

from std.math import atan2
from math.vec import Vec3f
from math.xform import Quat
from ecs.archetype import entity_index
from ecs.handle import _ensure_comp_id
from ecs.planar_meta import schema_hash_of
from ecs.planar_typed import ecs_get_planar_fast, ecs_set_typed
from ecs.slab import COL_LOCAL_X, COL_YAW, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD, slab_col_f32, slab_header
from ecs.sparse_rel import RelationEdge
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_basis import KeepScale, LocalRotation, WorldBasis, ecs_basis_component
from ecs.world_core import EcsWorld, ecs_is_alive
from ecs.world_mutate import ecs_set_local_pos, ecs_transition_comp_id
from ecs.world_storage import ecs_find_component_by_hash


def ecs_add_basis(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, keep_scale: Bool = False
) -> Bool:
    """Lets an entity inherit the rotation and the scale of a parent that has a basis too, and hand on its own.

    With `keep_scale` it takes the rotation alone, and its scale is still its size in the world.
    """
    var cid = _ensure_comp_id[WorldBasis](world, alloc_fn, free_fn)
    if cid < 0 or not ecs_transition_comp_id(world, alloc_fn, free_fn, entity_id, cid, 0):
        return False
    if not keep_scale:
        return True
    cid = _ensure_comp_id[KeepScale](world, alloc_fn, free_fn)
    return cid >= 0 and ecs_transition_comp_id(world, alloc_fn, free_fn, entity_id, cid, 0)


def ecs_get_rotation(world: EcsWorld, entity_id: UInt64) -> Optional[Quat]:
    """The quaternion of an entity in its parent, or none if it only has a yaw."""
    var cid = ecs_find_component_by_hash(world, schema_hash_of[LocalRotation]())
    var turn = ecs_get_planar_fast[LocalRotation](world, entity_id, cid)
    if not turn:
        return None
    return Quat(turn.value().x, turn.value().y, turn.value().z, turn.value().w)


def ecs_set_rotation(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, turn: Quat
) -> Bool:
    """Turns an entity in its parent about any axis. The first call gives it a basis."""
    var cid = _ensure_comp_id[LocalRotation](world, alloc_fn, free_fn)
    return (
        cid >= 0
        and ecs_add_basis(world, alloc_fn, free_fn, entity_id)
        and ecs_set_typed(world, alloc_fn, free_fn, entity_id, cid, LocalRotation(turn.x, turn.y, turn.z, turn.w))
    )


def ecs_turn_children(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, turn: Quat, skip: UInt64 = 0
) -> Bool:
    """Lets everything below an entity turn with it, from where it stands now and with its own size.

    `turn` is the rotation of the entity in the world. A child that has a basis already stays as it is, and so does
    one with a core component of `skip`, with all below them. Returns false if memory runs out.
    """
    if world.relations.edges_ptr == 0:
        return True
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))
    var heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))
    var back = turn.conjugate()
    var cur = Int(heads[unsafe_offset=Int(entity_index(entity_id))])
    while cur >= 0:
        var edge = edges[unsafe_offset=cur]
        cur = Int(edge.next_tgt_edge)
        var child = edge.source_entity
        if edge.rel_id != world.childof_rel_id or not ecs_is_alive(world, child):
            continue
        var rec = world.entities()[unsafe_offset=Int(entity_index(child))]
        var mask = slab_header(rec.slab_ptr)[].comp_mask
        if (mask & skip) != 0 or (mask & COMP_TRANSFORM) == 0 or (mask & COMP_WORLD) == 0:
            continue
        if ecs_get_planar_fast[WorldBasis](world, child, ecs_basis_component(world)):
            continue
        var row = Int(rec.row_in_slab)
        var at = Vec3f(
            slab_col_f32(rec.slab_ptr, COL_LOCAL_X)[unsafe_offset=row],
            slab_col_f32(rec.slab_ptr, COL_LOCAL_X + 1)[unsafe_offset=row],
            slab_col_f32(rec.slab_ptr, COL_LOCAL_X + 2)[unsafe_offset=row],
        )
        var drawn = (mask & COMP_RENDER) != 0
        var yaw = slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] if drawn else Float32(0.0)
        if not ecs_add_basis(world, alloc_fn, free_fn, child, True):
            return False
        at = back.rotate_vec3(at)
        ecs_set_local_pos(world, child, at.x, at.y, at.z)
        # A group is not drawn, so it can take the axes of its parent.
        var own = Quat.from_yaw(yaw) if drawn else turn
        if drawn and turn.x == 0.0 and turn.z == 0.0:
            # The yaw alone is enough, and what animates it goes on working.
            rec = world.entities()[unsafe_offset=Int(entity_index(child))]
            slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)] = yaw - Float32(2.0) * atan2(turn.y, turn.w)
        elif drawn and not ecs_set_rotation(world, alloc_fn, free_fn, child, back.mul(own)):
            return False
        if not ecs_turn_children(world, alloc_fn, free_fn, child, own, skip):
            return False
    return True
