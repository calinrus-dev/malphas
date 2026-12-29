"""Component ids of a scene file."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs import KeepScale, World
from ecs.planar_meta import _fnv_slice, schema_hash_of
from ecs.registry import (
    COMP_FLAG_FOREIGN, COMP_FLAG_INCOMPLETE, COMP_FLAG_PENDING, COMP_FLAG_RENAMED, COMP_FLAG_REPORTED, COMP_FLAG_RETIRED, COMP_FLAG_SHARED, COMP_FLAG_UNBOUND, DTYPE_BOOL,
    DTYPE_F32, DTYPE_F64, DTYPE_OPAQUE_POD, DTYPE_U32, DTYPE_U64, FIELD_FLAG_PLANAR_SOA, FIELD_LEAF_SHIFT, MAX_COMPONENTS, MAX_FIELD_DESCS,
    STORAGE_TABLE_BLOB, STORAGE_TABLE_PLANAR_SOA, STORAGE_TAG_ZERO, CompMask256, CompNameEntry, CompPlanarLayout, FieldDesc,
)
from ecs.snapshot_ids import _snapshot_register_schemas, ecs_snapshot_renumber
from ecs.world_core import EcsWorld
from ecs.world_migrate import NAME_SEED, ecs_claim_component, ecs_claim_names, ecs_component_updated, ecs_field_fits, ecs_find_field, ecs_migrate_components
from ecs.world_snapshot_val import SNAP_FLAG_HAS_SCHEMAS, _field, _read_u32, _read_u64_align4, _schema_entry_bytes
from ecs.world_storage import ecs_component_rows, ecs_find_component_by_hash, ecs_register_component_at_id
from hud import HudText
from scene.scene_components import rhi_lookup_scene_comp_ids, rhi_register_scene_components
from vfs.vfs import (
    MSCENE_FIELD_BYTES, MSCENE_FLAG_FIELD_TABLE, MSCENE_UNKNOWN_FLAGS, MSCENE_VERSION, VFS_ERR_ALLOC, VFS_ERR_IO,
    VFS_ERR_MAGIC, VFS_ERR_OVERFLOW, VFS_ERR_VERSION, VFS_OK, MsceneSchemaEntry, MsceneView, mscene_fields_valid,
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


def component_note(world: World, cid: Int, what: StringSpan, count: Int = -1, field: Optional[FieldDesc] = None) -> LogText:
    """`<name>.<field> (objects: <count>): <what>`, with the hash of a component that has no name."""
    var name = world.raw().comp_names()[unsafe_offset=cid]; var length = name.name_len()
    var note = LogText(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=Pointer(to=name).unsafe_bitcast[UInt8](), length=length)))
    if length == 0: note.append("0x"); _append_hex(note, world.raw().comp_descs()[unsafe_offset=cid].name_hash)
    if field:
        var fd = field.value(); note.append(".")
        note.append(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=Pointer(to=fd.name_bytes_0).unsafe_bitcast[UInt8](), length=Int(fd.name_len))))
    note.append(" (objects: "); note.append_int(count if count >= 0 else ecs_component_rows(world.raw(), cid)); note.append("): "); note.append(what)
    return note^


def _append_type(mut text: LogText, field: FieldDesc):
    var code = field.dtype_code; var opaque = code == DTYPE_OPAQUE_POD
    if code == DTYPE_BOOL: text.append("Bool"); return
    if not opaque: text.append("Float" if code <= DTYPE_F64 else "Int" if (code & 1) != 0 else "UInt")
    text.append_int(Int(field.byte_size) * (1 if opaque else 8)); text.append(" bytes" if opaque else "")


def sim_next_note(mut world: World, at_load: Bool, mut warns: Bool) -> Optional[LogText]:
    """Reports, once, the next change that `ecs_migrate_components` made, or the next component on an object that no loaded
    type reads. Those of a project wait for its first tick. `warns` tells whether something was lost or is not in use."""
    for cid in range(8, Int(world.raw().comp_count)):
        ref old = world.raw_mut().comp_descs()[unsafe_offset=cid]; var rows = Int(old.hook_ctx >> 40)
        if (old.flags & (COMP_FLAG_RETIRED | COMP_FLAG_REPORTED)) != COMP_FLAG_RETIRED or rows == 0: continue
        var new = Int(old.hook_ctx & 0xFF); var older = Int((old.hook_ctx >> 16) & 0xFFFFFF); rows -= older
        for line in range(Int((old.hook_ctx >> 8) & 0xFF), Int(old.field_desc_count) + 2 if rows != 0 else 1):
            old.hook_ctx = (old.hook_ctx & ~UInt64(0xFF00)) | UInt64(line + 1) << 8; warns = line != 1  # Bits 8 to 15 count the lines
            if line == 0 and older != 0: return component_note(world, new, "older copy dropped", older)
            if line == 1 and ecs_component_updated(world.raw(), cid, new): return component_note(world, new, "updated to the current fields", rows)
            if line < 2: continue
            var field = world.raw().field_descs()[unsafe_offset=Int(old.field_desc_start) + line - 2]
            var at = ecs_find_field(world.raw(), new, field.name_hash)
            if at < 0: return component_note(world, new, "dropped", rows, field)
            var current = world.raw().field_descs()[unsafe_offset=at]
            if ecs_field_fits(field, current): continue
            var note = component_note(world, new, "reset, ", rows, field)
            _append_type(note, field); note.append(" to "); _append_type(note, current); return note^
        old.flags |= COMP_FLAG_REPORTED; old.hook_ctx = UInt64(new)
    warns = True; var descs = world.raw_mut().comp_descs(); var names = world.raw().comp_names()
    for cid in range(8, Int(world.raw().comp_count)):
        ref desc = descs[unsafe_offset=cid]; var name = names[unsafe_offset=cid]
        if (desc.flags & (COMP_FLAG_UNBOUND | COMP_FLAG_SHARED)) == 0 or (desc.flags & COMP_FLAG_REPORTED) != 0 or (at_load and not name.is_engine()): continue
        if ecs_component_rows(world.raw(), cid) == 0: continue
        desc.flags |= COMP_FLAG_REPORTED; var shared = False
        for other in range(8, Int(world.raw().comp_count) if name.name_len() != 0 else 8):
            var used = (descs[unsafe_offset=other].flags & COMP_FLAG_UNBOUND) == 0 or ecs_component_rows(world.raw(), other) != 0
            shared = shared or (other != cid and used and names[unsafe_offset=other] == name)
        return component_note(world, cid, "kept, two types use this name" if shared else "kept, no loaded type reads it")
    return None


def sim_next_kept(mut world: World, at_load: Bool) -> Optional[LogText]:
    """`sim_next_note` for a host that only logs warnings."""
    while True:
        var warns = True; var note = sim_next_note(world, at_load, warns)
        if warns or not note: return note^


def sim_unbind_project_components(mut world: World, closed: Bool = False):
    """Leaves the components of a project for the next code that registers them, as if a file had given them. Those of a
    `closed` project only go back to a type with the same hash, so another project cannot take them by name."""
    for cid in range(8, Int(world.raw().comp_count)):
        ref desc = world.raw_mut().comp_descs()[unsafe_offset=cid]
        if not world.raw().comp_names()[unsafe_offset=cid].is_engine(): desc.flags = (desc.flags & ~COMP_FLAG_REPORTED) | COMP_FLAG_UNBOUND
        if closed and (desc.flags & COMP_FLAG_UNBOUND) != 0: desc.flags = (desc.flags & ~COMP_FLAG_RETIRED) | COMP_FLAG_FOREIGN


def migrate_scene(mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Moves what a loaded snapshot has of older types to the types of `world`. Those of a project look for more after its
    next tick, when the type with the hash of the snapshot can be there. Returns False without memory."""
    for cid in range(8, Int(world.raw().comp_count)):
        ref desc = world.raw_mut().comp_descs()[unsafe_offset=cid]
        desc.flags = (desc.flags & ~COMP_FLAG_PENDING) | (COMP_FLAG_PENDING if ecs_component_rows(world.raw(), cid) == 0 else UInt8(0))
        if world.raw().comp_names()[unsafe_offset=cid].is_engine(): ecs_claim_component(world.raw_mut(), cid)
    ecs_claim_names(world.raw_mut(), engine_only=True)  # The host registers all of those before a scene loads
    return ecs_migrate_components(world.raw_mut(), alloc_fn, free_fn)


