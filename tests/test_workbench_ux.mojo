"""Unit tests for Workbench UX polish: Console level filtering, Welcome banner, F5/F shortcuts, and GPU Swarm HUD."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_FOCUS_LOST,
    EVENT_KEY,
    EVENT_POINTER_BTN,
    EVENT_POINTER_MOV,
    FrameState,
    GpuTelemetry,
    HostIoTable,
    InputEvent,
    KEY_BACKSPACE,
    KEY_DELETE,
    KEY_ESC,
    KEY_F5,
    KEY_SPACE,
    MOD_CTRL,
    MOUSE_LEFT,
    MOUSE_RELEASE_BIT,
    MOUSE_RIGHT,
    VK_CAP_REBAR,
    VkCaps,
)
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from scene.scene_state import scene_state_get, scene_state_set
from test_core import (
    _make_empty_frame,
    _mock_read_file,
    _mock_write_file,
    _test_alloc_pages,
    _test_free_pages,
    _trk_begin,
    _trk_end,
)
from ui.ui import UI_FLAG_CLIP_ACTIVE, UI_KIND_GLYPH_MTSDF, UIPrimitive, UiRect, ui_begin_frame, ui_end_frame
from workbench.ai_panel import draw_ai_panel
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import CMD_NEW_SCENE, CMD_PLAY_TOGGLE, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.console_ux import (
    console_clear_log,
    console_collect_filtered,
    console_level_counts,
    console_set_level_filter,
    draw_console_panel,
)
from workbench.docking import draw_status_bar
from workbench.profiler_overlay import capture_gpu_swarm_stats, draw_profiler_overlay
from workbench.state import (
    AI_PROVIDER_CODEX,
    AI_PROVIDER_OPENROUTER,
    BOTTOM_TAB_CONSOLE,
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    EDITOR_MODE_PLAY,
    LOG_CAP,
    LOG_ERR,
    LOG_INFO,
    LOG_WARN,
    EditorWorldState,
    editor_log,
    editor_log_at,
    editor_log_count,
    editor_set_status,
)
from workbench.ux_state import LogFilter
from workbench.welcome_banner import (
    welcome_banner_rect,
    welcome_dismiss,
    welcome_should_show,
    welcome_toggle,
)


def _send(
    mut state: EditorWorldState,
    mut frame: FrameState,
    kind: UInt32,
    code: UInt32,
    x: Float32 = 0.0,
    y: Float32 = 0.0,
    mods: UInt32 = 0,
) -> UInt32:
    var ev = InputEvent(kind, code, x, y)
    frame.input_events_ptr = UInt64(Int(Pointer(to=ev)))
    frame.input_count = 1
    frame.key_modifiers = mods
    frame.frame_index += 1
    frame.time_seconds += Float32(0.016)
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(frame.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var n = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    _ = ev.code
    frame.key_modifiers = 0
    return n


def _click(mut state: EditorWorldState, mut frame: FrameState, x: Float32, y: Float32):
    _ = _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
    _ = _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)


def _set_recent_project(mut state: EditorWorldState, slot: Int, path: String):
    var b = path.as_bytes()
    var n = min(len(b), 239)
    for i in range(n):
        state.recent_projects.folders[slot].path[i] = b[i]
    state.recent_projects.folders[slot].length = n


def test_console_filtering_and_clear(mut state: EditorWorldState, mut frame: FrameState) raises:
    console_clear_log(state)
    assert_equal(editor_log_count(state), 0)

    editor_log(state, LOG_INFO, "Shader cache warmed")
    editor_log(state, LOG_WARN, "Hot-reload fallback active")
    editor_log(state, LOG_ERR, "Save failed: read-only target")
    editor_log(state, LOG_WARN, "Asset checksum warning")
    editor_log(state, LOG_INFO, "Scene synced")

    var counts = console_level_counts(state)
    assert_equal(counts[0], UInt32(2))
    assert_equal(counts[1], UInt32(2))
    assert_equal(counts[2], UInt32(1))

    var idx = StaticTuple[Int, LOG_CAP](fill=0)
    console_set_level_filter(state, LogFilter.all)
    assert_equal(console_collect_filtered(state, idx), 5)

    console_set_level_filter(state, LogFilter.info)
    assert_equal(console_collect_filtered(state, idx), 2)
    assert_equal(editor_log_at(state, idx[0]).level, LOG_INFO)

    console_set_level_filter(state, LogFilter.warn)
    assert_equal(console_collect_filtered(state, idx), 2)
    assert_equal(editor_log_at(state, idx[0]).level, LOG_WARN)
    assert_equal(editor_log_at(state, idx[1]).level, LOG_WARN)

    console_set_level_filter(state, LogFilter.err)
    assert_equal(console_collect_filtered(state, idx), 1)
    assert_equal(editor_log_at(state, idx[0]).level, LOG_ERR)

    # Combine level filter + text query
    console_set_level_filter(state, LogFilter.warn)
    var q = String("reload").as_bytes()
    for i in range(len(q)):
        state.log_query[i] = q[i]
    state.log_query_len = Int32(len(q))
    assert_equal(console_collect_filtered(state, idx), 1)
    state.log_query_len = 0

    # Render Console panel and click filter pills + Clear button via real UI input
    state.console_open = 1
    state.bottom_tab = BOTTOM_TAB_CONSOLE
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(frame.ui_primitives_ptr))
    var drawer = UiRect(0.0, 520.0, 1280.0, 172.0)

    # Click ERR filter pill in the 26px filter bar (y = 520 + 31 + 13 = 564)
    # Pills start at x = pad_md(12): ALL(38) + gap(4) + INFO(44) + gap(4) + WARN(52) + gap(4) + ERR(44) -> ERR = [158, 202]
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 1.0)
    state.ui_ctx.input.mouse_x = Float32(178.0)
    state.ui_ctx.input.mouse_y = Float32(564.0)
    state.ui_ctx.input.mouse_pressed_mask = 2
    state.ui_ctx.input.mouse_down_mask = 2
    draw_console_panel(state, frame, drawer, _test_alloc_pages, _test_free_pages)
    _ = ui_end_frame(state.ui_ctx)
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 1.05)
    state.ui_ctx.input.mouse_x = Float32(178.0)
    state.ui_ctx.input.mouse_y = Float32(564.0)
    state.ui_ctx.input.mouse_down_mask = 0
    state.ui_ctx.input.mouse_released_mask = 2
    draw_console_panel(state, frame, drawer, _test_alloc_pages, _test_free_pages)
    var drawn_err = ui_end_frame(state.ui_ctx)
    assert_true(drawn_err > 15)
    assert_true(state.ux.log_filter == LogFilter.err)

    # Click Clear button on the right of the filter bar (x = 1280 - 12 - 32 = 1236, y = 564)
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 1.1)
    state.ui_ctx.input.mouse_x = Float32(1236.0)
    state.ui_ctx.input.mouse_y = Float32(564.0)
    state.ui_ctx.input.mouse_pressed_mask = 2
    state.ui_ctx.input.mouse_down_mask = 2
    draw_console_panel(state, frame, drawer, _test_alloc_pages, _test_free_pages)
    _ = ui_end_frame(state.ui_ctx)
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 1.15)
    state.ui_ctx.input.mouse_x = Float32(1236.0)
    state.ui_ctx.input.mouse_y = Float32(564.0)
    state.ui_ctx.input.mouse_down_mask = 0
    state.ui_ctx.input.mouse_released_mask = 2
    draw_console_panel(state, frame, drawer, _test_alloc_pages, _test_free_pages)
    _ = ui_end_frame(state.ui_ctx)
    assert_equal(editor_log_count(state), 0)

    console_set_level_filter(state, LogFilter.all)
    state.console_open = 0


def test_welcome_banner(mut state: EditorWorldState, mut frame: FrameState) raises:
    # Default scene is not untitled -> banner stays hidden on startup
    assert_true(not state.document.untitled)
    assert_true(not welcome_should_show(state))

    # Creating a new untitled scene with no active project automatically shows the Quick-Start banner
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_NEW_SCENE, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)
    assert_true(state.document.untitled)
    assert_true(welcome_should_show(state))

    # Populate recent projects and verify banner renders cleanly without blocking keyboard/IPC
    state.recent_projects.loaded = True
    state.recent_projects.count = 2
    _set_recent_project(state, 0, "/workspace/sanctum-demo")
    _set_recent_project(state, 1, "/workspace/goetia-voxels")

    var prim_count = _send(state, frame, EVENT_KEY, 0)
    assert_true(prim_count > 30)
    assert_true(welcome_should_show(state))
    assert_true(not state.ui_ctx.input.keyboard_consumed)

    # Esc dismisses the banner immediately
    _ = _send(state, frame, EVENT_KEY, KEY_ESC)
    assert_true(not welcome_should_show(state))

    # Toggleable on demand and dismissible with 1 click on its close button
    welcome_toggle(state)
    assert_true(welcome_should_show(state))
    _ = _send(state, frame, EVENT_KEY, 0)
    var vp = UiRect(Float32(frame.vp_x), Float32(frame.vp_y), Float32(frame.vp_w), Float32(frame.vp_h))
    var card = welcome_banner_rect(vp, state)
    assert_true(not card.is_empty())
    assert_true(card.h > Float32(80.0))  # includes Recent projects row

    var th = state.ui_ctx.theme
    var close_cx = card.x1() - th.pad_sm - th.scaled(11.0)
    var close_cy = card.y + th.pad_sm + th.scaled(12.0)
    _click(state, frame, close_cx, close_cy)
    assert_true(not welcome_should_show(state))

    # Reset banner state cleanly
    welcome_dismiss(state)
    state.recent_projects.count = 0


def test_shortcuts_f5_and_focus(mut state: EditorWorldState, mut frame: FrameState) raises:
    # 1. F5 Play/Stop toggle: Edit -> Play -> Edit
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    _ = _send(state, frame, EVENT_KEY, KEY_F5)
    assert_equal(state.mode, EDITOR_MODE_PLAY)

    # Space pauses, then F5 stops back to Edit (restoring authored state)
    _ = _send(state, frame, EVENT_KEY, KEY_SPACE)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    _ = _send(state, frame, EVENT_KEY, KEY_F5)
    assert_equal(state.mode, EDITOR_MODE_EDIT)

    # 2. 'F' Focus camera on selected entity (smooth target update)
    var eid = state.selected_entity_id
    ecs_set_local_pos(state.ecs.raw_mut(), eid, Float32(7.5), Float32(2.25), Float32(-4.0))
    _ = _send(state, frame, EVENT_KEY, 0)  # sync world transforms
    var tel = ecs_get_telemetry(state.ecs.raw(), eid)
    var st0 = scene_state_get(state.ecs)
    st0.cam_target_x = Float32(0.0)
    st0.cam_target_y = Float32(0.0)
    st0.cam_target_z = Float32(0.0)
    scene_state_set(state.ecs, st0)
    state.cam_anim_active = 0

    _ = _send(state, frame, EVENT_KEY, UInt32(ord("F")))
    assert_equal(state.cam_anim_active, UInt32(1))
    assert_almost_equal(state.cam_anim_goal_tx, tel.world_x, atol=1e-3)
    assert_almost_equal(state.cam_anim_goal_ty, tel.world_y, atol=1e-3)
    assert_almost_equal(state.cam_anim_goal_tz, tel.world_z, atol=1e-3)
    for _ in range(40):
        _ = _send(state, frame, EVENT_KEY, 0)
    var st_after = scene_state_get(state.ecs)
    assert_almost_equal(st_after.cam_target_x, tel.world_x, atol=0.05)
    assert_almost_equal(st_after.cam_target_y, tel.world_y, atol=0.05)
    assert_almost_equal(st_after.cam_target_z, tel.world_z, atol=0.05)

    # 3. Zero conflict when a text input owns focus (text_edit.active == True)
    state.cam_anim_active = 0
    st_after.cam_target_x = Float32(-9.0)
    scene_state_set(state.ecs, st_after)
    state.ui_ctx.input.text_edit.active = True
    _ = _send(state, frame, EVENT_KEY, KEY_F5)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    _ = _send(state, frame, EVENT_KEY, UInt32(ord("f")))
    assert_equal(state.cam_anim_active, UInt32(0))
    state.ui_ctx.input.text_edit.active = False


def test_focus_loss_stops_the_fly_camera(mut state: EditorWorldState, mut frame: FrameState) raises:
    var x = Float32(frame.vp_x) + 0.5 * Float32(frame.vp_w)
    var y = Float32(frame.vp_y) + 0.5 * Float32(frame.vp_h)
    _ = _send(state, frame, EVENT_POINTER_BTN, MOUSE_RIGHT, x, y)
    _ = _send(state, frame, EVENT_KEY, UInt32(ord("W")), x, y)
    var start = scene_state_get(state.ecs).cam_target_z
    _ = _send(state, frame, EVENT_POINTER_MOV, 0, x, y)
    assert_true(scene_state_get(state.ecs).cam_target_z != start)
    _ = _send(state, frame, EVENT_FOCUS_LOST, 0, x, y)
    var stopped = scene_state_get(state.ecs).cam_target_z
    _ = _send(state, frame, EVENT_POINTER_MOV, 0, x, y)
    assert_equal(scene_state_get(state.ecs).cam_target_z, stopped)
    _ = _send(state, frame, EVENT_POINTER_BTN, MOUSE_RIGHT | MOUSE_RELEASE_BIT, x, y)


def test_profiler_gpu_swarm_hud(mut state: EditorWorldState, mut frame: FrameState) raises:
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(frame.ui_primitives_ptr))
    var rect = UiRect(0.0, 440.0, 1280.0, 250.0)
    state.profiler_open = 1

    # 1. Inactive / headless (null telemetry pointer) -> graceful 0
    frame.gpu_telemetry_ptr = 0
    var caps_zero = VkCaps(0, 0, 32, 0, 0, 0, 0, 0, 0, 0, 0)
    var s_zero = capture_gpu_swarm_stats(frame, caps_zero)
    assert_equal(s_zero.active_instances, UInt32(0))
    assert_equal(s_zero.budget_instances, UInt32(0))
    assert_equal(s_zero.active, False)
    assert_almost_equal(s_zero.utilization_pct(), Float32(0.0), atol=1e-5)

    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    frame.frame_index += 1
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 2.0)
    draw_profiler_overlay(state, frame, caps, rect)
    var n_idle = Int(ui_end_frame(state.ui_ctx))
    assert_true(n_idle > 40 and n_idle < 16384)
    assert_equal(state.profiler_history.last_swarm.active_instances, UInt32(0))
    assert_equal(state.profiler_history.last_swarm.budget_instances, UInt32(65536))
    assert_equal(state.profiler_history.last_swarm.active, False)

    # 2. Active GPU Swarm telemetry (16,384 / 65,536 = 25.0%, 420.0 us)
    var gt = GpuTelemetry.empty()
    gt.telemetry_valid = 1
    gt.total_gpu_us = Float32(3100.0)
    gt.swarm_count = 16384
    gt.swarm_step_us = Float32(420.0)
    gt.vram_used_bytes = UInt64(32) * UInt64(1048576)
    gt.vram_reserved_bytes = UInt64(128) * UInt64(1048576)
    frame.gpu_telemetry_ptr = UInt64(Int(Pointer(to=gt)))
    frame.frame_index += 1

    var s_live = capture_gpu_swarm_stats(frame, caps)
    assert_equal(s_live.active_instances, UInt32(16384))
    assert_equal(s_live.budget_instances, UInt32(65536))
    assert_equal(s_live.active, True)
    assert_almost_equal(s_live.utilization_pct(), Float32(25.0), atol=1e-3)

    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 2.5)
    draw_profiler_overlay(state, frame, caps, rect)
    var n_live = Int(ui_end_frame(state.ui_ctx))
    assert_true(n_live > n_idle and n_live < 16384)
    assert_equal(state.profiler_history.last_swarm.active_instances, UInt32(16384))
    assert_equal(state.profiler_history.swarm_peak_instances, UInt32(16384))
    for k in range(n_live):
        var p = prims[unsafe_offset=k]
        assert_true((p.flags & UI_FLAG_CLIP_ACTIVE) != 0)
        assert_true(p.clip_x0 >= rect.x and p.clip_x1 <= rect.x1())
        assert_true(p.clip_y0 >= rect.y and p.clip_y1 <= rect.y1())

    # 3. Return to inactive -> graceful 0 while preserving peak
    gt.swarm_count = 0
    gt.swarm_step_us = Float32(0.0)
    frame.frame_index += 1
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 3.0)
    draw_profiler_overlay(state, frame, caps, rect)
    _ = ui_end_frame(state.ui_ctx)
    assert_equal(state.profiler_history.last_swarm.active_instances, UInt32(0))
    assert_equal(state.profiler_history.last_swarm.active, False)
    assert_equal(state.profiler_history.swarm_peak_instances, UInt32(16384))

    _ = gt.swarm_count
    frame.gpu_telemetry_ptr = 0
    state.profiler_open = 0


def _ai_panel_text(mut state: EditorWorldState, mut frame: FrameState) -> String:
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(frame.ui_primitives_ptr))
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 4.0)
    draw_ai_panel(state, frame, UiRect(0.0, 0.0, 360.0, 600.0), _test_alloc_pages, _test_free_pages)
    var text = String("")
    for k in range(Int(ui_end_frame(state.ui_ctx))):
        var p = prims[unsafe_offset=k]
        if p.kind == UI_KIND_GLYPH_MTSDF:
            text += chr(Int(p.glyph_or_tex_id) + 32)
    return text


def test_ai_panel_provider_controls(mut state: EditorWorldState, mut frame: FrameState) raises:
    state.ai.settings_open = 1
    for pid in [AI_PROVIDER_OPENROUTER, AI_PROVIDER_CODEX]:
        state.ai.provider_id = pid
        var text = _ai_panel_text(state, frame)
        for label in ["Next", "Temp", "MaxT"]:
            assert_equal(String(label) in text, pid == AI_PROVIDER_OPENROUTER)
        assert_true("writes" in text)
    state.ai.provider_id = AI_PROVIDER_OPENROUTER
    state.ai.settings_open = 0


def test_status_bar_shows_a_long_message_whole(mut state: EditorWorldState, mut frame: FrameState) raises:
    editor_set_status(state, "Unsaved edits from an earlier session found for this scene", LOG_WARN)
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(frame.ui_primitives_ptr))
    ui_begin_frame(state.ui_ctx, 1280.0, 720.0, 1.0, prims, 16384, None, 0, 5.0)
    draw_status_bar(state, frame, VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536), UiRect(0.0, 692.0, 1280.0, 28.0))
    var text = String("")
    for k in range(Int(ui_end_frame(state.ui_ctx))):
        var p = prims[unsafe_offset=k]
        if p.kind == UI_KIND_GLYPH_MTSDF and (p.x0 + p.x1) * 0.5 < p.clip_x1:
            text += chr(Int(p.glyph_or_tex_id) + 32)
    assert_true("Unsavededitsfromanearliersessionfoundforthisscene" in text.replace(" ", ""))


def test_idle_frames_alternate_equal_ui_slices(mut state: EditorWorldState, mut frame: FrameState) raises:
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    var slices = [frame.ui_primitives_ptr, UInt64(Int(mem))]
    var counts = StaticTuple[UInt32, 2](fill=0)
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    frame.input_count = 0
    for tick in range(9):
        if tick == 4:
            state.left_w += 40
            ecs_set_local_pos(state.ecs.raw_mut(), state.selected_entity_id, 3, 1, 2)  # The gizmo follows one tick later.
            state.layout_dirty = 1
        frame.frame_index = UInt64(tick)  # Frames 0 and 1 always build, so both slices start with the old layout.
        var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(slices[tick & 1]))
        if tick > 6:
            prims[].glyph_or_tex_id = 99  # Both slices are current by now, so only a needless rebuild clears this mark.
        frame.ui_primitive_count = step_workbench_world(
            state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False
        )
        counts[tick & 1] = frame.ui_primitive_count
        if tick > 4:
            assert_equal(frame.request_idle_wait, UInt32(1))

    assert_equal(counts[0], counts[1])
    var a = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(slices[0]))
    var b = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(slices[1]))
    for i in range(Int(counts[0]) * 8):
        assert_equal(a[unsafe_offset=i], b[unsafe_offset=i])
    assert_equal(Pointer[UIPrimitive, ImmAnyOrigin](unsafe_from_address=Int(mem))[].glyph_or_tex_id, UInt32(99))
    _test_free_pages(mem, 16384 * 64)


def test_scene_editing_keys_act_only_in_edit(mut state: EditorWorldState, mut frame: FrameState) raises:
    var n = UInt32(ord("N"))
    var d = UInt32(ord("D"))
    _ = _send(state, frame, EVENT_KEY, n)
    var eid = state.selected_entity_id
    var entities = state.ecs.entity_count()
    var velocity = ecs_get_telemetry(state.ecs.raw(), eid).has_velocity
    var gizmo = state.gizmo_mode
    var keys: List[UInt32] = [n, d, UInt32(ord("V")), UInt32(ord("E")), UInt32(ord("R")), KEY_BACKSPACE, KEY_DELETE]
    _ = _send(state, frame, EVENT_KEY, KEY_F5)
    for mode in [EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED]:
        assert_equal(state.mode, mode)
        for key in keys:
            _ = _send(state, frame, EVENT_KEY, key, mods=MOD_CTRL if key == d else UInt32(0))
            assert_equal(state.ecs.entity_count(), entities)
            assert_equal(state.selected_entity_id, eid)
            assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).has_velocity, velocity)
            assert_equal(state.gizmo_mode, gizmo)
        _ = _send(state, frame, EVENT_KEY, KEY_SPACE)
    _ = _send(state, frame, EVENT_KEY, KEY_F5)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    _ = _send(state, frame, EVENT_KEY, KEY_DELETE)
    assert_equal(state.ecs.entity_count(), entities - 1)


def test_a_reload_without_the_atlas_file_keeps_its_size(mut state: EditorWorldState, mut frame: FrameState) raises:
    var file = List[UInt8](length=416 + 256 * 320, fill=0)
    var magic = StaticString("MUIA0001").as_bytes()
    for i in range(8):
        file[i] = magic[i]
    var head = file.unsafe_ptr().unsafe_bitcast[UInt32]()
    head[unsafe_offset=2] = 1  # Format
    head[unsafe_offset=3] = 256
    head[unsafe_offset=4] = 320
    head[unsafe_offset=6] = 1  # A byte per texel
    for size in [len(file), 0]:
        assert_equal(frame.io_table().value().write_file(StaticString("atlas\0").unsafe_ptr(), Span(file)[:size]), Int32(0))
        state.atlas_uploaded = 0  # As `malphas_reload` leaves it
        frame.ui_atlas_dirty = 0
        _ = _send(state, frame, EVENT_KEY, 0)
        assert_equal(frame.ui_atlas_dirty, UInt32(320 << 16 | 256))
        assert_equal(frame.ui_atlas_rgba_ptr, state.ui_atlas_ptr)


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))

    var frame = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    frame.ui_primitives_ptr = UInt64(Int(mem))

    test_console_filtering_and_clear(state, frame)
    test_welcome_banner(state, frame)
    test_shortcuts_f5_and_focus(state, frame)
    test_focus_loss_stops_the_fly_camera(state, frame)
    test_profiler_gpu_swarm_hud(state, frame)
    test_ai_panel_provider_controls(state, frame)
    test_status_bar_shows_a_long_message_whole(state, frame)
    test_idle_frames_alternate_equal_ui_slices(state, frame)
    test_scene_editing_keys_act_only_in_edit(state, frame)
    test_a_reload_without_the_atlas_file_keeps_its_size(state, frame)

    _ = io.audio_table_ptr
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
    print("Workbench UX tests passed")
