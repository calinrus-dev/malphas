from std.math import exp
from workbench.documents import run_file_action, FILE_SAVE_AS, FILE_OPEN, FILE_PROJECT, begin_file_dialog
from ui.input import UI_KEY_UP, UI_KEY_DOWN, UI_KEY_ENTER
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from scene.scene_components import (
    PRIM_CAMERA,
    PRIM_DIR_LIGHT,
    PRIM_EMPTY_GROUP,
    PRIM_POINT_LIGHT,
    PRIM_SPOT_LIGHT,
)
from scene.scene_state import scene_state_get, scene_state_set
from ui.ui import (
    ICON_AI_SPARK,
    ICON_CAMERA,
    ICON_CUBE,
    ICON_GRID,
    ICON_KEYS,
    ICON_LIGHT,
    ICON_MATERIAL,
    ICON_OPEN,
    ICON_PLAY,
    ICON_PROFILER,
    ICON_REDO,
    ICON_RESTORE,
    ICON_SAVE,
    ICON_SEARCH,
    ICON_SIRIUS,
    ICON_THEME_MOON,
    ICON_THEME_SUN,
    ICON_UNDO,
    UI_BTN_LEFT,
    UiRect,
    ui_context_menu_item,
    ui_id, ui_id_u64,
    ui_label,
    ui_overlay_begin,
    ui_overlay_end,
    ui_panel,
)
from workbench.mesh_sources import floor_target, object_mesh
from workbench.scene_icons import TREE_MESH, creation_item
from workbench.commands import (
    CMD_REPLACE_MESH, CMD_SET_TRANSFORM, CMD_FLAG_HAS_Y,
    CMD_ATTACH_SCENE_COMP,
    CMD_FLAG_HAS_LIGHT,
    CMD_FOCUS_SELECTED,
    CMD_LOAD_SCENE, CMD_NEW_SCENE,
    CMD_PLAY_RECORD, CMD_PLAY_REPLAY, CMD_PLAY_STEP, CMD_PLAY_TOGGLE, CMD_PLAY_STOP,
    CMD_REDO,
    CMD_SAVE_SCENE,
    CMD_SET_SIRIUS_GI,
    CMD_SET_THEME,
    CMD_SPAWN_PRIMITIVE,
    CMD_SRC_HUMAN,
    CMD_UNDO,
    EditorCommand,
    dispatch_tape_command,
    editor_dispatch_command,
)
from workbench.play_session import scene_file
from workbench.state import (
    EditorWorldState, EDITOR_MODE_PAUSED, EDITOR_MODE_EDIT, BOTTOM_TAB_HISTORY,
    ascii_contains_ci,
    editor_set_status,
)
from workbench.state_fmt import text_ptr, ui_text_field
from workbench.welcome_banner import welcome_toggle


def step_camera_focus_anim(mut state: EditorWorldState, dt_seconds: Float32) -> Bool:
    """Smooth ease-out camera focus transition that settles cleanly to 0.0% idle wait."""
    if state.cam_anim_active == 0:
        return False
    var dt = min(max(dt_seconds, Float32(1.0 / 240.0)), Float32(0.05))
    var alpha = Float32(1.0) - exp(-dt * Float32(14.0))
    var st = scene_state_get(state.ecs)
    var dx = state.cam_anim_goal_tx - st.cam_target_x
    var dy = state.cam_anim_goal_ty - st.cam_target_y
    var dz = state.cam_anim_goal_tz - st.cam_target_z
    var dd = state.cam_anim_goal_dist - st.cam_dist
    var err = abs(dx) + abs(dy) + abs(dz) + abs(dd)
    if err < Float32(0.0025):
        st.cam_target_x = state.cam_anim_goal_tx
        st.cam_target_y = state.cam_anim_goal_ty
        st.cam_target_z = state.cam_anim_goal_tz
        st.cam_dist = state.cam_anim_goal_dist
        scene_state_set(state.ecs, st)
        state.cam_anim_active = 0
        state.layout_dirty = 1
        return False
    st.cam_target_x += dx * alpha
    st.cam_target_y += dy * alpha
    st.cam_target_z += dz * alpha
    st.cam_dist += dd * alpha
    scene_state_set(state.ecs, st)
    return True


