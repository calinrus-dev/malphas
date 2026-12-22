"""Check Play's modal sources against solved contacts."""

from std.testing import assert_equal, assert_true, assert_almost_equal
from audio import AUDIO_MAT_METAL, AUDIO_MAT_STONE
from ecs.slab import COMP_RENDER, COMP_WORLD, COMP_TRANSFORM, COMP_HIERARCHY, COMP_VELOCITY
from ecs.world import ecs_spawn_archetype
from scene.scene_state import scene_root
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_workbench_play_recovery import play_command
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import CMD_NEW_SCENE, CMD_PLAY_TOGGLE
from workbench.play_session import pie_step_physics
from workbench.state import EditorWorldState


def main() raises:
    var track = _trk_begin()
    for scene in range(3):
        var state = EditorWorldState()
        assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
        var frame = _make_empty_frame()
        assert_true(play_command(state, frame, CMD_NEW_SCENE))
        var mask = COMP_RENDER | COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_VELOCITY
        var root = scene_root(state.ecs)
        var box: UInt64 = 0
        var raised = scene == 2
        for i in range(2):
            if raised and i == 1:
                _ = ecs_spawn_archetype(state.ecs, _test_alloc_pages, _test_free_pages, mask & ~COMP_VELOCITY,
                                        0, root, 20, 2.5, 0, material_id=4)
            elif scene == i:
                _ = ecs_spawn_archetype(state.ecs, _test_alloc_pages, _test_free_pages, mask, 0, root, 0, 0.6, 0, 6)
            else:
                box = ecs_spawn_archetype(state.ecs, _test_alloc_pages, _test_free_pages, mask, 0, root,
                                          20, Float32(4) if raised else Float32(0.5), 0, material_id=2)
        assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
        var mat = Int(AUDIO_MAT_STONE if raised else AUDIO_MAT_METAL)
        var landed = False
        for tick in range(60 if raised else 1):
            pie_step_physics(state, 1.0 / 60.0)
            var hit = state.physics.stats.contact_count > 0
            if hit and not landed:
                assert_equal(state.physics.stats.contact_count, UInt32(1 if raised else 4))
                var c = state.physics.contacts_ptr()[]
                assert_equal(state.physics.u64_col(state.physics.off_entity)[unsafe_offset=Int(c.body_a)], box)
                assert_true(state.audio.modal_rem_frames[mat] > 0)
                assert_almost_equal(state.audio.modal_pos_x[mat], Float32(20), atol=0.01)
                assert_almost_equal(state.audio.modal_pos_y[mat], Float32(3 if raised else 0), atol=0.02)
                assert_equal(state.audio.modal_pos_z[mat], Float32(0))
            for m in range(4):
                if not hit or tick >= 30 or m != mat:
                    assert_equal(state.audio.modal_rem_frames[m], Int32(0))
                state.audio.modal_rem_frames[m] = 0
            landed |= hit
        assert_true(landed)
        editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
