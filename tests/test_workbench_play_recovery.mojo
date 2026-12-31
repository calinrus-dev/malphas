"""Exercise Play failure, retry and exact recovery through the command bus."""

from std.benchmark import keep
from std.math import exp
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FRAME_FLAG_PROJECT, FrameState, VkCaps, VK_CAP_REBAR
from audio import audio_render_block, audio_trigger_modal_impact, AUDIO_MAT_METAL
from ecs.archetype import entity_index
from ecs.slab import (
    slab_col_u32, COL_GPU_SLOT, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD,
)
from ecs.world import ecs_get_telemetry, ecs_set_local_pos, ecs_spawn_archetype
from math.vec import Vec3f
from physics import SHAPE_HULL, body_handle_index, physics_world_required_bytes
from renderer.planner import DirtyXformPacket
from scene.gpu_slots import _gpu_slots, scene_gpu_slot_count
from scene.scene_components import COLLIDER_HULL, Joint
from scene.scene_state import scene_root, scene_state_get, scene_state_set
from scene_fixtures import disk_io, use_project
from sim_runtime import (
    ProjectIo, SystemsTick, sim_body_of, sim_register_level_hull, sim_restart_authored, sim_set_joint, sim_set_level_collider,
)
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive
from vfs.scene_fmt import MsceneCamera
from workbench.ai_bridge import ai_execute_tool_json
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_NEW_SCENE, CMD_PLAY_STEP, CMD_PLAY_TOGGLE, CMD_PLAY_STOP, CMD_SAVE_SCENE, CMD_LOAD_SCENE,
    CMD_ERR_PIE_ACTIVE, CMD_UNDO, EditorCommand, editor_dispatch_command,
)
from workbench.hierarchy_move import tree_parent
from workbench.project_systems import play_frame, sync_project
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED, EditorWorldState


def play_command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16) -> Bool:
    return editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok


def check_play_motion() raises:
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    assert_true(play_command(state, frame, CMD_NEW_SCENE))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY | COMP_VELOCITY
    var root = scene_root(state.ecs)
    var box = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 0, 0.6, 0, 6)
    var ui = _test_alloc_pages(16384 * 64, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ui))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var packets = _test_alloc_pages(256, 64).value()
    var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(packets))
    frame.upload_ring_ptr = UInt64(Int(packets))
    frame.upload_ring_capacity = 2
    for hz in [60, 30]:
        frame.dt_seconds = 1.0 / Float32(hz)
        assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
        assert_equal(state.physics.u64_col(state.physics.off_entity)[unsafe_offset=1], box)
        # A later spawn shares the slab and gets its body on the next step.
        var free = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 0, 3, 0, 3)
        var elapsed = Float32(0)
        var last_x = Float32(0)
        for tick in range(7):
            if tick == 3:
                assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
            if tick == 5:
                state.pie_steps = 1
            var advance = tick < 3 or tick == 5
            if advance:
                elapsed += frame.dt_seconds if tick < 3 else Float32(1.0 / 60.0)
            _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
            frame.frame_index += 1
            var x = state.physics.f32_col(state.physics.off_px)[unsafe_offset=1]
            var pose = ecs_get_telemetry(state.ecs.raw(), box)
            if tick == 0:
                assert_almost_equal(x, 6 * elapsed, atol=5e-4)
            assert_equal(state.mode, EDITOR_MODE_PLAY if tick < 3 else EDITOR_MODE_PAUSED)
            assert_almost_equal(pose.world_x, x, atol=1e-4)
            assert_almost_equal(pose.world_y, state.physics.f32_col(state.physics.off_py)[unsafe_offset=1], atol=1e-4)
            assert_almost_equal(scene_state_get(state.ecs).sim_time, elapsed, atol=1e-6)
            assert_equal(state.physics.u64_col(state.physics.off_entity)[unsafe_offset=2], free)
            var free_x = state.physics.f32_col(state.physics.off_px)[unsafe_offset=2]
            assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), free).world_x, free_x, atol=1e-4)
            var damped_x = Float32(3.0) * (Float32(1.0) - exp(Float32(-0.05) * elapsed)) / Float32(0.05)
            assert_almost_equal(free_x, damped_x, atol=1e-4)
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


def _run_tool(mut s: EditorWorldState, mut f: FrameState, req: String) -> Int32:
    var out = List[UInt8](capacity=512)
    for _ in range(512):
        out.append(0)
    var rb = req.as_bytes()
    var rc = ai_execute_tool_json(
        s, f,
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(rb.unsafe_ptr())), len(rb),
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out.unsafe_ptr())), 511,
        _test_alloc_pages, _test_free_pages,
    )
    keep(req)
    keep(out)
    return rc


