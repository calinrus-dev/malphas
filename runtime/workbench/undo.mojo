from std.benchmark import keep
from std.utils import StaticTuple
from sim_runtime import match_scene_components
from vfs.vfs import VFS_ERR_ALLOC, VFS_ERR_CORRUPT, VFS_OK, MsceneCamera, MsceneView
from abi.host import AllocPagesFn, FreePagesFn
from ecs import EcsError, Entity, World
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.world import ecs_mark_all_sim_dirty, ecs_propagate_waves, ecs_register_component_at_id
from ecs.world_memory import free_pages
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


def _find_restored_root(world: World) -> UInt64:
    """Finds the canonical depth-0 root entity after snapshot restore."""
    ref raw = world.raw()
    var d_cnts = raw.depth_counts()
    var d_ptrs = raw.depth_level_ptrs()
    if d_cnts[unsafe_offset=0] > 0 and d_ptrs[unsafe_offset=0] != 0:
        var b0 = raw.depth_bucket_at(0)
        for i in range(Int(d_cnts[unsafe_offset=0])):
            var eid = b0[unsafe_offset=i].self_entity
            if world.is_alive(Entity.from_raw(eid)):
                return eid
    var ents = raw.entities()
    var lim = min(Int(raw.next_entity_index), Int(raw.max_entities))
    for i in range(1, lim):
        var rec = ents[unsafe_offset=i]
        if rec.is_alive():
            return make_entity_id(UInt32(i), raw.generation_of(i))
    return INVALID_ENTITY


def page_span(addr: UInt64, length: UInt64) -> Span[UInt8, ImmAnyOrigin]:
    """The first `length` bytes of host pages that the state keeps as an address."""
    return Span(unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(addr)), length=Int(length))


def restore_world_exact_snapshot(mut world: World, buf_ptr: UInt64, byte_len: UInt64) -> Int32:
    """Losslessly resets the world and restores exact (index, generation) handles from binary snapshot."""
    try:
        # The ECS validates schema, handles and bounds before replacing a live world.
        _ = world.load_snapshot(page_span(buf_ptr, byte_len), replace_existing=world.entity_count() != 0)
    except err:
        return VFS_ERR_ALLOC if err == EcsError.out_of_memory else VFS_ERR_CORRUPT
    scene_set_root(world, _find_restored_root(world))
    _ = ecs_propagate_waves(world.raw_mut(), True)
    ecs_mark_all_sim_dirty(world.raw_mut())
    return VFS_OK


