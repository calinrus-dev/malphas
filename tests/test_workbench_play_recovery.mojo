"""Exercise Play failure, retry and exact recovery through the command bus."""

from std.testing import assert_equal, assert_true
from abi.host import FrameState
from ecs.archetype import entity_index
from ecs.slab import slab_col_u32, COL_GPU_SLOT
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_PLAY_TOGGLE, CMD_PLAY_STOP, CMD_SAVE_SCENE, CMD_LOAD_SCENE, CMD_ERR_PIE_ACTIVE,
    EditorCommand, editor_dispatch_command,
)
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED, EditorWorldState


def play_command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16) -> Bool:
    return editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages, 8), Int32(0))
    var frame = _make_empty_frame()
    var selected = state.selected_entity_id
    var x = ecs_get_telemetry(state.ecs, selected).local_x
    var camera = state.ecs.cam_dist
    var authored = state.ecs.entities_ptr
    track[unsafe_offset=5] = 1
    assert_true(not play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    assert_equal(state.ecs.entities_ptr, authored)
    track[unsafe_offset=5] = 0
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.mode, EDITOR_MODE_PLAY)
    assert_true(state.ecs.entities_ptr != authored)
    assert_equal(state.ecs.active_gpu_count, state.pie_authored.active_gpu_count)
    for i in range(Int(state.ecs.active_gpu_count)):
        assert_equal(state.ecs.gpu_slot_owners()[unsafe_offset=i], state.pie_authored.gpu_slot_owners()[unsafe_offset=i])
        var eid = state.ecs.gpu_slot_owners()[unsafe_offset=i]
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        assert_equal(slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec.row_in_slab)], UInt32(i))
    for op in [CMD_SAVE_SCENE, CMD_LOAD_SCENE]:
        var result = editor_dispatch_command(state, frame, EditorCommand.make(op), _test_alloc_pages, _test_free_pages)
        assert_equal(result.err_code, CMD_ERR_PIE_ACTIVE)
    ecs_set_local_pos(state.ecs, selected, 117, 0, 0)
    state.ecs.cam_dist = 2
    state.selected_entity_id = state.ecs.root_entity_id
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    state.pie_authored.entities_ptr = 0
    assert_true(not play_command(state, frame, CMD_PLAY_STOP))
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    state.pie_authored.entities_ptr = authored
    # Stop must recover even when every subsequent allocation fails.
    track[unsafe_offset=5] = 1
    var count = track[]
    assert_true(play_command(state, frame, CMD_PLAY_STOP))
    assert_equal(track[], count)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    assert_equal(state.ecs.entities_ptr, authored)
    assert_equal(state.selected_entity_id, selected)
    assert_equal(ecs_get_telemetry(state.ecs, selected).local_x, x)
    assert_equal(state.ecs.cam_dist, camera)
    assert_equal(state.physics.storage_ptr, 0)
    assert_true(not play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.ecs.entities_ptr, authored)
    assert_true(not play_command(state, frame, CMD_PLAY_STOP))
    track[unsafe_offset=5] = 0
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    assert_equal(track[unsafe_offset=2], track[unsafe_offset=3])
    _trk_end(track)
