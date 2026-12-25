from std.benchmark import keep
from std.memory import OpaquePointer
from std.sys import size_of
from vfs.archive import (
    VfsAllocFn, VfsFreeFn, VfsReadFn, VfsWriteFn,
    VFS_OK, VFS_ERR_NULL, VFS_ERR_MAGIC, VFS_ERR_VERSION, VFS_ERR_TRUNCATED,
    VFS_ERR_OVERFLOW, VFS_ERR_CAPACITY, VFS_ERR_CORRUPT, VFS_ERR_NOT_FOUND,
    VFS_ERR_ALLOC, VFS_ERR_IO, VFS_ERR_DUPLICATE,
    VfsStatus, vfs_status_from_i32,
    vfs_copy_bytes, vfs_round_page_4k, vfs_rd_u16_le, vfs_rd_u32_le, vfs_rd_u64_le,
    vfs_wr_u16_le, vfs_wr_u32_le, vfs_wr_u64_le, vfs_fnv1a_64_bytes, vfs_fnv1a_64_span,
    vfs_rd_u32_span, vfs_rd_u64_span, vfs_wr_u32_span, vfs_wr_u64_span,
)

# .mscene binary scene envelope ("MSCENE01" little-endian).
# Speaks ONLY pointers + byte counts (opaque ECS binary snapshot payload).
comptime MSCENE_MAGIC: UInt64 = 0x3130454E4543534D
comptime MSCENE_VERSION: UInt32 = 1
comptime MSCENE_HEADER_BYTES: UInt64 = 96
comptime MSCENE_SCHEMA_ENTRY_BYTES: UInt64 = 48
comptime MSCENE_MAX_SCHEMAS: UInt32 = 256
comptime MSCENE_FLAG_NONE: UInt32 = 0
# Set only by the writer, when an override section sits between the schemas and the payload.
comptime MSCENE_FLAG_PREFAB_OVERRIDES: UInt32 = 1
comptime MSCENE_SIRIUS_GUIDING: UInt32 = 1
comptime MSCENE_SIRIUS_SHOW_LOBES: UInt32 = 2
comptime MSCENE_ENV_SKY_ENABLED: UInt32 = 1

# Override section ("MSCNOVR1" little-endian): 16-byte header, 48-byte records, then
# prefab path + target path + payload per record in table order, zero-padded to 16 bytes.
# Record: op, field_offset (u32); prefab, target, schema hashes (u64); data offset, prefab path,
# target path, payload sizes (u32).
comptime MSCENE_OVERRIDE_MAGIC: UInt64 = 0x3152564F4E43534D
comptime MSCENE_OVERRIDE_HEADER_BYTES: UInt64 = 16
comptime MSCENE_OVERRIDE_RECORD_BYTES: UInt64 = 48
comptime MSCENE_MAX_OVERRIDES: UInt32 = 65536


@always_inline
def _f32_to_u32(v: Float32) -> UInt32:
    var tmp = v
    return Pointer(to=tmp).unsafe_bitcast[UInt32]()[]


@always_inline
def _u32_to_f32(bits: UInt32) -> Float32:
    var tmp = bits
    return Pointer(to=tmp).unsafe_bitcast[Float32]()[]


@always_inline
def _is_finite_f32(v: Float32) -> Bool:
    return (_f32_to_u32(v) & 0x7F800000) != 0x7F800000


@fieldwise_init
struct MsceneCamera(TrivialRegisterPassable):
    var eye_x: Float32
    var eye_y: Float32
    var eye_z: Float32
    var target_x: Float32
    var target_y: Float32
    var target_z: Float32
    var yaw: Float32
    var pitch: Float32
    var dist: Float32
    var fov_deg: Float32

    @staticmethod
    @always_inline
    def default() -> Self:
        return Self(0.0, 2.4, 5.2, 0.0, 0.72, 0.0, 0.0, -0.32, 5.5, 60.0)


@fieldwise_init
struct MsceneHeader(TrivialRegisterPassable):
    var magic: UInt64
    var version: UInt32
    var flags: UInt32
    var camera: MsceneCamera
    var sirius_flags: UInt32
    var env_flags: UInt32
    var schema_count: UInt32
    var reserved0: UInt32
    var payload_offset: UInt64
    var payload_size: UInt64
    var checksum_fnv64: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, MsceneCamera.default(), 0, 0, 0, 0, 0, 0, 0)


