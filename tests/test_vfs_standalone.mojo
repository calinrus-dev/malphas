from std.benchmark import keep
from std.memory import OpaquePointer
from std.ffi import external_call
from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
from vfs.vfs import (
    VFS_OK, VFS_ERR_NULL, VFS_ERR_MAGIC, VFS_ERR_VERSION, VFS_ERR_TRUNCATED,
    VFS_ERR_OVERFLOW, VFS_ERR_CAPACITY, VFS_ERR_NOT_FOUND, VFS_ERR_CORRUPT,
    VFS_ERR_DUPLICATE, VFS_ERR_IO,
    VfsStatus, vfs_status_from_i32, vfs_status_to_i32, MpakEntryMode,
    MPAK_MAGIC, MPAK_HEADER_BYTES, MPAK_ENTRY_FLAG_RAW, MPAK_ENTRY_FLAG_COMPRESSED,
    MpakTocEntry, MpakSlice, MpakReader, MpakWriter,
    vfs_fnv1a_64_span, vfs_rd_u16_span, vfs_rd_u32_span, vfs_rd_u64_span,
    vfs_wr_u16_span, vfs_wr_u32_span, vfs_wr_u64_span,
    mpak_write_begin, mpak_write_begin_span, mpak_write_abort, mpak_write_add_entry,
    mpak_write_add_entry_path, mpak_write_add_span, mpak_write_finish, mpak_write_finish_status,
    mpak_open, mpak_open_span, mpak_find_hash,
    mpak_read_slice, mpak_entry_at, mpak_load_via_io, mpak_unload_io,
    MSCENE_MAGIC, MSCENE_SIRIUS_GUIDING, MSCENE_ENV_SKY_ENABLED,
    MsceneCamera, MsceneSchemaEntry, MsceneView,
    mscene_required_size, mscene_save, mscene_save_span, mscene_load, mscene_load_span,
    mscene_read_schema, mscene_save_io, mscene_load_io, verify_vfs_layouts,
    MSCENE_FLAG_PREFAB_OVERRIDES, MSCENE_OVERRIDE_MAGIC, MSCENE_MAX_OVERRIDES, MSCENE_MAX_SCHEMAS,
    MsceneOverrideOp, MscenePrefabOverride, MsceneOverrideTable,
    mscene_overrides_required_size, mscene_encode_overrides_span,
    mscene_open_overrides_span, mscene_load_overrides_span,
    MSCENE_FLAG_FIELD_TABLE, mscene_append_fields,
)
from vfs.archive import vfs_wr_u32_le, vfs_wr_u64_le, vfs_fnv1a_64_bytes

comptime MESH_KIND: UInt32 = 1  # The archive keeps the kind of an entry and gives it no meaning.


def _schema(comp_id: UInt16, size: UInt16, flags: UInt32, schema_hash: UInt64, name: StaticString) -> MsceneSchemaEntry:
    """An entry whose name has at most 32 bytes."""
    var words = Array[UInt64, 4](fill=0)
    var bytes = name.as_bytes()
    for i in range(len(bytes)):
        words[i // 8] |= UInt64(bytes[i]) << UInt64(i % 8 * 8)
    return MsceneSchemaEntry(comp_id, size, flags, schema_hash, words[0], words[1], words[2], words[3])


def _name(entry: MsceneSchemaEntry) -> String:
    var out = String("")
    for i in range(32):
        if entry.name_byte(i) == 0:
            break
        out += chr(Int(entry.name_byte(i)))
    return out


def _payload_byte(view: MsceneView, i: Int) -> UInt8:
    return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(view.payload_ptr))[unsafe_offset=i]


# --- Exact PAL allocation/free leak tracker + in-memory mock IO ---
def _env_key() -> List[UInt8]:
    var k = List[UInt8](capacity=20)
    # "MALPHAS_VFS_TRACK\0"
    var s = String("MALPHAS_VFS_TRACK")
    var b = s.as_bytes()
    for i in range(len(b)):
        k.append(b[i])
    k.append(0)
    return k^


def _tracker_addr() -> Int:
    var key = _env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var val_addr = external_call["getenv", Int](kp)
    keep(key)
    if val_addr == 0:
        return 0
    var val = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=val_addr)
    var addr: UInt64 = 0
    var i = 0
    while True:
        var ch = val[unsafe_offset=i]
        if ch == 0:
            break
        addr = addr * 10 + UInt64(ch - 48)
        i += 1
    return Int(addr)


def _tracker_begin() -> Pointer[UInt64, MutUntrackedOrigin]:
    # [0]=alloc_cnt, [1]=free_cnt, [2]=alloc_bytes, [3]=free_bytes, [4]=io_buf_ptr, [5]=io_buf_cap, [6]=io_written
    var blk_addr = external_call["aligned_alloc", Int](UInt64(64), UInt64(64))
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=blk_addr)
    for i in range(8):
        blk[unsafe_offset=i] = 0
    var addr = UInt64(Int(blk))
    var buf = List[UInt8](capacity=32)
    var rev = List[UInt8](capacity=32)
    for _ in range(32):
        buf.append(0)
        rev.append(0)
    var n = 0
    var tmp = addr
    while tmp > 0:
        rev[n] = UInt8(48 + (tmp % 10))
        tmp //= 10
        n += 1
    for i in range(n):
        buf[i] = rev[n - 1 - i]
    buf[n] = 0
    var key = _env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    _ = external_call["setenv", Int32](kp, vp, Int32(1))
    keep(key)
    keep(buf)
    return blk


def _tracker_end(blk: Pointer[UInt64, MutUntrackedOrigin]):
    var key = _env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    _ = external_call["unsetenv", Int32](kp)
    keep(key)
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(blk)))


def _mock_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var align = UInt64(align_bytes) if align_bytes >= 64 else UInt64(64)
    var rounded = ((size_bytes + align - 1) // align) * align
    var p = external_call["aligned_alloc", Int](align, rounded)
    if p == 0:
        return None
    var tr = _tracker_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=0] += 1
        blk[unsafe_offset=2] += size_bytes
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _mock_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    var tr = _tracker_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=1] += 1
        blk[unsafe_offset=3] += size_bytes
    external_call["free", NoneType](ptr)


