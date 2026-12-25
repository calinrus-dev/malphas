from std.testing import assert_equal, assert_false, assert_true, TestSuite
from vfs import (
    ASSET_KIND_MATERIAL, ASSET_KIND_MESH, AnyAssetHandle, AssetEvent, AssetEventKind, AssetKind,
    AssetServer, LoadState, TypedAssetHandle, VfsStatus,
)

comptime MESH: UInt32 = UInt32(ASSET_KIND_MESH)
comptime MATERIAL: UInt32 = UInt32(ASSET_KIND_MATERIAL)
comptime SmallServer = AssetServer[4, 4, 16]


def _load_ready(mut server: SmallServer, path: UInt64, kind: AssetKind) raises -> AnyAssetHandle:
    var h = server.load(path, kind)
    assert_true(server.pop_pending_load().value().handle == h)
    assert_true(server.complete_load(h, path * 10, 64).is_ok())
    return h


def _expect_event(mut server: SmallServer, kind: AssetEventKind, h: AnyAssetHandle, source: AnyAssetHandle) raises:
    var ev = server.pop_event().value()
    assert_true(ev.kind == kind)
    assert_true(ev.handle == h)
    assert_true(ev.source == source)


def test_dedup_refcount_and_stale_handles() raises:
    var server = SmallServer()
    var a = server.load_typed[MESH](11)
    var b = server.load_typed[MESH](11)
    assert_true(a == b)
    assert_equal(server.queue_count, 1)
    assert_true(server.clone_handle(a) == a)
    assert_equal(server.info(a).value().refcount, 3)
    assert_true(server.load(11, AssetKind.texture).is_null())
    assert_true(server.load(0, AssetKind.mesh).is_null())
    assert_true(server.load(12, AssetKind.none).is_null())

    for _ in range(3):
        assert_equal(server.gc_unreferenced(), 0)
        assert_true(server.release_handle(a).is_ok())
    assert_true(server.release_handle(a) == VfsStatus.stale_handle)
    assert_true(server.is_valid(a))
    assert_true(server.load_typed[MESH](11) == a)
    assert_true(server.release_handle(a).is_ok())
    assert_equal(server.gc_unreferenced(), 1)

    var reused = server.load_typed[MESH](11)
    assert_equal(reused.slot, a.slot)
    assert_false(server.is_valid(a))
    assert_true(server.is_valid(reused))
    assert_true(server.clone_handle(a).is_null())
    assert_true(server.release_handle(a) == VfsStatus.stale_handle)
    assert_true(server.state(a) == LoadState.unloaded)
    assert_false(Bool(server.info(a)))
    assert_equal(server.info(reused).value().refcount, 1)
    # The first request's queue entry now serves the reused slot, once.
    assert_true(server.pop_pending_load().value().handle == reused.erase())
    assert_false(Bool(server.pop_pending_load()))


def test_typed_handles_narrow_by_kind() raises:
    var server = SmallServer()
    var h = server.load(5, AssetKind.material)
    assert_true(h.typed[MATERIAL]().value().erase() == h)
    assert_false(Bool(h.typed[MESH]()))
    assert_false(server.is_valid(TypedAssetHandle[MESH](h.slot, h.generation, AssetKind.mesh)))
    assert_false(server.is_valid(AnyAssetHandle(99, 1, AssetKind.mesh)))
    assert_false(server.is_valid(AnyAssetHandle.invalid()))


def test_capacity_and_generation_wrap() raises:
    var server = SmallServer()
    var last = AnyAssetHandle.invalid()
    for i in range(4):
        last = server.load(UInt64(i + 1), AssetKind.raw)
        assert_true(server.is_valid(last))
    assert_true(server.load(5, AssetKind.raw).is_null())
    server.slots[Int(last.slot)].generation = 0xFFFFFFFF
    last.generation = 0xFFFFFFFF
    assert_true(server.release_handle(last).is_ok())
    assert_equal(server.gc_unreferenced(), 1)
    assert_false(server.is_valid(last))
    assert_true(server.load(5, AssetKind.raw).is_null())


