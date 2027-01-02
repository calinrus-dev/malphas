from std.benchmark import keep
from std.memory import OpaquePointer, bitcast, unsafe_memcpy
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
def vfs_round_page_4k(v: UInt64) -> UInt64: return (v + 4095) & ~UInt64(4095)
@always_inline
def _vfs_ptr[T: AnyType](addr: UInt64) -> Pointer[T, MutUntrackedOrigin]:
    """Memory that the caller or the host owns and a struct keeps as an address. Address 0 traps."""
    return Pointer[T, MutUntrackedOrigin](unsafe_from_address=Int(addr))
@always_inline
def _vfs_ptr_imm[T: AnyType](addr: UInt64) -> Pointer[T, ImmAnyOrigin]:
    """Read-only `_vfs_ptr`. The any origin tells the compiler that `addr` may be a local of some caller."""
    return Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(addr))
@always_inline
def vfs_copy_bytes(dst_addr: UInt64, src_addr: UInt64, byte_len: UInt64):
    if byte_len == 0 or dst_addr == 0 or src_addr == 0:
        return
    unsafe_memcpy(dest=_vfs_ptr[UInt8](dst_addr), src=_vfs_ptr_imm[UInt8](src_addr), count=Int(byte_len))
# One unaligned little-endian load or store per field. Byte-wise forms stay byte-wise in the editor core,
# which is lowered at -O0.
@always_inline
def vfs_rd_u16_le(base: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt16:
    return bitcast[DType.uint16, 1](base.unsafe_load[width=2](off))
@always_inline
def vfs_rd_u32_le(base: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt32:
    return bitcast[DType.uint32, 1](base.unsafe_load[width=4](off))
@always_inline
def vfs_rd_u64_le(base: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt64:
    return bitcast[DType.uint64, 1](base.unsafe_load[width=8](off))
@always_inline
def vfs_wr_u32_le(base: Pointer[UInt8, MutUntrackedOrigin], off: Int, val: UInt32):
    base.unsafe_store(off, bitcast[DType.uint8, 4](val))
@always_inline
def vfs_wr_u64_le(base: Pointer[UInt8, MutUntrackedOrigin], off: Int, val: UInt64):
    base.unsafe_store(off, bitcast[DType.uint8, 8](val))
@always_inline
def vfs_fnv1a_64_bytes[o: Origin](ptr: Pointer[UInt8, o], byte_len: Int, seed: UInt64 = 0xCBF29CE484222325) -> UInt64:
    var h = seed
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
def vfs_rd_u32_span[o: ImmOrigin](data: Span[UInt8, o], off: Int) -> Optional[UInt32]:
    if off < 0 or off + 4 > len(data):
        return None
    return bitcast[DType.uint32, 1](data.unsafe_ptr().unsafe_load[width=4](off))


@always_inline
def vfs_rd_u64_span[o: ImmOrigin](data: Span[UInt8, o], off: Int) -> Optional[UInt64]:
    if off < 0 or off > len(data) - 8:
        return None
    return bitcast[DType.uint64, 1](data.unsafe_ptr().unsafe_load[width=8](off))


@always_inline
def vfs_wr_u64_span[o: MutOrigin](data: Span[UInt8, o], off: Int, val: UInt64) -> Bool:
    if off < 0 or off + 8 > len(data):
        return False
    data.unsafe_ptr().unsafe_store(off, bitcast[DType.uint8, 8](val))
    return True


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

    def slice_span_hash[o: ImmOrigin](self, buf: Span[UInt8, o], path_hash: UInt64) -> Optional[Span[UInt8, o]]:
        """Bounds-checked, origin-tracked slice lookup by FNV1a-64 path hash."""
        var entry = MpakTocEntry.empty()
        if mpak_find_hash(self, path_hash, entry) != VFS_OK:
            return None
        if entry.data_offset > UInt64(len(buf)) or entry.data_size > UInt64(len(buf)) - entry.data_offset:
            return None
        var start = Int(entry.data_offset)
        return buf[start : start + Int(entry.data_size)]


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
    if flags != 0:
        return VFS_ERR_CORRUPT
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
        if e.flags != 0:  # compressed payloads included: nothing here can unpack them
            return VFS_ERR_CORRUPT
        if e.data_offset < data_offset or e.data_offset > total_size:
            return VFS_ERR_OVERFLOW
        if (e.data_offset & 7) != 0:  # parsers cast payloads, and the baker aligns them
            return VFS_ERR_CORRUPT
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
    var base = _vfs_ptr_imm[UInt8](reader.base_ptr)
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


def mpak_entry_at(reader: MpakReader, index: UInt32, mut out_entry: MpakTocEntry) -> Int32:
    out_entry = MpakTocEntry.empty()
    if reader.base_ptr == 0 or index >= reader.entry_count:
        return VFS_ERR_NOT_FOUND
    out_entry = _read_toc_entry(_vfs_ptr_imm[UInt8](reader.base_ptr), reader.toc_offset, Int(index))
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
    var read_rc = read_fn(path_cstr, mem.value(), max_bytes, Pointer(to=out_size).unsafe_origin_cast[MutUntrackedOrigin]())
    keep(out_size)
    if read_rc != 0:
        free_fn(mem.value(), alloc_bytes)
        return VFS_ERR_IO
    if out_size > max_bytes:
        free_fn(mem.value(), alloc_bytes)
        return VFS_ERR_OVERFLOW
    var open_rc = mpak_open(mem.value().unsafe_bitcast[UInt8]().as_imm(), out_size, out_reader)
    if open_rc != VFS_OK:
        free_fn(mem.value(), alloc_bytes)
        return open_rc
    out_alloc_ptr = UInt64(Int(mem.value())); out_alloc_bytes = alloc_bytes
    return VFS_OK


def mpak_unload_io(free_fn: VfsFreeFn, mut alloc_ptr: UInt64, mut alloc_bytes: UInt64):
    if alloc_ptr != 0 and alloc_bytes > 0:
        free_fn(_vfs_ptr[NoneType](alloc_ptr), alloc_bytes)
    alloc_ptr = 0; alloc_bytes = 0


def mpak_open_span[o: ImmOrigin](buf: Span[UInt8, o], mut out_reader: MpakReader) -> VfsStatus:
    if len(buf) == 0:
        out_reader = MpakReader.empty()
        return VfsStatus.truncated
    var p = buf.unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin]()
    return vfs_status_from_i32(mpak_open(p, UInt64(len(buf)), out_reader))


def verify_mpak_layouts():
    comptime assert size_of[MpakHeader]() == 64, "MpakHeader must be 64 bytes"
    comptime assert size_of[MpakTocEntry]() == 32, "MpakTocEntry must be 32 bytes"
