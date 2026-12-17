"""Host-driven recovery. The caller owns the recovery directory, timer and atomic writer."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from vfs.vfs import VFS_OK
from workbench.documents import document_dirty, document_can_close
from workbench.play_session import scene_load_mscene_path, scene_save_default, scene_save_mscene_path
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState, editor_set_status
from workbench.undo import current_revision

comptime CLOSE_CANCEL: UInt8 = 0
comptime CLOSE_SAVE: UInt8 = 1
comptime CLOSE_DISCARD: UInt8 = 2


struct RecoverySession(Copyable, Movable):
    """Keep one record per document. Failed writes leave the previous version recoverable."""
    var captured: UInt64
    var next_attempt_s: Float64

    def __init__(out self):
        self.captured = 0
        self.next_attempt_s = 0

    def due(self, state: EditorWorldState, now_s: Float64) -> Bool:
        return (
            now_s >= self.next_attempt_s and state.mode == EDITOR_MODE_EDIT
            and document_dirty(state) and current_revision(state.undo) != self.captured
            and state.file_mode == 0 and state.gizmo_drag_axis == 0 and state.asset_drag_active == 0
            and state.ui_ctx.input.active_id == 0 and not state.ui_ctx.input.text_edit.active
        )

    def save_if_due(
        mut self, mut state: EditorWorldState, frame: FrameState, now_s: Float64,
        recovery_io: HostIoTable, path: Pointer[UInt8, ImmutAnyOrigin],
        alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    ) -> Bool:
        if not self.due(state, now_s):
            return False
        var io = recovery_io
        var local = frame
        local.io_table_ptr = UInt64(Int(Pointer(to=io)))
        var saved = state.scene_saved
        var success = scene_save_mscene_path(state, local, alloc_fn, free_fn, path) == VFS_OK
        _ = io.audio_table_ptr
        state.scene_saved = saved
        if not success:
            self.next_attempt_s = now_s + 5
            return False
        self.captured = current_revision(state.undo)
        self.next_attempt_s = now_s + 60
        editor_set_status(state, "Recovery copy saved. Scene still modified")
        return True

    def recover(
        mut self, mut state: EditorWorldState, mut frame: FrameState,
        recovery_io: HostIoTable, path: Pointer[UInt8, ImmutAnyOrigin],
        alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    ) -> Bool:
        if state.mode != EDITOR_MODE_EDIT or state.file_mode != 0:
            return False
        var io = recovery_io
        var local = frame
        local.io_table_ptr = UInt64(Int(Pointer(to=io)))
        var saved = state.scene_saved
        var success = scene_load_mscene_path(state, local, alloc_fn, free_fn, path) == VFS_OK
        _ = io.audio_table_ptr
        state.scene_saved = saved
        if not success:
            return False
        frame.sirius_guiding_enabled = local.sirius_guiding_enabled
        self.captured = current_revision(state.undo)
        editor_set_status(state, "Recovery opened. Save to keep these edits")
        return True


def resolve_close(
    mut state: EditorWorldState, frame: FrameState, choice: UInt8,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Return permission to close. The host keeps ownership of the window and the prompt."""
    if choice == CLOSE_CANCEL or state.mode != EDITOR_MODE_EDIT or state.file_mode != 0:
        return False
    if choice == CLOSE_DISCARD:
        return True
    if choice != CLOSE_SAVE:
        return False
    if document_can_close(state):
        return True
    return scene_save_default(state, frame, alloc_fn, free_fn) == VFS_OK
