"""The prompt and IPC expose the same live scene page, including visible parents."""

from std.testing import assert_equal, assert_true
from abi.host import FrameState
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import COMP_PREFAB, COMP_TRANSFORM
from ecs.world import ecs_spawn_archetype
from renderer.planner import build_orbit_camera_gpu
from scene.scene_components import PRIM_CAMERA, PRIM_CUBE
from test_core import _buf_contains, _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.ai_bridge import ai_execute_tool_json, ai_serialize_scene_json
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_DELETE, CMD_NEW_SCENE, CMD_REPARENT, CMD_SPAWN_PRIMITIVE, EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState


def _check(
    mut state: EditorWorldState, mut frame: FrameState, request: StringSpan, expected: StaticString,
    ok: Int32 = 1, cap: Int = 4095, absent: StaticString = "",
) raises:
    var bytes = request.as_bytes()
    var output = Array[UInt8, 4096](fill=0x5A)
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(output.unsafe_ptr()))
    var result = ai_execute_tool_json(state, frame,
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())), len(bytes), ptr, cap,
        _test_alloc_pages, _test_free_pages)
    assert_equal(result, ok)
    var size = 0
    while size < cap and ptr[unsafe_offset=size] != 0:
        size += 1
    assert_true(size > 0 and size < cap and size <= 4093)
    assert_equal(ptr[unsafe_offset=size - 1], UInt8(125))
    assert_equal(ptr[unsafe_offset=cap], UInt8(0x5A))
    var view = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr))
    assert_true(_buf_contains(view, expected), String(request))
    if len(absent.as_bytes()) > 0:
        assert_true(not _buf_contains(view, absent))
    if request == '{"tool":"inspect_scene"}' and cap == 4095:
        var prompt = Array[UInt8, 4096](fill=0x5A)
        var context = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(prompt.unsafe_ptr()))
        assert_equal(ai_serialize_scene_json(state, frame, context, 4095), size)
        for i in range(size + 1):
            assert_equal(ptr[unsafe_offset=i], context[unsafe_offset=i])
        _ = prompt.unsafe_ptr()
    _ = output.unsafe_ptr()


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var query = StaticString('{"tool":"inspect_scene"}')
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_NEW_SCENE),
        _test_alloc_pages, _test_free_pages).ok)
    var spawn = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    spawn.arg0 = PRIM_CUBE
    for _ in range(23):
        assert_true(editor_dispatch_command(state, frame, spawn, _test_alloc_pages, _test_free_pages).ok)
    var parent = state.selected_entity_id
    assert_equal(entity_index(parent), UInt32(24))
    _check(state, frame, query, '],"next_after":null}')
    spawn.arg0 = PRIM_CAMERA
    assert_true(editor_dispatch_command(state, frame, spawn, _test_alloc_pages, _test_free_pages).ok)
    var camera = state.selected_entity_id
    var move = EditorCommand.make(CMD_REPARENT)
    move.entity_id = camera
    move.arg0 = entity_index(parent)
    move.arg1 = UInt32(parent >> 32)
    assert_true(editor_dispatch_command(state, frame, move, _test_alloc_pages, _test_free_pages).ok)

    var serial = state.undo.serial
    state.ai.writes_locked = 1
    _check(state, frame, query, '],"next_after":24}', absent='"id":25,')
    _check(state, frame, '{"tool":"inspect_scene","limit":1}', '"id":1,"parent_id":0,')
    _check(state, frame, '{"tool":"inspect_scene","after":24}', '"entities":[{"id":25,"parent_id":24,"name":"Camera"')
    _check(state, frame, '{"tool":"inspect_scene","after":24,"limit":1}', '],"next_after":null}')
    _check(state, frame, '{"tool":"inspect_scene","after":25}', '"entities":[],"next_after":null}')
    _check(state, frame, '{"tool":"inspect_scene","after":4294967295}', '"entities":[],"next_after":null}')
    _check(state, frame, '{"tool":"inspect_scene","meta":{"after":100},"limit":1}', '],"next_after":1}')
    _check(state, frame, query, '],"next_after":1}', cap=320)
    _check(state, frame, query, '"error":"page_too_small"', 0, 64)
    for page in ['"after":-1', '"after":null', '"after":"2"', '"after":4294967296', '"after":2,"after":3',
                 '"limit":0', '"limit":25', '"limit":1.5', '"limit":01', '"limit":1e2', '"limit":1,"limit":2']:
        var req = String('{"tool":"inspect_scene",') + String(page) + "}"
        _check(state, frame, req, '"error":"invalid_page"', 0)
    assert_equal(state.selected_entity_id, camera)
    assert_equal(state.undo.serial, serial)
    _check(state, frame, '{"tool":"set_selection","entity_id":24}', '"ok":true')
    assert_equal(state.selected_entity_id, parent)
    state.ai.writes_locked = 0

    # A trailing prefab and a hole cannot create a phantom next page.
    var prefab = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages,
        COMP_TRANSFORM | COMP_PREFAB, 0, INVALID_ENTITY, 0, 0, 0)
    assert_equal(entity_index(prefab), UInt32(26))
    var delete = EditorCommand.make(CMD_DELETE)
    delete.entity_id = camera
    assert_true(editor_dispatch_command(state, frame, delete, _test_alloc_pages, _test_free_pages).ok)
    _check(state, frame, query, '],"next_after":null}')
    _check(state, frame, '{"tool":"inspect_scene","after":24}', '"entities":[],"next_after":null}')

    # The only entity in view comes first, although the 24 places would go to older ones.
    state.last_cam = build_orbit_camera_gpu(1.0, 0.0, 0.0, 5.0, 500.0, 0.0, 0.0)
    _check(state, frame, '{"tool":"spawn_entity","prefab":"amber","x":500,"y":0,"z":0}', '"entity_id":25')
    _check(state, frame, '{"tool":"spatial_view"}', '"objects":[{"id":25,')
    _check(state, frame, '{"tool":"spatial_view"}', '],"truncated":1,"grid":[')

    for request in ['{"tool":"spawn_entity","prefab":"castle"}', '{"tool":"set_transform","entity_id":1}',
                    '{"tool":"set_view_mode","mode":"4d"}']:
        _check(state, frame, request, '"error":"unknown_or_malformed_tool"', 0)

    # json.dumps escapes every non-ASCII character. A label keeps whole characters within its 8 bytes.
    _check(state, frame, '{"tool":"checkpoint_save","label":"\\ud83d\\ude00\\"ab\\u20ac"}', '"ok":true')
    _check(state, frame, '{"tool":"checkpoint_list"}', '"label":"😀\\"ab"')
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
