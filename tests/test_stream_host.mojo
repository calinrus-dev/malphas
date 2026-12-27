"""Verify the async streaming host bridge wired through AssetServer and PakStreamCache."""

from std.ffi import external_call
from std.memory import OpaquePointer
from std.os import remove
from std.testing import assert_equal, assert_true
from abi.host import (
    HostIoTable, MALPHAS_ABI_VERSION, STREAM_BACKEND_NONE,
    StreamCompletion, StreamReadDesc, verify_abi_sizes,
)
from vfs.archive import VfsStatus
from vfs.asset_server import AssetEventKind, AssetServer, LoadState
from vfs.handles import AssetKind
from vfs.pak_stream import PakStreamCache, StreamCacheStatus, StreamPageHandle, StreamPageKey


def _noop_read(
    path: Pointer[UInt8, ImmAnyOrigin],
    dst: OpaquePointer[MutUntrackedOrigin],
    max_bytes: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    out_size[] = 0
    return -1


def _noop_write(
    path: Pointer[UInt8, ImmAnyOrigin],
    data: OpaquePointer[ImmAnyOrigin],
    size_bytes: UInt64,
    flags: UInt32,
) abi("C") -> Int32:
    return -1


def main() raises:
    verify_abi_sizes()
    assert_equal(MALPHAS_ABI_VERSION, UInt32(3))

    var path_str = String("build/test_stream_fixture.bin")
    var path_c = path_str + "\0"
    var path_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path_c.as_bytes().unsafe_ptr()))
    var payload = List[UInt8](capacity=256)
    for i in range(256):
        payload.append(UInt8((i * 37 + 11) & 0xFF))
    with open(path_str, "w") as f:
        f.write_bytes(payload)

    var io = HostIoTable(_noop_read, _noop_write, 0, 0, 0)
    var io_ptr = Int(Pointer(to=io))
    var stream_host = external_call["pal_stream_attach", Int](io_ptr)
    assert_true(stream_host != 0)
    assert_true(io.stream_table_ptr != 0)

    var maybe_tbl = io.stream_table()
    assert_true(Bool(maybe_tbl))
    var tbl = maybe_tbl.value()
    assert_equal(tbl.ring_depth, UInt32(16))
    assert_true(tbl.backend_kind != STREAM_BACKEND_NONE)

    # 1. Drive AssetServer pending load over pal_stream.
    var server = AssetServer[16, 32, 16]()
    var h = server.load(0xA11CE001, AssetKind.raw)
    assert_true(not h.is_null())
    var req = server.pop_pending_load()
    assert_true(Bool(req))

    var asset_buf = List[UInt8](length=256, fill=0)
    var desc0 = StreamReadDesc(
        UInt64(Int(path_ptr)),
        asset_buf.unsafe_ptr().unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](),
        0, 256, 0x101,
    )
    assert_equal(tbl.submit(desc0), Int32(0))
    var comps = Array[StreamCompletion, 4](fill=StreamCompletion.empty())
    var n0 = tbl.poll(Span(comps))
    if n0 == 0:
        n0 = tbl.wait(Span(comps))
    assert_equal(n0, UInt32(1))
    assert_equal(comps[0].status, Int32(0))
    assert_equal(comps[0].bytes_read, UInt64(256))
    assert_equal(comps[0].user_tag, UInt64(0x101))
    assert_true(server.complete_load(req.value().handle, 0xBEEF, comps[0].bytes_read) == VfsStatus.ok)
    assert_true(server.state(h) == LoadState.ready)
    var ev = server.pop_event()
    assert_true(Bool(ev) and ev.value().kind == AssetEventKind.loaded)
    for i in range(256):
        assert_equal(asset_buf[i], payload[i])

    # 2. Drive PakStreamCache page miss over pal_stream.
    var cache = PakStreamCache[8](1024)
    var page_h = StreamPageHandle.invalid()
    assert_true(cache.request_page(StreamPageKey(1, 0), 128, page_h) == StreamCacheStatus.pending)
    var io_req = cache.pop_io_request()
    assert_true(Bool(io_req))

    var page_buf = List[UInt8](length=128, fill=0)
    var desc1 = StreamReadDesc(
        UInt64(Int(path_ptr)),
        page_buf.unsafe_ptr().unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](),
        64, 128, 0x202,
    )
    assert_equal(tbl.submit(desc1), Int32(0))
    var n1 = tbl.poll(Span(comps))
    if n1 == 0:
        n1 = tbl.wait(Span(comps))
    assert_equal(n1, UInt32(1))
    assert_equal(comps[0].status, Int32(0))
    assert_equal(comps[0].bytes_read, UInt64(128))
    assert_equal(comps[0].user_tag, UInt64(0x202))
    assert_true(cache.complete_page_io(io_req.value().handle, comps[0].bytes_read) == StreamCacheStatus.ok)
    assert_true(cache.pin(page_h) == StreamCacheStatus.ok)
    for i in range(128):
        assert_equal(page_buf[i], payload[64 + i])
    assert_true(cache.unpin(page_h) == StreamCacheStatus.ok)

    remove(path_str)
    external_call["pal_stream_detach", NoneType](stream_host)
    print("PASS STREAM HOST | ABI=", MALPHAS_ABI_VERSION, " backend=", tbl.backend_kind, " AssetServer+PakStreamCache ok", sep="")
