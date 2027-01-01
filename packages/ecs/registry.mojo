from std.memory import OpaquePointer
from std.reflection import reflect
from std.sys import size_of
from ecs.types import DispatchJobsFn

# Storage kinds for dynamic runtime component registration
comptime STORAGE_PLANAR_SOA: UInt8 = 0         # 64B-aligned built-in planar W=8 SIMD columns
comptime STORAGE_TABLE_BLOB: UInt8 = 1         # Arbitrary byte-size/alignment AoS hot column inside main chunk
comptime STORAGE_SPARSE_SET: UInt8 = 2         # Hybrid Non-fragmenting SparsePool O(1) paged set (zero archetype split)
comptime STORAGE_TAG_ZERO: UInt8 = 3           # Zero-byte tag component
comptime STORAGE_TABLE_COLD: UInt8 = 4         # Lazily allocated sibling cold chunk (Cold[T])
comptime STORAGE_TABLE_PLANAR_SOA: UInt8 = 5   # Dynamic per-field 64B-aligned planar SoA column inside main chunk

# Leaf scalar dtype codes & FieldDesc UI/layout flags (shared by core cid 0..7 and PlanarSchema[T])
comptime DTYPE_UNKNOWN: UInt8 = 0
comptime DTYPE_F32: UInt8 = 1
comptime DTYPE_F64: UInt8 = 2
comptime DTYPE_I32: UInt8 = 3
comptime DTYPE_U32: UInt8 = 4
comptime DTYPE_I64: UInt8 = 5
comptime DTYPE_U64: UInt8 = 6
comptime DTYPE_I16: UInt8 = 7
comptime DTYPE_U16: UInt8 = 8
comptime DTYPE_I8: UInt8 = 9
comptime DTYPE_U8: UInt8 = 10
comptime DTYPE_OPAQUE_POD: UInt8 = 11
comptime DTYPE_BOOL: UInt8 = 12

comptime FIELD_FLAG_COLD: UInt32 = 1 << 0
comptime FIELD_FLAG_GPU_POD: UInt32 = 1 << 1
comptime FIELD_FLAG_PLANAR_SOA: UInt32 = 1 << 2
comptime FIELD_FLAG_UI_SLIDER: UInt32 = 1 << 3
comptime FIELD_FLAG_UI_COLOR: UInt32 = 1 << 4
comptime FIELD_FLAG_UI_ANGLE: UInt32 = 1 << 5
comptime FIELD_FLAG_UI_READONLY: UInt32 = 1 << 6
comptime FIELD_FLAG_UI_VEC3_GROUP: UInt32 = 1 << 7
comptime FIELD_FLAG_UI_CHECKBOX: UInt32 = 1 << 8
comptime FIELD_LEAF_SHIFT: UInt32 = 16         # bits 16..23: planar leaf_idx or built-in COL_* index

comptime COMP_FLAG_UNBOUND: UInt8 = 1 << 0     # In `ComponentDesc.flags`: a file gave it, and no compiled type has claimed it
comptime COMP_FLAG_INCOMPLETE: UInt8 = 1 << 1  # Some of its fields are not in the table
comptime COMP_FLAG_REPORTED: UInt8 = 1 << 2    # The log has said that no loaded type reads it
comptime COMP_FLAG_RETIRED: UInt8 = 1 << 3     # Another type took its place. `hook_ctx` has the id of that one and what moved
comptime COMP_FLAG_FOREIGN: UInt8 = 1 << 4     # It came from a project that is no longer open, so only its hash binds it
comptime COMP_FLAG_RENAMED: UInt8 = 1 << 5     # Its type has former names. Until they apply, `hook_ctx` has their address and, from bit 48, length
comptime COMP_FLAG_PENDING: UInt8 = 1 << 6     # It had no values when bound or loaded, so at the end of the tick its type takes what others left under its name
comptime COMP_FLAG_SHARED: UInt8 = 1 << 7      # Its type has these values, and another one without any uses its name
comptime COMP_FLAGS_REPLACED: UInt8 = COMP_FLAG_RETIRED | COMP_FLAG_FOREIGN  # No picker offers them
comptime MAX_COMPONENTS: Int = 256       # 256-bit CompMask256 (w0:0..63, w1:64..127, w2:128..191, w3:192..255)
comptime MAX_FIELD_DESCS: Int = 1024     # Runtime FieldDesc introspection table entries
comptime MAX_RESOURCES: Int = 64
comptime RESOURCE_HELD: UInt32 = 1 << 0  # In `ResourceSlot.flags`: the block holds a value
comptime RESOURCE_SESSION: UInt32 = 1 << 1  # Its type has the `SessionState` trait
comptime RESOURCE_PENDING: UInt32 = 1 << 2  # The block holds the `SavedRecord` of a saved game, which its type has not claimed yet
comptime RESOURCE_DROP: UInt64 = 0       # Operations of a `ResourceOpFn`
comptime RESOURCE_HASH: UInt64 = 1
comptime RESOURCE_SAVE: UInt64 = 2       # The argument is the address of a `StateWriter`
comptime MAX_EVENT_CHANNELS: Int = 16
comptime EVENT_CHANNEL_CAP: Int = 512    # 512 events/frame per buffer (double-buffered = 1024 slots)

