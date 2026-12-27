"""Imports a .glb as one group of objects and one history step. The host parses the file and uploads its meshes and textures."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn, GlbImport, GlbInstance
from ecs import Entity
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.planar_typed import ecs_set_typed
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import ecs_propagate_waves, ecs_spawn_archetype
from scene.scene_components import MaterialCoverage, PbrMaterial, SceneCompIds, rhi_register_scene_components
from scene.scene_state import scene_root
from workbench.command_types import CMD_ERR_HISTORY, CMD_IMPORT_GLB, CommandResult
from workbench.state import LOG_ERR, LOG_WARN, EditorWorldState, editor_set_expanded, editor_set_status
from workbench.state_fmt import text_span
from workbench.undo import record_edit

comptime GROUP_MASK = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY


def _host_import(frame: FrameState, op: UInt32) -> Tuple[Int32, GlbImport]:
    var bridge = frame.ai_bridge()
    if not bridge:
        return (Int32(-1), GlbImport.empty())
    return bridge.value().import_files(op)


def dropped_files(frame: FrameState) -> Int32:
    return _host_import(frame, 0)[0]


def _spawn_object(
    mut state: EditorWorldState, cids: SceneCompIds, group: UInt64, item: GlbInstance, res: GlbImport,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var at = item.position
    var eid = ecs_spawn_archetype(
        state.ecs.raw_mut(), alloc_fn, free_fn, GROUP_MASK | COMP_RENDER, 0, group, at[0], at[1], at[2], 0, 0, 0,
        item.size, item.size, item.size, 0, res.first_material_id + item.material, 0, res.first_mesh_id + item.mesh,
    )
    if eid == INVALID_ENTITY or state.ecs.raw().wave_slot_of(Int(entity_index(eid))) == 0:
        return False
    var c = item.base_color
    var e = item.emissive
    var surface = PbrMaterial(c[0], c[1], c[2], item.roughness, item.metallic, 1, e[0], e[1], e[2], item.emissive_strength, 0, 1)
    if not ecs_set_typed[PbrMaterial](state.ecs.raw_mut(), alloc_fn, free_fn, eid, cids.material_cid, surface):
        return False
    var coverage = MaterialCoverage(item.alpha_mode, c[3], item.alpha_cutoff, 0)
    return item.alpha_mode == 0 or ecs_set_typed[MaterialCoverage](state.ecs.raw_mut(), alloc_fn, free_fn, eid, cids.coverage_cid, coverage)


def import_glb(
    mut state: EditorWorldState, frame: FrameState, op: UInt32, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    """Imports a file that the host picks by `op`. A failure leaves the scene as it was."""
    var imported = _host_import(frame, op)
    var rc = imported[0]
    var res = imported[1]
    var length = 0
    while length < 103 and res.message[length] != 0:
        length += 1
    var message = StringSpan(unsafe_from_utf8=text_span(res.message, length))
    editor_set_status(state, message, LOG_WARN if rc == 0 else LOG_ERR)
    if rc != 0:
        return CommandResult.fail()

    var cids = rhi_register_scene_components(state.ecs, alloc_fn, free_fn)
    var group = ecs_spawn_archetype(state.ecs.raw_mut(), alloc_fn, free_fn, GROUP_MASK, 0, scene_root(state.ecs), 0, 0, 0)
    var ok = group != INVALID_ENTITY
    for item in res.instances():
        ok = ok and _spawn_object(state, cids, group, item, res, alloc_fn, free_fn)
    if not ok:
        _ = state.ecs.despawn_recursive(Entity.from_raw(group))
        editor_set_status(state, "Import failed: the scene has no room for its objects", LOG_ERR)
        return CommandResult.fail()
    _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    state.editor_ids.reconcile(state.ecs)
    state.glb_imported = True
    state.tree_selection.clear()
    state.selected_entity_id = group
    editor_set_expanded(state, group, res.instance_count <= 16)
    state.layout_dirty = 1
    guard record_edit(state, group, alloc_fn, free_fn, 0, CMD_IMPORT_GLB) else:
        return CommandResult.fail(CMD_ERR_HISTORY)
    return CommandResult.success(group, res.instance_count)
