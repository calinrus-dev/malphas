"""Imports a .glb as one group of objects and one history step. The host parses the file and uploads its meshes."""

from std.memory import OpaquePointer
from std.utils import StaticTuple
from abi.host import AiBridgeTable, AllocPagesFn, FrameState, FreePagesFn, GlbImport, GlbInstance
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.planar_typed import ecs_set_typed
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import ecs_despawn_recursive, ecs_propagate_waves, ecs_spawn_archetype
from scene.scene_components import MaterialCoverage, PbrMaterial, SceneCompIds, rhi_register_scene_components
from scene.scene_state import scene_root
from workbench.command_types import CMD_ERR_HISTORY, CMD_IMPORT_GLB, CommandResult
from workbench.state import LOG_ERR, LOG_WARN, EditorWorldState, editor_set_expanded, editor_set_status
from workbench.undo import record_edit

comptime GROUP_MASK = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY


def _host_import(frame: FrameState, op: UInt32, into: OpaquePointer[MutUntrackedOrigin]) -> Int32:
    if frame.ai_bridge_ptr == 0:
        return -1
    var bridge = Pointer[AiBridgeTable, ImmAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))
    return bridge[].import_glb(bridge[].ctx, op, into)


def dropped_files(frame: FrameState) -> Int32:
    var unused = UInt8(0)
    return _host_import(frame, 0, OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=unused))))


def _spawn_object(
    mut state: EditorWorldState, cids: SceneCompIds, group: UInt64, item: GlbInstance, res: GlbImport,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var at = item.position
    var eid = ecs_spawn_archetype(
        state.ecs, alloc_fn, free_fn, GROUP_MASK | COMP_RENDER, 0, group, at[0], at[1], at[2], 0, 0, 0,
        item.size, item.size, item.size, 0, res.material_id, 0, res.first_mesh_id + item.mesh,
    )
    if eid == INVALID_ENTITY or state.ecs.wave_slot_of(Int(entity_index(eid))) == 0:
        return False
    var c = item.base_color
    var e = item.emissive
    var surface = PbrMaterial(c[0], c[1], c[2], item.roughness, item.metallic, 1, e[0], e[1], e[2], item.emissive_strength, 0, 1)
    if not ecs_set_typed[PbrMaterial](state.ecs, alloc_fn, free_fn, eid, cids.material_cid, surface):
        return False
    var coverage = MaterialCoverage(item.alpha_mode, c[3], item.alpha_cutoff, 0)
    return item.alpha_mode == 0 or ecs_set_typed[MaterialCoverage](state.ecs, alloc_fn, free_fn, eid, cids.coverage_cid, coverage)


def import_glb(
    mut state: EditorWorldState, frame: FrameState, op: UInt32, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    """Imports a file that the host picks by `op`. A failure leaves the scene as it was."""
    var res = GlbImport(0, 0, 0, 0, 0, StaticTuple[UInt8, 104](fill=0))
    var rc = _host_import(frame, op, OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=res))))
    var length = 0
    while length < 103 and res.message[length] != 0:
        length += 1
    var text = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=res.message)))
    var message = StringSpan(unsafe_from_utf8=Span[UInt8, ImmAnyOrigin](unsafe_ptr=text, length=length))
    editor_set_status(state, message, LOG_WARN if rc == 0 else LOG_ERR)
    if rc != 0:
        return CommandResult.fail()

    var cids = rhi_register_scene_components(state.ecs, alloc_fn, free_fn)
    var group = ecs_spawn_archetype(state.ecs, alloc_fn, free_fn, GROUP_MASK, 0, scene_root(state.ecs), 0, 0, 0)
    var items = Pointer[GlbInstance, ImmAnyOrigin](unsafe_from_address=Int(res.instances_ptr))
    var ok = group != INVALID_ENTITY
    for i in range(Int(res.instance_count)):
        ok = ok and _spawn_object(state, cids, group, items[unsafe_offset=i], res, alloc_fn, free_fn)
    if not ok:
        _ = ecs_despawn_recursive(state.ecs, group)
        editor_set_status(state, "Import failed: the scene has no room for its objects", LOG_ERR)
        return CommandResult.fail()
    _ = ecs_propagate_waves(state.ecs, True)
    state.editor_ids.reconcile(state.ecs)
    state.glb_imported = True
    state.tree_selection.clear()
    state.selected_entity_id = group
    editor_set_expanded(state, group, res.instance_count <= 16)
    state.layout_dirty = 1
    guard record_edit(state, group, alloc_fn, free_fn, 0, CMD_IMPORT_GLB) else:
        return CommandResult.fail(CMD_ERR_HISTORY)
    return CommandResult.success(group, res.instance_count)