@fieldwise_init
struct MsceneSchemaEntry(TrivialRegisterPassable):
    """48-byte schema descriptor: (comp_id, size, flags, schema_hash, name[32])."""
    var comp_id: UInt16
    var size: UInt16
    var flags: UInt32
    var schema_hash: UInt64
    var name0: UInt64
    var name1: UInt64
    var name2: UInt64
    var name3: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0)

    @staticmethod
    def from_name(comp_id: UInt16, size: UInt16, flags: UInt32, schema_hash: UInt64, name: String) -> Self:
        var n0: UInt64 = 0
        var n1: UInt64 = 0
        var n2: UInt64 = 0
        var n3: UInt64 = 0
        var span = name.as_bytes()
        for i in range(min(len(span), 32)):
            var b = UInt64(span[i])
            if i < 8:
                n0 |= b << UInt64(i * 8)
            elif i < 16:
                n1 |= b << UInt64((i - 8) * 8)
            elif i < 24:
                n2 |= b << UInt64((i - 16) * 8)
            else:
                n3 |= b << UInt64((i - 24) * 8)
        return Self(comp_id, size, flags, schema_hash, n0, n1, n2, n3)

    @always_inline
    def name_byte(self, idx: Int) -> UInt8:
        if idx < 0 or idx >= 32:
            return 0
        if idx < 8:
            return UInt8((self.name0 >> UInt64(idx * 8)) & 0xFF)
        if idx < 16:
            return UInt8((self.name1 >> UInt64((idx - 8) * 8)) & 0xFF)
        if idx < 24:
            return UInt8((self.name2 >> UInt64((idx - 16) * 8)) & 0xFF)
        return UInt8((self.name3 >> UInt64((idx - 24) * 8)) & 0xFF)

    def name_equals(self, expected: String) -> Bool:
        var span = expected.as_bytes()
        var n = len(span)
        if n > 32:
            return False
        for i in range(n):
            if self.name_byte(i) != span[i]:
                return False
        return n == 32 or self.name_byte(n) == 0


@fieldwise_init
struct MsceneView(TrivialRegisterPassable):
    var header: MsceneHeader
    var base_ptr: UInt64
    var schemas_ptr: UInt64
    var payload_ptr: UInt64
    var payload_size: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(MsceneHeader.empty(), 0, 0, 0, 0)

    def payload_span[o: ImmOrigin](self, buf: Span[UInt8, o]) -> Span[UInt8, o]:
        """Bounds-checked, origin-tracked payload slice tied to `buf`'s lifetime."""
        if self.header.payload_offset > UInt64(len(buf)) or self.payload_size > UInt64(len(buf)) - self.header.payload_offset:
            return buf[0:0]
        var start = Int(self.header.payload_offset)
        return buf[start : start + Int(self.payload_size)]

    def schema_at(self, index: UInt32) -> Optional[MsceneSchemaEntry]:
        var entry = MsceneSchemaEntry.empty()
        if mscene_read_schema(self, index, entry) != VFS_OK:
            return None
        return entry


enum MsceneOverrideOp(TrivialRegisterPassable, Equatable):
    """Component edit applied to an entity inside a prefab instance."""

    case add
    case modify
    case remove

    def to_u32(self) -> UInt32:
        match self:
            case MsceneOverrideOp.add: return 1
            case MsceneOverrideOp.modify: return 2
            case MsceneOverrideOp.remove: return 3

    @staticmethod
    def from_u32(code: UInt32) -> Optional[Self]:
        match code:
            case 1: return MsceneOverrideOp.add
            case 2: return MsceneOverrideOp.modify
            case 3: return MsceneOverrideOp.remove
            case _: return None


@fieldwise_init
struct MscenePrefabOverride[o: ImmOrigin](TrivialRegisterPassable):
    """One override. `prefab_path` names the prefab that owns the edited instance and
    `target_path` is the entity path from the scene root through every nested instance."""
    var op: MsceneOverrideOp
    var field_offset: UInt32
    var prefab_hash: UInt64
    var target_hash: UInt64
    var schema_hash: UInt64
    var prefab_path: Span[UInt8, Self.o]
    var target_path: Span[UInt8, Self.o]
    var payload: Span[UInt8, Self.o]

    @staticmethod
    def from_paths(
        op: MsceneOverrideOp, prefab_path: Span[UInt8, Self.o], target_path: Span[UInt8, Self.o],
        schema_hash: UInt64, payload: Span[UInt8, Self.o], field_offset: UInt32 = 0,
    ) -> Self:
        return Self(
            op, field_offset, vfs_fnv1a_64_span(prefab_path), vfs_fnv1a_64_span(target_path),
            schema_hash, prefab_path, target_path, payload,
        )


