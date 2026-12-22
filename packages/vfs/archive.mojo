from std.memory import OpaquePointer
from std.sys import size_of

# Standalone VFS callbacks & error codes (zero engine dependencies).
comptime VfsAllocFn = def(UInt64, UInt32) thin abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]
comptime VfsFreeFn = def(OpaquePointer[MutUntrackedOrigin], UInt64) thin abi("C") -> None
comptime VfsReadFn = def(Pointer[UInt8, ImmAnyOrigin], OpaquePointer[MutUntrackedOrigin], UInt64, Pointer[UInt64, MutUntrackedOrigin]) thin abi("C") -> Int32
comptime VfsWriteFn = def(Pointer[UInt8, ImmAnyOrigin], OpaquePointer[ImmAnyOrigin], UInt64, UInt32) thin abi("C") -> Int32

comptime VFS_OK: Int32 = 0
comptime VFS_ERR_NULL: Int32 = -1
comptime VFS_ERR_MAGIC: Int32 = -2
comptime VFS_ERR_VERSION: Int32 = -3
comptime VFS_ERR_TRUNCATED: Int32 = -4
comptime VFS_ERR_OVERFLOW: Int32 = -5
comptime VFS_ERR_CAPACITY: Int32 = -6
comptime VFS_ERR_NOT_FOUND: Int32 = -7
comptime VFS_ERR_CORRUPT: Int32 = -8
comptime VFS_ERR_DUPLICATE: Int32 = -9
comptime VFS_ERR_ALLOC: Int32 = -10
comptime VFS_ERR_IO: Int32 = -11
comptime VFS_ERR_STALE: Int32 = -12


enum VfsStatus(TrivialRegisterPassable, Equatable):
    """Typed Mojo 1.3 VFS error/status enum mirroring the C-ABI Int32 codes."""

    case ok
    case null_ptr
    case bad_magic
    case bad_version
    case truncated
    case overflow
    case capacity
    case not_found
    case corrupt
    case duplicate
    case alloc_failed
    case io_error
    case stale_handle

    @always_inline
    def is_ok(self) -> Bool:
        return self == VfsStatus.ok

    @always_inline
    def to_i32(self) -> Int32:
        return vfs_status_to_i32(self)

    @staticmethod
    @always_inline
    def from_i32(rc: Int32) -> Self:
        return vfs_status_from_i32(rc)


enum MpakEntryMode(TrivialRegisterPassable, Equatable):
    """Typed `.mpak` payload storage mode mirroring `MPAK_ENTRY_FLAG_*`."""

    case raw
    case compressed

    @always_inline
    def to_u32(self) -> UInt32:
        match self:
            case MpakEntryMode.raw: return MPAK_ENTRY_FLAG_RAW
            case MpakEntryMode.compressed: return MPAK_ENTRY_FLAG_COMPRESSED

    @staticmethod
    @always_inline
    def from_u32(flags: UInt32) -> Self:
        if (flags & MPAK_ENTRY_FLAG_COMPRESSED) != 0:
            return MpakEntryMode.compressed
        return MpakEntryMode.raw


def vfs_status_from_i32(rc: Int32) -> VfsStatus:
    match rc:
        case 0: return VfsStatus.ok
        case -1: return VfsStatus.null_ptr
        case -2: return VfsStatus.bad_magic
        case -3: return VfsStatus.bad_version
        case -4: return VfsStatus.truncated
        case -5: return VfsStatus.overflow
        case -6: return VfsStatus.capacity
        case -7: return VfsStatus.not_found
        case -8: return VfsStatus.corrupt
        case -9: return VfsStatus.duplicate
        case -10: return VfsStatus.alloc_failed
        case -11: return VfsStatus.io_error
        case _: return VfsStatus.stale_handle


