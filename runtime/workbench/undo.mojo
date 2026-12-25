from std.memory import OpaquePointer
from std.utils import StaticTuple
from vfs.vfs import MsceneCamera
from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.world import (
    EcsWorld,
    ecs_is_alive,
    ecs_mark_all_sim_dirty,
    ecs_propagate_waves,
    ecs_world_destroy, ecs_register_component_at_id,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
)
from scene.gpu_slots import scene_restore_draw_order
from scene.scene_runtime import scene_world_init
from scene.scene_state import scene_root, scene_set_camera, scene_set_root, scene_state_get, scene_state_set
from workbench.state import (
    CHECKPOINT_MAX_SLOTS,
    UNDO_DEFAULT_SNAP_BYTES,
    UNDO_MAX_SLOTS,
    UNDO_MAX_SNAP_BYTES,
    CheckpointBank,
    CheckpointEntry,
    EditorWorldState, LOG_ERR, editor_set_status,
    SceneDocument,
    UndoEntry,
    UndoStack,
)


enum EditSource(TrivialRegisterPassable, Equatable):
    """Decoded `CMD_SRC_*` author of an edit. `UndoEntry` and `UndoStack` keep the integer."""

    case human
    case agent
    case test

    @staticmethod
    def from_u8(raw: UInt8) -> Self:
        match raw:
            case 0: return EditSource.human
            case 1: return EditSource.agent
            case _: return EditSource.test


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
            return make_entity_id(UInt32(i), world.generation_of(i))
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
    # The ECS validates schema, handles and bounds before replacing a live world.
    var rc = ecs_world_snapshot_load(
        world, alloc_fn, free_fn, buf_ptr, byte_len, replace_existing=world.alive_entity_count != 0
    )
    if rc < 0:
        return False
    scene_set_root(world, _find_restored_root(world))
    _ = ecs_propagate_waves(world, True)
    ecs_mark_all_sim_dirty(world)
    return True


def copy_scene_types(
    src: EcsWorld, mut dst: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    # Preserve dynamic field layouts without sharing the sparse pools or live entity storage.
    for cid in range(8, Int(src.comp_count)):
        var d = src.comp_descs()[unsafe_offset=cid]
        if d.name_hash == 0:
            continue
        if ecs_register_component_at_id(
            dst, alloc_fn, cid, d.name_hash, Int(d.size_bytes), Int(d.align_bytes),
            d.storage_kind, d.dtor_fn, d.on_add_fn, d.on_remove_fn, d.on_set_fn, d.hook_ctx, free_fn,
        ) < 0:
            return False
        d.sparse_pool_idx = dst.comp_descs()[unsafe_offset=cid].sparse_pool_idx
        dst.comp_descs()[unsafe_offset=cid] = d
        dst.comp_names()[unsafe_offset=cid] = src.comp_names()[unsafe_offset=cid]
        dst.comp_planar_layouts()[unsafe_offset=cid] = src.comp_planar_layouts()[unsafe_offset=cid]
    for i in range(Int(src.field_desc_count)):
        dst.field_descs()[unsafe_offset=i] = src.field_descs()[unsafe_offset=i]
    dst.field_desc_count = src.field_desc_count
    return True


def restore_draw_order(src: EcsWorld, mut dst: EcsWorld) -> Bool:
    return scene_restore_draw_order(src, dst)


def stage_snapshot(
    src: EcsWorld, mut incoming: EcsWorld, alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn, buf_ptr: UInt64, byte_len: UInt64, require_exact_slots: Bool = False,
) -> Bool:
    if scene_world_init(incoming, alloc_fn, 0, Int(src.max_entities), free_fn) != 0:
        return False
    if not copy_scene_types(src, incoming, alloc_fn, free_fn) or not restore_world_exact_snapshot(
        incoming, alloc_fn, free_fn, buf_ptr, byte_len
    ):
        ecs_world_destroy(incoming, free_fn)
        return False
    # A file or history entry owns its draw order. Only Play must also
    # match the live world's bindings before stepping the sandbox.
    if require_exact_slots and not restore_draw_order(src, incoming):
        ecs_world_destroy(incoming, free_fn)
        return False
    var src_st = scene_state_get(src)
    var dst_st = scene_state_get(incoming)
    dst_st.cam_yaw = src_st.cam_yaw
    dst_st.cam_pitch = src_st.cam_pitch
    dst_st.cam_dist = src_st.cam_dist
    dst_st.cam_target_x = src_st.cam_target_x
    dst_st.cam_target_y = src_st.cam_target_y
    dst_st.cam_target_z = src_st.cam_target_z
    scene_state_set(incoming, dst_st)
    return True


def restore_history(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    ptr: UInt64, n: UInt64,
) -> Bool:
    var incoming = EcsWorld.empty()
    if not stage_snapshot(world, incoming, alloc_fn, free_fn, ptr, n):
        return False
    ecs_world_destroy(world, free_fn)
    world = incoming^
    return True


def _free_snapshot(addr: UInt64, cap: UInt64, free_fn: FreePagesFn):
    if addr != 0 and cap > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(addr)), cap)


