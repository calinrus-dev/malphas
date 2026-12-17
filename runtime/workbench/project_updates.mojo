"""Workbench controls for the launcher's project and engine checks."""

from std.sys import size_of
from std.utils import StaticTuple
from abi.host import FrameState
from ui.ui import UiRect, ui_id, ui_label, ui_overlay_begin, ui_overlay_end, ui_panel, ui_toggle_pill
from workbench.play_session import document_dirty
from workbench.project_systems import ProjectIo, current_project_io
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState, ui_label_bytes

comptime FILE_UPDATES: UInt8 = 5
comptime PROJECT_UPDATES_FLAG: UInt32 = 32
comptime UPDATE_CHECK: UInt8 = 1
comptime UPDATE_APPLY: UInt8 = 2


@fieldwise_init
struct ProjectUpdateIo(TrivialRegisterPassable):
    var project: ProjectIo
    var request: UInt8
    var busy: UInt8
    var changed: UInt8
    var can_apply: UInt8
    var notice: UInt8
    var lines: StaticTuple[UInt8, 400]


def update_io(frame: FrameState) -> Pointer[ProjectUpdateIo, MutUntrackedOrigin]:
    comptime assert size_of[ProjectUpdateIo]() == 544
    return Pointer[ProjectUpdateIo, MutUntrackedOrigin](unsafe_from_address=Int(frame.io_table_ptr))


def sync_updates(mut state: EditorWorldState, frame: FrameState):
    if (frame.frame_flags & PROJECT_UPDATES_FLAG) != 0 and update_io(frame)[].changed != 0:
        state.layout_dirty = 1


def updates_enabled(state: EditorWorldState, frame: FrameState) -> Bool:
    if (frame.frame_flags & PROJECT_UPDATES_FLAG) == 0: return False
    return Bool(current_project_io(state, frame))


def request_update(state: EditorWorldState, frame: FrameState, action: UInt8) -> Bool:
    if not updates_enabled(state, frame): return False
    var io = update_io(frame)
    if io[].busy != 0 or io[].request != 0: return False
    if action == UPDATE_APPLY:
        if io[].can_apply == 0 or state.mode != EDITOR_MODE_EDIT or document_dirty(state):
            return False
    elif action != UPDATE_CHECK:
        return False
    io[].request = action
    return True


def draw_update_button(mut state: EditorWorldState, frame: FrameState, rect: UiRect) -> Float32:
    if not updates_enabled(state, frame): return 0
    var io = update_io(frame)
    var th = state.ui_ctx.theme
    var label = String("Update")
    if io[].busy != 0:
        label = String("Applying...") if io[].busy == UPDATE_APPLY else String("Checking...")
    elif io[].notice == 2:
        label = String("New release")
    elif io[].notice != 0:
        label = String("Update alert")
    elif io[].can_apply != 0:
        label = String("Update ready")
    var width = th.scaled(112)
    var box = UiRect(rect.x, rect.y + 2, width, rect.h - 4)
    if ui_toggle_pill(state.ui_ctx, ui_id("project_updates"), box, label,
                      io[].notice != 0 or io[].can_apply != 0, 0, th.warning if io[].notice == 1 else th.accent):
        state.file_mode = FILE_UPDATES
        state.layout_dirty = 1
    return width + th.pad_sm


def draw_updates(mut state: EditorWorldState, frame: FrameState, w: Float32, h: Float32) -> Bool:
    """Return true to close the modal, including after switching to another project."""
    if not updates_enabled(state, frame): return True
    var io = update_io(frame)
    var th = state.ui_ctx.theme
    var width = min(th.scaled(656), w - 2 * th.pad_md)
    var height = min(th.scaled(312), h - 2 * th.pad_md)
    var panel = UiRect((w - width) * 0.5, (h - height) * 0.5, width, height)
    var x = panel.x + th.pad_md
    var y = panel.y + th.pad_sm
    var inner = width - 2 * th.pad_md
    var row = (height - 2 * th.pad_sm) / 9
    ui_overlay_begin(state.ui_ctx)
    ui_panel(state.ui_ctx, panel, th.bg_overlay, th.border, th.radius_lg, th.border_px, th.shadow_px)
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("Updates"), th.text_primary, th.font_md)
    var data = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=io[].lines)))
    for i in range(5):
        y += row
        var line = data.unsafe_offset(i * 80)
        var n = 0
        while n < 80 and line[unsafe_offset=n] != 0: n += 1
        var color = th.warning if i == 2 or i == 4 else (th.text_secondary if i == 1 else th.text_primary)
        ui_label_bytes(state.ui_ctx, UiRect(x, y, inner, row), line, n, color, th.font_sm)
    y += row
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("For engine updates, close Workbench and run pixi run update."), th.text_muted, th.font_sm)
    y += row
    var hint = String("Only managed project systems can be updated here.")
    if io[].busy != 0:
        hint = String("Applying project changes...") if io[].busy == UPDATE_APPLY else String("Checking for updates...")
    elif state.mode != EDITOR_MODE_EDIT:
        hint = String("Stop playback before applying an update.")
    elif document_dirty(state):
        hint = String("Save the scene before applying an update.")
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), hint, th.warning if io[].can_apply != 0 else th.text_secondary, th.font_sm)
    y += row
    var bw = min(inner * 0.28, th.scaled(144))
    var close = ui_toggle_pill(state.ui_ctx, ui_id("updates_close"), UiRect(x, y, bw, row), String("Close"), False)
    if io[].busy == 0:
        if ui_toggle_pill(state.ui_ctx, ui_id("updates_check"), UiRect(x + inner - bw, y, bw, row), String("Check"), False):
            _ = request_update(state, frame, UPDATE_CHECK)
        if io[].can_apply != 0 and state.mode == EDITOR_MODE_EDIT and not document_dirty(state):
            if ui_toggle_pill(state.ui_ctx, ui_id("updates_apply"), UiRect(x + inner - 2 * bw - th.pad_sm, y, bw, row), String("Apply project"), True):
                _ = request_update(state, frame, UPDATE_APPLY)
    ui_overlay_end(state.ui_ctx)
    return close