# Lifecycle C-ABI function signatures (<= 4 scalar args per AGENTS.md)
comptime LifecycleFn = def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None
comptime ResourceOpFn = def(OpaquePointer[MutUntrackedOrigin], UInt64, UInt64) thin abi("C") -> UInt64  # Value, operation, argument


@fieldwise_init
struct CompMask256(TrivialRegisterPassable):
    """256-bit component bitmask supporting up to 256 registered component/tag IDs."""
    var w0: UInt64
    var w1: UInt64
    var w2: UInt64
    var w3: UInt64

    @staticmethod
    @always_inline
    def zero() -> Self:
        return Self(0, 0, 0, 0)

    @staticmethod
    @always_inline
    def from_lo(lo: UInt64) -> Self:
        return Self(lo, 0, 0, 0)

    @always_inline
    def has(self, comp_id: Int) -> Bool:
        var b = UInt64(1) << UInt64(comp_id & 63)
        var word = (comp_id >> 6) & 3
        if word == 0:
            return (self.w0 & b) != 0
        if word == 1:
            return (self.w1 & b) != 0
        if word == 2:
            return (self.w2 & b) != 0
        return (self.w3 & b) != 0

    @always_inline
    def with_bit(self, comp_id: Int) -> Self:
        var b = UInt64(1) << UInt64(comp_id & 63)
        var word = (comp_id >> 6) & 3
        if word == 0:
            return Self(self.w0 | b, self.w1, self.w2, self.w3)
        if word == 1:
            return Self(self.w0, self.w1 | b, self.w2, self.w3)
        if word == 2:
            return Self(self.w0, self.w1, self.w2 | b, self.w3)
        return Self(self.w0, self.w1, self.w2, self.w3 | b)

    @always_inline
    def without_bit(self, comp_id: Int) -> Self:
        var nb = ~(UInt64(1) << UInt64(comp_id & 63))
        var word = (comp_id >> 6) & 3
        if word == 0:
            return Self(self.w0 & nb, self.w1, self.w2, self.w3)
        if word == 1:
            return Self(self.w0, self.w1 & nb, self.w2, self.w3)
        if word == 2:
            return Self(self.w0, self.w1, self.w2 & nb, self.w3)
        return Self(self.w0, self.w1, self.w2, self.w3 & nb)

    @always_inline
    def union(self, other: Self) -> Self:
        return Self(self.w0 | other.w0, self.w1 | other.w1, self.w2 | other.w2, self.w3 | other.w3)

    @always_inline
    def contains_all(self, req: Self) -> Bool:
        return (
            (self.w0 & req.w0) == req.w0
            and (self.w1 & req.w1) == req.w1
            and (self.w2 & req.w2) == req.w2
            and (self.w3 & req.w3) == req.w3
        )

    @always_inline
    def overlaps(self, other: Self) -> Bool:
        return ((self.w0 & other.w0) | (self.w1 & other.w1) | (self.w2 & other.w2) | (self.w3 & other.w3)) != 0

    @always_inline
    def equals(self, other: Self) -> Bool:
        return self.w0 == other.w0 and self.w1 == other.w1 and self.w2 == other.w2 and self.w3 == other.w3


