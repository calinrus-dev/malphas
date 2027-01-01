from std.benchmark import keep
from std.math import sqrt
from std.sys import size_of
from std.utils.numerics import isfinite
from abi.host import (
    ComponentSchema, FrameState, HostTable, InputEvent, MALPHAS_ABI_VERSION,
    CURSOR_DEFAULT, EVENT_FOCUS_LOST, EVENT_KEY, EVENT_POINTER_BTN, FRAME_FLAG_CLOSE_APPROVED,
    FRAME_FLAG_CLOSE_REQUEST, FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_PROJECT, FRAME_FLAG_SHOW_GUIDES_OVERLAY,
    FRAME_FLAG_TOGGLE_FULLSCREEN, KEY_ESC, KEY_F11, MOUSE_RELEASE_BIT, verify_abi_sizes,
)
from input import (
    INPUT_CTX_GAMEPLAY, INPUT_DEV_MOUSE_DX, INPUT_DEV_MOUSE_DY, INPUT_DEV_SCROLL_Y,
    INPUT_KEY_SPACE, INPUT_MOD_SHIFT, INPUT_MOUSE_LEFT, INPUT_MOUSE_MIDDLE, INPUT_MOUSE_RIGHT,
    INPUT_PAD_AXIS_LX, INPUT_PAD_AXIS_LY, INPUT_PAD_AXIS_RX, INPUT_PAD_AXIS_RY, INPUT_PAD_BTN_A,
    InputActionMap, RawInputEvent, verify_input_layouts,
    verify_replay_layouts as verify_input_replay_layouts,
)
from animation import verify_anim_core_layouts, verify_cue_layouts, verify_curve_layouts
from math.mat4 import verify_mat4_layout
from math.vec import TileF32, Vec3f
from math.xform import verify_xform_layouts
from ecs import World
from ecs.archetype import DEFAULT_MAX_ENTITIES
from ecs.planar_meta import _fnv_u64
from ecs.query import sincos_tile
from ecs.world import ECS_WORLD_SCHEMA_HASH, ecs_mark_all_sim_dirty, verify_ecs_layouts
from ecs.world_layout import HIERARCHY_SCHEMA_HASH
from ecs.world_memory import free_pages
from scene.gpu_slots import verify_gpu_slot_layouts
from scene.scene_prefabs import scene_populate_default_scene, verify_scene_prefab_layouts
from scene.scene_refs import verify_scene_ref_layouts
from scene.scene_runtime import scene_rebind_world_hooks, scene_world_init
from scene.scene_state import (
    CAM_DIST_MAX, scene_set_sim_running, scene_sim_running, scene_state_get, scene_state_set, verify_scene_state_layouts,
)
from audio import (
    MalphasAudioWorld, ROOM_SANCTUM_CHAMBER, audio_mount_default_acoustics, audio_orbit_listener_pos,
    audio_reset_playback, audio_tick_host, audio_world_destroy, audio_world_init, verify_audio_layouts,
)
from physics import PhysicsWorld, physics_world_destroy, verify_constraint_layouts, verify_physics_layouts
from renderer.planner import SceneView, rhi_sync_frame_inputs, rhi_sync_scene, verify_rhi_layouts
from hud_overlay import HudFont, HudFontState, hud_draw_frame, verify_hud_layouts
from anim_runtime.skin_runtime import (
    SkinRuntime, skin_runtime_release, skin_runtime_rewind, skin_runtime_show, skin_runtime_sync,
    verify_skin_runtime_layouts,
)
from scene.scene_components import (
    rhi_register_scene_components,
    rhi_seed_sanctum_lighting,
    verify_scene_component_layouts,
)
from sim_runtime import (
    HudBuffer, LiveFiles, LogText, ProjectIo, ProjectManifest, SessionTape, SimClock, SimHost, make_third_person_input_map,
    project_scene_path, read_project_manifest, sim_build_physics, sim_clips_overflowed, sim_drop_closed_systems,
    scene_name, sim_enter_scene, sim_scene_requested, sim_misread_note, sim_take_quit_request, sim_write_save,
    sim_hud, sim_joints_refused, sim_load_mscene, sim_motions_overflowed, sim_next_kept, sim_restart_authored,
    WORLD_FULL, sim_crossed_cues_overflowed, sim_state_refused, sim_step_frame, sim_swap_snapshot, sim_world_destroy,
    sim_settings_note, sim_world_full,
)
from sim_runtime.mesh_assets import MESHES_OUT_OF_MEMORY
from sim_runtime.replay import verify_replay_layouts
from sirius.light_guide import verify_sirius_layouts
from vfs.vfs import MSCENE_SIRIUS_GUIDING, MsceneCamera, VFS_OK, verify_vfs_layouts

