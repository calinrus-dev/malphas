"""Feed two reordered catalogs to the same Workbench, without a renderer or a pack."""

from std.testing import assert_equal, assert_true, assert_almost_equal
from abi.host import FrameState
from workbench.ai_bridge import ai_execute_tool_json
from ecs.world import ecs_get_telemetry, ecs_propagate_waves
from scene.scene_components import PRIM_CUBE, PRIM_SPHERE, PRIM_PLANE
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import CMD_SPAWN_PRIMITIVE, CMD_REPLACE_MESH, CMD_UNDO, EditorCommand, editor_dispatch_command
from workbench.mesh_sources import object_mesh, floor_target
from workbench.state import EditorWorldState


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
        var ok = ai_execute_tool_json(s, f, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())),
            len(bytes), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(result.unsafe_ptr())), 255,
            _test_alloc_pages, _test_free_pages)
        _ = result.unsafe_ptr()
        return ok == 1

    var before = state.ecs.alive_entity_count
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive","kind":"cube"}')))
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive","kind":"plane"}')))
    assert_true(not tool(state, frame, String('{"tool":"spawn_primitive"}')))
    assert_equal(state.ecs.alive_entity_count, before)
    assert_true(tool(state, frame, String('{"tool":"spawn_primitive","kind":"first","x":-3,"y":1,"z":2}')))
    assert_equal(object_mesh(state.ecs, state.selected_entity_id), 0)
    var pos = ecs_get_telemetry(state.ecs, state.selected_entity_id)
    assert_equal(pos.local_x, Float32(-3))
    assert_equal(pos.local_y, Float32(1))
    assert_equal(pos.local_z, Float32(2))
    assert_true(tool(state, frame, String('{"tool":"undo"}')))
    assert_equal(state.ecs.alive_entity_count, before)
    assert_true(tool(state, frame, String('{"tool":"redo"}')))
    assert_equal(state.ecs.alive_entity_count, before + 1)
    state.meshes.begin_pack()
    assert_true(not editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
    assert_true(not state.meshes.bind(PRIM_CUBE, 9, 9, -1))
    assert_true(not state.meshes.bind(PRIM_CUBE, 4096, 5000, -1))
    assert_true(state.meshes.bind(PRIM_CUBE, 5, 9, -1))
    assert_true(not state.meshes.bind(PRIM_SPHERE, 5, 9, -1))
    assert_true(state.meshes.bind(PRIM_SPHERE, 2, 9, -0.5))
    assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
    var eid = state.selected_entity_id
    _ = ecs_propagate_waves(state.ecs, True)
    var saved = ecs_get_telemetry(state.ecs, eid)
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
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_y, saved.local_y)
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
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