def test_async_queue_roundtrip() raises:
    var server = SmallServer()
    var good = server.load(1, AssetKind.mesh)
    var bad = server.load(2, AssetKind.texture)
    assert_true(server.state(good) == LoadState.queued)
    assert_true(server.complete_load(good, 7, 7) == VfsStatus.stale_handle)

    var first = server.pop_pending_load().value()
    var second = server.pop_pending_load().value()
    assert_false(Bool(server.pop_pending_load()))
    assert_true(first.handle == good and second.handle == bad)
    assert_equal(first.path_hash, 1)
    assert_true(server.state(good) == LoadState.loading and server.state(good).is_pending())

    # Workers may finish out of order.
    assert_true(server.fail_load(bad, -11).is_ok())
    assert_true(server.complete_load(good, 0xABC, 4096).is_ok())
    assert_true(server.complete_load(good, 0xDEF, 1) == VfsStatus.stale_handle)
    assert_true(server.fail_load(bad, -1) == VfsStatus.stale_handle)
    var info = server.info(good).value()
    assert_true(info.state == LoadState.ready and info.has_payload)
    assert_equal(info.payload_hash, 0xABC)
    assert_equal(info.byte_size, 4096)
    assert_true(server.state(bad) == LoadState.failed)
    assert_equal(server.info(bad).value().err_code, -11)
    _expect_event(server, AssetEventKind.failed, bad, bad)
    _expect_event(server, AssetEventKind.loaded, good, good)

    assert_true(server.load(2, AssetKind.texture) == bad)
    assert_false(Bool(server.pop_pending_load()))
    assert_equal(server.mark_path_changed(2).value(), 0)
    assert_true(server.pop_pending_load().value().handle == bad)
    assert_true(server.complete_load(bad, 1, 1).is_ok())
    assert_equal(server.info(bad).value().err_code, 0)
    _expect_event(server, AssetEventKind.loaded, bad, bad)


def test_unload_while_queued_or_loading() raises:
    var server = SmallServer()
    var loading = server.load(1, AssetKind.mesh)
    _ = server.pop_pending_load()
    var queued = server.load(2, AssetKind.mesh)
    _ = server.release_handle(loading)
    _ = server.release_handle(queued)
    assert_equal(server.gc_unreferenced(), 2)
    assert_false(Bool(server.pop_pending_load()))
    var replacement = server.load(3, AssetKind.mesh)
    _ = server.load(4, AssetKind.mesh)
    assert_true(server.complete_load(loading, 1, 1) == VfsStatus.stale_handle)
    assert_true(server.state(replacement) == LoadState.queued)


def test_change_during_load_discards_result() raises:
    var server = SmallServer()
    var h = server.load(1, AssetKind.mesh)
    for failed_result in [False, True]:
        _ = server.pop_pending_load()
        _ = server.mark_path_changed(1)
        assert_true(server.state(h) == LoadState.loading)
        var status = server.fail_load(h, -1) if failed_result else server.complete_load(h, 1, 1)
        assert_true(status == VfsStatus.stale_handle)
        assert_true(server.state(h) == LoadState.queued)
    assert_false(Bool(server.pop_event()))
    assert_equal(server.pop_pending_load().value().revision, 3)
    assert_true(server.complete_load(h, 2, 2).is_ok())
    _expect_event(server, AssetEventKind.loaded, h, h)


