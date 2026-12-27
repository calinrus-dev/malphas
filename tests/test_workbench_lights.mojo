"""Exercise both light command sources and inspect the GPU upload after edits."""

from std.sys import size_of
from std.testing import assert_almost_equal, assert_equal, assert_true
from ecs.world import ecs_get_planar_leaf_ptr
from abi.host import FrameState
from scene.scene_components import (
    CAMERA_LIGHT_ARRAY_OFFSET, CAMERA_LIGHT_HEADER_OFFSET, ENV_FLAG_SUN_ANGLES, GpuLight64, LIGHT_FLAG_ENABLED, LIGHT_FLAG_CAST_SHADOWS, LIGHT_KIND_POINT,
    MAX_GPU_LIGHTS, PRIM_POINT_LIGHT, rhi_lookup_scene_comp_ids, rhi_sync_lights_and_env,
)
from scene.scene_state import scene_root
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.ai_bridge import ai_execute_tool_json
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_DUPLICATE, CMD_REDO, CMD_RESET_PROPERTIES, CMD_SET_FIELD_F32, CMD_SET_LIGHT_FLAG, CMD_SET_SCENE_CHOICE,
    CMD_SPAWN_PRIMITIVE, CMD_UNDO, EditorCommand, editor_dispatch_command,
)
from ui.ui import UI_BTN_LEFT, UI_KEY_ESC, UIPrimitive, UiRect, ui_begin_frame, ui_end_frame
from workbench.inspector_values import PropertyRange
from workbench.position import NumericTraversal, draw_numeric_field
from workbench.state import EditorWorldState


