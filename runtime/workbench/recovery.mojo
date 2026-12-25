"""Recovery copies beside each scene file, and the editor side of close negotiation."""

from std.memory import OpaquePointer
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from ui.ui import UiRect, ui_id, ui_label, ui_panel, ui_toggle_pill
from vfs.vfs import MsceneCamera, VFS_OK
from workbench.documents import document_dirty, document_can_close
from workbench.play_session import (
    build_mscene_camera, camera_changed, content_dirty, read_file_hash, scene_load_mscene_path, scene_path,
    scene_save_default, scene_save_mscene_path,
)
from workbench.state import EDITOR_MODE_EDIT, LOG_WARN, EditorWorldState, editor_set_status
from workbench.undo import current_revision


enum CloseChoice(TrivialRegisterPassable, Equatable):
    """Answer to the native close prompt. `wait` means the prompt has no answer yet."""

    case wait
    case cancel
    case save
    case discard


struct RecoverySession(Copyable, Movable):
    """One copy per project and scene. A copy left by an earlier run is kept until the user decides."""
    var captured: UInt64
    var captured_flags: UInt32
    var captured_camera: MsceneCamera
    var next_attempt_s: Float64
    var retry_s: Float64
    var path: StaticTuple[UInt8, 304]
    var owns: Bool  # This session wrote or opened the copy at `path`.
    var pending: Bool  # A copy from an earlier run awaits Recover or Discard.

    def __init__(out self):
        self.captured = 0
        self.captured_flags = 0xFFFFFFFF
        self.captured_camera = MsceneCamera.default()
        self.next_attempt_s = 0
        self.retry_s = 0
        self.path = StaticTuple[UInt8, 304](fill=0)
        self.owns = False
        self.pending = False

    def due(self, state: EditorWorldState, now_s: Float64, idle: Bool = False) -> Bool:
        """`idle` skips the interval: the host may now sleep until the next input."""
        return (
            (idle or now_s >= self.next_attempt_s) and now_s >= self.retry_s
            and not self.pending and state.mode == EDITOR_MODE_EDIT and content_dirty(state)
            and (current_revision(state.undo) != self.captured or state.document.flags() != self.captured_flags
                 or camera_changed(state, self.captured_camera))
            and state.file_mode == 0 and state.gizmo_drag_axis == 0 and state.asset_drag_active == 0
            and state.ui_ctx.input.active_id == 0 and not state.ui_ctx.input.text_edit.active
        )

    def save_if_due(
        mut self, mut state: EditorWorldState, frame: FrameState, now_s: Float64,
        recovery_io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin],
        alloc_fn: AllocPagesFn, free_fn: FreePagesFn, idle: Bool = False,
    ) -> Bool:
        if not self.due(state, now_s, idle):
            return False
        var io = recovery_io
        var local = frame
        local.io_table_ptr = UInt64(Int(Pointer(to=io)))
        var success = scene_save_mscene_path(state, local, alloc_fn, free_fn, path, recovery=True) == VFS_OK
        _ = io.audio_table_ptr
        if not success:
            self.retry_s = now_s + 5
            editor_set_status(state, "Recovery copy failed. Retrying", LOG_WARN)
            return False
        self._capture(state)
        self.next_attempt_s = now_s + 60
        editor_set_status(state, "Recovery copy saved. Scene still modified")
        return True

    def recover(
        mut self, mut state: EditorWorldState, mut frame: FrameState,
        recovery_io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin],
        alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    ) -> Bool:
        if state.mode != EDITOR_MODE_EDIT or state.file_mode != 0:
            return False
        var io = recovery_io
        var local = frame
        local.io_table_ptr = UInt64(Int(Pointer(to=io)))
        var success = scene_load_mscene_path(state, local, alloc_fn, free_fn, path, recovery=True) == VFS_OK
        _ = io.audio_table_ptr
        if not success:
            return False
        frame.sirius_guiding_enabled = local.sirius_guiding_enabled
        self._capture(state)
        self.pending = False
        editor_set_status(state, "Recovery opened. Save to keep these edits")
        return True

    def _capture(mut self, state: EditorWorldState):
        self.captured = current_revision(state.undo)
        self.captured_flags = state.document.flags()
        self.captured_camera = build_mscene_camera(state)
        self.owns = True

    def path_ptr(self) -> Pointer[UInt8, ImmAnyOrigin]:
        return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=self.path)))

    def retire(mut self, io_addr: UInt64):
        """Empty the copy. The host table has no delete."""
        if io_addr != 0:
            var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(io_addr))[]
            var empty = UInt8(0)
            var data = OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=empty)))
            _ = io.write_file_fn(self.path_ptr(), data, 0, 0)
            _ = empty
        self.owns = False
        self.pending = False
        self.captured = 0
        self.captured_flags = 0xFFFFFFFF
        self.next_attempt_s = 0

    def track(mut self, mut state: EditorWorldState, io_addr: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
        """Follow the open document. Retire this session's copy once it holds nothing unsaved."""
        var path = _recovery_path(state)
        var same = True
        for i in range(304):
            same &= path[i] == self.path[i]
        if not same:
            # Documents only change from a clean state, so an owned copy of the previous one is spent.
            if self.owns:
                self.retire(io_addr)
            self = Self()
            for i in range(304):
                self.path[i] = path[i]
            self.pending = read_file_hash(io_addr, self.path_ptr(), alloc_fn, free_fn) != 0
            if self.pending:
                editor_set_status(state, "Unsaved edits from an earlier session found for this scene", LOG_WARN)
                state.layout_dirty = 1
        elif self.owns and not content_dirty(state):
            self.retire(io_addr)


def _recovery_path(state: EditorWorldState) -> Array[UInt8, 304]:
    """`<scene file>.recovery` beside the scene, so the path names the project and scene."""
    var leaf = Array[UInt8, 48](fill=0)
    var n = 0
    if state.document.untitled:
        # `+` is not a valid scene name, so no scene can own this file.
        for c in StaticString("+untitled.mscene").as_bytes():
            leaf[n] = c
            n += 1
    else:
        var file = scene_path(state)
        while n < 39 and file[n] != 0:
            leaf[n] = file[n]
            n += 1
    for c in StaticString(".recovery").as_bytes():
        leaf[n] = c
        n += 1
    var path = state.document.project.path(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(leaf.unsafe_ptr())), n)
    _ = leaf.unsafe_ptr()
    return path^


