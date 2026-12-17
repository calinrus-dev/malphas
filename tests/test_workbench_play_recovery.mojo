"""Exercise Play failure, retry and exact recovery through the command bus."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import FrameState, VkCaps, VK_CAP_REBAR
from ecs.archetype import entity_index
from ecs.slab import (
    slab_col_u32, COL_GPU_SLOT, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD,
)
from ecs.world import ecs_get_telemetry, ecs_set_local_pos, ecs_spawn_archetype
from renderer.planner import DirtyXformPacket
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_NEW_SCENE, CMD_PLAY_TOGGLE, CMD_PLAY_STOP, CMD_SAVE_SCENE, CMD_LOAD_SCENE, CMD_ERR_PIE_ACTIVE,
    EditorCommand, editor_dispatch_command,
)
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED, EditorWorldState


def play_command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16) -> Bool:
    return editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok


def check_play_motion() raises:
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    assert_true(play_command(state, frame, CMD_NEW_SCENE))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY | COMP_VELOCITY
    var root = state.ecs.root_entity_id
    var box = ecs_spawn_archetype(state.ecs, _test_alloc_pages, _test_free_pages, mask, 0, root, 0, 0.6, 0, 6)
    var ui = _test_alloc_pages(16384 * 64, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ui))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var packets = _test_alloc_pages(256, 64).value()
    var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(packets))
    frame.upload_ring_ptr = UInt64(Int(packets))
    frame.upload_ring_capacity = 2
    for hz in [60, 120]:
        frame.dt_seconds = 1.0 / Float32(hz)
        assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
        assert_equal(state.physics.u64_col(state.physics.off_entity)[unsafe_offset=1], box)
        # A later spawn shares the slab but has no physics body.
        var free = ecs_spawn_archetype(state.ecs, _test_alloc_pages, _test_free_pages, mask, 0, root, 0, 3, 0, 3)
        var elapsed = Float32(0)
        var last_x = Float32(0)
        for tick in range(7):
            if tick == 3:
                assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
            if tick == 5:
                state.pie_step_once = True
            var advance = tick < 3 or tick == 5
            if advance:
                elapsed += frame.dt_seconds if tick < 3 else Float32(1.0 / 60.0)
            _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
            frame.frame_index += 1
            var x = state.physics.f32_col(state.physics.off_px)[unsafe_offset=1]
            var pose = ecs_get_telemetry(state.ecs, box)
            if tick == 0:
                assert_almost_equal(x, Float32(0.09991667 if hz == 60 else 0.04997917), atol=1e-4)
            assert_equal(state.mode, EDITOR_MODE_PLAY if tick < 3 else EDITOR_MODE_PAUSED)
            assert_almost_equal(pose.world_x, x, atol=1e-4)
            assert_almost_equal(pose.world_y, state.physics.f32_col(state.physics.off_py)[unsafe_offset=1], atol=1e-4)
            assert_almost_equal(state.ecs.sim_time, elapsed, atol=1e-6)
            assert_almost_equal(ecs_get_telemetry(state.ecs, free).world_x, 3 * elapsed, atol=1e-4)
            if advance:
                assert_true(x > last_x)
                assert_equal(frame.dirty_packet_count, UInt32(2))
                assert_equal(ring[].entity_id, entity_index(box))
                assert_almost_equal(ring[].c3x, x, atol=1e-4)
            else:
                assert_equal(x, last_x)
            last_x = x
        assert_true(play_command(state, frame, CMD_PLAY_STOP))
    _test_free_pages(packets, 256)
    _test_free_pages(ui, 16384 * 64)
    editor_world_destroy(state, _test_free_pages)


def main() raises:
    var track = _trk_begin()
    check_play_motion()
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