def vfs_status_to_i32(status: VfsStatus) -> Int32:
    match status:
        case VfsStatus.ok: return VFS_OK
        case VfsStatus.null_ptr: return VFS_ERR_NULL
        case VfsStatus.bad_magic: return VFS_ERR_MAGIC
        case VfsStatus.bad_version: return VFS_ERR_VERSION
        case VfsStatus.truncated: return VFS_ERR_TRUNCATED
        case VfsStatus.overflow: return VFS_ERR_OVERFLOW
        case VfsStatus.capacity: return VFS_ERR_CAPACITY
        case VfsStatus.not_found: return VFS_ERR_NOT_FOUND
        case VfsStatus.corrupt: return VFS_ERR_CORRUPT
        case VfsStatus.duplicate: return VFS_ERR_DUPLICATE
        case VfsStatus.alloc_failed: return VFS_ERR_ALLOC
        case VfsStatus.io_error: return VFS_ERR_IO
        case VfsStatus.stale_handle: return VFS_ERR_STALE

# .mpak binary archive constants ("MPAK0001" little-endian)
comptime MPAK_MAGIC: UInt64 = 0x313030304B41504D
comptime MPAK_VERSION: UInt32 = 1
comptime MPAK_HEADER_BYTES: UInt64 = 64
comptime MPAK_TOC_ENTRY_BYTES: UInt64 = 32
comptime MPAK_MAX_ENTRIES: UInt32 = 1048576
comptime MPAK_FLAG_NONE: UInt32 = 0
comptime MPAK_ENTRY_FLAG_RAW: UInt32 = 0
comptime MPAK_ENTRY_FLAG_COMPRESSED: UInt32 = 1


@always_inline
def vfs_align_up_8(v: UInt64) -> UInt64: return (v + 7) & ~UInt64(7)
@always_inline
def vfs_round_page_4k(v: UInt64) -> UInt64: return (v + 4095) & ~UInt64(4095)
@always_inline
def vfs_copy_bytes(dst_addr: UInt64, src_addr: UInt64, byte_len: UInt64):
    if byte_len == 0 or dst_addr == 0 or src_addr == 0:
        return
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr))
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(src_addr))
    for i in range(Int(byte_len)):
        dst[unsafe_offset=i] = src[unsafe_offset=i]
@always_inline
def vfs_zero_bytes(dst_addr: UInt64, byte_len: UInt64):
    if byte_len == 0 or dst_addr == 0:
        return
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr))
    for i in range(Int(byte_len)):
        dst[unsafe_offset=i] = 0
