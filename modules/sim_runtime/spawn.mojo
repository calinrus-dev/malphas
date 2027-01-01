"""Copies of an object and all below it, for project systems and for Duplicate in Workbench, and the matrix of the game view."""

from ecs import CoreDisabled, Entity, World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.registry import STORAGE_TAG_ZERO
from ecs.slab import (
    COL_GPU_SLOT, COL_YAW, COMP_DISABLED, COMP_HIERARCHY, MAX_PLANAR_COLS, slab_col_u32, slab_has_col, slab_header,
)
from ecs.world import ecs_get_planar_leaf_ptr, ecs_spawn_archetype
from ecs.world_core import _copy_raw_bytes, ecs_is_alive
from ecs.world_mutate import ecs_get_dynamic_blob, ecs_set_dynamic_blob, ecs_transition_comp_id
from ecs.world_rotation import (
    EntityFrame, _edge, _first_child, _next_child, _parent_of, ecs_frame, ecs_has_component, ecs_set_rotation,
    ecs_turn_children,
)
from ecs.world_storage import ecs_get_sparse_component, ecs_set_sparse_component
from math import Mat4f, Vec3f
from math.xform import Quat
from renderer.planner import SceneView, rhi_view_camera
from scene.scene_components import Joint, rhi_lookup_scene_comp_ids
from scene.scene_refs import ecs_role_hash_bytes, ecs_role_target
from sim_runtime.hud_resource import camera_clip_matrix
from sim_runtime.joint_resource import sim_set_joint
from sim_runtime.project_api import set_position, set_yaw
from sim_runtime.project_runtime import sim_has_body


def sim_spawn(mut world: World, template: StringSpan, at: Vec3f, yaw: Float32) -> Optional[Entity]:
    """Copies the object that the scene binds to the role `template`, with all below it.

    The template can be hidden. Every part of the copy is visible, the copy has no role, and its bodies exist from the
    next physics step. It stands upright at `at`, in the parent of the template, turned to `yaw` with its children.
    None without the role, without room or inside a loop over a query. Nothing of the copy stays then.
    """
    var source = ecs_role_target(world, ecs_role_hash_bytes(template.unsafe_ptr(), template.byte_length()))
    if source == INVALID_ENTITY:
        return None
    return spawn_copy(world, Entity.from_raw(source), at, yaw, shown=True)


def sim_view_projection(world: World, width: Float32, height: Float32) -> Mat4f:
    """The Vulkan clip-space matrix of the game view in an area of that size, for `project_world_marker`.

    It is that of the camera as it stands now, so place the camera of the tick first.
    """
    return camera_clip_matrix(rhi_view_camera(world, width / max(height, Float32(1.0)), SceneView.game))


def spawn_copy(
    mut world: World, source: Entity, at: Optional[Vec3f] = None, yaw: Optional[Float32] = None, shown: Bool = False
) -> Optional[Entity]:
    """Copies an object and all below it under the same parent, where it stands unless `at` or `yaw` say otherwise.
    With `shown`, no part of the copy is hidden. None, and no change, for a dead object or without room."""
    # While a query loop reads the world, rows cannot move to take the components of the copy.
    if world.raw().readers != 0 or not world.is_alive(source):
        return None
    var copy = _copy_tree(world, source.raw(), _parent_of(world.raw(), source.raw()), shown)
    if copy == INVALID_ENTITY:
        return None
    var made = Entity.from_raw(copy)
    if yaw:
        var turned = _first_child(world.raw(), copy) < 0 or ecs_turn_children(world.raw_mut(), world._alloc, world._free, copy)
        var slab = world.raw().entities()[unsafe_offset=Int(entity_index(copy))].slab_ptr
        if turned and not slab_has_col(slab_header(slab)[], COL_YAW):
            # Only drawn objects have a yaw column. A group, a light or a camera needs a quaternion.
            turned = ecs_set_rotation(world.raw_mut(), world._alloc, world._free, copy, Quat.from_yaw(yaw.value()))
        if not turned:
            _ = world.despawn_recursive(made)
            return None
        set_yaw(world, made, yaw.value())
    if at:
        set_position(world, made, at.value())
    _place_joints(world, source.raw(), copy, source.raw(), copy)
    return made


