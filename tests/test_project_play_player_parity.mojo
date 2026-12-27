"""Issue #213: Exact fixed-step parity between Workbench Play and standalone Player."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import argv
from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_FOCUS_LOST, EVENT_GAMEPAD_AXIS, EVENT_GAMEPAD_BTN, EVENT_KEY, EVENT_KEY_UP, EVENT_POINTER_BTN, EVENT_POINTER_DELTA,
    FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_PROJECT, FRAME_FLAG_TOGGLE_FULLSCREEN, KEY_DELETE, KEY_ESC, KEY_F11,
    MALPHAS_ABI_VERSION, MOUSE_LEFT, VK_CAP_REBAR, FrameState, HostIoTable, HostTable, InputEvent, VkCaps,
)
from audio import (
    AUDIO_MAT_GLASS, AUDIO_MAT_METAL, AUDIO_MAT_STONE, MalphasAudioWorld, audio_render_block,
)
from audio.modal_voices import MODAL_VOICES_PER_MATERIAL
from ecs import World
from ecs.archetype import OBS_ON_SET, entity_index
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_bind_role, ecs_resolve_role, ecs_set_authored_mesh
from scene.scene_state import scene_root, scene_sim_running
from ecs.slab import (
    COL_VEL_Z, COL_YAW, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD,
    slab_col_f32,
)
from ecs.world import ecs_get_telemetry, ecs_get_typed, ecs_register_world_hook, ecs_set_typed, ecs_spawn_archetype
from ecs.world_core import ecs_register_observer_comp_id
from input import (
    INPUT_KEY_SPACE, INPUT_PAD_AXIS_LX, INPUT_PAD_AXIS_LY, INPUT_PAD_BTN_A, INPUT_PAD_BTN_LEFT, INPUT_PAD_BTN_UP,
    InputActionMap,
)
from math.vec import Vec3f
from player.entry_player import PlayerWorldState, malphas_init, malphas_shutdown, malphas_tick
from renderer.planner import CameraDataGPU
from scene.scene_components import (
    PRIM_CAMERA, PRIM_CUBE, PRIM_SPHERE, Joint, SceneAnimator, SceneCamera, ecs_spawn_primitive, rhi_register_scene_components,
)
from sim_runtime import GAMEPLAY_ACTION_JUMP, ProjectIo, SystemsTick, sim_register_level_hull, sim_set_joint
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_addr, _trk_begin, _trk_end
from ui.ui import UIPrimitive, rgba8
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_NEW_SCENE, CMD_PLAY_STOP, CMD_PLAY_TOGGLE,
    EditorCommand, editor_dispatch_command,
)
from workbench.play_session import scene_save_mscene_path
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EditorWorldState


def _posix_read_file(
    path: Pointer[UInt8, ImmAnyOrigin],
    out_buf: OpaquePointer[MutUntrackedOrigin],
    cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var mode = String("rb\0")
    var fp = external_call["fopen", Int](path, mode.as_bytes().unsafe_ptr())
    keep(mode)
    if fp == 0:
        out_size[] = 0
        return -1
    _ = external_call["fseek", Int32](fp, Int64(0), Int32(2))
    var sz = external_call["ftell", Int64](fp)
    _ = external_call["fseek", Int32](fp, Int64(0), Int32(0))
    if sz < 0 or UInt64(sz) > cap:
        _ = external_call["fclose", Int32](fp)
        out_size[] = 0
        return -2
    var rd = external_call["fread", UInt64](out_buf, UInt64(1), UInt64(sz), fp)
    _ = external_call["fclose", Int32](fp)
    out_size[] = rd
    return 0 if rd == UInt64(sz) else -3


def _posix_write_file(
    path: Pointer[UInt8, ImmAnyOrigin],
    buf: OpaquePointer[ImmAnyOrigin],
    size: UInt64,
    flags: UInt32,
) abi("C") -> Int32:
    var mode = String("wb\0")
    var fp = external_call["fopen", Int](path, mode.as_bytes().unsafe_ptr())
    keep(mode)
    if fp == 0:
        return -1
    var wr = external_call["fwrite", UInt64](buf, UInt64(1), size, fp)
    _ = external_call["fclose", Int32](fp)
    return 0 if wr == size else -2


comptime JobItemFn = def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None


def _dummy_dispatch(fn_ptr: UInt64, ctx: UInt64, count: UInt32, grain: UInt32) abi("C"):
    if fn_ptr != 0 and count > 0:
        var addr = fn_ptr
        var job = Pointer(to=addr).unsafe_bitcast[JobItemFn]()[]
        job(ctx, 0, count, 0)


def _dummy_reg_schema(ptr: OpaquePointer[ImmAnyOrigin], count: UInt32) abi("C") -> Int32:
    return Int32(count)


def _logged() -> Pointer[UInt64, MutUntrackedOrigin]:
    """Number of lines in the log. It sits where the tracker keeps a mock file, which this test does not use."""
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 64)


def _count_log(level: UInt32, msg: Pointer[UInt8, ImmAnyOrigin], length: UInt32) abi("C"):
    _logged()[] += 1


def _refuse(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    return -1


def _close_systems(mut world: World, mut service: ProjectIo) raises:
    """Publishes another build, as the host does once it has closed a library with an observer and a hook in the world."""
    var gone = UInt64(0x10)  # Holds no code, so a call faults.
    assert_true(ecs_register_observer_comp_id(world.raw_mut(), 0, OBS_ON_SET, gone) >= 0)
    assert_true(ecs_register_world_hook(world.raw_mut(), gone, gone, gone, gone) >= 0)
    service.generation += 1


def _assert_hud(
    prims: Pointer[UIPrimitive, MutUntrackedOrigin], count: UInt32, x: UInt32, y: UInt32, width: UInt32
) raises:
    """The two quads that scripts/test_project_player_parity.py adds to the project, from (x, y) and cut at `width`."""
    var hud = _hud(prims, count)
    assert_equal(len(hud), 2)
    var left = Float32(x)
    assert_equal((hud[0].x0 - left, hud[0].y0 - Float32(y), hud[0].x1 - left), (Float32(8.0), Float32(4.0), Float32(28.0)))
    assert_equal(hud[1].x1 - left, Float32(width) + 44.0)
    assert_equal(hud[1].clip_x1 - left, Float32(width))


def _hud(prims: Pointer[UIPrimitive, MutUntrackedOrigin], count: UInt32) -> List[UIPrimitive]:
    var found = List[UIPrimitive]()
    for i in range(Int(count)):
        if prims[unsafe_offset=i].bg_rgba8 == rgba8(10, 20, 30):
            found.append(prims[unsafe_offset=i])
    return found^


@fieldwise_init
struct Press(Copyable, Movable):
    """An input, and what the project reads while it is down."""

    var event: InputEvent
    var jump: Bool
    var x: Float32
    var y: Float32

    def edge(self, down: Bool) -> InputEvent:
        """The press, or its release."""
        if down:
            return self.event
        return InputEvent(EVENT_KEY_UP if self.event.kind == EVENT_KEY else self.event.kind, self.event.code, 0.0, 0.0)

    def check(self, keys: InputActionMap, down: Bool) raises:
        assert_equal(keys.action_just_pressed(GAMEPLAY_ACTION_JUMP), self.jump and down)
        assert_equal(keys.axis(0), self.x if down else Float32(0.0))
        assert_equal(keys.axis(1), self.y if down else Float32(0.0))


def _presses() -> List[Press]:
    """The input map of a project, then keys that the hosts use themselves when no project plays."""
    return [
        Press(InputEvent(EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0), True, 0.0, 0.0),
        Press(InputEvent(EVENT_KEY, UInt32(ord("J")), 0.0, 0.0), True, 0.0, 0.0),
        Press(InputEvent(EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1.0, 0.0), True, 0.0, 0.0),
        Press(InputEvent(EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_LEFT, 1.0, 0.0), False, -1.0, 0.0),
        Press(InputEvent(EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_UP, 1.0, 0.0), False, 0.0, 1.0),
        Press(InputEvent(EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LX, 0.5, 0.0), False, 0.5, 0.0),
        Press(InputEvent(EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LY, 0.5, 0.0), False, 0.0, -0.5),
        Press(InputEvent(EVENT_KEY, UInt32(ord("G")), 0.0, 0.0), False, 0.0, 0.0),
        Press(InputEvent(EVENT_KEY, UInt32(ord("L")), 0.0, 0.0), False, 0.0, 0.0),
        Press(InputEvent(EVENT_KEY, UInt32(ord("N")), 0.0, 0.0), False, 0.0, 0.0),
        Press(InputEvent(EVENT_KEY, KEY_DELETE, 0.0, 0.0), False, 0.0, 0.0),
    ]


def _assert_wide_view(frame: FrameState) raises:
    """The frame looks through the camera of the scene: 90 degrees from (1, 2, 8)."""
    var view = Pointer[CameraDataGPU, MutUntrackedOrigin](unsafe_from_address=Int(frame.camera_gpu_ptr))[]
    assert_equal((view.cam_local_x, view.cam_local_y, view.cam_local_z), (Float32(1), Float32(2), Float32(8)))
    assert_almost_equal(view.m5, Float32(-1), atol=1e-5)


def _yaw(world: World, eid: UInt64) -> Float32:
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    return slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)]


def _speed_z(world: World, eid: UInt64) -> Float32:
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    return slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=Int(rec.row_in_slab)]


def _tail_frames(audio: MalphasAudioWorld, material: Int32) -> Int:
    """What the voices of `material` still have to play."""
    var frames = 0
    for i in range(MODAL_VOICES_PER_MATERIAL):
        frames += Int(audio.modal.value()[].frames_left[Int(material) * MODAL_VOICES_PER_MATERIAL + i])
    return frames


def _assert_zero_pcm(mut world_audio: MalphasAudioWorld) raises:
    assert_equal(world_audio.active_voice_count, UInt32(0))
    var pcm = List[Float32](capacity=256)
    for _ in range(256):
        pcm.append(Float32(1.0))
    for _ in range(4):
        _ = audio_render_block(world_audio, Vec3f(0.0, 1.0, 3.0), 0.0, 0.0, Int(pcm.unsafe_ptr()), 128)
        for s in range(256):
            assert_almost_equal(pcm[s], Float32(0.0), atol=1e-7)
    keep(pcm)


def main() raises:
    var tracker = _trk_begin()
    _logged()[] = 0
    var proj_dir = String(argv()[1])
    var proj_cstr = proj_dir + String("\0")
    var scene_cstr = proj_dir + String("/main.mscene\0")
    var sys_path = String(argv()[2]) + String("\0")
    var sym_name = String("malphas_system_tick\0")
    var dl_handle = external_call["dlopen", Int](sys_path.as_bytes().unsafe_ptr(), Int32(2))
    assert_true(dl_handle != 0)
    var tick_addr = UInt64(external_call["dlsym", Int](dl_handle, sym_name.as_bytes().unsafe_ptr()))
    keep(sys_path); keep(sym_name)
    assert_true(tick_addr != 0)

    var io_base = HostIoTable(_posix_read_file, _posix_write_file, 0, 0, 0)
    var pio = ProjectIo(
        io_base,
        UInt64(Int(proj_cstr.as_bytes().unsafe_ptr())),
        tick_addr,
        1,
        0,
        StaticTuple[UInt8, 80](fill=0),
    )

    # Author a shared project main.mscene containing:
    # - Cube bound to ROLE_SPIN
    # - Sphere bound to ROLE_MOVE + SceneAnimator(clip_idx=2)
    # - Dynamic box at Y=0.75 with COMP_VELOCITY so it falls onto the ground plane & triggers modal impact audio
    var author = EditorWorldState()
    assert_equal(editor_world_init(author, _test_alloc_pages, _test_free_pages), Int32(0))
    var af = _make_empty_frame()
    af.io_table_ptr = UInt64(Int(Pointer(to=io_base)))
    assert_true(editor_dispatch_command(author, af, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    var root = scene_root(author.ecs)
    var static_mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var dyn_mask = static_mask | COMP_VELOCITY
    var cube = ecs_spawn_archetype(author.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, static_mask, 0, root, -1.5, 0.6, 0.0, mesh_asset_id=0)
    var sphere = ecs_spawn_archetype(author.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, static_mask, 0, root, 1.5, 0.6, 0.0, mesh_asset_id=1)
    var dropper = ecs_spawn_archetype(author.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, dyn_mask, 0, root, 0.0, 0.72, 0.0, 0.0, -2.5, 0.0, mesh_asset_id=0)
    assert_equal(dropper, UInt64(4))  # `FALLING_BOX`, which the project pushes toward -Z in each tick
    assert_true(ecs_set_authored_mesh(author.ecs, _test_alloc_pages, _test_free_pages, cube, PRIM_CUBE))
    assert_true(ecs_set_authored_mesh(author.ecs, _test_alloc_pages, _test_free_pages, sphere, PRIM_SPHERE))
    assert_true(ecs_bind_role(author.ecs, _test_alloc_pages, _test_free_pages, ROLE_SPIN, cube))
    assert_true(ecs_bind_role(author.ecs, _test_alloc_pages, _test_free_pages, ROLE_MOVE, sphere))
    var sc_cids = rhi_register_scene_components(author.ecs, _test_alloc_pages, _test_free_pages)
    var anim = SceneAnimator.default()
    anim.clip_index = 2
    assert_true(ecs_set_typed[SceneAnimator](author.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, sphere, sc_cids.animator_cid, anim))
    var camera = ecs_spawn_primitive(author.ecs, sc_cids, PRIM_CAMERA, 1.0, 2.0, 8.0, _test_alloc_pages, _test_free_pages, root)
    var wide = SceneCamera.perspective(90.0)
    assert_true(ecs_set_typed[SceneCamera](author.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, camera, sc_cids.camera_cid, wide))
    assert_equal(
        scene_save_mscene_path(
            author, af, _test_alloc_pages, _test_free_pages,
            Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(scene_cstr.as_bytes().unsafe_ptr())),
        ),
        Int32(0),
    )
    editor_world_destroy(author, _test_free_pages)

    # --- RUN A: Workbench Play ---
    var wb = EditorWorldState()
    assert_equal(editor_world_init(wb, _test_alloc_pages, _test_free_pages), Int32(0))
    var wf = _make_empty_frame()
    wf.dt_seconds = Float32(1.0 / 60.0)
    wf.io_table_ptr = UInt64(Int(Pointer(to=pio)))
    wf.frame_flags = FRAME_FLAG_PROJECT
    var ui_mem = _test_alloc_pages(16384 * 64, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ui_mem))
    var camera_mem = _test_alloc_pages(20480, 64).value()
    wf.camera_gpu_ptr = UInt64(Int(camera_mem))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)

    # Frame 0 opens project via sync_project; then enter Play.
    _ = step_workbench_world(wb, wf, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    wf.frame_index += 1
    assert_true(editor_dispatch_command(wb, wf, EditorCommand.make(CMD_PLAY_TOGGLE), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(wb.mode, EDITOR_MODE_PLAY)

    var wb_yaw = List[Float32]()
    var wb_sx = List[Float32]()
    var wb_sz = List[Float32]()
    var wb_dy = List[Float32]()
    var wb_dvz = List[Float32]()
    var wb_contacts = List[UInt32]()
    var wb_modal = List[Int]()
    var wb_clip = List[UInt32]()
    var wb_had_impact = False

    for step in range(30):
        var evs = List[InputEvent]()
        if step == 0:
            evs.append(InputEvent(EVENT_KEY, UInt32(ord("W")), 0.0, 0.0))
            evs.append(InputEvent(EVENT_KEY, UInt32(ord("D")), 0.0, 0.0))
        elif step == 20:
            evs.append(InputEvent(EVENT_KEY_UP, UInt32(ord("W")), 0.0, 0.0))
            evs.append(InputEvent(EVENT_KEY_UP, UInt32(ord("D")), 0.0, 0.0))
            evs.append(InputEvent(EVENT_KEY, UInt32(ord("A")), 0.0, 0.0))
        elif step == 29:
            evs.append(InputEvent(EVENT_KEY_UP, UInt32(ord("A")), 0.0, 0.0))
        wf.input_count = UInt32(len(evs))
        wf.input_events_ptr = UInt64(Int(evs.unsafe_ptr())) if len(evs) > 0 else 0
        wf.dt_seconds = Float32(1.0 / 60.0)
        _ = step_workbench_world(wb, wf, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
        keep(evs)
        wf.frame_index += 1
        if wb.physics.stats.contact_count > 0:
            wb_had_impact = True
        if step == 10 or step == 20 or step == 29:
            wb_yaw.append(_yaw(wb.ecs, cube))
            var sp = ecs_get_telemetry(wb.ecs.raw(), sphere)
            wb_sx.append(sp.world_x); wb_sz.append(sp.world_z)
            wb_dy.append(ecs_get_telemetry(wb.ecs.raw(), dropper).world_y)
            wb_dvz.append(_speed_z(wb.ecs, dropper))
            wb_contacts.append(wb.physics.stats.contact_count)
            wb_modal.append(_tail_frames(wb.audio, AUDIO_MAT_METAL) + _tail_frames(wb.audio, AUDIO_MAT_STONE))
            var a_out = SceneAnimator.default()
            var a_cid = rhi_register_scene_components(wb.ecs, _test_alloc_pages, _test_free_pages).animator_cid
            assert_true(ecs_get_typed[SceneAnimator](wb.ecs.raw(), sphere, a_cid, a_out))
            wb_clip.append(a_out.clip_index)

    _assert_wide_view(wf)
    assert_true(wb_had_impact)
    assert_true(wb_dvz[len(wb_dvz) - 1] < -1.0)  # 29 impulses of 0.2 N s on 1 kg, less the friction of the floor
    assert_true(wb_modal[len(wb_modal) - 1] > 0)
    # Nothing renders sound here, so each one-shot of the project still plays.
    assert_equal(wb.audio.foley.value()[].bank.active_voices(), 30)
    var glass = _tail_frames(wb.audio, AUDIO_MAT_GLASS)
    assert_true(glass > 0)

    # Every input reaches the project, and none of them makes the editor pause, change a scene setting or edit the scene.
    wb.selected_entity_id = cube
    var entities = wb.ecs.entity_count()
    var guiding = wb.document.guiding
    var lobes = wb.document.lobes
    for press in _presses():
        for down in [True, False]:
            var evs = [press.edge(down)]
            wf.input_count = 1
            wf.input_events_ptr = UInt64(Int(evs.unsafe_ptr()))
            _ = step_workbench_world(wb, wf, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
            keep(evs)
            press.check(wb.play_keys, down)
            assert_equal(wb.mode, EDITOR_MODE_PLAY)
            assert_equal(wb.ecs.entity_count(), entities)
            assert_equal(wb.document.guiding, guiding)
            assert_equal(wb.document.lobes, lobes)

    wf.input_count = 0
    wb.shortcuts_open = 1  # A modal panel hides the HUD.
    _close_systems(wb.ecs, pio)
    var shown = step_workbench_world(wb, wf, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(pio)
    assert_equal(len(_hud(prims, shown)), 0)
    assert_equal(wb.ecs.raw().observer_count, UInt32(0))
    wb.shortcuts_open = 0
    assert_true(editor_dispatch_command(wb, wf, EditorCommand.make(CMD_PLAY_TOGGLE), _test_alloc_pages, _test_free_pages).ok)
    shown = step_workbench_world(wb, wf, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    _assert_hud(prims, shown, wf.vp_x, wf.vp_y, wf.vp_w)  # Paused
    assert_true(wf.vp_x > 0)
    # Space resumes a paused project. That press belongs to the editor, so the project does not jump.
    var resume = [InputEvent(EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)]
    wf.input_count = 1
    wf.input_events_ptr = UInt64(Int(resume.unsafe_ptr()))
    _ = step_workbench_world(wb, wf, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(resume)
    wf.input_count = 0
    assert_equal(wb.mode, EDITOR_MODE_PLAY)
    assert_true(not wb.play_keys.action_just_pressed(GAMEPLAY_ACTION_JUMP))
    # Stop Workbench Play: exact authored state & zero retained voices
    assert_true(editor_dispatch_command(wb, wf, EditorCommand.make(CMD_PLAY_STOP), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(wb.mode, EDITOR_MODE_EDIT)
    assert_almost_equal(_yaw(wb.ecs, cube), Float32(0.0), atol=1e-6)
    assert_almost_equal(ecs_get_telemetry(wb.ecs.raw(), sphere).local_x, Float32(1.5), atol=1e-6)
    assert_almost_equal(ecs_get_telemetry(wb.ecs.raw(), dropper).local_y, Float32(0.72), atol=1e-6)
    _assert_zero_pcm(wb.audio)
    shown = step_workbench_world(wb, wf, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(len(_hud(prims, shown)), 0)
    editor_world_destroy(wb, _test_free_pages)

    # --- RUN B: Standalone Player ---
    var pf = _make_empty_frame()
    pf.fb_width = 1280; pf.fb_height = 720
    pf.dt_seconds = Float32(1.0 / 60.0)
    pf.io_table_ptr = UInt64(Int(Pointer(to=pio)))
    pf.frame_flags = FRAME_FLAG_PROJECT
    pf.ui_primitives_ptr = UInt64(Int(ui_mem))
    pf.camera_gpu_ptr = UInt64(Int(camera_mem))
    var host = HostTable(
        MALPHAS_ABI_VERSION, 2, _test_alloc_pages, _test_free_pages,
        _dummy_dispatch, _dummy_reg_schema, _count_log,
        Pointer[VkCaps, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=caps))),
        Pointer[FrameState, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=pf))),
    )
    var hptr = Pointer[HostTable, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=host)))
    assert_equal(malphas_init(hptr), Int32(0))
    var wp = Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(pf.world_state_ptr))
    assert_equal(wp[].project_mode, UInt32(1))
    assert_equal(ecs_resolve_role(wp[].ecs, ROLE_SPIN), cube)
    assert_equal(ecs_resolve_role(wp[].ecs, ROLE_MOVE), sphere)

    var sample_idx = 0
    for step in range(30):
        var evs = List[InputEvent]()
        if step == 0:
            evs.append(InputEvent(EVENT_KEY, UInt32(ord("W")), 0.0, 0.0))
            evs.append(InputEvent(EVENT_KEY, UInt32(ord("D")), 0.0, 0.0))
        elif step == 20:
            evs.append(InputEvent(EVENT_KEY_UP, UInt32(ord("W")), 0.0, 0.0))
            evs.append(InputEvent(EVENT_KEY_UP, UInt32(ord("D")), 0.0, 0.0))
            evs.append(InputEvent(EVENT_KEY, UInt32(ord("A")), 0.0, 0.0))
        elif step == 29:
            evs.append(InputEvent(EVENT_KEY_UP, UInt32(ord("A")), 0.0, 0.0))
        pf.input_count = UInt32(len(evs))
        pf.input_events_ptr = UInt64(Int(evs.unsafe_ptr())) if len(evs) > 0 else 0
        pf.dt_seconds = Float32(1.0 / 60.0)
        assert_equal(malphas_tick(hptr), Int32(0))
        keep(evs)
        pf.frame_index += 1
        if step == 10 or step == 20 or step == 29:
            assert_almost_equal(_yaw(wp[].ecs, cube), wb_yaw[sample_idx], atol=1e-5)
            var sp = ecs_get_telemetry(wp[].ecs.raw(), sphere)
            assert_almost_equal(sp.world_x, wb_sx[sample_idx], atol=1e-5)
            assert_almost_equal(sp.world_z, wb_sz[sample_idx], atol=1e-5)
            assert_almost_equal(ecs_get_telemetry(wp[].ecs.raw(), dropper).world_y, wb_dy[sample_idx], atol=1e-5)
            assert_almost_equal(_speed_z(wp[].ecs, dropper), wb_dvz[sample_idx], atol=1e-5)
            assert_equal(wp[].physics.stats.contact_count, wb_contacts[sample_idx])
            var tails = _tail_frames(wp[].audio, AUDIO_MAT_METAL) + _tail_frames(wp[].audio, AUDIO_MAT_STONE)
            assert_equal(tails, wb_modal[sample_idx])
            var a_out = SceneAnimator.default()
            var a_cid = rhi_register_scene_components(wp[].ecs, _test_alloc_pages, _test_free_pages).animator_cid
            assert_true(ecs_get_typed[SceneAnimator](wp[].ecs.raw(), sphere, a_cid, a_out))
            assert_equal(a_out.clip_index, wb_clip[sample_idx])
            sample_idx += 1

    assert_equal(wp[].audio.foley.value()[].bank.active_voices(), 30)
    assert_equal(_tail_frames(wp[].audio, AUDIO_MAT_GLASS), glass)
    assert_equal(pf.ui_primitive_count, UInt32(2))
    _assert_hud(prims, pf.ui_primitive_count, 0, 0, 1280)
    _assert_wide_view(pf)
    # The same inputs reach the project here, and none of them pauses the game or toggles an overlay of the Player.
    guiding = pf.sirius_guiding_enabled
    for press in _presses():
        for down in [True, False]:
            var evs = [press.edge(down)]
            pf.input_count = 1
            pf.input_events_ptr = UInt64(Int(evs.unsafe_ptr()))
            assert_equal(malphas_tick(hptr), Int32(0))
            keep(evs)
            press.check(wp[].play_keys, down)
            assert_equal(scene_sim_running(wp[].ecs), UInt32(1))
            assert_equal(pf.sirius_guiding_enabled, guiding)
            assert_equal(wp[].show_guides, UInt32(0))
            assert_equal(pf.ui_primitive_count, UInt32(2))

    # A click gives the pointer to the game, and Escape or a lost focus take it back. The motion goes past the window.
    for release in [InputEvent(EVENT_KEY, KEY_ESC, 0.0, 0.0), InputEvent(EVENT_FOCUS_LOST, 0, 0.0, 0.0)]:
        assert_equal(pf.frame_flags & FRAME_FLAG_POINTER_CAPTURE, UInt32(0))
        var evs = [InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT, 640.0, 360.0), InputEvent(EVENT_POINTER_DELTA, 0, 2000.0, -5.0)]
        pf.input_count = 2
        pf.input_events_ptr = UInt64(Int(evs.unsafe_ptr()))
        assert_equal(malphas_tick(hptr), Int32(0))
        assert_equal((wp[].play_keys.mouse_dx, wp[].play_keys.mouse_dy), (Float32(2000), Float32(-5)))
        pf.input_count = 0
        assert_equal(malphas_tick(hptr), Int32(0))
        assert_equal(pf.frame_flags & FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_POINTER_CAPTURE)
        evs[0] = release
        pf.input_count = 1
        assert_equal(malphas_tick(hptr), Int32(0))
        keep(evs)
    # F11 asks once however long it is held. The restart below keeps the pointer of this last click.
    for i in range(3):
        var evs = [InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT, 640.0, 360.0), InputEvent(EVENT_KEY, KEY_F11, 0.0, 0.0)]
        pf.input_count = 2
        pf.input_events_ptr = UInt64(Int(evs.unsafe_ptr()))
        assert_equal(malphas_tick(hptr), Int32(0))
        keep(evs)
        assert_equal((pf.frame_flags & FRAME_FLAG_TOGGLE_FULLSCREEN) != 0, i == 0)
        pf.frame_flags &= ~FRAME_FLAG_TOGGLE_FULLSCREEN

    # R with a damaged snapshot leaves the game running, and the log says it once.
    var snapshot = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(wp[].authored_snap_ptr))
    snapshot[] ^= 1
    var r_key = Press(InputEvent(EVENT_KEY, UInt32(ord("R")), 0.0, 0.0), False, 0.0, 0.0)
    for down in [True, False]:
        var turned = _yaw(wp[].ecs, cube)
        var evs = [r_key.edge(down)]
        pf.input_count = 1
        pf.input_events_ptr = UInt64(Int(evs.unsafe_ptr()))
        assert_equal(malphas_tick(hptr), Int32(0))
        keep(evs)
        assert_true(_yaw(wp[].ecs, cube) != turned)
        assert_true(wp[].physics.storage_ptr != 0)
        assert_equal(_logged()[], UInt64(1))
    snapshot[] ^= 1
    _logged()[] = 0

    # Restart Player via R key (paused on restart tick with dt=0 -> original authored state + zero audio voices)
    var rev = List[InputEvent]()
    rev.append(InputEvent(EVENT_KEY, UInt32(ord("R")), 0.0, 0.0))
    pf.input_count = 1
    pf.input_events_ptr = UInt64(Int(rev.unsafe_ptr()))
    pf.dt_seconds = 0.0
    _close_systems(wp[].ecs, pio)  # The restart destroys that world, and its hooks run.
    assert_equal(malphas_tick(hptr), Int32(0))
    keep(rev); keep(pio)
    assert_almost_equal(_yaw(wp[].ecs, cube), Float32(0.0), atol=1e-6)
    assert_almost_equal(ecs_get_telemetry(wp[].ecs.raw(), sphere).local_x, Float32(1.5), atol=1e-6)
    assert_almost_equal(ecs_get_telemetry(wp[].ecs.raw(), dropper).local_y, Float32(0.72), atol=1e-6)
    _assert_zero_pcm(wp[].audio)
    assert_equal(pf.ui_primitive_count, UInt32(0))
    assert_equal(pf.frame_flags & FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_POINTER_CAPTURE)

    # Shutdown has to free a hull and the joint that the next ticks build. The tracker compares every page at the end.
    var cloud: Array[Vec3f, 4] = [Vec3f(0.5, 0.5, 0.5), Vec3f(-0.5, -0.5, 0.5), Vec3f(-0.5, 0.5, -0.5), Vec3f(0.5, -0.5, -0.5)]
    assert_true(sim_register_level_hull(wp[].ecs, cloud.unsafe_ptr().as_imm(), 4) > 0)
    _ = cloud[0]
    assert_true(sim_set_joint(wp[].ecs, dropper, Joint.distance(cube, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0), 2.0)))

    # The first build of a stage can still be on its way, which is no failure.
    pf.input_count = 0
    pf.dt_seconds = Float32(1.0 / 60.0)
    pio.tick = 0
    pio.status = 1
    assert_equal(malphas_tick(hptr), Int32(0))
    keep(pio)
    pio.status = 0
    # A module that refuses the host leaves the game without systems, and the log says it once.
    assert_equal(_logged()[], UInt64(0))
    var refuse: SystemsTick = _refuse
    pio.tick = Pointer(to=refuse).unsafe_bitcast[UInt64]()[]
    for _ in range(3):
        assert_equal(malphas_tick(hptr), Int32(0))
        keep(pio)
    assert_equal(_logged()[], UInt64(1))

    malphas_shutdown(hptr)
    assert_equal(pf.world_state_ptr, UInt64(0))

    # Without a manifest or with a damaged scene the Player stops. Its own scene would pass for the game.
    for leaf in ["/systems", ""]:
        var folder = String(argv()[3]) + leaf + "\0"
        pio.root = UInt64(Int(folder.as_bytes().unsafe_ptr()))
        pf.frame_index = 0
        _logged()[] = 0
        assert_equal(malphas_init(hptr), Int32(0))
        assert_equal(malphas_tick(hptr), Int32(-3))
        assert_equal(_logged()[], UInt64(1))
        malphas_shutdown(hptr)
        keep(folder); keep(pio)
    _test_free_pages(ui_mem, 16384 * 64)
    _test_free_pages(camera_mem, 20480)
    keep(proj_cstr); keep(scene_cstr); keep(pio); keep(io_base); keep(host); keep(caps); keep(pf)
    _ = external_call["dlclose", Int32](dl_handle)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    print("PASS PLAY/PLAYER PARITY | transforms, animation, collisions, scene camera, project HUD and sounds, modal audio & clean restart match 100%")