def released_component(hash: UInt64) -> StaticString:
    """Name and fields of a component as v0.1.0 to v0.2.1 saved it, whose files do not have them. Empty for any other.
    Closed: a later release describes itself. `:u4` is a UInt32, `:u8` a UInt64 and the rest are Float32."""
    if hash == 0xA0F1A00AA244369B: return "malphas.SceneLight kind:u4 color_r color_g color_b intensity range dir_x dir_y dir_z inner_cos outer_cos flags:u4"
    if hash == 0x8B849F25594B4AF7: return "malphas.PbrMaterial albedo_r albedo_g albedo_b roughness metallic ao_strength emissive_r emissive_g emissive_b emissive_strength clearcoat uv_scale"
    if hash == 0x25AC27594640C463: return "malphas.MaterialCoverage alpha_mode:u4 opacity cutoff transmission"
    if hash == 0xD0405FF21791BF25: return "malphas.Collider shape:u4 size_x size_y size_z friction restitution mass"
    if hash == 0x5A3B4A885980510D: return "malphas.SceneCamera proj_kind:u4 fov_deg near_z far_z ortho_height exposure_ev100 yaw pitch dist flags:u4 bookmark_slot:u4 pad0:u4"
    if hash == 0x1F9AF68CD0763CCB: return "malphas.SceneEnvironment sky_mode:u4 sun_azimuth_deg sun_elevation_deg sun_intensity exposure_ev100 ambient_intensity bloom_threshold bloom_strength tonemap_mode:u4 fog_density fog_height pad0:u4"
    if hash == 0x989AD4EE1C6F7175: return "malphas.SceneAnimator skin_slot:u4 clip_index:u4 speed blend_duration playing:u4 fsm_trigger:u4 layer_clip:u4 layer_root_bone:u4 layer_weight ik_mode:u4 ik_bone:u4 ik_weight ik_target_x ik_target_y ik_target_z flags:u4"
    if hash == 0xF3C7AA637DE820F1 or hash == 0x63EBAF2CAFB4482F: return "malphas.AuthoredMeshRef kind:u4 pad0:u4"
    if hash == 0x4588A2E076F373A7 or hash == 0x6FA9A513A16E1D29: return "malphas.SceneRoleBindings r0:u8 t0:u8 r1:u8 t1:u8 r2:u8 t2:u8 r3:u8 t3:u8 r4:u8 t4:u8 r5:u8 t5:u8 r6:u8 t6:u8 r7:u8 t7:u8"
    if hash == 0x12DD53C5EE74DFAB: return "malphas.LocalRotation x y z w"
    if hash == 0xE100057E585BDA21: return "malphas.WorldBasis xx xy xz yx yy yz zx zy zz"
    if hash == 0x63CC906D54D318F3: return "malphas.KeepScale"
    return ""


