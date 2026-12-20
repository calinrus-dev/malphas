from std.memory import OpaquePointer
from std.math import sqrt
from std.sys import size_of
from std.utils.numerics import isfinite
from abi.host import (
    ComponentSchema, HostTable, InputEvent, MALPHAS_ABI_VERSION,
    CURSOR_DEFAULT, FRAME_FLAG_CLOSE_APPROVED, FRAME_FLAG_CLOSE_REQUEST,
    FRAME_FLAG_SHOW_GUIDES_OVERLAY, verify_abi_sizes,
)
from input import (
    INPUT_CTX_GAMEPLAY, INPUT_DEV_MOUSE_DX, INPUT_DEV_MOUSE_DY, INPUT_DEV_SCROLL_Y,
    INPUT_KEY_SPACE, INPUT_MOD_SHIFT, INPUT_MOUSE_LEFT, INPUT_MOUSE_MIDDLE, INPUT_MOUSE_RIGHT,
    InputActionMap, RawInputEvent, verify_input_layouts,
)
from math.vec import TileF32
from ecs.query import sincos_tile
from ecs.world import (
    ECS_WORLD_SCHEMA_HASH, EcsWorld, ecs_populate_default_scene,
    ecs_world_destroy, ecs_world_init, verify_ecs_layouts,
)
from audio import verify_audio_layouts
from physics import verify_physics_layouts
from renderer.planner import rhi_step_and_sync, rhi_sync_frame_inputs, verify_rhi_layouts
from anim_runtime.skin_runtime import SkinRuntime, skin_runtime_release, skin_runtime_sync, skin_runtime_sync_ecs, skin_runtime_tick
from scene.scene_components import (
    rhi_register_scene_components,
    rhi_seed_sanctum_lighting,
    verify_scene_component_layouts,
)
from sirius.light_guide import verify_sirius_layouts
from vfs.vfs import verify_vfs_layouts

# Standalone game runtime entrypoint: STRICTLY zero imports from src/editor/.
comptime PLAYER_PAGE_BYTES: UInt64 = 8192
comptime ACT_TOGGLE_SIM: Int = 0
comptime ACT_TOGGLE_SIRIUS: Int = 1
comptime ACT_TOGGLE_GUIDES: Int = 2
comptime ACT_ORBIT: Int = 3
comptime ACT_PAN: Int = 4
comptime AXIS_MOVE_X: Int = 0
comptime AXIS_MOVE_Z: Int = 1
comptime AXIS_MOVE_Y: Int = 2
comptime AXIS_LOOK_X: Int = 3
comptime AXIS_LOOK_Y: Int = 4
comptime AXIS_ZOOM: Int = 5


@fieldwise_init
struct PlayerWorldState(Copyable, Movable):
    var ecs: EcsWorld
    var input_map: InputActionMap
    var show_guides: UInt32
    var skin: SkinRuntime


def _make_player_input_map() -> InputActionMap:
    var m = InputActionMap.empty()
    _ = m.bind_key_action(ACT_TOGGLE_SIM, INPUT_KEY_SPACE)
    _ = m.bind_key_action(ACT_TOGGLE_SIRIUS, UInt32(ord("G")))
    _ = m.bind_key_action(ACT_TOGGLE_GUIDES, UInt32(ord("L")))
    _ = m.bind_mouse_action(ACT_PAN, INPUT_MOUSE_MIDDLE, INPUT_CTX_GAMEPLAY, 0, 0, True)
    _ = m.bind_mouse_action(ACT_PAN, INPUT_MOUSE_LEFT, INPUT_CTX_GAMEPLAY, INPUT_MOD_SHIFT, 0, True)
    _ = m.bind_mouse_action(ACT_PAN, INPUT_MOUSE_RIGHT, INPUT_CTX_GAMEPLAY, INPUT_MOD_SHIFT, 0, True)
    _ = m.bind_mouse_action(ACT_ORBIT, INPUT_MOUSE_LEFT, INPUT_CTX_GAMEPLAY, 0, INPUT_MOD_SHIFT, True)
    _ = m.bind_mouse_action(ACT_ORBIT, INPUT_MOUSE_RIGHT, INPUT_CTX_GAMEPLAY, 0, INPUT_MOD_SHIFT, True)
    _ = m.bind_key_axis(AXIS_MOVE_X, UInt32(ord("D")), UInt32(ord("A")))
    _ = m.bind_key_axis(AXIS_MOVE_Z, UInt32(ord("W")), UInt32(ord("S")))
    _ = m.bind_key_axis(AXIS_MOVE_Y, UInt32(ord("E")), UInt32(ord("Q")))
    _ = m.bind_pointer_axis(AXIS_LOOK_X, INPUT_DEV_MOUSE_DX)
    _ = m.bind_pointer_axis(AXIS_LOOK_Y, INPUT_DEV_MOUSE_DY)
    _ = m.bind_pointer_axis(AXIS_ZOOM, INPUT_DEV_SCROLL_Y)
    return m^


