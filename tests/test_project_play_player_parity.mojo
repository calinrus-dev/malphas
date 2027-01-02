"""Issue #213: Exact fixed-step parity between Workbench Play and standalone Player. Issue #626: one tick of 1/60 s, one hash
and what a frame shows between two ticks."""

from std.benchmark import keep
from std.ffi import external_call
from std.hash import Hasher
from std.math import atan2, cos, sin
from std.memory import OpaquePointer
from std.sys import argv
from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_FOCUS_LOST, EVENT_GAMEPAD_AXIS, EVENT_GAMEPAD_BTN, EVENT_KEY, EVENT_KEY_UP, EVENT_POINTER_BTN, EVENT_POINTER_DELTA,
    EVENT_POINTER_MOV, EVENT_POINTER_SCROLL, FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_PROJECT, FRAME_FLAG_TOGGLE_FULLSCREEN,
    KEY_DELETE, KEY_DOWN, KEY_ENTER, KEY_ESC, KEY_F11, KEY_TAB, KEY_UP, MALPHAS_ABI_VERSION, MESH_POOL_BUILTIN, MOD_SHIFT, MOUSE_LEFT, MOUSE_RELEASE_BIT, MOUSE_RIGHT, VK_CAP_REBAR, AnimClipDesc,
    ComponentSchema, FrameState, GpuTelemetry, HostIoTable, HostTable, InputEvent, ParticleEmitFn, ParticleEmitter, VkCaps,
)
from anim_runtime.skin_instances import skin_runtime_owner, skin_runtime_posed
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_MAX_SLOTS, SkinRuntime, _graph_at, skin_runtime_advance, skin_runtime_crossfade_clip, skin_runtime_enable_fsm,
    skin_runtime_fsm_trigger, skin_runtime_get_slot,
    skin_runtime_release, skin_runtime_set_layer, skin_runtime_set_playback, skin_runtime_show, skin_runtime_state,
    skin_runtime_sync,
)
from animation.cues import CueKind
from audio import (
    AUDIO_MAT_GLASS, AUDIO_MAT_METAL, AUDIO_MAT_STONE, AudioBus, MalphasAudioWorld, audio_render_block,
)
from audio.modal_voices import MODAL_VOICES_PER_MATERIAL
from ecs import Changed, Entity, Query, Read, World
from ecs.archetype import OBS_ON_SET, entity_generation, entity_index, make_entity_id
from ecs.handle import Sparse
from ecs.planar_meta import Cold, _fnv_u64, schema_hash_of
from ecs.world_memory import free_pages
from scene.gpu_slots import world_from_hook
from scene.scene_refs import (
    ROLE_MOVE, ROLE_SPIN, AuthoredMeshRef, MeshAssetRef, ecs_bind_role, ecs_ensure_mesh_asset_cid, ecs_resolve_role,
    ecs_set_authored_mesh,
)
from scene.scene_runtime import scene_step_simulation, scene_world_init
from scene.scene_state import scene_capture_pointer, scene_root, scene_set_camera, scene_set_sim_running, scene_sim_running
from ecs.slab import (
    COL_GPU_SLOT, COL_PACKED_META, COL_VEL_Z, COL_YAW, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY,
    COMP_WORLD, slab_col_f32, slab_col_u32,
)
from ecs.world import (
    LocalRotation, WorldBasis, ecs_add_relation, ecs_despawn, ecs_find_component_by_hash, ecs_get_dynamic_blob,
    ecs_get_planar_leaf_ptr, ecs_get_resource, ecs_get_sparse_component, ecs_get_telemetry, ecs_get_typed, ecs_propagate_waves,
    ecs_register_relation, ecs_register_world_hook, ecs_reparent, ecs_set_local_pos, ecs_set_rotation, ecs_set_typed,
    ecs_spawn_archetype,
)
from ecs.world_core import ecs_register_observer_comp_id
from ecs.world_storage import ecs_find_resource_by_hash
from hud import HudButton, HudDrawList, HudRect, draw_button
from input import (
    INPUT_KEY_SPACE, INPUT_PAD_AXIS_LX, INPUT_PAD_AXIS_LY, INPUT_PAD_BTN_A, INPUT_PAD_BTN_DOWN, INPUT_PAD_BTN_LEFT,
    INPUT_PAD_BTN_UP,
    InputActionMap,
)
from math.vec import Vec3f
from math.xform import Quat
from physics import PhysicsWorld, body_handle_index, physics_world_destroy
from player.entry_player import PLAYER_SCHEMA_HASH, PlayerWorldState, malphas_init, malphas_reload, malphas_shutdown, malphas_tick
from renderer.planner import CameraDataGPU, SceneView, rhi_keep_poses, rhi_sync_scene
from renderer.pose_blend import DirtyXformPacket, PoseBlend
from scene.scene_animation import AnimBlend, AnimCues, MorphWeights
from scene.scene_components import (
    ANIM_COMP_FLAG_FSM, COLLIDER_NONE, PRIM_CAMERA, PRIM_CUBE, PRIM_SPHERE, Collider, Joint, SceneAnimator,
    SceneCamera, ecs_spawn_primitive, rhi_register_scene_components,
)
from sim_runtime import (
    FIXED_DT, GAMEPLAY_ACTION_JUMP, GAMEPLAY_ACTION_SPRINT, HudBuffer, LogText, ProjectIo, SimClock, SimHost, SystemsTick,
    cue_tag, make_third_person_input_map, set_scale, sim_body_of, sim_build_physics, sim_change_scene, sim_crossed_cues, sim_hud, sim_load_mscene, sim_register_level_hull,
    sim_set_joint, sim_sync_skins, sim_tick, sim_tick_project_systems, sim_world_destroy,
)
from sim_runtime.clip_resource import sim_play_clip, sim_set_bus_gain
from sim_runtime.replay import ecs_world_state_hash_fnv64, sim_state_hash
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_addr, _trk_begin, _trk_end
from test_physics_threads import on_threads
from test_skin_runtime import (
    OFF_CLIPS, OFF_MORPH_CALLS, OFF_MORPH_W, OFF_ROWS, OFF_TAKES, STATE_BYTES, _f32p, _make_frame, _make_mock_state, _test_free, _u32p,
)
from ui.primitive import UI_KIND_GLYPH_MTSDF
from ui.ui import UIPrimitive, rgba8
from vfs.scene_fmt import MsceneCamera
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_ANIM_CUE, CMD_NEW_SCENE, CMD_PLAY_STOP, CMD_PLAY_TOGGLE,
    EditorCommand, editor_dispatch_command,
)
from workbench.play_session import scene_save_mscene_path
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EditorWorldState, ViewportDrag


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
        out_size[] = UInt64(max(sz, 0))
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


def _registered() -> Pointer[UInt64, MutUntrackedOrigin]:
    """Hash of the last schema that a host registered. It sits behind `_ended`."""
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 80)


def _dummy_reg_schema(ptr: OpaquePointer[ImmAnyOrigin], count: UInt32) abi("C") -> Int32:
    _registered()[] = ptr.unsafe_bitcast[ComponentSchema]()[].schema_hash
    return Int32(count)


def _logged() -> Pointer[UInt64, MutUntrackedOrigin]:
    """Number of lines in the log. It sits where the tracker keeps a mock file, which this test does not use."""
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 64)


def _ended() -> Pointer[UInt64, MutUntrackedOrigin]:
    """How many `Savings` were destroyed. It sits behind `_logged`."""
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 72)


def _count_log(level: UInt32, msg: Pointer[UInt8, ImmAnyOrigin], length: UInt32) abi("C"):
    _logged()[] += 1


def _refuse(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    return -1


def _close_systems(mut world: World, mut service: ProjectIo) raises:
    """Publishes another build, as the host does once it has replaced a library with an observer and a hook in the world."""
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
    _ = w.insert_resource(watch^)
    var ball = ecs_resolve_role(w, ROLE_MOVE)
    var at = ecs_get_telemetry(w.raw(), ball)
    ecs_set_local_pos(w.raw_mut(), ball, at.local_x + 0.01, at.local_y, at.local_z + 0.0001 * Float32(rows))
    return 0


def _keep_burst(ctx: OpaquePointer[MutUntrackedOrigin], burst: Pointer[ParticleEmitter, ImmAnyOrigin]) abi("C") -> Int32:
    ctx.unsafe_bitcast[List[ParticleEmitter]]()[].append(burst[])
    return 0


comptime WALKER: Vec3f = Vec3f(0.0, 0.5, 8.0)


def _author_tick_scene(
    mut pio: ProjectIo, scene: String, speed: Float32, animator_flags: UInt32, joined: Bool = False, twins: Int = 0,
    blend: Optional[AnimBlend] = None, layer: Float32 = 0.0, scoped: Bool = False,
) raises:
    """Saves a tilted box that falls with a child on it, a ball for `_shove` and a skin at `WALKER`. The skin has two
    morph weights and a cue of each kind at 0.5 s, `gameplay` only with a state machine. With `joined`, also a door on a
    hinge and an entity with a velocity and no body. The `twins` share the skin and play clip 1. The skin also gets a
    `blend` and clip 1 as a `layer` of that weight on joint 1. With `scoped`, the skin and the twins have the custom cues of
    `check_clip_cues` instead, and the skin also a footstep in clip 1."""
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
    animator.layer_clip = 1; animator.layer_root_bone = 1; animator.layer_weight = layer
    assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, walker, cid, animator))
    assert_true(s.ecs.insert(Entity.from_raw(walker), MorphWeights(0.75, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)))
    if blend: assert_true(s.ecs.insert(Entity.from_raw(walker), blend.value()))
    var cues = AnimCues()
    var names: Array[StaticString, 4] = ["any", "first", "second", "step"]
    for i in range(4):
        cues.tag_hash[i] = cue_tag(names[i])
        cues.time_s[i] = 0.51 if i == 0 else 0.26
        cues.kind[i] = CueKind.audio.to_u32() if i == 3 else CueKind.custom.to_u32()
        cues.clip[i] = UInt32(min(i, 2))
    cues.count = 4
    if scoped: assert_true(s.ecs.insert(Entity.from_raw(walker), cues))
    cues.count = 3
    animator.clip_index = 1
    for i in range(twins):
        var twin = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, root, Float32(i) - 9.0, 0.5, 8)
        assert_true(ecs_set_authored_mesh(s.ecs, _test_alloc_pages, _test_free_pages, twin, PRIM_CUBE))
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, twin, cid, animator))
        if scoped: assert_true(s.ecs.insert(Entity.from_raw(twin), cues))
    for kind in [CueKind.audio, CueKind.vfx, CueKind.gameplay]:
        if scoped or (kind == CueKind.gameplay and animator_flags != ANIM_COMP_FLAG_FSM):
            continue
        var cue = EditorCommand.make(CMD_ANIM_CUE)
        cue.f0 = 0.5
        cue.f1 = Float32(kind.to_u32())
        cue.f3 = 1.0 if kind == CueKind.gameplay else 0.0  # Trigger 1 leads to clip 1.
        assert_true(editor_dispatch_command(s, f, cue, _test_alloc_pages, _test_free_pages).ok)
    if joined:
        var post = ecs_spawn_archetype(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, root, -6, 5, 0)
        var door = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid | COMP_VELOCITY, 0, root, -4, 5, 0)
        var hinge = Joint.hinge(post, Vec3f(1, 0, 0), Vec3f(-1, 0, 0), Vec3f(0, 0, 1))
        assert_true(sim_set_joint(s.ecs, door, hinge))
        var drifter = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid | COMP_VELOCITY, 0, root, 0, 9, -9, 0.5, 0, 0)
        assert_true(s.ecs.insert(Entity.from_raw(drifter), Collider(COLLIDER_NONE, 1, 1, 1, 0.5, 0.0, 1.0)))
    assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, _c_str(scene)), Int32(0))
    editor_world_destroy(s, _test_free_pages)