def recovery_tick(
    mut state: EditorWorldState, frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    idle: Bool = False,
) -> Bool:
    """Write the recovery copy when due. Return whether one was written."""
    if frame.io_table_ptr == 0 or state.mode != EDITOR_MODE_EDIT:
        return False
    var session = state.recovery.copy()
    session.track(state, frame.io_table_ptr, alloc_fn, free_fn)
    var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    var saved = session.save_if_due(
        state, frame, Float64(frame.time_seconds), io, session.path_ptr(), alloc_fn, free_fn, idle,
    )
    state.recovery = session^
    return saved


def draw_recovery_banner(
    mut state: EditorWorldState, mut frame: FrameState, vp: UiRect, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """Non-modal offer. Ignoring it keeps the copy and pauses new ones for this scene."""
    if not state.recovery.pending or state.mode != EDITOR_MODE_EDIT or frame.io_table_ptr == 0:
        return
    var th = state.ui_ctx.theme
    var width = min(th.scaled(468), vp.w - 2 * th.pad_md)
    var row = th.scaled(24)
    var card = UiRect(vp.x + (vp.w - width) * 0.5, vp.y1() - 3 * row - th.scaled(48), width, 3 * row + 2 * th.pad_sm)
    # The orientation axes fill the lower left corner of the viewport, above the banner, and take its clicks.
    if card.x < vp.x + th.scaled(84):
        card.y = vp.y1() - th.scaled(84) - card.h
    var x = card.x + th.pad_md
    var y = card.y + th.pad_sm
    var inner = width - 2 * th.pad_md
    var bw = min(th.scaled(128), (inner - th.pad_sm) * 0.5)
    ui_panel(state.ui_ctx, card, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("Unsaved edits from an earlier session were found."), th.text_primary, th.font_sm)
    ui_label(state.ui_ctx, UiRect(x, y + row, inner, row), String("New recovery copies wait until you choose."), th.text_secondary, th.font_sm)
    y += 2 * row
    var session = state.recovery.copy()
    if ui_toggle_pill(state.ui_ctx, ui_id("recovery_open"), UiRect(x, y, bw, row), String("Recover"), True):
        var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
        if session.recover(state, frame, io, session.path_ptr(), alloc_fn, free_fn):
            state.tree_selection.clear()
            state.editor_ids.reconcile(state.ecs)
        state.recovery = session^
        state.layout_dirty = 1
    elif ui_toggle_pill(state.ui_ctx, ui_id("recovery_discard"), UiRect(x + bw + th.pad_sm, y, bw, row), String("Discard copy"), False):
        session.retire(frame.io_table_ptr)
        state.recovery = session^
        editor_set_status(state, "Recovery copy discarded")
        state.layout_dirty = 1
    if card.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
        state.ui_ctx.input.hover_consumed = True


def resolve_close(
    mut state: EditorWorldState, frame: FrameState, choice: CloseChoice,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Return permission to close. The host keeps ownership of the window and the prompt."""
    if state.mode != EDITOR_MODE_EDIT or state.file_mode != 0:
        return False
    match choice:
        case CloseChoice.wait | CloseChoice.cancel: return False
        case CloseChoice.discard: return True
        case CloseChoice.save:
            return document_can_close(state) or scene_save_default(state, frame, alloc_fn, free_fn) == VFS_OK
