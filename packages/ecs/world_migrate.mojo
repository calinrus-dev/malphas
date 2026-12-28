"""Moves component values to the type that takes their place, by field name."""

from std.memory import bitcast
from ecs.archetype import make_entity_id
from ecs.planar_meta import _fnv_slice
from ecs.registry import (
    COMP_FLAG_FOREIGN, COMP_FLAG_INCOMPLETE, COMP_FLAG_PENDING, COMP_FLAG_RENAMED, COMP_FLAG_REPORTED, COMP_FLAG_RETIRED, COMP_FLAG_SHARED, COMP_FLAG_UNBOUND, DTYPE_BOOL, DTYPE_F32, DTYPE_F64,
    DTYPE_OPAQUE_POD, STORAGE_SPARSE_SET, STORAGE_TABLE_PLANAR_SOA, STORAGE_TAG_ZERO, CompMask256, CompNameEntry, FieldDesc,
)
from ecs.slab import align_up_64
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_core import EcsWorld, _alloc_raw, _copy_raw_bytes, _round_page_4k, _zero_raw_bytes, entity_buffer, free_pages
from ecs.world_mutate import ecs_get_dynamic_blob, ecs_get_planar_leaf_ptr, ecs_set_dynamic_blob, ecs_transition_comp_id
from ecs.world_storage import (
    ecs_component_rows, ecs_get_sparse_component, ecs_register_component_at_id, ecs_remove_sparse_component, ecs_set_sparse_component,
)

comptime NAME_SEED: UInt64 = 14695981039346656037


