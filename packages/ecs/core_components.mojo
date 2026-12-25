"""Names, fields and descriptors of the core planar components."""

from ecs.registry import (
    STORAGE_PLANAR_SOA, STORAGE_TAG_ZERO, DTYPE_F32, DTYPE_U32,
    FIELD_FLAG_GPU_POD, FIELD_FLAG_PLANAR_SOA, FIELD_FLAG_UI_SLIDER,
    FIELD_FLAG_UI_ANGLE, FIELD_FLAG_UI_READONLY, FIELD_FLAG_UI_VEC3_GROUP, FIELD_LEAF_SHIFT,
    FieldDesc, CompNameEntry, ComponentDesc,
)
from ecs.slab import (
    COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_VEL_X, COL_VEL_Y, COL_VEL_Z,
    COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_YAW, COL_PACKED_META, COL_GPU_SLOT, COL_DATA_0,
)

comptime CORE_FIELD_COUNT: UInt32 = 16


def _make_core_field_desc(
    name: StringSpan, comp_id: UInt32, byte_off: UInt16, dtype: UInt8, col_id: Int, ui_flags: UInt32
) -> FieldDesc:
    var b = name.as_bytes()
    var n = min(len(b), 24)
    var w0: UInt64 = 0; var w1: UInt64 = 0; var w2: UInt64 = 0
    var h: UInt64 = 14695981039346656037
    for i in range(n):
        var c = UInt64(b[i])
        h = (h ^ c) * 1099511628211
        if i < 8:
            w0 |= c << UInt64(i * 8)
        elif i < 16:
            w1 |= c << UInt64((i - 8) * 8)
        else:
            w2 |= c << UInt64((i - 16) * 8)
    var fl = FIELD_FLAG_PLANAR_SOA | FIELD_FLAG_GPU_POD | ui_flags | (UInt32(col_id) << FIELD_LEAF_SHIFT)
    return FieldDesc(h, w0, w1, w2, byte_off, 4, 4, dtype, UInt8(n), fl, comp_id)


def _init_core_comp_metadata(
    names: Pointer[CompNameEntry, MutUntrackedOrigin],
    fds: Pointer[FieldDesc, MutUntrackedOrigin],
    descs: Pointer[ComponentDesc, MutUntrackedOrigin],
):
    """Registers CompNameEntry and FieldDesc metadata for core planar components cid 0..7."""
    names[unsafe_offset=0] = CompNameEntry.from_slice("Transform")
    names[unsafe_offset=1] = CompNameEntry.from_slice("Velocity")
    names[unsafe_offset=2] = CompNameEntry.from_slice("WorldTransform")
    names[unsafe_offset=3] = CompNameEntry.from_slice("Render")
    names[unsafe_offset=4] = CompNameEntry.from_slice("Hierarchy")
    names[unsafe_offset=5] = CompNameEntry.from_slice("Prefab")
    names[unsafe_offset=6] = CompNameEntry.from_slice("Disabled")
    names[unsafe_offset=7] = CompNameEntry.from_slice("Data")

    var vec_rw = FIELD_FLAG_UI_SLIDER | FIELD_FLAG_UI_VEC3_GROUP
    var vec_ro = FIELD_FLAG_UI_READONLY | FIELD_FLAG_UI_VEC3_GROUP
    fds[unsafe_offset=0] = _make_core_field_desc("local_x", 0, 0, DTYPE_F32, COL_LOCAL_X, vec_rw)
    fds[unsafe_offset=1] = _make_core_field_desc("local_y", 0, 4, DTYPE_F32, COL_LOCAL_Y, vec_rw)
    fds[unsafe_offset=2] = _make_core_field_desc("local_z", 0, 8, DTYPE_F32, COL_LOCAL_Z, vec_rw)
    fds[unsafe_offset=3] = _make_core_field_desc("vel_x", 1, 0, DTYPE_F32, COL_VEL_X, vec_rw)
    fds[unsafe_offset=4] = _make_core_field_desc("vel_y", 1, 4, DTYPE_F32, COL_VEL_Y, vec_rw)
    fds[unsafe_offset=5] = _make_core_field_desc("vel_z", 1, 8, DTYPE_F32, COL_VEL_Z, vec_rw)
    fds[unsafe_offset=6] = _make_core_field_desc("world_x", 2, 0, DTYPE_F32, COL_WORLD_X, vec_ro)
    fds[unsafe_offset=7] = _make_core_field_desc("world_y", 2, 4, DTYPE_F32, COL_WORLD_Y, vec_ro)
    fds[unsafe_offset=8] = _make_core_field_desc("world_z", 2, 8, DTYPE_F32, COL_WORLD_Z, vec_ro)
    fds[unsafe_offset=9] = _make_core_field_desc("scale_x", 3, 0, DTYPE_F32, COL_SCALE_X, vec_rw)
    fds[unsafe_offset=10] = _make_core_field_desc("scale_y", 3, 4, DTYPE_F32, COL_SCALE_Y, vec_rw)
    fds[unsafe_offset=11] = _make_core_field_desc("scale_z", 3, 8, DTYPE_F32, COL_SCALE_Z, vec_rw)
    fds[unsafe_offset=12] = _make_core_field_desc("yaw", 3, 12, DTYPE_F32, COL_YAW, FIELD_FLAG_UI_SLIDER | FIELD_FLAG_UI_ANGLE)
    fds[unsafe_offset=13] = _make_core_field_desc("packed_meta", 3, 16, DTYPE_U32, COL_PACKED_META, 0)
    fds[unsafe_offset=14] = _make_core_field_desc("gpu_slot", 3, 20, DTYPE_U32, COL_GPU_SLOT, FIELD_FLAG_UI_READONLY)
    fds[unsafe_offset=15] = _make_core_field_desc("data_0", 7, 0, DTYPE_F32, COL_DATA_0, FIELD_FLAG_UI_SLIDER)

    descs[unsafe_offset=0] = ComponentDesc(0x1001, 0, 0, 0, 0, 0, 0, 12, 64, STORAGE_PLANAR_SOA, 0, -1, 0, 3)
    descs[unsafe_offset=1] = ComponentDesc(0x1002, 0, 0, 0, 0, 0, 1, 12, 64, STORAGE_PLANAR_SOA, 0, -1, 3, 3)
    descs[unsafe_offset=2] = ComponentDesc(0x1003, 0, 0, 0, 0, 0, 2, 12, 64, STORAGE_PLANAR_SOA, 0, -1, 6, 3)
    descs[unsafe_offset=3] = ComponentDesc(0x1004, 0, 0, 0, 0, 0, 3, 24, 64, STORAGE_PLANAR_SOA, 0, -1, 9, 6)
    descs[unsafe_offset=4] = ComponentDesc(0x1005, 0, 0, 0, 0, 0, 4, 0, 1, STORAGE_TAG_ZERO, 0, -1, 0, 0)
    descs[unsafe_offset=5] = ComponentDesc(0x1006, 0, 0, 0, 0, 0, 5, 0, 1, STORAGE_TAG_ZERO, 0, -1, 0, 0)
    descs[unsafe_offset=6] = ComponentDesc(0x1007, 0, 0, 0, 0, 0, 6, 0, 1, STORAGE_TAG_ZERO, 0, -1, 0, 0)
    descs[unsafe_offset=7] = ComponentDesc(0x1008, 0, 0, 0, 0, 0, 7, 4, 64, STORAGE_PLANAR_SOA, 0, -1, 15, 1)