# Standalone game runtime entrypoint (zero editor dependencies).
comptime PLAYER_SCHEMA_HASH: UInt64 = 0x16B1BCEBBF22D2EF
comptime PLAYER_PAGE_BYTES: UInt64 = 65536
comptime PLAYER_CONTACT_SCRATCH_BYTES: UInt64 = UInt64(DEFAULT_MAX_ENTITIES // 8)  # A bit per slot for `_sim_sync_bodies`
comptime LOG_LEVEL_INFO: UInt32 = 0
comptime LOG_LEVEL_WARN: UInt32 = 1
comptime LOG_LEVEL_ERROR: UInt32 = 2
comptime ACT_TOGGLE_SIM: Int = 0
comptime ACT_TOGGLE_SIRIUS: Int = 1
comptime ACT_TOGGLE_GUIDES: Int = 2
comptime ACT_ORBIT: Int = 3
comptime ACT_PAN: Int = 4
comptime ACT_RESTART_PROJECT: Int = 5
comptime ACT_TOGGLE_FULLSCREEN: Int = 6
comptime AXIS_MOVE_X: Int = 0
comptime AXIS_MOVE_Z: Int = 1
comptime AXIS_MOVE_Y: Int = 2
comptime AXIS_LOOK_X: Int = 3  # Right stick, turns the camera at a speed
comptime AXIS_LOOK_Y: Int = 4
comptime AXIS_ZOOM: Int = 5
comptime AXIS_DRAG_X: Int = 6  # Pixels the mouse moved in the frame, used while a button drags
comptime AXIS_DRAG_Y: Int = 7
comptime PAD_LOOK_PX_PER_SEC: Float32 = 300.0  # Mouse speed that a stick at full travel stands for


@fieldwise_init
struct PlayerWorldState(Movable):
    var ecs: World
    var input_map: InputActionMap
    var play_keys: InputActionMap
    var physics: PhysicsWorld
    var audio: MalphasAudioWorld
    var show_guides: UInt32
    var skin: SkinRuntime
    var clock: SimClock
    var project_mode: UInt32
    var systems_generation: UInt32
    var authored_cam: MsceneCamera
    var authored_snap_ptr: UInt64
    var authored_snap_cap: UInt64
    var authored_snap_len: UInt64
    var authored_lacks_meshes: Bool
    var contact_scratch_ptr: UInt64
    var contact_scratch_cap: UInt64
    var acoustics_mounted: UInt8
    var systems_failed: UInt8
    var pointer_held: Bool
    var hud_buffer: HudBuffer
    var live_files: LiveFiles
    var hud_font: HudFont


def _make_player_input_map() -> InputActionMap:
    """Controls of the built-in scene. With a project loaded, only `ACT_TOGGLE_FULLSCREEN` acts, and `ACT_RESTART_PROJECT`
    until the project binds a map of its own."""
    var m = InputActionMap.empty()
    _ = m.bind_key_action(ACT_TOGGLE_SIM, INPUT_KEY_SPACE)
    _ = m.bind_key_action(ACT_TOGGLE_SIRIUS, UInt32(ord("G")))
    _ = m.bind_key_action(ACT_TOGGLE_GUIDES, UInt32(ord("L")))
    _ = m.bind_key_action(ACT_RESTART_PROJECT, UInt32(ord("R")))
    _ = m.bind_key_action(ACT_TOGGLE_FULLSCREEN, KEY_F11)
    _ = m.bind_mouse_action(ACT_PAN, INPUT_MOUSE_MIDDLE, INPUT_CTX_GAMEPLAY, 0, 0, True)
    _ = m.bind_mouse_action(ACT_PAN, INPUT_MOUSE_LEFT, INPUT_CTX_GAMEPLAY, INPUT_MOD_SHIFT, 0, True)
    _ = m.bind_mouse_action(ACT_PAN, INPUT_MOUSE_RIGHT, INPUT_CTX_GAMEPLAY, INPUT_MOD_SHIFT, 0, True)
    _ = m.bind_mouse_action(ACT_ORBIT, INPUT_MOUSE_LEFT, INPUT_CTX_GAMEPLAY, 0, INPUT_MOD_SHIFT, True)
    _ = m.bind_mouse_action(ACT_ORBIT, INPUT_MOUSE_RIGHT, INPUT_CTX_GAMEPLAY, 0, INPUT_MOD_SHIFT, True)
    _ = m.bind_key_axis(AXIS_MOVE_X, UInt32(ord("D")), UInt32(ord("A")))
    _ = m.bind_key_axis(AXIS_MOVE_Z, UInt32(ord("W")), UInt32(ord("S")))
    _ = m.bind_key_axis(AXIS_MOVE_Y, UInt32(ord("E")), UInt32(ord("Q")))
    _ = m.bind_pointer_axis(AXIS_DRAG_X, INPUT_DEV_MOUSE_DX)
    _ = m.bind_pointer_axis(AXIS_DRAG_Y, INPUT_DEV_MOUSE_DY)
    _ = m.bind_pointer_axis(AXIS_ZOOM, INPUT_DEV_SCROLL_Y)
    _ = m.bind_gamepad_action(ACT_TOGGLE_SIM, INPUT_PAD_BTN_A)
    _ = m.bind_gamepad_axis(AXIS_MOVE_X, INPUT_PAD_AXIS_LX)
    _ = m.bind_gamepad_axis(AXIS_MOVE_Z, INPUT_PAD_AXIS_LY, -1.0)
    _ = m.bind_gamepad_axis(AXIS_LOOK_X, INPUT_PAD_AXIS_RX)
    _ = m.bind_gamepad_axis(AXIS_LOOK_Y, INPUT_PAD_AXIS_RY)
    return m^


def _log_error(h: Pointer[HostTable, MutUntrackedOrigin], text: StringSpan, level: UInt32 = LOG_LEVEL_ERROR):
    h[].log_msg_fn(level, text.unsafe_ptr(), UInt32(text.byte_length()))


def _player_world(world_addr: UInt64) -> Pointer[PlayerWorldState, MutUntrackedOrigin]:
    """The Player state in the pages that `malphas_init` allocated and the host keeps across reloads."""
    return Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))


