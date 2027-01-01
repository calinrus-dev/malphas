"""Animation commands last beyond their frame, and a paused Play frame neither advances the clip nor uploads a pose.
Timeline cues act when the clip crosses them in Play."""

from std.benchmark import keep
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import (
    FrameState, GpuTelemetry, HostIoTable, ParticleEmitFn, ParticleEmitter, VK_CAP_REBAR, VkCaps,
)
from anim_runtime.skin_runtime import _graph_at, skin_runtime_get_slot, skin_runtime_release
from animation.cues import CueKind
from ecs.planar_typed import ecs_get_typed, ecs_set_typed
from math.vec import Vec3f
from scene.scene_components import ANIM_COMP_FLAG_FSM, SceneAnimator, rhi_lookup_scene_comp_ids
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end,
)
from test_skin_runtime import (
    OFF_CALLS, OFF_MORPH_CALLS, OFF_MORPH_W, OFF_PACK_W, STATE_BYTES, _f32p, _make_frame, _make_mock_state, _test_free, _u32p,
)
from test_workbench_documents import agent_command, command
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_ANIM_CUE, CMD_ERR_INVALID_ENTITY, CMD_PLAY_STOP, CMD_PLAY_TOGGLE, CMD_REMOVE_COMPONENT, CMD_RESET_PROPERTIES,
    CMD_SET_FIELD_F32, CMD_SET_TRANSFORM, EditorCommand, editor_dispatch_command,
)
from workbench.state import EDITOR_MODE_PAUSED, EditorWorldState


def draw(mut s: EditorWorldState, mut f: FrameState) -> Float32:
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    f.dt_seconds = 1.0 / 30.0
    f.frame_index += 1
    f.time_seconds += f.dt_seconds
    _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    return skin_runtime_get_slot(s.skin, 0).time_s


