"""Animation commands last beyond their frame, and a paused Play frame neither advances the clip nor uploads a pose."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import FrameState, HostIoTable, VK_CAP_REBAR, VkCaps
from anim_runtime.skin_runtime import skin_runtime_get_slot, skin_runtime_release
from ecs.planar_typed import ecs_get_typed
from scene.scene_components import SceneAnimator, rhi_lookup_scene_comp_ids
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end,
)
from test_skin_runtime import OFF_CALLS, STATE_BYTES, _make_frame, _make_mock_state, _test_free, _u32p
from test_workbench_documents import agent_command, command
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import CMD_PLAY_STOP, CMD_PLAY_TOGGLE
from workbench.state import EDITOR_MODE_PAUSED, EditorWorldState


def draw(mut s: EditorWorldState, mut f: FrameState) -> Float32:
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    f.dt_seconds = 0.04
    f.frame_index += 1
    f.time_seconds += 0.04
    _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    return skin_runtime_get_slot(s.skin, 0).time_s


def check_commands(mut s: EditorWorldState, mut f: FrameState) raises:
    """The entity drives the slot every frame, so a command that only changed the slot would be undone."""
    _ = draw(s, f)
    assert_true(agent_command(s, f, '{"tool":"set_animation","slot":0,"action":6,"value":1,"bone":1,"weight":0.5}'))
    var animator = SceneAnimator.default(0)
    assert_true(ecs_get_typed[SceneAnimator](
        s.ecs, s.selected_entity_id, rhi_lookup_scene_comp_ids(s.ecs).animator_cid, animator
    ))
    assert_equal(animator.ik_bone, UInt32(1))
    assert_equal(animator.ik_weight, Float32(0.5))
    for speed in [Float32(2), Float32(1)]:
        assert_true(agent_command(
            s, f, '{"tool":"set_animation","slot":0,"action":2,"value":2}' if speed == 2 else '{"tool":"undo"}'
        ))
        _ = draw(s, f)
        assert_equal(skin_runtime_get_slot(s.skin, 0).speed, speed)
    s.ai.writes_locked = 1
    assert_true(not agent_command(s, f, '{"tool":"set_animation","slot":0,"action":0,"value":0}'))
    s.ai.writes_locked = 0


def main() raises:
    var track = _trk_begin()
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var mock = _make_mock_state()
    var tbl = 0
    var addr = 0
    _ = _make_frame(mock, tbl, addr)
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, UInt64(tbl))
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(mem))
    assert_true(agent_command(s, f, '{"tool":"new_scene"}'))
    assert_true(agent_command(s, f, '{"tool":"add_animation"}'))
    check_commands(s, f)
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    assert_true(not agent_command(s, f, '{"tool":"play_step"}'))
    var time = draw(s, f)
    assert_true(time > 0)
    var calls = _u32p(mock, OFF_CALLS)[]
    assert_true(calls > 0)
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    assert_equal(draw(s, f), time)
    assert_equal(_u32p(mock, OFF_CALLS)[], calls)
    s.ai.writes_locked = 1
    assert_true(not agent_command(s, f, '{"tool":"play_step"}'))
    s.ai.writes_locked = 0
    assert_true(agent_command(s, f, '{"tool":"play_step"}'))
    var next_time = draw(s, f)
    assert_almost_equal(next_time, time + Float32(1.0 / 60.0), atol=1e-5)
    assert_equal(s.mode, EDITOR_MODE_PAUSED)
    assert_equal(draw(s, f), next_time)
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    assert_true(draw(s, f) > next_time)
    assert_true(command(s, f, CMD_PLAY_STOP))
    skin_runtime_release(s.skin, f, _test_free_pages)
    editor_world_destroy(s, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
