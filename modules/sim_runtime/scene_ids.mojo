"""Component ids of a scene file."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs import KeepScale, World
from ecs.planar_meta import schema_hash_of
from ecs.registry import (
    COMP_FLAG_INCOMPLETE, COMP_FLAG_REPORTED, COMP_FLAG_UNBOUND, MAX_COMPONENTS, MAX_FIELD_DESCS, STORAGE_TABLE_BLOB,
    STORAGE_TABLE_PLANAR_SOA, STORAGE_TAG_ZERO, CompMask256, CompNameEntry, FieldDesc,
)
from ecs.snapshot_ids import _snapshot_register_schemas, ecs_snapshot_renumber
from ecs.world_snapshot_val import SNAP_FLAG_HAS_SCHEMAS, _field, _read_u32, _read_u64_align4, _schema_entry_bytes
from ecs.world_storage import ecs_component_rows, ecs_find_component_by_hash, ecs_register_component_at_id
from hud import HudText
from scene.scene_refs import AuthoredMeshRef, SceneRoleBindings
from vfs.vfs import (
    MSCENE_FLAG_FIELD_TABLE, MSCENE_UNKNOWN_FLAGS, MSCENE_VERSION, VFS_ERR_ALLOC, VFS_ERR_IO,
    VFS_ERR_MAGIC, VFS_ERR_OVERFLOW, VFS_ERR_VERSION, VFS_OK, MsceneView,
)

comptime LogText = HudText[128]


def _append_hex(mut text: LogText, value: UInt64, digits: Int = 1):
    if value > 15 or digits > 1: _append_hex(text, value >> 4, digits - 1)
    text.append(StringSpan(unsafe_from_utf8=StaticString("0123456789ABCDEF").as_bytes()[Int(value & 15) :][:1]))


def scene_note(rc: Int32, view: MsceneView, path: Pointer[UInt8, ImmAnyOrigin]) -> LogText:
    """Why a scene file did not open, or what a save drops from one that did. Empty if there is nothing to say."""
    var note = LogText(); var optional = view.header.flags >> 16 << 16
    if rc == VFS_OK and optional == 0: return note^
    if rc == VFS_ERR_IO or rc == VFS_ERR_ALLOC: note.append("Cannot read ")
    var name = 0; var end = 0
    while path[unsafe_offset=end] != 0: end += 1; name = end if path[unsafe_offset=end - 1] == 47 else name  # '/'
    note.append(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=path.unsafe_offset(name), length=end - name)))
    if rc == VFS_OK:
        note.append(" has optional data 0x"); _append_hex(note, UInt64(optional), 8); note.append(" that a save drops")
    elif rc == VFS_ERR_VERSION:
        var unknown = view.header.flags & MSCENE_UNKNOWN_FLAGS; note.append(" needs a newer Malphas (")
        if view.header.version != MSCENE_VERSION: note.append("format "); note.append_int(Int(view.header.version))
        elif unknown != 0: note.append("flags 0x"); _append_hex(note, UInt64(unknown), 4)
        else: note.append("snapshot "); note.append_int(Int(view.snapshot_version))
        note.append(")")
    elif rc == VFS_ERR_OVERFLOW: note.append(" is too large")
    elif rc == VFS_ERR_MAGIC: note.append(" is not a scene")
    elif rc != VFS_ERR_IO and rc != VFS_ERR_ALLOC: note.append(" is damaged")
    return note^


def component_note(world: World, cid: Int, what: StringSpan) -> LogText:
    """`<name> (objects: <count>): <what>`, with the hash of a component that has no name."""
    var name = world.raw().comp_names()[unsafe_offset=cid]; var length = name.name_len()
    var note = LogText(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=Pointer(to=name).unsafe_bitcast[UInt8](), length=length)))
    if length == 0: note.append("0x"); _append_hex(note, world.raw().comp_descs()[unsafe_offset=cid].name_hash)
    note.append(" (objects: "); note.append_int(ecs_component_rows(world.raw(), cid)); note.append("): "); note.append(what)
    return note^


def sim_next_kept(mut world: World, at_load: Bool) -> Optional[LogText]:
    """Reports, once, the next component on an object that no loaded type reads. Those of a project wait for its first tick."""
    for cid in range(8, Int(world.raw().comp_count)):
        ref desc = world.raw_mut().comp_descs()[unsafe_offset=cid]
        var waits = at_load and not world.raw().comp_names()[unsafe_offset=cid].is_engine()
        if (desc.flags & (COMP_FLAG_UNBOUND | COMP_FLAG_REPORTED)) == COMP_FLAG_UNBOUND and not waits and ecs_component_rows(world.raw(), cid) != 0:
            desc.flags |= COMP_FLAG_REPORTED
            return component_note(world, cid, "kept, no loaded type reads it")
    return None


def sim_unbind_project_components(mut world: World):
    """Leaves the components of a project for the next code that registers them, as if a file had given them."""
    for cid in range(8, Int(world.raw().comp_count)):
        ref desc = world.raw_mut().comp_descs()[unsafe_offset=cid]
        if not world.raw().comp_names()[unsafe_offset=cid].is_engine(): desc.flags = (desc.flags & ~COMP_FLAG_REPORTED) | COMP_FLAG_UNBOUND


def match_scene_components(mut world: World, view: MsceneView, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Gives each component of a loaded file the id with its hash, storage and size in `world`, a new world with those of the
    session. Any other is registered as the file describes it, for a type to claim. Call it before the snapshot loads.
    Returns False if the file is damaged or holds too many components."""
    ref raw = world.raw_mut(); var descs = raw.comp_descs()
    var lists_all = (view.header.flags & MSCENE_FLAG_FIELD_TABLE) != 0; var ids = Array[UInt8, MAX_COMPONENTS](fill=0); var used = CompMask256.zero()
    for cid in range(MAX_COMPONENTS):
        ids[cid] = UInt8(cid) if cid < 8 or not lists_all else 0
        descs[unsafe_offset=cid].flags &= ~COMP_FLAG_REPORTED
        if descs[unsafe_offset=cid].name_hash != 0: used = used.with_bit(cid)
    var described = view.payload_size >= 32 and (_read_u32(view.payload_ptr + 24) & SNAP_FLAG_HAS_SCHEMAS) != 0
    # Released editors left out the components of the archetypes without objects. The identity checks the bounds.
    if described and not lists_all and ecs_snapshot_renumber(view.payload_ptr, view.payload_size, ids.unsafe_ptr().as_imm()):
        var at = view.payload_ptr + UInt64(_read_u32(view.payload_ptr + 28)) + 4
        for _ in range(Int(_read_u32(at - 4))):
            var known = ecs_find_component_by_hash(raw, _read_u64_align4(at + 4))
            if known >= 64: ids[Int(_read_u32(at))] = UInt8(known)
            at += _schema_entry_bytes(at)
    if not lists_all: ids[8] = UInt8(max(ecs_find_component_by_hash(raw, schema_hash_of[KeepScale]()), 8))  # And their only tag
    for i in range(view.header.schema_count):
        var entry = view.schema_at(i).value()
        var saved = Int(entry.comp_id); var kind = UInt8(entry.flags & 0xFF); var hash = entry.schema_hash
        if saved < 8: continue
        if saved >= MAX_COMPONENTS or (kind == STORAGE_TAG_ZERO) != (entry.size == 0) or (entry.size != 0 and saved < 64): return False
        # Only v0.1.0 saved snapshots without schemas, and two of its types have moved to another module.
        if not described and hash == 0xF3C7AA637DE820F1: hash = schema_hash_of[AuthoredMeshRef]()
        if not described and hash == 0x4588A2E076F373A7: hash = schema_hash_of[SceneRoleBindings]()
        var cid = MAX_COMPONENTS
        for c in range(8, MAX_COMPONENTS):
            ref d = descs[unsafe_offset=c]
            if d.name_hash == hash and d.storage_kind == kind and d.size_bytes == entry.size: cid = c
        if cid == MAX_COMPONENTS:
            cid = saved if not used.has(saved) else 8 if kind == STORAGE_TAG_ZERO else 64
            while cid < MAX_COMPONENTS and used.has(cid): cid += 1
            if cid == MAX_COMPONENTS: return False
            if kind == STORAGE_TAG_ZERO or not described:  # The schemas of the snapshot give the others.
                _ = ecs_register_component_at_id(raw, alloc_fn, cid, hash, Int(entry.size), 8, kind if kind != STORAGE_TABLE_PLANAR_SOA else STORAGE_TABLE_BLOB, free_fn=free_fn)
                descs[unsafe_offset=cid].flags = COMP_FLAG_UNBOUND
        used = used.with_bit(cid); ids[saved] = UInt8(cid)
    if not ecs_snapshot_renumber(view.payload_ptr, view.payload_size, ids.unsafe_ptr().as_imm()): return False
    if described and not _snapshot_register_schemas(raw, alloc_fn, free_fn, view.payload_ptr): return False
    for i in range(view.header.schema_count):
        var entry = view.schema_at(i).value(); var cid = Int(ids[Int(entry.comp_id)]); ref desc = descs[unsafe_offset=cid]
        if cid < 8 or (desc.flags & COMP_FLAG_UNBOUND) == 0 or desc.field_desc_count != 0: continue
        var length = 0; entry.name3 &= 0x00FFFFFFFFFFFFFF
        while length < 31 and 32 <= entry.name_byte(length) < 127: length += 1
        raw.comp_names()[unsafe_offset=cid] = CompNameEntry(entry.name0, entry.name1, entry.name2, entry.name3 | UInt64(length) << 56)
        var layout = raw.comp_planar_layouts()[unsafe_offset=cid]; desc.field_desc_start = UInt16(raw.field_desc_count)
        for k in range(Int(view.header.field_count)):
            var leaf = Int(desc.field_desc_count); var field = _field[DType.uint64](view.fields_ptr).unsafe_bitcast[FieldDesc]()[unsafe_offset=k]
            if field.comp_id != UInt32(entry.comp_id): continue
            if desc.size_bytes != entry.size or (desc.storage_kind == STORAGE_TABLE_PLANAR_SOA and (
                leaf >= Int(layout.leaf_count) or UInt16(layout.leaf_sizes[leaf]) != field.byte_size or layout.leaf_struct_offsets[leaf] != field.byte_offset
            )): return False
            if raw.field_desc_count == UInt32(MAX_FIELD_DESCS): desc.flags |= COMP_FLAG_INCOMPLETE; break
            field.comp_id = UInt32(cid); raw.field_descs()[unsafe_offset=Int(raw.field_desc_count)] = field
            raw.field_desc_count += 1; desc.field_desc_count += 1
    return True