def ecs_copy_registrations(src: EcsWorld, mut dst: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Registers the components of `src` in `dst`, a new world or the one that `src` is a copy of, without their hooks."""
    # The fields go first: without memory for every component, those already there still find theirs.
    for i in range(Int(src.field_desc_count)):
        dst.field_descs()[unsafe_offset=i] = src.field_descs()[unsafe_offset=i]; dst.field_defaults()[unsafe_offset=i] = src.field_defaults()[unsafe_offset=i]
    dst.field_desc_count = src.field_desc_count
    for cid in range(8, Int(src.comp_count)):
        var d = src.comp_descs()[unsafe_offset=cid]
        if d.name_hash == 0: continue
        if dst.comp_descs()[unsafe_offset=cid].name_hash != d.name_hash and ecs_register_component_at_id(
            dst, alloc_fn, cid, d.name_hash, Int(d.size_bytes), Int(d.align_bytes), d.storage_kind, free_fn=free_fn,
        ) < 0: return False
        d.sparse_pool_idx = dst.comp_descs()[unsafe_offset=cid].sparse_pool_idx
        # The code of a hook belongs to a build of the project's systems, which the host can close.
        d.on_add_fn = 0; d.on_remove_fn = 0; d.on_set_fn = 0; d.dtor_fn = 0
        dst.comp_descs()[unsafe_offset=cid] = d; dst.comp_names()[unsafe_offset=cid] = src.comp_names()[unsafe_offset=cid]
        dst.comp_planar_layouts()[unsafe_offset=cid] = src.comp_planar_layouts()[unsafe_offset=cid]
    return True


def ecs_find_field(world: EcsWorld, cid: Int, name_hash: UInt64) -> Int:
    """Index in `field_descs` of the field of a component with a name, or -1."""
    var desc = world.comp_descs()[unsafe_offset=cid]; var start = Int(desc.field_desc_start)
    for i in range(start, start + Int(desc.field_desc_count)):
        if world.field_descs()[unsafe_offset=i].name_hash == name_hash: return i
    return -1


def ecs_field_fits(old: FieldDesc, new: FieldDesc) -> Bool:
    """Whether every value of a field survives in the type of another one."""
    var a = old.dtype_code; var b = new.dtype_code
    if a == b: return old.byte_size == new.byte_size
    if a == DTYPE_F32: return b == DTYPE_F64
    if a == DTYPE_F64 or a == DTYPE_OPAQUE_POD or b == DTYPE_OPAQUE_POD or b == DTYPE_BOOL: return False
    var bits = 1 if a == DTYPE_BOOL else Int(old.byte_size) * 8
    if b == DTYPE_F32 or b == DTYPE_F64: return bits <= (24 if b == DTYPE_F32 else 53)  # What the significand holds
    return Int(new.byte_size) * 8 > bits and ((b & 1) != 0 or (a & 1) == 0)  # The codes of the signed ones are odd


def ecs_component_updated(world: EcsWorld, old: Int, new: Int) -> Bool:
    """Whether `new` stores the values of `old` in another class, order or type, or has a field that `old` lacks."""
    var desc = world.comp_descs()[unsafe_offset=new]; var start = Int(desc.field_desc_start); var last = -1
    if world.comp_descs()[unsafe_offset=old].storage_kind != desc.storage_kind: return True
    for i in range(start, start + Int(desc.field_desc_count)):
        var field = world.field_descs()[unsafe_offset=i]; var at = ecs_find_field(world, old, field.name_hash)
        if at < 0 or at < last: return True
        var source = world.field_descs()[unsafe_offset=at]; last = at
        if source.dtype_code != field.dtype_code and ecs_field_fits(source, field): return True
    return False


def _former_word(names: Span[UInt8, ImmAnyOrigin], mut at: Int) -> Span[UInt8, ImmAnyOrigin]:
    """The next word of `FORMER_NAMES` from byte `at` on. Empty after the last one."""
    while at < len(names) and names[at] == 32: at += 1
    var start = at
    while at < len(names) and names[at] != 32: at += 1
    return names[start:at]


def _rename_field(mut world: EcsWorld, cid: Int, b: Span[UInt8, ImmAnyOrigin]):
    """Applies `.was=now` to what `cid` replaced, because a host moves values later without the code of the type."""
    var equals = 1
    while equals < len(b) and b[equals] != 61: equals += 1
    if equals >= len(b): return
    var was = _fnv_slice(NAME_SEED, StringSpan(unsafe_from_utf8=b[1:equals]))
    var name = StringSpan(unsafe_from_utf8=b[equals + 1 :]); var now = _fnv_slice(NAME_SEED, name); var text = CompNameEntry.from_slice(name)
    for old in range(8, Int(world.comp_count)):
        var desc = world.comp_descs()[unsafe_offset=old]; var index = ecs_find_field(world, old, was)
        if (desc.flags & COMP_FLAG_RETIRED) == 0 or Int(desc.hook_ctx & 0xFF) != cid: continue
        # A current name wins over a former one, in both components.
        if index < 0 or ecs_find_field(world, old, now) >= 0 or ecs_find_field(world, cid, was) >= 0: continue
        ref field = world.field_descs()[unsafe_offset=index]; field.name_hash = now; field.name_len = UInt8(min(name.byte_length(), 24))
        field.name_bytes_0 = text.w0; field.name_bytes_1 = text.w1; field.name_bytes_2 = text.w2


def _claim_name(mut world: EcsWorld, cid: Int, name: CompNameEntry):
    var descs = world.comp_descs(); var names = world.comp_names(); var left = CompMask256.zero(); var held = 0
    for other in range(8, Int(world.comp_count)):
        var desc = descs[unsafe_offset=other]
        if names[unsafe_offset=other] != name: continue
        if other == cid: held += Int((desc.flags & COMP_FLAG_PENDING) == 0 and ecs_component_rows(world, cid) != 0); continue  # Not those of this tick
        if (desc.flags & COMP_FLAG_UNBOUND) == 0:
            if names[unsafe_offset=cid] == name and ecs_component_rows(world, cid) == 0 and ecs_component_rows(world, other) != 0:
                descs[unsafe_offset=other].flags |= COMP_FLAG_SHARED
            return
        if desc.field_desc_count == 0 and desc.storage_kind != STORAGE_TAG_ZERO or (desc.flags & (COMP_FLAG_INCOMPLETE | COMP_FLAG_FOREIGN)) != 0: continue
        left = left.with_bit(other)
        if (desc.flags & COMP_FLAG_RETIRED) == 0 and ecs_component_rows(world, other) != 0: held += 1
    for other in range(8, Int(world.comp_count) if held < 2 else 8):
        ref old = descs[unsafe_offset=other]
        if not left.has(other) or ((old.flags & COMP_FLAG_RETIRED) != 0 and Int(old.hook_ctx & 0xFF) == cid): continue
        names[unsafe_offset=other] = names[unsafe_offset=cid]
        old.flags = (old.flags & ~COMP_FLAG_REPORTED) | COMP_FLAG_RETIRED; old.hook_ctx = UInt64(cid)


def _apply_former(mut world: EcsWorld, cid: Int, types: Bool):
    """Takes the former names of a type, or gives the current names to the fields of what it replaced."""
    var packed = world.comp_descs()[unsafe_offset=cid].hook_ctx
    if (world.comp_descs()[unsafe_offset=cid].flags & COMP_FLAG_RENAMED) == 0 or packed == 0: return
    var text: Pointer[UInt8, ImmAnyOrigin] = entity_buffer(packed & 0xFFFFFFFFFFFF).unsafe_bitcast[UInt8]().as_imm()
    var names = Span(unsafe_ptr=text, length=Int(packed >> 48))
    var at = 0; var word = _former_word(names, at)
    while len(word) != 0:
        if word[0] == 46 and not types: _rename_field(world, cid, word)
        elif word[0] != 46 and types: _claim_name(world, cid, CompNameEntry.from_slice(StringSpan(unsafe_from_utf8=word)))
        word = _former_word(names, at)


def ecs_claim_component(mut world: EcsWorld, cid: Int):
    """Retires what a file or another build left under the name of a bound type, unless two share the name. Its id is never
    used again, so a snapshot of before still finds it. `ecs_migrate_components` moves the values."""
    var name = world.comp_names()[unsafe_offset=cid]
    if (world.comp_descs()[unsafe_offset=cid].flags & (COMP_FLAG_UNBOUND | COMP_FLAG_INCOMPLETE)) != 0 or name.name_len() == 0: return
    _claim_name(world, cid, name)
    _apply_former(world, cid, types=False)


def ecs_claim_names(mut world: EcsWorld, engine_only: Bool = False):
    """`ecs_claim_component` for the types that had no values when bound or loaded, and then for their former names. A hash wins
    over a name, and a current name over a former one, so call it once all of those types are registered. One that registers later
    looks like a type that moved to another module, unless it has its own `COMPONENT_NAME`. Then call `ecs_migrate_components`."""
    for cid in range(8, Int(world.comp_count) if not engine_only else 8):
        if (world.comp_descs()[unsafe_offset=cid].flags & (COMP_FLAG_PENDING | COMP_FLAG_UNBOUND)) != COMP_FLAG_PENDING: continue
        ecs_claim_component(world, cid)
        world.comp_descs()[unsafe_offset=cid].flags &= ~COMP_FLAG_PENDING
    for cid in range(8, Int(world.comp_count)):
        var flags = world.comp_descs()[unsafe_offset=cid].flags
        if (flags & (COMP_FLAG_RENAMED | COMP_FLAG_UNBOUND | COMP_FLAG_INCOMPLETE)) != COMP_FLAG_RENAMED: continue
        if engine_only and not world.comp_names()[unsafe_offset=cid].is_engine(): continue
        _apply_former(world, cid, types=True)
        _apply_former(world, cid, types=False)  # Last, so that the order of the words does not matter
        world.comp_descs()[unsafe_offset=cid].hook_ctx = 0


def _read_struct(world: EcsWorld, entity_id: UInt64, cid: Int, dst: UInt64):
    """Writes the value of any storage kind to `dst` with the layout of its struct."""
    var desc = world.comp_descs()[unsafe_offset=cid]; var layout = world.comp_planar_layouts()[unsafe_offset=cid]
    _zero_raw_bytes(dst, Int(desc.size_bytes))
    var value = max(ecs_get_sparse_component(world, entity_id, cid), ecs_get_dynamic_blob(world, entity_id, cid))  # One is 0
    if desc.storage_kind == STORAGE_TABLE_PLANAR_SOA:
        for k in range(Int(layout.leaf_count)):
            var leaf = ecs_get_planar_leaf_ptr(world, entity_id, cid, k)
            _copy_raw_bytes(dst + UInt64(layout.leaf_struct_offsets[k]), leaf, Int(layout.leaf_sizes[k]))
    elif value != 0: _copy_raw_bytes(dst, value, Int(desc.size_bytes))  # Not a tag, nor a cold column that nobody wrote


def _convert(world: EcsWorld, old: Int, new: Int, src: UInt64, dst: UInt64, scratch: UInt64):
    """Fills the struct of `new` at `dst` from that of `old`, and what `old` cannot give from the defaults."""
    var desc = world.comp_descs()[unsafe_offset=new]; var start = Int(desc.field_desc_start); var cell = entity_buffer(scratch)
    _zero_raw_bytes(dst, Int(desc.size_bytes))
    for i in range(start, start + Int(desc.field_desc_count)):
        var field = world.field_descs()[unsafe_offset=i]; var place = dst + UInt64(field.byte_offset)
        var at = ecs_find_field(world, old, field.name_hash); var value = UInt64(Int(world.field_defaults().unsafe_offset(i)))
        if at >= 0 and ecs_field_fits(world.field_descs()[unsafe_offset=at], field):
            var source = world.field_descs()[unsafe_offset=at]; value = src + UInt64(source.byte_offset)
            if source.dtype_code != field.dtype_code:
                cell[] = 0; _copy_raw_bytes(scratch, value, Int(source.byte_size)); value = scratch
                var unused = Int64(64 - Int(source.byte_size) * 8 if (source.dtype_code & 1) != 0 else 0)  # Signed ones are odd
                var whole = (Int64(cell[]) << unused) >> unused if source.dtype_code != DTYPE_BOOL else Int64(Int(cell[] != 0))
                if source.dtype_code == DTYPE_F32: cell[] = bitcast[DType.uint64, 1](Float64(bitcast[DType.float32, 1](UInt32(cell[]))))
                elif field.dtype_code == DTYPE_F32: cell[] = UInt64(bitcast[DType.uint32, 1](Float32(whole)))
                else: cell[] = bitcast[DType.uint64, 1](Float64(whole)) if field.dtype_code == DTYPE_F64 else UInt64(whole)
        elif field.dtype_code == DTYPE_OPAQUE_POD: continue
        _copy_raw_bytes(place, value, Int(field.byte_size))


def ecs_migrate_components(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Moves the values of each retired component to the type that took its place, and notes how many for the log. Returns
    False without memory, when what did not move is as it was. No row can move during a query loop: call it again after it."""
    for old in range(8, Int(world.comp_count) if world.readers == 0 else 8):
        var was = world.comp_descs()[unsafe_offset=old]; var new = Int(was.hook_ctx & 0xFF)
        var rows = ecs_component_rows(world, old) if (was.flags & COMP_FLAG_RETIRED) != 0 else 0
        if rows == 0: continue
        var now = world.comp_descs()[unsafe_offset=new]; var older = 0; var ok = True
        var dst_at = align_up_64(Int(was.size_bytes)); var scratch_at = dst_at + align_up_64(Int(now.size_bytes))
        var bytes = _round_page_4k(UInt64(scratch_at + 64)); var src = _alloc_raw(alloc_fn, bytes); var dst = src + UInt64(dst_at)
        if src == 0: return False
        for i in range(1, Int(world.next_entity_index)):  # By index, because rows move
            var e = make_entity_id(UInt32(i), world.generation_of(i)); var rec = world.entities()[unsafe_offset=i]
            if not rec.is_alive(): continue
            var mask = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)].mask256()
            if not mask.has(old) and ecs_get_sparse_component(world, e, old) == 0: continue
            # Add before removing: without memory, the object still has the old value.
            if mask.has(new) or ecs_get_sparse_component(world, e, new) != 0: older += 1
            elif now.storage_kind == STORAGE_TAG_ZERO: ok = ecs_transition_comp_id(world, alloc_fn, free_fn, e, new, 0)
            else:
                _read_struct(world, e, old, src); _convert(world, old, new, src, dst, src + UInt64(scratch_at))
                if now.storage_kind == STORAGE_SPARSE_SET: ok = ecs_set_sparse_component(world, alloc_fn, free_fn, e, new, dst)
                else: ok = ecs_set_dynamic_blob(world, alloc_fn, free_fn, e, new, dst, Int(now.size_bytes))
            if ok and was.storage_kind == STORAGE_SPARSE_SET: ok = ecs_remove_sparse_component(world, e, old)
            elif ok: ok = ecs_transition_comp_id(world, alloc_fn, free_fn, e, old, 1)
            if not ok: break
        free_pages(free_fn, src, bytes)
        if not ok: return False
        if (was.flags & COMP_FLAG_REPORTED) == 0: world.comp_descs()[unsafe_offset=old].hook_ctx = UInt64(new) | UInt64(older) << 16 | UInt64(rows) << 40
    return True