def _describe_released(mut raw: EcsWorld, cid: Int, text: StaticString):
    """Gives a component the name, the fields and the columns that `released_component` states."""
    ref desc = raw.comp_descs()[unsafe_offset=cid]; desc.field_desc_start = UInt16(raw.field_desc_count)
    var layout = CompPlanarLayout.empty(); layout.struct_size = desc.size_bytes
    var b = text.as_bytes(); var start = 0; var offset = 0
    for end in range(len(b) + 1):
        if end < len(b) and b[end] != 32: continue
        var typed = b[end - 3] == 58; var size = Int(b[end - 1]) - 48 if typed else 4  # ':'
        var name = StringSpan(unsafe_from_utf8=b[start : end - 3 if typed else end])
        var chars = CompNameEntry.from_slice(name); var leaf = Int(layout.leaf_count)
        if start == 0: raw.comp_names()[unsafe_offset=cid] = chars
        elif raw.field_desc_count == UInt32(MAX_FIELD_DESCS): desc.flags |= COMP_FLAG_INCOMPLETE; return
        else:
            offset = (offset + size - 1) & ~(size - 1)
            raw.field_descs()[unsafe_offset=Int(raw.field_desc_count)] = FieldDesc(
                _fnv_slice(NAME_SEED, name), chars.w0, chars.w1, chars.w2, UInt16(offset), UInt16(size), UInt16(size),
                DTYPE_F32 if not typed else DTYPE_U32 if size == 4 else DTYPE_U64, UInt8(name.byte_length()),
                FIELD_FLAG_PLANAR_SOA | UInt32(leaf) << FIELD_LEAF_SHIFT, UInt32(cid),
            )
            layout.leaf_sizes[leaf] = UInt8(size); layout.leaf_struct_offsets[leaf] = UInt16(offset); layout.leaf_count += 1
            layout.max_leaf_bytes = max(layout.max_leaf_bytes, UInt8(size)); raw.field_desc_count += 1; desc.field_desc_count += 1; offset += size
        start = end + 1
    raw.comp_planar_layouts()[unsafe_offset=cid] = layout