@always_inline
def vfs_rd_u16_le(base: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt16:
    return UInt16(base[unsafe_offset=off]) | (UInt16(base[unsafe_offset=off + 1]) << 8)
@always_inline
def vfs_rd_u32_le(base: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt32:
    return UInt32(base[unsafe_offset=off]) | (UInt32(base[unsafe_offset=off + 1]) << 8) | (UInt32(base[unsafe_offset=off + 2]) << 16) | (UInt32(base[unsafe_offset=off + 3]) << 24)
@always_inline
def vfs_rd_u64_le(base: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt64:
    return UInt64(vfs_rd_u32_le(base, off)) | (UInt64(vfs_rd_u32_le(base, off + 4)) << 32)
@always_inline
def vfs_wr_u16_le(base: Pointer[UInt8, MutUntrackedOrigin], off: Int, val: UInt16):
    base[unsafe_offset=off] = UInt8(val & 0xFF); base[unsafe_offset=off + 1] = UInt8((val >> 8) & 0xFF)
@always_inline
def vfs_wr_u32_le(base: Pointer[UInt8, MutUntrackedOrigin], off: Int, val: UInt32):
    base[unsafe_offset=off] = UInt8(val & 0xFF); base[unsafe_offset=off + 1] = UInt8((val >> 8) & 0xFF)
    base[unsafe_offset=off + 2] = UInt8((val >> 16) & 0xFF); base[unsafe_offset=off + 3] = UInt8((val >> 24) & 0xFF)
@always_inline
def vfs_wr_u64_le(base: Pointer[UInt8, MutUntrackedOrigin], off: Int, val: UInt64):
    vfs_wr_u32_le(base, off, UInt32(val & 0xFFFFFFFF)); vfs_wr_u32_le(base, off + 4, UInt32((val >> 32) & 0xFFFFFFFF))
@always_inline
def vfs_fnv1a_64_bytes[o: Origin](ptr: Pointer[UInt8, o], byte_len: Int) -> UInt64:
    var h: UInt64 = 0xCBF29CE484222325
    for i in range(byte_len):
        h ^= UInt64(ptr[unsafe_offset=i]); h *= 0x00000100000001B3
    return h
@always_inline
def vfs_fnv1a_64_span[o: ImmOrigin](data: Span[UInt8, o]) -> UInt64:
    var h: UInt64 = 0xCBF29CE484222325
    for i in range(len(data)):
        h ^= UInt64(data[i])
        h *= 0x00000100000001B3
    return h


@always_inline
def vfs_rd_u16_span[o: ImmOrigin](data: Span[UInt8, o], off: Int) -> Optional[UInt16]:
    if off < 0 or off + 2 > len(data):
        return None
    return UInt16(data[off]) | (UInt16(data[off + 1]) << 8)


@always_inline
def vfs_rd_u32_span[o: ImmOrigin](data: Span[UInt8, o], off: Int) -> Optional[UInt32]:
    if off < 0 or off + 4 > len(data):
        return None
    return (
        UInt32(data[off])
        | (UInt32(data[off + 1]) << 8)
        | (UInt32(data[off + 2]) << 16)
        | (UInt32(data[off + 3]) << 24)
    )


@always_inline
def vfs_rd_u64_span[o: ImmOrigin](data: Span[UInt8, o], off: Int) -> Optional[UInt64]:
    var lo = vfs_rd_u32_span(data, off)
    var hi = vfs_rd_u32_span(data, off + 4)
    if not lo or not hi:
        return None
    return UInt64(lo.value()) | (UInt64(hi.value()) << 32)


@always_inline
def vfs_wr_u16_span[o: MutOrigin](data: Span[UInt8, o], off: Int, val: UInt16) -> Bool:
    if off < 0 or off + 2 > len(data):
        return False
    data[off] = UInt8(val & 0xFF)
    data[off + 1] = UInt8((val >> 8) & 0xFF)
    return True


@always_inline
def vfs_wr_u32_span[o: MutOrigin](data: Span[UInt8, o], off: Int, val: UInt32) -> Bool:
    if off < 0 or off + 4 > len(data):
        return False
    data[off] = UInt8(val & 0xFF)
    data[off + 1] = UInt8((val >> 8) & 0xFF)
    data[off + 2] = UInt8((val >> 16) & 0xFF)
    data[off + 3] = UInt8((val >> 24) & 0xFF)
    return True


@always_inline
def vfs_wr_u64_span[o: MutOrigin](data: Span[UInt8, o], off: Int, val: UInt64) -> Bool:
    if off < 0 or off + 8 > len(data):
        return False
    _ = vfs_wr_u32_span(data, off, UInt32(val & 0xFFFFFFFF))
    _ = vfs_wr_u32_span(data, off + 4, UInt32((val >> 32) & 0xFFFFFFFF))
    return True


@always_inline
def vfs_fnv1a_64(path: String) -> UInt64:
    var span = path.as_bytes()
    var h: UInt64 = 0xCBF29CE484222325
    for i in range(len(span)):
        h ^= UInt64(span[i])
        h *= 0x00000100000001B3
    return h


@fieldwise_init
struct MpakHeader(TrivialRegisterPassable):
    var magic: UInt64
    var version: UInt32
    var flags: UInt32
    var entry_count: UInt32
    var reserved0: UInt32
    var toc_offset: UInt64
    var data_offset: UInt64
    var total_size: UInt64
    var toc_checksum: UInt64
    var reserved1: UInt64

@fieldwise_init
struct MpakTocEntry(TrivialRegisterPassable):
    var path_hash: UInt64
    var data_offset: UInt64
    var data_size: UInt64
    var kind: UInt32
    var flags: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0)

@fieldwise_init
struct MpakSlice(TrivialRegisterPassable):
    var data_ptr: UInt64
    var size: UInt64
    var kind: UInt32
    var flags: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0)

@fieldwise_init
struct MpakReader(TrivialRegisterPassable):
    var base_ptr: UInt64
    var total_size: UInt64
    var toc_offset: UInt64
    var data_offset: UInt64
    var entry_count: UInt32
    var flags: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0)

    def slice_span[o: ImmOrigin](self, buf: Span[UInt8, o], path: String) -> Optional[Span[UInt8, o]]:
        """Bounds-checked, origin-tracked slice view tied to `buf`'s lifetime."""
        var entry = MpakTocEntry.empty()
        if mpak_find(self, path, entry) != VFS_OK:
            return None
        if entry.data_offset > UInt64(len(buf)) or entry.data_size > UInt64(len(buf)) - entry.data_offset:
            return None
        var start = Int(entry.data_offset)
        return buf[start : start + Int(entry.data_size)]

    def slice_span_hash[o: ImmOrigin](self, buf: Span[UInt8, o], path_hash: UInt64) -> Optional[Span[UInt8, o]]:
        """Bounds-checked, origin-tracked slice lookup by FNV1a-64 path hash."""
        var entry = MpakTocEntry.empty()
        if mpak_find_hash(self, path_hash, entry) != VFS_OK:
            return None
        if entry.data_offset > UInt64(len(buf)) or entry.data_size > UInt64(len(buf)) - entry.data_offset:
            return None
        var start = Int(entry.data_offset)
        return buf[start : start + Int(entry.data_size)]

