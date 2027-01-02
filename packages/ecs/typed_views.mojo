"""Typed storage policy of a component."""

from ecs.registry import (
    STORAGE_SPARSE_SET,
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_TAG_ZERO,
)


enum StorageClass(Copyable, Movable, Equatable):
    """Typed Mojo 1.3 storage policy enum mirroring the C-ABI UInt8 codes."""

    case auto
    case planar_soa
    case table_blob
    case table_cold
    case sparse_set
    case tag_zero

    def to_u8(self) -> UInt8:
        match self:
            case StorageClass.auto:
                return 0xFF
            case StorageClass.planar_soa:
                return STORAGE_TABLE_PLANAR_SOA
            case StorageClass.table_blob:
                return STORAGE_TABLE_BLOB
            case StorageClass.table_cold:
                return STORAGE_TABLE_COLD
            case StorageClass.sparse_set:
                return STORAGE_SPARSE_SET
            case StorageClass.tag_zero:
                return STORAGE_TAG_ZERO
