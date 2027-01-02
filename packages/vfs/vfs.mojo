# Standalone Malphas Virtual File System (`malphas_vfs`) Public Facade.
# Zero dependencies on abi, math, ecs, rhi, sirius, ui, editor, or pal.

from vfs.archive import (
    VfsAllocFn, VfsFreeFn, VfsReadFn, VfsWriteFn,
    VFS_OK, VFS_ERR_NULL, VFS_ERR_MAGIC, VFS_ERR_VERSION, VFS_ERR_TRUNCATED,
    VFS_ERR_OVERFLOW, VFS_ERR_CAPACITY, VFS_ERR_NOT_FOUND, VFS_ERR_CORRUPT,
    VFS_ERR_DUPLICATE, VFS_ERR_ALLOC, VFS_ERR_IO, VFS_ERR_STALE,
    VfsStatus, vfs_status_from_i32, vfs_status_to_i32,
    MPAK_MAGIC, MPAK_VERSION, MPAK_HEADER_BYTES, MPAK_TOC_ENTRY_BYTES,
    MPAK_FLAG_NONE, MPAK_ENTRY_FLAG_RAW, MPAK_ENTRY_FLAG_COMPRESSED,
    MpakHeader, MpakTocEntry, MpakReader,
    vfs_fnv1a_64_bytes, vfs_fnv1a_64_span,
    vfs_rd_u32_span, vfs_rd_u64_span, vfs_wr_u64_span,
    mpak_open, mpak_open_span, mpak_find_hash,
    mpak_entry_at, mpak_load_via_io, mpak_unload_io, verify_mpak_layouts,
)
from vfs.scene_fmt import (
    MSCENE_MAGIC, MSCENE_VERSION, MSCENE_HEADER_BYTES, MSCENE_SCHEMA_ENTRY_BYTES,
    MSCENE_MAX_SCHEMAS, MSCENE_FLAG_NONE, MSCENE_SIRIUS_GUIDING,
    MSCENE_SIRIUS_SHOW_LOBES, MSCENE_ENV_SKY_ENABLED,
    MSCENE_FLAG_PREFAB_OVERRIDES, MSCENE_OVERRIDE_MAGIC, MSCENE_OVERRIDE_HEADER_BYTES,
    MSCENE_FLAG_FIELD_TABLE, MSCENE_FLAG_STATE, MSCENE_STATE_MAGIC, MSCENE_STATE_HEADER_BYTES, MSCENE_UNKNOWN_FLAGS, MSCENE_MAX_TABLE_BYTES, MSCENE_FIELD_BYTES, mscene_append_fields, mscene_fields_valid,
    MSCENE_OVERRIDE_RECORD_BYTES, MSCENE_MAX_OVERRIDES,
    MsceneOverrideOp, MscenePrefabOverride, MsceneOverrideTable,
    mscene_open_overrides_span, mscene_load_overrides_span,
    MsceneCamera, MsceneHeader, MsceneSchemaEntry, MsceneView,
    mscene_required_size, mscene_save, mscene_load,
    mscene_read_schema, mscene_save_io, mscene_load_io, verify_mscene_layouts,
)


def verify_vfs_layouts():
    verify_mpak_layouts()
    verify_mscene_layouts()