def _project_service(frame: FrameState) -> ProjectIo:
    """The table of the project launcher, which extends the I/O table of the frame. Only with `FRAME_FLAG_PROJECT`."""
    return Pointer[ProjectIo, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]


def _project_root(service: ProjectIo) -> Pointer[UInt8, ImmAnyOrigin]:
    """The folder of the project as a C string. Only while `root` is not 0."""
    return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(service.root))


def _try_boot_project(mut wp: PlayerWorldState, h: Pointer[HostTable, MutUntrackedOrigin], mut note: LogText) -> StaticString:
    """Loads the first scene of the project, if the host has one. Returns why it cannot, or an empty string."""
    var fp = h[].frame_state
    guard (fp[].frame_flags & FRAME_FLAG_PROJECT) != 0 and fp[].io_table_ptr != 0 else:
        return ""
    var service = _project_service(fp[])
    guard service.root != 0 else:
        return ""
    var root = _project_root(service)
    var n = 0
    while n <= 240 and root[unsafe_offset=n] != 0:
        n += 1
    var spec = ProjectManifest.empty()
    guard read_project_manifest(spec, fp[].io_table_ptr, root, n) else:
        return "Cannot read malphas.project or unsupported schema"
    var scene_path = project_scene_path(spec, StringSpan("").as_bytes()).value().copy()
    var cam = MsceneCamera(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 6.0, 45.0)
    var sirius_flags = UInt32(0)
    var rc = sim_load_mscene(
        wp.ecs, fp[].io_table_ptr, scene_path.unsafe_ptr().as_imm(),
        h[].alloc_pages_fn, h[].free_pages_fn, cam, sirius_flags,
        wp.authored_snap_ptr, wp.authored_snap_cap, wp.authored_snap_len, note, wp.authored_lacks_meshes,
    )
    keep(scene_path)
    guard rc == VFS_OK else:
        return "Cannot load the first scene of malphas.project"
    wp.authored_cam = cam
    wp.clock.scene = scene_name(Span(unsafe_ptr=Pointer(to=spec.scenes).unsafe_bitcast[UInt8](), length=32))
    fp[].sirius_guiding_enabled = 1 if (sirius_flags & MSCENE_SIRIUS_GUIDING) != 0 else 0
    if wp.audio.arena_base == 0:
        _ = audio_world_init(wp.audio, h[].alloc_pages_fn, h[].free_pages_fn)
    if wp.acoustics_mounted == 0 and wp.audio.arena_base != 0 and fp[].io_table_ptr != 0:
        _ = audio_mount_default_acoustics(wp.audio, fp[].io_table_ptr, h[].alloc_pages_fn, h[].free_pages_fn, ROOM_SANCTUM_CHAMBER)
        wp.acoustics_mounted = 1
    if wp.contact_scratch_ptr == 0:
        var smem = h[].alloc_pages_fn(PLAYER_CONTACT_SCRATCH_BYTES, 64)
        guard smem else:
            return "Out of memory for the project"
        wp.contact_scratch_ptr = UInt64(Int(smem.value()))
        wp.contact_scratch_cap = PLAYER_CONTACT_SCRATCH_BYTES
    wp.hud_buffer.reserve(h[].alloc_pages_fn)
    guard sim_build_physics(wp.physics, wp.ecs, h[].alloc_pages_fn, h[].free_pages_fn, fp[].render_table()) else:
        return "Out of memory for the project"
    scene_set_sim_running(wp.ecs, 1)
    wp.project_mode = 1
    return ""