comptime SCENE_SCHEMA_BYTES: UInt64 = 65536  # MAX_COMPONENTS entries, then MAX_FIELD_DESCS records of 48 bytes


def scene_schema_table(world: World, var listed: CompMask256, entries: Pointer[MsceneSchemaEntry, MutUntrackedOrigin]) -> Tuple[UInt32, Span[UInt8, ImmAnyOrigin], CompMask256]:
    """Describes the components of `world` for its file, in `SCENE_SCHEMA_BYTES` at `entries`: how many entries, the field
    records, and the components without them. `listed` ones have an entry even if no object has them."""
    ref raw = world.raw(); var unnamed = CompMask256.zero(); var count = 0; var field_count = 0
    var records = entries.unsafe_bitcast[FieldDesc]().unsafe_offset(MAX_COMPONENTS); var first = rhi_lookup_scene_comp_ids(world).light_cid
    # The snapshot also stores the archetypes that no object uses any more.
    for a in range(world.archetype_count()): listed = listed.union(raw.archetypes()[unsafe_offset=a].mask256())
    for cid in range(Int(raw.comp_count)):
        var cd = raw.comp_descs()[unsafe_offset=cid]; var ne = raw.comp_names()[unsafe_offset=cid]
        # Beyond the core and the first scene components, a scene only lists what it uses.
        var used = cid < 8 or first <= cid < first + 8 or (listed.has(cid) and (cd.flags & COMP_FLAG_RETIRED) == 0) or ecs_component_rows(raw, cid) != 0
        if not used or cd.name_hash == 0: continue
        entries[unsafe_offset=count] = MsceneSchemaEntry(UInt16(cid), cd.size_bytes, UInt32(cd.storage_kind), cd.name_hash, ne.w0, ne.w1, ne.w2, ne.w3 & 0x00FFFFFFFFFFFFFF)
        count += 1
        var fields = raw.field_descs().unsafe_offset(Int(cd.field_desc_start)); var known = Int(cd.field_desc_count)
        if cid < 8: continue
        if known == 0 or (cd.flags & COMP_FLAG_INCOMPLETE) != 0 or not mscene_fields_valid(fields.unsafe_bitcast[UInt8]().as_imm(), known, Int(cd.size_bytes)):
            unnamed = unnamed.with_bit(cid); continue
        for i in range(known): records[unsafe_offset=field_count + i] = fields[unsafe_offset=i]
        field_count += known
    return (UInt32(count), Span[UInt8, ImmAnyOrigin](unsafe_ptr=records.unsafe_bitcast[UInt8]().as_imm(), length=field_count * MSCENE_FIELD_BYTES), unnamed)


