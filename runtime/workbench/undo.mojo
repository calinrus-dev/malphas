from std.utils import StaticTuple
from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, MAX_DEPTH_LEVELS, make_entity_id
from ecs.world_core import SNAPSHOT_MAGIC
from ecs.world import (
    EcsWorld,
    ecs_is_alive,
    ecs_mark_all_sim_dirty,
    ecs_propagate_waves,
    ecs_world_reset,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
)
from workbench.state import (
    CHECKPOINT_MAX_SLOTS,
    UNDO_DEFAULT_SNAP_BYTES,
    UNDO_MAX_SLOTS,
    UNDO_MAX_SNAP_BYTES,
    CheckpointBank,
    CheckpointEntry,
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
    if buf_ptr == 0 or byte_len < 64:
        return False
    # Validate snapshot magic BEFORE resetting live EcsWorld so corrupt buffers never wipe the scene
    var magic = Pointer[UInt64, ImmutAnyOrigin](unsafe_from_address=Int(buf_ptr))[]
    if magic != SNAPSHOT_MAGIC:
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


# =========================================================================
# Anchored 8-Slot RAM Checkpoint Bank (Slot 0 = Un-Evictable auto:pre-agent)
# =========================================================================
def _free_checkpoint(mut cp: CheckpointEntry, free_fn: FreePagesFn):
    if cp.buf_ptr != 0 and cp.buf_cap > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(cp.buf_ptr)), cp.buf_cap)
    cp = CheckpointEntry.empty()


def checkpoint_bank_destroy(mut bank: CheckpointBank, free_fn: FreePagesFn):
    """Frees every PAL snapshot buffer owned by the CheckpointBank (0 leaks)."""
    for i in range(CHECKPOINT_MAX_SLOTS):
        var cp = bank.slots[i]
        _free_checkpoint(cp, free_fn)
        bank.slots[i] = cp
    bank.next_id = 1
    bank.next_named_slot = 1


def checkpoint_save_slot(
    mut bank: CheckpointBank,
    slot_idx: Int,
    world: EcsWorld,
    selected_eid: UInt64,
    view_mode: UInt32,
    time_s: Float32,
    label_ptr: Pointer[UInt8, ImmutAnyOrigin],
    label_len: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> UInt32:
    """Captures exact-handle ECS + camera + view_mode into a specific RAM checkpoint slot."""
    if slot_idx < 0 or slot_idx >= CHECKPOINT_MAX_SLOTS:
        return 0
    var cur = bank.slots[slot_idx]
    var b_ptr = cur.buf_ptr
    var b_cap = cur.buf_cap
    var b_len: UInt64 = 0
    if not _capture_snapshot_into(world, alloc_fn, free_fn, b_ptr, b_cap, b_len):
        return 0
    var lbl = StaticTuple[UInt8, 32](fill=0)
    var ln = min(max(label_len, 0), 31)
    for i in range(ln):
        lbl[i] = label_ptr[unsafe_offset=i]
    var cid = bank.next_id
    bank.next_id += 1
    bank.slots[slot_idx] = CheckpointEntry(
        b_ptr, b_cap, b_len, selected_eid,
        cid, world.alive_entity_count, view_mode, 1, UInt8(ln), 0,
        world.cam_yaw, world.cam_pitch, world.cam_dist,
        world.cam_target_x, world.cam_target_y, world.cam_target_z,
        time_s, lbl,
    )
    return cid


def checkpoint_save_pre_agent(
    mut bank: CheckpointBank,
    world: EcsWorld,
    selected_eid: UInt64,
    view_mode: UInt32,
    time_s: Float32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> UInt32:
    """Captures un-evictable Slot 0 ('auto:pre-agent') before an AI/IPC agent mutates the scene."""
    var b = StaticString("auto:pre-agent").as_bytes()
    return checkpoint_save_slot(
        bank, 0, world, selected_eid, view_mode, time_s,
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(b.unsafe_ptr())), len(b),
        alloc_fn, free_fn,
    )


def checkpoint_save_named(
    mut bank: CheckpointBank,
    world: EcsWorld,
    selected_eid: UInt64,
    view_mode: UInt32,
    time_s: Float32,
    label_ptr: Pointer[UInt8, ImmutAnyOrigin],
    label_len: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> UInt32:
    """Saves a named RAM checkpoint into slots 1..7 (NEVER overwrites Slot 0 auto:pre-agent)."""
    var slot = Int(bank.next_named_slot)
    if slot < 1 or slot >= CHECKPOINT_MAX_SLOTS:
        slot = 1
    var cid = checkpoint_save_slot(
        bank, slot, world, selected_eid, view_mode, time_s,
        label_ptr, label_len, alloc_fn, free_fn,
    )
    if cid != 0:
        var nxt = slot + 1
        if nxt >= CHECKPOINT_MAX_SLOTS:
            nxt = 1
        bank.next_named_slot = Int32(nxt)
    return cid


def checkpoint_restore_slot(
    bank: CheckpointBank,
    slot_idx: Int,
    mut world: EcsWorld,
    mut selected_eid: UInt64,
    mut view_mode: UInt32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Non-destructive RAM time-travel: restores exact ECS + camera + view_mode from slot_idx."""
    if slot_idx < 0 or slot_idx >= CHECKPOINT_MAX_SLOTS:
        return False
    var cp = bank.slots[slot_idx]
    if cp.occupied == 0 or cp.buf_ptr == 0 or cp.byte_len < 64:
        return False
    if not restore_world_exact_snapshot(world, alloc_fn, free_fn, cp.buf_ptr, cp.byte_len):
        return False
    selected_eid = cp.selected_eid if ecs_is_alive(world, cp.selected_eid) else world.root_entity_id
    world.cam_yaw = cp.cam_yaw
    world.cam_pitch = cp.cam_pitch
    world.cam_dist = cp.cam_dist
    world.cam_target_x = cp.cam_tx
    world.cam_target_y = cp.cam_ty
    world.cam_target_z = cp.cam_tz
    view_mode = cp.view_mode
    return True


def checkpoint_restore_by_id(
    bank: CheckpointBank,
    cp_id: UInt32,
    mut world: EcsWorld,
    mut selected_eid: UInt64,
    mut view_mode: UInt32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Restores Slot 0 when cp_id == 0 (pre-agent), or matches exact checkpoint id across slots 0..7."""
    if cp_id == 0:
        return checkpoint_restore_slot(bank, 0, world, selected_eid, view_mode, alloc_fn, free_fn)
    for i in range(CHECKPOINT_MAX_SLOTS):
        if bank.slots[i].occupied != 0 and bank.slots[i].id == cp_id:
            return checkpoint_restore_slot(bank, i, world, selected_eid, view_mode, alloc_fn, free_fn)
    return False