def _capture_snapshot_into(
    world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    mut buf_ptr: UInt64,
    mut buf_cap: UInt64,
    mut out_len: UInt64,
) -> Bool:
    """Publish only complete snapshots. A short write can already have changed the header."""
    var cap = max(UNDO_DEFAULT_SNAP_BYTES, buf_cap)
    while cap <= UNDO_MAX_SNAP_BYTES:
        var mem = alloc_fn(cap, 64)
        if not mem:
            return False
        var new_ptr = UInt64(Int(mem.value()))
        var written = ecs_world_snapshot_save(world, new_ptr, cap, True)
        if written > 0:
            _free_snapshot(buf_ptr, buf_cap, free_fn)
            buf_ptr = new_ptr
            buf_cap = cap
            out_len = written
            return True
        free_fn(mem.value(), cap)
        cap *= 2
    return False


def _free_undo_entry(mut entry: UndoEntry, free_fn: FreePagesFn):
    _free_snapshot(entry.buf_ptr, entry.buf_cap, free_fn)
    entry = UndoEntry.empty()


def undo_destroy(mut stack: UndoStack, free_fn: FreePagesFn):
    """Frees every PAL snapshot buffer owned by the UndoStack (0 leaks)."""
    for i in range(UNDO_MAX_SLOTS):
        var e = stack.entries[i]
        _free_undo_entry(e, free_fn)
        stack.entries[i] = e
    stack.count = 0
    stack.cursor = -1
    stack.failed = False


@always_inline
def undo_can_undo(stack: UndoStack) -> Bool:
    return stack.cursor > 0 or (stack.failed and stack.cursor == 0)


@always_inline
def undo_can_redo(stack: UndoStack) -> Bool:
    return stack.cursor >= 0 and stack.cursor + 1 < stack.count


@always_inline
def undo_is_top_agent(stack: UndoStack) -> Bool:
    """Returns True iff the active undo entry at cursor was authored by CMD_SRC_AGENT."""
    return (
        stack.cursor > 0 and not stack.failed
        and EditSource.from_u8(stack.entries[Int(stack.cursor)].source) == EditSource.agent
    )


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
    var buf_ptr: UInt64 = 0
    var buf_cap: UInt64 = 0
    var byte_len: UInt64 = 0
    if not _capture_snapshot_into(world, alloc_fn, free_fn, buf_ptr, buf_cap, byte_len):
        return False
    undo_destroy(stack, free_fn)
    stack.entries[0] = UndoEntry(buf_ptr, buf_cap, byte_len, selected_eid, 0, stack.serial, 0, 0, SceneDocument.empty(), MsceneCamera.default())
    stack.count = 1
    stack.cursor = 0
    stack.human_edit_after_agent = False
    return True


def _discard_redo(mut stack: UndoStack, free_fn: FreePagesFn):
    for j in range(Int(stack.cursor) + 1, Int(stack.count)):
        var stale = stack.entries[j]
        _free_undo_entry(stale, free_fn)
        stack.entries[j] = stale
    stack.count = stack.cursor + 1


def undo_push(
    mut stack: UndoStack,
    world: EcsWorld,
    selected_eid: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    merge_key: UInt64 = 0,
    action: UInt16 = 0,
) -> Bool:
    """Capture before discarding redo or rotating the oldest slot."""
    if stack.cursor < 0:
        if not undo_capture_baseline(stack, world, selected_eid, alloc_fn, free_fn):
            return False
        stack.serial += 1
        stack.entries[0].revision = stack.serial
        return True
    var i = Int(stack.cursor)
    var merge = (
        merge_key != 0 and i > 0 and i + 1 == Int(stack.count)
        and stack.entries[i].merge_key == merge_key
        and stack.entries[i].source == stack.active_source
    )
    var ptr: UInt64 = stack.entries[i].buf_ptr if merge else 0
    var cap: UInt64 = stack.entries[i].buf_cap if merge else 0
    var n: UInt64 = 0
    if not _capture_snapshot_into(world, alloc_fn, free_fn, ptr, cap, n):
        return False
    stack.serial += 1
    if not merge:
        _discard_redo(stack, free_fn)
        if i + 1 == UNDO_MAX_SLOTS:
            var first = stack.entries[0]
            _free_undo_entry(first, free_fn)
            for j in range(i):
                stack.entries[j] = stack.entries[j + 1]
        else:
            i += 1
    match EditSource.from_u8(stack.active_source):
        case EditSource.agent: stack.human_edit_after_agent = False
        case EditSource.human:
            for k in range(1, i):
                if EditSource.from_u8(stack.entries[k].source) == EditSource.agent:
                    stack.human_edit_after_agent = True
                    break
        case EditSource.test: pass
    stack.entries[i] = UndoEntry(ptr, cap, n, selected_eid, merge_key, stack.serial, action, stack.active_source, SceneDocument.empty(), MsceneCamera.default())
    stack.cursor = Int32(i)
    stack.count = stack.cursor + 1
    stack.failed = False
    return True


