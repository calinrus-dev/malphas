"""Feed two reordered catalogs to the same Workbench, without a renderer or a pack."""

from std.testing import assert_equal, assert_true, assert_almost_equal
from abi.host import FrameState, GpuTelemetry, HostIoTable, MESH_POOL_BUILTIN, VkCaps, VK_CAP_REBAR
from workbench.ai_bridge import ai_execute_tool_json, ai_serialize_scene_json
from workbench.state_fmt import ascii_contains_ci
from ui.ui import UIPrimitive
from ecs.archetype import INVALID_ENTITY, entity_index
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_get_authored_mesh, ecs_has_role_binding, ecs_resolve_role
from ecs.world import ecs_get_telemetry, ecs_propagate_waves
from scene.scene_components import PRIM_CUBE, PRIM_SPHERE, PRIM_PLANE
from test_core import (
    _buf_contains, _make_empty_frame, _mock_read_file, _mock_write_file,
    _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end,
)
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_ATTACH_SCENE_COMP, CMD_DELETE, CMD_NEW_SCENE, CMD_REPLACE_MESH,
    CMD_SPAWN_PRIMITIVE, CMD_UNDO, EditorCommand, editor_dispatch_command,
)
from workbench.mesh_sources import object_mesh, floor_target, rebind_scene_meshes
from workbench.state import EditorWorldState


def lists_kinds(s: EditorWorldState, f: FrameState, text: StringSpan) -> Bool:
    var output = Array[UInt8, 4096](fill=0)
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(output.unsafe_ptr()))
    var n = ai_serialize_scene_json(s, f, ptr, 4095)
    var expected = text.as_bytes()
    var found = ascii_contains_ci(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr)), n,
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(expected.unsafe_ptr())), len(expected))
    _ = output.unsafe_ptr()
    return found


def check_agent_labels(mut s: EditorWorldState, mut f: FrameState, builtin: Bool) raises:
    for query in ['{"tool":"inspect_scene"}', '{"tool":"spatial_view"}']:
        var req = query.as_bytes()
        var result = Array[UInt8, 4096](fill=0)
        var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(result.unsafe_ptr()))
        var ok = ai_execute_tool_json(s, f, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(req.unsafe_ptr())),
            len(req), ptr, 4095, _test_alloc_pages, _test_free_pages)
        assert_equal(ok, Int32(1))
        var view = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr))
        assert_true(_buf_contains(view, '"name":"Raven Monolith"'))
        assert_true(_buf_contains(view, '"name":"Point Light"'))
        assert_true(_buf_contains(view, '"name":"Camera"'))
        assert_equal(_buf_contains(view, '"name":"Cube"'), builtin)
        assert_equal(_buf_contains(view, '"name":"Sphere"'), builtin)
        assert_equal(_buf_contains(view, '"name":"Mesh"'), not builtin)
        _ = result.unsafe_ptr()