def _copy_tree(mut world: World, src: UInt64, parent: UInt64, shown: Bool) -> UInt64:
    var copy = _copy_entity(world, src, parent, shown)
    if copy == INVALID_ENTITY:
        return INVALID_ENTITY
    # A new child goes to the front of the list, so from the back on both lists end up in the same order.
    var edge = _first_child(world.raw(), src)
    var further = edge
    while further >= 0:
        edge = further
        further = _next_child(world.raw(), Int(_edge(world.raw(), edge).next_tgt_edge))
    while edge >= 0:
        var link = _edge(world.raw(), edge)
        edge = Int(link.prev_tgt_edge)
        if link.rel_id != world.raw().childof_rel_id or not ecs_is_alive(world.raw(), link.source_entity):
            continue
        if _copy_tree(world, link.source_entity, copy, shown) == INVALID_ENTITY:
            _ = world.despawn_recursive(Entity.from_raw(copy))
            return INVALID_ENTITY
    return copy


def _copy_entity(mut world: World, src: UInt64, parent: UInt64, shown: Bool) -> UInt64:
    """Copies one entity with its components, and no relation but the parent."""
    var arch = Int(world.raw().entities()[unsafe_offset=Int(entity_index(src))].archetype_idx)
    var mask = world.raw().archetypes()[unsafe_offset=arch].comp_mask
    var prefab = world.raw().archetypes()[unsafe_offset=arch].prefab_pair
    if shown:
        mask &= ~COMP_DISABLED
    var copy = ecs_spawn_archetype(world.raw_mut(), world._alloc, world._free, mask, prefab, parent, 0.0, 0.0, 0.0)
    if copy == INVALID_ENTITY:
        return INVALID_ENTITY
    var ours = world.raw().entities()[unsafe_offset=Int(entity_index(src))]
    var theirs = world.raw().entities()[unsafe_offset=Int(entity_index(copy))]
    for col in range(MAX_PLANAR_COLS):
        if col != COL_GPU_SLOT and slab_has_col(slab_header(ours.slab_ptr)[], col):
            var value = slab_col_u32(ours.slab_ptr, col)[unsafe_offset=Int(ours.row_in_slab)]
            slab_col_u32(theirs.slab_ptr, col)[unsafe_offset=Int(theirs.row_in_slab)] = value
    # The spawn links only entities with the hierarchy component. Those of a project can have a parent without it.
    if _parent_of(world.raw(), copy) != parent:
        _ = world.reparent(Entity.from_raw(copy), Entity.from_raw(parent))
    var placed = _parent_of(world.raw(), copy) == parent and (
        (mask & COMP_HIERARCHY) == 0 or world.raw().wave_slot_of(Int(entity_index(copy))) != 0
    )
    if placed and _copy_registered_components(world, src, copy):
        return copy
    _ = world.despawn_recursive(Entity.from_raw(copy))
    return INVALID_ENTITY


def _copy_registered_components(mut world: World, src: UInt64, dst: UInt64) -> Bool:
    """Copies light, material, camera and every other component with an ID from 64 on. A spawn sets only the first 64.
    A scene has one Environment, so the copy gets none. False if memory runs out."""
    var env_cid = rhi_lookup_scene_comp_ids(world).env_cid
    var alloc_fn = world._alloc
    var free_fn = world._free
    ref raw = world.raw_mut()
    for cid in range(64, Int(raw.comp_count)):
        var size = Int(raw.comp_descs()[unsafe_offset=cid].size_bytes)
        # Attach first: it moves the row of the copy, and a sparse pool that grows moves the source.
        if ecs_get_sparse_component(raw, src, cid) != 0:
            if not ecs_set_sparse_component(raw, alloc_fn, free_fn, dst, cid, 0):
                return False
            _copy_raw_bytes(ecs_get_sparse_component(raw, dst, cid), ecs_get_sparse_component(raw, src, cid), size)
            continue
        if cid == env_cid or not ecs_has_component(raw, src, cid):
            continue
        if raw.comp_descs()[unsafe_offset=cid].storage_kind == STORAGE_TAG_ZERO:
            if not ecs_transition_comp_id(raw, alloc_fn, free_fn, dst, cid, 0):
                return False
            continue
        if not ecs_set_dynamic_blob(raw, alloc_fn, free_fn, dst, cid, 0, 0):
            return False
        var layout = raw.comp_planar_layouts()[unsafe_offset=cid]
        if ecs_get_planar_leaf_ptr(raw, src, cid, 0) != 0:
            for leaf in range(Int(layout.leaf_count)):
                _copy_raw_bytes(
                    ecs_get_planar_leaf_ptr(raw, dst, cid, leaf), ecs_get_planar_leaf_ptr(raw, src, cid, leaf),
                    Int(layout.leaf_sizes[leaf]),
                )
        else:
            var stored = ecs_get_dynamic_blob(raw, src, cid)
            # A cold column has no memory before the first write to its slab. The copy already reads as zero.
            if stored != 0:
                _copy_raw_bytes(ecs_get_dynamic_blob(raw, dst, cid), stored, size)
    return True


