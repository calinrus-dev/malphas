from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, MAX_DEPTH_LEVELS, make_entity_id
from ecs.world import (
    EcsWorld,
    ecs_is_alive,
    ecs_mark_all_sim_dirty,
    ecs_propagate_waves,
    ecs_world_reset,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
)
from editor.state import (
    UNDO_DEFAULT_SNAP_BYTES,
    UNDO_MAX_SLOTS,
    UNDO_MAX_SNAP_BYTES,
    UndoEntry,
    UndoStack,
)


def _find_restored_root(world: EcsWorld) -> UInt64:
    """Finds the canonical depth-0 root entity after snapshot restore."""
    var d_cnts = world.depth_counts()
    var d_ptrs = world.depth_level_ptrs()
    if d_cnts[unsafe_offset=0] > 0 and d_ptrs[unsafe_offset=0] != 0:
        var b0 = world.depth_bucket_at(0)
        for i in range(Int(d_cnts[unsafe_offset=0])):
            var eid = b0[unsafe_offset=i].self_entity
            if ecs_is_alive(world, eid):
                return eid
    var ents = world.entities()
    var lim = min(Int(world.next_entity_index), Int(world.max_entities))
    for i in range(1, lim):
        var rec = ents[unsafe_offset=i]
        if rec.is_alive():
            return make_entity_id(UInt32(i), rec.generation)
    return INVALID_ENTITY


def restore_world_exact_snapshot(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    buf_ptr: UInt64,
    byte_len: UInt64,
) -> Bool:
    """Losslessly resets EcsWorld and restores exact (index, generation) handles from binary snapshot."""
    if buf_ptr == 0 or byte_len < 32:
        return False
    ecs_world_reset(world, free_fn)
    var rc = ecs_world_snapshot_load(world, alloc_fn, free_fn, buf_ptr, byte_len)
    if rc < 0:
        return False
    world.root_entity_id = _find_restored_root(world)
    _ = ecs_propagate_waves(world, True)
    ecs_mark_all_sim_dirty(world)
    return True


def _capture_snapshot_into(
    world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    mut buf_ptr: UInt64,
    mut buf_cap: UInt64,
    mut out_len: UInt64,
) -> Bool:
    """
    Captures exact-handle binary snapshot into a reusable PAL buffer, growing 2x if needed.
    A grown buffer replaces (buf_ptr, buf_cap) only after a successful snapshot; on failure
    the caller's buffer is untouched and still owned by the caller.
    """
    if buf_ptr != 0 and buf_cap > 0:
        var written = ecs_world_snapshot_save(world, buf_ptr, buf_cap, True)
        if written > 0:
            out_len = written
            return True
    var cap = UNDO_DEFAULT_SNAP_BYTES
    while cap <= buf_cap and buf_ptr != 0:
        cap *= 2
    while cap <= UNDO_MAX_SNAP_BYTES:
        var mem = alloc_fn(cap, 64)
        if not mem:
            return False
        var new_ptr = UInt64(Int(mem.value()))
        var written = ecs_world_snapshot_save(world, new_ptr, cap, True)
        if written > 0:
            if buf_ptr != 0 and buf_cap > 0:
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(buf_ptr)), buf_cap)
            buf_ptr = new_ptr
            buf_cap = cap
            out_len = written
            return True
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(new_ptr)), cap)
        cap *= 2
    return False


def _free_undo_entry(mut entry: UndoEntry, free_fn: FreePagesFn):
    if entry.buf_ptr != 0 and entry.buf_cap > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(entry.buf_ptr)), entry.buf_cap)
    entry = UndoEntry.empty()


def undo_destroy(mut stack: UndoStack, free_fn: FreePagesFn):
    """Frees every PAL snapshot buffer owned by the UndoStack (0 leaks)."""
    for i in range(UNDO_MAX_SLOTS):
        var e = stack.entries[i]
        _free_undo_entry(e, free_fn)
        stack.entries[i] = e
    stack.count = 0
    stack.cursor = -1


@always_inline
def undo_can_undo(stack: UndoStack) -> Bool:
    return stack.cursor > 0


@always_inline
def undo_can_redo(stack: UndoStack) -> Bool:
    return stack.cursor >= 0 and stack.cursor + 1 < stack.count


@always_inline
def undo_seal_coalesce(mut stack: UndoStack):
    """Seals the current Undo entry on drag release so the next edit creates a distinct step."""
    if stack.cursor >= 0 and Int(stack.cursor) < UNDO_MAX_SLOTS:
        var e = stack.entries[Int(stack.cursor)]
        e.merge_key = 0
        stack.entries[Int(stack.cursor)] = e