def check_issue_211_and_218() raises:
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var ui = _test_alloc_pages(16384 * 64, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ui))
    var ring = _test_alloc_pages(4096, 64).value()
    frame.upload_ring_ptr = UInt64(Int(ring))
    frame.upload_ring_capacity = 32
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)

    # Built-in scene Play tick with active GPU upload ring (exercises snapshot-cloned archetypes with slab_ptrs_ptr == 0)
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(play_command(state, frame, CMD_PLAY_STOP))

    # #211.1: play_step rejected in Edit, advances exactly 1/60s in Paused without resuming
    assert_equal(_run_tool(state, frame, String('{"tool":"play_step"}')), Int32(0))
    assert_true(not play_command(state, frame, CMD_PLAY_STEP))
    assert_true(play_command(state, frame, CMD_NEW_SCENE))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY | COMP_VELOCITY
    var root = scene_root(state.ecs)
    _ = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 0.0, 0.5, 0.0, 6.0)
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    assert_equal(_run_tool(state, frame, String('{"tool":"play_step"}')), Int32(1))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    assert_almost_equal(scene_state_get(state.ecs).sim_time, Float32(1.0 / 60.0), atol=1e-6)
    assert_true(play_command(state, frame, CMD_PLAY_STOP))

    # #211.2: group, ungroup, reparent, align, distribute via command bus & AI bridge
    var a = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 0.0, 1.0, 0.0)
    var b = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 2.0, 4.0, 0.0)
    var c = ecs_spawn_archetype(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 9.0, 7.0, 0.0)
    state.selected_entity_id = a
    state.tree_selection.clear()
    assert_true(state.tree_selection.reserve(3, _test_alloc_pages, _test_free_pages))
    var sel = state.tree_selection.ids()
    sel[unsafe_offset=0] = a; sel[unsafe_offset=1] = b; sel[unsafe_offset=2] = c
    state.tree_selection.count = 3
    state.tree_selection.primary = a
    state.tree_selection.primary_slot = 0
    state.tree_selection.anchor = a
    assert_equal(_run_tool(state, frame, String('{"tool":"distribute","axis":"x"}')), Int32(1))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), b).local_x, Float32(4.5), atol=1e-4)
    assert_equal(_run_tool(state, frame, String('{"tool":"align","axis":"y"}')), Int32(1))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), c).local_y, Float32(1.0), atol=1e-4)
    assert_equal(_run_tool(state, frame, String('{"tool":"align","axis":"w"}')), Int32(0))
    assert_equal(_run_tool(state, frame, String('{"tool":"group"}')), Int32(1))
    var grp = state.selected_entity_id
    assert_equal(tree_parent(state.ecs, a), grp)
    assert_equal(_run_tool(state, frame, String('{"tool":"ungroup"}')), Int32(1))
    assert_equal(tree_parent(state.ecs, a), root)
    var rep_req = String('{"tool":"reparent","entity_id":') + String(entity_index(b)) + String(',"parent_id":') + String(entity_index(a)) + String(',"keep_world":true}')
    assert_equal(_run_tool(state, frame, rep_req), Int32(1))
    assert_equal(tree_parent(state.ecs, b), a)
    assert_true(play_command(state, frame, CMD_UNDO))
    assert_equal(tree_parent(state.ecs, b), root)

    # #218: Stop clears pending Play modal audio and DSP tails before idle
    for hz in [60, 120]:
        frame.dt_seconds = Float32(1.0) / Float32(hz)
        assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
        _ = audio_trigger_modal_impact(state.audio, AUDIO_MAT_METAL, Vec3f(0.0, 0.5, 0.0), Float32(0.9))
        assert_true(state.audio.active_voice_count > 0)
        for _ in range(12):
            _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
            frame.frame_index += 1
        assert_true(play_command(state, frame, CMD_PLAY_STOP))
        assert_equal(state.physics.storage_ptr, 0)
        assert_equal(state.audio.active_voice_count, UInt32(0))
        for _ in range(4):
            _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
            frame.frame_index += 1
        assert_equal(frame.request_idle_wait, UInt32(1))
        var pcm = List[Float32](capacity=256)
        for _ in range(256): pcm.append(Float32(1.0))
        for _ in range(4):
            _ = audio_render_block(state.audio, Vec3f(0.0, 1.0, 3.0), 0.0, 0.0, Int(pcm.unsafe_ptr()), 128)
            for s in range(256):
                assert_almost_equal(pcm[s], Float32(0.0), atol=1e-7)
        keep(pcm)

    _test_free_pages(ring, 4096)
    _test_free_pages(ui, 16384 * 64)
    editor_world_destroy(state, _test_free_pages)


