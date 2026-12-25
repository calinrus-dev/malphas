"""Group sibling branches on an isolated candidate world, then publish one history step."""
from std.memory import OpaquePointer

from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import COMP_HIERARCHY, COMP_PREFAB, COMP_TRANSFORM, COMP_WORLD
from ecs.planar_meta import schema_hash_of
from ecs.sparse_rel import sparse_pool_get
from ecs.world import (
    EcsWorld, KeepScale, LocalRotation, WorldBasis, ecs_despawn, ecs_frame, ecs_get_telemetry, ecs_is_alive,
    ecs_place_entity, ecs_propagate_waves, ecs_query_relation_sources, ecs_query_relation_targets, ecs_reparent, ecs_spawn_archetype,
    ecs_transition_component, ecs_world_destroy,
)
from ecs.world_storage import ecs_find_component_by_hash
from scene.scene_state import scene_root, scene_set_root
from workbench.hierarchy_move import _branch_fits, tree_parent
from workbench.state import EDITOR_MODE_EDIT, LOG_ERR, TREE_FILTER_ALL, EditorWorldState, editor_set_expanded, editor_set_status
from workbench.tree_selection import selection_at, selection_count
from workbench.undo import _capture_snapshot_into, restore_draw_order, stage_snapshot, undo_push

comptime GROUP_MASK = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY


def can_ungroup(world: EcsWorld, eid: UInt64) -> Bool:
    if eid == scene_root(world) or not ecs_is_alive(world, eid) or tree_parent(world, eid) == INVALID_ENTITY:
        return False
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var mask = arch.mask256()
    # A turned group has these, and its children keep their place without it.
    comptime BASIS = schema_hash_of[WorldBasis]()
    comptime ROTATION = schema_hash_of[LocalRotation]()
    comptime KEEP_SCALE = schema_hash_of[KeepScale]()
    for hash in [BASIS, ROTATION, KEEP_SCALE]:
        var cid = ecs_find_component_by_hash(world, hash)
        if cid >= 0: mask = mask.without_bit(cid)
    if mask.w0 != GROUP_MASK or (mask.w1 | mask.w2 | mask.w3 | arch.prefab_pair) != 0:
        return False
    # Only remove pure containers. Preserve objects with extra data or links.
    for i in range(Int(world.sparse_pool_count)):
        if sparse_pool_get(world.sparse_pools()[unsafe_offset=i], Int(entity_index(eid))) != 0:
            return False
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.worklist_ptr))
    if ecs_query_relation_targets(world, eid, 0, p, 2) != 1:
        return False
    var capacity = Int(world.relations.max_entities)
    var children = ecs_query_relation_sources(world, world.childof_rel_id, eid, p, capacity)
    return children > 0 and children == ecs_query_relation_sources(world, 0, eid, p, capacity)


def can_group(state: EditorWorldState) -> Bool:
    var count = selection_count(state.tree_selection, state.ecs, state.selected_entity_id)
    if count < 2:
        return False
    var parent = tree_parent(state.ecs, state.selected_entity_id)
    var root = scene_root(state.ecs)
    for i in range(count):
        var eid = selection_at(state.tree_selection, state.ecs, state.selected_entity_id, i)
        if eid == INVALID_ENTITY or eid == root or tree_parent(state.ecs, eid) != parent:
            return False
    return True