def _mock_write(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin],
    size_bytes: UInt64, flags: UInt32,
) abi("C") -> Int32:
    var tr = _tracker_addr()
    if tr == 0:
        return -1
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
    var dst_addr = blk[unsafe_offset=4]
    var cap = blk[unsafe_offset=5]
    if dst_addr == 0 or size_bytes > cap:
        return -2
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr))
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data))
    for i in range(Int(size_bytes)):
        dst[unsafe_offset=i] = src[unsafe_offset=i]
    blk[unsafe_offset=6] = size_bytes
    return 0


def _mock_read(
    path: Pointer[UInt8, ImmAnyOrigin], out_buf: OpaquePointer[MutUntrackedOrigin],
    max_bytes: UInt64, out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var tr = _tracker_addr()
    if tr == 0:
        return -1
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
    var src_addr = blk[unsafe_offset=4]
    var sz = blk[unsafe_offset=6]
    out_size[] = sz
    if src_addr == 0 or sz > max_bytes:
        return -2
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out_buf))
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(src_addr))
    for i in range(Int(sz)):
        dst[unsafe_offset=i] = src[unsafe_offset=i]
    return 0


def test_mpak_build_lookup_and_io() raises:
    verify_vfs_layouts()
    var blk = _tracker_begin()
    var buf = List[UInt8](capacity=65536)
    for _ in range(65536):
        buf.append(0)
    var out_ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))

    var w = MpakWriter.empty()
    assert_equal(mpak_write_begin(w, out_ptr, 65536, 128, _mock_alloc), VFS_OK)

    # Insert 96 entries in reverse/scrambled hash order to exercise TOC heapsort + binary search
    var payload = List[UInt8](capacity=64)
    for i in range(64):
        payload.append(UInt8(i))
    for idx in range(96):
        var name = String("assets/mesh_") + String(95 - idx) + String(".bin")
        var n_bytes = (idx % 37) + 1
        for k in range(n_bytes):
            payload[k] = UInt8((idx * 17 + k * 7) & 0xFF)
        var p_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(payload.unsafe_ptr()))
        assert_equal(mpak_write_add_entry_path(w, name, MESH_KIND, MPAK_ENTRY_FLAG_RAW, p_im, UInt64(n_bytes)), VFS_OK)

    var total_bytes: UInt64 = 0
    assert_equal(mpak_write_finish(w, _mock_free, total_bytes), VFS_OK)
    assert_true(total_bytes > MPAK_HEADER_BYTES)

    var im_buf = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var reader = MpakReader.empty()
    assert_equal(mpak_open(im_buf, total_bytes, reader), VFS_OK)
    assert_equal(reader.entry_count, UInt32(96))

    for idx in range(96):
        var name = String("assets/mesh_") + String(95 - idx) + String(".bin")
        var sl = MpakSlice.empty()
        assert_equal(mpak_read_slice(reader, name, sl), VFS_OK)
        var expected_len = (idx % 37) + 1
        assert_equal(sl.size, UInt64(expected_len))
        assert_equal(sl.kind, MESH_KIND)
        var sp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(sl.data_ptr))
        for k in range(expected_len):
            assert_equal(sp[unsafe_offset=k], UInt8((idx * 17 + k * 7) & 0xFF))

    var missing = MpakTocEntry.empty()
    assert_equal(mpak_find_hash(reader, vfs_fnv1a_64_span(_bytes("assets/does_not_exist.bin")), missing), VFS_ERR_NOT_FOUND)

    # Test duplicate path rejection + 0 leaks
    var w2 = MpakWriter.empty()
    assert_equal(mpak_write_begin(w2, out_ptr, 65536, 8, _mock_alloc), VFS_OK)
    var p_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(payload.unsafe_ptr()))
    assert_equal(mpak_write_add_entry_path(w2, String("dup.bin"), 1, 0, p_im, 4), VFS_OK)
    assert_equal(mpak_write_add_entry_path(w2, String("dup.bin"), 1, 0, p_im, 4), VFS_OK)
    var dup_bytes: UInt64 = 0
    assert_equal(mpak_write_finish(w2, _mock_free, dup_bytes), VFS_ERR_DUPLICATE)

    # Test empty archive (0 entries) + 0-byte entry with None pointer
    var w0 = MpakWriter.empty()
    assert_equal(mpak_write_begin(w0, out_ptr, 65536, 4, _mock_alloc), VFS_OK)
    assert_equal(mpak_write_add_entry_path(w0, String("empty.tag"), 8, 0, None, 0), VFS_OK)
    var empty_sz: UInt64 = 0
    assert_equal(mpak_write_finish(w0, _mock_free, empty_sz), VFS_OK)
    var er = MpakReader.empty()
    assert_equal(mpak_open(im_buf, empty_sz, er), VFS_OK)
    assert_equal(er.entry_count, UInt32(1))
    var esl = MpakSlice.empty()
    assert_equal(mpak_read_slice(er, String("empty.tag"), esl), VFS_OK)
    assert_equal(esl.size, UInt64(0))

    # Test mpak_load_via_io / mpak_unload_io
    var w3 = MpakWriter.empty()
    assert_equal(mpak_write_begin(w3, out_ptr, 65536, 4, _mock_alloc), VFS_OK)
    assert_equal(mpak_write_add_entry_path(w3, String("hello.txt"), 8, 0, p_im, 12), VFS_OK)
    var io_sz: UInt64 = 0
    assert_equal(mpak_write_finish(w3, _mock_free, io_sz), VFS_OK)
    blk[unsafe_offset=4] = UInt64(Int(buf.unsafe_ptr()))
    blk[unsafe_offset=5] = 65536
    blk[unsafe_offset=6] = io_sz
    var cpath = String("test.mpak\0")
    var cpath_p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(cpath.as_bytes().unsafe_ptr()))
    var io_r = MpakReader.empty()
    var alloc_p: UInt64 = 0
    var alloc_b: UInt64 = 0
    assert_equal(mpak_load_via_io(_mock_read, _mock_alloc, _mock_free, cpath_p, 8192, io_r, alloc_p, alloc_b), VFS_OK)
    assert_equal(io_r.entry_count, UInt32(1))
    mpak_unload_io(_mock_free, alloc_p, alloc_b)

    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    assert_equal(blk[unsafe_offset=2], blk[unsafe_offset=3])
    keep(buf)
    keep(payload)
    keep(cpath)
    _tracker_end(blk)


