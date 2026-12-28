from std.benchmark import keep
from std.memory import OpaquePointer
from std.math import sqrt
from std.sys import size_of
from std.utils.numerics import isfinite
from abi.host import (
    AllocPagesFn, ComponentSchema, FrameState, FreePagesFn, HostTable, InputEvent, MALPHAS_ABI_VERSION,
    StreamCompletion, CURSOR_DEFAULT, EVENT_FOCUS_LOST, EVENT_KEY, EVENT_POINTER_BTN, FRAME_FLAG_CLOSE_APPROVED,
    FRAME_FLAG_CLOSE_REQUEST, FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_PROJECT, FRAME_FLAG_SHOW_GUIDES_OVERLAY,
    FRAME_FLAG_TOGGLE_FULLSCREEN, KEY_ESC, KEY_F11, MOUSE_RELEASE_BIT, verify_abi_sizes,
)
from input import (
    INPUT_CTX_GAMEPLAY, INPUT_DEV_MOUSE_DX, INPUT_DEV_MOUSE_DY, INPUT_DEV_SCROLL_Y,
    INPUT_KEY_SPACE, INPUT_MOD_SHIFT, INPUT_MOUSE_LEFT, INPUT_MOUSE_MIDDLE, INPUT_MOUSE_RIGHT,
    INPUT_PAD_AXIS_LX, INPUT_PAD_AXIS_LY, INPUT_PAD_AXIS_RX, INPUT_PAD_AXIS_RY, INPUT_PAD_BTN_A,
    InputActionMap, RawInputEvent, verify_input_layouts,
)
from math.vec import TileF32, Vec3f
from ecs import World
from ecs.query import sincos_tile
from ecs.world import ECS_WORLD_SCHEMA_HASH, verify_ecs_layouts
from ecs.world_memory import free_pages
from scene.scene_prefabs import scene_populate_default_scene
from scene.scene_runtime import scene_rebind_world_hooks, scene_world_init
from scene.scene_state import CAM_DIST_MAX, scene_set_sim_running, scene_sim_running, scene_state_get, scene_state_set
from audio import (
    MalphasAudioWorld, ROOM_SANCTUM_CHAMBER, audio_mount_default_acoustics, audio_orbit_listener_pos,
    audio_reset_playback, audio_tick_host, audio_world_destroy, audio_world_init, verify_audio_layouts,
)
from physics import PhysicsWorld, physics_world_destroy, verify_physics_layouts
from renderer.planner import SceneView, rhi_step_and_sync, rhi_sync_frame_inputs, verify_rhi_layouts
from hud_overlay import hud_draw_frame
from anim_runtime.skin_runtime import SkinRuntime, skin_runtime_release, skin_runtime_sync, skin_runtime_sync_ecs, skin_runtime_tick
from scene.scene_components import (
    rhi_register_scene_components,
    rhi_seed_sanctum_lighting,
    verify_scene_component_layouts,
)
from sim_runtime import (
    HudBuffer, LogText, ProjectIo, ProjectManifest, make_third_person_input_map, project_first_scene_path, read_project_manifest,
    sim_build_physics, sim_joints_refused, sim_load_mscene, sim_mark_synced_positions, sim_motions_overflowed,
    sim_bind_host_swarm_resource, sim_bind_hud_resource, sim_bind_physics_resource, sim_clips, sim_clips_overflowed,
    sim_drain_clips, sim_drop_closed_systems, sim_hud, sim_restart_authored, sim_step_physics_with_audio,
    sim_next_kept, sim_tick_project_systems, sim_world_destroy,
)
from sirius.light_guide import verify_sirius_layouts
from vfs.asset_server import AnyAssetHandle, AssetServer
from vfs.pak_stream import PakStreamCache, StreamPageHandle
from vfs.vfs import MSCENE_SIRIUS_GUIDING, MsceneCamera, VFS_OK, verify_vfs_layouts

# Standalone game runtime entrypoint (zero editor dependencies).
comptime PLAYER_SCHEMA_HASH: UInt64 = 0x95A0F92EF020587A
comptime PLAYER_PAGE_BYTES: UInt64 = 16384
comptime PLAYER_CONTACT_SCRATCH_BYTES: UInt64 = 4096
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


comptime PLAYER_STREAM_TAG_ASSET: UInt64 = 1 << 62
comptime PLAYER_STREAM_TAG_PAGE: UInt64 = 2 << 62