def record_edit(
    mut state: EditorWorldState, selected: UInt64, alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn, merge_key: UInt64 = 0, action: UInt16 = 0,
) -> Bool:
    """The live edit already happened. Keep it dirty and allow Undo to the last complete snapshot."""
    if undo_push(state.undo, state.ecs, selected, alloc_fn, free_fn, merge_key, action):
        return True
    _discard_redo(state.undo, free_fn)
    undo_seal_coalesce(state.undo)
    state.undo.serial += 1
    state.undo.failed = True
    state.layout_dirty = 1
    editor_set_status(state, "Edit applied without history. Save to keep it", LOG_ERR)
    return False


def current_revision(stack: UndoStack) -> UInt64:
    if stack.failed or stack.cursor < 0:
        return stack.serial
    return stack.entries[Int(stack.cursor)].revision


def undo_restore_current(mut stack: UndoStack, mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Takes back a preview: the world returns to the last edit, if the history holds it."""
    if stack.failed or stack.cursor < 0:
        return False
    var entry = stack.entries[Int(stack.cursor)]
    return restore_history(world, alloc_fn, free_fn, entry.buf_ptr, entry.byte_len)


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
    var target = Int(stack.cursor) if stack.failed else Int(stack.cursor) - 1
    var edited = stack.entries[Int(stack.cursor)].selected_eid
    var entry = stack.entries[target]
    if not restore_history(world, alloc_fn, free_fn, entry.buf_ptr, entry.byte_len):
        return False
    stack.failed = False
    stack.cursor = Int32(target)
    # Keep the object whose edit was undone. A delete selects the root, and undoing a spawn removes its object.
    if ecs_is_alive(world, edited) and edited != scene_root(world):
        selected_eid = edited
    else:
        selected_eid = entry.selected_eid if ecs_is_alive(world, entry.selected_eid) else scene_root(world)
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
    if not restore_history(world, alloc_fn, free_fn, entry.buf_ptr, entry.byte_len):
        return False
    stack.failed = False
    stack.cursor = Int32(target)
    selected_eid = entry.selected_eid if ecs_is_alive(world, entry.selected_eid) else scene_root(world)
    return True


# =========================================================================
# Anchored 8-Slot RAM Checkpoint Bank (Slot 0 = Un-Evictable auto:pre-agent)
# =========================================================================
def _free_checkpoint(mut cp: CheckpointEntry, free_fn: FreePagesFn):
    _free_snapshot(cp.buf_ptr, cp.buf_cap, free_fn)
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
    label_ptr: Pointer[UInt8, ImmAnyOrigin],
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
    var st = scene_state_get(world)
    bank.slots[slot_idx] = CheckpointEntry(
        b_ptr, b_cap, b_len, selected_eid,
        cid, world.alive_entity_count, view_mode, 1, UInt8(ln), 0,
        st.cam_yaw, st.cam_pitch, st.cam_dist,
        st.cam_target_x, st.cam_target_y, st.cam_target_z,
        time_s, lbl, bank.active_document,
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
        b.unsafe_ptr().as_unsafe_any_origin(), len(b),
        alloc_fn, free_fn,
    )


def checkpoint_save_named(
    mut bank: CheckpointBank,
    world: EcsWorld,
    selected_eid: UInt64,
    view_mode: UInt32,
    time_s: Float32,
    label_ptr: Pointer[UInt8, ImmAnyOrigin],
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
    if cp.occupied == 0 or cp.buf_ptr == 0 or cp.byte_len < 64 or cp.document != bank.active_document:
        return False
    if not restore_history(world, alloc_fn, free_fn, cp.buf_ptr, cp.byte_len):
        return False
    selected_eid = cp.selected_eid if ecs_is_alive(world, cp.selected_eid) else scene_root(world)
    scene_set_camera(world, cp.cam_yaw, cp.cam_pitch, cp.cam_dist, cp.cam_tx, cp.cam_ty, cp.cam_tz)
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