def _log_tick(mut wp: PlayerWorldState, h: Pointer[HostTable, MutUntrackedOrigin], service: ProjectIo):
    """The game goes on if the systems of the project fail or are missing, so the log says it once."""
    while True:
        var kept = sim_next_kept(wp.ecs, at_load=wp.clock.refused or service.tick == 0)
        if not kept: break
        _log_error(h, kept.value().view(), LOG_LEVEL_WARN)
    var problem: StaticString = ""
    if wp.clock.refused:
        problem = "Incompatible project module"
    elif service.status < 0:
        problem = "Could not load project systems"
    elif service.status == 0 and service.tick == 0:
        problem = "No systems library, so the code of this project does not run"
    if problem and wp.systems_failed == 0:
        wp.systems_failed = 1
        _log_error(h, problem)
    for i in range(wp.clock.failed_clip_count):
        _log_error(h, "Cannot load a sound clip. It is missing, too large or not a PCM16 or Float32 WAV:")
        _log_error(h, wp.clock.failed_clips[i].view())
    wp.clock.failed_clip_count = 0
    if sim_clips_overflowed(wp.ecs):
        _log_error(h, "Too many sound clips. The limits are 32 requests per tick, 32 voices and 64 files")
    if sim_motions_overflowed(wp.ecs):
        _log_error(h, "Too many body motions in one tick. The rest were dropped")
    if sim_crossed_cues_overflowed(wp.ecs):
        _log_error(h, "Over 256 custom cues in one tick. The rest were dropped")
    if sim_state_refused(wp.ecs):
        _log_error(h, "No room for a resource: out of memory, or over 64 types. What a system keeps in it starts anew each tick")
    if sim_world_full(wp.ecs, wp.clock):
        _log_error(h, WORLD_FULL)
    var misread = sim_misread_note(wp.ecs)
    if misread:
        _log_error(h, misread, LOG_LEVEL_WARN)
    var settings_note = sim_settings_note(wp.ecs)
    if settings_note:
        _log_error(h, settings_note, LOG_LEVEL_WARN)
    if sim_joints_refused(wp.ecs):
        _log_error(h, "A Joint was not applied: a value is out of range or memory ran out")


def _reload_changed_file(mut wp: PlayerWorldState, h: Pointer[HostTable, MutUntrackedOrigin], frame: FrameState):
    """Puts the new version of a .glb or a .wav of the project in the running game, and in the scene that R restarts."""
    var alloc_fn = h[].alloc_pages_fn; var free_fn = h[].free_pages_fn
    var root = _project_root(_project_service(frame)); var none = World.empty()
    var swap = wp.live_files.reload(wp.ecs, none, wp.audio, frame, root, False, alloc_fn, free_fn)
    if swap:
        if not sim_swap_snapshot(swap.value(), wp.ecs, wp.authored_snap_ptr, wp.authored_snap_cap, wp.authored_snap_len, alloc_fn, free_fn):
            wp.authored_snap_len = 0  # Its slots are gone, so a restart is refused.
        swap.value().release(free_fn)
    if wp.live_files.note.view():
        _log_error(h, wp.live_files.note.view(), LOG_LEVEL_ERROR if wp.live_files.failed else LOG_LEVEL_INFO)


def _register_player_schema(host: Pointer[HostTable, MutUntrackedOrigin]) -> Int32:
    comptime hash = _fnv_u64(PLAYER_SCHEMA_HASH, HIERARCHY_SCHEMA_HASH)
    var schema = ComponentSchema(hash, 1, UInt32(size_of[PlayerWorldState]()), 64, 1, 0)
    var sref = Pointer(to=schema)
    var rc = host[].register_schema_fn(sref.as_imm().unsafe_bitcast[NoneType](), 1)
    return -4 if sref[].schema_hash == 0 else rc