def _agent(mut state: EditorWorldState, mut frame: FrameState, request: String) -> Bool:
    var data = request.as_bytes()
    var result = Array[UInt8, 256](fill=0)
    var ok = ai_execute_tool_json(
        state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data.unsafe_ptr())), len(data),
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
    var ids = rhi_lookup_scene_comp_ids(state.ecs.raw())
    var cid = UInt32(ids.light_cid)
    comptime BUFFER_BYTES = CAMERA_LIGHT_ARRAY_OFFSET + MAX_GPU_LIGHTS * size_of[GpuLight64]()
    var mem = _test_alloc_pages(UInt64(BUFFER_BYTES), 64).value()
    var buf = UInt64(Int(mem))
    var lights = Pointer[GpuLight64, ImmAnyOrigin](unsafe_from_address=Int(mem) + CAMERA_LIGHT_ARRAY_OFFSET)
    state.selected_entity_id = scene_root(state.ecs.raw())
    assert_true(_agent(state, frame, '{"tool":"add_environment"}'))
    assert_true(_send(state, frame, CMD_SET_FIELD_F32, UInt32(ids.env_cid), 1, 90))
    assert_true(_send(state, frame, CMD_SET_FIELD_F32, UInt32(ids.env_cid), 2, -10))
    var n = rhi_sync_lights_and_env(state.ecs.raw(), ids, buf)
    var camera = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(mem))
    assert_equal(camera[unsafe_offset=19], Float32(90))
    assert_equal(camera[unsafe_offset=23], Float32(-10))
    var env_flags = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(mem) + CAMERA_LIGHT_HEADER_OFFSET + 12)[]
    assert_true((env_flags & ENV_FLAG_SUN_ANGLES) != 0)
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
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    var light = lights[unsafe_offset=Int(n)]
    assert_equal(Pointer(to=light.kind_bits).unsafe_bitcast[UInt32]()[], UInt32(2))
    assert_equal(light.col_r, Float32(0.125))
    assert_equal(light.range_m, Float32(0.1))
    assert_equal(light.intensity, Float32(35.5))
    assert_equal(light.dir_x, Float32(1))
    assert_equal(light.dir_y, Float32(0))
    assert_true(_send(state, frame, CMD_DUPLICATE))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 2)
    for i in range(Int(n), Int(n) + 2):
        assert_equal(lights[unsafe_offset=i].intensity, Float32(35.5))
        assert_equal(lights[unsafe_offset=i].range_m, Float32(0.1))
        assert_equal(lights[unsafe_offset=i].col_r, Float32(0.125))
    assert_true(_send(state, frame, CMD_UNDO))
    assert_equal(state.selected_entity_id, eid)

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
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n)
    assert_true(_send(state, frame, CMD_UNDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    assert_true(_send(state, frame, CMD_REDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n)
    assert_true(_send(state, frame, CMD_RESET_PROPERTIES, cid))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    light = lights[unsafe_offset=Int(n)]
    assert_equal(light.dir_x, Float32(0))
    assert_equal(light.dir_y, Float32(-1))
    assert_equal(Pointer(to=light.kind_bits).unsafe_bitcast[UInt32]()[], LIGHT_KIND_POINT)
    assert_true(_send(state, frame, CMD_UNDO))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"enabled","value":1}'))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    assert_equal(lights[unsafe_offset=Int(n)].dir_x, Float32(1))
    assert_equal(state.selected_entity_id, eid)
    # Spot angles are authored in degrees. The renderer must still receive ordered cosines.
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"inner_deg","value":0}'))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"outer_deg","value":90}'))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    assert_equal(lights[unsafe_offset=Int(n)].inner_cos, Float32(1))
    assert_equal(lights[unsafe_offset=Int(n)].outer_cos, Float32(0))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"inner_deg","value":30}'))
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"outer_deg","value":60}'))
    cursor = state.undo.cursor
    assert_true(not _agent(state, frame, '{"tool":"set_light","field":"outer_deg","value":30}'))
    assert_true(not _agent(state, frame, '{"tool":"set_light","field":"outer_deg","value":91}'))
    assert_true(not _agent(state, frame, '{"tool":"set_light","field":"inner_deg","value":62}'))
    assert_true(not _send(state, frame, CMD_SET_FIELD_F32, cid, 9, 0.1))
    assert_true(not _send(state, frame, CMD_SET_FIELD_F32, cid, 10, -0.5))
    assert_equal(state.undo.cursor, cursor)
    assert_true(_send(state, frame, CMD_UNDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    assert_equal(lights[unsafe_offset=Int(n)].outer_cos, Float32(0))
    assert_true(_send(state, frame, CMD_REDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    light = lights[unsafe_offset=Int(n)]
    assert_almost_equal(light.inner_cos, Float32(0.8660254), atol=1e-6)
    assert_almost_equal(light.outer_cos, Float32(0.5), atol=1e-6)

    # Drag angles in degrees, then Escape or release. Cancellation preserves every cosine bit.
    assert_true(_send(state, frame, CMD_SET_FIELD_F32, cid, 9, 0.87654321))
    var glyphs = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(mem))
    var button = UInt32(1) << UI_BTN_LEFT
    cursor = state.undo.cursor
    for attempt in range(2):
        for step in range(3):
            ui_begin_frame(state.ui_ctx, 320, 100, 1, glyphs, 128, None, 0, Float32(step))
            state.ui_ctx.input.mouse_x = 50 if step == 0 else 90
            state.ui_ctx.input.mouse_y = 12
            state.ui_ctx.input.mouse_pressed_mask = button if step == 0 else 0
            state.ui_ctx.input.mouse_down_mask = button if step < 2 else 0
            state.ui_ctx.input.mouse_released_mask = button if step == 2 else 0
            if step == 2 and attempt == 0:
                state.ui_ctx.input.keys_pressed_count = 1
                state.ui_ctx.input.keys_pressed[0] = UI_KEY_ESC
            var cosine = ecs_get_planar_leaf_ptr(state.ecs.raw(), eid, ids.light_cid, 9)
            var prior = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(cosine))[]
            var traversal = NumericTraversal()
            draw_numeric_field(state, frame, traversal, eid, Int(cid), 9, 2, UiRect(0, 0, 250, 24),
                String(""), 0, prior, 0.9, PropertyRange(0, 1, 0.005), True,
                _test_alloc_pages, _test_free_pages, cone=True)
            _ = ui_end_frame(state.ui_ctx)
        assert_equal(state.undo.cursor, cursor + Int32(attempt))
        assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
        if attempt == 0:
            assert_equal(lights[unsafe_offset=Int(n)].inner_cos, Float32(0.87654321))
        else:
            assert_true(lights[unsafe_offset=Int(n)].inner_cos < 0.8)
    assert_true(_send(state, frame, CMD_UNDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    assert_equal(lights[unsafe_offset=Int(n)].inner_cos, Float32(0.87654321))

    # A scene from another producer can set unrelated bits. Preserve those across edits.
    var addr = ecs_get_planar_leaf_ptr(state.ecs.raw(), eid, ids.light_cid, 11)
    assert_true(addr != 0)
    var extra = UInt32(1 << 24)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] |= extra
    assert_true(_agent(state, frame, '{"tool":"set_light","field":"shadows","value":0}'))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    light = lights[unsafe_offset=Int(n)]
    assert_equal(Pointer(to=light.flags_bits).unsafe_bitcast[UInt32]()[], LIGHT_FLAG_ENABLED | extra)
    assert_true(_send(state, frame, CMD_SET_LIGHT_FLAG, LIGHT_FLAG_CAST_SHADOWS, 1))
    assert_true(_send(state, frame, CMD_UNDO))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    light = lights[unsafe_offset=Int(n)]
    assert_equal(Pointer(to=light.flags_bits).unsafe_bitcast[UInt32]()[], LIGHT_FLAG_ENABLED | extra)
    assert_true(_send(state, frame, CMD_RESET_PROPERTIES, cid))
    assert_equal(rhi_sync_lights_and_env(state.ecs.raw(), ids, buf), n + 1)
    light = lights[unsafe_offset=Int(n)]
    assert_equal(Pointer(to=light.flags_bits).unsafe_bitcast[UInt32]()[], LIGHT_FLAG_ENABLED | LIGHT_FLAG_CAST_SHADOWS | extra)
    assert_equal(light.inner_cos, Float32(0.9))
    assert_equal(light.outer_cos, Float32(0.75))
    _test_free_pages(mem, UInt64(BUFFER_BYTES))
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