struct _PlayerStreamState(Movable):
    var server: AssetServer[16, 32, 16]
    var cache: PakStreamCache[16]
    var inflight_assets: Array[AnyAssetHandle, 16]
    var inflight_pages: Array[StreamPageHandle, 16]
    var completions: Array[StreamCompletion, 16]

    def __init__(out self, cache_budget_bytes: UInt64 = 4 * 1024 * 1024):
        self.server = AssetServer[16, 32, 16]()
        self.cache = PakStreamCache[16](cache_budget_bytes)
        self.inflight_assets = Array[AnyAssetHandle, 16](fill=AnyAssetHandle.invalid())
        self.inflight_pages = Array[StreamPageHandle, 16](fill=StreamPageHandle.invalid())
        self.completions = Array[StreamCompletion, 16](fill=StreamCompletion.empty())


def _player_stream_init(alloc_fn: AllocPagesFn) -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var mem = alloc_fn(UInt64(size_of[_PlayerStreamState]()), 64)
    if not mem:
        return None
    var ptr = mem.value().unsafe_bitcast[_PlayerStreamState]()
    ptr[] = _PlayerStreamState()
    return mem


def _player_stream_pump(mut wp: PlayerWorldState, frame: FrameState):
    if not wp.stream:
        return
    var io = frame.io_table()
    if not io:
        return
    var tbl = io.value().stream_table()
    if not tbl:
        return
    var st = wp.stream.value().unsafe_bitcast[_PlayerStreamState]()
    var n = Int(tbl.value().poll(Span(st[].completions)))
    for i in range(n):
        var c = st[].completions[i]
        var slot = Int(c.user_tag & 0xF)
        var kind = c.user_tag & (3 << 62)
        if kind == PLAYER_STREAM_TAG_ASSET:
            var h = st[].inflight_assets[slot]
            if c.status == 0:
                _ = st[].server.complete_load(h, c.user_tag, c.bytes_read)
            else:
                _ = st[].server.fail_load(h, c.status)
            st[].inflight_assets[slot] = AnyAssetHandle.invalid()
        elif kind == PLAYER_STREAM_TAG_PAGE:
            var ph = st[].inflight_pages[slot]
            if c.status == 0:
                _ = st[].cache.complete_page_io(ph, c.bytes_read)
            else:
                _ = st[].cache.fail_page_io(ph)
            st[].inflight_pages[slot] = StreamPageHandle.invalid()


def _player_stream_destroy(mut wp: PlayerWorldState, free_fn: FreePagesFn):
    if not wp.stream:
        return
    var mem = wp.stream.value()
    free_fn(mem, UInt64(size_of[_PlayerStreamState]()))
    wp.stream = None


@fieldwise_init
struct PlayerWorldState(Movable):
    var ecs: World
    var input_map: InputActionMap
    var play_keys: InputActionMap
    var physics: PhysicsWorld
    var audio: MalphasAudioWorld
    var show_guides: UInt32
    var skin: SkinRuntime
    var project_mode: UInt32
    var systems_generation: UInt32
    var authored_cam: MsceneCamera
    var authored_snap_ptr: UInt64
    var authored_snap_cap: UInt64
    var authored_snap_len: UInt64
    var contact_scratch_ptr: UInt64
    var contact_scratch_cap: UInt64
    var last_collision_triggers: UInt32
    var acoustics_mounted: UInt8
    var systems_failed: UInt8
    var pointer_held: Bool
    var hud_buffer: HudBuffer
    var stream: Optional[OpaquePointer[MutUntrackedOrigin]]


def _make_player_input_map() -> InputActionMap:
    """Controls of the built-in scene. With a project loaded, only `ACT_RESTART_PROJECT` and `ACT_TOGGLE_FULLSCREEN` act."""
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
    var scene_path = project_first_scene_path(spec)
    var cam = MsceneCamera(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 6.0, 45.0)
    var sirius_flags = UInt32(0)
    var rc = sim_load_mscene(
        wp.ecs, fp[].io_table_ptr, scene_path.unsafe_ptr().as_imm(),
        h[].alloc_pages_fn, h[].free_pages_fn, cam, sirius_flags,
        wp.authored_snap_ptr, wp.authored_snap_cap, wp.authored_snap_len, note,
    )
    keep(scene_path)
    guard rc == VFS_OK else:
        return "Cannot load the first scene of malphas.project"
    wp.authored_cam = cam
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


