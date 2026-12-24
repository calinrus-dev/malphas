"""Turns entities about any axis. `world_basis` holds the components, and what the hierarchy does with them."""

from std.math import atan2
from math.vec import Vec3f
from math.xform import Quat
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.handle import _ensure_comp_id
from ecs.planar_meta import schema_hash_of
from ecs.planar_typed import ecs_get_planar_fast, ecs_set_typed
from ecs.slab import (
    COL_LOCAL_X, COL_SCALE_X, COL_YAW, COMP_TRANSFORM, COMP_WORLD, slab_col_f32, slab_has_col, slab_header,
)
from ecs.sparse_rel import RelationEdge
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_basis import KeepScale, LocalRotation, WorldBasis, ecs_basis_component
from ecs.world_core import EcsWorld, ecs_is_alive
from ecs.world_mutate import ecs_set_local_pos, ecs_transition_comp_id
from ecs.world_storage import _find_exclusive_target, ecs_find_component_by_hash


@always_inline
def ecs_has_component(world: EcsWorld, entity_id: UInt64, comp_id: Int) -> Bool:
    """Whether a live entity has a component that is not sparse. Nothing has the component -1."""
    if comp_id < 0 or not ecs_is_alive(world, entity_id):
        return False
    var arch = world.entities()[unsafe_offset=Int(entity_index(entity_id))].archetype_idx
    return world.archetypes()[unsafe_offset=Int(arch)].mask256().has(comp_id)


