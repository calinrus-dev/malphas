"""Check Play's modal sources against solved contacts."""

from std.testing import assert_equal, assert_true, assert_almost_equal
from audio import AUDIO_MAT_METAL, AUDIO_MAT_STONE, MalphasAudioWorld, audio_world_destroy, audio_world_init
from audio.modal_voices import MODAL_MAX_VOICES, MODAL_VOICES_PER_MATERIAL
from ecs import World
from ecs.archetype import INVALID_ENTITY
from ecs.planar_typed import ecs_set_typed
from ecs.slab import COMP_RENDER, COMP_WORLD, COMP_TRANSFORM, COMP_HIERARCHY, COMP_VELOCITY
from ecs.world import EcsWorld, ecs_spawn_archetype, ecs_world_init
from physics import PhysicsWorld, physics_world_destroy
from scene.scene_components import COLLIDER_BOX, Collider, rhi_register_scene_components
from scene.scene_state import scene_root
from sim_runtime import sim_build_physics, sim_step_physics_with_audio
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_workbench_play_recovery import play_command
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import CMD_NEW_SCENE, CMD_PLAY_TOGGLE
from workbench.project_systems import play_frame
from workbench.state import EditorWorldState


def _strike_velocity(mass: Float32) raises -> Float32:
    """Strikes the stone with a box of `mass` that falls 5 cm onto the ground."""
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _test_alloc_pages, 64, _test_free_pages), Int32(0))
    var world = World.from_raw(raw^)
    var ids = rhi_register_scene_components(world, _test_alloc_pages, _test_free_pages)
    var mask = COMP_RENDER | COMP_TRANSFORM | COMP_WORLD | COMP_VELOCITY
    var box = ecs_spawn_archetype(world.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, INVALID_ENTITY, 0, 0.55, 0, material_id=4)
    var collider = Collider(COLLIDER_BOX, 1, 1, 1, 0.6, 0.0, mass)
    assert_true(ecs_set_typed(world.raw_mut(), _test_alloc_pages, _test_free_pages, box, ids.collider_cid, collider))
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, world, _test_alloc_pages, _test_free_pages))
    var audio = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(audio, _test_alloc_pages, _test_free_pages), Int32(0))
    var scratch = _test_alloc_pages(64, 64).value()
    var strikes = UInt32(0)
    while strikes == 0:
        strikes = sim_step_physics_with_audio(world, physics, audio, UInt64(Int(scratch)), 64, 1.0 / 60.0)
    var velocity = audio.modal.value()[].synths[Int(AUDIO_MAT_STONE) * MODAL_VOICES_PER_MATERIAL].exc_vel
    _test_free_pages(scratch, 64)
    audio_world_destroy(audio, _test_free_pages)
    physics_world_destroy(physics, _test_free_pages)
    world^.destroy()
    return velocity


def main() raises:
    var track = _trk_begin()
    # Both fall at 1 m/s and lose the same speed in the step that they land, with 20 times the impulse for the heavy one.
    var light = _strike_velocity(1.0)
    assert_true(0.3 < light and light < 1.1)
    assert_almost_equal(_strike_velocity(20.0), light, atol=1e-3)
    for scene in range(3):
        var state = EditorWorldState()
        assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
        var frame = _make_empty_frame()
        frame.dt_seconds = 1.0 / 60.0
        assert_true(play_command(state, frame, CMD_NEW_SCENE))
        var mask = COMP_RENDER | COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_VELOCITY
        var root = scene_root(state.ecs)
        var box: UInt64 = 0
        var raised = scene == 2
        for i in range(2):
            if raised and i == 1:
                _ = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask & ~COMP_VELOCITY,
                                        0, root, 20, 2.5, 0, material_id=4)
            elif scene == i:
                _ = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 0, 0.6, 0, 6)
            else:
                box = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root,
                                          20, Float32(4) if raised else Float32(0.5), 0, material_id=2)
        assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
        var voice = Int(AUDIO_MAT_STONE if raised else AUDIO_MAT_METAL) * MODAL_VOICES_PER_MATERIAL
        var landed = False
        for tick in range(60 if raised else 1):
            play_frame(state, frame)
            ref voices = state.audio.modal.value()[]
            var hit = state.physics.stats.contact_count > 0
            if hit and not landed:
                assert_equal(state.physics.stats.contact_count, UInt32(4))
                var c = state.physics.contacts_ptr()[]
                assert_equal(state.physics.u64_col(state.physics.off_entity)[unsafe_offset=Int(c.body_a)], box)
                assert_true(voices.frames_left[voice] > 0)
                assert_almost_equal(voices.positions[voice].x, Float32(20), atol=0.01)
                assert_almost_equal(voices.positions[voice].y, Float32(3 if raised else 0), atol=0.02)
                assert_equal(voices.positions[voice].z, Float32(0))
            for other in range(MODAL_MAX_VOICES):
                if not hit or tick >= 30 or other != voice:
                    assert_equal(voices.frames_left[other], Int32(0))
            voices.silence()
            landed |= hit
        assert_true(landed)
        editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