def _tick_project(mut wp: PlayerWorldState, h: Pointer[HostTable, MutUntrackedOrigin], frame: FrameState, dt: Float32):
    """Runs the systems of the project. The game goes on if they fail or are missing, so the log says it once."""
    var service = _project_service(frame)
    sim_bind_host_swarm_resource(wp.ecs, frame.gpu_telemetry_ptr)
    sim_bind_physics_resource(wp.ecs, wp.physics)
    sim_bind_hud_resource(wp.ecs, wp.hud_buffer, frame.fb_width, frame.fb_height)
    var rc = sim_tick_project_systems(wp.ecs, wp.audio, wp.play_keys, dt, service.tick, h[].dispatch_jobs_fn)
    while True:
        var kept = sim_next_kept(wp.ecs, at_load=rc != 0 or service.tick == 0)
        if not kept: break
        _log_error(h, kept.value().view(), LOG_LEVEL_WARN)
    var problem: StaticString = ""
    if rc != 0:
        problem = "Incompatible project module"
    elif service.status < 0:
        problem = "Could not load project systems"
    elif service.status == 0 and service.tick == 0:
        problem = "No systems library, so the code of this project does not run"
    if problem and wp.systems_failed == 0:
        wp.systems_failed = 1
        _log_error(h, problem)
    for i in range(sim_drain_clips(wp.ecs, wp.audio, service.base, _project_root(service))):
        _log_error(h, "Cannot load a sound clip. It is missing, too large or not a PCM16 or Float32 WAV:")
        _log_error(h, sim_clips(wp.ecs).value()[].requests[i].path)
    if sim_clips_overflowed(wp.ecs):
        _log_error(h, "Too many sound clips. The limits are 32 requests per tick, 32 voices and 64 files")
    if sim_motions_overflowed(wp.ecs):
        _log_error(h, "Too many body motions in one tick. The rest were dropped")
    if sim_joints_refused(wp.ecs):
        _log_error(h, "A Joint was not applied: a value is out of range or memory ran out")


def _register_player_schema(host: Pointer[HostTable, MutUntrackedOrigin]) -> Int32:
    var schema = ComponentSchema(PLAYER_SCHEMA_HASH, 1, UInt32(size_of[PlayerWorldState]()), 64, 1, 0)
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


def _holds_pointer(world: World, events: Span[InputEvent, ImmAnyOrigin], held: Bool) -> Bool:
    """Whether the game has the pointer. A click takes it if the project asked, and Escape or a lost focus give it back."""
    if scene_state_get(world).capture_pointer == 0:
        return False
    var holds = held
    for ev in events[: min(len(events), 64)]:
        if ev.kind == EVENT_POINTER_BTN and (ev.code & MOUSE_RELEASE_BIT) == 0:
            holds = True
        elif ev.kind == EVENT_FOCUS_LOST or (ev.kind == EVENT_KEY and ev.code == KEY_ESC):
            holds = False
    return holds