def _refuse(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    return -1


def check_refused_module() raises:
    """A module from other engine sources refuses every tick. The console says it once per build and per Play."""
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(state, "/game")
    var root = String("/game\0")
    var refuse: SystemsTick = _refuse
    var service = ProjectIo(
        disk_io(), UInt64(Int(root.as_bytes().unsafe_ptr())), Pointer(to=refuse).unsafe_bitcast[UInt64]()[],
        0, 0, StaticTuple[UInt8, 80](fill=0),
    )
    var frame = _make_empty_frame()
    frame.frame_index = 1
    frame.frame_flags = FRAME_FLAG_PROJECT
    frame.io_table_ptr = UInt64(Int(Pointer(to=service)))
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    for build in [1, 2, 2]:
        if Int(service.generation) == build:
            assert_true(play_command(state, frame, CMD_PLAY_STOP) and play_command(state, frame, CMD_PLAY_TOGGLE))
        service.generation = UInt32(build)
        sync_project(state, frame, _test_alloc_pages, _test_free_pages)
        var lines = state.log_total
        for _ in range(3):
            play_frame(state, frame)
        assert_equal(state.log_total, lines + 1)
    keep(root); keep(service)
    editor_world_destroy(state, _test_free_pages)


def _open_scene_with_joint(mut s: EditorWorldState, mut f: FrameState) raises -> UInt64:
    """Returns a box that a joint keeps 2 m below a fixed one."""
    f.dt_seconds = 1.0 / 60.0
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_true(play_command(s, f, CMD_NEW_SCENE))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var root = scene_root(s.ecs)
    var hook = ecs_spawn_archetype(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 0, 6, 0)
    var box = ecs_spawn_archetype(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask | COMP_VELOCITY, 0, root, 0, 4, 0)
    assert_true(sim_set_joint(s.ecs, box, Joint.distance(hook, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 2)))
    return box


def _check_hull_hangs(s: EditorWorldState, box: UInt64) raises:
    """The body has the hull of one bank, and the joint of the other holds it. Alone it falls 1.2 m in 30 ticks."""
    var body = body_handle_index(sim_body_of(s.physics, box))
    assert_equal(s.physics.u32_col(s.physics.off_shape)[unsafe_offset=body], SHAPE_HULL)
    assert_almost_equal(ecs_get_telemetry(s.ecs.raw(), box).world_y, Float32(4), atol=0.1)


def _play_with_hull(mut s: EditorWorldState, mut f: FrameState, box: UInt64) raises:
    """Plays 30 ticks. Project systems register their hulls during Play, so each run has a new bank."""
    assert_true(play_command(s, f, CMD_PLAY_TOGGLE))
    var cloud: Array[Vec3f, 4] = [Vec3f(0.5, 0.5, 0.5), Vec3f(-0.5, -0.5, 0.5), Vec3f(-0.5, 0.5, -0.5), Vec3f(0.5, -0.5, -0.5)]
    var hull = sim_register_level_hull(s.ecs, cloud.unsafe_ptr().as_imm(), 4)
    _ = cloud[0]
    assert_true(sim_set_level_collider(s.ecs, box, COLLIDER_HULL, hull))
    for _ in range(30):
        play_frame(s, f)
    _check_hull_hangs(s, box)


def check_play_frees_banks(track: Pointer[UInt64, MutUntrackedOrigin]) raises:
    """Stop frees the joints and hulls of a Play, and so does an editor that closes in the middle of one."""
    var state = EditorWorldState()
    var frame = _make_empty_frame()
    var box = _open_scene_with_joint(state, frame)
    var live = List[UInt64]()
    var bytes = List[UInt64]()
    for _ in range(5):
        _play_with_hull(state, frame, box)
        assert_true(play_command(state, frame, CMD_PLAY_STOP))
        live.append(track[] - track[unsafe_offset=1])
        bytes.append(track[unsafe_offset=2] - track[unsafe_offset=3])
    assert_equal(live[4], live[0])
    assert_equal(bytes[4], bytes[0])
    _play_with_hull(state, frame, box)
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])