def _register_player_schema(host: Pointer[HostTable, MutUntrackedOrigin]) -> Int32:
    var schema = ComponentSchema(ECS_WORLD_SCHEMA_HASH, 1, UInt32(size_of[PlayerWorldState]()), 64, 1, 0)
    var sref = Pointer(to=schema)
    var rc = host[].register_schema_fn(OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(sref)), 1)
    return -4 if sref[].schema_hash == 0 else rc


def _pan_player_camera(mut ecs: EcsWorld, dx: Float32, dy: Float32):
    var sc = sincos_tile(TileF32(ecs.cam_pitch, ecs.cam_yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var sp = sc[0][0]; var cp = sc[1][0]; var sy = sc[0][1]; var cy = sc[1][1]
    var fx = -(cp * sy); var fy = -sp; var fz = -(cp * cy)
    var sx = -fz; var sz = fx
    var inv_sl = Float32(1.0) / sqrt(max(sx * sx + sz * sz, Float32(1e-12)))
    sx *= inv_sl; sz *= inv_sl
    var scale = max(ecs.cam_dist, Float32(1.0)) * Float32(0.0022)
    ecs.cam_target_x += (-dx * sx + dy * (-(sz * fy))) * scale
    ecs.cam_target_y += (dy * (sz * fx - sx * fz)) * scale
    ecs.cam_target_z += (-dx * sz + dy * (sx * fy)) * scale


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
    comptime assert size_of[PlayerWorldState]() <= Int(PLAYER_PAGE_BYTES), "PlayerWorldState must fit 8 KiB"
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

    var ecs = EcsWorld.empty()
    if ecs_world_init(ecs, h[].alloc_pages_fn, 1, 4096, h[].free_pages_fn) != 0:
        h[].free_pages_fn(mem.value(), PLAYER_PAGE_BYTES)
        return -4

    _ = ecs_populate_default_scene(ecs, h[].alloc_pages_fn, h[].free_pages_fn, 8)
    var sc_cids = rhi_register_scene_components(ecs, h[].alloc_pages_fn, h[].free_pages_fn)
    rhi_seed_sanctum_lighting(ecs, sc_cids, h[].alloc_pages_fn, h[].free_pages_fn)
    var world_ptr = Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(mem.value()))
    world_ptr[] = PlayerWorldState(ecs^, _make_player_input_map(), 0, SkinRuntime.empty())
    h[].frame_state[].world_state_ptr = UInt64(Int(world_ptr))
    h[].frame_state[].sirius_guiding_enabled = 1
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
    if (fp[].frame_flags & FRAME_FLAG_CLOSE_REQUEST) != 0:
        fp[].frame_flags &= ~FRAME_FLAG_CLOSE_REQUEST
        fp[].frame_flags |= FRAME_FLAG_CLOSE_APPROVED
        return 0

    var wp = Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(fp[].world_state_ptr))
    var dt = fp[].dt_seconds
    if not (dt > 0.0 and isfinite(dt)):
        dt = 0.0
    wp[].input_map.begin_frame(dt, fp[].key_modifiers)
    if fp[].input_count > 0 and fp[].input_events_ptr != 0:
        var raw_ptr = Pointer[RawInputEvent, ImmAnyOrigin](unsafe_from_address=Int(fp[].input_events_ptr))
        wp[].input_map.ingest_events(raw_ptr, min(Int(fp[].input_count), 64))
    wp[].input_map.evaluate(dt)

    if wp[].input_map.action_just_pressed(ACT_TOGGLE_SIM):
        wp[].ecs.sim_running = 0 if wp[].ecs.sim_running != 0 else 1
    if wp[].input_map.action_just_pressed(ACT_TOGGLE_SIRIUS):
        fp[].sirius_guiding_enabled = 0 if fp[].sirius_guiding_enabled != 0 else 1
    if wp[].input_map.action_just_pressed(ACT_TOGGLE_GUIDES):
        wp[].show_guides = 0 if wp[].show_guides != 0 else 1

    var zoom = wp[].input_map.axis(AXIS_ZOOM)
    if abs(zoom) > 1e-4:
        wp[].ecs.cam_dist = min(max(wp[].ecs.cam_dist - zoom * Float32(0.55), Float32(2.0)), Float32(24.0))

    var dx = wp[].input_map.axis(AXIS_LOOK_X)
    var dy = wp[].input_map.axis(AXIS_LOOK_Y)
    if wp[].input_map.action_down(ACT_PAN) and (abs(dx) > 0.0 or abs(dy) > 0.0):
        _pan_player_camera(wp[].ecs, dx, dy)
    elif wp[].input_map.action_down(ACT_ORBIT) and (abs(dx) > 0.0 or abs(dy) > 0.0):
        wp[].ecs.cam_yaw -= dx * Float32(0.008)
        wp[].ecs.cam_pitch = min(max(wp[].ecs.cam_pitch + dy * Float32(0.006), Float32(-1.2)), Float32(1.35))

    var move = wp[].input_map.axis_2d(AXIS_MOVE_X, AXIS_MOVE_Z, True)
    var up_down = wp[].input_map.axis(AXIS_MOVE_Y)
    var moving = abs(move[0]) > 1e-4 or abs(move[1]) > 1e-4 or abs(up_down) > 1e-4
    if moving:
        var sc = sincos_tile(TileF32(wp[].ecs.cam_yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
        var sy = sc[0][0]; var cy = sc[1][0]
        var speed = Float32(4.0) * dt
        wp[].ecs.cam_target_x += (move[0] * cy - move[1] * sy) * speed
        wp[].ecs.cam_target_z += (-move[0] * sy - move[1] * cy) * speed
        wp[].ecs.cam_target_y += up_down * speed

    var fb_w = fp[].fb_width
    var fb_h = fp[].fb_height
    fp[].vp_x = 0; fp[].vp_y = 0; fp[].vp_w = fb_w; fp[].vp_h = fb_h
    var cam_w = Float32(fb_w) if fb_w > 0 else Float32(1.0)
    var cam_h = Float32(fb_h) if fb_h > 0 else Float32(1.0)
    rhi_step_and_sync(
        wp[].ecs, fp[], cam_w, cam_h, h[].dispatch_jobs_fn, True, animate_demo=True,
    )
    rhi_sync_frame_inputs(wp[].ecs, fp[])
    _ = skin_runtime_sync(wp[].skin, fp[], h[].alloc_pages_fn, h[].free_pages_fn)
    _ = skin_runtime_sync_ecs(wp[].ecs, wp[].skin)
    var skin_animated = skin_runtime_tick(wp[].skin, fp[], dt)

    if wp[].show_guides != 0:
        fp[].frame_flags |= FRAME_FLAG_SHOW_GUIDES_OVERLAY
    else:
        fp[].frame_flags &= ~FRAME_FLAG_SHOW_GUIDES_OVERLAY

    fp[].ui_primitive_count = 0
    fp[].selected_entity_id = 0
    fp[].cursor_shape = CURSOR_DEFAULT
    var is_idle = (
        wp[].ecs.sim_running == 0 and fp[].dirty_packet_count == 0 and skin_animated == 0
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
    var wp = Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(prev_world_ptr))
    if wp[].ecs.schema_hash != ECS_WORLD_SCHEMA_HASH:
        return -3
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
        var wp = Pointer[PlayerWorldState, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
        skin_runtime_release(wp[].skin, h[].frame_state[], h[].free_pages_fn)
        ecs_world_destroy(wp[].ecs, h[].free_pages_fn)
        h[].free_pages_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ptr)), PLAYER_PAGE_BYTES)
        h[].frame_state[].world_state_ptr = 0