def check_commands(mut s: EditorWorldState, mut f: FrameState) raises:
    """The entity drives the slot every frame, so a command that only changed the slot would be undone."""
    _ = draw(s, f)
    assert_true(agent_command(s, f, '{"tool":"set_animation","slot":0,"action":6,"value":1,"bone":1,"weight":0.5}'))
    var animator = SceneAnimator.default(0)
    assert_true(ecs_get_typed[SceneAnimator](
        s.ecs.raw(), s.selected_entity_id, rhi_lookup_scene_comp_ids(s.ecs).animator_cid, animator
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


def _keep_burst(ctx: OpaquePointer[MutUntrackedOrigin], burst: Pointer[ParticleEmitter, ImmAnyOrigin]) abi("C") -> Int32:
    ctx.unsafe_bitcast[List[ParticleEmitter]]()[].append(burst[])
    return 0


def check_cues(mut s: EditorWorldState, mut f: FrameState, place: Vec3f) raises:
    """One cue of each kind at 0.53 s. They act at `place`, once per crossing, and only in Play."""
    var bursts = List[ParticleEmitter]()
    var emit: ParticleEmitFn = _keep_burst
    # A `SwarmTable` without functions, whose last word leads to the `ParticleTable` behind it.
    var tables: Array[UInt64, 7] = [
        0, 0, 0, 32 << 32, UInt64(Int(Pointer(to=bursts))), Pointer(to=emit).unsafe_bitcast[UInt64]()[], 0,
    ]
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = UInt64(Int(tables.unsafe_ptr()))
    f.gpu_telemetry_ptr = UInt64(Int(Pointer(to=gpu)))
    for kind in [CueKind.audio, CueKind.vfx, CueKind.gameplay, CueKind.custom]:
        var cue = EditorCommand.make(CMD_ANIM_CUE)
        cue.f0 = 0.53
        cue.f1 = Float32(kind.to_u32())
        cue.f3 = 1.0 if kind == CueKind.gameplay else 0.0  # Trigger 1 leads to clip 1.
        assert_true(editor_dispatch_command(s, f, cue, _test_alloc_pages, _test_free_pages).ok)

    ref foley = s.audio.foley.value()[]
    for _ in range(30):  # One loop of the clip
        _ = draw(s, f)
    assert_equal((foley.bank.active_voices(), len(bursts), _graph_at(s.skin, 0)[].fsm.current_state), (0, 0, 0))

    # Nothing renders the sound here, so each voice that starts still plays at the end.
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    for _ in range(30):
        if foley.bank.active_voices() == 0:
            _ = draw(s, f)
    assert_equal((foley.bank.active_voices(), len(bursts)), (1, 1))
    for at in [foley.positions[0], Vec3f(bursts[0].pos_x, bursts[0].pos_y, bursts[0].pos_z)]:
        assert_equal((at.x, at.y, at.z), (place.x, place.y, place.z))
    assert_true(bursts[0].count > 0 and bursts[0].lifetime > 0.0)

    # The next step takes the trigger. Clip 1 starts over and gets to the same cues in 32 single steps.
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    for _ in range(40):
        assert_true(agent_command(s, f, '{"tool":"play_step"}'))
        _ = draw(s, f)
    assert_equal((foley.bank.active_voices(), len(bursts), _graph_at(s.skin, 0)[].fsm.current_state), (2, 2, 1))

    assert_true(command(s, f, CMD_PLAY_STOP))
    var clear = EditorCommand.make(CMD_ANIM_CUE)
    clear.arg1 = 2
    assert_true(editor_dispatch_command(s, f, clear, _test_alloc_pages, _test_free_pages).ok)
    f.gpu_telemetry_ptr = 0
    keep(gpu)
    keep(tables)


def check_paused_weights(mut s: EditorWorldState, mut f: FrameState, mock: Int) raises:
    """A field, Reset and Remove show without a tick, and then the weights are those of the pack again."""
    var shown = _f32p(mock, OFF_MORPH_W)
    var ticks = s.clock.ticks
    var wanted: List[Tuple[Float32, Float32]] = [(Float32(-0.5), Float32(0.5)), (Float32(0.0), Float32(0.0)), (Float32(0.25), Float32(0.0))]
    for step in range(3):
        var uploads = _u32p(mock, OFF_MORPH_CALLS)[]
        var cmd = EditorCommand.make([CMD_SET_FIELD_F32, CMD_RESET_PROPERTIES, CMD_REMOVE_COMPONENT][step])
        cmd.entity_id = s.selected_entity_id
        cmd.arg0 = UInt32(rhi_lookup_scene_comp_ids(s.ecs).morphs_cid)
        cmd.f0 = -0.5
        assert_true(editor_dispatch_command(s, f, cmd, _test_alloc_pages, _test_free_pages).ok)
        _ = draw(s, f)
        assert_equal((shown[], shown[unsafe_offset=1]), wanted[step])
        assert_equal((s.clock.ticks, _u32p(mock, OFF_MORPH_CALLS)[]), (ticks, uploads + 1))


def check_paused_removal(mut s: EditorWorldState, mut f: FrameState, mock: Int) raises:
    """Without Animation, the weights that went with it leave the screen without a tick."""
    var shown = _f32p(mock, OFF_MORPH_W)
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    assert_true(agent_command(s, f, '{"tool":"set_animation","slot":0,"action":3,"value":1,"weight":0.5}'))
    _ = draw(s, f)
    assert_equal((shown[], shown[unsafe_offset=1]), (Float32(0.25), Float32(0.5)))
    var ticks = s.clock.ticks
    var cmd = EditorCommand.make(CMD_REMOVE_COMPONENT)
    cmd.entity_id = s.selected_entity_id
    cmd.arg0 = UInt32(rhi_lookup_scene_comp_ids(s.ecs).animator_cid)
    assert_true(editor_dispatch_command(s, f, cmd, _test_alloc_pages, _test_free_pages).ok)
    _ = draw(s, f)
    assert_equal((shown[], shown[unsafe_offset=1], s.clock.ticks), (Float32(0.25), Float32(0.0), ticks))


def main() raises:
    var track = _trk_begin()
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var mock = _make_mock_state()
    _f32p(mock, OFF_PACK_W)[] = 0.25
    var tbl = 0
    var addr = 0
    _ = _make_frame(mock, tbl, addr)
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, UInt64(tbl), 0)
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(mem))
    assert_true(agent_command(s, f, '{"tool":"new_scene"}'))
    # No object drives the skin yet.
    var refused = editor_dispatch_command(s, f, EditorCommand.make(CMD_ANIM_CUE), _test_alloc_pages, _test_free_pages)
    assert_equal(refused.err_code, CMD_ERR_INVALID_ENTITY)
    assert_true(agent_command(s, f, '{"tool":"add_animation"}'))
    check_commands(s, f)
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    # Steps during a running Play also advance 1/60 s per frame. The next frame runs the two ticks of its time again.
    assert_true(agent_command(s, f, '{"tool":"play_step","ticks":2}'))
    var stepped = draw(s, f)
    assert_true(stepped > 0)
    assert_almost_equal(draw(s, f), stepped + Float32(1.0 / 60.0), atol=1e-5)
    var time = draw(s, f)
    assert_almost_equal(time, stepped + Float32(1.0 / 60.0) + Float32(1.0 / 30.0), atol=1e-5)
    var calls = _u32p(mock, OFF_CALLS)[]
    assert_true(calls > 0)
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    assert_equal(draw(s, f), time)
    # A weight shows without a tick.
    var ticks = s.clock.ticks
    var uploads = _u32p(mock, OFF_MORPH_CALLS)[]
    assert_true(agent_command(s, f, '{"tool":"set_animation","slot":0,"action":3,"value":1,"weight":0.5}'))
    assert_equal(draw(s, f), time)
    assert_equal((s.clock.ticks, _u32p(mock, OFF_MORPH_CALLS)[]), (ticks, uploads + 1))
    # The first edit keeps the other weight of the pack.
    assert_equal((_f32p(mock, OFF_MORPH_W)[], _f32p(mock, OFF_MORPH_W)[unsafe_offset=1]), (Float32(0.25), Float32(0.5)))
    check_paused_weights(s, f, mock)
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
    check_paused_removal(s, f, mock)
    assert_true(command(s, f, CMD_PLAY_STOP))

    var animator = SceneAnimator.default(0)
    animator.flags = ANIM_COMP_FLAG_FSM
    var animator_cid = rhi_lookup_scene_comp_ids(s.ecs).animator_cid
    assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, s.selected_entity_id, animator_cid, animator))
    assert_true(command(s, f, CMD_SET_TRANSFORM, x=3.0))
    check_cues(s, f, Vec3f(3.0, 0.0, 0.0))
    skin_runtime_release(s.skin, f, _test_free_pages)
    editor_world_destroy(s, _test_free_pages)
    keep(io)
    _test_free_pages(mem, 16384 * 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
