## vfs and animation: AssetRegistry and XPBD cloth are gone

No engine module or sample used either one. `vfs` drops `AssetRegistry`, `AssetHandle`, `AssetSlot`, `INVALID_ASSET_HANDLE`, `ASSET_FLAG_*` and the `asset_*` functions. `AssetKind` and `ASSET_KIND_*` stay.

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

After: keep the handles, the payload addresses and the file times in the project. `vfs` has no replacement.

`animation` drops `step_cloth_xpbd`, `ClothMesh`, `ClothParticle`, `ClothConstraint`, `ClothCollider`, `ClothConfig` and `CLOTH_*`, with no replacement. A project that uses them can copy `packages/animation/cloth.mojo` from `v0.2.1`. That file imports only `std.math` and `math.vec`.

Two internal modules moved to the benchmark harness, `physics.spatial` to `bench/malphas/spatial.mojo` and `animation.rig_pool` to `bench/malphas/rig_pool.mojo`. `runtime/workbench/export_profiles.mojo`, which no command used, is deleted.