def _pan_player_camera(mut ecs: World, dx: Float32, dy: Float32):
    var st = scene_state_get(ecs)
    var sc = sincos_tile(TileF32(st.cam_pitch, st.cam_yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var sp = sc[0][0]; var cp = sc[1][0]; var sy = sc[0][1]; var cy = sc[1][1]
    var fx = -(cp * sy); var fy = -sp; var fz = -(cp * cy)
    var sx = -fz; var sz = fx
    var inv_sl = Float32(1.0) / sqrt(max(sx * sx + sz * sz, Float32(1e-12)))
    sx *= inv_sl; sz *= inv_sl
    var scale = max(st.cam_dist, Float32(1.0)) * Float32(0.0022)
    st.cam_target_x += (-dx * sx + dy * (-(sz * fy))) * scale
    st.cam_target_y += (dy * (sz * fx - sx * fz)) * scale
    st.cam_target_z += (-dx * sz + dy * (sx * fy)) * scale
    scene_state_set(ecs, st)


def _orbit_player_camera(mut ecs: World, dx: Float32, dy: Float32):
    var st = scene_state_get(ecs)
    st.cam_yaw -= dx * Float32(0.008)
    st.cam_pitch = min(max(st.cam_pitch + dy * Float32(0.006), Float32(-1.2)), Float32(1.35))
    scene_state_set(ecs, st)


def _holds_pointer(world: World, events: Span[InputEvent, ImmAnyOrigin], held: Bool, awaiting_first_tick: Bool) -> Bool:
    """Whether the game has the pointer. A click takes it if the project asked, and Escape or a lost focus give it back.
    A scene that awaits its first tick has not asked yet, so what the last one held stays."""
    var asked = scene_state_get(world).capture_pointer != 0
    if not asked and not awaiting_first_tick:
        return False
    var holds = held
    for ev in events[: min(len(events), 64)]:
        if ev.kind == EVENT_POINTER_BTN and (ev.code & MOUSE_RELEASE_BIT) == 0:
            holds = holds or asked
        elif ev.kind == EVENT_FOCUS_LOST or (ev.kind == EVENT_KEY and ev.code == KEY_ESC):
            holds = False
    return holds


@export("malphas_init")
def malphas_init(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C") -> Int32:
    verify_abi_sizes()
    verify_mat4_layout()
    verify_xform_layouts()
    verify_input_layouts()
    comptime assert verify_input_replay_layouts(), "Input replay records changed size"
    verify_audio_layouts()
    verify_physics_layouts()
    verify_constraint_layouts()
    verify_anim_core_layouts()
    verify_curve_layouts()
    verify_cue_layouts()
    verify_hud_layouts()
    verify_ecs_layouts()
    verify_rhi_layouts()
    verify_scene_component_layouts()
    verify_scene_ref_layouts()
    verify_scene_state_layouts()
    verify_scene_prefab_layouts()
    verify_gpu_slot_layouts()
    verify_skin_runtime_layouts()
    verify_replay_layouts()
    verify_sirius_layouts()
    verify_vfs_layouts()
    comptime assert size_of[PlayerWorldState]() <= Int(PLAYER_PAGE_BYTES), "PlayerWorldState must fit 64 KiB"
    if not host:
        return -1
    var h = host.value()
    if h[].abi_version != MALPHAS_ABI_VERSION:
        return -1
    if h[].frame_state[].world_state_ptr != 0:
        return -5
    if _register_player_schema(h) < 0:
        return -2
    var mem = h[].alloc_pages_fn(PLAYER_PAGE_BYTES, 64)
    if not mem:
        return -3

    var ecs = World.empty()
    var clock = SimClock()
    var ready = clock.blend.reserve(h[].alloc_pages_fn)
    if not ready or scene_world_init(ecs, h[].alloc_pages_fn, 1, DEFAULT_MAX_ENTITIES, h[].free_pages_fn) != 0:
        clock.blend.release(h[].free_pages_fn)
        h[].free_pages_fn(mem.value(), PLAYER_PAGE_BYTES)
        return -4

    _ = scene_populate_default_scene(ecs, h[].alloc_pages_fn, h[].free_pages_fn, 8)
    var sc_cids = rhi_register_scene_components(ecs, h[].alloc_pages_fn, h[].free_pages_fn)
    rhi_seed_sanctum_lighting(ecs, sc_cids, h[].alloc_pages_fn, h[].free_pages_fn)
    var world_ptr = mem.value().unsafe_bitcast[PlayerWorldState]()
    # An assignment would first destroy whatever the new page holds.
    world_ptr.unsafe_write(PlayerWorldState(
        ecs^, _make_player_input_map(), make_third_person_input_map(),
        PhysicsWorld.empty(), MalphasAudioWorld(), 0, SkinRuntime.empty(), clock^,
        0, 0, MsceneCamera(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 6.0, 45.0), 0, 0, 0, False, 0, 0, 0, 0, False, HudBuffer(),
        LiveFiles(), HudFont(),
    ))
    h[].frame_state[].world_state_ptr = UInt64(Int(world_ptr))
    h[].frame_state[].sirius_guiding_enabled = 1
    # Hosts announce a project only in their ticks. If it fails here, the first tick tries again and logs why.
    var note = LogText(); _ = _try_boot_project(world_ptr[], h, note)
    h[].frame_state[].request_idle_wait = 0
    h[].frame_state[].ui_primitive_count = 0
    h[].frame_state[].selected_entity_id = 0
    h[].frame_state[].cursor_shape = CURSOR_DEFAULT
    return 0


@export("malphas_tick")
def malphas_tick(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C") -> Int32:
    if not host:
        return -1
    var h = host.value()
    var fp = h[].frame_state
    if fp[].world_state_ptr == 0:
        return -2
    var wp = _player_world(fp[].world_state_ptr)
    if (fp[].frame_flags & FRAME_FLAG_PROJECT) != 0 and fp[].io_table_ptr != 0:
        var service = _project_service(fp[])
        sim_drop_closed_systems(wp[].ecs, service, wp[].systems_generation)
        wp[].systems_generation = service.generation
    if (fp[].frame_flags & FRAME_FLAG_CLOSE_REQUEST) != 0:
        fp[].frame_flags &= ~FRAME_FLAG_CLOSE_REQUEST
        fp[].frame_flags |= FRAME_FLAG_CLOSE_APPROVED
        return 0

    if wp[].project_mode == 0 and fp[].frame_index == 0 and (fp[].frame_flags & FRAME_FLAG_PROJECT) != 0:
        var note = LogText(); var failure = _try_boot_project(wp[], h, note); var line = LogText(failure)
        if failure:
            if note.view(): line.append(": "); line.append(note.view())
            _log_error(h, line.view())
            return -3
        if note.view(): _log_error(h, note.view(), LOG_LEVEL_WARN)
        if wp[].authored_lacks_meshes: _log_error(h, MESHES_OUT_OF_MEMORY, LOG_LEVEL_WARN)

    var dt = fp[].dt_seconds
    if not (dt > 0.0 and isfinite(dt)):
        dt = 0.0
    wp[].input_map.begin_frame(dt, fp[].key_modifiers)
    var events = fp[].input_events()
    if len(events) > 0:
        wp[].input_map.ingest_events(events.unsafe_ptr().unsafe_bitcast[RawInputEvent](), min(len(events), 64))
    wp[].input_map.evaluate(dt)
    if wp[].input_map.action_just_pressed(ACT_TOGGLE_FULLSCREEN):
        fp[].frame_flags |= FRAME_FLAG_TOGGLE_FULLSCREEN

    var moving = False
    var restarted = False
    if wp[].project_mode != 0:
        if wp[].input_map.action_just_pressed(ACT_RESTART_PROJECT) and not wp[].clock.keys_bound:
            restarted = sim_restart_authored(
                wp[].ecs, wp[].physics, wp[].audio,
                wp[].authored_snap_ptr, wp[].authored_snap_len, wp[].authored_cam,
                h[].alloc_pages_fn, h[].free_pages_fn, fp[].render_table(),
            )
            if restarted:
                wp[].play_keys = make_third_person_input_map()
                wp[].clock.restart()
                skin_runtime_rewind(wp[].skin)
                if wp[].authored_lacks_meshes: _log_error(h, MESHES_OUT_OF_MEMORY, LOG_LEVEL_WARN)
            else:
                _log_error(h, "Cannot restart the project. The game goes on")
        wp[].clock.open_input(wp[].play_keys, fp[].key_modifiers)
        if len(events) > 0:
            wp[].play_keys.ingest_events(events.unsafe_ptr().unsafe_bitcast[RawInputEvent](), min(len(events), 64))
    else:
        if wp[].input_map.action_just_pressed(ACT_TOGGLE_SIM):
            scene_set_sim_running(wp[].ecs, UInt32(0) if scene_sim_running(wp[].ecs) != 0 else UInt32(1))
        if wp[].input_map.action_just_pressed(ACT_TOGGLE_SIRIUS):
            fp[].sirius_guiding_enabled = 0 if fp[].sirius_guiding_enabled != 0 else 1
        if wp[].input_map.action_just_pressed(ACT_TOGGLE_GUIDES):
            wp[].show_guides = 0 if wp[].show_guides != 0 else 1

        var zoom = wp[].input_map.axis(AXIS_ZOOM)
        if abs(zoom) > 1e-4:
            var zst = scene_state_get(wp[].ecs)
            zst.cam_dist = min(max(zst.cam_dist - zoom * Float32(0.55), Float32(2.0)), CAM_DIST_MAX)
            scene_state_set(wp[].ecs, zst)

        var dx = wp[].input_map.axis(AXIS_DRAG_X)
        var dy = wp[].input_map.axis(AXIS_DRAG_Y)
        if wp[].input_map.action_down(ACT_PAN) and (abs(dx) > 0.0 or abs(dy) > 0.0):
            _pan_player_camera(wp[].ecs, dx, dy)
        elif wp[].input_map.action_down(ACT_ORBIT) and (abs(dx) > 0.0 or abs(dy) > 0.0):
            _orbit_player_camera(wp[].ecs, dx, dy)

        var move = wp[].input_map.axis_2d(AXIS_MOVE_X, AXIS_MOVE_Z, True)
        var up_down = wp[].input_map.axis(AXIS_MOVE_Y)
        moving = abs(move[0]) > 1e-4 or abs(move[1]) > 1e-4 or abs(up_down) > 1e-4
        if moving:
            var mst = scene_state_get(wp[].ecs)
            var sc = sincos_tile(TileF32(mst.cam_yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
            var sy = sc[0][0]; var cy = sc[1][0]
            var speed = Float32(4.0) * dt
            mst.cam_target_x += (move[0] * cy - move[1] * sy) * speed
            mst.cam_target_z += (-move[0] * sy - move[1] * cy) * speed
            mst.cam_target_y += up_down * speed
            scene_state_set(wp[].ecs, mst)

        # A stick held still sends no events, so `moving` has to keep the host from going idle.
        var look = wp[].input_map.axis_2d(AXIS_LOOK_X, AXIS_LOOK_Y, True)
        if abs(look[0]) > 0.0 or abs(look[1]) > 0.0:
            var px = PAD_LOOK_PX_PER_SEC * dt
            _orbit_player_camera(wp[].ecs, look[0] * px, look[1] * px)
            moving = True

    var fb_w = fp[].fb_width
    var fb_h = fp[].fb_height
    if wp[].project_mode != 0 and (fp[].frame_flags & FRAME_FLAG_PROJECT) != 0 and fp[].io_table_ptr != 0:
        _reload_changed_file(wp[], h, fp[])
    _ = skin_runtime_sync(wp[].skin, fp[], h[].alloc_pages_fn, h[].free_pages_fn)
    if fp[].frame_index == 0: ecs_mark_all_sim_dirty(wp[].ecs.raw_mut())  # Later, `Changed[T]` would see it in tick 2.
    var game = SimHost(
        None, None, wp[].contact_scratch_ptr, wp[].contact_scratch_cap, wp[].hud_buffer, fb_w, fb_h, 0, 0, True, False, True,
        wp[].project_mode == 0, h[].dispatch_jobs_fn,
    )
    if wp[].project_mode != 0 and (fp[].frame_flags & FRAME_FLAG_PROJECT) != 0 and fp[].io_table_ptr != 0:
        game.service = _project_service(fp[])
        game.root = _project_root(game.service.value()).unsafe_origin_cast[ImmUntrackedOrigin]()
    var tape = SessionTape()  # The Player records nothing.
    var ticks = sim_step_frame(
        wp[].ecs, wp[].physics, wp[].audio, wp[].skin, wp[].play_keys, wp[].clock, tape, fp[], game, fp[].dt_seconds,
    )
    if ticks > 0 and game.service:
        _log_tick(wp[], h, game.service.value())
        var root = _project_root(game.service.value()); var problem = LogText()
        if not sim_write_save(
            wp[].ecs, wp[].physics, wp[].skin, wp[].clock, fp[], root, h[].alloc_pages_fn, h[].free_pages_fn, problem,
        ):
            _log_error(h, problem.view())
        if sim_take_quit_request(wp[].ecs):
            fp[].frame_flags |= FRAME_FLAG_CLOSE_APPROVED
        elif sim_scene_requested(wp[].ecs):
            var note = LogText(); var save_note = LogText()
            var entered = sim_enter_scene(
                wp[].ecs, wp[].physics, wp[].audio, wp[].skin, wp[].play_keys, wp[].clock, fp[],
                _project_root(game.service.value()), h[].alloc_pages_fn, h[].free_pages_fn, note, save_note,
            )
            if entered:  # R starts this scene from now on, unless the project has its own map.
                free_pages(h[].free_pages_fn, wp[].authored_snap_ptr, wp[].authored_snap_cap)
                wp[].authored_snap_ptr = entered.value().ptr
                wp[].authored_snap_cap = entered.value().cap
                wp[].authored_snap_len = entered.value().len
                wp[].authored_cam = entered.value().cam
                wp[].authored_lacks_meshes = entered.value().lacks_meshes
                wp[].live_files.woken = True
            if note.view():
                _log_error(h, note.view(), LOG_LEVEL_WARN if entered else LOG_LEVEL_ERROR)
            if save_note.view(): _log_error(h, save_note.view(), LOG_LEVEL_WARN)
            if entered and entered.value().world_lacks_meshes: _log_error(h, MESHES_OUT_OF_MEMORY, LOG_LEVEL_WARN)
    var audio_active = (not restarted and scene_sim_running(wp[].ecs) != 0) or wp[].audio.active_voice_count > 0
    if wp[].project_mode != 0 and (audio_active or wp[].audio.stream_opened != 0):
        var cam_st = scene_state_get(wp[].ecs)
        var lpos = audio_orbit_listener_pos(
            cam_st.cam_yaw, cam_st.cam_pitch, cam_st.cam_dist,
            Vec3f(cam_st.cam_target_x, cam_st.cam_target_y, cam_st.cam_target_z),
        )
        _ = audio_tick_host(
            wp[].audio, fp[], lpos, cam_st.cam_yaw, cam_st.cam_pitch,
            paused=restarted or cam_st.sim_running == 0 or not audio_active,
        )
    fp[].vp_x = 0; fp[].vp_y = 0; fp[].vp_w = fb_w; fp[].vp_h = fb_h
    var cam_w = Float32(fb_w) if fb_w > 0 else Float32(1.0)
    var cam_h = Float32(fb_h) if fb_h > 0 else Float32(1.0)
    rhi_sync_scene(wp[].ecs, fp[], cam_w, cam_h, wp[].clock.blend, wp[].clock.alpha(), SceneView.game)
    rhi_sync_frame_inputs(wp[].ecs, fp[])
    var skin_animated = skin_runtime_show(wp[].skin, fp[], wp[].clock.alpha())

    if wp[].show_guides != 0:
        fp[].frame_flags |= FRAME_FLAG_SHOW_GUIDES_OVERLAY
    else:
        fp[].frame_flags &= ~FRAME_FLAG_SHOW_GUIDES_OVERLAY
    var quits = (fp[].frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0
    wp[].pointer_held = not quits and _holds_pointer(wp[].ecs, events, wp[].pointer_held, wp[].clock.awaiting_first_tick)
    if wp[].pointer_held:
        fp[].frame_flags |= FRAME_FLAG_POINTER_CAPTURE
    else:
        fp[].frame_flags &= ~FRAME_FLAG_POINTER_CAPTURE

    fp[].ui_primitive_count = 0
    var hud = sim_hud(wp[].ecs)
    if hud and fp[].ui_primitives_ptr != 0:
        var unread = wp[].hud_font.state == HudFontState.unread
        var atlas = wp[].hud_font.prepare(fp[], h[].alloc_pages_fn, h[].free_pages_fn)
        if unread and wp[].hud_font.state == HudFontState.missing:
            _log_error(h, "Cannot load assets/ui_atlas.mui. The HUD draws its text with the built-in 5x7 font", LOG_LEVEL_WARN)
        hud_draw_frame(hud.value()[].view(), fp[], atlas)
    fp[].selected_entity_id = 0
    fp[].cursor_shape = CURSOR_DEFAULT
    var is_idle = (
        scene_sim_running(wp[].ecs) == 0 and fp[].dirty_packet_count == 0 and skin_animated == 0
        and not moving and fp[].input_count == 0 and fp[].pick_drain_frames == 0 and fp[].frame_index > 1
        and not wp[].live_files.settling
    )
    fp[].request_idle_wait = 1 if is_idle else 0
    return 0


@export("malphas_reload")
def malphas_reload(host: Optional[Pointer[HostTable, MutUntrackedOrigin]], prev_world_ptr: UInt64) abi("C") -> Int32:
    if not host:
        return -1
    var h = host.value()
    if h[].abi_version != MALPHAS_ABI_VERSION:
        return -2
    if prev_world_ptr == 0:
        return malphas_init(host)
    var current = h[].frame_state[].world_state_ptr
    if current != 0 and current != prev_world_ptr:
        return -5
    if _register_player_schema(h) < 0:
        return -2
    var wp = _player_world(prev_world_ptr)
    if wp[].ecs.raw().schema_hash != ECS_WORLD_SCHEMA_HASH:
        return -3
    scene_rebind_world_hooks(wp[].ecs)
    h[].frame_state[].world_state_ptr = prev_world_ptr
    h[].frame_state[].request_idle_wait = 0
    return 0


@export("malphas_shutdown")
def malphas_shutdown(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C"):
    if not host:
        return
    var h = host.value()
    var ptr = h[].frame_state[].world_state_ptr
    if ptr != 0:
        var wp = _player_world(ptr)
        skin_runtime_release(wp[].skin, h[].frame_state[], h[].free_pages_fn)
        audio_reset_playback(wp[].audio)
        audio_world_destroy(wp[].audio, h[].free_pages_fn)
        physics_world_destroy(wp[].physics, h[].free_pages_fn)
        free_pages(h[].free_pages_fn, wp[].authored_snap_ptr, wp[].authored_snap_cap)
        free_pages(h[].free_pages_fn, wp[].contact_scratch_ptr, wp[].contact_scratch_cap)
        wp[].hud_buffer.release(h[].free_pages_fn)
        wp[].hud_font.release(h[].frame_state[], h[].free_pages_fn)
        wp[].clock.blend.release(h[].free_pages_fn)
        sim_world_destroy(wp[].ecs, h[].free_pages_fn)
        free_pages(h[].free_pages_fn, ptr, PLAYER_PAGE_BYTES)
        h[].frame_state[].world_state_ptr = 0