def _attach(
    mut world: EcsWorld, eid: UInt64, target: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var mask = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask
    if (mask & (COMP_TRANSFORM | COMP_WORLD | COMP_PREFAB)) != (COMP_TRANSFORM | COMP_WORLD):
        return False
    var before = ecs_get_telemetry(world, eid)
    var stood = ecs_frame(world, eid)
    var parent = ecs_get_telemetry(world, target)
    if not (abs(before.world_x - parent.world_x) < 1e20 and abs(before.world_y - parent.world_y) < 1e20 and abs(before.world_z - parent.world_z) < 1e20):
        return False
    if (mask & COMP_HIERARCHY) == 0:
        if not ecs_transition_component(world, alloc_fn, free_fn, eid, COMP_HIERARCHY, 0):
            return False
    if not ecs_reparent(world, alloc_fn, free_fn, eid, target):
        return False
    if tree_parent(world, eid) != target or not _branch_fits(world, eid, target):
        return False
    return ecs_place_entity(world, alloc_fn, free_fn, eid, stood.at, stood.turn)


def _edit_group(
    mut world: EcsWorld, state: EditorWorldState, ungroup: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> UInt64:
    var primary = state.selected_entity_id
    var parent = tree_parent(world, primary)
    if ungroup:
        # The candidate owns a separate traversal queue. Keep the original child
        # list in the source queue while the candidate changes its own edges.
        var capacity = Int(state.ecs.relations.max_entities)
        var kids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(state.ecs.relations.worklist_ptr))
        var n = ecs_query_relation_sources(world, world.childof_rel_id, primary, kids, capacity)
        for i in range(n):
            if not _attach(world, kids[unsafe_offset=i], parent, alloc_fn, free_fn):
                return INVALID_ENTITY
        if n == 0 or not ecs_despawn(world, primary):
            return INVALID_ENTITY
        return kids[]

    var count = selection_count(state.tree_selection, state.ecs, primary)
    var x = Float32(0)
    var y = Float32(0)
    var z = Float32(0)
    for i in range(count):
        var eid = selection_at(state.tree_selection, state.ecs, primary, i)
        var t = ecs_get_telemetry(world, eid)
        x += t.world_x
        y += t.world_y
        z += t.world_z
    if parent == INVALID_ENTITY:
        parent = scene_root(world)
    var base = ecs_get_telemetry(world, parent)
    var group = ecs_spawn_archetype(
        world, alloc_fn, free_fn, GROUP_MASK, 0, parent,
        x / Float32(count) - base.world_x, y / Float32(count) - base.world_y, z / Float32(count) - base.world_z,
    )
    if group == INVALID_ENTITY or tree_parent(world, group) != parent or not _branch_fits(world, group, parent):
        return INVALID_ENTITY
    # In place, so that it turns with its parent if that is turned.
    var f = ecs_frame(world, group)
    if not ecs_place_entity(world, alloc_fn, free_fn, group, f.at, f.turn):
        return INVALID_ENTITY
    _ = ecs_propagate_waves(world, True)
    for i in range(count):
        var eid = selection_at(state.tree_selection, state.ecs, primary, i)
        if not _attach(world, eid, group, alloc_fn, free_fn):
            return INVALID_ENTITY
    return group


def scene_group(
    mut state: EditorWorldState, ungroup: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, action: UInt16,
) -> Bool:
    if state.mode != EDITOR_MODE_EDIT or state.undo.cursor < 0:
        return False
    if ungroup:
        if selection_count(state.tree_selection, state.ecs, state.selected_entity_id) != 1 or not can_ungroup(state.ecs, state.selected_entity_id):
            return False
    elif not can_group(state):
        editor_set_status(state, "Select siblings to group", LOG_ERR)
        return False
    var ptr = UInt64(0)
    var cap = UInt64(0)
    var length = UInt64(0)
    if not _capture_snapshot_into(state.ecs, alloc_fn, free_fn, ptr, cap, length):
        editor_set_status(state, "Could not snapshot the scene", LOG_ERR)
        return False
    var candidate = EcsWorld.empty()
    var ready = stage_snapshot(state.ecs, candidate, alloc_fn, free_fn, ptr, length)
    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ptr)), cap)
    if not ready:
        editor_set_status(state, "Could not stage group edit", LOG_ERR)
        return False
    scene_set_root(candidate, scene_root(state.ecs))
    var selected = _edit_group(candidate, state, ungroup, alloc_fn, free_fn)
    if selected == INVALID_ENTITY or not restore_draw_order(state.ecs, candidate):
        ecs_world_destroy(candidate, free_fn)
        editor_set_status(state, "Group edit failed. Scene unchanged", LOG_ERR)
        return False
    _ = ecs_propagate_waves(candidate, True)
    if not undo_push(state.undo, candidate, selected, alloc_fn, free_fn, 0, action):
        ecs_world_destroy(candidate, free_fn)
        editor_set_status(state, "Could not store group edit", LOG_ERR)
        return False
    ecs_world_destroy(state.ecs, free_fn)
    state.ecs = candidate^
    state.selected_entity_id = selected
    state.tree_selection.clear()
    state.tree_search_buf[0] = 0
    state.tree_search_len = 0
    state.tree_filter_chip = TREE_FILTER_ALL
    state.tree_last_selection = INVALID_ENTITY
    editor_set_expanded(state, selected, True)
    state.layout_dirty = 1
    editor_set_status(state, "Ungrouped" if ungroup else "Grouped selection")
    return True