def test_mpak_corrupt_and_fuzz_rejection() raises:
    var blk = _tracker_begin()
    var buf = List[UInt8](capacity=4096)
    for _ in range(4096):
        buf.append(0)
    var out_ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var im_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))

    var w = MpakWriter.empty()
    assert_equal(mpak_write_begin(w, out_ptr, 4096, 8, _mock_alloc), VFS_OK)
    var data = List[UInt8](capacity=16)
    for i in range(16):
        data.append(UInt8(65 + i))
    var dp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data.unsafe_ptr()))
    assert_equal(mpak_write_add_entry_path(w, String("a.dat"), 1, 0, dp, 16), VFS_OK)
    assert_equal(mpak_write_add_entry_path(w, String("b.dat"), 1, 0, dp, 16), VFS_OK)
    var sz: UInt64 = 0
    assert_equal(mpak_write_finish(w, _mock_free, sz), VFS_OK)

    var r = MpakReader.empty()
    # 1. Truncated header & truncated payload
    assert_equal(mpak_open(im_ptr, 32, r), VFS_ERR_TRUNCATED)
    assert_equal(mpak_open(im_ptr, sz - 1, r), VFS_ERR_TRUNCATED)

    # 2. Bad magic
    var copy = buf.copy()
    copy[0] ^= 0xFF
    var cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_MAGIC)

    # 3. Bad version
    copy = buf.copy()
    copy[8] = 99
    cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_VERSION)

    # 4. Flipped bit in TOC -> checksum rejection
    copy = buf.copy()
    copy[Int(sz) - 10] ^= 0x01
    cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_CORRUPT)

    # 5. Forged checksum with overflowing entry data_size (UInt64.MAX)
    copy = buf.copy()
    var cp_mut = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    var valid_r = MpakReader.empty()
    assert_equal(mpak_open(im_ptr, sz, valid_r), VFS_OK)
    vfs_wr_u64_le(cp_mut, Int(valid_r.toc_offset) + 16, UInt64(0xFFFFFFFFFFFFFFF0))
    var toc_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()) + Int(valid_r.toc_offset))
    vfs_wr_u64_le(cp_mut, 48, vfs_fnv1a_64_bytes(toc_im, Int(valid_r.entry_count) * 32))
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_TRUNCATED)

    # 6. Forged checksum with unsorted TOC hashes
    copy = buf.copy()
    cp_mut = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    vfs_wr_u64_le(cp_mut, Int(valid_r.toc_offset), UInt64(999999))
    vfs_wr_u64_le(cp_mut, Int(valid_r.toc_offset) + 32, UInt64(100))
    toc_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()) + Int(valid_r.toc_offset))
    vfs_wr_u64_le(cp_mut, 48, vfs_fnv1a_64_bytes(toc_im, Int(valid_r.entry_count) * 32))
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_CORRUPT)

    # 7. Overflow entry_count
    copy = buf.copy()
    cp_mut = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    vfs_wr_u32_le(cp_mut, 16, UInt32(0x7FFFFFFF))
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_OVERFLOW)

    # 8. Forged checksum with a misaligned entry data_offset; 8 bytes keep the payload clear of the TOC
    copy = buf.copy()
    cp_mut = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    var entry = MpakTocEntry.empty()
    assert_equal(mpak_entry_at(valid_r, 0, entry), VFS_OK)
    vfs_wr_u64_le(cp_mut, Int(valid_r.toc_offset) + 8, entry.data_offset + 4)
    vfs_wr_u64_le(cp_mut, Int(valid_r.toc_offset) + 16, 8)
    toc_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()) + Int(valid_r.toc_offset))
    vfs_wr_u64_le(cp_mut, 48, vfs_fnv1a_64_bytes(toc_im, Int(valid_r.entry_count) * 32))
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_CORRUPT)

    # 9. Nonzero header flags, which the TOC checksum does not cover
    copy = buf.copy()
    cp_mut = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
    vfs_wr_u32_le(cp_mut, 12, 1)
    assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_CORRUPT)

    # 10. Forged checksum with nonzero entry flags: compressed, then an unknown bit
    for entry_flags in [MPAK_ENTRY_FLAG_COMPRESSED, UInt32(2)]:
        copy = buf.copy()
        cp_mut = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
        cp_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()))
        vfs_wr_u32_le(cp_mut, Int(valid_r.toc_offset) + 28, entry_flags)
        toc_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(copy.unsafe_ptr()) + Int(valid_r.toc_offset))
        vfs_wr_u64_le(cp_mut, 48, vfs_fnv1a_64_bytes(toc_im, Int(valid_r.entry_count) * 32))
        assert_equal(mpak_open(cp_im, sz, r), VFS_ERR_CORRUPT)

    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    assert_equal(blk[unsafe_offset=2], blk[unsafe_offset=3])
    assert_true(vfs_status_from_i32(VFS_OK) == VfsStatus.ok)
    assert_true(vfs_status_from_i32(VFS_ERR_CORRUPT) == VfsStatus.corrupt)
    assert_equal(vfs_status_to_i32(VfsStatus.truncated), VFS_ERR_TRUNCATED)
    keep(buf)
    keep(copy)
    keep(data)
    _tracker_end(blk)