@fieldwise_init
struct MpakWriter(TrivialRegisterPassable):
    var out_buf_ptr: UInt64
    var out_cap: UInt64
    var write_pos: UInt64
    var toc_scratch_ptr: UInt64
    var toc_scratch_bytes: UInt64
    var entry_count: UInt32
    var max_entries: UInt32
    var flags: UInt32
    var active: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0)


def _sift_down_toc(entries: Pointer[MpakTocEntry, MutUntrackedOrigin], start: Int, end: Int):
    var root = start
    while True:
        var child = root * 2 + 1
        if child > end:
            break
        var sw = root
        if entries[unsafe_offset=sw].path_hash < entries[unsafe_offset=child].path_hash:
            sw = child
        if child + 1 <= end and entries[unsafe_offset=sw].path_hash < entries[unsafe_offset=child + 1].path_hash:
            sw = child + 1
        if sw == root:
            break
        var tmp = entries[unsafe_offset=root]
        entries[unsafe_offset=root] = entries[unsafe_offset=sw]
        entries[unsafe_offset=sw] = tmp
        root = sw


def _heapsort_toc(entries: Pointer[MpakTocEntry, MutUntrackedOrigin], count: Int):
    if count <= 1:
        return
    var start = (count - 2) // 2
    while start >= 0:
        _sift_down_toc(entries, start, count - 1)
        start -= 1
    var end = count - 1
    while end > 0:
        var tmp = entries[unsafe_offset=end]
        entries[unsafe_offset=end] = entries[unsafe_offset=0]
        entries[unsafe_offset=0] = tmp
        end -= 1
        _sift_down_toc(entries, 0, end)


