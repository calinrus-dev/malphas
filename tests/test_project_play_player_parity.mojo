"""Issue #213: Exact fixed-step parity between Workbench Play and standalone Player. Issue #626: one tick and one hash."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import argv
from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_FOCUS_LOST, EVENT_GAMEPAD_AXIS, EVENT_GAMEPAD_BTN, EVENT_KEY, EVENT_KEY_UP, EVENT_POINTER_BTN, EVENT_POINTER_DELTA,
    FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_PROJECT, FRAME_FLAG_TOGGLE_FULLSCREEN, KEY_DELETE, KEY_ESC, KEY_F11,
    MALPHAS_ABI_VERSION, MESH_POOL_BUILTIN, MOUSE_LEFT, VK_CAP_REBAR, FrameState, GpuTelemetry, HostIoTable, HostTable,
    InputEvent, ParticleEmitFn, ParticleEmitter, VkCaps,
)
from anim_runtime.skin_cues import SlotCues
from anim_runtime.skin_runtime import (
    SkinRuntime, skin_runtime_get_fsm_state, skin_runtime_release, skin_runtime_set_playback, skin_runtime_sync,
)
from animation.cues import CueKind
from audio import (
    AUDIO_MAT_GLASS, AUDIO_MAT_METAL, AUDIO_MAT_STONE, MalphasAudioWorld, audio_render_block,
)
from audio.modal_voices import MODAL_VOICES_PER_MATERIAL
from ecs import Changed, Entity, Query, Read, World
from ecs.archetype import OBS_ON_SET, entity_index
from ecs.handle import Sparse
from ecs.planar_meta import Cold, schema_hash_of
from ecs.world_memory import free_pages
from scene.gpu_slots import world_from_hook
from scene.scene_refs import (
    ROLE_MOVE, ROLE_SPIN, AuthoredMeshRef, MeshAssetRef, ecs_bind_role, ecs_ensure_mesh_asset_cid, ecs_resolve_role,
    ecs_set_authored_mesh,
)
from scene.scene_runtime import scene_world_init
from scene.scene_state import scene_root, scene_set_sim_running, scene_sim_running
from ecs.slab import (
    COL_GPU_SLOT, COL_PACKED_META, COL_VEL_Z, COL_YAW, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY,
    COMP_WORLD, slab_col_f32, slab_col_u32,
)
from ecs.world import (
    LocalRotation, WorldBasis, ecs_add_relation, ecs_find_component_by_hash, ecs_get_dynamic_blob,
    ecs_get_planar_leaf_ptr, ecs_get_sparse_component, ecs_get_telemetry, ecs_get_typed, ecs_propagate_waves,
    ecs_register_relation, ecs_register_world_hook, ecs_reparent, ecs_set_local_pos, ecs_set_rotation, ecs_set_typed,
    ecs_spawn_archetype,
)
from ecs.world_core import ecs_register_observer_comp_id
from input import (
    INPUT_KEY_SPACE, INPUT_PAD_AXIS_LX, INPUT_PAD_AXIS_LY, INPUT_PAD_BTN_A, INPUT_PAD_BTN_LEFT, INPUT_PAD_BTN_UP,
    InputActionMap,
)
from math.vec import Vec3f
from math.xform import Quat
from physics import PhysicsWorld, body_handle_index, physics_world_destroy
from player.entry_player import PlayerWorldState, malphas_init, malphas_shutdown, malphas_tick
from renderer.planner import CameraDataGPU
from scene.scene_components import (
    ANIM_COMP_FLAG_FSM, PRIM_CAMERA, PRIM_CUBE, PRIM_SPHERE, Joint, SceneAnimator, SceneCamera, ecs_spawn_primitive,
    rhi_register_scene_components,
)
from sim_runtime import (
    GAMEPLAY_ACTION_JUMP, HudBuffer, LogText, ProjectIo, SimClock, SimHost, SystemsTick, make_third_person_input_map,
    sim_body_of, sim_build_physics, sim_load_mscene, sim_register_level_hull, sim_set_joint, sim_tick,
    sim_tick_project_systems, sim_world_destroy,
)
from sim_runtime.replay import ecs_world_state_hash_fnv64, sim_state_hash
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_addr, _trk_begin, _trk_end
from test_skin_runtime import STATE_BYTES, _make_frame, _make_mock_state, _test_free
from ui.ui import UIPrimitive, rgba8
from vfs.scene_fmt import MsceneCamera
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_ANIM_CUE, CMD_NEW_SCENE, CMD_PLAY_STOP, CMD_PLAY_TOGGLE,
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


def _c_str(text: String) -> Pointer[UInt8, ImmAnyOrigin]:
    return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(text.as_bytes().unsafe_ptr()))


@fieldwise_init
struct MeshWatch(Copyable):
    """A resource, so that the query lives as long as the world."""

    var changed: Query[Read[AuthoredMeshRef], Changed[AuthoredMeshRef]]


def _shove(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """A project that moves the dynamic body of `ROLE_MOVE` 1 cm along X in every tick, and 0.1 mm along Z for each row that
    its `Changed` query yields."""
    ref w = world_from_hook(world)
    if not w.resource[MeshWatch]():
        var changed = w.query[Read[AuthoredMeshRef], Changed[AuthoredMeshRef]]()
        _ = w.insert_resource(MeshWatch(changed^))
    var watch = w.resource[MeshWatch]().value().get().copy()
    var rows = 0
    for _ in watch.changed.read_iter(w):
        rows += 1
    _ = w.insert_resource(watch)
    var ball = ecs_resolve_role(w, ROLE_MOVE)
    var at = ecs_get_telemetry(w.raw(), ball)
    ecs_set_local_pos(w.raw_mut(), ball, at.local_x + 0.01, at.local_y, at.local_z + 0.0001 * Float32(rows))
    return 0


def _keep_burst(ctx: OpaquePointer[MutUntrackedOrigin], burst: Pointer[ParticleEmitter, ImmAnyOrigin]) abi("C") -> Int32:
    ctx.unsafe_bitcast[List[ParticleEmitter]]()[].append(burst[])
    return 0


comptime WALKER: Vec3f = Vec3f(0.0, 0.5, 8.0)


def _author_tick_scene(mut pio: ProjectIo, scene: String, speed: Float32, animator_flags: UInt32) raises:
    """Saves a tilted box that falls with a child on it, a ball for `_shove` and a skin at `WALKER`."""
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=pio.base)))
    assert_true(editor_dispatch_command(s, f, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    var solid = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var root = scene_root(s.ecs)
    var box = ecs_spawn_archetype(
        s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid | COMP_VELOCITY, 0, root, 0, 3, 0)
    var part = ecs_spawn_archetype(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, box, 0, 1, 0)
    var ball = ecs_spawn_archetype(
        s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid | COMP_VELOCITY, 0, root, 4, 2, 0, mesh_asset_id=1)
    var walker = ecs_spawn_archetype(
        s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, root, WALKER.x, WALKER.y, WALKER.z)
    for eid in [box, part, ball, walker]:
        var kind = PRIM_SPHERE if eid == ball else PRIM_CUBE
        assert_true(ecs_set_authored_mesh(s.ecs, _test_alloc_pages, _test_free_pages, eid, kind))
    assert_true(ecs_set_rotation(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, box, Quat(0.2, 0.1, 0.3, 1.0)))
    assert_true(ecs_bind_role(s.ecs, _test_alloc_pages, _test_free_pages, ROLE_MOVE, ball))
    var cid = rhi_register_scene_components(s.ecs, _test_alloc_pages, _test_free_pages).animator_cid
    var animator = SceneAnimator.default(0)
    animator.speed = speed
    animator.flags = animator_flags
    assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, walker, cid, animator))
    assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, _c_str(scene)), Int32(0))
    editor_world_destroy(s, _test_free_pages)


def _note_tick(
    mut notes: List[UInt64], tick: Int, world: World, physics: PhysicsWorld, skin: SkinRuntime, clock: SimClock
) raises:
    """Keeps the hash after ticks 1, 100, 300 and 600, and the tick in which the skin changed its state."""
    assert_equal(clock.ticks, UInt64(tick))
    if tick == 1 or tick == 100 or tick == 300 or tick == 600:
        notes.append(sim_state_hash(world, physics, skin, clock.ticks))
    if skin_runtime_get_fsm_state(skin, 0) == 1 and notes[0] == 0:
        notes[0] = UInt64(tick)


def _draw_editor(mut s: EditorWorldState, mut f: FrameState, caps: VkCaps):
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    f.frame_index += 1


def _play_600(mut s: EditorWorldState, mut f: FrameState, caps: VkCaps) raises -> List[UInt64]:
    assert_true(editor_dispatch_command(s, f, EditorCommand.make(CMD_PLAY_TOGGLE), _test_alloc_pages, _test_free_pages).ok)
    var notes: List[UInt64] = [0]
    for tick in range(1, 601):
        _draw_editor(s, f, caps)
        _note_tick(notes, tick, s.ecs, s.physics, s.skin, s.clock)
    return notes^


def _player_600(
    host: Pointer[HostTable, MutUntrackedOrigin], mut f: FrameState, wp: Pointer[PlayerWorldState, MutUntrackedOrigin],
    restart: Bool = False,
) raises -> List[UInt64]:
    """With `restart`, R goes down in the first frame, which already runs tick 1 of the new world."""
    var r_key = [InputEvent(EVENT_KEY, UInt32(ord("R")), 0.0, 0.0)]
    f.input_events_ptr = UInt64(Int(r_key.unsafe_ptr()))
    f.input_count = 1 if restart else 0
    var notes: List[UInt64] = [0]
    for tick in range(1, 601):
        assert_equal(malphas_tick(host), Int32(0))
        f.frame_index += 1
        f.input_count = 0
        _note_tick(notes, tick, wp[].ecs, wp[].physics, wp[].skin, wp[].clock)
    keep(r_key)
    return notes^


def _assert_same(notes: List[UInt64], expected: List[UInt64]) raises:
    for i in range(5):
        assert_equal(notes[i], expected[i], String("note ", i))


def _assert_cues(audio: MalphasAudioWorld, bursts: List[ParticleEmitter], count: Int) raises:
    """Nothing renders sound here, so every voice that started still plays."""
    ref foley = audio.foley.value()[]
    assert_equal((foley.bank.active_voices(), len(bursts)), (count, count))
    for i in range(count):
        assert_equal((foley.positions[i].x, foley.positions[i].y, foley.positions[i].z), (WALKER.x, WALKER.y, WALKER.z))
        assert_equal((bursts[i].pos_x, bursts[i].pos_y, bursts[i].pos_z), (WALKER.x, WALKER.y, WALKER.z))


def _hash_without_host(mut pio: ProjectIo, scene: String, project_first: Bool) raises -> UInt64:
    """The hash after 100 ticks. With `project_first` the project runs before the physics step."""
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=pio)))
    var world = World.empty()
    var cam = MsceneCamera.default()
    var flags = UInt32(0); var snap = UInt64(0); var cap = UInt64(0); var size = UInt64(0)
    var note = LogText()
    assert_equal(sim_load_mscene(
        world, f.io_table_ptr, _c_str(scene), _test_alloc_pages, _test_free_pages, cam, flags, snap, cap, size, note,
    ), Int32(0))
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, world, _test_alloc_pages, _test_free_pages, f.render_table()))
    var skin = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(skin, f, _test_alloc_pages, _test_free_pages), 1)
    var audio = MalphasAudioWorld.empty()
    var clock = SimClock()
    var keys = make_third_person_input_map()
    var scratch = _test_alloc_pages(4096, 64).value()
    var folder = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(pio.root))
    var host = SimHost(pio, folder, UInt64(Int(scratch)), 4096, HudBuffer(), 0, 0, False, True, False, None)
    if project_first:
        host.service = None
    for _ in range(100):
        if project_first:
            assert_equal(sim_tick_project_systems(world, audio, keys, 1.0 / 60.0, pio.tick), Int32(0))
        sim_tick(world, physics, audio, skin, SlotCues(), keys, clock, 0, host, 1.0 / 60.0)
    var hash = sim_state_hash(world, physics, skin, clock.ticks)
    skin_runtime_release(skin, f, _test_free_pages)
    physics_world_destroy(physics, _test_free_pages)
    sim_world_destroy(world, _test_free_pages)
    free_pages(_test_free_pages, snap, cap)
    _test_free_pages(scratch, 4096)
    keep(pio)
    return hash


def check_same_tick(mut pio: ProjectIo, scene: String, ui: UInt64, camera: UInt64) raises:
    """Play, a second Play, the Player and the Player after R agree on every hash, and on when and where cues act."""
    var mock = _make_mock_state()
    var tbl = 0
    var addr = 0
    _ = _make_frame(mock, tbl, addr)
    pio.base.render_table_ptr = UInt64(tbl)
    var shove: SystemsTick = _shove
    pio.tick = Pointer(to=shove).unsafe_bitcast[UInt64]()[]
    pio.status = 0
    var bursts = List[ParticleEmitter]()
    var emit: ParticleEmitFn = _keep_burst
    # A `SwarmTable` without functions, whose last word leads to the `ParticleTable` behind it.
    var tables: Array[UInt64, 7] = [
        0, 0, 0, 32 << 32, UInt64(Int(Pointer(to=bursts))), Pointer(to=emit).unsafe_bitcast[UInt64]()[], 0,
    ]
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = UInt64(Int(tables.unsafe_ptr()))
    gpu.reserved0 = MESH_POOL_BUILTIN  # With a GPU, Workbench opens a project only on the built-in meshes.
    gpu.mesh_count = 3
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)

    # The clip lasts 1 s and has its cues at 0.5 s. In the last run a third cue switches the state of the skin.
    var speeds: List[Float32] = [1.0, 0.0, 2.0, 1.0]
    for run in range(len(speeds)):
        var gameplay = run == 3
        _author_tick_scene(pio, scene, speeds[run], ANIM_COMP_FLAG_FSM if gameplay else UInt32(0))
        var f = _make_empty_frame()
        f.dt_seconds = Float32(1.0 / 60.0)
        f.io_table_ptr = UInt64(Int(Pointer(to=pio)))
        f.frame_flags = FRAME_FLAG_PROJECT
        f.ui_primitives_ptr = ui
        f.camera_gpu_ptr = camera
        f.gpu_telemetry_ptr = UInt64(Int(Pointer(to=gpu)))
        var pf = f
        var wb = EditorWorldState()
        assert_equal(editor_world_init(wb, _test_alloc_pages, _test_free_pages), Int32(0))
        _draw_editor(wb, f, caps)
        assert_true(wb.document.project.length > 0)
        for kind in [CueKind.audio, CueKind.vfx, CueKind.gameplay]:
            if kind == CueKind.gameplay and not gameplay:
                continue
            var cue = EditorCommand.make(CMD_ANIM_CUE)
            cue.f0 = 0.5
            cue.f1 = Float32(kind.to_u32())
            cue.f3 = 1.0 if kind == CueKind.gameplay else 0.0  # Trigger 1 leads to clip 1.
            assert_true(editor_dispatch_command(wb, f, cue, _test_alloc_pages, _test_free_pages).ok)
        bursts.clear()
        var played = _play_600(wb, f, caps)
        var acted = len(bursts)
        _assert_cues(wb.audio, bursts, acted)
        assert_equal(played[0] != 0, gameplay)
        assert_true(played[1] != played[2] and played[2] != played[3])
        if not gameplay:
            assert_equal(acted, Int(speeds[run]) * 10)
        assert_true(editor_dispatch_command(wb, f, EditorCommand.make(CMD_PLAY_TOGGLE), _test_alloc_pages, _test_free_pages).ok)
        for _ in range(60):
            _draw_editor(wb, f, caps)
        assert_equal(wb.clock.ticks, UInt64(600))
        assert_equal(sim_state_hash(wb.ecs, wb.physics, wb.skin, wb.clock.ticks), played[4])
        _assert_cues(wb.audio, bursts, acted)
        assert_true(editor_dispatch_command(wb, f, EditorCommand.make(CMD_PLAY_STOP), _test_alloc_pages, _test_free_pages).ok)
        if run == 0:
            _assert_same(_play_600(wb, f, caps), played)
            assert_true(editor_dispatch_command(wb, f, EditorCommand.make(CMD_PLAY_STOP), _test_alloc_pages, _test_free_pages).ok)
            # Without a host the tick gives the same hash, and another one if the project goes before physics.
            assert_equal(_hash_without_host(pio, scene, project_first=False), played[2])
            assert_true(_hash_without_host(pio, scene, project_first=True) != played[2])

        bursts.clear()
        var host = HostTable(
            MALPHAS_ABI_VERSION, 2, _test_alloc_pages, _test_free_pages, _dummy_dispatch, _dummy_reg_schema, _count_log,
            Pointer[VkCaps, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=caps))),
            Pointer[FrameState, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=pf))),
        )
        var hptr = Pointer[HostTable, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=host)))
        assert_equal(malphas_init(hptr), Int32(0))
        var wp = Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(pf.world_state_ptr))
        wp[].cues = wb.anim_cues.view()  # No scene can fill them yet.
        _assert_same(_player_600(hptr, pf, wp), played)
        _assert_cues(wp[].audio, bursts, acted)
        scene_set_sim_running(wp[].ecs, 0)
        for _ in range(60):
            assert_equal(malphas_tick(hptr), Int32(0))
        assert_equal(sim_state_hash(wp[].ecs, wp[].physics, wp[].skin, wp[].clock.ticks), played[4])
        _assert_cues(wp[].audio, bursts, acted)
        if run == 0:
            bursts.clear()
            _assert_same(_player_600(hptr, pf, wp, restart=True), played)
            _assert_cues(wp[].audio, bursts, acted)
        malphas_shutdown(hptr)
        skin_runtime_release(wb.skin, f, _test_free_pages)
        editor_world_destroy(wb, _test_free_pages)
        keep(host); keep(pf); keep(pio); keep(caps)
    keep(bursts); keep(tables); keep(gpu)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))
    pio.base.render_table_ptr = 0


@fieldwise_init
struct Worn(TrivialRegisterPassable):
    var level: Float32
    var uses: UInt32


@fieldwise_init
struct Hoard(TrivialRegisterPassable):
    var gold: UInt64
    var weight: Float64


@fieldwise_init
struct Charm(TrivialRegisterPassable):
    var power: Float32
    var left: UInt32


@fieldwise_init
struct Marked(TrivialRegisterPassable):
    pass


def _dress(mut world: World, backwards: Bool) raises -> Array[UInt64, 3]:
    """A parent, its falling child with a component of each storage kind, and an entity with the mesh of a file."""
    assert_equal(scene_world_init(world, _test_alloc_pages, 1, 64, _test_free_pages), Int32(0))
    var solid = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var ids = Array[UInt64, 3](fill=0)
    for i in range(3):
        var mask = solid | (COMP_VELOCITY if i == 1 else UInt64(0))
        ids[i] = ecs_spawn_archetype(
            world.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, ids[0] if i == 1 else UInt64(0),
            Float32(i) * 3.0, 2, 0,
        )
    var child = Entity.from_raw(ids[1])
    for step in range(4):
        var kind = 3 - step if backwards else step
        if kind == 0: assert_true(world.insert(child, Worn(0.5, 3)))
        elif kind == 1: assert_true(world.insert(child, Cold(Hoard(7, 2.5))))
        elif kind == 2: assert_true(world.insert(child, Sparse(Charm(0.25, 9))))
        else: assert_true(world.add_tag[Marked](child))
    _ = rhi_register_scene_components(world, _test_alloc_pages, _test_free_pages)
    assert_true(ecs_set_rotation(world.raw_mut(), _test_alloc_pages, _test_free_pages, ids[1], Quat(0.2, 0.1, 0.3, 1.0)))
    var asset_cid = ecs_ensure_mesh_asset_cid(world, _test_alloc_pages, _test_free_pages)
    assert_true(ecs_set_typed(world.raw_mut(), _test_alloc_pages, _test_free_pages, ids[2], asset_cid, MeshAssetRef.empty()))
    var knows = ecs_register_relation(world.raw_mut(), _test_alloc_pages, _test_free_pages, 0x4B4E4F5753)
    assert_true(ecs_add_relation(world.raw_mut(), _test_alloc_pages, _test_free_pages, ids[1], knows, ids[2], 7))
    _ = ecs_propagate_waves(world.raw_mut(), True)
    return ids^


def _cid[T: AnyType](world: World) -> Int:
    return ecs_find_component_by_hash(world.raw(), schema_hash_of[T]())


def check_hash_coverage() raises:
    """One changed bit of any covered field changes the hash. The slots and epochs of a session do not enter it."""
    var world = World.empty()
    var ids = _dress(world, backwards=False)
    var other = World.empty()
    _ = _dress(other, backwards=True)
    assert_true(_cid[Worn](world) != _cid[Worn](other))
    assert_equal(ecs_world_state_hash_fnv64(world), ecs_world_state_hash_fnv64(other))
    other^.destroy()

    var mock = _make_mock_state()
    var tbl = 0
    var addr = 0
    var f = _make_frame(mock, tbl, addr)
    var skin = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(skin, f, _test_alloc_pages, _test_free_pages), 1)
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, world, _test_alloc_pages, _test_free_pages))
    var base = sim_state_hash(world, physics, skin, 5)
    var child = ids[1]
    var body = body_handle_index(sim_body_of(physics, child))
    var places: List[UInt64] = [
        ecs_get_planar_leaf_ptr(world.raw(), child, _cid[LocalRotation](world), 1),
        ecs_get_planar_leaf_ptr(world.raw(), child, _cid[WorldBasis](world), 4),
        ecs_get_planar_leaf_ptr(world.raw(), child, _cid[Worn](world), 1),
        ecs_get_dynamic_blob(world.raw(), child, _cid[Cold[Hoard]](world)),
        ecs_get_sparse_component(world.raw(), child, _cid[Sparse[Charm]](world)),
        UInt64(Int(physics.f32_col(physics.off_wx).unsafe_offset(body))),
        UInt64(Int(physics.f32_col(physics.off_sleep_timer).unsafe_offset(body))),
    ]
    for i in range(Int(world.raw().relations.edge_used)):
        var edge = world.raw().relations.edges().unsafe_offset(i)
        if edge[].payload_u32 == 7:
            places.append(UInt64(Int(Pointer(to=edge[].payload_u32))))
    assert_equal(len(places), 8)
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(ids[2]))]
    var row = Int(rec.row_in_slab)
    places.append(UInt64(Int(slab_col_u32(rec.slab_ptr, COL_GPU_SLOT).unsafe_offset(row))))
    places.append(UInt64(Int(slab_col_u32(rec.slab_ptr, COL_PACKED_META).unsafe_offset(row))) + 2)  # Mesh pool slot
    for i in range(len(places)):
        assert_true(places[i] != 0)
        var byte = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(places[i]))
        byte[] ^= 1
        assert_equal(sim_state_hash(world, physics, skin, 5) != base, i < 8, String("place ", i))
        byte[] ^= 1
        assert_equal(sim_state_hash(world, physics, skin, 5), base)
    for i in range(4):  # The material slot of a session, the object, the path, and the first value again
        var asset = MeshAssetRef.empty()
        if i == 0: asset.material = 7
        elif i == 1: asset.object = 7
        elif i == 2: asset.path[0] = 97
        assert_true(ecs_set_typed(
            world.raw_mut(), _test_alloc_pages, _test_free_pages, ids[2], _cid[MeshAssetRef](world), asset))
        assert_equal(sim_state_hash(world, physics, skin, 5) != base, i == 1 or i == 2, String("asset ", i))
    world.raw_mut().change_epoch += 1
    assert_equal(sim_state_hash(world, physics, skin, 5), base)
    assert_true(sim_state_hash(world, physics, skin, 6) != base)

    skin_runtime_set_playback(skin, 0, 1.0, True, 0.25)
    assert_true(sim_state_hash(world, physics, skin, 5) != base)
    skin_runtime_set_playback(skin, 0, 1.0, True, 0.0)
    for parent in [ids[2], ids[0]]:
        assert_true(ecs_reparent(world.raw_mut(), _test_alloc_pages, _test_free_pages, child, parent))
        assert_equal(sim_state_hash(world, physics, skin, 5) == base, parent == ids[0])
    assert_true(world.remove[Marked](Entity.from_raw(child)))
    assert_true(sim_state_hash(world, physics, skin, 5) != base)
    assert_true(world.add_tag[Marked](Entity.from_raw(child)))
    assert_equal(sim_state_hash(world, physics, skin, 5), base)

    skin_runtime_release(skin, f, _test_free_pages)
    physics_world_destroy(physics, _test_free_pages)
    world^.destroy()
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))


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
    pio.root = UInt64(Int(proj_cstr.as_bytes().unsafe_ptr()))
    check_hash_coverage()
    check_same_tick(pio, scene_cstr, UInt64(Int(ui_mem)), UInt64(Int(camera_mem)))
    _test_free_pages(ui_mem, 16384 * 64)
    _test_free_pages(camera_mem, 20480)
    keep(proj_cstr); keep(scene_cstr); keep(pio); keep(io_base); keep(host); keep(caps); keep(pf)
    _ = external_call["dlclose", Int32](dl_handle)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    print("PASS PLAY/PLAYER PARITY | transforms, animation, collisions, scene camera, project HUD and sounds, modal audio, clean restart, state hash and timeline cues match")