def test_mscene_roundtrip_io_and_fuzz() raises:
    var blk = _tracker_begin()
    var cam = MsceneCamera(1.5, 2.75, -4.25, 0.0, 0.72, 0.25, 0.4, -0.25, 6.2, 55.0)
    var schemas = List[MsceneSchemaEntry](capacity=4)
    schemas.append(_schema(0, 16, 1, 0xAAA1, "Transform"))
    schemas.append(_schema(1, 12, 1, 0xBBB2, "Velocity"))
    schemas.append(_schema(64, 32, 2, 0xCCC3, "LightProbe"))

    var payload = List[UInt8](capacity=512)
    for i in range(512):
        payload.append(UInt8((i * 29 + 13) & 0xFF))

    var need = mscene_required_size(3, 512)
    var out = List[UInt8](capacity=Int(need) + 64)
    for _ in range(Int(need) + 64):
        out.append(0)
    var sp = Pointer[MsceneSchemaEntry, ImmAnyOrigin](unsafe_from_address=Int(schemas.unsafe_ptr()))
    var pp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(payload.unsafe_ptr()))
    var op = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out.unsafe_ptr()))
    var written: UInt64 = 0
    assert_equal(
        mscene_save(cam, MSCENE_SIRIUS_GUIDING, MSCENE_ENV_SKY_ENABLED, sp, 3, pp, 512, op, need + 64, written),
        VFS_OK,
    )
    assert_equal(written, need)

    var im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(out.unsafe_ptr()))
    var view = MsceneView.empty()
    assert_equal(mscene_load(im, written, view), VFS_OK)
    assert_equal(view.header.magic, MSCENE_MAGIC)
    assert_equal(view.header.sirius_flags, MSCENE_SIRIUS_GUIDING)
    assert_equal(view.header.env_flags, MSCENE_ENV_SKY_ENABLED)
    assert_equal(view.header.schema_count, UInt32(3))
    assert_almost_equal(view.header.camera.eye_x, Float32(1.5), atol=1e-6)
    assert_almost_equal(view.header.camera.target_y, Float32(0.72), atol=1e-6)
    assert_almost_equal(view.header.camera.fov_deg, Float32(55.0), atol=1e-6)

    var se = MsceneSchemaEntry.empty()
    assert_equal(mscene_read_schema(view, 0, se), VFS_OK)
    assert_equal(_name(se), "Transform")
    assert_equal(se.schema_hash, UInt64(0xAAA1))
    assert_equal(mscene_read_schema(view, 2, se), VFS_OK)
    assert_equal(_name(se), "LightProbe")
    assert_equal(se.comp_id, UInt16(64))

    var loaded_p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(view.payload_ptr))
    for i in range(512):
        assert_equal(loaded_p[unsafe_offset=i], payload[i])

    # Fuzz rejections
    var bad = MsceneView.empty()
    assert_equal(mscene_load(im, 48, bad), VFS_ERR_TRUNCATED)
    assert_equal(mscene_load(im, written - 1, bad), VFS_ERR_TRUNCATED)

    var mut_copy = out.copy()
    mut_copy[0] ^= 0x10
    assert_equal(mscene_load(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mut_copy.unsafe_ptr())), written, bad), VFS_ERR_MAGIC)

    mut_copy = out.copy()
    mut_copy[Int(written) - 5] ^= 0x80
    assert_equal(mscene_load(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mut_copy.unsafe_ptr())), written, bad), VFS_ERR_CORRUPT)

    mut_copy = out.copy()
    var mc_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(mut_copy.unsafe_ptr()))
    vfs_wr_u32_le(mc_p, 16, UInt32(0x7FC00000))  # NaN eye_x
    assert_equal(mscene_load(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mut_copy.unsafe_ptr())), written, bad), VFS_ERR_CORRUPT)

    mut_copy = out.copy()
    mc_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(mut_copy.unsafe_ptr()))
    vfs_wr_u64_le(mc_p, 80, UInt64(0xFFFFFFFFFFFFFFF0))  # payload_size overflow
    assert_equal(mscene_load(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mut_copy.unsafe_ptr())), written, bad), VFS_ERR_TRUNCATED)

    # Empty scene (0 schemas, 0 payload, None pointers)
    var empty_written: UInt64 = 0
    assert_equal(mscene_save(cam, 0, 0, None, 0, None, 0, op, need + 64, empty_written), VFS_OK)
    var empty_view = MsceneView.empty()
    assert_equal(mscene_load(im, empty_written, empty_view), VFS_OK)
    assert_equal(empty_view.header.schema_count, UInt32(0))
    assert_equal(empty_view.payload_size, UInt64(0))

    # IO callback roundtrip (0 leaks)
    var io_store = List[UInt8](capacity=8192)
    for _ in range(8192):
        io_store.append(0)
    blk[unsafe_offset=4] = UInt64(Int(io_store.unsafe_ptr()))
    blk[unsafe_offset=5] = 8192
    blk[unsafe_offset=6] = 0
    var cpath = String("demo.mscene\0")
    var cpath_p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(cpath.as_bytes().unsafe_ptr()))
    assert_equal(mscene_save_io(_mock_write, _mock_alloc, _mock_free, cpath_p, cam, 1, 1, sp, 3, pp, 512), VFS_OK)
    var io_view = MsceneView.empty()
    var io_ap: UInt64 = 0
    var io_ab: UInt64 = 0
    assert_equal(mscene_load_io(_mock_read, _mock_alloc, _mock_free, cpath_p, 8192, io_view, io_ap, io_ab), VFS_OK)
    assert_equal(io_view.payload_size, UInt64(512))
    mpak_unload_io(_mock_free, io_ap, io_ab)

    var records = _nested_overrides()
    var section = List[UInt8](length=Int(mscene_overrides_required_size(Span(records))), fill=0)
    var section_bytes: UInt64 = 0
    assert_true(mscene_encode_overrides_span(Span(records), Span(section), section_bytes).is_ok())
    assert_equal(mscene_save_io(
        _mock_write, _mock_alloc, _mock_free, cpath_p, cam, 1, 1, sp, 3, pp, 512, overrides=Span(section).as_imm(),
    ), VFS_OK)
    assert_equal(blk[unsafe_offset=6], mscene_required_size(3, 512, section_bytes))
    var io_file = Span(io_store)[0:Int(blk[unsafe_offset=6])].as_imm()
    var table = MsceneOverrideTable(io_file, 0)
    assert_true(mscene_load_span(io_file, io_view).is_ok())
    assert_true(mscene_load_overrides_span(io_file, io_view, table).is_ok())
    assert_equal(table.count, UInt32(4))

    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    assert_equal(blk[unsafe_offset=2], blk[unsafe_offset=3])
    keep(schemas)
    keep(payload)
    keep(out)
    keep(mut_copy)
    keep(io_store)
    keep(cpath)
    _tracker_end(blk)


