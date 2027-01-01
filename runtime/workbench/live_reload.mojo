"""Puts the new version of a .glb or a .wav of the project in the open scene, Play and the history."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs import World
from sim_runtime import MeshSwap, sim_swap_snapshot
from workbench.state import CHECKPOINT_MAX_SLOTS, EDITOR_MODE_EDIT, GIZMO_AXIS_NONE, LOG_ERR, LOG_INFO, LOG_WARN
from workbench.state import CheckpointBank, EditorWorldState, SceneDocument, UndoStack, editor_set_status
from workbench.state_fmt import text_ptr
from workbench.undo import checkpoint_bank_destroy, undo_capture_baseline, undo_destroy


def live_reload_tick(mut state: EditorWorldState, frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    """Looks for changed files now and then. They wait for a gizmo drag to end."""
    if frame.io_table_ptr == 0 or state.document.project.length == 0:
        state.live_files.settling = False; return
    if state.gizmo_drag_axis != GIZMO_AXIS_NONE: return
    var swap = state.live_files.reload(
        state.ecs, state.pie_authored, state.audio, frame, text_ptr(state.document.project.root), True, alloc_fn, free_fn)
    if swap:
        if swap.value().changed: state.document.saved = UInt64.max  # No revision has it, so the document counts as unsaved.
        var editing = state.mode == EDITOR_MODE_EDIT
        var ok = _swap_history(state.undo, state.checkpoints, state.document, state.ecs, swap.value(), alloc_fn, free_fn) if editing else _swap_history(state.undo, state.checkpoints, state.document, state.pie_authored, swap.value(), alloc_fn, free_fn)
        if not ok:
            checkpoint_bank_destroy(state.checkpoints, free_fn)
            undo_destroy(state.undo, free_fn)
            if editing: _ = undo_capture_baseline(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn)
            editor_set_status(state, "Out of memory for the history, which starts again with the next edit", LOG_WARN)
        swap.value().release(free_fn)
    if state.live_files.note.view():
        var note = state.live_files.note.copy()
        editor_set_status(state, note.view(), LOG_ERR if state.live_files.failed else LOG_INFO)
        state.layout_dirty = 1


def _swap_history(
    mut undo: UndoStack, mut checkpoints: CheckpointBank, mut document: SceneDocument, scene: World, mut swap: MeshSwap,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Takes Undo and the checkpoints to the live pool. False without memory for all of them. A scene that was saved at a
    step that changes counts as unsaved, also one that only Undo or Redo opens again."""
    for i in range(Int(undo.count)):
        var entry = undo.entries[i]
        swap.changed = False
        if not sim_swap_snapshot(swap, scene, entry.buf_ptr, entry.buf_cap, entry.byte_len, alloc_fn, free_fn): return False
        undo.entries[i] = entry
        if not swap.changed: continue
        if document.saved == entry.revision: document.saved = UInt64.max
        for j in range(Int(undo.count)):  # No two steps have the same revision, whatever their scene.
            var step = undo.entries[j]
            if step.other_document.saved == entry.revision:
                step.other_document.saved = UInt64.max
                undo.entries[j] = step
    for i in range(CHECKPOINT_MAX_SLOTS):
        var saved = checkpoints.slots[i]
        if saved.occupied == 0: continue
        if not sim_swap_snapshot(swap, scene, saved.buf_ptr, saved.buf_cap, saved.byte_len, alloc_fn, free_fn): return False
        checkpoints.slots[i] = saved
    return True
