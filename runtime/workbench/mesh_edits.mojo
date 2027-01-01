"""Identity-preserving mesh changes and object copies for the command bus."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs import Entity
from ecs.archetype import INVALID_ENTITY
from math.vec import Vec3f
from scene.scene_refs import ecs_get_authored_mesh, ecs_set_authored_mesh
from scene.scene_state import scene_root
from sim_runtime import get_position, spawn_copy
from workbench.command_types import CMD_REPLACE_MESH
from workbench.hierarchy_move import tree_parent
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState
from workbench.mesh_sources import change_mesh, object_mesh
from workbench.undo import undo_push


def replace_mesh(
    mut state: EditorWorldState, eid: UInt64, kind: UInt32, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    if state.mode != EDITOR_MODE_EDIT or not state.meshes.published or not state.meshes.available(kind):
        return False
    var before = object_mesh(state.ecs, eid)
    var before_kind = ecs_get_authored_mesh(state.ecs, eid)
    var after = Int(state.meshes.slots[Int(kind) - 1])
    if before == after or not change_mesh(state.ecs, eid, after):
        return False
    _ = ecs_set_authored_mesh(state.ecs, alloc_fn, free_fn, eid, kind)
    if not undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0, CMD_REPLACE_MESH):
        _ = change_mesh(state.ecs, eid, before)
        if before_kind != 0:
            _ = ecs_set_authored_mesh(state.ecs, alloc_fn, free_fn, eid, before_kind)
        return False
    state.layout_dirty = 1
    return True


def _cmd_duplicate_entity(mut state: EditorWorldState, src: UInt64) -> UInt64:
    """Copies an object and all below it to the right of it."""
    var at = get_position(state.ecs, Entity.from_raw(src))
    if at:
        at = at.value() + Vec3f(0.65, 0.0, 0.0)
    var copy = spawn_copy(state.ecs, Entity.from_raw(src), at)
    return copy.value().raw() if copy else INVALID_ENTITY


def keep_topmost(mut state: EditorWorldState) -> Int:
    """Drops the selected rows that lie below another one, since the copy of that one has them too, and the scene root.
    Returns how many stay."""
    var ids = state.tree_selection.ids()
    var root = scene_root(state.ecs)
    var kept = 0
    for i in range(state.tree_selection.count):
        var eid = ids[unsafe_offset=i]
        var above = tree_parent(state.ecs, eid)
        while above != INVALID_ENTITY and (above == root or state.tree_selection.find(above) < 0):
            above = tree_parent(state.ecs, above)
        if above == INVALID_ENTITY and eid != root:
            ids[unsafe_offset=kept] = eid
            kept += 1
    return kept