@fieldwise_init
struct FieldDesc(TrivialRegisterPassable):
    """
    48-byte freestanding runtime field metadata entry emitted by PlanarSchema[T].
    Enables automatic Workbench Inspector introspection without heap String allocations.
    """
    var name_hash: UInt64
    var name_bytes_0: UInt64  # Inline ASCII bytes 0..7
    var name_bytes_1: UInt64  # Inline ASCII bytes 8..15
    var name_bytes_2: UInt64  # Inline ASCII bytes 16..23
    var byte_offset: UInt16
    var byte_size: UInt16
    var align_bytes: UInt16
    var dtype_code: UInt8
    var name_len: UInt8
    var flags: UInt32         # bit 0 = is_cold, bit 1 = is_gpu_pod
    var comp_id: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0)

    @always_inline
    def name_byte(self, idx: Int) -> UInt8:
        if idx < 0 or idx >= Int(self.name_len):
            return 0
        if idx < 8:
            return UInt8((self.name_bytes_0 >> UInt64(idx * 8)) & 0xFF)
        if idx < 16:
            return UInt8((self.name_bytes_1 >> UInt64((idx - 8) * 8)) & 0xFF)
        return UInt8((self.name_bytes_2 >> UInt64((idx - 16) * 8)) & 0xFF)


@fieldwise_init
struct CompPlanarLayout(TrivialRegisterPassable):
    """
    64-byte per-component planar SoA side-table entry (256 * 64B = 16 KiB).
    Stores leaf count, max leaf byte width, struct AoS size, leaf sizes, and AoS field offsets
    for runtime-generic scatter/gather, chunk promotion, transitions, and binary snapshots.
    """
    var leaf_count: UInt8
    var max_leaf_bytes: UInt8
    var struct_size: UInt16
    var flags: UInt32
    var pad0: UInt64
    var leaf_sizes: SIMD[DType.uint8, 16]
    var leaf_struct_offsets: SIMD[DType.uint16, 16]

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, SIMD[DType.uint8, 16](0), SIMD[DType.uint16, 16](0))

    @always_inline
    def sum_leaf_bytes(self) -> Int:
        var s = 0
        for k in range(Int(self.leaf_count)):
            s += Int(self.leaf_sizes[k])
        return s


@fieldwise_init
struct CompNameEntry(TrivialRegisterPassable, Equatable):
    """32-byte inline ASCII component name entry (up to 31 chars + length byte in high byte of w3)."""
    var w0: UInt64
    var w1: UInt64
    var w2: UInt64
    var w3: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0)

    @always_inline
    def name_len(self) -> Int:
        return Int((self.w3 >> 56) & 0xFF)

    @always_inline
    def name_byte(self, idx: Int) -> UInt8:
        if idx < 0 or idx >= self.name_len():
            return 0
        if idx < 8:
            return UInt8((self.w0 >> UInt64(idx * 8)) & 0xFF)
        if idx < 16:
            return UInt8((self.w1 >> UInt64((idx - 8) * 8)) & 0xFF)
        if idx < 24:
            return UInt8((self.w2 >> UInt64((idx - 16) * 8)) & 0xFF)
        return UInt8((self.w3 >> UInt64((idx - 24) * 8)) & 0xFF)

    def is_engine(self) -> Bool:
        """Whether the name starts with `malphas.`, which is reserved for the types of the engine."""
        return self.w0 == 0x2E736168706C616D

    @staticmethod
    def from_slice(s: StringSpan) -> Self:
        var b = s.as_bytes()
        var n = min(len(b), 31)
        var x0: UInt64 = 0
        var x1: UInt64 = 0
        var x2: UInt64 = 0
        var x3: UInt64 = UInt64(n) << 56
        for i in range(n):
            var c = UInt64(b[i])
            if i < 8:
                x0 |= c << UInt64(i * 8)
            elif i < 16:
                x1 |= c << UInt64((i - 8) * 8)
            elif i < 24:
                x2 |= c << UInt64((i - 16) * 8)
            else:
                x3 |= c << UInt64((i - 24) * 8)
        return Self(x0, x1, x2, x3)