def match_scene_components(mut world: World, view: MsceneView, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Gives each component of a loaded file the id with its hash, storage and size in `world`, a new world with those of the
    session. Any other is registered as the file describes it, for a type to claim. Call it before the snapshot loads.
    Returns False if the file is damaged or holds too many components."""
    ref raw = world.raw_mut(); var descs = raw.comp_descs()
    var lists_all = (view.header.flags & MSCENE_FLAG_FIELD_TABLE) != 0; var ids = Array[UInt8, MAX_COMPONENTS](fill=0); var used = CompMask256.zero()
    for cid in range(MAX_COMPONENTS):
        ids[cid] = UInt8(cid) if cid < 8 or not lists_all else 0
        descs[unsafe_offset=cid].flags &= ~COMP_FLAG_REPORTED
        if (descs[unsafe_offset=cid].flags & COMP_FLAG_RENAMED) != 0: descs[unsafe_offset=cid].flags |= COMP_FLAG_UNBOUND  # Its code must run again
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
        var cid = MAX_COMPONENTS
        for c in range(8, MAX_COMPONENTS):
            ref d = descs[unsafe_offset=c]
            if d.name_hash == hash and d.storage_kind == kind and d.size_bytes == entry.size: cid = c
        if cid == MAX_COMPONENTS:
            cid = saved if not used.has(saved) else 8 if kind == STORAGE_TAG_ZERO else 64
            while cid < MAX_COMPONENTS and used.has(cid): cid += 1
            if cid == MAX_COMPONENTS: return False
            if kind == STORAGE_TAG_ZERO or not described:  # The schemas of the snapshot give the others.
                _ = ecs_register_component_at_id(raw, alloc_fn, cid, hash, Int(entry.size), 8, kind if kind != STORAGE_TABLE_PLANAR_SOA or Bool(released_component(hash)) else STORAGE_TABLE_BLOB, free_fn=free_fn)
                descs[unsafe_offset=cid].flags = COMP_FLAG_UNBOUND
        used = used.with_bit(cid); ids[saved] = UInt8(cid)
    if not ecs_snapshot_renumber(view.payload_ptr, view.payload_size, ids.unsafe_ptr().as_imm()): return False
    if described and not _snapshot_register_schemas(raw, alloc_fn, free_fn, view.payload_ptr): return False
    for i in range(view.header.schema_count):
        var entry = view.schema_at(i).value(); var cid = Int(ids[Int(entry.comp_id)]); ref desc = descs[unsafe_offset=cid]
        if cid < 8 or (desc.flags & (COMP_FLAG_UNBOUND | COMP_FLAG_RETIRED)) != COMP_FLAG_UNBOUND: continue
        desc.flags &= ~COMP_FLAG_FOREIGN; var known = Int(desc.field_desc_count)
        var released = released_component(entry.schema_hash) if not lists_all else StaticString("")
        if Bool(released) and known == 0: _describe_released(raw, cid, released)
        if released: continue
        var length = 0; entry.name3 &= 0x00FFFFFFFFFFFFFF
        while length < 31 and 32 <= entry.name_byte(length) < 127: length += 1
        if length != 0 or known == 0: raw.comp_names()[unsafe_offset=cid] = CompNameEntry(entry.name0, entry.name1, entry.name2, entry.name3 | UInt64(length) << 56)
        var layout = raw.comp_planar_layouts()[unsafe_offset=cid]; var leaf = 0
        if known == 0: desc.field_desc_start = UInt16(raw.field_desc_count)
        for k in range(Int(view.header.field_count)):
            var field = _field[DType.uint64](view.fields_ptr).unsafe_bitcast[FieldDesc]()[unsafe_offset=k]
            if field.comp_id != UInt32(entry.comp_id): continue
            if desc.size_bytes != entry.size or (desc.storage_kind == STORAGE_TABLE_PLANAR_SOA and (
                leaf >= Int(layout.leaf_count) or UInt16(layout.leaf_sizes[leaf]) != field.byte_size or layout.leaf_struct_offsets[leaf] != field.byte_offset
            )): return False
            if known != 0 and leaf >= known: return False
            if known == 0 and raw.field_desc_count == UInt32(MAX_FIELD_DESCS): desc.flags |= COMP_FLAG_INCOMPLETE; break
            field.comp_id = UInt32(cid); raw.field_descs()[unsafe_offset=Int(desc.field_desc_start) + leaf] = field; leaf += 1
            if known == 0: raw.field_desc_count += 1; desc.field_desc_count += 1
    _ = rhi_register_scene_components(world, alloc_fn, free_fn)
    return True