def _palette_matches(query_ptr: Pointer[UInt8, ImmAnyOrigin], query_len: Int, label: StringSpan) -> Bool:
    if query_len <= 0:
        return True
    return ascii_contains_ci(label.unsafe_ptr(), label.byte_length(), query_ptr, query_len)


def draw_app_file_menu(
    mut state: EditorWorldState,
    mut frame: FrameState,
    topbar_h: Float32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Minimalist Raven emblem File / Application dropdown menu (top-left)."""
    if state.app_menu_open == 0:
        return
    var th = state.ui_ctx.theme
    ui_overlay_begin(state.ui_ctx)
    var mw = th.scaled(252.0)
    var ih = th.scaled(26.0)
    var pad = th.pad_xs
    var mh = ih * 11.0 + pad * 2.0
    var mr = UiRect(th.pad_sm, topbar_h + Float32(2.0), mw, mh)
    ui_panel(state.ui_ctx, mr, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)

    var ix = mr.x + pad
    var iy = mr.y + pad
    var iw = mr.w - pad * 2.0

    if ui_context_menu_item(state.ui_ctx, ui_id("app_new"), UiRect(ix, iy, iw, ih), String("New Scene"), String("Ctrl+N"), ICON_GRID):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_NEW_SCENE, CMD_SRC_HUMAN), alloc_fn, free_fn)
        state.app_menu_open = 0
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_save"), UiRect(ix, iy, iw, ih), String("Save Scene"), String("Ctrl+S"), ICON_SAVE):
        run_file_action(state, frame, CMD_SAVE_SCENE, alloc_fn, free_fn)
        state.app_menu_open = 0
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_open"), UiRect(ix, iy, iw, ih), String("Open Scene"), String("Ctrl+O"), ICON_OPEN):
        run_file_action(state, frame, CMD_LOAD_SCENE, alloc_fn, free_fn)
        state.app_menu_open = 0
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_save_as"), UiRect(ix, iy, iw, ih), String("Save As..."), String("Ctrl+Shift+S"), ICON_SAVE):
        begin_file_dialog(state, FILE_SAVE_AS)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_open_as"), UiRect(ix, iy, iw, ih), String("Open by name..."), String("Ctrl+Shift+O"), ICON_OPEN):
        begin_file_dialog(state, FILE_OPEN)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_cmdpal"), UiRect(ix, iy, iw, ih), String("Command Palette"), String("Ctrl+K"), ICON_SEARCH):
        state.app_menu_open = 0
        state.cmd_palette_open = 1
        state.cmd_palette_len = 0
        state.layout_dirty = 1
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_create"), UiRect(ix, iy, iw, ih), String("Create Entity..."), String(""), ICON_CUBE):
        state.app_menu_open = 0
        state.create_menu_open = 1
        state.layout_dirty = 1
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_project"), UiRect(ix, iy, iw, ih), String("Open Project..."), String(""), ICON_OPEN):
        begin_file_dialog(state, FILE_PROJECT)
    iy += ih
    var light = th.is_light
    if ui_context_menu_item(state.ui_ctx, ui_id("app_theme"), UiRect(ix, iy, iw, ih), String("Switch to Dark") if light else String("Switch to Light"), String("T"), ICON_THEME_MOON if light else ICON_THEME_SUN):
        var tcmd = EditorCommand.make(CMD_SET_THEME, CMD_SRC_HUMAN); tcmd.flags = CMD_FLAG_HAS_LIGHT; tcmd.arg0 = 0 if light else 1
        _ = editor_dispatch_command(state, frame, tcmd, alloc_fn, free_fn)
        state.app_menu_open = 0
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_reset_lay"), UiRect(ix, iy, iw, ih), String("Reset Layout"), String(""), ICON_RESTORE):
        state.left_w = 248.0; state.right_w = 308.0; state.left_collapsed = 0; state.right_collapsed = 0
        state.viewport_maximized = 0; state.console_open = 0; state.app_menu_open = 0; state.layout_dirty = 1
        state.profiler_open = 0
        state.ai.open = 0
        state.console_h = 220
        state.tree_scroll.scroll_y = 0
        state.insp_scroll.scroll_y = 0
        editor_set_status(state, "Layout reset to defaults")
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("app_keys"), UiRect(ix, iy, iw, ih), String("Keyboard Shortcuts"), String("F1"), ICON_KEYS):
        state.app_menu_open = 0
        state.shortcuts_open = 1
        state.layout_dirty = 1

    if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not mr.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
        state.app_menu_open = 0
        state.layout_dirty = 1
    ui_overlay_end(state.ui_ctx)


def _pal_item(
    mut state: EditorWorldState,
    q_ptr: Pointer[UInt8, ImmAnyOrigin],
    q_len: Int,
    mut iy: Float32,
    mut shown: Int,
    ix: Float32,
    iw: Float32,
    ih: Float32,
    max_shown: Int,
    id_key: String,
    label: String,
    shortcut: String,
    icon: UInt32,
    salt: UInt64 = 0,
    creation: Bool = False,
) -> Bool:
    if not _palette_matches(q_ptr, q_len, label) and not _palette_matches(q_ptr, q_len, shortcut):
        return False
    var index = shown
    shown += 1
    if index < state.palette_first or index >= state.palette_first + max_shown:
        return False
    var current = state.palette_row == index
    if current:
        var th = state.ui_ctx.theme
        ui_panel(state.ui_ctx, UiRect(ix, iy, iw, ih), th.bg_input, th.border_focus, th.radius_sm, th.border_px)
    var id = ui_id_u64(ui_id(id_key), salt)
    var row = UiRect(ix, iy, iw, ih)
    var clicked: Bool
    if creation:
        clicked = creation_item(state.ui_ctx, id, row, label, shortcut, icon)
    else:
        clicked = ui_context_menu_item(state.ui_ctx, id, row, label, shortcut, icon)
    iy += ih
    return clicked or (current and state.ui_ctx.input.key_pressed(UI_KEY_ENTER))


def _play_tape(mut state: EditorWorldState, mut frame: FrameState, kind: UInt16, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    """Records or replays the tape that has the name of the open scene. A replay compares its hashes."""
    var cmd = EditorCommand.make(kind, CMD_SRC_HUMAN)
    cmd.arg1 = UInt32(kind == CMD_PLAY_REPLAY)
    var file = scene_file(state)
    _ = dispatch_tape_command(state, frame, cmd, file.span()[: file.length - StaticString(".mscene").byte_length()], alloc_fn, free_fn)
    state.cmd_palette_open = 0


def draw_command_palette(
    mut state: EditorWorldState,
    mut frame: FrameState,
    fb_w: Float32,
    fb_h: Float32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Bilingual Ctrl+K Command Palette dispatching the exact same EditorCommand bus as AI agents."""
    if state.cmd_palette_open == 0:
        return
    var th = state.ui_ctx.theme
    ui_overlay_begin(state.ui_ctx)
    var pw = min(th.scaled(460.0), fb_w - th.scaled(32.0))
    var ih = th.scaled(26.0)
    var pad = th.pad_md
    var max_items = max(1, min(10, Int((fb_h - th.scaled(150.0)) / ih)))
    var ph = th.scaled(68.0) + ih * Float32(max_items) + pad
    var px = (fb_w - pw) * 0.5
    var py = max(th.scaled(56.0), (fb_h - ph) * 0.24)
    var pr = UiRect(px, py, pw, ph)
    ui_panel(state.ui_ctx, pr, th.bg_overlay, th.border, th.radius_lg, th.border_px, th.shadow_px)

    var sr = UiRect(pr.x + pad, pr.y + pad, pr.w - pad * 2.0, th.scaled(30.0))
    var field = ui_id("cmd_pal_search")
    if state.ui_ctx.input.focused_id != field:
        state.ui_ctx.input.focused_id = field
        state.ui_ctx.input.text_edit.begin(field, text_ptr(state.cmd_palette_buf), Int(state.cmd_palette_len))
        state.palette_row = 0
        state.palette_first = 0
    var s_res = ui_text_field(state.ui_ctx, field, sr, state.cmd_palette_buf, state.cmd_palette_len, String("Type a command (spawn, light, camera, save, theme...)"))
    var inp = state.ui_ctx.input.copy()
    if s_res.changed:
        state.palette_row = 0
        state.palette_first = 0
    var delta = (1 if inp.key_pressed(UI_KEY_DOWN) else (-1 if inp.key_pressed(UI_KEY_UP) else 0)) - Int(inp.scroll_y)
    state.palette_row = min(max(0, state.palette_row + delta), max(0, state.palette_count - 1))
    state.palette_first = max(state.palette_row - max_items + 1, min(state.palette_first, state.palette_row))
    if s_res.changed or s_res.committed:
        state.layout_dirty = 1

    var q_im = text_ptr(state.cmd_palette_buf)
    var q_len = Int(state.cmd_palette_len)
    var ix = pr.x + th.pad_sm
    var iw = pr.w - th.pad_sm * 2.0
    var iy = sr.y1() + th.pad_sm
    var shown = 0

    def _spawn_p(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, a: AllocPagesFn, fr: FreePagesFn):
        var c = EditorCommand.make(CMD_SPAWN_PRIMITIVE, CMD_SRC_HUMAN); c.arg0 = kind
        _ = editor_dispatch_command(s, f, c, a, fr)
        s.cmd_palette_open = 0

    def _attach_c(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, a: AllocPagesFn, fr: FreePagesFn):
        var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN); c.arg0 = kind
        _ = editor_dispatch_command(s, f, c, a, fr)
        s.cmd_palette_open = 0

    var mesh = object_mesh(state.ecs, state.selected_entity_id)
    for i in range(1, 7):
        var kind = UInt32(i)
        if not state.meshes.available(kind):
            continue
        var icon = kind if state.meshes.published else TREE_MESH
        if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_mesh", state.meshes.title(kind), String("Spawn mesh"), icon, UInt64(i), creation=True):
            _spawn_p(state, frame, kind, alloc_fn, free_fn)
        if state.mode == EDITOR_MODE_EDIT and state.meshes.published and mesh >= 0 and Int(state.meshes.slots[i - 1]) != mesh:
            if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_swap", state.meshes.title(kind), String("Replace selected mesh"), ICON_RESTORE, UInt64(i)):
                var change = EditorCommand.make(CMD_REPLACE_MESH)
                change.arg0 = kind
                _ = editor_dispatch_command(state, frame, change, alloc_fn, free_fn)
                state.cmd_palette_open = 0
    var floor_y = Float32(0)
    if state.mode == EDITOR_MODE_EDIT and floor_target(state.meshes, state.ecs, state.selected_entity_id, floor_y):
        if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_drop", String("Drop to Floor"), String("Y = 0"), ICON_GRID):
            var drop = EditorCommand.make(CMD_SET_TRANSFORM)
            drop.flags = CMD_FLAG_HAS_Y
            drop.f1 = floor_y
            _ = editor_dispatch_command(state, frame, drop, alloc_fn, free_fn)
            state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_ptl", String("Spawn Point Light"), String("Light"), PRIM_POINT_LIGHT, creation=True):
        _spawn_p(state, frame, PRIM_POINT_LIGHT, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_spl", String("Spawn Spot Light"), String("Light"), PRIM_SPOT_LIGHT, creation=True):
        _spawn_p(state, frame, PRIM_SPOT_LIGHT, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_drl", String("Spawn Directional Light"), String("Light"), PRIM_DIR_LIGHT, creation=True):
        _spawn_p(state, frame, PRIM_DIR_LIGHT, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_cam", String("Spawn Camera"), String("Camera"), PRIM_CAMERA, creation=True):
        _spawn_p(state, frame, PRIM_CAMERA, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_grp", String("Spawn Empty Group"), String("ECS"), PRIM_EMPTY_GROUP, creation=True):
        _spawn_p(state, frame, PRIM_EMPTY_GROUP, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_add_l", String("Attach SceneLight Component"), String("Comp"), ICON_LIGHT):
        _attach_c(state, frame, 1, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_add_m", String("Attach PbrMaterial Component"), String("Comp"), ICON_MATERIAL):
        _attach_c(state, frame, 2, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_add_c", String("Attach SceneCamera Component"), String("Comp"), ICON_CAMERA):
        _attach_c(state, frame, 3, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_add_e", String("Attach SceneEnvironment Component"), String("Comp"), ICON_SIRIUS):
        _attach_c(state, frame, 4, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_foc", String("Focus Camera on Selected"), String("F"), ICON_CAMERA):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_FOCUS_SELECTED, CMD_SRC_HUMAN), alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_new", String("New Scene"), String("Ctrl+N"), ICON_GRID):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_NEW_SCENE, CMD_SRC_HUMAN), alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_save", String("Save Scene (.mscene)"), String("Ctrl+S"), ICON_SAVE):
        run_file_action(state, frame, CMD_SAVE_SCENE, alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_open", String("Open Scene (.mscene)"), String("Ctrl+O"), ICON_OPEN):
        run_file_action(state, frame, CMD_LOAD_SCENE, alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_gi", String("Toggle Sirius GI"), String("G"), ICON_SIRIUS):
        var g = EditorCommand.make(CMD_SET_SIRIUS_GI, CMD_SRC_HUMAN); g.arg0 = 2
        _ = editor_dispatch_command(state, frame, g, alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_thm", String("Toggle Dark / Light Theme"), String("T"), ICON_THEME_SUN):
        var t = EditorCommand.make(CMD_SET_THEME, CMD_SRC_HUMAN); t.flags = CMD_FLAG_HAS_LIGHT
        t.arg0 = 0 if th.is_light else 1
        _ = editor_dispatch_command(state, frame, t, alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_play", String("Play / Pause Simulation"), String("F5 / Space"), ICON_PLAY):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_TOGGLE, CMD_SRC_HUMAN), alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if state.mode == EDITOR_MODE_EDIT:
        if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_record", String("Record Play"), String(""), ICON_PLAY):
            _play_tape(state, frame, CMD_PLAY_RECORD, alloc_fn, free_fn)
        if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_replay", String("Replay Recording"), String(""), ICON_PLAY):
            _play_tape(state, frame, CMD_PLAY_REPLAY, alloc_fn, free_fn)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_undo", String("Undo Last Action"), String("Ctrl+Z"), ICON_UNDO):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_HUMAN), alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_redo", String("Redo Action"), String("Ctrl+Y"), ICON_REDO):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_REDO, CMD_SRC_HUMAN), alloc_fn, free_fn)
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_ai", String("Toggle AI Assistant"), String("Ctrl+I"), ICON_AI_SPARK):
        state.viewport_maximized = 0; state.ai.open = 0 if state.ai.open != 0 else 1; state.cmd_palette_open = 0; state.layout_dirty = 1
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_prof", String("Toggle GPU & ECS Profiler"), String("P"), ICON_PROFILER):
        state.profiler_open = 0 if state.profiler_open != 0 else 1; state.cmd_palette_open = 0; state.layout_dirty = 1

    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_as", String("Save Scene As"), String("Ctrl+Shift+S"), ICON_SAVE):
        begin_file_dialog(state, FILE_SAVE_AS)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_named", String("Open Scene by Name"), String("Ctrl+Shift+O"), ICON_OPEN):
        begin_file_dialog(state, FILE_OPEN)
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_bounds", String("Toggle Physics Bounds in Play"), String(""), ICON_GRID):
        state.pie_bounds = not state.pie_bounds
        state.cmd_palette_open = 0
    if state.mode != EDITOR_MODE_EDIT:
        if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_stop", String("Stop Simulation"), String("Esc"), ICON_PLAY):
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STOP), alloc_fn, free_fn)
            state.cmd_palette_open = 0
        if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_restart", String("Restart from Authored Scene"), String(""), ICON_RESTORE):
            if editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STOP), alloc_fn, free_fn).ok:
                _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_TOGGLE), alloc_fn, free_fn)
            state.cmd_palette_open = 0
    if state.mode == EDITOR_MODE_PAUSED:
        if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_step", String("Step One Frame"), String("1/60 s"), ICON_PLAY):
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STEP, CMD_SRC_HUMAN), alloc_fn, free_fn)
            state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_history", String("Show Edit History"), String(""), ICON_UNDO):
        state.viewport_maximized = 0
        state.console_open = 1
        state.bottom_tab = BOTTOM_TAB_HISTORY
        state.cmd_palette_open = 0
    if _pal_item(state, q_im, q_len, iy, shown, ix, iw, ih, max_items, "cp_welcome", String("Toggle Quick-Start Banner"), String(""), ICON_OPEN):
        welcome_toggle(state)
        state.cmd_palette_open = 0
    state.palette_count = shown
    if shown == 0:
        ui_label(state.ui_ctx, UiRect(ix + th.pad_sm, iy, iw - th.pad_md, ih), String("No matching commands"), th.text_muted, th.font_sm)

    if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not pr.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
        state.cmd_palette_open = 0
        state.layout_dirty = 1
    ui_overlay_end(state.ui_ctx)
    if state.cmd_palette_open == 0 and state.ui_ctx.input.focused_id == field:
        state.ui_ctx.input.focused_id = 0
        state.ui_ctx.input.text_edit.active = False
