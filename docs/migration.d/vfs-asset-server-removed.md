## vfs: AssetServer and PakStreamCache are gone

No product loaded anything through them. The package drops `vfs.asset_server` (`AssetServer`, `TypedAssetHandle`, `AnyAssetHandle`, `ASSET_TAG_ANY`, `AssetEvent`, `AssetEventKind`, `AssetInfo`, `LoadState`, `PendingLoad`) and `vfs.pak_stream` (`PakStreamCache` and the `Stream*` types of that file). A project that uses them has to change.

Before:

```mojo
var server = AssetServer[64]()
var h = server.load(vfs_fnv1a_64_span(path.as_bytes()), AssetKind.texture)
```

After:

```mojo
var slice = MpakSlice.empty()
var rc = mpak_read_slice(reader, path, slice)  # Bytes of an entry in an open MPAK archive
```

A project that needs either type can copy `packages/vfs/asset_server.mojo` or `packages/vfs/pak_stream.mojo` from `v0.2.1`. `AssetKind`, the C ABI and `StreamTable` do not change. The schema hash of the Player changes, so restart a running Player instead of reloading its core.