def test_vfs_span_and_enum_api() raises:
    var blk = _tracker_begin()

    # Bounds-checked Span LE read/write & FNV1a
    var scratch = List[UInt8](capacity=16)
    for _ in range(16):
        scratch.append(0)
    assert_true(vfs_wr_u16_span(Span(scratch), 0, UInt16(0xBEEF)))
    assert_true(vfs_wr_u32_span(Span(scratch), 2, UInt32(0xCAFEBABE)))
    assert_true(vfs_wr_u64_span(Span(scratch), 6, UInt64(0x0102030405060708)))
    assert_true(not vfs_wr_u64_span(Span(scratch), 12, UInt64(1)))
    assert_equal(vfs_rd_u16_span(Span(scratch), 0).value(), UInt16(0xBEEF))
    assert_equal(vfs_rd_u32_span(Span(scratch), 2).value(), UInt32(0xCAFEBABE))
    assert_equal(vfs_rd_u64_span(Span(scratch), 6).value(), UInt64(0x0102030405060708))
    assert_true(not vfs_rd_u32_span(Span(scratch), 14))
    assert_equal(vfs_fnv1a_64_span(_bytes("a")), UInt64(0xAF63DC4C8601EC8C))  # A published FNV-1a vector

    assert_true(MpakEntryMode.from_u32(MpakEntryMode.compressed.to_u32()) == MpakEntryMode.compressed)
    assert_true(VfsStatus.from_i32(VfsStatus.corrupt.to_i32()) == VfsStatus.corrupt)

    # Zero-unsafe .mpak Span roundtrip
    var out = List[UInt8](capacity=2048)
    for _ in range(2048):
        out.append(0)
    var w = MpakWriter.empty()
    assert_true(mpak_write_begin_span(w, Span(out), 8, _mock_alloc).is_ok())
    assert_true(mpak_write_add_span(w, String("a/hello.txt"), 8, MpakEntryMode.raw, String("hello malphas").as_bytes()).is_ok())
    var total: UInt64 = 0
    assert_true(mpak_write_finish_status(w, _mock_free, total).is_ok())
    var r = MpakReader.empty()
    var archive_span = Span(out)[0:Int(total)]
    assert_true(mpak_open_span(archive_span, r).is_ok())
    var slice = r.slice_span_hash(archive_span, vfs_fnv1a_64_span(_bytes("a/hello.txt")))
    assert_true(Bool(slice))
    assert_equal(len(slice.value()), 13)
    assert_equal(slice.value()[0], UInt8(ord("h")))
    assert_equal(slice.value()[12], UInt8(ord("s")))
    assert_true(not r.slice_span_hash(archive_span, vfs_fnv1a_64_span(_bytes("missing.bin"))))

    # Zero-unsafe .mscene Span roundtrip
    var schemas = List[MsceneSchemaEntry](capacity=1)
    schemas.append(_schema(64, 12, 5, 0x11223344, "Pos"))
    var payload = List[UInt8](capacity=64)
    for i in range(64):
        payload.append(UInt8((i * 7) & 0xFF))
    var scene_out = List[UInt8](capacity=512)
    for _ in range(512):
        scene_out.append(0)
    var written: UInt64 = 0
    assert_true(
        mscene_save_span(
            MsceneCamera.default(), MSCENE_SIRIUS_GUIDING, MSCENE_ENV_SKY_ENABLED,
            Span(schemas), Span(payload), Span(scene_out), written,
        ).is_ok()
    )
    var view = MsceneView.empty()
    var scene_span = Span(scene_out)[0:Int(written)]
    assert_true(mscene_load_span(scene_span, view).is_ok())
    assert_equal(_name(view.schema_at(0).value()), "Pos")
    assert_equal(view.payload_size, UInt64(64))
    assert_equal(_payload_byte(view, 5), UInt8(35))
    keep(scene_out)

    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    assert_equal(blk[unsafe_offset=2], blk[unsafe_offset=3])
    _tracker_end(blk)


def _bytes(text: StaticString) -> Span[UInt8, ImmAnyOrigin]:
    return text.as_bytes()


def _override(
    op: MsceneOverrideOp, prefab: StaticString, target: StaticString, schema_hash: UInt64, payload: StaticString,
    field_offset: UInt32 = 0,
) -> MscenePrefabOverride[ImmAnyOrigin]:
    return MscenePrefabOverride[ImmAnyOrigin](
        op, field_offset, vfs_fnv1a_64_span(_bytes(prefab)), vfs_fnv1a_64_span(_bytes(target)), schema_hash,
        _bytes(prefab), _bytes(target), _bytes(payload),
    )


def _nested_overrides() -> List[MscenePrefabOverride[ImmAnyOrigin]]:
    """A squad scene whose soldier prefab nests a rifle prefab, which nests a scope."""
    return [
        _override(MsceneOverrideOp.modify, "squad.mscene", "Squad", 0xA1, "pos0", 4),
        _override(MsceneOverrideOp.add, "rifle.mscene", "Squad/Soldier/Rifle", 0xB2, "ammo=30"),
        _override(MsceneOverrideOp.remove, "scope.mscene", "Squad/Soldier/Rifle/Scope", 0xC3, ""),
        _override(MsceneOverrideOp.modify, "rifle.mscene", "Squad/Soldier/Rifle", 0xB2, "12", 5),
    ]


def test_mscene_legacy_bytes_without_overrides() raises:
    # Dumped from the writer as of 9452a8e, before override sections: one schema, payload "ECS!".
    var legacy = List[UInt8](length=148, fill=0)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(legacy.unsafe_ptr()))
    var words: List[UInt32] = [
        0x4543534D, 0x3130454E, 1, 0, 0, 0x4019999A, 0x40A66666, 0, 0x3F3851EC, 0, 0, 0xBEA3D70A,
        0x40B00000, 0x42700000, 1, 1, 1, 0, 144, 0, 4, 0, 0, 0, 0x000C0040, 5, 0x11223344, 0, 0x00736F50,
    ]
    for i in range(len(words)):
        vfs_wr_u32_le(p, i * 4, words[i])
    vfs_wr_u32_le(p, 144, 0x21534345)
    vfs_wr_u64_le(p, 88, 0xE000FE5058599012)

    var view = MsceneView.empty()
    assert_true(mscene_load_span(Span(legacy), view).is_ok())
    assert_equal(_name(view.schema_at(0).value()), "Pos")
    assert_equal(_payload_byte(view, 3), UInt8(ord("!")))
    var table = MsceneOverrideTable(Span(legacy).as_imm(), 0)
    assert_true(mscene_load_overrides_span(Span(legacy).as_imm(), view, table).is_ok())
    assert_equal(table.count, UInt32(0))
    assert_true(not table.at(0))

    # Saving the same scene with no overrides reproduces the file, even if the caller passes the flag.
    var schemas = [_schema(64, 12, 5, 0x11223344, "Pos")]
    var saved = List[UInt8](length=148, fill=0xEE)
    var written: UInt64 = 0
    assert_true(mscene_save_span(
        MsceneCamera.default(), 1, 1, Span(schemas), _bytes("ECS!"), Span(saved), written, MSCENE_FLAG_PREFAB_OVERRIDES,
    ).is_ok())
    assert_equal(written, UInt64(148))
    for i in range(148):
        assert_equal(saved[i], legacy[i])