@fieldwise_init
struct MsceneOverrideTable[o: ImmOrigin](TrivialRegisterPassable):
    """Override section validated by `mscene_open_overrides_span`. Records apply in table order."""
    var section: Span[UInt8, Self.o]
    var count: UInt32

    def at(self, index: UInt32) -> Optional[MscenePrefabOverride[Self.o]]:
        if index >= self.count:
            return None
        var rec = Int(MSCENE_OVERRIDE_HEADER_BYTES + UInt64(index) * MSCENE_OVERRIDE_RECORD_BYTES)
        var prefab_at = Int(MSCENE_OVERRIDE_HEADER_BYTES + UInt64(self.count) * MSCENE_OVERRIDE_RECORD_BYTES)
        prefab_at += Int(vfs_rd_u32_span(self.section, rec + 32).value())
        var target_at = prefab_at + Int(vfs_rd_u32_span(self.section, rec + 36).value())
        var payload_at = target_at + Int(vfs_rd_u32_span(self.section, rec + 40).value())
        var end = payload_at + Int(vfs_rd_u32_span(self.section, rec + 44).value())
        return MscenePrefabOverride[Self.o](
            MsceneOverrideOp.from_u32(vfs_rd_u32_span(self.section, rec).value()).value(),
            vfs_rd_u32_span(self.section, rec + 4).value(), vfs_rd_u64_span(self.section, rec + 8).value(),
            vfs_rd_u64_span(self.section, rec + 16).value(), vfs_rd_u64_span(self.section, rec + 24).value(),
            self.section[prefab_at:target_at], self.section[target_at:payload_at], self.section[payload_at:end],
        )

    def find(self, target_hash: UInt64, schema_hash: UInt64, start: UInt32 = 0) -> Optional[UInt32]:
        """First matching record at or after `start`; resume from `index + 1` to replay the rest."""
        for i in range(Int(start), Int(self.count)):
            var rec = Int(MSCENE_OVERRIDE_HEADER_BYTES) + i * Int(MSCENE_OVERRIDE_RECORD_BYTES)
            if (
                vfs_rd_u64_span(self.section, rec + 16).value() == target_hash
                and vfs_rd_u64_span(self.section, rec + 24).value() == schema_hash
            ):
                return UInt32(i)
        return None


@always_inline
def mscene_required_size(schema_count: UInt32, payload_size: UInt64, override_bytes: UInt64 = 0) -> UInt64:
    return MSCENE_HEADER_BYTES + UInt64(schema_count) * MSCENE_SCHEMA_ENTRY_BYTES + override_bytes + payload_size


@always_inline
def _override_section_bytes(count: UInt64, data_bytes: UInt64) -> UInt64:
    # A multiple of 16 keeps the ECS payload at its alignment in files without overrides.
    return (MSCENE_OVERRIDE_HEADER_BYTES + count * MSCENE_OVERRIDE_RECORD_BYTES + data_bytes + 15) & ~UInt64(15)


def mscene_overrides_required_size[o: ImmOrigin, ro: ImmOrigin](
    records: Span[MscenePrefabOverride[o], ro],
) -> UInt64:
    if len(records) == 0:
        return 0
    var data_bytes: UInt64 = 0
    for i in range(len(records)):
        data_bytes += UInt64(len(records[i].prefab_path) + len(records[i].target_path) + len(records[i].payload))
    return _override_section_bytes(UInt64(len(records)), data_bytes)