@export("malphas_init")
def malphas_init(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C") -> Int32:
    verify_abi_sizes()
    verify_input_layouts()
    verify_audio_layouts()
    verify_physics_layouts()
    verify_ecs_layouts()
    verify_rhi_layouts()
    verify_scene_component_layouts()
    verify_sirius_layouts()
    verify_vfs_layouts()
    comptime assert size_of[PlayerWorldState]() <= Int(PLAYER_PAGE_BYTES), "PlayerWorldState must fit 16 KiB"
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
    if scene_world_init(ecs, h[].alloc_pages_fn, 1, 4096, h[].free_pages_fn) != 0:
        h[].free_pages_fn(mem.value(), PLAYER_PAGE_BYTES)
        return -4

    _ = scene_populate_default_scene(ecs, h[].alloc_pages_fn, h[].free_pages_fn, 8)
    var sc_cids = rhi_register_scene_components(ecs, h[].alloc_pages_fn, h[].free_pages_fn)
    rhi_seed_sanctum_lighting(ecs, sc_cids, h[].alloc_pages_fn, h[].free_pages_fn)
    var world_ptr = mem.value().unsafe_bitcast[PlayerWorldState]()
    # An assignment would first destroy whatever the new page holds.
    world_ptr.unsafe_write(PlayerWorldState(
        ecs^, _make_player_input_map(), make_third_person_input_map(),
        PhysicsWorld.empty(), MalphasAudioWorld(), 0, SkinRuntime.empty(),
        0, 0, MsceneCamera(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 6.0, 45.0), 0, 0, 0, 0, 0, 0, 0, 0, False, HudBuffer(),
        _player_stream_init(h[].alloc_pages_fn),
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
        if wp[].input_map.action_just_pressed(ACT_RESTART_PROJECT):
            restarted = sim_restart_authored(
                wp[].ecs, wp[].physics, wp[].audio,
                wp[].authored_snap_ptr, wp[].authored_snap_len, wp[].authored_cam,
                h[].alloc_pages_fn, h[].free_pages_fn, fp[].render_table(),
            )
            if restarted:
                wp[].play_keys = make_third_person_input_map()
                wp[].last_collision_triggers = 0
            else:
                _log_error(h, "Cannot restart the project. The game goes on")
        wp[].play_keys.begin_frame(dt, fp[].key_modifiers)
        if len(events) > 0:
            wp[].play_keys.ingest_events(events.unsafe_ptr().unsafe_bitcast[RawInputEvent](), min(len(events), 64))
        wp[].play_keys.evaluate(dt)
        var cur_running = scene_sim_running(wp[].ecs)
        if not restarted and cur_running != 0 and dt > 0.0:
            wp[].last_collision_triggers = sim_step_physics_with_audio(
                wp[].ecs, wp[].physics, wp[].audio,
                wp[].contact_scratch_ptr, wp[].contact_scratch_cap, dt, False, True, h[].dispatch_jobs_fn,
            )
            if (fp[].frame_flags & FRAME_FLAG_PROJECT) != 0 and fp[].io_table_ptr != 0:
                _tick_project(wp[], h, fp[], dt)
            sim_mark_synced_positions(wp[].ecs, wp[].physics)
        var audio_active = (not restarted and cur_running != 0) or wp[].audio.active_voice_count > 0
        if audio_active or wp[].audio.stream_opened != 0:
            var cam_st = scene_state_get(wp[].ecs)
            var lpos = audio_orbit_listener_pos(
                cam_st.cam_yaw, cam_st.cam_pitch, cam_st.cam_dist,
                Vec3f(cam_st.cam_target_x, cam_st.cam_target_y, cam_st.cam_target_z),
            )
            _ = audio_tick_host(
                wp[].audio, fp[], lpos, cam_st.cam_yaw, cam_st.cam_pitch,
                paused=restarted or cam_st.sim_running == 0 or not audio_active,
            )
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
    fp[].vp_x = 0; fp[].vp_y = 0; fp[].vp_w = fb_w; fp[].vp_h = fb_h
    var cam_w = Float32(fb_w) if fb_w > 0 else Float32(1.0)
    var cam_h = Float32(fb_h) if fb_h > 0 else Float32(1.0)
    var saved_sim = scene_sim_running(wp[].ecs)
    if restarted:
        scene_set_sim_running(wp[].ecs, 0)
    rhi_step_and_sync(
        wp[].ecs, fp[], cam_w, cam_h, h[].dispatch_jobs_fn, True, animate_demo=wp[].project_mode == 0,
        view=SceneView.game,
    )
    if restarted:
        scene_set_sim_running(wp[].ecs, saved_sim)
    rhi_sync_frame_inputs(wp[].ecs, fp[])
    _player_stream_pump(wp[], fp[])
    _ = skin_runtime_sync(wp[].skin, fp[], h[].alloc_pages_fn, h[].free_pages_fn)
    _ = skin_runtime_sync_ecs(wp[].ecs, wp[].skin)
    var skin_animated = skin_runtime_tick(wp[].skin, fp[], dt)

    if wp[].show_guides != 0:
        fp[].frame_flags |= FRAME_FLAG_SHOW_GUIDES_OVERLAY
    else:
        fp[].frame_flags &= ~FRAME_FLAG_SHOW_GUIDES_OVERLAY
    wp[].pointer_held = _holds_pointer(wp[].ecs, events, wp[].pointer_held)
    if wp[].pointer_held:
        fp[].frame_flags |= FRAME_FLAG_POINTER_CAPTURE
    else:
        fp[].frame_flags &= ~FRAME_FLAG_POINTER_CAPTURE

    fp[].ui_primitive_count = 0
    var hud = sim_hud(wp[].ecs)
    if hud:
        hud_draw_frame(hud.value()[].view(), fp[])
    fp[].selected_entity_id = 0
    fp[].cursor_shape = CURSOR_DEFAULT
    var is_idle = (
        scene_sim_running(wp[].ecs) == 0 and fp[].dirty_packet_count == 0 and skin_animated == 0
        and not moving and fp[].input_count == 0 and fp[].pick_drain_frames == 0 and fp[].frame_index > 1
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
        _player_stream_destroy(wp[], h[].free_pages_fn)
        sim_world_destroy(wp[].ecs, h[].free_pages_fn)
        free_pages(h[].free_pages_fn, ptr, PLAYER_PAGE_BYTES)
        h[].frame_state[].world_state_ptr = 0