def test_transitive_hot_reload() raises:
    var server = SmallServer()
    var mesh = _load_ready(server, 1, AssetKind.mesh)
    var material = _load_ready(server, 2, AssetKind.material)
    var prefab = _load_ready(server, 3, AssetKind.scene)
    var pending = server.load(4, AssetKind.scene)
    assert_true(server.add_dependency(material, mesh).is_ok())
    assert_true(server.add_dependency(material, mesh).is_ok())
    assert_equal(server.edge_count, 1)
    assert_true(server.add_dependency(prefab, material).is_ok())
    assert_true(server.add_dependency(pending, mesh).is_ok())
    while server.pop_event():
        pass

    assert_false(Bool(server.mark_path_changed(99)))
    assert_equal(server.mark_path_changed(1).value(), 3)
    assert_equal(server.info(mesh).value().revision, 2)
    assert_equal(server.info(mesh).value().payload_hash, 10)
    assert_false(server.info(mesh).value().dirty)
    assert_true(server.info(material).value().dirty)
    assert_true(server.info(prefab).value().dirty)
    assert_true(server.state(prefab) == LoadState.ready)
    assert_false(Bool(server.pop_event()))

    _ = server.pop_pending_load()
    assert_true(server.pop_pending_load().value().handle == mesh)
    assert_true(server.complete_load(mesh, 77, 128).is_ok())
    _expect_event(server, AssetEventKind.reloaded, mesh, mesh)
    _expect_event(server, AssetEventKind.reloaded, material, mesh)
    _expect_event(server, AssetEventKind.reloaded, prefab, mesh)
    assert_false(Bool(server.pop_event()))
    assert_true(server.clear_dirty(prefab).is_ok())
    assert_false(server.info(prefab).value().dirty)

    # Unloading the middle asset removes both of its edges.
    _ = server.release_handle(material)
    assert_equal(server.gc_unreferenced(), 1)
    assert_equal(server.edge_count, 1)
    assert_equal(server.mark_path_changed(1).value(), 1)
    assert_true(server.add_dependency(material, mesh) == VfsStatus.stale_handle)


def test_dependency_cycles_and_edge_capacity() raises:
    var server = SmallServer()
    var a = _load_ready(server, 1, AssetKind.material)
    var b = _load_ready(server, 2, AssetKind.material)
    var c = _load_ready(server, 3, AssetKind.material)
    assert_true(server.add_dependency(a, b).is_ok())
    assert_true(server.add_dependency(b, a).is_ok())
    assert_true(server.add_dependency(a, a).is_ok())
    assert_equal(server.mark_path_changed(1).value(), 1)
    assert_false(server.info(a).value().dirty)
    assert_true(server.info(b).value().dirty)
    assert_equal(server.mark_path_changed(2).value(), 1)
    assert_true(server.add_dependency(c, a).is_ok())
    assert_true(server.add_dependency(c, b) == VfsStatus.capacity)


def test_event_order_and_overflow() raises:
    var server = AssetServer[8, 1, 3]()
    for i in range(5):
        var h = server.load(UInt64(i + 1), AssetKind.raw)
        _ = server.pop_pending_load()
        _ = server.complete_load(h, 0, 0)
    assert_equal(server.dropped_events, 2)
    var out = [AssetEvent.empty(), AssetEvent.empty()]
    assert_equal(server.drain_events(Span(out)), 2)
    assert_equal(out[0].path_hash, 3)
    assert_equal(out[1].path_hash, 4)
    assert_equal(server.drain_events(Span(out)), 1)
    assert_equal(out[0].path_hash, 5)
    assert_equal(server.drain_events(Span(out)), 0)


def test_path_index_survives_churn() raises:
    var server = AssetServer[32, 1, 1]()
    var held = List[AnyAssetHandle]()
    for _ in range(48):
        held.append(AnyAssetHandle.invalid())
    var rng: UInt64 = 1
    for _ in range(4000):
        rng = rng * 6364136223846793005 + 1442695040888963407
        var key = Int((rng >> 33) % 48)
        if held[key].is_null():
            var full = server.live_count == 32
            held[key] = server.load(UInt64(key + 1), AssetKind.raw)
            assert_equal(held[key].is_null(), full)
        else:
            assert_true(server.release_handle(held[key]).is_ok())
            assert_equal(server.gc_unreferenced(), 1)
            assert_false(server.is_valid(held[key]))
            held[key] = AnyAssetHandle.invalid()
        for k in range(48):
            var slot = server.path_index[server._probe(UInt64(k + 1))]
            assert_equal(slot, 0 if held[k].is_null() else held[k].slot + 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