def mscene_open_overrides_span[o: ImmOrigin](
    section: Span[UInt8, o], mut out_table: MsceneOverrideTable[o],
) -> VfsStatus:
    """Validates every record once, so `MsceneOverrideTable` reads need no further checks."""
    out_table = MsceneOverrideTable[o](section[0:0], 0)
    var avail = UInt64(len(section))
    if avail < MSCENE_OVERRIDE_HEADER_BYTES:
        return VfsStatus.truncated
    if vfs_rd_u64_span(section, 0).value() != MSCENE_OVERRIDE_MAGIC:
        return VfsStatus.bad_magic
    var count = vfs_rd_u32_span(section, 8).value()
    if count > MSCENE_MAX_OVERRIDES:
        return VfsStatus.overflow
    var data_bytes = UInt64(vfs_rd_u32_span(section, 12).value())
    var need = _override_section_bytes(UInt64(count), data_bytes)
    if avail < need:
        return VfsStatus.truncated
    if avail > need:
        return VfsStatus.corrupt
    var data_at = MSCENE_OVERRIDE_HEADER_BYTES + UInt64(count) * MSCENE_OVERRIDE_RECORD_BYTES
    var cursor: UInt64 = 0
    for i in range(Int(count)):
        var rec = Int(MSCENE_OVERRIDE_HEADER_BYTES) + i * Int(MSCENE_OVERRIDE_RECORD_BYTES)
        var op = MsceneOverrideOp.from_u32(vfs_rd_u32_span(section, rec).value())
        var field_offset = UInt64(vfs_rd_u32_span(section, rec + 4).value())
        var prefab_size = UInt64(vfs_rd_u32_span(section, rec + 36).value())
        var target_size = UInt64(vfs_rd_u32_span(section, rec + 40).value())
        var payload_size = UInt64(vfs_rd_u32_span(section, rec + 44).value())
        if not op or prefab_size == 0 or target_size == 0 or UInt64(vfs_rd_u32_span(section, rec + 32).value()) != cursor:
            return VfsStatus.corrupt
        if op.value() != MsceneOverrideOp.modify and field_offset != 0:
            return VfsStatus.corrupt
        if op.value() == MsceneOverrideOp.remove and payload_size != 0:
            return VfsStatus.corrupt
        # `MsceneSchemaEntry.size` is 16-bit, so no component extends past 65535 bytes.
        if field_offset + payload_size > 0xFFFF or prefab_size + target_size + payload_size > data_bytes - cursor:
            return VfsStatus.overflow
        var prefab_at = Int(data_at + cursor)
        var target_at = prefab_at + Int(prefab_size)
        if (
            vfs_fnv1a_64_span(section[prefab_at:target_at]) != vfs_rd_u64_span(section, rec + 8).value()
            or vfs_fnv1a_64_span(section[target_at : target_at + Int(target_size)]) != vfs_rd_u64_span(section, rec + 16).value()
        ):
            return VfsStatus.corrupt
        cursor += prefab_size + target_size + payload_size
    if cursor != data_bytes:
        return VfsStatus.corrupt
    for i in range(Int(data_at + data_bytes), len(section)):
        if section[i] != 0:
            return VfsStatus.corrupt
    out_table = MsceneOverrideTable[o](section, count)
    return VfsStatus.ok


def mscene_encode_overrides_span[o: ImmOrigin, ro: ImmOrigin, oo: MutOrigin](
    records: Span[MscenePrefabOverride[o], ro], out_buf: Span[UInt8, oo], mut out_written: UInt64,
) -> VfsStatus:
    """Encodes the section taken by `mscene_save*`. No records encode to zero bytes."""
    out_written = 0
    if len(records) == 0:
        return VfsStatus.ok
    var need = mscene_overrides_required_size(records)
    if len(records) > Int(MSCENE_MAX_OVERRIDES) or need > 0xFFFFFFFF:
        return VfsStatus.overflow
    if need > UInt64(len(out_buf)):
        return VfsStatus.capacity
    var data_at = Int(MSCENE_OVERRIDE_HEADER_BYTES) + len(records) * Int(MSCENE_OVERRIDE_RECORD_BYTES)
    var cursor = data_at
    for i in range(len(records)):
        var r = records[i]
        var rec = Int(MSCENE_OVERRIDE_HEADER_BYTES) + i * Int(MSCENE_OVERRIDE_RECORD_BYTES)
        _ = vfs_wr_u32_span(out_buf, rec, r.op.to_u32())
        _ = vfs_wr_u32_span(out_buf, rec + 4, r.field_offset)
        _ = vfs_wr_u64_span(out_buf, rec + 8, r.prefab_hash)
        _ = vfs_wr_u64_span(out_buf, rec + 16, r.target_hash)
        _ = vfs_wr_u64_span(out_buf, rec + 24, r.schema_hash)
        _ = vfs_wr_u32_span(out_buf, rec + 32, UInt32(cursor - data_at))
        _ = vfs_wr_u32_span(out_buf, rec + 36, UInt32(len(r.prefab_path)))
        _ = vfs_wr_u32_span(out_buf, rec + 40, UInt32(len(r.target_path)))
        _ = vfs_wr_u32_span(out_buf, rec + 44, UInt32(len(r.payload)))
        for j in range(len(r.prefab_path)):
            out_buf[cursor + j] = r.prefab_path[j]
        cursor += len(r.prefab_path)
        for j in range(len(r.target_path)):
            out_buf[cursor + j] = r.target_path[j]
        cursor += len(r.target_path)
        for j in range(len(r.payload)):
            out_buf[cursor + j] = r.payload[j]
        cursor += len(r.payload)
    _ = vfs_wr_u64_span(out_buf, 0, MSCENE_OVERRIDE_MAGIC)
    _ = vfs_wr_u32_span(out_buf, 8, UInt32(len(records)))
    _ = vfs_wr_u32_span(out_buf, 12, UInt32(cursor - data_at))
    for i in range(cursor, Int(need)):
        out_buf[i] = 0
    var section = out_buf[0 : Int(need)].as_imm()
    var table = MsceneOverrideTable(section, 0)
    var status = mscene_open_overrides_span(section, table)
    if status.is_ok():
        out_written = need
    return status


