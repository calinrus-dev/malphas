# `malphas_vfs` (`packages/vfs`)

Standalone freestanding Mojo 1.3.0 virtual file system, MPAK archive reader/writer, `.mscene` binary scene codec, and typed asset handle registry. Layer 0 package with zero internal dependencies.

## Quick Start

```mojo
from vfs import MpakReader, MpakWriter, VfsStatus, mpak_open_span, vfs_fnv1a_64_span

var key = vfs_fnv1a_64_span("meshes/hero.mesh".as_bytes())
```

## Main Exports

- Binary spans and hashing: `vfs_fnv1a_64_span`, `vfs_rd_u16_span`, `vfs_rd_u32_span`, `vfs_rd_u64_span`, `vfs_wr_u16_span`, `vfs_wr_u32_span`, `vfs_wr_u64_span`, `VfsStatus`, `AssetKind`, `MpakEntryMode`.
- MPAK archives: `MpakHeader`, `MpakTocEntry`, `MpakReader`, `MpakWriter`, `MpakSlice`, `mpak_open_span`, `mpak_find`, `mpak_find_hash`, `mpak_read_slice`, `mpak_write_begin_span`, `mpak_write_add_span`, `mpak_write_finish_status`.
- Binary scenes and prefab overrides: `MsceneHeader`, `MsceneView`, `MsceneCamera`, `MsceneSchemaEntry`, `MsceneOverrideTable`, `MscenePrefabOverride`, `mscene_save_span`, `mscene_load_span`, `mscene_encode_overrides_span`, `mscene_load_overrides_span`.
- Asset tracking: `AssetRegistry`, `AssetHandle`, `AssetSlot`, `AssetServer`, `TypedAssetHandle`, `AnyAssetHandle`, `AssetEvent`, `LoadState`.

## Test and Build

```bash
pixi run test-standalone
```

Runs `tests/test_vfs_standalone.mojo`, `tests/test_vfs_asset_server.mojo`, and `tests/test_vfs_pak_stream.mojo` in isolation.

## Limits

- Performs no direct OS file I/O; file reads and writes are supplied by caller buffers or I/O callbacks (`VfsReadFn`, `VfsWriteFn`).
- `AssetServer` is tested standalone and does not yet replace the Workbench asset catalog at runtime.