def ecs_add_basis(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, keep_scale: Bool = False
) -> Bool:
    """Lets an entity inherit the rotation and the scale of a parent that has a basis too, and hand on its own.

    With `keep_scale` it takes the rotation alone, and its scale is still its size in the world. Its local values do
    not change, so below a turned parent the entity moves. See `ecs_turn_children` and `ecs_place_entity`.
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


@fieldwise_init
struct EntityFrame(TrivialRegisterPassable):
    """Where an entity stands in the world: its position, its rotation and its axes with their scale."""
    var at: Vec3f
    var turn: Quat
    var x: Vec3f
    var y: Vec3f
    var z: Vec3f

    @staticmethod
    def turned(at: Vec3f, turn: Quat) -> Self:
        return Self(
            at, turn,
            turn.rotate_vec3(Vec3f(1.0, 0.0, 0.0)), turn.rotate_vec3(Vec3f(0.0, 1.0, 0.0)), turn.rotate_vec3(Vec3f(0.0, 0.0, 1.0)),
        )

    @always_inline
    def carry(self, v: Vec3f) -> Vec3f:
        """A local offset, in the axes of the world."""
        return self.x * v.x + self.y * v.y + self.z * v.z

    @always_inline
    def bring(self, v: Vec3f) -> Vec3f:
        """An offset in the axes of the world, in local units. An axis without length gives zero."""
        var yz = self.y.cross(self.z)
        var volume = self.x.dot(yz)
        if abs(volume) < 1e-30:
            return Vec3f(0.0, 0.0, 0.0)
        return Vec3f(yz.dot(v), self.z.cross(self.x).dot(v), self.x.cross(self.y).dot(v)) * (Float32(1.0) / volume)


def _vec3_at(world: EcsWorld, entity_id: UInt64, col: Int, missing: Float32) -> Vec3f:
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
    if not slab_has_col(slab_header(rec.slab_ptr)[], col):
        return Vec3f(missing, missing, missing)
    var row = Int(rec.row_in_slab)
    return Vec3f(
        slab_col_f32(rec.slab_ptr, col)[unsafe_offset=row],
        slab_col_f32(rec.slab_ptr, col + 1)[unsafe_offset=row],
        slab_col_f32(rec.slab_ptr, col + 2)[unsafe_offset=row],
    )


def _own_turn(world: EcsWorld, entity_id: UInt64) -> Quat:
    var turn = ecs_get_rotation(world, entity_id)
    if turn:
        return turn.value().normalized()
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
    if not slab_has_col(slab_header(rec.slab_ptr)[], COL_YAW):
        return Quat.identity()
    return Quat.from_yaw(slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)])


def _set_own_turn(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, q: Quat) -> Bool:
    """Writes a rotation in the parent. While the yaw is enough, the entity needs no quaternion."""
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
    if slab_has_col(slab_header(rec.slab_ptr)[], COL_YAW):
        slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)] = Float32(2.0) * atan2(q.y, q.w)
        if q.x == 0.0 and q.z == 0.0 and not ecs_get_rotation(world, entity_id):
            return True
    return ecs_set_rotation(world, alloc_fn, free_fn, entity_id, q)


def _parent_of(world: EcsWorld, entity_id: UInt64) -> UInt64:
    if world.childof_rel_id == 0:
        return INVALID_ENTITY
    var parent = _find_exclusive_target(world, entity_id, world.childof_rel_id)
    return parent if ecs_is_alive(world, parent) else INVALID_ENTITY


def ecs_parent_frame(world: EcsWorld, entity_id: UInt64) -> EntityFrame:
    """The frame of the local values of an entity. It has the axes of the world unless the entity inherits others."""
    var parent = _parent_of(world, entity_id)
    if parent == INVALID_ENTITY:
        return EntityFrame.turned(Vec3f(0.0, 0.0, 0.0), Quat.identity())
    var up = ecs_frame(world, parent)
    var basis = ecs_basis_component(world)
    if not (ecs_has_component(world, entity_id, basis) and ecs_has_component(world, parent, basis)):
        return EntityFrame.turned(up.at, Quat.identity())
    if ecs_has_component(world, entity_id, ecs_find_component_by_hash(world, schema_hash_of[KeepScale]())):
        return EntityFrame.turned(up.at, up.turn)
    return up


def ecs_frame(world: EcsWorld, entity_id: UInt64) -> EntityFrame:
    """Where a live entity stands, from its local values and those of its parents. It does not wait for a propagation."""
    var f = ecs_parent_frame(world, entity_id)
    var size = _vec3_at(world, entity_id, COL_SCALE_X, 1.0)
    var own = _own_turn(world, entity_id)
    return EntityFrame(
        f.at + f.carry(_vec3_at(world, entity_id, COL_LOCAL_X, 0.0)), f.turn.mul(own),
        f.carry(own.rotate_vec3(Vec3f(size.x, 0.0, 0.0))),
        f.carry(own.rotate_vec3(Vec3f(0.0, size.y, 0.0))),
        f.carry(own.rotate_vec3(Vec3f(0.0, 0.0, size.z))),
    )


def _first_child(world: EcsWorld, entity_id: UInt64) -> Int:
    if world.relations.edges_ptr == 0 or world.childof_rel_id == 0:
        return -1
    var heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))
    return _next_child(world, Int(heads[unsafe_offset=Int(entity_index(entity_id))]))


def _next_child(world: EcsWorld, edge: Int) -> Int:
    """The first edge from `edge` on that belongs to a live child."""
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))
    var cur = edge
    while cur >= 0:
        var e = edges[unsafe_offset=cur]
        if e.rel_id == world.childof_rel_id and ecs_is_alive(world, e.source_entity):
            return cur
        cur = Int(e.next_tgt_edge)
    return -1


@always_inline
def _edge(world: EcsWorld, i: Int) -> RelationEdge:
    return Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))[unsafe_offset=i]


def _give_basis(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64) -> Bool:
    """Gives an entity a basis and leaves it, and everything below it, where it stands with its size."""
    if ecs_has_component(world, entity_id, ecs_basis_component(world)):
        return True
    var own = _own_turn(world, entity_id)
    if not ecs_add_basis(world, alloc_fn, free_fn, entity_id, True):
        return False
    # Its own values now are in the axes of the parent, if that has a basis.
    if not _enter_frame(world, alloc_fn, free_fn, entity_id, ecs_parent_frame(world, entity_id), own):
        return False
    # So are those of a child that had one already.
    var f = EntityFrame.turned(Vec3f(0.0, 0.0, 0.0), ecs_frame(world, entity_id).turn)
    var cur = _first_child(world, entity_id)
    while cur >= 0:
        var child = _edge(world, cur).source_entity
        if ecs_has_component(world, child, ecs_basis_component(world)):
            if not ecs_add_basis(world, alloc_fn, free_fn, child, True):
                return False
            if not _enter_frame(world, alloc_fn, free_fn, child, f, _own_turn(world, child)):
                return False
        cur = _next_child(world, Int(_edge(world, cur).next_tgt_edge))
    return True


def _enter_frame(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, f: EntityFrame, own: Quat
) -> Bool:
    """Rewrites local values that were in the axes of the world as values in the axes of `f`."""
    if f.turn.x == 0.0 and f.turn.y == 0.0 and f.turn.z == 0.0:
        return True
    var at = f.bring(_vec3_at(world, entity_id, COL_LOCAL_X, 0.0))
    ecs_set_local_pos(world, entity_id, at.x, at.y, at.z)
    return _set_own_turn(world, alloc_fn, free_fn, entity_id, f.turn.conjugate().mul(own))


def ecs_turn_children(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, skip: UInt64 = 0
) -> Bool:
    """Lets everything below an entity turn with it, from where it stands now and with its own size.

    A child with a core component of `skip` stays as it is, with all below it. Returns false if memory runs out.
    """
    if not _give_basis(world, alloc_fn, free_fn, entity_id):
        return False
    var cur = _first_child(world, entity_id)
    while cur >= 0:
        var child = _edge(world, cur).source_entity
        var mask = slab_header(world.entities()[unsafe_offset=Int(entity_index(child))].slab_ptr)[].comp_mask
        var moves = (mask & COMP_TRANSFORM) != 0 and (mask & COMP_WORLD) != 0 and (mask & skip) == 0
        if moves and not ecs_turn_children(world, alloc_fn, free_fn, child, skip):
            return False
        cur = _next_child(world, Int(_edge(world, cur).next_tgt_edge))
    return True


def ecs_place_entity(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, entity_id: UInt64, at: Vec3f, turn: Quat
) -> Bool:
    """Moves an entity to a position and a rotation in the world, and everything below it with it.

    What turns with a parent keeps its own size. An entity that has no children and no tilt only needs its yaw, and
    gets no component. Returns false for a dead entity or if memory runs out.
    """
    if not ecs_is_alive(world, entity_id):
        return False
    var was = ecs_frame(world, entity_id).turn
    var turned = was.x != turn.x or was.y != turn.y or was.z != turn.z or was.w != turn.w
    if turned and _first_child(world, entity_id) >= 0:
        if not ecs_turn_children(world, alloc_fn, free_fn, entity_id):
            return False
    elif ecs_has_component(world, _parent_of(world, entity_id), ecs_basis_component(world)):
        if not _give_basis(world, alloc_fn, free_fn, entity_id):
            return False
    var f = ecs_parent_frame(world, entity_id)
    var local = f.bring(at - f.at)
    ecs_set_local_pos(world, entity_id, local.x, local.y, local.z)
    return not turned or _set_own_turn(world, alloc_fn, free_fn, entity_id, f.turn.conjugate().mul(turn))