def mscene_save(
    camera: MsceneCamera, sirius_flags: UInt32, env_flags: UInt32,
    schemas_ptr: Optional[Pointer[MsceneSchemaEntry, ImmAnyOrigin]], schema_count: UInt32,
    payload_ptr: Optional[Pointer[UInt8, ImmAnyOrigin]], payload_size: UInt64,
    out_buf: Pointer[UInt8, MutUntrackedOrigin], out_cap: UInt64,
    mut out_written: UInt64, flags: UInt32 = MSCENE_FLAG_NONE,
    overrides: Span[UInt8, ImmAnyOrigin] = Span[UInt8, ImmAnyOrigin](),
) -> Int32:
    out_written = 0
    var out_addr = UInt64(Int(out_buf))
    if out_addr == 0:
        return VFS_ERR_NULL
    if schema_count > MSCENE_MAX_SCHEMAS:
        return VFS_ERR_OVERFLOW
    if (schema_count > 0 and not schemas_ptr) or (payload_size > 0 and not payload_ptr):
        return VFS_ERR_NULL
    var file_flags = flags & ~MSCENE_FLAG_PREFAB_OVERRIDES
    if len(overrides) > 0:
        var table = MsceneOverrideTable(overrides, 0)
        var status = mscene_open_overrides_span(overrides, table)
        if not status.is_ok():
            return status.to_i32()
        file_flags |= MSCENE_FLAG_PREFAB_OVERRIDES
    var schema_bytes = UInt64(schema_count) * MSCENE_SCHEMA_ENTRY_BYTES
    var overrides_offset = MSCENE_HEADER_BYTES + schema_bytes
    var payload_offset = overrides_offset + UInt64(len(overrides))
    if payload_size > out_cap or payload_offset > out_cap - payload_size:
        return VFS_ERR_CAPACITY
    if schema_count > 0:
        var sp = schemas_ptr.value()
        for i in range(Int(schema_count)):
            var s = sp[unsafe_offset=i]
            var off = Int(MSCENE_HEADER_BYTES) + i * Int(MSCENE_SCHEMA_ENTRY_BYTES)
            vfs_wr_u16_le(out_buf, off, s.comp_id)
            vfs_wr_u16_le(out_buf, off + 2, s.size)
            vfs_wr_u32_le(out_buf, off + 4, s.flags)
            vfs_wr_u64_le(out_buf, off + 8, s.schema_hash)
            vfs_wr_u64_le(out_buf, off + 16, s.name0)
            vfs_wr_u64_le(out_buf, off + 24, s.name1)
            vfs_wr_u64_le(out_buf, off + 32, s.name2)
            vfs_wr_u64_le(out_buf, off + 40, s.name3)
    for i in range(len(overrides)):
        out_buf[unsafe_offset=Int(overrides_offset) + i] = overrides[i]
    if payload_size > 0:
        vfs_copy_bytes(out_addr + payload_offset, UInt64(Int(payload_ptr.value())), payload_size)
    var csum = vfs_fnv1a_64_bytes(out_buf.unsafe_offset(Int(MSCENE_HEADER_BYTES)), Int(payload_offset - MSCENE_HEADER_BYTES + payload_size))
    vfs_wr_u64_le(out_buf, 0, MSCENE_MAGIC)
    vfs_wr_u32_le(out_buf, 8, MSCENE_VERSION)
    vfs_wr_u32_le(out_buf, 12, file_flags)
    vfs_wr_u32_le(out_buf, 16, _f32_to_u32(camera.eye_x))
    vfs_wr_u32_le(out_buf, 20, _f32_to_u32(camera.eye_y))
    vfs_wr_u32_le(out_buf, 24, _f32_to_u32(camera.eye_z))
    vfs_wr_u32_le(out_buf, 28, _f32_to_u32(camera.target_x))
    vfs_wr_u32_le(out_buf, 32, _f32_to_u32(camera.target_y))
    vfs_wr_u32_le(out_buf, 36, _f32_to_u32(camera.target_z))
    vfs_wr_u32_le(out_buf, 40, _f32_to_u32(camera.yaw))
    vfs_wr_u32_le(out_buf, 44, _f32_to_u32(camera.pitch))
    vfs_wr_u32_le(out_buf, 48, _f32_to_u32(camera.dist))
    vfs_wr_u32_le(out_buf, 52, _f32_to_u32(camera.fov_deg))
    vfs_wr_u32_le(out_buf, 56, sirius_flags)
    vfs_wr_u32_le(out_buf, 60, env_flags)
    vfs_wr_u32_le(out_buf, 64, schema_count)
    vfs_wr_u32_le(out_buf, 68, 0)
    vfs_wr_u64_le(out_buf, 72, payload_offset)
    vfs_wr_u64_le(out_buf, 80, payload_size)
    vfs_wr_u64_le(out_buf, 88, csum)
    out_written = payload_offset + payload_size
    return VFS_OK