def test_mscene_prefab_override_roundtrip() raises:
    var records = _nested_overrides()
    var schemas = [_schema(64, 12, 5, 0xA1, "Pos")]
    for count in [1, 4]:
        var subset = Span(records)[0:count]
        var section = List[UInt8](length=Int(mscene_overrides_required_size(subset)), fill=0xEE)
        var section_bytes: UInt64 = 0
        assert_true(mscene_encode_overrides_span(subset, Span(section), section_bytes).is_ok())
        assert_equal(section_bytes, UInt64(len(section)))
        var scene = List[UInt8](length=Int(mscene_required_size(1, 4, section_bytes)), fill=0xEE)
        var written: UInt64 = 0
        assert_true(mscene_save_span(
            MsceneCamera.default(), 0, 0, Span(schemas), _bytes("ECS!"), Span(scene), written, overrides=Span(section).as_imm(),
        ).is_ok())
        assert_equal(written, UInt64(len(scene)))

        var file = Span(scene).as_imm()
        var view = MsceneView.empty()
        assert_true(mscene_load_span(file, view).is_ok())
        assert_equal(view.header.payload_offset % 16, UInt64(0))
        assert_equal(_payload_byte(view, 0), UInt8(ord("E")))
        var table = MsceneOverrideTable(file, 0)
        assert_true(mscene_load_overrides_span(file, view, table).is_ok())
        assert_equal(table.count, UInt32(count))
        for i in range(count):
            var got = table.at(UInt32(i)).value()
            var want = records[i]
            assert_true(got.op == want.op)
            assert_equal(got.field_offset, want.field_offset)
            assert_equal(got.prefab_hash, vfs_fnv1a_64_span(want.prefab_path))
            assert_equal(got.target_hash, vfs_fnv1a_64_span(want.target_path))
            assert_equal(got.schema_hash, want.schema_hash)
            assert_true(got.prefab_path == want.prefab_path and got.target_path == want.target_path)
            assert_true(got.payload == want.payload)
        assert_true(not table.at(UInt32(count)))
        if count == 4:
            var rifle = vfs_fnv1a_64_span(_bytes("Squad/Soldier/Rifle"))
            assert_equal(table.find(rifle, 0xB2).value(), UInt32(1))
            assert_equal(table.find(rifle, 0xB2, 2).value(), UInt32(3))
            assert_true(not table.find(rifle, 0xB2, 4))
            assert_true(not table.find(rifle, 0xA1))

        # Re-encoding the decoded records gives the same bytes.
        var decoded = [table.at(UInt32(i)).value() for i in range(count)]
        var again = List[UInt8](length=len(section), fill=0x11)
        assert_true(mscene_encode_overrides_span(Span(decoded), Span(again), section_bytes).is_ok())
        assert_true(Span(again) == Span(section))


def test_mscene_corrupt_override_rejection() raises:
    var records = _nested_overrides()
    var section = List[UInt8](length=Int(mscene_overrides_required_size(Span(records))), fill=0)
    var size: UInt64 = 0
    assert_true(mscene_encode_overrides_span(Span(records), Span(section), size).is_ok())
    for n in range(len(section)):
        var cut = Span(section)[0:n].as_imm()
        var table = MsceneOverrideTable(cut, 0)
        assert_true(mscene_open_overrides_span(cut, table) == VfsStatus.truncated)

    # (byte offset, u32 value, status). Records start at 16 and take 48 bytes each.
    var cases = [
        (0, UInt32(0), VfsStatus.bad_magic),
        (8, UInt32(MSCENE_MAX_OVERRIDES + 1), VfsStatus.overflow),
        (8, UInt32(3), VfsStatus.corrupt),
        (12, UInt32(0xFFFFFFFF), VfsStatus.truncated),
        (12, UInt32(0), VfsStatus.corrupt),
        (16, UInt32(0), VfsStatus.corrupt),            # unknown op
        (20, UInt32(0xFFFFFFFF), VfsStatus.overflow),  # field_offset + payload_size
        (24, UInt32(0), VfsStatus.corrupt),            # prefab hash
        (32, UInt32(0), VfsStatus.corrupt),            # target hash
        (48, UInt32(0xFFFFFFF0), VfsStatus.corrupt),   # data offset
        (52, UInt32(0), VfsStatus.corrupt),            # empty prefab path
        (52, UInt32(0xFFFFFFFF), VfsStatus.overflow),
        (56, UInt32(0xFFFFFFFF), VfsStatus.overflow),
        (60, UInt32(0xFFFF), VfsStatus.overflow),
        (68, UInt32(1), VfsStatus.corrupt),            # add with a field offset
        (156, UInt32(1), VfsStatus.corrupt),           # remove with a payload
        (len(section) - 4, UInt32(0x01000000), VfsStatus.corrupt),  # padding
    ]
    for case_ in cases:
        var bad = section.copy()
        assert_true(vfs_wr_u32_span(Span(bad), case_[0], case_[1]))
        var bytes = Span(bad).as_imm()
        var table = MsceneOverrideTable(bytes, 9)
        assert_true(mscene_open_overrides_span(bytes, table) == case_[2], String("offset ", case_[0]))
        assert_equal(table.count, UInt32(0))
        # The writer refuses the same section.
        var scene = List[UInt8](length=1024, fill=0)
        var rejected: UInt64 = 0
        assert_true(mscene_save_span(
            MsceneCamera.default(), 0, 0, Span[MsceneSchemaEntry, ImmAnyOrigin](), _bytes("ECS!"), Span(scene), rejected,
            overrides=bytes,
        ) == case_[2])
        assert_equal(rejected, UInt64(0))

    # A scene file with a valid checksum over a damaged section fails only when overrides are opened.
    var scene = List[UInt8](length=1024, fill=0)
    var written: UInt64 = 0
    assert_true(mscene_save_span(
        MsceneCamera.default(), 0, 0, Span[MsceneSchemaEntry, ImmAnyOrigin](), _bytes("ECS!"), Span(scene), written,
        overrides=Span(section).as_imm(),
    ).is_ok())
    scene[96 + 16] = 9
    var view = MsceneView.empty()
    assert_true(mscene_load_span(Span(scene)[0:Int(written)], view) == VfsStatus.corrupt)
    _ = vfs_wr_u64_span(Span(scene), 88, vfs_fnv1a_64_span(Span(scene)[96:Int(written)].as_imm()))
    var file = Span(scene)[0:Int(written)].as_imm()
    assert_true(mscene_load_span(file, view).is_ok())
    var table = MsceneOverrideTable(file, 0)
    assert_true(mscene_load_overrides_span(file, view, table) == VfsStatus.corrupt)
    assert_true(mscene_load_overrides_span(file[0:100], view, table) == VfsStatus.truncated)

    # Crafted headers must not invert the override slice or overflow schema_count.
    var bad_schema_view = view
    bad_schema_view.header.schema_count = MSCENE_MAX_SCHEMAS + 1
    assert_true(mscene_load_overrides_span(file, bad_schema_view, table) == VfsStatus.corrupt)
    assert_equal(table.count, UInt32(0))
    var bad_offset_view = view
    bad_offset_view.header.schema_count = 1
    bad_offset_view.header.payload_offset = 100
    assert_true(mscene_load_overrides_span(file, bad_offset_view, table) == VfsStatus.corrupt)
    assert_equal(table.count, UInt32(0))

    var small = List[UInt8](length=len(section) - 1, fill=0)
    assert_true(mscene_encode_overrides_span(Span(records), Span(small), size) == VfsStatus.capacity)
    assert_equal(size, UInt64(0))