def joint_holder(world: World, eid: UInt64, target: UInt64) -> UInt64:
    """The entity whose body a joint of `eid` holds on to, as Play resolves it. INVALID_ENTITY is the ground."""
    if target != 0:
        return target
    var parent = _parent_of(world.raw(), eid)
    return parent if parent != INVALID_ENTITY and sim_has_body(world, parent) else INVALID_ENTITY


def joint_holder_frame(world: World, eid: UInt64, target: UInt64) -> EntityFrame:
    """Where the other side of a joint stands. The ground stands at the origin, and so does an object that is gone."""
    var holder = joint_holder(world, eid, target)
    if not world.is_alive(Entity.from_raw(holder)):
        return EntityFrame.turned(Vec3f(0, 0, 0), Quat.identity())
    return ecs_frame(world.raw(), holder)


def _twin(world: World, src: UInt64, copy: UInt64, part: UInt64) -> UInt64:
    """The entity at or below `copy` that is the copy of `part`, or INVALID_ENTITY if `part` is not at or below `src`."""
    if src == part:
        return copy
    var a = _first_child(world.raw(), src)
    var b = _first_child(world.raw(), copy)
    while a >= 0 and b >= 0:
        var ours = _edge(world.raw(), a)
        var theirs = _edge(world.raw(), b)
        var found = _twin(world, ours.source_entity, theirs.source_entity, part)
        if found != INVALID_ENTITY:
            return found
        a = _next_child(world.raw(), Int(ours.next_tgt_edge))
        b = _next_child(world.raw(), Int(theirs.next_tgt_edge))
    return INVALID_ENTITY


def _place_joints(mut world: World, root: UInt64, root_copy: UInt64, src: UInt64, copy: UInt64):
    """Ties the joints at and below `copy` to the copies of the parts that they held. One that holds on to something else
    moves its other end along with the copy."""
    var found = world.get[Joint](Entity.from_raw(copy))
    if found:
        var joint = found.value()
        var twin = _twin(world, root, root_copy, joint.target_entity) if joint.target_entity != 0 else INVALID_ENTITY
        if twin != INVALID_ENTITY:
            joint.target_entity = twin
            _ = sim_set_joint(world, copy, joint)
        # A hidden part is shown with its parent, which then has its body back. A visible one holds on to the ground until then.
        elif src == root or joint.target_entity != 0 or not sim_has_body(
            world, _parent_of(world.raw(), copy), hidden=world.has[CoreDisabled](Entity.from_raw(copy))
        ):
            var other = joint_holder_frame(world, copy, joint.target_entity)
            var was = ecs_frame(world.raw(), src)
            var now = ecs_frame(world.raw(), copy)
            var held = other.at + other.turn.rotate_vec3(Vec3f(joint.anchor_ax, joint.anchor_ay, joint.anchor_az))
            var moved = now.at - was.at
            if was.turn.x != now.turn.x or was.turn.y != now.turn.y or was.turn.z != now.turn.z or was.turn.w != now.turn.w:
                var turn = now.turn.mul(was.turn.conjugate())
                moved = now.at + turn.rotate_vec3(held - was.at) - held
                var axis = turn.rotate_vec3(other.turn.rotate_vec3(Vec3f(joint.axis_x, joint.axis_y, joint.axis_z)))
                axis = other.turn.conjugate().rotate_vec3(axis)
                joint.axis_x = axis.x
                joint.axis_y = axis.y
                joint.axis_z = axis.z
            var by = other.turn.conjugate().rotate_vec3(moved)
            joint.anchor_ax += by.x
            joint.anchor_ay += by.y
            joint.anchor_az += by.z
            _ = sim_set_joint(world, copy, joint)
    var a = _first_child(world.raw(), src)
    var b = _first_child(world.raw(), copy)
    while a >= 0 and b >= 0:
        var ours = _edge(world.raw(), a)
        var theirs = _edge(world.raw(), b)
        _place_joints(world, root, root_copy, ours.source_entity, theirs.source_entity)
        a = _next_child(world.raw(), Int(ours.next_tgt_edge))
        b = _next_child(world.raw(), Int(theirs.next_tgt_edge))