def mscene_load(buf_ptr: Pointer[UInt8, ImmAnyOrigin], buf_len: UInt64, mut out_view: MsceneView) -> Int32:
    out_view = MsceneView.empty()
    var base_addr = UInt64(Int(buf_ptr))
    if base_addr == 0:
        return VFS_ERR_NULL
    if buf_len < MSCENE_HEADER_BYTES:
        return VFS_ERR_TRUNCATED
    if vfs_rd_u64_le(buf_ptr, 0) != MSCENE_MAGIC:
        return VFS_ERR_MAGIC
    if vfs_rd_u32_le(buf_ptr, 8) != MSCENE_VERSION:
        return VFS_ERR_VERSION
    var flags = vfs_rd_u32_le(buf_ptr, 12)
    var cam = MsceneCamera(
        _u32_to_f32(vfs_rd_u32_le(buf_ptr, 16)), _u32_to_f32(vfs_rd_u32_le(buf_ptr, 20)),
        _u32_to_f32(vfs_rd_u32_le(buf_ptr, 24)), _u32_to_f32(vfs_rd_u32_le(buf_ptr, 28)),
        _u32_to_f32(vfs_rd_u32_le(buf_ptr, 32)), _u32_to_f32(vfs_rd_u32_le(buf_ptr, 36)),
        _u32_to_f32(vfs_rd_u32_le(buf_ptr, 40)), _u32_to_f32(vfs_rd_u32_le(buf_ptr, 44)),
        _u32_to_f32(vfs_rd_u32_le(buf_ptr, 48)), _u32_to_f32(vfs_rd_u32_le(buf_ptr, 52)),
    )
    if not (
        _is_finite_f32(cam.eye_x) and _is_finite_f32(cam.eye_y) and _is_finite_f32(cam.eye_z)
        and _is_finite_f32(cam.target_x) and _is_finite_f32(cam.target_y) and _is_finite_f32(cam.target_z)
        and _is_finite_f32(cam.yaw) and _is_finite_f32(cam.pitch) and _is_finite_f32(cam.dist) and _is_finite_f32(cam.fov_deg)
    ):
        return VFS_ERR_CORRUPT
    var sirius_flags = vfs_rd_u32_le(buf_ptr, 56)
    var env_flags = vfs_rd_u32_le(buf_ptr, 60)
    var schema_count = vfs_rd_u32_le(buf_ptr, 64)
    var reserved0 = vfs_rd_u32_le(buf_ptr, 68)
    var payload_offset = vfs_rd_u64_le(buf_ptr, 72)
    var payload_size = vfs_rd_u64_le(buf_ptr, 80)
    var csum = vfs_rd_u64_le(buf_ptr, 88)
    if schema_count > MSCENE_MAX_SCHEMAS:
        return VFS_ERR_OVERFLOW
    var expected_off = MSCENE_HEADER_BYTES + UInt64(schema_count) * MSCENE_SCHEMA_ENTRY_BYTES
    if payload_offset < expected_off or payload_offset > buf_len:
        return VFS_ERR_CORRUPT
    if payload_size > buf_len - payload_offset:
        return VFS_ERR_TRUNCATED
    var body_len = (payload_offset - MSCENE_HEADER_BYTES) + payload_size
    if vfs_fnv1a_64_bytes(buf_ptr.unsafe_offset(Int(MSCENE_HEADER_BYTES)), Int(body_len)) != csum:
        return VFS_ERR_CORRUPT
    var hdr = MsceneHeader(MSCENE_MAGIC, MSCENE_VERSION, flags, cam, sirius_flags, env_flags, schema_count, reserved0, payload_offset, payload_size, csum)
    var s_ptr = base_addr + MSCENE_HEADER_BYTES if schema_count > 0 else 0
    var p_ptr = base_addr + payload_offset if payload_size > 0 else 0
    out_view = MsceneView(hdr, base_addr, s_ptr, p_ptr, payload_size)
    return VFS_OK