def _note_tick(
    mut notes: List[UInt64], tick: Int, world: World, physics: PhysicsWorld, skin: SkinRuntime, clock: SimClock
) raises:
    """Keeps the hash after ticks 1, 100, 300 and 600, and the tick in which the skin changed its state."""
    assert_equal(clock.ticks, UInt64(tick))
    if tick == 1 or tick == 100 or tick == 300 or tick == 600:
        notes.append(sim_state_hash(world, physics, skin, clock.ticks))
    if _graph_at(skin, 0)[].fsm.current_state == 1 and notes[0] == 0:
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
    var note = LogText(); var cubes = False
    assert_equal(sim_load_mscene(
        world, f.io_table_ptr, _c_str(scene), _test_alloc_pages, _test_free_pages, cam, flags, snap, cap, size, note, cubes,
    ), Int32(0))
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, world, _test_alloc_pages, _test_free_pages, f.render_table()))
    var skin = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(skin, f, _test_alloc_pages, _test_free_pages), 1)
    var audio = MalphasAudioWorld.empty()
    var clock = SimClock()
    assert_true(clock.blend.reserve(_test_alloc_pages))
    var keys = make_third_person_input_map()
    var scratch = _test_alloc_pages(4096, 64).value()
    var folder = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(pio.root))
    var host = SimHost(pio, folder, UInt64(Int(scratch)), 4096, HudBuffer(), 0, 0, 0, 0, True, False, True, False, None)
    if project_first:
        host.service = None
    for _ in range(100):
        if project_first:
            assert_equal(sim_tick_project_systems(world, audio, keys, 1.0 / 60.0, pio.tick), Int32(0))
        sim_tick(world, physics, audio, skin, keys, clock, 0, host)
    var hash = sim_state_hash(world, physics, skin, clock.ticks)
    clock.blend.release(_test_free_pages)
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
    gpu.reserved0 = MESH_POOL_BUILTIN  # With a GPU, Workbench opens a project without `pak=` only on the built-in meshes.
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
        # One upload when Workbench opens the scene and one in the Player, none in Play, Stop or R.
        assert_equal(_u32p(mock, OFF_MORPH_CALLS)[], UInt32(2 * (run + 1)))
        assert_equal((_f32p(mock, OFF_MORPH_W)[], _f32p(mock, OFF_MORPH_W)[unsafe_offset=1]), (Float32(0.75), Float32(0.25)))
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
struct Tally(TrivialRegisterPassable):
    """What a project has seen of the input and of its requests, on the entity of `ROLE_MOVE`."""

    var ticks: UInt32
    var jumps: UInt32
    var held: UInt32
    var releases: UInt32
    var sprints: UInt32
    var sprint_releases: UInt32
    var plays: UInt32
    var refused: UInt32
    var spawned: UInt32
    var motion: Float32
    var scroll: Float32


def _count(mut w: World, keys: UInt64) -> Tally:
    """Adds one tick and its input to the tally of the hero."""
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    var hero = Entity.from_raw(ecs_resolve_role(w, ROLE_MOVE))
    var found = w.get[Tally](hero)
    var tally = found.value() if found else Tally(0, 0, 0, 0, 0, 0, 0, 0, 0, 0.0, 0.0)
    tally.ticks += 1
    tally.jumps += UInt32(Int(held.action_just_pressed(GAMEPLAY_ACTION_JUMP)))
    tally.held += UInt32(Int(held.action_down(GAMEPLAY_ACTION_JUMP)))
    tally.releases += UInt32(Int(held.action_just_released(GAMEPLAY_ACTION_JUMP)))
    tally.sprints += UInt32(Int(held.action_just_pressed(GAMEPLAY_ACTION_SPRINT)))
    tally.sprint_releases += UInt32(Int(held.action_just_released(GAMEPLAY_ACTION_SPRINT)))
    tally.motion += held.mouse_dx
    tally.scroll += held.scroll_y
    return tally


