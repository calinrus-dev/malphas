"""Validate and apply a single reversible branch move in the Workbench."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, MAX_DEPTH_LEVELS, entity_index
from ecs.slab import COMP_HIERARCHY, COMP_PREFAB, COMP_TRANSFORM, COMP_WORLD
from ecs.world import (
    ecs_basis_component, ecs_frame, ecs_get_telemetry, ecs_has_component, ecs_parent_frame,
    ecs_place_entity, ecs_propagate_waves, ecs_query_relation_sources, ecs_reparent,
    ecs_set_local_pos,
)
from math.vec import Vec3f
from scene.scene_state import scene_root
from workbench.state import EDITOR_MODE_EDIT, LOG_ERR, EditorWorldState, editor_set_expanded, editor_set_status
from workbench.undo import undo_push


def tree_parent(world: World, eid: UInt64) -> UInt64:
    if world.raw().relations.edges_ptr == 0 or not world.is_alive(Entity.from_raw(eid)):
        return INVALID_ENTITY
    return parent_of_live(world, Int(entity_index(eid)))


@always_inline
def parent_of_live(world: World, index: Int) -> UInt64:
    """The visible parent of a live entity, once the relation store exists."""
    ref raw = world.raw()
    var edges = raw.relations.edges()
    var at = raw.relations.src_heads()[unsafe_offset=index]
    while at >= 0:
        ref edge = edges[unsafe_offset=Int(at)]
        if edge.rel_id == raw.childof_rel_id:
            # ChildOf is exclusive. A stale target or a prefab cannot act as a visible parent.
            var parent = edge.target_entity
            if not world.is_alive(Entity.from_raw(parent)):
                return INVALID_ENTITY
            var arch = raw.entities()[unsafe_offset=Int(entity_index(parent))].archetype_idx
            var prefab = (raw.archetypes()[unsafe_offset=Int(arch)].comp_mask & COMP_PREFAB) != 0
            return INVALID_ENTITY if prefab else parent
        at = edge.next_src_edge
    return INVALID_ENTITY


def _branch_fits(world: World, child: UInt64, parent: UInt64) -> Bool:
    # Count levels using the ECS scratch queue, before ecs_reparent reuses it.
    # The core saturates depth, which would otherwise let child and parent share a wave.
    ref raw = world.raw()
    var cap = Int(raw.relations.max_entities)
    if raw.relations.worklist_ptr == 0 or raw.childof_rel_id == 0:
        return False
    var queue = raw.relations.worklist()
    queue[] = child
    var head = 0
    var tail = 1
    var depth = raw.entities()[unsafe_offset=Int(entity_index(parent))].depth()
    while head < tail:
        depth += 1
        if depth >= MAX_DEPTH_LEVELS:
            return False
        var end = tail
        while head < end:
            var eid = queue[unsafe_offset=head]
            if eid == parent or not world.is_alive(Entity.from_raw(eid)) or raw.wave_slot_of(Int(entity_index(eid))) == 0:
                return False
            head += 1
            tail += ecs_query_relation_sources(raw, raw.childof_rel_id, eid, queue.unsafe_offset(tail), cap - tail)
            if tail >= cap:
                return False
    return True


def can_reparent(state: EditorWorldState, child: UInt64, parent: UInt64) -> Bool:
    if state.mode != EDITOR_MODE_EDIT or child == scene_root(state.ecs.raw()) or child == parent:
        return False
    if not state.ecs.is_alive(Entity.from_raw(child)) or not state.ecs.is_alive(Entity.from_raw(parent)):
        return False
    if tree_parent(state.ecs, child) == parent:
        return False
    var src = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(child))]
    var dst = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(parent))]
    var arch = state.ecs.raw().archetypes()
    var mask = arch[unsafe_offset=Int(src.archetype_idx)].comp_mask
    var dst_mask = arch[unsafe_offset=Int(dst.archetype_idx)].comp_mask
    var required = COMP_HIERARCHY | COMP_TRANSFORM | COMP_WORLD
    if (mask & required) != required or (dst_mask & COMP_WORLD) == 0 or ((mask | dst_mask) & COMP_PREFAB) != 0:
        return False
    return _branch_fits(state.ecs, child, parent)


def scene_reparent(
    mut state: EditorWorldState, child: UInt64, parent: UInt64, keep_world: Bool,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Move a branch through the engine hierarchy, preserving its descendants."""
    if state.undo.cursor < 0 or not can_reparent(state, child, parent):
        editor_set_status(state, "Cannot move this branch here", LOG_ERR)
        return False
    var old = tree_parent(state.ecs, child)
    _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    var before = ecs_get_telemetry(state.ecs.raw(), child)
    var target = ecs_get_telemetry(state.ecs.raw(), parent)
    var stood = ecs_frame(state.ecs.raw(), child)
    var up = ecs_parent_frame(state.ecs.raw(), child)
    var x = before.world_x - target.world_x
    var y = before.world_y - target.world_y
    var z = before.world_z - target.world_z
    if keep_world and not (abs(x) < 1e20 and abs(y) < 1e20 and abs(z) < 1e20):
        editor_set_status(state, "Invalid destination transform", LOG_ERR)
        return False
    if not ecs_reparent(state.ecs.raw_mut(), alloc_fn, free_fn, child, parent):
        editor_set_status(state, "Could not move branch", LOG_ERR)
        return False
    var ok = tree_parent(state.ecs, child) == parent and _branch_fits(state.ecs, child, parent)
    if ok:
        if keep_world:
            ok = ecs_place_entity(state.ecs.raw_mut(), alloc_fn, free_fn, child, stood.at, stood.turn)
        elif ecs_has_component(state.ecs.raw(), parent, ecs_basis_component(state.ecs.raw())):
            # The same local values, in the axes of the new parent.
            var f = ecs_frame(state.ecs.raw(), parent)
            var own = up.turn.conjugate().mul(stood.turn)
            var local = Vec3f(before.local_x, before.local_y, before.local_z)
            ok = ecs_place_entity(state.ecs.raw_mut(), alloc_fn, free_fn, child, f.at + f.turn.rotate_vec3(local), f.turn.mul(own))
        _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    if ok:
        ok = undo_push(state.undo, state.ecs, child, alloc_fn, free_fn, 0, 42)
    if not ok:
        # A failed wave allocation or history capture must not leave a partial edit.
        _ = ecs_reparent(state.ecs.raw_mut(), alloc_fn, free_fn, child, old)
        _ = ecs_place_entity(state.ecs.raw_mut(), alloc_fn, free_fn, child, stood.at, stood.turn)
        ecs_set_local_pos(state.ecs.raw_mut(), child, before.local_x, before.local_y, before.local_z)
        _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
        editor_set_status(state, "Could not store branch move", LOG_ERR)
        return False
    state.selected_entity_id = child
    state.tree_last_selection = INVALID_ENTITY
    editor_set_expanded(state, parent, True)
    state.layout_dirty = 1
    editor_set_status(state, "Branch moved in place" if keep_world else "Branch moved with local coordinates")
    return True