def mscene_read_schema(view: MsceneView, index: UInt32, mut out_entry: MsceneSchemaEntry) -> Int32:
    out_entry = MsceneSchemaEntry.empty()
    if view.schemas_ptr == 0 or index >= view.header.schema_count:
        return VFS_ERR_NOT_FOUND
    var base = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(view.schemas_ptr))
    var off = Int(index) * Int(MSCENE_SCHEMA_ENTRY_BYTES)
    out_entry = MsceneSchemaEntry(
        vfs_rd_u16_le(base, off), vfs_rd_u16_le(base, off + 2), vfs_rd_u32_le(base, off + 4),
        vfs_rd_u64_le(base, off + 8), vfs_rd_u64_le(base, off + 16), vfs_rd_u64_le(base, off + 24),
        vfs_rd_u64_le(base, off + 32), vfs_rd_u64_le(base, off + 40),
    )
    return VFS_OK


def mscene_save_io(
    write_fn: VfsWriteFn, alloc_fn: VfsAllocFn, free_fn: VfsFreeFn,
    path_cstr: Pointer[UInt8, ImmAnyOrigin], camera: MsceneCamera,
    sirius_flags: UInt32, env_flags: UInt32,
    schemas_ptr: Optional[Pointer[MsceneSchemaEntry, ImmAnyOrigin]], schema_count: UInt32,
    payload_ptr: Optional[Pointer[UInt8, ImmAnyOrigin]], payload_size: UInt64,
    create_only: Bool = False,
    overrides: Span[UInt8, ImmAnyOrigin] = Span[UInt8, ImmAnyOrigin](),
) -> Int32:
    if UInt64(Int(path_cstr)) == 0:
        return VFS_ERR_NULL
    if create_only:
        # Legacy hosts ignore write flags. Probe with an empty path before sending a real filename.
        var empty = UInt8(0)
        var probe = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=empty)))
        var probe_rc = write_fn(probe, OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(probe)), 0, 1)
        keep(empty)
        guard probe_rc == 1 else:
            return VFS_ERR_IO
    if schema_count > MSCENE_MAX_SCHEMAS:
        return VFS_ERR_OVERFLOW
    var payload_offset = mscene_required_size(schema_count, 0, UInt64(len(overrides)))
    if payload_size > (UInt64(0xFFFFFFFFFFFFFFFF) - UInt64(4095) - payload_offset):
        return VFS_ERR_OVERFLOW
    var alloc_bytes = vfs_round_page_4k(payload_offset + payload_size)
    var mem = alloc_fn(alloc_bytes, 64)
    if not mem:
        return VFS_ERR_ALLOC
    var out_u8 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(mem.value()))
    var written: UInt64 = 0
    var rc = mscene_save(camera, sirius_flags, env_flags, schemas_ptr, schema_count, payload_ptr, payload_size, out_u8, alloc_bytes, written, overrides=overrides)
    if rc != VFS_OK:
        free_fn(mem.value(), alloc_bytes)
        return rc
    # Flag 1 publishes only if the destination does not exist.
    var io_rc = write_fn(path_cstr, OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(mem.value())), written, UInt32(create_only))
    free_fn(mem.value(), alloc_bytes)
    if create_only and io_rc == VFS_ERR_DUPLICATE:
        return VFS_ERR_DUPLICATE
    return VFS_OK if io_rc == 0 else VFS_ERR_IO


