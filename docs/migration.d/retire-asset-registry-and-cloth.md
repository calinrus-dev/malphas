## vfs and animation: AssetRegistry and XPBD cloth are gone

No engine module or sample used either one. `vfs` drops `AssetRegistry`, `AssetHandle`, `AssetSlot`, `INVALID_ASSET_HANDLE`, `ASSET_FLAG_*` and the `asset_*` functions. `AssetServer` covers the same ground with inline storage, so it needs no allocator and no destroy call. `AssetKind` and `ASSET_KIND_*` stay.

Before:

```mojo
var reg = AssetRegistry.empty()
_ = asset_reg_init(reg, alloc_fn, 64)
var h = asset_register(reg, path_hash, ASSET_KIND_TEXTURE, data_ptr, data_size, mtime_ns)
if asset_needs_reload(reg, h, observed_mtime_ns):
    _ = asset_mark_reloaded(reg, h, new_ptr, new_size, observed_mtime_ns)
var evicted: UInt64 = 0
_ = asset_release(reg, h, evicted)
asset_reg_destroy(reg, free_fn)
```

After:

```mojo
var server = AssetServer[64]()
var h = server.load(path_hash, AssetKind.texture)
var request = server.pop_pending_load()  # Read the file, then report
_ = server.complete_load(h, payload_hash, data_size)
_ = server.mark_path_changed(path_hash)  # Queues the reload
_ = server.release_handle(h)
_ = server.gc_unreferenced()  # Emits `unloaded`, after which the payload can go
```

The server keeps the hash and the size of a payload, never its address. The caller owns the bytes and compares file times itself. `capacity` must be a power of two.

`animation` drops `step_cloth_xpbd`, `ClothMesh`, `ClothParticle`, `ClothConstraint`, `ClothCollider`, `ClothConfig` and `CLOTH_*`, with no replacement. A project that uses them can copy `packages/animation/cloth.mojo` from `v0.2.1`. That file imports only `std.math` and `math.vec`.

Two internal modules moved to the benchmark harness, `physics.spatial` to `bench/malphas/spatial.mojo` and `animation.rig_pool` to `bench/malphas/rig_pool.mojo`. `runtime/workbench/export_profiles.mojo`, which no command used, is deleted.