def mpak_write_begin(
    mut w: MpakWriter, out_buf: Pointer[UInt8, MutUntrackedOrigin], out_cap: UInt64,
    max_entries: UInt32, alloc_fn: VfsAllocFn, flags: UInt32 = MPAK_FLAG_NONE,
) -> Int32:
    w = MpakWriter.empty()
    var out_addr = UInt64(Int(out_buf))
    if out_addr == 0:
        return VFS_ERR_NULL
    if out_cap < MPAK_HEADER_BYTES:
        return VFS_ERR_CAPACITY
    if max_entries > MPAK_MAX_ENTRIES:
        return VFS_ERR_OVERFLOW
    var scratch_ptr: UInt64 = 0
    var scratch_bytes: UInt64 = 0
    if max_entries > 0:
        scratch_bytes = vfs_round_page_4k(UInt64(max_entries) * MPAK_TOC_ENTRY_BYTES)
        var mem = alloc_fn(scratch_bytes, 64)
        if not mem:
            return VFS_ERR_ALLOC
        scratch_ptr = UInt64(Int(mem.value()))
        vfs_zero_bytes(scratch_ptr, scratch_bytes)
    w = MpakWriter(out_addr, out_cap, MPAK_HEADER_BYTES, scratch_ptr, scratch_bytes, 0, max_entries, flags, 1)
    return VFS_OK


def mpak_write_abort(mut w: MpakWriter, free_fn: VfsFreeFn):
    if w.toc_scratch_ptr != 0 and w.toc_scratch_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(w.toc_scratch_ptr)), w.toc_scratch_bytes)
    w = MpakWriter.empty()


def mpak_write_add_entry(
    mut w: MpakWriter, path_hash: UInt64, kind: UInt32, entry_flags: UInt32,
    data_ptr: Optional[Pointer[UInt8, ImmAnyOrigin]], data_size: UInt64,
) -> Int32:
    if w.active == 0:
        return VFS_ERR_NULL
    if w.entry_count >= w.max_entries:
        return VFS_ERR_CAPACITY
    if data_size > 0 and not data_ptr:
        return VFS_ERR_NULL
    var aligned_off = vfs_align_up_8(w.write_pos)
    if aligned_off < w.write_pos or aligned_off > w.out_cap:
        return VFS_ERR_OVERFLOW
    if data_size > w.out_cap - aligned_off:
        return VFS_ERR_CAPACITY
    if aligned_off > w.write_pos:
        vfs_zero_bytes(w.out_buf_ptr + w.write_pos, aligned_off - w.write_pos)
    if data_size > 0:
        vfs_copy_bytes(w.out_buf_ptr + aligned_off, UInt64(Int(data_ptr.value())), data_size)
    var toc = Pointer[MpakTocEntry, MutUntrackedOrigin](unsafe_from_address=Int(w.toc_scratch_ptr))
    toc[unsafe_offset=Int(w.entry_count)] = MpakTocEntry(path_hash, aligned_off, data_size, kind, entry_flags)
    w.entry_count += 1
    w.write_pos = aligned_off + data_size
    return VFS_OK


def mpak_write_add_entry_path(
    mut w: MpakWriter, path: String, kind: UInt32, entry_flags: UInt32,
    data_ptr: Optional[Pointer[UInt8, ImmAnyOrigin]], data_size: UInt64,
) -> Int32:
    return mpak_write_add_entry(w, vfs_fnv1a_64(path), kind, entry_flags, data_ptr, data_size)