def undo_capture_baseline(
    mut stack: UndoStack,
    world: EcsWorld,
    selected_eid: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Resets stack and captures the initial baseline world snapshot at cursor 0."""
    undo_destroy(stack, free_fn)
    var buf_ptr: UInt64 = 0
    var buf_cap: UInt64 = 0
    var byte_len: UInt64 = 0
    if not _capture_snapshot_into(world, alloc_fn, free_fn, buf_ptr, buf_cap, byte_len):
        return False
    stack.entries[0] = UndoEntry(buf_ptr, buf_cap, byte_len, selected_eid, 0)
    stack.count = 1
    stack.cursor = 0
    return True


def undo_push(
    mut stack: UndoStack,
    world: EcsWorld,
    selected_eid: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    merge_key: UInt64 = 0,
) -> Bool:
    """
    Records a post-edit binary snapshot state.
    When merge_key != 0 matches the active top entry (cursor > 0), coalesces in-place
    so continuous slider/gizmo drags collapse into a single Undo step with zero reallocs.
    """
    if stack.cursor < 0:
        return undo_capture_baseline(stack, world, selected_eid, alloc_fn, free_fn)

    var cur_i = Int(stack.cursor)
    # Coalesce continuous edits sharing the same merge_key into current slot
    if merge_key != 0 and cur_i > 0 and stack.entries[cur_i].merge_key == merge_key:
        var e = stack.entries[cur_i]
        var b_ptr = e.buf_ptr
        var b_cap = e.buf_cap
        var b_len: UInt64 = 0
        if not _capture_snapshot_into(world, alloc_fn, free_fn, b_ptr, b_cap, b_len):
            return False
        stack.entries[cur_i] = UndoEntry(b_ptr, b_cap, b_len, selected_eid, merge_key)
        return True

    # Truncate any stale redo branch above cursor
    for i in range(cur_i + 1, Int(stack.count)):
        var stale = stack.entries[i]
        _free_undo_entry(stale, free_fn)
        stack.entries[i] = stale
    stack.count = stack.cursor + 1

    # Shift timeline left if at capacity, recycling oldest PAL buffer
    var dst_slot = Int(stack.count)
    var reuse_ptr: UInt64 = 0
    var reuse_cap: UInt64 = 0
    if dst_slot >= UNDO_MAX_SLOTS:
        reuse_ptr = stack.entries[0].buf_ptr
        reuse_cap = stack.entries[0].buf_cap
        for i in range(UNDO_MAX_SLOTS - 1):
            stack.entries[i] = stack.entries[i + 1]
        stack.entries[UNDO_MAX_SLOTS - 1] = UndoEntry.empty()
        dst_slot = UNDO_MAX_SLOTS - 1
        stack.count = Int32(UNDO_MAX_SLOTS - 1)
        stack.cursor = Int32(UNDO_MAX_SLOTS - 2)

    var byte_len: UInt64 = 0
    if not _capture_snapshot_into(world, alloc_fn, free_fn, reuse_ptr, reuse_cap, byte_len):
        if reuse_ptr != 0 and reuse_cap > 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(reuse_ptr)), reuse_cap)
        return False

    stack.entries[dst_slot] = UndoEntry(reuse_ptr, reuse_cap, byte_len, selected_eid, merge_key)
    stack.cursor = Int32(dst_slot)
    stack.count = Int32(dst_slot + 1)
    return True


def undo_apply_undo(
    mut stack: UndoStack,
    mut world: EcsWorld,
    mut selected_eid: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    if not undo_can_undo(stack):
        return False
    undo_seal_coalesce(stack)
    var target = Int(stack.cursor) - 1
    var entry = stack.entries[target]
    if not restore_world_exact_snapshot(world, alloc_fn, free_fn, entry.buf_ptr, entry.byte_len):
        return False
    stack.cursor = Int32(target)
    selected_eid = entry.selected_eid if ecs_is_alive(world, entry.selected_eid) else world.root_entity_id
    return True


def undo_apply_redo(
    mut stack: UndoStack,
    mut world: EcsWorld,
    mut selected_eid: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    if not undo_can_redo(stack):
        return False
    var target = Int(stack.cursor) + 1
    var entry = stack.entries[target]
    if not restore_world_exact_snapshot(world, alloc_fn, free_fn, entry.buf_ptr, entry.byte_len):
        return False
    stack.cursor = Int32(target)
    selected_eid = entry.selected_eid if ecs_is_alive(world, entry.selected_eid) else world.root_entity_id
    return True