def main() raises:
    var tracker = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var cmd = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    cmd.arg0 = PRIM_CUBE
    assert_equal(state.meshes.count(), 3)
    assert_true(not state.meshes.available(PRIM_PLANE))
    def tool(mut s: EditorWorldState, mut f: FrameState, text: String) -> Bool:
        var bytes = text.as_bytes()
        var result = Array[UInt8, 256](fill=0)
        var ok = ai_execute_tool_json(s, f, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())),
            len(bytes), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(result.unsafe_ptr())), 255,
            _test_alloc_pages, _test_free_pages)
        _ = result.unsafe_ptr()
        return ok == 1

    # No presentation or GPU timestamps are needed before the first tool request.
    var snapshot = _test_alloc_pages(128, 64).value()
    var gpu = Pointer[GpuTelemetry, MutUntrackedOrigin](unsafe_from_address=Int(snapshot))
    gpu[] = GpuTelemetry.empty()
    gpu[].mesh_count = 4
    gpu[].reserved0 = MESH_POOL_BUILTIN
    frame.gpu_telemetry_ptr = UInt64(Int(gpu))
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(mem))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    _test_free_pages(mem, 16384 * 64)
    assert_true(state.meshes.builtin_pool)
    assert_true(not state.meshes.sync_builtin_pool(frame.gpu_telemetry_ptr))
    assert_true(lists_kinds(state, frame, '"mesh_kinds":["cube","sphere","torus"]'))
    assert_equal(state.meshes.title(PRIM_CUBE), String("Cube"))
    # Match the starter project's light, camera and meshes alongside a named prefab.
    assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"point"}')))
    assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"camera"}')))
    # A camera cannot use a surface, whichever client asks for it.
    var attach = EditorCommand.make(CMD_ATTACH_SCENE_COMP)
    attach.arg0 = 2
    attach.entity_id = state.selected_entity_id
    var surface_serial = state.undo.serial
    assert_true(not editor_dispatch_command(state, frame, attach, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.undo.serial, surface_serial)
    var slot = 0
    for kind in ["cube", "sphere", "torus", "first", "second", "third"]:
        assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"') + kind + '"}'))
        assert_equal(object_mesh(state.ecs, state.selected_entity_id), slot % 3)
        slot += 1
    check_agent_labels(state, frame, True)
    var dropped = Float32(0)
    var torus = ecs_get_telemetry(state.ecs.raw(), state.selected_entity_id)
    assert_true(floor_target(state.meshes, state.ecs, state.selected_entity_id, dropped))
    assert_almost_equal(dropped + torus.world_y - torus.local_y, Float32(0.48), atol=1e-5)
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive","kind":"plane"}')))
    assert_true(tool(state, frame, String('{"tool":"undo"}')))
    assert_true(tool(state, frame, String('{"tool":"redo"}')))

    # A same-size pack has no implicit shape names, even after the built-in pool.
    gpu[].reserved0 = 0
    assert_true(state.meshes.sync_builtin_pool(frame.gpu_telemetry_ptr))
    assert_true(lists_kinds(state, frame, '"mesh_kinds":["first","second","third"]'))
    check_agent_labels(state, frame, False)
    assert_true(not floor_target(state.meshes, state.ecs, state.selected_entity_id, dropped))
    gpu[].reserved0 = MESH_POOL_BUILTIN
    assert_true(state.meshes.sync_builtin_pool(frame.gpu_telemetry_ptr))
    assert_true(state.meshes.sync_builtin_pool(0))
    gpu[].reserved0 = 0
    var before = state.ecs.entity_count()
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive","kind":"cube"}')))
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive","kind":"plane"}')))
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive"}')))
    assert_equal(state.ecs.entity_count(), before)
    assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"first","x":-3,"y":1,"z":2}')))
    assert_equal(object_mesh(state.ecs, state.selected_entity_id), 0)
    var pos = ecs_get_telemetry(state.ecs.raw(), state.selected_entity_id)
    assert_equal(pos.local_x, Float32(-3))
    assert_equal(pos.local_y, Float32(1))
    assert_equal(pos.local_z, Float32(2))
    assert_true(tool(state, frame, String('{"tool":"undo"}')))
    assert_equal(state.ecs.entity_count(), before)
    assert_true(tool(state, frame, String('{"tool":"redo"}')))
    assert_equal(state.ecs.entity_count(), before + 1)
    state.meshes.begin_pack()
    assert_true(not editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
    assert_true(not state.meshes.bind(PRIM_CUBE, 9, 9, -1))
    assert_true(not state.meshes.bind(PRIM_CUBE, 4096, 5000, -1))
    assert_true(state.meshes.bind(PRIM_CUBE, 5, 9, -1))
    assert_true(not state.meshes.bind(PRIM_SPHERE, 5, 9, -1))
    assert_true(state.meshes.bind(PRIM_SPHERE, 2, 9, -0.5))
    assert_true(not state.meshes.sync_builtin_pool(frame.gpu_telemetry_ptr))
    assert_true(lists_kinds(state, frame, '"mesh_kinds":["cube","sphere"]'))
    frame.gpu_telemetry_ptr = 0
    _test_free_pages(snapshot, 128)
    assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
    var eid = state.selected_entity_id
    _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    var saved = ecs_get_telemetry(state.ecs.raw(), eid)
    assert_equal(object_mesh(state.ecs, eid), 5)
    var y = Float32(0)
    assert_true(floor_target(state.meshes, state.ecs, eid, y))
    assert_almost_equal(y + saved.world_y - saved.local_y, Float32(1), atol=1e-5)
    var swap = EditorCommand.make(CMD_REPLACE_MESH)
    swap.arg0 = PRIM_SPHERE
    tracker[unsafe_offset=5] = 1
    assert_true(not editor_dispatch_command(state, frame, swap, _test_alloc_pages, _test_free_pages).ok)
    tracker[unsafe_offset=5] = 0
    assert_equal(object_mesh(state.ecs, eid), 5)
    assert_true(editor_dispatch_command(state, frame, swap, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(object_mesh(state.ecs, eid), 2)
    assert_equal(state.selected_entity_id, eid)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_y, saved.local_y)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(object_mesh(state.ecs, eid), 5)
    state.meshes.begin_pack()
    assert_true(not floor_target(state.meshes, state.ecs, eid, y))
    assert_true(state.meshes.bind(PRIM_CUBE, 0, 3, -0.5))
    assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(object_mesh(state.ecs, state.selected_entity_id), 0)
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive","kind":"first"}')))
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive","kind":"sphere"}')))
    assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"cube"}')))
    assert_equal(object_mesh(state.ecs, state.selected_entity_id), 0)
    assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"point"}')))
    assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"camera"}')))
    editor_world_destroy(state, _test_free_pages)

    # Issue #212: save cube + sphere, reverse catalog and reopen; delete/recreate sphere in reused slot & rebind
    var s2 = EditorWorldState()
    assert_equal(editor_world_init(s2, _test_alloc_pages, _test_free_pages), Int32(0))
    var f2 = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    f2.io_table_ptr = UInt64(Int(Pointer(to=io)))
    assert_true(editor_dispatch_command(s2, f2, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    s2.meshes.begin_pack()
    assert_true(s2.meshes.bind(PRIM_CUBE, 0, 3, -0.5))
    assert_true(s2.meshes.bind(PRIM_SPHERE, 1, 3, -0.5))
    assert_true(tool(s2, f2, String('{"tool":"spawn_primitive","kind":"cube","x":-1,"y":1,"z":0}')))
    var cube_id = s2.selected_entity_id
    assert_true(tool(s2, f2, String('{"tool":"bind_role","role":"spin","entity_id":') + String(entity_index(cube_id)) + '}'))
    assert_true(tool(s2, f2, String('{"tool":"spawn_primitive","kind":"sphere","x":1,"y":1,"z":0}')))
    var sphere_id = s2.selected_entity_id
    assert_true(tool(s2, f2, String('{"tool":"bind_role","role":"move","entity_id":') + String(entity_index(sphere_id)) + '}'))
    assert_equal(object_mesh(s2.ecs, cube_id), 0)
    assert_equal(object_mesh(s2.ecs, sphere_id), 1)
    assert_true(tool(s2, f2, String('{"tool":"save_scene","name":"stable_refs","confirm":true}')))

    # Reverse catalog order (cube -> 5, sphere -> 2) and reopen saved .mscene
    s2.meshes.begin_pack()
    assert_true(s2.meshes.bind(PRIM_CUBE, 5, 9, -0.5))
    assert_true(s2.meshes.bind(PRIM_SPHERE, 2, 9, -0.5))
    assert_true(tool(s2, f2, String('{"tool":"load_scene","name":"stable_refs"}')))
    assert_equal(object_mesh(s2.ecs, cube_id), 5)
    assert_equal(object_mesh(s2.ecs, sphere_id), 2)
    assert_equal(ecs_get_authored_mesh(s2.ecs.raw(), cube_id), PRIM_CUBE)
    assert_equal(ecs_get_authored_mesh(s2.ecs.raw(), sphere_id), PRIM_SPHERE)
    assert_equal(ecs_resolve_role(s2.ecs.raw(), ROLE_SPIN), cube_id)
    assert_equal(ecs_resolve_role(s2.ecs.raw(), ROLE_MOVE), sphere_id)

    # Delete sphere and recreate in the reused entity slot; stale binding must not resolve to replacement
    var reused_idx = entity_index(sphere_id)
    s2.selected_entity_id = sphere_id
    assert_true(editor_dispatch_command(s2, f2, EditorCommand.make(CMD_DELETE), _test_alloc_pages, _test_free_pages).ok)
    assert_true(tool(s2, f2, String('{"tool":"spawn_primitive","kind":"sphere","x":2,"y":1,"z":0}')))
    var new_sphere = s2.selected_entity_id
    assert_equal(entity_index(new_sphere), reused_idx)
    assert_true(new_sphere != sphere_id)
    assert_true(ecs_has_role_binding(s2.ecs.raw(), ROLE_MOVE))
    assert_equal(ecs_resolve_role(s2.ecs.raw(), ROLE_MOVE), INVALID_ENTITY)

    # Explicit rebinding survives save & reload (even across another catalog reorder)
    assert_true(tool(s2, f2, String('{"tool":"bind_role","role":"move","entity_id":') + String(entity_index(new_sphere)) + '}'))
    assert_equal(ecs_resolve_role(s2.ecs.raw(), ROLE_MOVE), new_sphere)
    assert_true(tool(s2, f2, String('{"tool":"save_scene","name":"stable_refs","confirm":true}')))
    s2.meshes.begin_pack()
    assert_true(s2.meshes.bind(PRIM_CUBE, 1, 3, -0.5))
    assert_true(s2.meshes.bind(PRIM_SPHERE, 0, 3, -0.5))
    assert_true(tool(s2, f2, String('{"tool":"load_scene","name":"stable_refs"}')))
    assert_equal(object_mesh(s2.ecs, cube_id), 1)
    assert_equal(object_mesh(s2.ecs, new_sphere), 0)
    assert_equal(ecs_resolve_role(s2.ecs.raw(), ROLE_SPIN), cube_id)
    assert_equal(ecs_resolve_role(s2.ecs.raw(), ROLE_MOVE), new_sphere)
    _ = rebind_scene_meshes(s2.ecs, s2.meshes)
    _ = io.read_file_fn
    editor_world_destroy(s2, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