def mpak_write_finish(mut w: MpakWriter, free_fn: VfsFreeFn, mut out_total_bytes: UInt64) -> Int32:
    out_total_bytes = 0
    if w.active == 0:
        return VFS_ERR_NULL
    var count = Int(w.entry_count)
    var toc_offset = vfs_align_up_8(w.write_pos)
    var toc_bytes = UInt64(count) * MPAK_TOC_ENTRY_BYTES
    if toc_offset < w.write_pos or toc_offset > w.out_cap or toc_bytes > w.out_cap - toc_offset:
        mpak_write_abort(w, free_fn)
        return VFS_ERR_CAPACITY
    var out_u8 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(w.out_buf_ptr))
    if toc_offset > w.write_pos:
        vfs_zero_bytes(w.out_buf_ptr + w.write_pos, toc_offset - w.write_pos)
    if count > 0:
        var toc = Pointer[MpakTocEntry, MutUntrackedOrigin](unsafe_from_address=Int(w.toc_scratch_ptr))
        _heapsort_toc(toc, count)
        for i in range(1, count):
            if toc[unsafe_offset=i].path_hash == toc[unsafe_offset=i - 1].path_hash:
                mpak_write_abort(w, free_fn)
                return VFS_ERR_DUPLICATE
        for i in range(count):
            var e = toc[unsafe_offset=i]
            var off = Int(toc_offset) + i * Int(MPAK_TOC_ENTRY_BYTES)
            vfs_wr_u64_le(out_u8, off, e.path_hash)
            vfs_wr_u64_le(out_u8, off + 8, e.data_offset)
            vfs_wr_u64_le(out_u8, off + 16, e.data_size)
            vfs_wr_u32_le(out_u8, off + 24, e.kind)
            vfs_wr_u32_le(out_u8, off + 28, e.flags)
    var total_size = toc_offset + toc_bytes
    var toc_csum = vfs_fnv1a_64_bytes(out_u8.unsafe_offset(Int(toc_offset)), Int(toc_bytes))
    vfs_wr_u64_le(out_u8, 0, MPAK_MAGIC)
    vfs_wr_u32_le(out_u8, 8, MPAK_VERSION)
    vfs_wr_u32_le(out_u8, 12, w.flags)
    vfs_wr_u32_le(out_u8, 16, w.entry_count)
    vfs_wr_u32_le(out_u8, 20, 0)
    vfs_wr_u64_le(out_u8, 24, toc_offset)
    vfs_wr_u64_le(out_u8, 32, MPAK_HEADER_BYTES)
    vfs_wr_u64_le(out_u8, 40, total_size)
    vfs_wr_u64_le(out_u8, 48, toc_csum)
    vfs_wr_u64_le(out_u8, 56, 0)
    out_total_bytes = total_size
    mpak_write_abort(w, free_fn)
    return VFS_OK


@always_inline
def _read_toc_entry(base: Pointer[UInt8, ImmAnyOrigin], toc_offset: UInt64, idx: Int) -> MpakTocEntry:
    var off = Int(toc_offset) + idx * Int(MPAK_TOC_ENTRY_BYTES)
    return MpakTocEntry(
        vfs_rd_u64_le(base, off), vfs_rd_u64_le(base, off + 8), vfs_rd_u64_le(base, off + 16),
        vfs_rd_u32_le(base, off + 24), vfs_rd_u32_le(base, off + 28),
    )


