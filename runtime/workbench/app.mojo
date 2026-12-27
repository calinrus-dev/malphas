from std.sys import size_of
from abi.host import (
    AllocPagesFn,
    ComponentSchema,
    DispatchJobsFn,
    FrameState,
    FreePagesFn,
    VkCaps,
    EVENT_FOCUS_LOST,
    EVENT_KEY,
    EVENT_KEY_UP,
    EVENT_RESIZE,
    FRAME_FLAG_SHOW_GUIDES_OVERLAY, FRAME_FLAG_CLOSE_REQUEST,
    FRAME_FLAG_TOGGLE_FULLSCREEN,
    KEY_BACKSPACE,
    KEY_DELETE,
    KEY_ESC,
    KEY_F1,
    KEY_F5,
    KEY_F11,
    KEY_SPACE,
    MOD_CTRL,
    MOD_SHIFT,
)
from audio import (
    ROOM_SANCTUM_CHAMBER, audio_mount_default_acoustics, audio_orbit_listener_pos,
    audio_tick_host, audio_world_destroy, audio_world_init,
)
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, HierarchyNode, entity_index
from math.vec import Vec3f
from ecs.world_memory import free_pages
from ecs.world import ECS_WORLD_SCHEMA_HASH, ecs_any_dirty_channel, ecs_clear_dirty_channel
from scene.scene_prefabs import scene_populate_default_scene
from scene.scene_runtime import scene_world_init
from scene.scene_state import scene_root, scene_set_sim_running, scene_sim_running, scene_state_get
from renderer.planner import (
    CameraDataGPU,
    build_ortho_2d_camera_gpu,
    rhi_step_and_sync, rhi_sync_frame_inputs, rhi_view_camera,
    write_ortho_2d_camera_gpu,
)
from anim_runtime.skin_runtime import skin_runtime_sync, skin_runtime_sync_ecs
from workbench.anim_cues import anim_cues_tick_with_skin
from scene.scene_components import (
    rhi_register_scene_components,
    rhi_seed_sanctum_lighting,
    verify_scene_component_layouts,
)
from sim_runtime import sim_world_destroy
from ui.ui import (
    UI_ATLAS_BYTES,
    UI_ATLAS_H, UiRect,
    UI_ATLAS_W,
    UI_BTN_LEFT,
    UIPrimitive,
    UiInputEvent,
    ui_begin_frame,
    ui_build_embedded_sdf_atlas,
    ui_ctx_destroy,
    ui_ctx_init,
    ui_end_frame,
)
from workbench.ai_bridge import ai_poll_and_sync
from workbench.ai_panel import draw_ai_panel
from workbench.asset_browser import asset_drag_interact_and_draw, asset_import_tick
from workbench.font_atlas import _try_upgrade_baked_ui_atlas
from workbench.window_close import FILE_CLOSE, FILE_CLOSE_FAILED, draw_close_dialog, handle_close
from workbench.documents import run_file_action, FILE_SAVE_AS, FILE_OPEN, begin_file_dialog, draw_file_dialog
from workbench.command_palette import (
    draw_app_file_menu,
    draw_command_palette,
    step_camera_focus_anim,
)
from workbench.commands import (
    CMD_DELETE,
    CMD_DUPLICATE,
    CMD_FLAG_HAS_LIGHT,
    CMD_FOCUS_SELECTED,
    CMD_LOAD_SCENE, CMD_NEW_SCENE,
    CMD_PLAY_STOP,
    CMD_PLAY_TOGGLE,
    CMD_REDO,
    CMD_SAVE_SCENE,
    CMD_SET_SIRIUS_GI,
    CMD_SET_THEME,
    CMD_SET_VIEW_MODE,
    CMD_SPAWN,
    CMD_SRC_HUMAN,
    CMD_TOGGLE_VELOCITY,
    CMD_UNDO,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.console_ux import draw_console_panel
from workbench.docking import (
    compute_dock_layout,
    draw_shortcuts_overlay,
    draw_splitters_and_viewport_hole,
    draw_status_bar,
    draw_topbar,
)
from workbench.welcome_banner import draw_welcome_banner, welcome_dismiss, welcome_should_show
from workbench.workspace_io import workbench_layout_flush, workbench_workspace_tick
from workbench.recovery import CloseChoice, draw_recovery_banner, recovery_tick
from workbench.gizmos import (
    gizmo_interact_and_draw,
    resolve_picked_entity,
    viewport_update_camera,
)
from workbench.inspector import draw_inspector_panel
from workbench.color_dialog import draw_color_dialog
from workbench.profiler_overlay import draw_profiler_overlay
from workbench.viewport_icons import draw_viewport_icons
from workbench.mesh_sources import rebind_scene_meshes
from workbench.project_systems import (
    draw_project_hud, drop_closed_systems, game_takes_pointer, play_view, project_has_keys, sync_project, tick_project,
)
from workbench.project_updates import sync_updates
from workbench.play_session import (
    build_mscene_camera, pie_destroy,
    pie_draw_physics_debug_wireframe,
    pie_mark_synced_positions, pie_step_physics,
)
from workbench.scene_tree import draw_scene_tree_panel
from workbench.state import (
    BOTTOM_TAB_ASSETS,
    BOTTOM_TAB_CONSOLE,
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED,
    FLY_KEY_A,
    FLY_KEY_D,
    FLY_KEY_E,
    FLY_KEY_Q,
    FLY_KEY_S,
    FLY_KEY_W,
    GIZMO_AXIS_NONE,
    GIZMO_MODE_MOVE,
    GIZMO_MODE_ROTATE,
    GIZMO_MODE_SCALE,
    HIERARCHY_SCHEMA_HASH,
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    ViewportDrag,
    WORKBENCH_SCHEMA_HASH,
    EditorWorldState,
    editor_set_status,
)
from workbench.undo import (
    checkpoint_bank_destroy,
    undo_capture_baseline,
    undo_destroy,
    record_edit,
)


def build_editor_schemas() -> Array[ComponentSchema, 3]:
    return [
        ComponentSchema(WORKBENCH_SCHEMA_HASH, 1, UInt32(size_of[EditorWorldState]()), 64, 1, 0),
        ComponentSchema(ECS_WORLD_SCHEMA_HASH, 2, UInt32(size_of[World]()), 64, 1, 0),
        ComponentSchema(HIERARCHY_SCHEMA_HASH, 3, UInt32(size_of[HierarchyNode]()), 8, 1, 0),
    ]


def editor_world_init(
    mut state: EditorWorldState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    extra_ring_count: Int = 0,
) -> Int32:
    """Initializes EditorWorldState, World, UiContext, 256x128 SDF atlas, and Undo baseline (0 leaks on fail)."""
    state = EditorWorldState()
    if scene_world_init(state.ecs, alloc_fn, 0, 4096, free_fn) != 0:
        return -4

    var e1 = scene_populate_default_scene(state.ecs, alloc_fn, free_fn, extra_ring_count)
    state.selected_entity_id = e1
    state.document.animate_demo = True
    verify_scene_component_layouts()
    var scene_cids = rhi_register_scene_components(state.ecs, alloc_fn, free_fn)
    if extra_ring_count > 0:
        rhi_seed_sanctum_lighting(state.ecs, scene_cids, alloc_fn, free_fn)

    if ui_ctx_init(state.ui_ctx, alloc_fn, 2048) != 0:
        state.ecs.destroy_in_place()
        return -5

    var atlas_bytes = UInt64((UI_ATLAS_BYTES + 4095) & ~4095)
    var atlas_mem = alloc_fn(atlas_bytes, 64)
    if not atlas_mem:
        ui_ctx_destroy(state.ui_ctx, free_fn)
        state.ecs.destroy_in_place()
        return -6
    _ = ui_build_embedded_sdf_atlas(atlas_mem.value().unsafe_bitcast[UInt8](), UI_ATLAS_W, UI_ATLAS_H)
    state.ui_atlas_ptr = UInt64(Int(atlas_mem.value()))
    state.ui_atlas_bytes = atlas_bytes
    state.atlas_uploaded = 0

    if not state.editor_ids.init(alloc_fn):
        free_pages(free_fn, state.ui_atlas_ptr, state.ui_atlas_bytes)
        state.ui_atlas_ptr = 0
        state.ui_atlas_bytes = 0
        ui_ctx_destroy(state.ui_ctx, free_fn)
        state.ecs.destroy_in_place()
        return -7

    state.document.saved_camera = build_mscene_camera(state)
    state.editor_ids.reconcile(state.ecs)
    _ = undo_capture_baseline(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn)
    _ = audio_world_init(state.audio, alloc_fn, free_fn)
    editor_set_status(state, "Ready")
    return 0


def editor_world_destroy(mut state: EditorWorldState, free_fn: FreePagesFn):
    """Releases all PAL memory owned by EditorWorldState (0 leaks)."""
    state.editor_ids.release(free_fn)
    state.prefab_overrides.release(free_fn)
    state.anim_cues.release(free_fn)
    state.tree_selection.release(free_fn)
    free_pages(free_fn, state.tree_rows_ptr, state.tree_rows_bytes)
    state.tree_rows_ptr = 0
    state.tree_rows_bytes = 0
    audio_world_destroy(state.audio, free_fn)
    pie_destroy(state, free_fn)
    checkpoint_bank_destroy(state.checkpoints, free_fn)
    undo_destroy(state.undo, free_fn)
    ui_ctx_destroy(state.ui_ctx, free_fn)
    free_pages(free_fn, state.ui_atlas_ptr, state.ui_atlas_bytes)
    state.ui_atlas_ptr = 0
    state.ui_atlas_bytes = 0
    sim_world_destroy(state.ecs, free_fn)  # During Play, the sandbox.


def _fly_key_bit(code: UInt32) -> UInt32:
    if code == 87 or code == 119:
        return FLY_KEY_W
    if code == 83 or code == 115:
        return FLY_KEY_S
    if code == 65 or code == 97:
        return FLY_KEY_A
    if code == 68 or code == 100:
        return FLY_KEY_D
    if code == 81 or code == 113:
        return FLY_KEY_Q
    if code == 69 or code == 101:
        return FLY_KEY_E
    return 0


def _write_ortho_camera(state: EditorWorldState, frame: FrameState, aspect: Float32):
    """Overwrites the camera of the frame in the 2D and UI views."""
    if state.view_mode != VIEW_MODE_3D and frame.camera_gpu_ptr != 0:
        write_ortho_2d_camera_gpu(
            Pointer[CameraDataGPU, MutUntrackedOrigin](unsafe_from_address=Int(frame.camera_gpu_ptr)),
            aspect, state.ortho_zoom, state.ortho_pan_x, state.ortho_pan_y,
        )


def _update_held_keys_and_resize(mut state: EditorWorldState, frame: FrameState):
    var events = frame.input_events()
    for ev in events[: min(len(events), 64)]:
        if ev.kind == EVENT_RESIZE:
            state.layout_dirty = 1
        elif ev.kind == EVENT_KEY:
            var fb = _fly_key_bit(ev.code)
            if fb != 0:
                state.keys_held_mask |= fb
        elif ev.kind == EVENT_KEY_UP:
            var fb = _fly_key_bit(ev.code)
            if fb != 0:
                state.keys_held_mask &= ~fb
        elif ev.kind == EVENT_FOCUS_LOST:
            state.keys_held_mask = 0
            state.pointer_held = False


def _process_shortcuts(
    mut state: EditorWorldState,
    mut frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Processes normalized cross-platform workbench shortcuts directly from frame input queue."""
    if (
        state.ui_ctx.input.keyboard_consumed
        or state.ui_ctx.input.text_edit.active
    ):
        return
    var events = frame.input_events()
    var mods = frame.key_modifiers
    var ctrl = (mods & MOD_CTRL) != 0
    var shift = (mods & MOD_SHIFT) != 0
    var batch_spawned = 0

    for ev in events[: min(len(events), 64)]:
        if ev.kind != EVENT_KEY:
            continue
        var c = ev.code
        var editing = state.mode == EDITOR_MODE_EDIT  # An earlier key of this frame may have started or stopped Play.
        if ctrl:
            if c == 90 or c == 122:  # Ctrl+Z / Ctrl+Shift+Z
                _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_REDO if shift else CMD_UNDO, CMD_SRC_HUMAN), alloc_fn, free_fn)
            elif c == 89 or c == 121:  # Ctrl+Y
                _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_REDO, CMD_SRC_HUMAN), alloc_fn, free_fn)
            elif shift and (c == 83 or c == 115 or c == 79 or c == 111):
                begin_file_dialog(state, FILE_SAVE_AS if c == 83 or c == 115 else FILE_OPEN)
                return
            elif c == 78 or c == 110:  # Ctrl+N
                _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_NEW_SCENE, CMD_SRC_HUMAN), alloc_fn, free_fn)
            elif c == 83 or c == 115:  # Ctrl+S
                run_file_action(state, frame, CMD_SAVE_SCENE, alloc_fn, free_fn)
            elif c == 79 or c == 111:  # Ctrl+O
                run_file_action(state, frame, CMD_LOAD_SCENE, alloc_fn, free_fn)
            elif (c == 68 or c == 100) and editing:  # Ctrl+D
                _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_DUPLICATE, CMD_SRC_HUMAN), alloc_fn, free_fn)
            elif c == 75 or c == 107:  # Ctrl+K Bilingual Command Palette
                state.cmd_palette_open = 0 if state.cmd_palette_open != 0 else 1
                state.cmd_palette_len = 0
                state.app_menu_open = 0
                state.create_menu_open = 0
                state.add_comp_open = 0
                state.layout_dirty = 1
            elif c == 73 or c == 105:  # Ctrl+I Toggle AI Assistant panel
                state.viewport_maximized = 0
                state.ai.open = 0 if state.ai.open != 0 else 1
                state.layout_dirty = 1
                editor_set_status(state, "AI Assistant opened" if state.ai.open != 0 else "AI Assistant hidden")
            elif c == 49:  # Ctrl+1 Toggle Scene Tree
                state.viewport_maximized = 0
                state.left_collapsed = 0 if state.left_collapsed != 0 else 1
                state.layout_dirty = 1
            elif c == 50:  # Ctrl+2 Toggle Inspector
                state.viewport_maximized = 0
                state.right_collapsed = 0 if state.right_collapsed != 0 else 1
                state.layout_dirty = 1
            elif c == 51:  # Ctrl+3 Toggle Asset Browser
                if state.console_open != 0 and state.bottom_tab == BOTTOM_TAB_ASSETS:
                    state.console_open = 0
                else:
                    state.console_open = 1
                    state.bottom_tab = BOTTOM_TAB_ASSETS
                state.layout_dirty = 1
            elif c == KEY_F11:
                frame.frame_flags |= FRAME_FLAG_TOGGLE_FULLSCREEN
            continue
        if project_has_keys(state, frame) and c != KEY_F1 and c != KEY_F5 and c != KEY_F11 and c != KEY_ESC:
            continue

        if c == KEY_F1:  # F1 Keyboard Shortcuts overlay
            state.shortcuts_open = 0 if state.shortcuts_open != 0 else 1
            state.layout_dirty = 1
        elif c == KEY_F5:  # F5 Play / Stop toggle
            var pcmd = CMD_PLAY_TOGGLE if state.mode == EDITOR_MODE_EDIT else CMD_PLAY_STOP
            _ = editor_dispatch_command(state, frame, EditorCommand.make(pcmd, CMD_SRC_HUMAN), alloc_fn, free_fn)
        elif c == KEY_F11 or ((c == KEY_SPACE or c == 32) and shift):  # F11 / Shift+Space Maximize Viewport
            state.viewport_maximized = 0 if state.viewport_maximized != 0 else 1
            state.layout_dirty = 1
            editor_set_status(state, "Viewport maximized" if state.viewport_maximized != 0 else "Layout restored")
        elif c == 50:  # '2' Switch to 2D Orthographic view
            var vcmd = EditorCommand.make(CMD_SET_VIEW_MODE, CMD_SRC_HUMAN); vcmd.arg0 = VIEW_MODE_2D
            _ = editor_dispatch_command(state, frame, vcmd, alloc_fn, free_fn)
        elif c == 51:  # '3' Switch to 3D Perspective view
            var vcmd = EditorCommand.make(CMD_SET_VIEW_MODE, CMD_SRC_HUMAN); vcmd.arg0 = VIEW_MODE_3D
            _ = editor_dispatch_command(state, frame, vcmd, alloc_fn, free_fn)
        elif c == 71 or c == 103:  # 'G' Sirius GI
            var gcmd = EditorCommand.make(CMD_SET_SIRIUS_GI, CMD_SRC_HUMAN); gcmd.arg0 = 2
            _ = editor_dispatch_command(state, frame, gcmd, alloc_fn, free_fn)
        elif c == 76 or c == 108:  # 'L' Sirius 4x4 lobes overlay
            state.document.lobes = 0 if state.document.lobes != 0 else 1
            state.layout_dirty = 1
        elif c == KEY_SPACE or c == 32:  # Space Play / Pause PIE
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_TOGGLE, CMD_SRC_HUMAN), alloc_fn, free_fn)
            state.ui_ctx.input.keyboard_consumed = True  # The press that starts Play is not a jump.
        elif c == KEY_ESC:
            if state.pointer_held:
                state.pointer_held = False
            elif state.cmd_palette_open != 0 or state.app_menu_open != 0 or state.create_menu_open != 0 or state.add_comp_open != 0 or state.ctx_menu_open != 0:
                state.cmd_palette_open = 0; state.app_menu_open = 0; state.create_menu_open = 0
                state.add_comp_open = 0; state.ctx_menu_open = 0
                state.layout_dirty = 1
            elif state.shortcuts_open != 0:
                state.shortcuts_open = 0
                state.layout_dirty = 1
            elif welcome_should_show(state):
                welcome_dismiss(state)
            elif state.viewport_maximized != 0:
                state.viewport_maximized = 0
                state.layout_dirty = 1
                editor_set_status(state, "Layout restored")
            elif state.mode != EDITOR_MODE_EDIT:
                _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STOP, CMD_SRC_HUMAN), alloc_fn, free_fn)
        elif (c == 70 or c == 102) and state.vp_drag_mode == ViewportDrag.none:  # 'F' Focus selected entity
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_FOCUS_SELECTED, CMD_SRC_HUMAN), alloc_fn, free_fn)
        elif (c == 87 or c == 119) and state.vp_drag_mode == ViewportDrag.none and editing:  # 'W' Move
            state.gizmo_mode = GIZMO_MODE_MOVE
            state.layout_dirty = 1
        elif (c == 69 or c == 101) and state.vp_drag_mode == ViewportDrag.none and editing:  # 'E' Rotate
            state.gizmo_mode = GIZMO_MODE_ROTATE
            state.layout_dirty = 1
        elif (c == 82 or c == 114) and editing:  # 'R' Scale
            state.gizmo_mode = GIZMO_MODE_SCALE
            state.layout_dirty = 1
        elif c == 84 or c == 116:  # 'T' Dark / Light theme
            var tcmd = EditorCommand.make(CMD_SET_THEME, CMD_SRC_HUMAN); tcmd.flags = CMD_FLAG_HAS_LIGHT
            tcmd.arg0 = 0 if state.ui_ctx.theme.is_light else 1
            _ = editor_dispatch_command(state, frame, tcmd, alloc_fn, free_fn)
        elif c == 96 or c == 126:  # '`' Console drawer
            if state.console_open != 0 and state.bottom_tab == BOTTOM_TAB_CONSOLE:
                state.console_open = 0
            else:
                state.console_open = 1
                state.bottom_tab = BOTTOM_TAB_CONSOLE
                state.console_scroll.scroll_y = 1e9
            state.layout_dirty = 1
        elif c == 66 or c == 98:  # 'B' Asset Browser drawer
            if state.console_open != 0 and state.bottom_tab == BOTTOM_TAB_ASSETS:
                state.console_open = 0
            else:
                state.console_open = 1
                state.bottom_tab = BOTTOM_TAB_ASSETS
            state.layout_dirty = 1
        elif c == 80 or c == 112:  # 'P' GPU & ECS Profiler HUD
            state.viewport_maximized = 0
            state.profiler_open = 0 if state.profiler_open != 0 else 1
            state.layout_dirty = 1
            editor_set_status(state, "GPU & ECS Profiler ON" if state.profiler_open != 0 else "GPU & ECS Profiler OFF")
        elif (c == KEY_DELETE or c == KEY_BACKSPACE) and editing:
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_DELETE, CMD_SRC_HUMAN), alloc_fn, free_fn)
        elif (c == 78 or c == 110) and editing:  # 'N' Spawn next prefab entity (also supports --spawn-n N bursts)
            var scmd = EditorCommand.make(CMD_SPAWN, CMD_SRC_HUMAN); scmd.arg1 = 1  # coalesce burst undo below
            if editor_dispatch_command(state, frame, scmd, alloc_fn, free_fn).ok:
                batch_spawned += 1
        elif (c == 86 or c == 118) and editing:  # 'V' Toggle Velocity archetype transition
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_TOGGLE_VELOCITY, CMD_SRC_HUMAN), alloc_fn, free_fn)

    if batch_spawned > 0:
        if state.mode == EDITOR_MODE_EDIT:
            _ = record_edit(state, state.selected_entity_id, alloc_fn, free_fn, 0)
        editor_set_status(state, "Spawned entity")


def step_workbench_world(
    mut state: EditorWorldState,
    mut frame: FrameState,
    caps: VkCaps,
    out_prims: Pointer[UIPrimitive, MutUntrackedOrigin],
    max_prims: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    dispatch_fn: Optional[DispatchJobsFn],
    has_dispatch: Bool,
) -> UInt32:
    """
    Godot-Class Modular Workbench Orchestrator:
    - Embedded 256x128 SDF atlas upload to PAL (set 0, binding 1) on frame 0
    - Standalone src/ui/ dockable layout (Topbar, DFS Scene Tree, Live Viewport + 3D Gizmos, Dynamic FieldDesc Inspector, Status Bar)
    - Exact-handle binary snapshot Undo/Redo + Play-in-Editor Sandbox + .mscene VFS Save/Load
    - pick_drain_frames=2 race-free GPU pick readback + 0.0% idle poll() gate
    """
    drop_closed_systems(state, frame)
    # Upload baked 1024x1024 FiraSans+Icons SDF atlas if present, else embedded 512x512 fallback
    if state.atlas_uploaded == 0 and state.ui_atlas_ptr != 0:
        var aw: UInt32 = UInt32(UI_ATLAS_W)
        var ah: UInt32 = UInt32(UI_ATLAS_H)
        _try_upgrade_baked_ui_atlas(state, frame, alloc_fn, free_fn, aw, ah)
        frame.ui_atlas_rgba_ptr = state.ui_atlas_ptr
        frame.ui_atlas_dirty = (ah << 16) | aw
        state.atlas_uploaded = 1

    var fb_w = Float32(max(frame.fb_width, UInt32(640)))
    var fb_h = Float32(max(frame.fb_height, UInt32(360)))
    if frame.fb_width != state.last_fb_width or frame.fb_height != state.last_fb_height:
        state.last_fb_width = frame.fb_width
        state.last_fb_height = frame.fb_height
        state.layout_dirty = 1

    if state.selected_entity_id != INVALID_ENTITY and not state.ecs.is_alive(Entity.from_raw(state.selected_entity_id)):
        state.selected_entity_id = scene_root(state.ecs)

    # Publish geometry before either input path can create a primitive, even on the first tick.
    if state.meshes.sync_builtin_pool(frame.gpu_telemetry_ptr):
        _ = rebind_scene_meshes(state.ecs, state.meshes)
        state.layout_dirty = 1
    if state.acoustics_mounted == 0 and frame.io_table_ptr != 0:
        _ = audio_mount_default_acoustics(state.audio, frame.io_table_ptr, alloc_fn, free_fn, ROOM_SANCTUM_CHAMBER)
        state.acoustics_mounted = 1
    workbench_workspace_tick(state, frame, alloc_fn, free_fn)
    sync_project(state, frame, alloc_fn, free_fn)
    sync_updates(state, frame)
    _update_held_keys_and_resize(state, frame)
    state.now_s = frame.time_seconds
    asset_import_tick(state, frame, alloc_fn, free_fn)
    var ai_active = ai_poll_and_sync(state, frame, alloc_fn, free_fn)
    var host_dt = frame.dt_seconds
    if state.pie_steps != 0:
        frame.dt_seconds = 1.0 / 60.0  # A step advances by fixed ticks, not by the frame time of the host.
    var console_before = _console_h(state)

    var picked_live = resolve_picked_entity(state.ecs, caps.picked_entity_id)
    if state.pending_pick_click != 0:
        if picked_live != INVALID_ENTITY:
            state.tree_selection.clear()
            state.selected_entity_id = picked_live
            state.hovered_entity_id = picked_live
            state.pending_pick_click = 0
            state.layout_dirty = 1
        elif frame.pick_drain_frames == 0:
            state.pending_pick_click = 0
    elif picked_live != INVALID_ENTITY and picked_live != state.hovered_entity_id:
        state.hovered_entity_id = picked_live
        state.layout_dirty = 1

    var layout = compute_dock_layout(
        fb_w, fb_h, state.ui_ctx.theme, state.left_w, state.right_w, state.ai.panel_w,
        state.bottom_h, _console_h(state),
        state.left_collapsed == 0, state.right_collapsed == 0,
        state.ai.open != 0, state.viewport_maximized != 0,
    )
    var vp = _viewport_in_window(layout.viewport, frame)
    frame.vp_x = UInt32(max(Int(vp.x), 0))
    frame.vp_y = UInt32(max(Int(vp.y), 0))
    frame.vp_w = UInt32(max(Int(vp.w), 1))
    frame.vp_h = UInt32(max(Int(vp.h), 1))

    # True 0.0% idle gate fast-path: skip UI rebuild when completely idle and drain finished
    _ = skin_runtime_sync(state.skin, frame, alloc_fn, free_fn)
    var skin_animated = 0
    if state.mode != EDITOR_MODE_PAUSED:
        _ = skin_runtime_sync_ecs(state.ecs, state.skin)
        skin_animated = anim_cues_tick_with_skin(
            state.anim_cues, state.skin, state.audio, state.ecs, frame, frame.dt_seconds, state.mode == EDITOR_MODE_PLAY,
        )
    var can_try_idle = (
        (frame.frame_flags & FRAME_FLAG_CLOSE_REQUEST) == 0
        and scene_sim_running(state.ecs) == 0
        and skin_animated == 0
        and state.pie_steps == 0
        and not ai_active
        and state.cam_anim_active == 0
        and frame.input_count == 0
        and state.layout_dirty == 0
        and frame.pick_drain_frames == 0
        and state.pending_pick_click == 0
        and state.keys_held_mask == 0
        and state.gizmo_drag_axis == GIZMO_AXIS_NONE
        and state.vp_drag_mode == ViewportDrag.none
        and state.asset_drag_active == 0
        and not ecs_any_dirty_channel(state.ecs.raw(), 3)
        and frame.frame_index > 1
    )
    var slice = Int(frame.frame_index & 1)
    frame.request_idle_wait = 0
    # An idle host sleeps until the next input, so pending edits are copied now.
    if can_try_idle and not recovery_tick(state, frame, alloc_fn, free_fn, idle=True):
        rhi_step_and_sync(state.ecs, frame, vp.w, vp.h, dispatch_fn, has_dispatch, view=play_view(state))
        _write_ortho_camera(state, frame, vp.w / max(vp.h, Float32(1.0)))
        rhi_sync_frame_inputs(state.ecs, frame)
        frame.selected_entity_id = entity_index(state.selected_entity_id)
        if state.document.lobes != 0:
            frame.frame_flags |= FRAME_FLAG_SHOW_GUIDES_OVERLAY
        else:
            frame.frame_flags &= ~FRAME_FLAG_SHOW_GUIDES_OVERLAY
        if frame.dirty_packet_count == 0:
            workbench_layout_flush(state, frame)
            frame.request_idle_wait = 1
            if state.ui_counts[slice] != 0:
                return state.ui_counts[slice]

    var ui_cap = min(max_prims, Int(frame.ui_primitive_capacity)) if frame.ui_primitive_capacity > 0 else max_prims
    var events = frame.input_events()
    var ev_opt = Optional[Pointer[UiInputEvent, ImmAnyOrigin]](
        events.unsafe_ptr().unsafe_bitcast[UiInputEvent]()
    ) if len(events) > 0 else None
    ui_begin_frame(
        state.ui_ctx, fb_w, fb_h, frame.dpi_scale, out_prims, ui_cap,
        ev_opt, Int(frame.input_count), frame.time_seconds, frame.key_modifiers,
    )
    if frame.input_count == 0 and frame.frame_index == 0:
        state.ui_ctx.input.mouse_x = frame.mouse_x
        state.ui_ctx.input.mouse_y = frame.mouse_y

    # Recompute dock layout after DPI theme refresh
    layout = compute_dock_layout(
        fb_w, fb_h, state.ui_ctx.theme, state.left_w, state.right_w, state.ai.panel_w,
        state.bottom_h, _console_h(state),
        state.left_collapsed == 0, state.right_collapsed == 0,
        state.ai.open != 0, state.viewport_maximized != 0,
    )
    vp = _viewport_in_window(layout.viewport, frame)
    var theme_key = _theme_key(state)

    # The uppermost menu owns the click, wheel and keyboard for this frame.
    var modal = state.file_mode != 0 or state.cmd_palette_open != 0 or state.app_menu_open != 0 or state.shortcuts_open != 0
    modal |= state.inspector_input.picker.open
    var close_choice = CloseChoice.wait
    var live = state.ui_ctx.input.copy()
    if modal:
        state.ui_ctx.input.mouse_x = -10000
        state.ui_ctx.input.mouse_y = -10000
        state.ui_ctx.input.mouse_pressed_mask = 0
        state.ui_ctx.input.mouse_released_mask = 0
        state.ui_ctx.input.scroll_y = 0
        state.ui_ctx.input.keys_pressed_count = 0
        state.ui_ctx.input.keyboard_consumed = True
    # 1. Dock chrome & panels
    draw_topbar(state, frame, layout.topbar, alloc_fn, free_fn)
    draw_splitters_and_viewport_hole(state, layout, fb_w)
    draw_scene_tree_panel(state, frame, layout.left_panel, alloc_fn, free_fn)
    draw_inspector_panel(state, frame, caps, layout.right_panel, alloc_fn, free_fn)
    draw_ai_panel(state, frame, layout.ai_panel, alloc_fn, free_fn)
    var drawer = layout.console
    if state.profiler_open != 0 and not drawer.is_empty():
        var left = drawer.w * Float32(0.55) if state.console_open != 0 else Float32(0)
        draw_profiler_overlay(state, frame, caps, UiRect(drawer.x + left, drawer.y, drawer.w - left, drawer.h))
        drawer.w = left
    if state.console_open != 0 and not drawer.is_empty():
        draw_console_panel(state, frame, drawer, alloc_fn, free_fn)
    if modal:
        state.ui_ctx.input = live^
    # Do not let the event that opens a menu dismiss it or trigger its first item.
    if modal:
        if state.inspector_input.picker.open:
            draw_color_dialog(state, frame, fb_w, fb_h, alloc_fn, free_fn)
        elif state.file_mode == FILE_CLOSE or state.file_mode == FILE_CLOSE_FAILED:
            close_choice = draw_close_dialog(state, fb_w, fb_h)
        elif state.file_mode != 0:
            draw_file_dialog(state, frame, fb_w, fb_h, alloc_fn, free_fn)
        elif state.app_menu_open != 0:
            draw_app_file_menu(state, frame, layout.topbar.h, alloc_fn, free_fn)
        elif state.cmd_palette_open != 0:
            draw_command_palette(state, frame, fb_w, fb_h, alloc_fn, free_fn)
        elif state.shortcuts_open != 0:
            draw_shortcuts_overlay(state, fb_w, fb_h)
    if modal:
        state.ui_ctx.input.hover_consumed = True
        state.ui_ctx.input.mouse_pressed_mask = 0
        state.ui_ctx.input.mouse_released_mask = 0
        state.ui_ctx.input.scroll_y = 0
        if state.ui_ctx.input.key_pressed(KEY_ESC) or state.ui_ctx.input.key_pressed(KEY_F1):
            state.app_menu_open = 0
            state.cmd_palette_open = 0
            state.shortcuts_open = 0
        state.ui_ctx.input.keyboard_consumed = True

    # 2. Shortcuts (suppressed when text input / float scrubber owns keyboard)
    if state.gizmo_drag_axis != GIZMO_AXIS_NONE:
        state.ui_ctx.input.keyboard_consumed = True
    _process_shortcuts(state, frame, alloc_fn, free_fn)

    # 3. Viewport camera + smooth eased focus + 3D/2D Gizmo interaction & overlay + GPU pick drain
    if not game_takes_pointer(state, frame, vp, modal) and not modal:
        viewport_update_camera(state, vp, frame.dt_seconds)
    _ = step_camera_focus_anim(state, frame.dt_seconds)
    var aspect = vp.w / max(vp.h, Float32(1.0))
    if state.view_mode != VIEW_MODE_3D:
        state.last_cam = build_ortho_2d_camera_gpu(aspect, state.ortho_zoom, state.ortho_pan_x, state.ortho_pan_y)
    else:
        state.last_cam = rhi_view_camera(state.ecs, aspect, play_view(state))
    if not modal:
        draw_viewport_icons(state, frame, vp, alloc_fn, free_fn)
    gizmo_interact_and_draw(state, frame, vp, alloc_fn, free_fn)
    if state.pie_bounds:
        pie_draw_physics_debug_wireframe(state, vp)
    asset_drag_interact_and_draw(state, frame, vp, alloc_fn, free_fn)
    if not modal:
        draw_welcome_banner(state, frame, vp, alloc_fn, free_fn)
        draw_recovery_banner(state, frame, vp, alloc_fn, free_fn)

    if (
        not state.ui_ctx.input.hover_consumed
        and state.gizmo_drag_axis == GIZMO_AXIS_NONE
        and state.vp_drag_mode == ViewportDrag.none
        and state.asset_drag_active == 0
        and vp.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y)
        and state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT)
    ):
        # Fix FRAMES_IN_FLIGHT=2 pick readback race: keep PAL awake for 2 frames to drain pick buffer
        frame.pick_drain_frames = 2
        state.pending_pick_click = 1
        if picked_live != INVALID_ENTITY:
            state.tree_selection.clear()
            state.selected_entity_id = picked_live
            state.hovered_entity_id = picked_live
            state.pending_pick_click = 0
        state.layout_dirty = 1

    # 4. Step PIE SoA physics + spatial audio + ECS simulation + sync dirty UploadRing packets & camera
    var single_step = state.mode == EDITOR_MODE_PAUSED and state.pie_steps != 0
    if single_step:
        frame.dt_seconds = 1.0 / 60.0
        _ = skin_runtime_sync_ecs(state.ecs, state.skin)
        _ = anim_cues_tick_with_skin(state.anim_cues, state.skin, state.audio, state.ecs, frame, frame.dt_seconds, True)
        scene_set_sim_running(state.ecs, 1)
        state.mode = EDITOR_MODE_PLAY
    if state.mode == EDITOR_MODE_PLAY:
        pie_step_physics(state, frame.dt_seconds, dispatch_fn if has_dispatch else None)
        tick_project(state, frame, dispatch_fn if has_dispatch else None)
        pie_mark_synced_positions(state)
        if state.pie_steps != 0:
            state.pie_steps -= 1
    elif not state.pie_step_has_keys:  # A key held by consecutive steps stays down in the frames between them.
        state.play_keys.release_all()
    if not modal:
        draw_project_hud(state, vp)
    var audio_active = state.mode == EDITOR_MODE_PLAY or state.audio.active_voice_count > 0
    if audio_active or state.audio.stream_opened != 0:
        var aud_st = scene_state_get(state.ecs)
        var lpos = audio_orbit_listener_pos(
            aud_st.cam_yaw, aud_st.cam_pitch, aud_st.cam_dist,
            Vec3f(aud_st.cam_target_x, aud_st.cam_target_y, aud_st.cam_target_z),
        )
        _ = audio_tick_host(
            state.audio, frame, lpos, aud_st.cam_yaw, aud_st.cam_pitch,
            paused=state.mode == EDITOR_MODE_PAUSED or single_step or not audio_active,
        )
    frame.vp_x = UInt32(max(Int(vp.x), 0))
    frame.vp_y = UInt32(max(Int(vp.y), 0))
    frame.vp_w = UInt32(max(Int(vp.w), 1))
    frame.vp_h = UInt32(max(Int(vp.h), 1))
    rhi_step_and_sync(
        state.ecs, frame, vp.w, vp.h, dispatch_fn, has_dispatch, state.document.animate_demo, play_view(state),
    )
    if single_step:
        scene_set_sim_running(state.ecs, 0)
        state.mode = EDITOR_MODE_PAUSED
    frame.dt_seconds = host_dt
    _write_ortho_camera(state, frame, aspect)
    rhi_sync_frame_inputs(state.ecs, frame)

    # 5. Bottom Status/Profiler Bar (reflects live post-step dirty_packet_count & prim count)
    draw_status_bar(state, frame, caps, layout.bottom_bar)

    frame.selected_entity_id = entity_index(state.selected_entity_id)
    frame.cursor_shape = state.ui_ctx.input.cursor_shape
    if state.document.lobes != 0:
        frame.frame_flags |= FRAME_FLAG_SHOW_GUIDES_OVERLAY
    else:
        frame.frame_flags &= ~FRAME_FLAG_SHOW_GUIDES_OVERLAY

    # Commands can change selection or values after the corresponding row was drawn.
    state.layout_dirty = 1 if (
        state.ui_ctx.input.mouse_released(UI_BTN_LEFT) or state.ui_ctx.input.keys_pressed_count != 0
        or _theme_key(state) != theme_key or _console_h(state) != console_before
    ) else 0
    ecs_clear_dirty_channel(state.ecs.raw_mut(), 3)
    handle_close(state, frame, close_choice, alloc_fn, free_fn)
    var count = ui_end_frame(state.ui_ctx)
    state.ui_counts[slice] = count if frame.request_idle_wait != 0 else 0
    if frame.request_idle_wait == 0:
        state.ui_counts[slice ^ 1] = 0
    return count


@always_inline
def _viewport_in_window(vp: UiRect, frame: FrameState) -> UiRect:
    """Cuts the viewport to the window. The dock lays out at least 640x360, and the renderer cannot draw outside."""
    var x = min(vp.x, Float32(frame.fb_width) - 1.0)
    var y = min(vp.y, Float32(frame.fb_height) - 1.0)
    return UiRect(x, y, min(vp.w, Float32(frame.fb_width) - x), min(vp.h, Float32(frame.fb_height) - y))


def _console_h(state: EditorWorldState) -> Float32:
    if state.profiler_open != 0:
        return max(state.console_h, Float32(220))
    return state.console_h if state.console_open != 0 else Float32(0.0)


@always_inline
def _theme_key(state: EditorWorldState) -> UInt64:
    var bits = UInt64(state.ui_ctx.theme.accent_id)
    bits |= (UInt64(1) if state.ui_ctx.theme.is_light else UInt64(0)) << 4
    bits |= UInt64(state.left_collapsed & 1) << 5
    bits |= UInt64(state.right_collapsed & 1) << 6
    bits |= UInt64(state.ai.open & 1) << 7
    bits |= UInt64(state.viewport_maximized & 1) << 8
    bits |= UInt64(state.view_mode & 3) << 9
    bits |= UInt64(state.shortcuts_open & 1) << 11
    bits |= UInt64(state.profiler_open & 1) << 12
    bits |= UInt64(state.bottom_tab & 1) << 13
    bits |= UInt64(state.gizmo_mode & 3) << 14
    bits |= UInt64(state.app_menu_open & 1) << 16
    bits |= UInt64(state.create_menu_open & 1) << 17
    bits |= UInt64(state.add_comp_open & 1) << 18
    bits |= UInt64(state.cmd_palette_open & 1) << 19
    bits |= UInt64(state.tree_filter_chip & 7) << 20
    bits |= UInt64(state.custom_accent_rgba) << 24
    bits |= UInt64(state.ux.log_filter.to_u32()) << 56
    bits |= (UInt64(1) if welcome_should_show(state) else UInt64(0)) << 58
    bits |= UInt64(state.bottom_tab & 3) << 59
    return bits