def mscene_load_io(
    read_fn: VfsReadFn, alloc_fn: VfsAllocFn, free_fn: VfsFreeFn,
    path_cstr: Pointer[UInt8, ImmAnyOrigin], max_bytes: UInt64,
    mut out_view: MsceneView, mut out_alloc_ptr: UInt64, mut out_alloc_bytes: UInt64,
) -> Int32:
    out_view = MsceneView.empty()
    out_alloc_ptr = 0
    out_alloc_bytes = 0
    if UInt64(Int(path_cstr)) == 0 or max_bytes < MSCENE_HEADER_BYTES:
        return VFS_ERR_NULL
    var alloc_bytes = vfs_round_page_4k(max_bytes)
    var mem = alloc_fn(alloc_bytes, 64)
    if not mem:
        return VFS_ERR_ALLOC
    var read_size: UInt64 = 0
    var size_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=read_size)))
    var read_rc = read_fn(path_cstr, mem.value(), max_bytes, size_ptr)
    keep(read_size)
    if read_rc != 0:
        free_fn(mem.value(), alloc_bytes)
        return VFS_ERR_IO
    if read_size > max_bytes:
        free_fn(mem.value(), alloc_bytes)
        return VFS_ERR_OVERFLOW
    var im_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mem.value()))
    var rc = mscene_load(im_ptr, read_size, out_view)
    if rc != VFS_OK:
        free_fn(mem.value(), alloc_bytes)
        return rc
    out_alloc_ptr = UInt64(Int(mem.value()))
    out_alloc_bytes = alloc_bytes
    return VFS_OK


def mscene_save_span[so: ImmOrigin, po: ImmOrigin, oo: MutOrigin](
    camera: MsceneCamera, sirius_flags: UInt32, env_flags: UInt32,
    schemas: Span[MsceneSchemaEntry, so], payload: Span[UInt8, po],
    out_buf: Span[UInt8, oo], mut out_written: UInt64,
    flags: UInt32 = MSCENE_FLAG_NONE,
    overrides: Span[UInt8, ImmAnyOrigin] = Span[UInt8, ImmAnyOrigin](),
) -> VfsStatus:
    var sp: Optional[Pointer[MsceneSchemaEntry, ImmAnyOrigin]] = None
    if len(schemas) > 0:
        sp = Pointer[MsceneSchemaEntry, ImmAnyOrigin](unsafe_from_address=Int(schemas.unsafe_ptr()))
    var pp: Optional[Pointer[UInt8, ImmAnyOrigin]] = None
    if len(payload) > 0:
        pp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(payload.unsafe_ptr()))
    var out_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out_buf.unsafe_ptr()))
    return vfs_status_from_i32(mscene_save(
        camera, sirius_flags, env_flags, sp, UInt32(len(schemas)),
        pp, UInt64(len(payload)), out_p, UInt64(len(out_buf)), out_written, flags, overrides,
    ))


def mscene_load_span[o: ImmOrigin](buf: Span[UInt8, o], mut out_view: MsceneView) -> VfsStatus:
    if len(buf) == 0:
        out_view = MsceneView.empty()
        return VfsStatus.truncated
    var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    return vfs_status_from_i32(mscene_load(p, UInt64(len(buf)), out_view))


def mscene_load_overrides_span[o: ImmOrigin](
    buf: Span[UInt8, o], view: MsceneView, mut out_table: MsceneOverrideTable[o],
) -> VfsStatus:
    """Opens the override section of the scene loaded from `buf`; a scene without one gives an empty table."""
    out_table = MsceneOverrideTable[o](buf[0:0], 0)
    if (view.header.flags & MSCENE_FLAG_PREFAB_OVERRIDES) == 0:
        return VfsStatus.ok
    if view.header.payload_offset > UInt64(len(buf)):
        return VfsStatus.truncated
    if view.header.schema_count > MSCENE_MAX_SCHEMAS:
        return VfsStatus.corrupt
    var start = mscene_required_size(view.header.schema_count, 0)
    if start > view.header.payload_offset:
        return VfsStatus.corrupt
    return mscene_open_overrides_span(buf[Int(start) : Int(view.header.payload_offset)], out_table)


def verify_mscene_layouts():
    comptime assert size_of[MsceneCamera]() == 40, "MsceneCamera must be 40 bytes"
    comptime assert size_of[MsceneHeader]() == 96, "MsceneHeader must be 96 bytes"
    comptime assert size_of[MsceneSchemaEntry]() == 48, "MsceneSchemaEntry must be 48 bytes"