def _field(comp: UInt32, index: Int, name: StaticString, offset: Int, size: Int, dtype: UInt8) -> List[UInt8]:
    """A record of the field table, as `ecs.registry.FieldDesc` lays it out."""
    var out = List[UInt8](length=48, fill=0)
    var bytes = name.as_bytes()
    _ = vfs_wr_u64_span(Span(out), 0, vfs_fnv1a_64_span(bytes))
    for i in range(len(bytes)):
        out[8 + i] = bytes[i]
    _ = vfs_wr_u32_span(Span(out), 32, UInt32(offset | size << 16))
    out[36] = UInt8(min(size, 8))
    out[38] = dtype
    out[39] = UInt8(len(bytes))
    _ = vfs_wr_u32_span(Span(out), 40, UInt32(index << 16))
    _ = vfs_wr_u32_span(Span(out), 44, comp)
    return out^


def _fields_scene(fields: List[UInt8], payload: Span[UInt8, ImmAnyOrigin]) raises -> List[UInt8]:
    var schemas = [_schema(64, 16, 5, 0xA1, "Health"), _schema(70, 4, 5, 0xB2, "Ammo")]
    var file = List[UInt8](length=2048, fill=0xEE)
    var written: UInt64 = 0
    assert_true(mscene_save_span(MsceneCamera.default(), 1, 1, Span(schemas), payload, Span(file), written).is_ok())
    var out = file.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    mscene_append_fields(out, Span(fields).as_imm(), written)
    file.resize(Int(written), 0)
    return file^


def _load(file: List[UInt8], mut view: MsceneView) -> Int32:
    return mscene_load(file.unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), UInt64(len(file)), view)


def _sealed(file: List[UInt8], at: Int, value: UInt32) -> List[UInt8]:
    """The file with four other bytes, and with both checksums right."""
    var out = file.copy()
    _ = vfs_wr_u32_span(Span(out), at, value)
    var end = Int(vfs_rd_u64_span(Span(file), 72).value() + vfs_rd_u64_span(Span(file), 80).value())
    _ = vfs_wr_u64_span(Span(out), 88, vfs_fnv1a_64_span(Span(out)[96:end].as_imm()))
    var covered = out.copy()
    covered.resize(96, 0)
    covered.extend(Span(out)[(end + 7) & ~7 : len(out) - 8])
    _ = vfs_wr_u64_span(Span(out), len(out) - 8, vfs_fnv1a_64_span(Span(covered).as_imm()))
    return out^