def _drive(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Rolls the hero by an axis, spawns at ticks 120 and 360, despawns at 240. At 300 it sends the skin to state 0 and
    changes a morph weight."""
    ref w = world_from_hook(world)
    var tally = _count(w, keys)
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    var hero = ecs_resolve_role(w, ROLE_MOVE)
    var bits = dt_bits
    var step = 2 * Pointer(to=bits).unsafe_bitcast[Float32]()[] * held.axis(0)
    if step != 0.0:
        var at = ecs_get_telemetry(w.raw(), hero)
        ecs_set_local_pos(w.raw_mut(), hero, at.local_x + step, at.local_y, at.local_z)
    if tally.ticks == 120 or tally.ticks == 360:
        var solid = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
        var born = ecs_spawn_archetype(
            w.raw_mut(), _test_alloc_pages, _test_free_pages, solid | COMP_VELOCITY, 0, scene_root(w), 9, 2, 0)
        tally.spawned = entity_index(born)
    elif tally.ticks == 240:
        _ = ecs_despawn(w.raw_mut(), make_entity_id(tally.spawned, w.raw().generation_of(Int(tally.spawned))))
    elif tally.ticks == 300:
        var cid = rhi_register_scene_components(w, _test_alloc_pages, _test_free_pages).animator_cid
        var owner = skin_runtime_owner(w, SkinRuntime.empty(), 0)
        var animator = SceneAnimator.default(0)
        _ = ecs_get_typed[SceneAnimator](w.raw(), owner, cid, animator)
        animator.fsm_trigger = 0
        _ = ecs_set_typed(w.raw_mut(), _test_alloc_pages, _test_free_pages, owner, cid, animator)
        _ = w.insert(Entity.from_raw(owner), MorphWeights(0.75, 1.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    _ = w.insert(Entity.from_raw(hero), tally)
    return 0


def _halt(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """A project that stops its own simulation in tick 51."""
    ref w = world_from_hook(world)
    var tally = _count(w, keys)
    _ = w.insert(Entity.from_raw(ecs_resolve_role(w, ROLE_MOVE)), tally)
    if tally.ticks == 51:
        scene_set_sim_running(w, 0)
    return 0


def _sing(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Three requests per tick. Ticks 1 and 2 are the first to ask for one of two files that are missing."""
    ref w = world_from_hook(world)
    var tally = _count(w, keys)
    for bus in [AudioBus.sfx, AudioBus.music]:
        tally.refused += UInt32(Int(not sim_set_bus_gain(w, bus, 0.5)))
    var play = sim_play_clip(w, "assets/lost.wav") if tally.ticks == 2 else sim_play_clip(w, "assets/gone.wav")
    tally.plays += play.number
    tally.refused += UInt32(Int(play.number == 0))
    _ = w.insert(Entity.from_raw(ecs_resolve_role(w, ROLE_MOVE)), tally)
    return 0


def _shout(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """One request more than a tick takes."""
    ref w = world_from_hook(world)
    var tally = _count(w, keys)
    for _ in range(33):
        tally.refused += UInt32(Int(not sim_set_bus_gain(w, AudioBus.sfx, 0.5)))
    _ = w.insert(Entity.from_raw(ecs_resolve_role(w, ROLE_MOVE)), tally)
    return 0


struct Savings(Hashable, Movable):
    """State of 24,576 bytes that also owns a page. The first word counts its ticks."""

    var page: OpaquePointer[MutUntrackedOrigin]
    var words: Array[UInt64, 3071]

    def __init__(out self):
        self.page = _test_alloc_pages(4096, 64).value()
        self.words = Array[UInt64, 3071](fill=0)

    def __deinit__(deinit self):
        _test_free_pages(self.page, 4096)
        _ended()[] += 1

    def __hash__(self, mut hasher: Some[Hasher]):
        self.words.__hash__(hasher)


def _save(world: UInt64, keys: UInt64, extra: UInt64):
    """Takes the state out, changes it by the input and the tick, and puts it back. Tick 60 adds `extra`."""
    ref w = world_from_hook(world)
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    var kept = w.take_resource[Savings]()
    if not kept:
        kept = Savings()
    var savings = kept.take()
    savings.words[0] += 1
    var tick = savings.words[0]
    savings.words[Int(tick)] = tick * 2 + UInt64(Int(held.action_down(GAMEPLAY_ACTION_JUMP)))
    if tick == 60:
        savings.words[3070] += extra
    _ = w.insert_resource(savings^)


def _save_same(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _save(world, keys, 0)
    return 0


def _save_more(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _save(world, keys, 1)
    return 0


struct Picks(Movable):
    """The buttons that a project got from `choose`, in order."""

    var ids: Array[UInt32, 32]
    var count: Int

    def __init__(out self):
        self.ids = Array[UInt32, 32](fill=0)
        self.count = 0


comptime BUTTON_STEP: Float32 = 40.0  # From one button to the next. The second one is disabled


def _offer(world: UInt64, capture: Bool):
    """Three buttons around the middle of the HUD."""
    ref w = world_from_hook(world)
    scene_capture_pointer(w, capture)
    var kept = w.take_resource[Picks]()
    if not kept:
        kept = Picks()
    var picks = kept.take()
    ref overlay = sim_hud(w).value()[]
    var area = HudRect(0.0, 0.0, overlay.width, overlay.height)
    var top = HudRect(overlay.width * 0.5 - 50.0, overlay.height * 0.5 - 15.0 - BUTTON_STEP, 100.0, 30.0)
    var buttons: Array[HudButton, 3] = [
        HudButton(1, top, True),
        HudButton(2, HudRect(top.x, top.y + BUTTON_STEP, top.w, top.h), False),
        HudButton(3, HudRect(top.x, top.y + 2.0 * BUTTON_STEP, top.w, top.h), True),
    ]
    var chosen = overlay.choose(Span(buttons))
    if chosen != 0 and picks.count < 32:
        picks.ids[picks.count] = chosen
        picks.count += 1
    var focus = overlay.focus
    var list = HudDrawList(overlay.storage(), area)
    for i in range(3):
        draw_button(list, buttons[i], "GO", focus, 2.0)
    overlay.count = list.count
    _ = w.insert_resource(picks^)


def _offer_free(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _offer(world, False)
    return 0


def _offer_captured(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _offer(world, True)
    return 0


comptime RING_PACKETS: Int = 4096
comptime RING_BYTES: UInt64 = UInt64(RING_PACKETS * 80 + 4096)
comptime GUARD: UInt32 = 0x5A5A5A5A


@fieldwise_init
struct Stage(TrivialRegisterPassable):
    """Addresses of the buffers that the hosts of a test share."""

    var project: UInt64
    var ui: UInt64
    var camera: UInt64
    var gpu: UInt64
    var ring: UInt64


struct Rig(Movable):
    """Workbench Play or the Player on the scene of a project, behind the same calls."""

    var wb: EditorWorldState
    var page: Int  # FrameState, then VkCaps at 256, HostTable at 512 and the events at 1024
    var player: Bool
    var uploads: Bool  # Whether the host copies the font atlas after each frame

    def __init__(out self, stage: Stage, player: Bool, has_project: Bool = True, uploads: Bool = True) raises:
        self.uploads = uploads
        self.wb = EditorWorldState()
        self.page = Int(_test_alloc_pages(4096, 64).value())
        self.player = player
        var f = _make_empty_frame()
        f.dt_seconds = 0.0
        f.io_table_ptr = stage.project
        f.frame_flags = FRAME_FLAG_PROJECT if has_project else UInt32(0)
        f.ui_primitives_ptr = stage.ui
        f.camera_gpu_ptr = stage.camera
        f.gpu_telemetry_ptr = stage.gpu
        f.upload_ring_ptr = stage.ring
        f.upload_ring_capacity = UInt32(RING_PACKETS)
        self.at[FrameState](0)[] = f
        self.at[VkCaps](256)[] = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
        # Play has no threads here, and the Player has 8. Their hashes have to agree.
        self.at[HostTable](512)[] = HostTable(
            MALPHAS_ABI_VERSION, 2, _test_alloc_pages, _test_free_pages, on_threads[8], _dummy_reg_schema, _count_log,
            self.at[VkCaps](256), self.at[FrameState](0),
        )
        if player:
            assert_equal(malphas_init(self.at[HostTable](512)), Int32(0))
            return
        assert_equal(editor_world_init(self.wb, _test_alloc_pages, _test_free_pages), Int32(0))
        self.draw(0.0)
        assert_true(self.wb.document.project.length > 0)
        self.command(CMD_PLAY_TOGGLE)

    def at[T: AnyType](self, offset: Int) -> Pointer[T, MutUntrackedOrigin]:
        return Pointer[T, MutUntrackedOrigin](unsafe_from_address=self.page + offset)

    def frame(self) -> Pointer[FrameState, MutUntrackedOrigin]:
        return self.at[FrameState](0)

    def game(self) -> Pointer[PlayerWorldState, MutUntrackedOrigin]:
        return Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(self.frame()[].world_state_ptr))

    def clock(mut self) -> Pointer[SimClock, MutUntrackedOrigin]:
        if self.player:
            return Pointer(to=self.game()[].clock).unsafe_origin_cast[MutUntrackedOrigin]()
        return Pointer(to=self.wb.clock).unsafe_origin_cast[MutUntrackedOrigin]()

    def world(mut self) -> Pointer[World, MutUntrackedOrigin]:
        if self.player:
            return Pointer(to=self.game()[].ecs).unsafe_origin_cast[MutUntrackedOrigin]()
        return Pointer(to=self.wb.ecs).unsafe_origin_cast[MutUntrackedOrigin]()

    def physics(mut self) -> Pointer[PhysicsWorld, MutUntrackedOrigin]:
        if self.player:
            return Pointer(to=self.game()[].physics).unsafe_origin_cast[MutUntrackedOrigin]()
        return Pointer(to=self.wb.physics).unsafe_origin_cast[MutUntrackedOrigin]()

    def skin(mut self) -> Pointer[SkinRuntime, MutUntrackedOrigin]:
        if self.player:
            return Pointer(to=self.game()[].skin).unsafe_origin_cast[MutUntrackedOrigin]()
        return Pointer(to=self.wb.skin).unsafe_origin_cast[MutUntrackedOrigin]()

    def voices(mut self) -> Int:
        if self.player:
            return self.game()[].audio.foley.value()[].bank.active_voices()
        return self.wb.audio.foley.value()[].bank.active_voices()

    def hash(mut self) -> UInt64:
        return sim_state_hash(self.world()[], self.physics()[], self.skin()[], self.clock()[].ticks)

    def tally(mut self) -> Tally:
        var hero = ecs_resolve_role(self.world()[], ROLE_MOVE)
        return self.world()[].get[Tally](Entity.from_raw(hero)).value()

    def command(mut self, kind: UInt16) raises:
        var cmd = EditorCommand.make(kind)
        assert_true(editor_dispatch_command(self.wb, self.frame()[], cmd, _test_alloc_pages, _test_free_pages).ok)

    def send(self, kind: UInt32, code: UInt32 = 0, x: Float32 = 0.0, y: Float32 = 0.0):
        """Adds an event to the next frame."""
        ref f = self.frame()[]
        self.at[InputEvent](1024)[unsafe_offset=Int(f.input_count)] = InputEvent(kind, code, x, y)
        f.input_events_ptr = UInt64(self.page + 1024)
        f.input_count += 1

    def draw(mut self, seconds: Float32) raises:
        ref f = self.frame()[]
        f.dt_seconds = seconds
        if self.player:
            assert_equal(malphas_tick(self.at[HostTable](512)), Int32(0))
        else:
            var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
            f.ui_primitive_count = step_workbench_world(
                self.wb, f, self.at[VkCaps](256)[], prims, 16384, _test_alloc_pages, _test_free_pages, None, False
            )
        f.frame_index += 1
        f.input_count = 0
        if self.uploads:
            f.ui_atlas_dirty = 0

    def run(mut self, frames: Int, seconds: Float32) raises:
        for _ in range(frames):
            self.draw(seconds)

    def place_of(self, entity: UInt32) raises -> Vec3f:
        """Where the upload ring of the last frame puts an entity."""
        var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(self.frame()[].upload_ring_ptr))
        for i in range(Int(self.frame()[].dirty_packet_count)):
            var packet = ring[unsafe_offset=i]
            if packet.entity_id == entity:
                return Vec3f(packet.c3x, packet.c3y, packet.c3z)
        raise Error("The frame has no packet of the entity")

    def close(mut self) raises:
        if self.player:
            malphas_shutdown(self.at[HostTable](512))
        else:
            skin_runtime_release(self.wb.skin, self.frame()[], _test_free_pages)
            editor_world_destroy(self.wb, _test_free_pages)
        _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=self.page), 4096)


def _use(mut pio: ProjectIo, project: SystemsTick):
    var function = project
    pio.tick = Pointer(to=function).unsafe_bitcast[UInt64]()[]
    keep(pio)


comptime BOX: UInt32 = 2  # The tilted box of `_author_tick_scene`


def check_rates(mut pio: ProjectIo, stage: Stage, bursts: UInt64, mock: Int) raises:
    """Oracle 4: 600 ticks at 30, 60 and 144 FPS, in Play without threads and in the Player with 8."""
    _use(pio, _drive)
    ref dust = Pointer[List[ParticleEmitter], MutUntrackedOrigin](unsafe_from_address=Int(bursts))[]
    var expected = List[UInt64]()
    var expected_bursts = 0
    for player in [False, True]:
        for fps in [30, 60, 144]:
            dust.clear()
            _u32p(mock, OFF_MORPH_CALLS)[] = 0
            var rig = Rig(stage, player)
            # The input for tick 10m comes in a frame without ticks at 144 FPS, two before the one that reads it.
            var lead = 2 if fps == 144 else 0
            var notes = List[UInt64]()
            for frame in range(10 * fps):
                var m = (frame + lead) * 6 // fps
                if (frame + lead) * 6 % fps == 0 and m > 0:
                    rig.send(EVENT_KEY if m % 2 == 1 else EVENT_KEY_UP, INPUT_KEY_SPACE)
                    rig.send(EVENT_POINTER_DELTA, 0, 3.0, 0.0)
                    if m % 2 == 1:
                        rig.send(EVENT_KEY if m % 4 == 1 else EVENT_KEY_UP, UInt32(ord("D")))
                rig.draw(Float32(1.0) / Float32(fps))
                if (frame + 1) * 60 % fps != 0:
                    continue
                var tick = (frame + 1) * 60 // fps
                if tick == 100 or tick == 300 or tick == 600:
                    assert_equal(rig.clock()[].ticks, UInt64(tick))
                    notes.append(rig.hash())
                if tick == 100 or tick == 310:
                    assert_equal(_graph_at(rig.skin()[], 0)[].fsm.current_state, 1 if tick == 100 else 0)
            if len(expected) == 0:
                expected = notes.copy()
                expected_bursts = len(dust)
            assert_equal(len(dust), expected_bursts)
            # The weights of the scene and the change of tick 300
            assert_equal((_u32p(mock, OFF_MORPH_CALLS)[], _f32p(mock, OFF_MORPH_W)[unsafe_offset=1]), (UInt32(2), Float32(1.5)))
            for i in range(3):
                assert_equal(notes[i], expected[i], String("fps ", fps, " note ", i))
            var tally = rig.tally()
            assert_equal((tally.jumps, tally.releases, tally.motion), (UInt32(30), UInt32(29), Float32(177)))
            assert_true(rig.voices() > 0 and len(dust) > 0)
            assert_true(rig.physics()[].stats.sleeping_count > 0)
            var turn = rig.world()[].get[LocalRotation](Entity.from_raw(UInt64(BOX))).value()
            assert_true(abs(turn.x / turn.w - 0.2) > 0.01)
            rig.close()


def _state_notes(mut rig: Rig, fps: Int) raises -> List[UInt64]:
    """The hash of the game, then that of its entities, after ticks 1, 60 and 120 with the jump key held."""
    rig.send(EVENT_KEY, INPUT_KEY_SPACE)
    var notes = List[UInt64]()
    for tick in [1, 60, 120]:
        if tick < 120:
            rig.draw(FIXED_DT)  # Twice, so that 30 FPS goes on from tick 2 and stops at 60 and 120
        while rig.clock()[].ticks < UInt64(tick):
            rig.draw(Float32(1.0) / Float32(fps))
        assert_equal(rig.clock()[].ticks, UInt64(tick))
        notes.append(rig.hash())
        notes.append(ecs_world_state_hash_fnv64(rig.world()[]))
    return notes^


def check_project_state(mut pio: ProjectIo, stage: Stage) raises:
    """A state that owns memory is the same in Play, a second Play, the Player and the Player after R, and each of those
    ends destroys it once."""
    var expected = List[UInt64]()
    for player in [False, True]:
        for fps in [30, 60, 144]:
            _use(pio, _save_same)
            _ended()[] = 0
            var rig = Rig(stage, player)
            for session in range(2):
                if session == 1 and player:
                    rig.send(EVENT_KEY, UInt32(ord("R")))  # The next frame restarts and runs tick 1.
                elif session == 1:
                    rig.command(CMD_PLAY_STOP)
                    assert_equal(_ended()[], UInt64(1))
                    rig.command(CMD_PLAY_TOGGLE)
                var notes = _state_notes(rig, fps)
                if len(expected) == 0:
                    expected = notes.copy()
                for i in range(6):
                    assert_equal(notes[i], expected[i], String("player ", player, " fps ", fps, " session ", session, " note ", i))
                assert_equal(_ended()[], UInt64(session))
            rig.close()
            assert_equal(_ended()[], UInt64(2))

    # Another state in the Player from tick 60 on, while the entities still agree
    _use(pio, _save_more)
    var rig = Rig(stage, True)
    var notes = _state_notes(rig, 60)
    for i in range(6):
        assert_equal(notes[i] == expected[i], i % 2 == 1 or i == 0, String("note ", i))
    rig.close()


def check_clip_queue(mut pio: ProjectIo, stage: Stage) raises:
    """Oracle 4: each tick has the whole queue, however many run in a frame, and each missing file is logged once."""
    _use(pio, _sing)
    var expected = List[UInt64]()
    for player in [False, True]:
        for frames in [20, 300]:
            _logged()[] = 0
            var rig = Rig(stage, player)
            var seconds = Float32(5.0) / Float32(frames)
            rig.draw(seconds)
            if player and frames == 20:
                assert_equal(rig.clock()[].failed_clip_count, 0)
                assert_equal(_logged()[], UInt64(4))  # The reason and the path of two files
            rig.run(frames - 1, seconds)
            var notes: List[UInt64] = [rig.hash()]
            rig.run(frames, seconds)
            notes.append(rig.hash())
            assert_equal(rig.clock()[].ticks, UInt64(600))
            assert_equal(rig.tally().refused, UInt32(0))
            if player:
                assert_equal(_logged()[], UInt64(4))
            if len(expected) == 0:
                expected = notes.copy()
            assert_equal((notes[0], notes[1]), (expected[0], expected[1]))
            rig.close()
    _use(pio, _shout)
    for frames in [4, 60]:
        var rig = Rig(stage, True)
        rig.run(frames, Float32(1.0) / Float32(frames))
        assert_equal((rig.tally().ticks, rig.tally().refused), (UInt32(60), UInt32(60)))
        rig.close()
    _logged()[] = 0


def check_input(mut pio: ProjectIo, stage: Stage) raises:
    """Oracle 5: one tick reads each press, and none reads what a pause, a text field or a camera drag took."""
    _use(pio, _drive)
    for player in [False, True]:
        for fps in [30, 60, 144]:
            var rig = Rig(stage, player)
            var cycle = 24 if fps == 144 else fps // 6
            for frame in range(40 * cycle):
                var at = frame % cycle
                if at == (22 if fps == 144 else 0):
                    rig.send(EVENT_KEY, INPUT_KEY_SPACE)
                    rig.send(EVENT_POINTER_DELTA, 0, 3.0, 0.0)
                if at == (23 if fps == 144 else 0):  # At 144 FPS neither of the two frames runs a tick.
                    rig.send(EVENT_KEY_UP, INPUT_KEY_SPACE)
                rig.draw(Float32(1.0) / Float32(fps))
            rig.draw(Float32(1.0 / 60.0))
            var tally = rig.tally()
            assert_equal((tally.jumps, tally.held, tally.motion), (UInt32(40), UInt32(0), Float32(120)))
            rig.close()

    comptime SECONDS: Float32 = 1.0 / 144.0
    for taken_by in range(3):  # A pause, a text field, a camera drag
        var rig = Rig(stage, False)
        rig.send(EVENT_KEY, UInt32(ord("J")))
        rig.run(22, SECONDS)
        var ticks = rig.clock()[].ticks
        rig.send(EVENT_KEY, UInt32(ord("Q")))
        rig.send(EVENT_POINTER_DELTA, 0, 50.0, 0.0)
        rig.send(EVENT_POINTER_SCROLL, 0, 0.0, 1.0)
        rig.draw(SECONDS)
        assert_equal(rig.clock()[].ticks, ticks)
        if taken_by == 0:
            rig.command(CMD_PLAY_TOGGLE)
            rig.draw(SECONDS)
            rig.command(CMD_PLAY_TOGGLE)
        elif taken_by == 1:
            rig.wb.cmd_palette_open = 1  # Its search field has the keyboard.
            rig.run(4, SECONDS)
            rig.wb.cmd_palette_open = 0
        else:
            ref f = rig.frame()[]
            var x = Float32(f.vp_x) + Float32(f.vp_w) * 0.5
            var y = Float32(f.vp_y) + Float32(f.vp_h) * 0.4
            rig.send(EVENT_POINTER_BTN, MOUSE_RIGHT, x, y)
            rig.draw(SECONDS)
            assert_true(rig.wb.vp_drag_mode != ViewportDrag.none)
            rig.send(EVENT_POINTER_BTN, MOUSE_RIGHT | MOUSE_RELEASE_BIT, x, y)
        rig.run(12, SECONDS)
        var tally = rig.tally()
        assert_true(rig.clock()[].ticks > ticks + 2)
        assert_equal((tally.jumps, tally.releases), (UInt32(1), UInt32(1)), String("taken by ", taken_by))
        assert_equal((tally.sprints, tally.sprint_releases), (UInt32(0), UInt32(0)), String("taken by ", taken_by))
        assert_equal((tally.motion, tally.scroll), (Float32(0), Float32(0)), String("taken by ", taken_by))
        rig.close()

    # The 0.12 s in which a landing still takes a press pass while a text field has the keyboard.
    for fps in [60, 144]:
        var rig = Rig(stage, False)
        rig.send(EVENT_KEY, INPUT_KEY_SPACE)
        rig.run(fps // 30, Float32(1.0) / Float32(fps))
        assert_equal(rig.clock()[].ticks, UInt64(2))
        assert_true(rig.wb.play_keys.action_buffered(GAMEPLAY_ACTION_JUMP))
        rig.wb.cmd_palette_open = 1
        rig.run(fps // 5, Float32(1.0) / Float32(fps))
        assert_true(not rig.wb.play_keys.action_buffered(GAMEPLAY_ACTION_JUMP), String("fps ", fps))
        rig.close()


def _click(mut rig: Rig, fps: Int, x: Float32, y: Float32) raises:
    """A press and a release in consecutive frames. At 144 FPS both fall between two ticks."""
    var seconds = Float32(1.0) / Float32(fps)
    rig.send(EVENT_POINTER_MOV, 0, x, y)
    var ticks = rig.clock()[].ticks
    while rig.clock()[].ticks == ticks:
        rig.draw(seconds)
    rig.send(EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
    rig.draw(seconds)
    rig.send(EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)
    rig.run(fps // 15, seconds)


def _tap(mut rig: Rig, fps: Int, down: UInt32, up: UInt32, code: UInt32, x: Float32 = 0.0, rest: Float32 = 0.0) raises:
    """An event that presses, and another one that releases once a tick has read the first."""
    rig.send(down, code, x, 0.0)
    rig.run(fps // 15, Float32(1.0) / Float32(fps))
    rig.send(up, code, rest, 0.0)
    rig.run(fps // 15, Float32(1.0) / Float32(fps))


def _picked(mut rig: Rig) raises -> List[UInt32]:
    var found = rig.world()[].resource[Picks]()
    var ids = List[UInt32]()
    for i in range(found.value().get().count):
        ids.append(found.value().get().ids[i])
    return ids^


def check_hud_buttons(mut pio: ProjectIo, stage: Stage) raises:
    """Pointer, keyboard and gamepad choose the same buttons in Play and in the Player, at any frame rate."""
    # Clicks. Enter, Tab, Shift+Tab, Down and Up. D-pad, stick and A. A held Enter
    var expected: List[UInt32] = [1, 3, 3, 1, 3, 1, 3, 1, 3, 1, 1]
    var width = UInt32(0)
    var height = UInt32(0)
    for captured in [False, True]:
        for player in [False, True]:
            for fps in [30, 60, 144]:
                if captured:
                    _use(pio, _offer_captured)
                else:
                    _use(pio, _offer_free)
                var note = String("captured ", captured, " player ", player, " fps ", fps)
                var rig = Rig(stage, player)
                if player:  # A HUD of the size that Play has
                    rig.frame()[].fb_width = width
                    rig.frame()[].fb_height = height
                rig.run(fps // 15, Float32(1.0) / Float32(fps))
                width = rig.frame()[].vp_w
                height = rig.frame()[].vp_h
                var x = Float32(rig.frame()[].vp_x) + Float32(width) * 0.5
                var y = Float32(rig.frame()[].vp_y) + Float32(height) * 0.5
                assert_equal(rig.frame()[].vp_x > 0, not player)

                for row in [Float32(-1.0), Float32(0.0), Float32(1.0)]:
                    _click(rig, fps, x, y + row * BUTTON_STEP)
                if captured:
                    assert_equal(len(_picked(rig)), 0, note)
                    rig.close()
                    continue
                _click(rig, fps, x, Float32(rig.frame()[].vp_y) - 2.0)  # The top bar of Workbench

                if not player:
                    rig.wb.tree_keyboard = True
                _tap(rig, fps, EVENT_KEY, EVENT_KEY_UP, KEY_ENTER)
                var steps: List[UInt32] = [KEY_TAB, KEY_TAB, KEY_DOWN, KEY_UP]
                for i in range(4):
                    rig.frame()[].key_modifiers = MOD_SHIFT if i == 1 else UInt32(0)
                    _tap(rig, fps, EVENT_KEY, EVENT_KEY_UP, steps[i])
                    rig.frame()[].key_modifiers = 0
                    _tap(rig, fps, EVENT_KEY, EVENT_KEY_UP, KEY_ENTER)

                _tap(rig, fps, EVENT_GAMEPAD_BTN, EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_DOWN, 1.0)
                _tap(rig, fps, EVENT_GAMEPAD_BTN, EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1.0)
                _tap(rig, fps, EVENT_GAMEPAD_AXIS, EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LY, 1.0)
                _tap(rig, fps, EVENT_GAMEPAD_BTN, EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1.0)
                _tap(rig, fps, EVENT_GAMEPAD_BTN, EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_UP, 1.0)
                _tap(rig, fps, EVENT_GAMEPAD_BTN, EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1.0)

                rig.send(EVENT_KEY, KEY_ENTER)  # A held key repeats its press without a release.
                for _ in range(10):
                    rig.draw(Float32(1.0) / Float32(fps))
                    rig.send(EVENT_KEY, KEY_ENTER)
                rig.run(fps // 15, Float32(1.0) / Float32(fps))

                var picked = _picked(rig)
                assert_equal(len(picked), len(expected), note)
                for i in range(len(expected)):
                    assert_equal(picked[i], expected[i], String(note, " pick ", i))
                ref overlay = sim_hud(rig.world()[]).value()[]
                assert_equal((overlay.width, overlay.height), (Float32(width), Float32(height)), note)
                assert_equal((overlay.focus.focused, overlay.count), (UInt32(1), 13), note)  # Three fills, a frame, six letters
                if not player:
                    assert_equal(rig.wb.mode, EDITOR_MODE_PLAY)
                rig.close()


def _read_without_atlas(
    path: Pointer[UInt8, ImmAnyOrigin],
    out_buf: OpaquePointer[MutUntrackedOrigin],
    cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var name = String("ui_atlas.mui\0")
    var found = external_call["strstr", Int](path, name.as_bytes().unsafe_ptr())
    keep(name)
    if found != 0:
        out_size[] = 0
        return -1
    return _posix_read_file(path, out_buf, cap, out_size)


def _letters(rig: Rig) -> List[UIPrimitive]:
    """What the labels of `_offer` became, from the corner of the view."""
    ref f = rig.frame()[]
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var color = rgba8(214, 226, 255)
    var found = List[UIPrimitive]()
    for i in range(Int(f.ui_primitive_count)):
        var p = prims[unsafe_offset=i]
        if (p.fg_rgba8 if p.kind == UI_KIND_GLYPH_MTSDF else p.bg_rgba8) != color:
            continue
        p.x0 -= Float32(f.vp_x); p.x1 -= Float32(f.vp_x)
        p.y0 -= Float32(f.vp_y); p.y1 -= Float32(f.vp_y)
        found.append(p)
    return found^


def _live_bytes() -> UInt64:
    var tracker = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr())
    return tracker[unsafe_offset=2] - tracker[unsafe_offset=3]


def check_hud_letters(mut pio: ProjectIo, stage: Stage) raises:
    """Play and the Player draw the same letters, from the font atlas or, without the file, from the 5x7 cells."""
    comptime ATLAS_BYTES: UInt64 = 1024 * 1024 * 4
    _use(pio, _offer_free)
    for has_atlas in [True, False]:
        if not has_atlas:
            pio.base.read_file_fn = _read_without_atlas
            keep(pio)
        var play = Rig(stage, False)
        play.run(2, FIXED_DT)
        var expected = _letters(play)
        var width = play.frame()[].vp_w
        var height = play.frame()[].vp_h
        play.close()
        _logged()[] = 0
        var rig = Rig(stage, True)
        rig.frame()[].fb_width = width
        rig.frame()[].fb_height = height
        for frame in range(3):  # The atlas on offer, then the copied one
            rig.draw(FIXED_DT)
            var shown = _letters(rig)
            assert_equal(len(shown), len(expected))
            assert_equal(len(shown) == 6, has_atlas)  # GO on three buttons
            for i in range(len(shown)):
                assert_equal((shown[i].kind, shown[i].glyph_or_tex_id), (expected[i].kind, expected[i].glyph_or_tex_id))
                assert_almost_equal(shown[i].x0, expected[i].x0, atol=1e-3)
                assert_almost_equal(shown[i].y0, expected[i].y0, atol=1e-3)
                assert_almost_equal(shown[i].x1, expected[i].x1, atol=1e-3)
                assert_almost_equal(shown[i].y1, expected[i].y1, atol=1e-3)
            assert_equal(_logged()[], UInt64(Int(not has_atlas)), String("frame ", frame))
        rig.close()
    pio.base.read_file_fn = _posix_read_file
    _logged()[] = 0

    # The pages wait for a host that has not copied them. They go in the first tick after it, or at shutdown.
    for uploads in [True, False]:
        var before = _live_bytes()
        var rig = Rig(stage, True, uploads=False)
        rig.draw(FIXED_DT)
        assert_equal(len(_letters(rig)), 6)
        rig.draw(0.0)
        assert_true(len(_letters(rig)) > 6)
        var held = _live_bytes()
        if uploads:
            rig.frame()[].ui_atlas_dirty = 0
            rig.draw(0.0)
            assert_equal(held - _live_bytes(), ATLAS_BYTES)
            assert_equal(rig.frame()[].ui_atlas_rgba_ptr, UInt64(0))
            assert_equal(len(_letters(rig)), 6)
        rig.close()
        assert_equal(_live_bytes(), before)


def check_hosts_blend(mut pio: ProjectIo, stage: Stage) raises:
    """Oracle 6: at 120 FPS both hosts show the falling box halfway, then where the tick left it."""
    _use(pio, _drive)
    for player in [False, True]:
        var rig = Rig(stage, player)
        rig.run(2, Float32(1.0 / 120.0))
        var before = ecs_get_telemetry(rig.world()[].raw(), UInt64(BOX)).world_y
        rig.draw(Float32(1.0 / 120.0))
        var after = ecs_get_telemetry(rig.world()[].raw(), UInt64(BOX)).world_y
        assert_true(after < before)
        assert_equal((rig.clock()[].ticks, rig.clock()[].alpha()), (UInt64(2), Float32(0.5)))
        assert_almost_equal(rig.place_of(BOX).y, (before + after) * 0.5, atol=1e-5)
        var hash = rig.hash()
        rig.draw(Float32(1.0 / 120.0))
        assert_equal((rig.clock()[].ticks, rig.clock()[].alpha()), (UInt64(2), Float32(1.0)))
        assert_equal(rig.place_of(BOX).y, after)
        assert_equal(rig.hash(), hash)
        rig.close()


def check_clock(mut pio: ProjectIo, stage: Stage) raises:
    """Oracle 7: which ticks a frame runs, and what stops them."""
    _use(pio, _drive)
    var infinite = Float32(1.0) / Float32(0.0)
    var expected = UInt64(0)
    for player in [False, True]:
        var rig = Rig(stage, player)
        for frame in range(600):
            rig.draw(Float32(1.0 / 60.0) + (Float32(0.0003) if frame % 2 == 0 else Float32(-0.0003)))
            assert_equal(rig.clock()[].ticks, UInt64(frame + 1))
        for seconds in [Float32(0.0), Float32(-1.0), infinite - infinite]:
            rig.draw(seconds)
            assert_equal(rig.clock()[].ticks, UInt64(600))
        pio.generation += 1
        keep(pio)
        rig.draw(FIXED_DT)
        assert_equal(rig.clock()[].ticks, UInt64(601))
        rig.close()

        for seconds in [FIXED_DT, Float32(2.0), infinite]:
            rig = Rig(stage, player)
            rig.run(15 if seconds == FIXED_DT else 1, seconds)
            assert_equal(rig.clock()[].ticks, UInt64(15))
            if expected == 0:
                expected = rig.hash()
            assert_equal(rig.hash(), expected)
            rig.close()

    var played = Rig(stage, False)
    played.run(60, FIXED_DT)
    var hash = played.hash()
    played.command(CMD_PLAY_TOGGLE)
    played.run(100, FIXED_DT)
    assert_equal(played.hash(), hash)
    played.close()
    for fps in [144, 30]:
        var stepped = Rig(stage, False)
        stepped.command(CMD_PLAY_TOGGLE)
        stepped.wb.pie_steps = 60
        stepped.run(70, Float32(1.0) / Float32(fps))
        assert_equal(stepped.clock()[].ticks, UInt64(60))
        assert_equal(stepped.hash(), hash)
        stepped.close()

    _use(pio, _halt)
    expected = 0
    for player in [False, True]:
        for fps in [30, 60, 144]:  # At 30 FPS, tick 51 is the first of its frame.
            var rig = Rig(stage, player)
            rig.run(2 * fps, Float32(1.0) / Float32(fps))
            assert_equal(rig.clock()[].ticks, UInt64(51))
            assert_equal((rig.clock()[].debt, rig.clock()[].alpha()), (Float64(0.0), Float32(1.0)))
            if expected == 0:
                expected = rig.hash()
            assert_equal(rig.hash(), expected)
            rig.close()

    # Space in the built-in scene.
    var rig = Rig(stage, True, has_project=False)
    rig.run(3, Float32(1.0 / 144.0))
    assert_true(rig.clock()[].alpha() < 1.0)
    assert_true(skin_runtime_get_slot(rig.skin()[], 0).pose_dirty != 0)
    rig.send(EVENT_KEY, INPUT_KEY_SPACE)
    rig.draw(Float32(1.0 / 144.0))
    assert_equal((rig.clock()[].debt, rig.clock()[].alpha()), (Float64(0.0), Float32(1.0)))
    assert_equal(skin_runtime_get_slot(rig.skin()[], 0).pose_dirty, UInt32(0))
    rig.close()

    # R in a frame that runs no tick shows the authored world.
    _use(pio, _drive)
    rig = Rig(stage, True)
    rig.run(30, FIXED_DT)
    assert_true(ecs_get_telemetry(rig.world()[].raw(), UInt64(BOX)).world_y < 2.5)
    rig.clock()[].refused = True
    rig.send(EVENT_KEY, UInt32(ord("R")))
    rig.draw(0.0)
    assert_equal((rig.clock()[].ticks, rig.clock()[].refused), (UInt64(0), False))
    assert_equal(rig.frame()[].dirty_packet_count, rig.frame()[].active_entity_count)
    assert_equal(rig.place_of(BOX).y, Float32(3))
    rig.close()


def _packet(ring: UInt64, index: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """The 20 words of a packet, 80 bytes after those of the one before."""
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(ring) + index * 80)


def _show(mut world: World, mut blend: PoseBlend, mut frame: FrameState, alpha: Float32) raises -> Int:
    """Draws a frame between ticks and checks that nothing was written after its last packet."""
    for i in range(Int(RING_BYTES) // 4):
        _packet(frame.upload_ring_ptr, 0)[unsafe_offset=i] = GUARD
    rhi_sync_scene(world, frame, 100.0, 100.0, blend, alpha, SceneView.game)
    var count = Int(frame.dirty_packet_count)
    for i in range(20):
        assert_equal(_packet(frame.upload_ring_ptr, count)[unsafe_offset=i], GUARD)
    return count


def _shown(frame: FrameState, entity: UInt64) raises -> DirtyXformPacket:
    for i in range(Int(frame.dirty_packet_count)):
        var packet = _packet(frame.upload_ring_ptr, i).unsafe_bitcast[DirtyXformPacket]()[]
        if packet.entity_id == entity_index(entity):
            return packet
    raise Error("The frame has no packet of the entity")


def _tick(mut world: World, mut blend: PoseBlend):
    _ = scene_step_simulation(world, FIXED_DT, 1, None, False)
    rhi_keep_poses(world, blend)


def check_blend(stage: Stage) raises:
    """Oracle 6: the packets of a frame at alpha 0.5 and at 1."""
    var world = World.empty()
    assert_equal(scene_world_init(world, _test_alloc_pages, 1, 4096, _test_free_pages), Int32(0))
    var cids = rhi_register_scene_components(world, _test_alloc_pages, _test_free_pages)
    var blend = PoseBlend()
    assert_true(blend.reserve(_test_alloc_pages))
    var frame = _make_empty_frame()
    frame.upload_ring_ptr = stage.ring
    frame.upload_ring_capacity = UInt32(RING_PACKETS)
    frame.camera_gpu_ptr = stage.camera
    ref camera = Pointer[CameraDataGPU, MutUntrackedOrigin](unsafe_from_address=Int(stage.camera))[]
    var solid = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    var ids = List[UInt64]()
    for i in range(3):
        ids.append(ecs_spawn_archetype(
            world.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, 0, Float32(i) * 5, 0, 0,
            material_id=UInt32(i + 1), mesh_asset_id=UInt32(i),
        ))

    # Three moving objects. The first tick has no earlier pose to blend with.
    for tick in range(2):
        for i in range(3):
            ecs_set_local_pos(world.raw_mut(), ids[i], Float32(i) * 5 + Float32(tick), 0, 0)
        _tick(world, blend)
        assert_true(world.raw().last_flushed_tiles > 0)
        for alpha in [Float32(0.5), Float32(1.0)]:
            assert_equal(_show(world, blend, frame, alpha), 3)
            for i in range(3):
                var words = _packet(stage.ring, i)
                assert_equal((words[unsafe_offset=16], words[unsafe_offset=17]), (UInt32(i), UInt32(i)))
                assert_equal((words[unsafe_offset=18], words[unsafe_offset=19]), (UInt32(i + 1), entity_index(ids[i])))
                var x = Float32(i) * 5 + Float32(tick) * (alpha if tick == 1 else Float32(1.0))
                assert_almost_equal(words.unsafe_bitcast[Float32]()[unsafe_offset=9], x, atol=1e-5)
                var kept = Pointer(to=blend.entries.value()[unsafe_offset=Int(entity_index(ids[i]))].after)
                for word in range(20 if alpha == 1.0 else 0):
                    assert_equal(words[unsafe_offset=word], kept.unsafe_bitcast[UInt32]()[unsafe_offset=word])
        assert_equal(_show(world, blend, frame, 1.0), 0)
    _tick(world, blend)
    assert_equal(world.raw().last_flushed_tiles, UInt32(0))

    # From 170 to -170 degrees the short way is through 180. A mirrored object turns too, and a jump is not blended.
    comptime DEGREE: Float32 = 0.017453292
    set_scale(world, Entity.from_raw(ids[1]), Vec3f(-1.0, 1.0, 1.0))
    for degrees in [Float32(170), Float32(190)]:
        for i in range(2):
            var turn = Quat.from_yaw((degrees if i == 0 else degrees - 170) * DEGREE)
            assert_true(ecs_set_rotation(world.raw_mut(), _test_alloc_pages, _test_free_pages, ids[i], turn))
        ecs_set_local_pos(world.raw_mut(), ids[2], degrees, 0, 0)
        _tick(world, blend)
    _ = _show(world, blend, frame, 0.5)
    var half = _shown(frame, ids[0])
    assert_almost_equal(half.c0x, Float32(-1), atol=1e-5)
    assert_almost_equal(half.c0z, Float32(0), atol=1e-5)
    assert_almost_equal(half.c2z, Float32(-1), atol=1e-5)
    half = _shown(frame, ids[1])
    assert_almost_equal(half.c0x, -cos(10 * DEGREE), atol=1e-5)
    assert_almost_equal(half.c0z, sin(10 * DEGREE), atol=1e-5)
    assert_almost_equal(half.c2z, cos(10 * DEGREE), atol=1e-5)
    assert_equal(_shown(frame, ids[2]).c3x, Float32(190))

    # An axis without length has no turn, so a scale to 0 and back shows the pose of the tick.
    for size in [Float32(0), Float32(1)]:
        set_scale(world, Entity.from_raw(ids[2]), Vec3f(1.0, size, 1.0))
        _tick(world, blend)
        _ = _show(world, blend, frame, 0.5)
        assert_equal((_shown(frame, ids[2]).c0x, _shown(frame, ids[2]).c1y), (Float32(1), size))

    # A new entity with the index and the GPU slot of one that died in the tick shows its own pose.
    var dead = ids[2]
    assert_true(ecs_despawn(world.raw_mut(), dead))
    ids[2] = ecs_spawn_archetype(world.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, 0, 188, 0, 0)
    assert_equal(entity_index(ids[2]), entity_index(dead))
    assert_true(entity_generation(ids[2]) != entity_generation(dead))
    ecs_set_local_pos(world.raw_mut(), ids[0], 2, 0, 0)
    _tick(world, blend)
    _ = _show(world, blend, frame, 0.5)
    assert_equal((_shown(frame, ids[2]).c3x, _shown(frame, ids[2]).gpu_slot), (Float32(188), UInt32(2)))

    # The object with the last slot takes the one of an object that goes, and still lies halfway. The one that goes was
    # shown on its way, so its pose is still listed, but the slot is no longer its own.
    ecs_set_local_pos(world.raw_mut(), ids[2], 189, 0, 0)
    ecs_set_local_pos(world.raw_mut(), ids[1], 6, 1, 0)
    assert_true(ecs_despawn(world.raw_mut(), ids[0]))
    _tick(world, blend)
    assert_equal(_show(world, blend, frame, 0.5), 2)
    assert_almost_equal(_shown(frame, ids[2]).c3x, Float32(188.5), atol=1e-4)
    assert_equal((_shown(frame, ids[2]).gpu_slot, _shown(frame, ids[1]).gpu_slot), (UInt32(0), UInt32(1)))

    # One that moved in the last tick and goes before the frame is not shown in a slot that is no longer its own.
    var gone = ecs_spawn_archetype(world.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, 0, 0, 9, 0)
    _tick(world, blend)
    assert_true(ecs_despawn(world.raw_mut(), gone))
    _ = _show(world, blend, frame, 0.5)
    for i in range(Int(frame.dirty_packet_count)):
        assert_true(_packet(stage.ring, i)[unsafe_offset=19] != entity_index(gone))

    # The camera of the scene blends, and so does an orbit that the project leads with. One that the user moved does not.
    var eye = ecs_spawn_primitive(world, cids, PRIM_CAMERA, 0.0, 1.0, 9.0, _test_alloc_pages, _test_free_pages)
    _tick(world, blend)
    ecs_set_local_pos(world.raw_mut(), eye, 0, 1, 10)
    _tick(world, blend)
    for alpha in [Float32(0.5), Float32(1.0)]:
        _ = _show(world, blend, frame, alpha)
        assert_almost_equal(camera.cam_local_z, 9 + alpha, atol=1e-5)
    # Another camera that takes over 1 m away cuts.
    _ = ecs_spawn_primitive(world, cids, PRIM_CAMERA, 0.0, 1.0, 11.0, _test_alloc_pages, _test_free_pages)
    assert_true(ecs_despawn(world.raw_mut(), eye))
    _tick(world, blend)
    _ = _show(world, blend, frame, 0.5)
    assert_almost_equal(camera.cam_local_z, Float32(11), atol=1e-5)
    for x in range(2):
        scene_set_camera(world, 0.0, 0.0, 5.0, Float32(x), 0.0, 0.0)
        _tick(world, blend)
    _ = _show(world, blend, frame, 0.5)
    assert_almost_equal(camera.cam_local_x, Float32(0.5), atol=1e-5)
    scene_set_camera(world, 0.0, 0.0, 5.0, 2.0, 0.0, 0.0)
    _ = _show(world, blend, frame, 0.5)
    assert_almost_equal(camera.cam_local_x, Float32(2), atol=1e-5)

    # A full world. `_show` checks the words after its last packet.
    var crowd = List[UInt64]()
    for i in range(4000):
        crowd.append(ecs_spawn_archetype(
            world.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, 0, Float32(i), 5, 0))
    _tick(world, blend)
    for i in range(4000):
        ecs_set_local_pos(world.raw_mut(), crowd[i], Float32(i), 6, 0)
    _tick(world, blend)
    # The resting `ids[2]` is in a tile with the first of them. `ids[1]` has a basis, so it is in another archetype.
    assert_equal(_show(world, blend, frame, 0.5), 4001)
    for i in range(0, 4000, 333):
        assert_almost_equal(_shown(frame, crowd[i]).c3y, Float32(5.5), atol=1e-5)
    blend.release(_test_free_pages)
    world^.destroy()


def _clip_time(mock: Int) -> Float32:
    """The time of the clip that the last palette shows. Joint 1 turns 90 degrees in 1 s, by a normalized lerp."""
    var rows = _f32p(mock, OFF_ROWS)
    var turn = abs(atan2(rows[unsafe_offset=16], rows[unsafe_offset=12]))
    var slope = sin(turn * 0.5) / cos(turn * 0.5)
    return slope / (Float32(0.70710678) + slope * Float32(0.29289322))


def check_skin_clocks() raises:
    """Oracle 6: the clocks of a skin at alpha 0.5, across an end, a transition, a loop seam and in a layer."""
    for scenario in range(3):  # A clip that ends, a state that begins, a layer
        var mock = _make_mock_state()
        if scenario == 0:
            Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=mock + OFF_CLIPS)[].looping = 0
        var tbl = 0
        var addr = 0
        var frame = _make_frame(mock, tbl, addr)
        var skin = SkinRuntime.empty()
        assert_equal(skin_runtime_sync(skin, frame, _test_alloc_pages, _test_free_pages), 1)
        if scenario == 1:
            skin_runtime_enable_fsm(skin, 0, True)
            for _ in range(20):
                skin_runtime_advance(skin, 0, FIXED_DT)
            skin_runtime_fsm_trigger(skin, 0, 1)
            skin_runtime_advance(skin, 0, FIXED_DT)
            # The palette has to show the clip alone, without the offset of the fade.
            _graph_at(skin, 0)[].fsm.inertia.reset()
            assert_equal(_graph_at(skin, 0)[].fsm.current_state, 1)
            assert_equal(skin_runtime_show(skin, frame, 0.5), 1)
            assert_almost_equal(_clip_time(mock), Float32(0), atol=1e-4)
        elif scenario == 2:
            skin_runtime_set_playback(skin, 0, 2.0, True)
            skin_runtime_set_layer(skin, 0, 1, 1, 1.0)
            _graph_at(skin, 0)[].layer.speed = 0.5
        for tick in range(1, 91):
            skin_runtime_advance(skin, 0, FIXED_DT)
            assert_equal(skin_runtime_show(skin, frame, 0.5), 1)
            var between = _clip_time(mock)
            assert_equal(skin_runtime_show(skin, frame, 1.0), 1)
            var end = _clip_time(mock)
            assert_equal(skin_runtime_show(skin, frame, 1.0), 0)
            if scenario == 0 and tick > 62:
                assert_equal(between, end)
            elif scenario != 0 or tick < 60:
                # Half a tick before the end of the tick, also where that is on the other side of the seam.
                var time = (Float32(tick) - 0.5) / 60.0
                assert_almost_equal(between, time - Float32(Int(time)), atol=2e-4, msg=String(scenario, " tick ", tick))
        skin_runtime_release(skin, frame, _test_free_pages)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 32)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))

    # The offset of a crossfade, against a skin that is half a tick behind. At tick 0 it is younger than the tick.
    var mock = _make_mock_state()
    var tbl = 0
    var addr = 0
    var frame = _make_frame(mock, tbl, addr)
    var skin = SkinRuntime.empty()
    var late = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(skin, frame, _test_alloc_pages, _test_free_pages), 1)
    assert_equal(skin_runtime_sync(late, frame, _test_alloc_pages, _test_free_pages), 1)
    for _ in range(20):
        skin_runtime_advance(skin, 0, FIXED_DT)
        skin_runtime_advance(late, 0, FIXED_DT)
    assert_true(skin_runtime_crossfade_clip(skin, 0, 1, 0.25))
    assert_true(skin_runtime_crossfade_clip(late, 0, 1, 0.25))
    var rows = _f32p(mock, OFF_ROWS)
    for tick in range(15):
        if tick > 0:
            skin_runtime_advance(skin, 0, FIXED_DT)
            skin_runtime_advance(late, 0, FIXED_DT * 0.5 if tick == 1 else FIXED_DT)
        assert_equal(skin_runtime_show(skin, frame, 0.5), 1)
        var between = List[Float32]()
        for i in range(24):
            between.append(rows[unsafe_offset=i])
        assert_equal(skin_runtime_show(late, frame, 1.0), 1)
        for i in range(24):
            assert_almost_equal(between[i], rows[unsafe_offset=i], atol=1e-5, msg=String("crossfade tick ", tick))
    skin_runtime_release(skin, frame, _test_free_pages)
    skin_runtime_release(late, frame, _test_free_pages)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))


def check_instance_packets(stage: Stage, mock: Int) raises:
    """An entity at rest is sent once when it gets an instance and once when it leaves it."""
    var world = World.empty()
    assert_equal(scene_world_init(world, _test_alloc_pages, 1, 64, _test_free_pages), Int32(0))
    var cid = rhi_register_scene_components(world, _test_alloc_pages, _test_free_pages).animator_cid
    var blend = PoseBlend()
    assert_true(blend.reserve(_test_alloc_pages))
    var frame = _make_empty_frame()
    frame.io_table_ptr = stage.project
    frame.upload_ring_ptr = stage.ring
    frame.upload_ring_capacity = UInt32(RING_PACKETS)
    frame.camera_gpu_ptr = stage.camera
    var skin = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(skin, frame, _test_alloc_pages, _test_free_pages), 1)
    # The others are in another archetype, so nothing in the world marks the tile of the first one.
    var ids = List[UInt64]()
    for step in range(4):
        _u32p(mock, OFF_TAKES)[] = UInt32(Int(step > 0))
        for i in range([2, 1, 0, 0][step]):
            var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | (UInt64(0) if step + i == 0 else COMP_HIERARCHY)
            ids.append(ecs_spawn_archetype(world.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, 0, 0, 0, 0))
            assert_true(ecs_set_typed(
                world.raw_mut(), _test_alloc_pages, _test_free_pages, ids[len(ids) - 1], cid, SceneAnimator.default(0)))
        if step > 1: assert_true(ecs_despawn(world.raw_mut(), ids.pop()))
        sim_sync_skins(world, skin, blend)
        _tick(world, blend)
        _ = _show(world, blend, frame, 1.0)
        # Refused, then taken with the third entity. Its death changes nothing, and that of the second leaves the slot.
        var packets = 0
        for i in range(Int(frame.dirty_packet_count)):
            var packet = _packet(stage.ring, i).unsafe_bitcast[DirtyXformPacket]()[]
            if packet.entity_id == entity_index(ids[0]):
                packets += 1
                assert_equal(packet.mesh_asset_id, UInt32(1984) if step == 1 else UInt32(0))
        assert_equal(packets, 0 if step == 2 else 1, String("step ", step))
        sim_sync_skins(world, skin, blend)
        _tick(world, blend)
        assert_equal(_show(world, blend, frame, 1.0), 0)
    skin_runtime_release(skin, frame, _test_free_pages)
    blend.release(_test_free_pages)
    world^.destroy()


def check_twins(mut pio: ProjectIo, scene: String, stage: Stage, mock: Int) raises:
    """Skins that share a mesh play the same in Play, the Player and without a host, also if the renderer has no room for
    their instances. `_shove` adds what `Changed` yields to the hash."""
    _author_tick_scene(pio, scene, 1.0, 0, twins=2)
    _use(pio, _shove)
    var hashes = List[UInt64]()
    for takes in [UInt32(1), UInt32(0)]:
        _u32p(mock, OFF_TAKES)[] = takes
        hashes.append(_hash_without_host(pio, scene, project_first=False))
        for player in [False, True]:
            var rig = Rig(stage, player)
            rig.run(100, FIXED_DT)
            assert_equal(rig.clock()[].ticks, UInt64(100))
            assert_equal(rig.clock()[].blend.posed[0] != 0, takes == 1)
            hashes.append(rig.hash())
            rig.close()
    for i in range(1, len(hashes)):
        assert_equal(hashes[i], hashes[0], String("run ", i))
    _u32p(mock, OFF_TAKES)[] = 0


def check_first_poses(mut pio: ProjectIo, scene: String, stage: Stage, mock: Int) raises:
    """The first frame of a game and of another scene shows the clip of each skin. A crossfade that starts in tick 0
    keeps its duration."""
    _author_tick_scene(pio, scene, 1.0, 0, twins=1)
    _use(pio, _shove)
    _u32p(mock, OFF_TAKES)[] = 1
    for player in [False, True]:
        var rig = Rig(stage, player)
        for scene_index in range(2):
            rig.draw(0.004 if scene_index == 0 else FIXED_DT)  # The first frame has less than a tick.
            assert_equal(rig.clock()[].ticks, UInt64(1 - scene_index))
            ref skin = rig.skin()[]
            var walker = skin_runtime_posed(skin)[0]
            assert_true(walker != 0)
            assert_equal(skin_runtime_get_slot(skin, 0).active_clip, UInt32(1))  # The twin drives the slot
            assert_equal(skin_runtime_get_slot(skin, SKIN_RUNTIME_MAX_SLOTS).active_clip, UInt32(0))
            var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(stage.ring))
            var mesh = UInt32(0)
            for i in range(Int(rig.frame()[].dirty_packet_count)):
                if ring[unsafe_offset=i].entity_id == entity_index(walker): mesh = ring[unsafe_offset=i].mesh_asset_id
            assert_equal(mesh, skin.first_mesh)
            if scene_index == 0: assert_true(sim_change_scene(rig.world()[], "main"))
        var walker = skin_runtime_posed(rig.skin()[])[0]
        var cid = rhi_register_scene_components(rig.world()[], _test_alloc_pages, _test_free_pages).animator_cid
        var animator = SceneAnimator.default(0)
        assert_true(ecs_get_typed[SceneAnimator](rig.world()[].raw(), walker, cid, animator))
        animator.clip_index = 1; animator.blend_duration = 0.5
        assert_true(ecs_set_typed(rig.world()[].raw_mut(), _test_alloc_pages, _test_free_pages, walker, cid, animator))
        rig.draw(FIXED_DT)
        assert_equal(rig.clock()[].ticks, UInt64(1))
        var state = skin_runtime_state(rig.skin()[], SKIN_RUNTIME_MAX_SLOTS)
        # The clip, and the time and duration of its crossfade
        assert_equal((state[0], state[10], state[11]), (Float32(1), FIXED_DT, Float32(0.5)))
        rig.close()
    _u32p(mock, OFF_TAKES)[] = 0


def _set_pace(world: UInt64, keys: UInt64, late: UInt32):
    """Moves the parameter of the blend space from 0 to 2 every 120 ticks."""
    ref w = world_from_hook(world)
    var tally = _count(w, keys)
    var walker = Entity.from_raw(skin_runtime_owner(w, SkinRuntime.empty(), 0))
    var blend = w.get[AnimBlend](walker).value()
    blend.param = Float32((tally.ticks - late) % 120) / 60.0
    _ = w.insert(walker, blend)
    _ = w.insert(Entity.from_raw(ecs_resolve_role(w, ROLE_MOVE)), tally)


def _pace(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _set_pace(world, keys, 0)
    return 0


def _pace_late(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _set_pace(world, keys, 1)
    return 0


def _pose_rows(mock: Int) -> List[Float32]:
    """The last palette of the skin. `sim_state_hash` has the clocks and not the pose."""
    var rows = List[Float32]()
    for i in range(24):
        rows.append(_f32p(mock, OFF_ROWS)[unsafe_offset=i])
    return rows^


def check_blend_space(mut pio: ProjectIo, scene: String, stage: Stage, bursts: UInt64, mock: Int) raises:
    """A blend space moves the clock, the cues and the pose alike in Play, the Player and without a host."""
    Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=mock + OFF_CLIPS)[unsafe_offset=1].duration = 0.5
    ref dust = Pointer[List[ParticleEmitter], MutUntrackedOrigin](unsafe_from_address=Int(bursts))[]
    # A cycle of 0.625 s is 37.5 ticks. The cue falls 3/4 into every other tick that crosses it, past the end of a step at
    # the speed of clip 0 alone.
    var blend = AnimBlend(1.5, 0.0, 2.0, 0.0, 0.0, 0, 1, 0, 0)
    _use(pio, _shove)
    var rows = List[List[Float32]]()
    var hashes = List[UInt64]()
    var times = List[Float32]()
    for run in range(3):  # The blend with a layer, only the layer, only the blend
        var saved = Optional(blend) if run != 1 else None
        _author_tick_scene(pio, scene, 1.0, 0, blend=saved, layer=Float32(0.0) if run == 2 else Float32(0.5))
        for player in [False, True]:
            dust.clear()
            var rig = Rig(stage, player)
            rig.run(240, FIXED_DT)
            assert_equal(len(dust), 4 if run == 1 else 6, String("run ", run))
            if not player:
                rows.append(_pose_rows(mock)); hashes.append(rig.hash()); times.append(skin_runtime_get_slot(rig.skin()[], 0).time_s)
            assert_equal(_pose_rows(mock), rows[run])
            assert_equal(rig.hash(), hashes[run])
            rig.close()
    assert_true(hashes[0] != hashes[1] and times[0] != times[1] and rows[0] != rows[1] and rows[0] != rows[2])

    _author_tick_scene(pio, scene, 1.0, 0, blend=blend, layer=0.5)
    _use(pio, _pace)
    var expected = List[UInt64]()
    var shown = List[Float32]()
    for player in [False, True]:
        for fps in [60, 30, 144]:
            var rig = Rig(stage, player)
            for session in range(2 if fps == 60 else 1):
                if session == 1 and player:
                    rig.send(EVENT_KEY, UInt32(ord("R")))  # The next frame restarts and runs tick 1.
                elif session == 1:
                    rig.command(CMD_PLAY_STOP)
                    rig.command(CMD_PLAY_TOGGLE)
                var notes = List[UInt64]()
                for tick in [1, 100, 300]:
                    if tick < 300:
                        rig.draw(FIXED_DT)  # Twice, as in `_state_notes`
                    while rig.clock()[].ticks < UInt64(tick):
                        rig.draw(Float32(1.0) / Float32(fps))
                    assert_equal(rig.clock()[].ticks, UInt64(tick))
                    notes.append(rig.hash())
                if len(expected) == 0:
                    expected = notes.copy()
                    shown = _pose_rows(mock)
                assert_equal(notes, expected, String("player ", player, " fps ", fps, " session ", session))
                if fps == 60:
                    assert_equal(_pose_rows(mock), shown)
            rig.close()
    assert_equal(_hash_without_host(pio, scene, project_first=False), expected[1])
    # The hash also has the parameter, so only the clock shows that the blend sets the pace.
    var clocks = List[Float32]()
    for late in [False, True]:
        if late: _use(pio, _pace_late)
        var rig = Rig(stage, player=False)
        rig.run(100, FIXED_DT)
        clocks.append(skin_runtime_get_slot(rig.skin()[], 0).time_s)
        rig.close()
    assert_true(clocks[0] != clocks[1])


comptime WALKER_ID: UInt32 = 5  # In the scene of `_author_tick_scene`. Two twins follow it
comptime HEARD: Int = 64


struct Heard(Movable):
    """The custom cues that a project read: tick, entity and the low half of the tag, in order."""

    var ticks: UInt64
    var count: Int
    var log: Array[UInt64, HEARD]

    def __init__(out self):
        self.ticks = 0
        self.count = 0
        self.log = Array[UInt64, HEARD](fill=0)


def _heard_word(tick: UInt64, entity: UInt32, tag: UInt64) -> UInt64:
    return tick << 48 | UInt64(entity) << 32 | (tag & 0xFFFFFFFF)


def _listen(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Notes every cue, and sends the walker to clip 1 in tick 121."""
    ref w = world_from_hook(world)
    var kept = w.take_resource[Heard]()
    if not kept: kept = Heard()
    var heard = kept.take()
    heard.ticks += 1
    for crossed in sim_crossed_cues(w):
        if heard.count < HEARD: heard.log[heard.count] = _heard_word(heard.ticks, crossed.entity.index(), crossed.cue.tag_hash)
        heard.count += 1
    if heard.ticks == 121:
        var walker = Entity.from_raw(make_entity_id(WALKER_ID, w.raw().generation_of(Int(WALKER_ID))))
        var animator = w.get[SceneAnimator](walker).value()
        animator.clip_index = 1
        _ = w.insert(walker, animator)
    _ = w.insert_resource(heard^)
    return 0


def _heard(mut rig: Rig) raises -> List[UInt64]:
    """The ticks of the project, and then what it noted."""
    var found = rig.world()[].resource[Heard]()
    var notes: List[UInt64] = [found.value().get().ticks]
    assert_true(found.value().get().count <= HEARD)
    for i in range(found.value().get().count): notes.append(found.value().get().log[i])
    return notes^


def check_clip_cues(mut pio: ProjectIo, scene: String, stage: Stage, mock: Int) raises:
    """A project reads each custom cue once, in the tick after the one that crossed it, in order of entity and only from the
    clip of the cue. The times lie between two ticks."""
    _author_tick_scene(pio, scene, 1.0, 0, twins=2, scoped=True)
    _u32p(mock, OFF_TAKES)[] = 1
    var tags: Array[UInt64, 3] = [cue_tag("any"), cue_tag("first"), cue_tag("second")]
    var expected = List[UInt64]()
    for tick in range(2, 601):
        for object in range(3):  # The walker plays clip 0 up to tick 120. Each clip lasts 60 ticks.
            var on_second = object > 0 or tick > 121
            var entity = WALKER_ID + UInt32(object)
            if tick % 60 == 17: expected.append(_heard_word(UInt64(tick), entity, tags[2 if on_second else 1]))
            if tick % 60 == 32: expected.append(_heard_word(UInt64(tick), entity, tags[0]))
    assert_equal(len(expected), 60)
    _use(pio, _listen)
    for player in [False, True]:
        for fps in [30, 60, 144]:
            var rig = Rig(stage, player)
            for session in range(2 if fps == 60 else 1):
                if session == 1 and player:
                    rig.send(EVENT_KEY, UInt32(ord("R")))  # The next frame restarts and runs tick 1.
                elif session == 1:
                    rig.command(CMD_PLAY_STOP)
                    rig.command(CMD_PLAY_TOGGLE)
                rig.run(10 * fps, Float32(1.0) / Float32(fps))
                var what = String("player ", player, " fps ", fps, " session ", session)
                var notes = _heard(rig)
                assert_equal(notes.pop(0), UInt64(600), what)
                assert_equal(notes, expected, what)
                assert_equal(skin_runtime_owner(rig.world()[], rig.skin()[], 0) & 0xFFFFFFFF, UInt64(WALKER_ID + 2))
                assert_equal(rig.voices(), 8, what)
            rig.close()

        # A library that loads after a tick with three cues reads none of them, in either host.
        var rig = Rig(stage, player)
        pio.tick = 0; pio.status = 1
        rig.run(16, FIXED_DT)
        assert_equal(rig.clock()[].ticks, UInt64(16))
        _use(pio, _listen)
        pio.status = 0
        keep(pio)
        rig.run(1, FIXED_DT)
        assert_equal(_heard(rig), [UInt64(1)])
        rig.run(15, FIXED_DT)
        assert_equal(len(_heard(rig)), 4)
        rig.close()
    _u32p(mock, OFF_TAKES)[] = 0


def check_fixed_step(mut pio: ProjectIo, scene: String, ui: UInt64, camera: UInt64) raises:
    var mock = _make_mock_state()
    var tbl = 0
    var addr = 0
    _ = _make_frame(mock, tbl, addr)
    pio.base.render_table_ptr = UInt64(tbl)
    pio.status = 0
    var bursts = List[ParticleEmitter]()
    var emit: ParticleEmitFn = _keep_burst
    var tables: Array[UInt64, 7] = [  # As in `check_same_tick`
        0, 0, 0, 32 << 32, UInt64(Int(Pointer(to=bursts))), Pointer(to=emit).unsafe_bitcast[UInt64]()[], 0,
    ]
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = UInt64(Int(tables.unsafe_ptr()))
    gpu.reserved0 = MESH_POOL_BUILTIN
    gpu.mesh_count = 3
    var ring = _test_alloc_pages(RING_BYTES, 64).value()
    var stage = Stage(UInt64(Int(Pointer(to=pio))), ui, camera, UInt64(Int(Pointer(to=gpu))), UInt64(Int(ring)))
    _author_tick_scene(pio, scene, 1.0, ANIM_COMP_FLAG_FSM, joined=True)
    check_blend(stage)
    check_skin_clocks()
    check_hosts_blend(pio, stage)
    check_input(pio, stage)
    check_hud_buttons(pio, stage)
    check_hud_letters(pio, stage)
    check_clock(pio, stage)
    check_clip_queue(pio, stage)
    check_project_state(pio, stage)
    check_rates(pio, stage, UInt64(Int(Pointer(to=bursts))), mock)
    check_instance_packets(stage, mock)
    check_twins(pio, scene, stage, mock)
    check_first_poses(pio, scene, stage, mock)
    check_clip_cues(pio, scene, stage, mock)
    check_blend_space(pio, scene, stage, UInt64(Int(Pointer(to=bursts))), mock)
    keep(bursts); keep(tables); keep(gpu); keep(pio)
    _test_free_pages(ring, RING_BYTES)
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


@fieldwise_init
struct Purse[pocket: Int](Hashable, Movable):
    var coins: UInt64


@fieldwise_init
struct Secret(Movable):
    var coins: UInt64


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
        if kind == 0: assert_true(world.insert_resource(Purse[0](5)))
        elif kind == 1: assert_true(world.insert_resource(Purse[1](6)))
        elif kind == 2: assert_true(world.insert_resource(Secret(7)))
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


def _resource_at[T: AnyType](world: World) -> UInt64:
    return ecs_get_resource(world.raw(), ecs_find_resource_by_hash(world.raw(), schema_hash_of[T]()))


def check_hash_coverage() raises:
    """One changed bit of any covered field changes the hash. The slots and epochs of a session do not enter it."""
    var world = World.empty()
    var ids = _dress(world, backwards=False)
    var other = World.empty()
    _ = _dress(other, backwards=True)
    assert_true(_cid[Worn](world) != _cid[Worn](other))
    assert_equal(ecs_world_state_hash_fnv64(world), ecs_world_state_hash_fnv64(other))
    assert_equal(
        sim_state_hash(world, PhysicsWorld.empty(), SkinRuntime.empty(), 5),
        sim_state_hash(other, PhysicsWorld.empty(), SkinRuntime.empty(), 5),
    )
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
        _resource_at[Purse[0]](world),
    ]
    for i in range(Int(world.raw().relations.edge_used)):
        var edge = world.raw().relations.edges().unsafe_offset(i)
        if edge[].payload_u32 == 7:
            places.append(UInt64(Int(Pointer(to=edge[].payload_u32))))
    assert_equal(len(places), 9)
    places.append(_resource_at[Secret](world))  # Not `Hashable`
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(ids[2]))]
    var row = Int(rec.row_in_slab)
    places.append(UInt64(Int(slab_col_u32(rec.slab_ptr, COL_GPU_SLOT).unsafe_offset(row))))
    places.append(UInt64(Int(slab_col_u32(rec.slab_ptr, COL_PACKED_META).unsafe_offset(row))) + 2)  # Mesh pool slot
    for i in range(len(places)):
        assert_true(places[i] != 0)
        var byte = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(places[i]))
        byte[] ^= 1
        assert_equal(sim_state_hash(world, physics, skin, 5) != base, i < 9, String("place ", i))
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
    # Literal HIERARCHY_SCHEMA_HASH so the oracle compiles against base before it moved to ecs.world_layout.
    var schema = _fnv_u64(PLAYER_SCHEMA_HASH, UInt64(0x1B751937A7B3D889))
    assert_equal(_registered()[], schema)
    _registered()[] = 0
    assert_equal(malphas_reload(hptr, pf.world_state_ptr), Int32(0))
    assert_equal(_registered()[], schema)  # The PAL compares it with the one from init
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
    check_fixed_step(pio, scene_cstr, UInt64(Int(ui_mem)), UInt64(Int(camera_mem)))
    _test_free_pages(ui_mem, 16384 * 64)
    _test_free_pages(camera_mem, 20480)
    keep(proj_cstr); keep(scene_cstr); keep(pio); keep(io_base); keep(host); keep(caps); keep(pf)
    _ = external_call["dlclose", Int32](dl_handle)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    print("PASS PLAY/PLAYER PARITY | transforms, animation, collisions, scene camera, project HUD and sounds, modal audio, clean restart, state hash, saved cues and morph weights, 30/60/144 FPS and blended frames match")