def _alloc_but_bodies(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Without memory for the bodies of a small scene, which take less than the relations of its world."""
    if size == physics_world_required_bytes(256): return None
    return _test_alloc_pages(size, align)


def check_failed_restart(track: Pointer[UInt64, MutUntrackedOrigin]) raises:
    """A restart that fails returns False. The game keeps its world, bodies, hull, joint and voices, and goes on."""
    var state = EditorWorldState()
    var frame = _make_empty_frame()
    var box = _open_scene_with_joint(state, frame)
    var pages = _test_alloc_pages(65536, 64).value()
    var snapshot = pages.unsafe_bitcast[UInt8]()
    var size = UInt64(state.ecs.save_snapshot(Span(unsafe_ptr=snapshot, length=65536), exact_handles=True))
    assert_true(size > 0)
    _play_with_hull(state, frame, box)
    _ = audio_trigger_modal_impact(state.audio, AUDIO_MAT_METAL, Vec3f(0.0, 0.5, 0.0), Float32(0.9))
    var world = state.ecs.raw().entities_ptr
    var bodies = state.physics.storage_ptr
    var live = track[] - track[unsafe_offset=1]
    # A wrong first byte, half of the snapshot, no memory for the new bodies, and then nothing wrong.
    for attempt in range(4):
        var damage = UInt8(1) if attempt == 0 else UInt8(0)
        snapshot[] ^= damage
        var alloc_fn: AllocPagesFn = _test_alloc_pages
        if attempt == 2:
            assert_equal(UInt64(state.physics.storage_bytes), physics_world_required_bytes(256))
            alloc_fn = _alloc_but_bodies
        var restarted = sim_restart_authored(
            state.ecs, state.physics, state.audio, UInt64(Int(pages)), size // 2 if attempt == 1 else size,
            MsceneCamera.default(), alloc_fn, _test_free_pages,
        )
        snapshot[] ^= damage
        assert_equal(restarted, attempt == 3)
        if not restarted:
            assert_equal(state.ecs.raw().entities_ptr, world)
            assert_equal(state.physics.storage_ptr, bodies)
            assert_equal(track[] - track[unsafe_offset=1], live)
            assert_true(state.audio.active_voice_count > 0)
            play_frame(state, frame)
            _check_hull_hangs(state, box)
    assert_equal(state.audio.active_voice_count, UInt32(0))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), box).world_y, Float32(4), atol=1e-6)
    _test_free_pages(pages, 65536)
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])


def main() raises:
    var track = _trk_begin()
    check_play_motion()
    check_refused_module()
    check_issue_211_and_218()
    check_play_frees_banks(track)
    check_failed_restart(track)
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages, 8), Int32(0))
    var frame = _make_empty_frame()
    var selected = state.selected_entity_id
    var x = ecs_get_telemetry(state.ecs.raw(), selected).local_x
    var camera = scene_state_get(state.ecs).cam_dist
    var authored = state.ecs.raw().entities_ptr
    track[unsafe_offset=5] = 1
    assert_true(not play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    assert_equal(state.ecs.raw().entities_ptr, authored)
    track[unsafe_offset=5] = 0
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.mode, EDITOR_MODE_PLAY)
    assert_true(state.ecs.raw().entities_ptr != authored)
    var live_gpu_cnt = scene_gpu_slot_count(state.ecs)
    assert_equal(live_gpu_cnt, scene_gpu_slot_count(state.pie_authored))
    for i in range(Int(live_gpu_cnt)):
        var eid = _gpu_slots(state.ecs).value()[].owners()[i]
        assert_equal(eid, _gpu_slots(state.pie_authored).value()[].owners()[i])
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        assert_equal(slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec.row_in_slab)], UInt32(i))
    for op in [CMD_SAVE_SCENE, CMD_LOAD_SCENE]:
        var result = editor_dispatch_command(state, frame, EditorCommand.make(op), _test_alloc_pages, _test_free_pages)
        assert_equal(result.err_code, CMD_ERR_PIE_ACTIVE)
    ecs_set_local_pos(state.ecs.raw_mut(), selected, 117, 0, 0)
    var st_play = scene_state_get(state.ecs)
    st_play.cam_dist = 2
    scene_state_set(state.ecs, st_play)
    state.selected_entity_id = scene_root(state.ecs)
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    state.pie_authored.raw_mut().entities_ptr = 0
    assert_true(not play_command(state, frame, CMD_PLAY_STOP))
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    state.pie_authored.raw_mut().entities_ptr = authored
    # Stop must recover even when every subsequent allocation fails.
    track[unsafe_offset=5] = 1
    var count = track[]
    assert_true(play_command(state, frame, CMD_PLAY_STOP))
    assert_equal(track[], count)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    assert_equal(state.ecs.raw().entities_ptr, authored)
    assert_equal(state.selected_entity_id, selected)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), selected).local_x, x)
    assert_equal(scene_state_get(state.ecs).cam_dist, camera)
    assert_equal(state.physics.storage_ptr, 0)
    assert_true(not play_command(state, frame, CMD_PLAY_TOGGLE))
    assert_equal(state.ecs.raw().entities_ptr, authored)
    assert_true(not play_command(state, frame, CMD_PLAY_STOP))
    track[unsafe_offset=5] = 0
    assert_true(play_command(state, frame, CMD_PLAY_TOGGLE))
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    assert_equal(track[unsafe_offset=2], track[unsafe_offset=3])
    _trk_end(track)