def test_mscene_field_table() raises:
    var fields = List[UInt8]()
    fields.extend(_field(64, 0, "points", 0, 4, 1))
    fields.extend(_field(64, 1, "lives", 8, 8, 5))
    fields.extend(_field(70, 0, "count", 0, 4, 4))
    # A payload that starts like an ECS snapshot, of 37 bytes so that padding follows it.
    var payload = List[UInt8](length=37, fill=0)
    _ = vfs_wr_u64_span(Span(payload), 0, 0x4D414C50534E4150)
    _ = vfs_wr_u32_span(Span(payload), 8, 2)
    var good = _fields_scene(fields, Span(payload).as_imm())
    var view = MsceneView.empty()
    assert_equal(_load(good, view), VFS_OK)
    assert_equal(view.header.flags, MSCENE_FLAG_FIELD_TABLE)
    assert_equal(view.header.field_count, UInt32(3))
    var table_at = Int(view.fields_ptr - view.base_ptr)
    assert_equal(table_at, (Int(view.header.payload_offset) + 37 + 7) & ~7)
    assert_equal(len(good), table_at + 3 * 48 + 8)
    assert_true(Span(good)[table_at : table_at + 144] == Span(fields))
    var none = _fields_scene(List[UInt8](), _bytes("ECS!"))
    assert_equal(_load(none, view), VFS_OK)
    assert_equal(view.header.field_count, UInt32(0))

    # No single bit can change without an error.
    for bit in range(len(good) * 8):
        var bad = good.copy()
        bad[bit >> 3] ^= UInt8(1) << UInt8(bit & 7)
        assert_true(_load(bad, view) != VFS_OK, String("bit ", bit))

    var payload_at = 192
    # (byte offset, u32 value, code). The checksums are right, so each row reaches its own check.
    var cases: List[Tuple[Int, UInt32, Int32]] = [
        (0, UInt32(0), VFS_ERR_MAGIC), (8, UInt32(0), VFS_ERR_CORRUPT), (8, UInt32(65536), VFS_ERR_CORRUPT), (8, UInt32(2), VFS_ERR_VERSION),
        (8, UInt32(65535), VFS_ERR_VERSION), (12, UInt32(10), VFS_ERR_VERSION), (12, UInt32(0), VFS_ERR_CORRUPT), (12, UInt32(65538), VFS_OK),
        (64, UInt32(257), VFS_ERR_CORRUPT), (68, UInt32(1025), VFS_ERR_CORRUPT), (68, UInt32(4), VFS_ERR_TRUNCATED), (68, UInt32(2), VFS_ERR_CORRUPT),
        (72, UInt32(100), VFS_ERR_CORRUPT), (72, UInt32(4096), VFS_ERR_TRUNCATED), (80, UInt32(4096), VFS_ERR_TRUNCATED),
        (payload_at + 8, UInt32(3), VFS_ERR_VERSION), (payload_at + 24, UInt32(64), VFS_ERR_VERSION), (payload_at + 37 - 1, UInt32(0x100), VFS_ERR_CORRUPT),
        (table_at + 32, UInt32(0x40002), VFS_ERR_CORRUPT),      # offset 2 is not a multiple of 4
        (table_at + 32, UInt32(0x20000), VFS_ERR_CORRUPT),      # a Float32 of 2 bytes
        (table_at + 36, UInt32(0x06010003), VFS_ERR_CORRUPT),   # alignment 3
        (table_at + 36, UInt32(0x060D0004), VFS_ERR_CORRUPT),   # unknown dtype
        (table_at + 36, UInt32(0x19010004), VFS_ERR_CORRUPT),   # 25 name bytes
        (table_at + 36, UInt32(0x05010004), VFS_ERR_CORRUPT),   # a name byte in the padding
        (table_at + 8, UInt32(0x6E696F22), VFS_ERR_CORRUPT),    # a quote in the name
        (table_at + 40, UInt32(0x10000), VFS_ERR_CORRUPT),      # leaf index
        (table_at + 44, UInt32(7), VFS_ERR_CORRUPT), (table_at + 44, UInt32(65), VFS_ERR_CORRUPT), (table_at + 44, UInt32(70), VFS_ERR_CORRUPT),
        (table_at + 48 + 32, UInt32(0x80000), VFS_ERR_CORRUPT), # overlaps `points`
        (table_at + 96 + 32, UInt32(0x40004), VFS_ERR_CORRUPT), # past the end of `Ammo`
    ]
    for case_ in cases:
        assert_equal(_load(_sealed(good, case_[0], case_[1]), view), case_[2], String("offset ", case_[0], " value ", case_[1]))
    var twice = List[UInt8]()
    twice.extend(_field(64, 0, "points", 0, 4, 1))
    twice.extend(_field(64, 1, "points", 4, 4, 1))
    assert_equal(_load(_fields_scene(twice, _bytes("ECS!")), view), VFS_ERR_CORRUPT)

    # What a log line needs of a newer file.
    assert_equal(_load(_sealed(good, 12, 10), view), VFS_ERR_VERSION)
    assert_equal(view.header.flags, UInt32(10))
    assert_equal(_load(_sealed(good, payload_at + 8, 3), view), VFS_ERR_VERSION)
    assert_equal(view.snapshot_version, UInt32(3))

    # Every shorter file is cut, and a longer one is damaged. So is a file without a table but with its count or flags.
    for n in range(8, len(good)):
        var cut = good.copy()
        cut.resize(n, 0)
        assert_equal(_load(cut, view), VFS_ERR_TRUNCATED, String("length ", n))
    var longer = good.copy()
    longer.append(0)
    assert_equal(_load(longer, view), VFS_ERR_CORRUPT)
    var plain = good.copy()
    plain.resize(payload_at + 37, 0)
    _ = vfs_wr_u32_span(Span(plain), 12, 0)
    assert_equal(_load(plain, view), VFS_ERR_CORRUPT)
    _ = vfs_wr_u32_span(Span(plain), 68, 0)
    assert_equal(_load(plain, view), VFS_OK)
    for flag in [UInt32(4), UInt32(65536)]:
        _ = vfs_wr_u32_span(Span(plain), 12, flag)
        assert_equal(_load(plain, view), VFS_ERR_CORRUPT)

    # Only overrides go between the schemas and the payload, in blocks of 16 bytes. The checksum covers the gap.
    var gaps: List[Tuple[Int, UInt32, Int32]] = [
        (0, UInt32(0), VFS_OK), (16, UInt32(0), VFS_ERR_CORRUPT), (8, UInt32(1), VFS_ERR_CORRUPT), (16, UInt32(1), VFS_OK),
    ]
    for case_ in gaps:
        var file = plain.copy()
        file.resize(payload_at + case_[0], 0)
        for i in range(payload_at, len(file)): file[i] = 0
        file.extend(Span(plain)[payload_at:])
        _ = vfs_wr_u32_span(Span(file), 12, case_[1])
        _ = vfs_wr_u64_span(Span(file), 72, UInt64(payload_at + case_[0]))
        _ = vfs_wr_u64_span(Span(file), 88, vfs_fnv1a_64_span(Span(file)[96:].as_imm()))
        assert_equal(_load(file, view), case_[2], String("gap ", case_[0], " flags ", case_[1]))


def test_mscene_load_io_errors() raises:
    var blk = _tracker_begin()
    var file = List[UInt8](length=4096, fill=0)
    blk[unsafe_offset=4] = UInt64(Int(file.unsafe_ptr()))
    blk[unsafe_offset=5] = 4096
    var path = StaticString("main.mscene").unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin]()
    var view = MsceneView.empty()
    var ptr: UInt64 = 0
    var size: UInt64 = 0
    blk[unsafe_offset=6] = 4000
    assert_equal(mscene_load_io(_mock_read, _mock_alloc, _mock_free, path, 1024, view, ptr, size), VFS_ERR_OVERFLOW)
    assert_equal(mscene_load_io(_missing, _mock_alloc, _mock_free, path, 1024, view, ptr, size), VFS_ERR_IO)
    assert_equal(blk[unsafe_offset=0], UInt64(0))
    # The limit of a scene does not decide how much a small file takes. These zeros are none.
    assert_true(mscene_load_io(_mock_read, _mock_alloc, _mock_free, path, 1 << 26, view, ptr, size) != VFS_OK)
    assert_equal((blk[unsafe_offset=0], blk[unsafe_offset=2]), (UInt64(1), UInt64(4096)))
    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    keep(file)
    _tracker_end(blk)


def _missing(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[MutUntrackedOrigin], cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    return -1


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
