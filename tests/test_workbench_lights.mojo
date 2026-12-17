"""Exercise both light command sources and inspect the GPU upload after edits."""

from std.sys import size_of
from std.testing import assert_equal, assert_true
from abi.host import FrameState
from scene.scene_components import (
    CAMERA_LIGHT_ARRAY_OFFSET, GpuLight64, LIGHT_FLAG_ENABLED, LIGHT_KIND_POINT,
    MAX_GPU_LIGHTS, PRIM_POINT_LIGHT, rhi_lookup_scene_comp_ids, rhi_sync_lights_and_env,
)
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.ai_bridge import ai_execute_tool_json
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_REDO, CMD_RESET_PROPERTIES, CMD_SET_FIELD_F32, CMD_SET_LIGHT_FLAG, CMD_SET_SCENE_CHOICE,
    CMD_SPAWN_PRIMITIVE, CMD_UNDO, EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState


def _agent(mut state: EditorWorldState, mut frame: FrameState, request: String) -> Bool:
    var data = request.as_bytes()
    var result = Array[UInt8, 256](fill=0)
    var ok = ai_execute_tool_json(
        state, frame, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(data.unsafe_ptr())), len(data),
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(result.unsafe_ptr())), 255,
        _test_alloc_pages, _test_free_pages,
    )
    _ = result.unsafe_ptr()
    return ok == 1


def _send(
    mut state: EditorWorldState, mut frame: FrameState, kind: UInt16,
    arg: UInt32 = 0, index: UInt32 = 0, value: Float32 = 0, choice: UInt8 = 0,
) -> Bool:
    var cmd = EditorCommand.make(kind)
    cmd.arg0 = arg
    cmd.arg1 = index
    cmd.f0 = value
    cmd.flags = choice
    return editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    var cid = UInt32(ids.light_cid)
    comptime BUFFER_BYTES = CAMERA_LIGHT_ARRAY_OFFSET + MAX_GPU_LIGHTS * size_of[GpuLight64]()
    var mem = _test_alloc_pages(UInt64(BUFFER_BYTES), 64).value()
    var buf = UInt64(Int(mem))
    var lights = Pointer[GpuLight64, ImmutAnyOrigin](unsafe_from_address=Int(mem) + CAMERA_LIGHT_ARRAY_OFFSET)
    var n = rhi_sync_lights_and_env(state.ecs, ids, buf)
    assert_true(_send(state, frame, CMD_SPAWN_PRIMITIVE, PRIM_POINT_LIGHT))
    var eid = state.selected_entity_id
    assert_true(_send(state, frame, CMD_SET_SCENE_CHOICE, cid, choice=2))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"kind","value":3}'))
    assert_true(_send(state, frame, CMD_UNDO))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"intensity","value":35.5}'))
    assert_true(_send(state, frame, CMD_SET_FIELD_F32, cid, 1, 0.125))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"range","value":0.1}'))
    assert_true(_send(state, frame, CMD_SET_FIELD_F32, cid, 6, 1))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"dir_y","value":0}'))
    assert_equal(rhi_sync_lights_and_env(state.ecs, ids, buf), n + 1)
    var light = lights[unsafe_offset=Int(n)]
    assert_equal(Pointer(to=light.kind_bits).unsafe_bitcast[UInt32]()[], UInt32(2))
    assert_equal(light.col_r, Float32(0.125))
    assert_equal(light.range_m, Float32(0.1))
    assert_equal(light.intensity, Float32(35.5))
    assert_equal(light.dir_x, Float32(1))
    assert_equal(light.dir_y, Float32(0))

    var cursor = state.undo.cursor
    for request in [
        String('{"tool":"set_light","field":"intensity","value":-1}'),
        String('{"tool":"set_light","field":"range","value":0}'),
        String('{"tool":"set_light","field":"kind","value":1.5}'),
        String('{"tool":"set_light","field":"enabled","value":2}'),
        String('{"tool":"set_light","field":"flags","value":0}'),
        String('{"tool":"set_light","field":"dir_x","value":0}'),
        String('{"tool":"set_light","field":"enabled","value":0,"entity_id":999999}'),
    ]:
        assert_true(not _agent(state, frame, request))
    assert_true(not _send(state, frame, CMD_SET_FIELD_F32, cid, 1, 1.01))
    assert_true(not _send(state, frame, CMD_SET_LIGHT_FLAG, 4, 1))
    state.ai.writes_locked = 1
    assert_true(not _agent(state, frame, '{"tool":"set_light","field":"enabled","value":0}'))
    state.ai.writes_locked = 0
    assert_equal(state.undo.cursor, cursor)
    assert_true(_send(state, frame, CMD_SET_LIGHT_FLAG, LIGHT_FLAG_ENABLED, 0))
    assert_equal(rhi_sync_lights_and_env(state.ecs, ids, buf), n)
    assert_true(_send(state, frame, CMD_UNDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs, ids, buf), n + 1)
    assert_true(_send(state, frame, CMD_REDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs, ids, buf), n)
    assert_true(_send(state, frame, CMD_RESET_PROPERTIES, cid))
    assert_equal(rhi_sync_lights_and_env(state.ecs, ids, buf), n + 1)
    light = lights[unsafe_offset=Int(n)]
    assert_equal(light.dir_x, Float32(0))
    assert_equal(light.dir_y, Float32(-1))
    assert_equal(Pointer(to=light.kind_bits).unsafe_bitcast[UInt32]()[], LIGHT_KIND_POINT)
    assert_true(_send(state, frame, CMD_UNDO))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"enabled","value":1}'))
    assert_equal(rhi_sync_lights_and_env(state.ecs, ids, buf), n + 1)
    assert_equal(lights[unsafe_offset=Int(n)].dir_x, Float32(1))
    assert_equal(state.selected_entity_id, eid)
    _test_free_pages(mem, UInt64(BUFFER_BYTES))
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