def copy_scene_types(
    src: World, mut dst: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Registers the components of `src` in `dst`, a new world or the one that `src` is a copy of."""
    ref src_raw = src.raw()
    ref dst_raw = dst.raw_mut()
    # Preserve dynamic field layouts without sharing the sparse pools or live entity storage. The fields go first: without
    # memory for every component, those already there still find theirs.
    for i in range(Int(src_raw.field_desc_count)):
        dst_raw.field_descs()[unsafe_offset=i] = src_raw.field_descs()[unsafe_offset=i]
    dst_raw.field_desc_count = src_raw.field_desc_count
    for cid in range(8, Int(src_raw.comp_count)):
        var d = src_raw.comp_descs()[unsafe_offset=cid]
        if d.name_hash == 0:
            continue
        if dst_raw.comp_descs()[unsafe_offset=cid].name_hash != d.name_hash and ecs_register_component_at_id(
            dst_raw, alloc_fn, cid, d.name_hash, Int(d.size_bytes), Int(d.align_bytes), d.storage_kind, free_fn=free_fn,
        ) < 0:
            return False
        d.sparse_pool_idx = dst_raw.comp_descs()[unsafe_offset=cid].sparse_pool_idx
        # The code of a hook belongs to a build of the project's systems, which the host can close.
        d.on_add_fn = 0
        d.on_remove_fn = 0
        d.on_set_fn = 0
        d.dtor_fn = 0
        dst_raw.comp_descs()[unsafe_offset=cid] = d
        dst_raw.comp_names()[unsafe_offset=cid] = src_raw.comp_names()[unsafe_offset=cid]
        dst_raw.comp_planar_layouts()[unsafe_offset=cid] = src_raw.comp_planar_layouts()[unsafe_offset=cid]
    return True


def restore_draw_order(src: World, mut dst: World) -> Bool:
    return scene_restore_draw_order(src, dst)


def stage_snapshot(
    src: World, mut incoming: World, alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn, buf_ptr: UInt64, byte_len: UInt64, require_exact_slots: Bool = False,
    file: Optional[MsceneView] = None,  # The scene that holds the snapshot
) -> Int32:
    if scene_world_init(incoming, alloc_fn, 0, Int(src.raw().max_entities), free_fn) != 0:
        return VFS_ERR_ALLOC
    var rc = VFS_OK if copy_scene_types(src, incoming, alloc_fn, free_fn) else VFS_ERR_ALLOC
    if rc == VFS_OK and Bool(file) and not match_scene_components(incoming, file.value(), alloc_fn, free_fn): rc = VFS_ERR_CORRUPT
    if rc == VFS_OK: rc = restore_world_exact_snapshot(incoming, buf_ptr, byte_len)
    # A file or history entry owns its draw order. Only Play must also
    # match the live world's bindings before stepping the sandbox.
    if rc != VFS_OK or (require_exact_slots and not restore_draw_order(src, incoming)):
        incoming.destroy_in_place()
        return rc if rc != VFS_OK else VFS_ERR_CORRUPT
    var src_st = scene_state_get(src)
    var dst_st = scene_state_get(incoming)
    dst_st.cam_yaw = src_st.cam_yaw
    dst_st.cam_pitch = src_st.cam_pitch
    dst_st.cam_dist = src_st.cam_dist
    dst_st.cam_target_x = src_st.cam_target_x
    dst_st.cam_target_y = src_st.cam_target_y
    dst_st.cam_target_z = src_st.cam_target_z
    scene_state_set(incoming, dst_st)
    return VFS_OK


def restore_history(
    mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    ptr: UInt64, n: UInt64,
) -> Bool:
    var incoming = World.empty()
    if stage_snapshot(world, incoming, alloc_fn, free_fn, ptr, n) != VFS_OK:
        return False
    world = incoming^
    return True


def _capture_snapshot_into(
    world: World,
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
        var bytes = mem.value().unsafe_bitcast[UInt8]()
        var written = world.save_snapshot(Span(unsafe_ptr=bytes, length=Int(cap)), exact_handles=True)
        if written > 0:
            free_pages(free_fn, buf_ptr, buf_cap)
            buf_ptr = UInt64(Int(mem.value()))
            buf_cap = cap
            out_len = UInt64(written)
            return True
        free_fn(mem.value(), cap)
        cap *= 2
    return False


def _free_undo_entry(mut entry: UndoEntry, free_fn: FreePagesFn):
    free_pages(free_fn, entry.buf_ptr, entry.buf_cap)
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
    """Returns True iff the active undo entry at cursor was authored by CMD_SRC_AGENT (1)."""
    return stack.cursor > 0 and not stack.failed and stack.entries[Int(stack.cursor)].source == 1


@always_inline
def undo_seal_coalesce(mut stack: UndoStack):
    """Seals the current Undo entry on drag release so the next edit creates a distinct step."""
    if stack.cursor >= 0 and Int(stack.cursor) < UNDO_MAX_SLOTS:
        var e = stack.entries[Int(stack.cursor)]
        e.merge_key = 0
        stack.entries[Int(stack.cursor)] = e


def undo_capture_baseline(
    mut stack: UndoStack,
    world: World,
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
    world: World,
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
    var src = stack.active_source
    if src == 1:
        stack.human_edit_after_agent = False
    elif src == 0:
        for k in range(1, i):
            if stack.entries[k].source == 1:
                stack.human_edit_after_agent = True
                break
    stack.entries[i] = UndoEntry(ptr, cap, n, selected_eid, merge_key, stack.serial, action, src, SceneDocument.empty(), MsceneCamera.default())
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


def undo_restore_current(mut stack: UndoStack, mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Takes back a preview: the world returns to the last edit, if the history holds it."""
    if stack.failed or stack.cursor < 0:
        return False
    var entry = stack.entries[Int(stack.cursor)]
    return restore_history(world, alloc_fn, free_fn, entry.buf_ptr, entry.byte_len)


def undo_apply_undo(
    mut stack: UndoStack,
    mut world: World,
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
    if world.is_alive(Entity.from_raw(edited)) and edited != scene_root(world):
        selected_eid = edited
    else:
        selected_eid = entry.selected_eid if world.is_alive(Entity.from_raw(entry.selected_eid)) else scene_root(world)
    return True


def undo_apply_redo(
    mut stack: UndoStack,
    mut world: World,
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
    selected_eid = entry.selected_eid if world.is_alive(Entity.from_raw(entry.selected_eid)) else scene_root(world)
    return True


# =========================================================================
# Anchored 8-Slot RAM Checkpoint Bank (Slot 0 = Un-Evictable auto:pre-agent)
# =========================================================================
def _free_checkpoint(mut cp: CheckpointEntry, free_fn: FreePagesFn):
    free_pages(free_fn, cp.buf_ptr, cp.buf_cap)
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
    world: World,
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
        cid, UInt32(world.entity_count()), view_mode, 1, UInt8(ln), 0,
        st.cam_yaw, st.cam_pitch, st.cam_dist,
        st.cam_target_x, st.cam_target_y, st.cam_target_z,
        time_s, lbl, bank.active_document,
    )
    return cid


def checkpoint_save_pre_agent(
    mut bank: CheckpointBank,
    world: World,
    selected_eid: UInt64,
    view_mode: UInt32,
    time_s: Float32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> UInt32:
    """Captures un-evictable Slot 0 ('auto:pre-agent') before an AI/IPC agent mutates the scene."""
    var b = StaticString("auto:pre-agent").as_bytes()
    return checkpoint_save_slot(
        bank, 0, world, selected_eid, view_mode, time_s, b.unsafe_ptr(), len(b), alloc_fn, free_fn,
    )


def checkpoint_save_named(
    mut bank: CheckpointBank,
    world: World,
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
    mut world: World,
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
    selected_eid = cp.selected_eid if world.is_alive(Entity.from_raw(cp.selected_eid)) else scene_root(world)
    scene_set_camera(world, cp.cam_yaw, cp.cam_pitch, cp.cam_dist, cp.cam_tx, cp.cam_ty, cp.cam_tz)
    view_mode = cp.view_mode
    return True


def checkpoint_restore_by_id(
    bank: CheckpointBank,
    cp_id: UInt32,
    mut world: World,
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