def mpak_open(buf_ptr: Pointer[UInt8, ImmAnyOrigin], buf_len: UInt64, mut out_reader: MpakReader) -> Int32:
    out_reader = MpakReader.empty()
    var base_addr = UInt64(Int(buf_ptr))
    if base_addr == 0:
        return VFS_ERR_NULL
    if buf_len < MPAK_HEADER_BYTES:
        return VFS_ERR_TRUNCATED
    if vfs_rd_u64_le(buf_ptr, 0) != MPAK_MAGIC:
        return VFS_ERR_MAGIC
    if vfs_rd_u32_le(buf_ptr, 8) != MPAK_VERSION:
        return VFS_ERR_VERSION
    var flags = vfs_rd_u32_le(buf_ptr, 12)
    var entry_count = vfs_rd_u32_le(buf_ptr, 16)
    var toc_offset = vfs_rd_u64_le(buf_ptr, 24)
    var data_offset = vfs_rd_u64_le(buf_ptr, 32)
    var total_size = vfs_rd_u64_le(buf_ptr, 40)
    var toc_csum = vfs_rd_u64_le(buf_ptr, 48)
    if entry_count > MPAK_MAX_ENTRIES:
        return VFS_ERR_OVERFLOW
    if total_size < MPAK_HEADER_BYTES or total_size > buf_len:
        return VFS_ERR_TRUNCATED
    if data_offset < MPAK_HEADER_BYTES or data_offset > total_size:
        return VFS_ERR_CORRUPT
    var toc_bytes = UInt64(entry_count) * MPAK_TOC_ENTRY_BYTES
    if toc_offset < MPAK_HEADER_BYTES or toc_offset > total_size:
        return VFS_ERR_CORRUPT
    if toc_bytes > total_size - toc_offset:
        return VFS_ERR_TRUNCATED
    if vfs_fnv1a_64_bytes(buf_ptr.unsafe_offset(Int(toc_offset)), Int(toc_bytes)) != toc_csum:
        return VFS_ERR_CORRUPT
    var toc_end = toc_offset + toc_bytes
    var prev_hash: UInt64 = 0
    for i in range(Int(entry_count)):
        var e = _read_toc_entry(buf_ptr, toc_offset, i)
        if i > 0 and e.path_hash <= prev_hash:
            return VFS_ERR_CORRUPT
        prev_hash = e.path_hash
        if e.data_offset < data_offset or e.data_offset > total_size:
            return VFS_ERR_OVERFLOW
        if e.data_size > total_size - e.data_offset:
            return VFS_ERR_TRUNCATED
        if e.data_size > 0 and toc_bytes > 0 and e.data_offset < toc_end and (e.data_offset + e.data_size) > toc_offset:
            return VFS_ERR_CORRUPT
    out_reader = MpakReader(base_addr, total_size, toc_offset, data_offset, entry_count, flags)
    return VFS_OK


def mpak_find_hash(reader: MpakReader, path_hash: UInt64, mut out_entry: MpakTocEntry) -> Int32:
    out_entry = MpakTocEntry.empty()
    if reader.base_ptr == 0 or reader.entry_count == 0:
        return VFS_ERR_NOT_FOUND
    var base = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(reader.base_ptr))
    var lo: Int = 0
    var hi: Int = Int(reader.entry_count) - 1
    while lo <= hi:
        var mid = lo + ((hi - lo) >> 1)
        var e = _read_toc_entry(base, reader.toc_offset, mid)
        if e.path_hash == path_hash:
            out_entry = e
            return VFS_OK
        if e.path_hash < path_hash:
            lo = mid + 1
        else:
            hi = mid - 1
    return VFS_ERR_NOT_FOUND


def mpak_find(reader: MpakReader, path: String, mut out_entry: MpakTocEntry) -> Int32:
    return mpak_find_hash(reader, vfs_fnv1a_64(path), out_entry)


def mpak_read_slice_hash(reader: MpakReader, path_hash: UInt64, mut out_slice: MpakSlice) -> Int32:
    out_slice = MpakSlice.empty()
    var entry = MpakTocEntry.empty()
    var rc = mpak_find_hash(reader, path_hash, entry)
    if rc != VFS_OK:
        return rc
    if entry.data_offset > reader.total_size or entry.data_size > reader.total_size - entry.data_offset:
        return VFS_ERR_OVERFLOW
    var ptr = reader.base_ptr + entry.data_offset if entry.data_size > 0 else reader.base_ptr
    out_slice = MpakSlice(ptr, entry.data_size, entry.kind, entry.flags)
    return VFS_OK


def mpak_read_slice(reader: MpakReader, path: String, mut out_slice: MpakSlice) -> Int32:
    return mpak_read_slice_hash(reader, vfs_fnv1a_64(path), out_slice)