@fieldwise_init
struct ComponentDesc(TrivialRegisterPassable):
    """64-byte dynamic component descriptor supporting arbitrary sizes, hot/cold storage, hooks & FieldDesc range."""
    var name_hash: UInt64
    var on_add_fn: UInt64
    var on_remove_fn: UInt64
    var on_set_fn: UInt64
    var dtor_fn: UInt64
    var hook_ctx: UInt64
    var comp_id: UInt16
    var size_bytes: UInt16
    var align_bytes: UInt16
    var storage_kind: UInt8
    var flags: UInt8
    var sparse_pool_idx: Int32
    var field_desc_start: UInt16
    var field_desc_count: UInt16

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 1, STORAGE_TAG_ZERO, 0, -1, 0, 0)


@fieldwise_init
struct ResourceSlot(TrivialRegisterPassable):
    """A value that the world owns, in a block of its own that never moves. A type name keeps its slot in a world."""
    var type_hash: UInt64      # `schema_hash_of[T]`, or the constant of an engine resource
    var name_hash: UInt64      # Of the type name alone, which a build with other fields shares
    var address: UInt64        # Of the block
    var op_fn: UInt64          # `ResourceOpFn` of the build that last wrote the value, or 0 for plain bytes
    var size_bytes: UInt32     # Of the block
    var changed_epoch: UInt32
    var flags: UInt32
    var misread: UInt32        # 1 from when the saved value did not fit its type until the host logs it

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0)

    @always_inline
    def block[T: AnyType, origin: Origin](self) -> Pointer[T, origin]:
        return Pointer[T, origin](unsafe_from_address=Int(self.address))


@fieldwise_init
struct EventRecord(TrivialRegisterPassable):
    """32-byte generic event payload stored in double-buffered lock-free pull channels."""
    var entity_a: UInt64
    var entity_b: UInt64
    var payload_u64: UInt64
    var f0: Float32
    var f1: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0.0, 0.0)


@fieldwise_init
struct EventChannel(TrivialRegisterPassable):
    """32-byte double-buffered pull message channel supporting independent per-reader cursors."""
    var type_hash: UInt64
    var base_seq: UInt64       # Global sequence number of oldest retained event (prev_buf[0])
    var prev_count: UInt32     # Events in previous-frame buffer
    var cur_count: UInt32      # Events in current-frame buffer
    var cur_bank: UInt32       # 0 or 1 (swapped each frame)
    var active: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0)


@fieldwise_init
struct EventReader(TrivialRegisterPassable):
    """Independent non-destructive reader cursor into a double-buffered EventChannel."""
    var channel_id: UInt32
    var next_seq: UInt64


def verify_registry_layouts():
    comptime assert size_of[CompMask256]() == 32, "CompMask256 must be 32 bytes"
    comptime assert size_of[FieldDesc]() == 48, "FieldDesc must be 48 bytes"
    comptime FIELD_OFFSETS: Array[Int, 11] = [0, 8, 16, 24, 32, 34, 36, 38, 39, 40, 44]
    comptime for i in range(11):
        comptime assert reflect[FieldDesc].field_offset[index=i]() == FIELD_OFFSETS[i], "Scene files store FieldDesc as it is"
    comptime assert size_of[CompPlanarLayout]() == 64, "CompPlanarLayout must be 64 bytes"
    comptime assert size_of[CompNameEntry]() == 32, "CompNameEntry must be 32 bytes"
    comptime assert size_of[ComponentDesc]() == 64, "ComponentDesc must be 64 bytes"
    comptime assert size_of[ResourceSlot]() == 48, "ResourceSlot must be 48 bytes"
    comptime assert size_of[EventRecord]() == 32, "EventRecord must be 32 bytes"
    comptime assert size_of[EventChannel]() == 32, "EventChannel must be 32 bytes"