def mpak_entry_at(reader: MpakReader, index: UInt32, mut out_entry: MpakTocEntry) -> Int32:
    out_entry = MpakTocEntry.empty()
    if reader.base_ptr == 0 or index >= reader.entry_count:
        return VFS_ERR_NOT_FOUND
    out_entry = _read_toc_entry(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(reader.base_ptr)), reader.toc_offset, Int(index))
    return VFS_OK


def mpak_load_via_io(
    read_fn: VfsReadFn, alloc_fn: VfsAllocFn, free_fn: VfsFreeFn,
    path_cstr: Pointer[UInt8, ImmAnyOrigin], max_bytes: UInt64,
    mut out_reader: MpakReader, mut out_alloc_ptr: UInt64, mut out_alloc_bytes: UInt64,
) -> Int32:
    out_reader = MpakReader.empty(); out_alloc_ptr = 0; out_alloc_bytes = 0
    if UInt64(Int(path_cstr)) == 0 or max_bytes < MPAK_HEADER_BYTES:
        return VFS_ERR_NULL
    var alloc_bytes = vfs_round_page_4k(max_bytes)
    var mem = alloc_fn(alloc_bytes, 64)
    if not mem:
        return VFS_ERR_ALLOC
    var out_size: UInt64 = 0
    if read_fn(path_cstr, mem.value(), max_bytes, Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=out_size)))) != 0:
        free_fn(mem.value(), alloc_bytes)
        return VFS_ERR_IO
    if out_size > max_bytes:
        free_fn(mem.value(), alloc_bytes)
        return VFS_ERR_OVERFLOW
    var open_rc = mpak_open(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mem.value())), out_size, out_reader)
    if open_rc != VFS_OK:
        free_fn(mem.value(), alloc_bytes)
        return open_rc
    out_alloc_ptr = UInt64(Int(mem.value())); out_alloc_bytes = alloc_bytes
    return VFS_OK


def mpak_unload_io(free_fn: VfsFreeFn, mut alloc_ptr: UInt64, mut alloc_bytes: UInt64):
    if alloc_ptr != 0 and alloc_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
    alloc_ptr = 0; alloc_bytes = 0


def mpak_write_begin_span[o: MutOrigin](
    mut w: MpakWriter, out_buf: Span[UInt8, o], max_entries: UInt32,
    alloc_fn: VfsAllocFn, flags: UInt32 = MPAK_FLAG_NONE,
) -> VfsStatus:
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out_buf.unsafe_ptr()))
    return vfs_status_from_i32(mpak_write_begin(w, p, UInt64(len(out_buf)), max_entries, alloc_fn, flags))


def mpak_write_add_span[o: ImmOrigin](
    mut w: MpakWriter, path: String, kind: UInt32, mode: MpakEntryMode, data: Span[UInt8, o],
) -> VfsStatus:
    var opt_p: Optional[Pointer[UInt8, ImmAnyOrigin]] = None
    if len(data) > 0:
        opt_p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data.unsafe_ptr()))
    return vfs_status_from_i32(mpak_write_add_entry_path(w, path, kind, mode.to_u32(), opt_p, UInt64(len(data))))


def mpak_write_finish_status(mut w: MpakWriter, free_fn: VfsFreeFn, mut out_total_bytes: UInt64) -> VfsStatus:
    return vfs_status_from_i32(mpak_write_finish(w, free_fn, out_total_bytes))


def mpak_open_span[o: ImmOrigin](buf: Span[UInt8, o], mut out_reader: MpakReader) -> VfsStatus:
    if len(buf) == 0:
        out_reader = MpakReader.empty()
        return VfsStatus.truncated
    var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    return vfs_status_from_i32(mpak_open(p, UInt64(len(buf)), out_reader))


def verify_mpak_layouts():
    comptime assert size_of[MpakHeader]() == 64, "MpakHeader must be 64 bytes"
    comptime assert size_of[MpakTocEntry]() == 32, "MpakTocEntry must be 32 bytes"
    comptime assert size_of[MpakSlice]() == 24, "MpakSlice must be 24 bytes"
