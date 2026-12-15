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

comptime MAX_COMPONENTS: Int = 256       # 256-bit CompMask256 (w0:0..63, w1:64..127, w2:128..191, w3:192..255)
comptime MAX_FIELD_DESCS: Int = 1024     # Runtime FieldDesc introspection table entries
comptime MAX_RESOURCES: Int = 64
comptime RESOURCE_ARENA_BYTES: Int = 16384
comptime MAX_EVENT_CHANNELS: Int = 16
comptime EVENT_CHANNEL_CAP: Int = 512    # 512 events/frame per buffer (double-buffered = 1024 slots)
comptime MAX_SCHEDULE_SYSTEMS: Int = 32
comptime MAX_SCHEDULE_WAVES: Int = 32

# Lifecycle & System C-ABI function signatures (<= 4 scalar args per AGENTS.md)
comptime LifecycleFn = def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None
comptime SystemRunFn = def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None


@fieldwise_init
struct CompMask128(TrivialRegisterPassable):
    """128-bit component bitmask (backwards-compatible low half of CompMask256)."""
    var lo: UInt64
    var hi: UInt64

    @staticmethod
    @always_inline
    def zero() -> Self:
        return Self(0, 0)

    @staticmethod
    @always_inline
    def bit(comp_id: Int) -> Self:
        if comp_id < 64:
            return Self(UInt64(1) << UInt64(comp_id), 0)
        return Self(0, UInt64(1) << UInt64((comp_id - 64) & 63))

    @always_inline
    def has(self, comp_id: Int) -> Bool:
        if comp_id < 64:
            return (self.lo & (UInt64(1) << UInt64(comp_id))) != 0
        return (self.hi & (UInt64(1) << UInt64((comp_id - 64) & 63))) != 0

    @always_inline
    def with_bit(self, comp_id: Int) -> Self:
        if comp_id < 64:
            return Self(self.lo | (UInt64(1) << UInt64(comp_id)), self.hi)
        return Self(self.lo, self.hi | (UInt64(1) << UInt64((comp_id - 64) & 63)))

    @always_inline
    def without_bit(self, comp_id: Int) -> Self:
        if comp_id < 64:
            return Self(self.lo & ~(UInt64(1) << UInt64(comp_id)), self.hi)
        return Self(self.lo, self.hi & ~(UInt64(1) << UInt64((comp_id - 64) & 63)))

    @always_inline
    def contains_all(self, req: Self) -> Bool:
        return (self.lo & req.lo) == req.lo and (self.hi & req.hi) == req.hi

    @always_inline
    def overlaps(self, other: Self) -> Bool:
        return ((self.lo & other.lo) | (self.hi & other.hi)) != 0

    @always_inline
    def equals(self, other: Self) -> Bool:
        return self.lo == other.lo and self.hi == other.hi

    @always_inline
    def is_zero(self) -> Bool:
        return (self.lo | self.hi) == 0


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

    @staticmethod
    @always_inline
    def from_128(lo: UInt64, hi: UInt64) -> Self:
        return Self(lo, hi, 0, 0)

    @staticmethod
    @always_inline
    def from_mask128(m: CompMask128) -> Self:
        return Self(m.lo, m.hi, 0, 0)

    @staticmethod
    @always_inline
    def bit(comp_id: Int) -> Self:
        var b = UInt64(1) << UInt64(comp_id & 63)
        var word = (comp_id >> 6) & 3
        if word == 0:
            return Self(b, 0, 0, 0)
        if word == 1:
            return Self(0, b, 0, 0)
        if word == 2:
            return Self(0, 0, b, 0)
        return Self(0, 0, 0, b)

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

    @always_inline
    def is_zero(self) -> Bool:
        return (self.w0 | self.w1 | self.w2 | self.w3) == 0

    @always_inline
    def to_mask128(self) -> CompMask128:
        return CompMask128(self.w0, self.w1)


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
struct CompNameEntry(TrivialRegisterPassable):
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

    @staticmethod
    def from_slice(s: StringSlice) -> Self:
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
    """32-byte world-global typed singleton resource descriptor."""
    var type_hash: UInt64
    var arena_offset: UInt32
    var size_bytes: UInt32
    var align_bytes: UInt32
    var changed_epoch: UInt32
    var active: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0)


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


@fieldwise_init
struct SystemNode(TrivialRegisterPassable):
    """
    112-byte DAG schedule node: declares 256-bit component + resource read/write masks so
    schedule_build resolves conflict-free parallel execution waves automatically.
    """
    var fn_addr: UInt64
    var ctx_addr: UInt64
    var read_comps: CompMask256
    var write_comps: CompMask256
    var read_res: UInt64
    var write_res: UInt64
    var wave_index: UInt16
    var exclusive: UInt8
    var flush_after: UInt8
    var enabled: UInt8
    var pad0: UInt8
    var pad1: UInt16
    var last_run_epoch: UInt32
    var pad2: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, CompMask256.zero(), CompMask256.zero(), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


@always_inline
def systems_conflict(a: SystemNode, b: SystemNode) -> Bool:
    """Exact RAW / WAR / WAW conflict check across 256-bit components, resources, and exclusive systems."""
    if a.exclusive != 0 or b.exclusive != 0:
        return True
    if a.write_comps.overlaps(b.read_comps) or a.write_comps.overlaps(b.write_comps):
        return True
    if b.write_comps.overlaps(a.read_comps):
        return True
    if ((a.write_res & (b.read_res | b.write_res)) | (b.write_res & a.read_res)) != 0:
        return True
    return False


@fieldwise_init
struct ScheduleWaveDispatchCtx(TrivialRegisterPassable):
    var world_addr: UInt64
    var systems_ptr: UInt64
    var wave_order_ptr: UInt64
    var wave_start: UInt32
    var wave_len: UInt32


def _job_run_schedule_wave(
    ctx_raw: UInt64,
    begin_idx: UInt32,
    end_idx: UInt32,
    worker_id: UInt32,
) abi("C"):
    """Freestanding C-ABI worker entrypoint executing independent DAG wave systems concurrently."""
    if ctx_raw == 0:
        return
    var ctx = Pointer[ScheduleWaveDispatchCtx, MutUntrackedOrigin](unsafe_from_address=Int(ctx_raw))
    var sys_arr = Pointer[SystemNode, MutUntrackedOrigin](unsafe_from_address=Int(ctx[].systems_ptr))
    var order = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(ctx[].wave_order_ptr))
    var w_addr = ctx[].world_addr
    var w_start = Int(ctx[].wave_start)
    for k in range(Int(begin_idx), Int(end_idx)):
        var s_idx = Int(order[unsafe_offset=w_start + k])
        var node = sys_arr[unsafe_offset=s_idx]
        if node.enabled != 0 and node.fn_addr != 0:
            var fp = Pointer(to=node.fn_addr).unsafe_bitcast[SystemRunFn]()[]
            fp(w_addr, node.ctx_addr, worker_id, node.last_run_epoch)


@fieldwise_init
struct EcsSchedule(TrivialRegisterPassable):
    """
    Automatic parallel DAG System Scheduler backed by PAL memory:
    - Computes conflict-free waves in O(S^2) on build (zero per-frame graph allocation)
    - Dispatches multi-system waves concurrently via host_dispatch_jobs (<=4 C ABI args)
    - Inserts deterministic command flush barriers between waves
    """
    var systems_ptr: UInt64        # SystemNode[MAX_SCHEDULE_SYSTEMS]
    var wave_order_ptr: UInt64     # UInt16[MAX_SCHEDULE_SYSTEMS]
    var wave_starts_ptr: UInt64    # UInt16[MAX_SCHEDULE_WAVES + 1]
    var dispatch_ctx_ptr: UInt64   # ScheduleWaveDispatchCtx (PAL-owned, safe across threads)
    var system_count: UInt32
    var wave_count: UInt32
    var built: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0)


def schedule_add_system_256(
    mut sched: EcsSchedule,
    fn_addr: UInt64,
    ctx_addr: UInt64,
    read_comps: CompMask256,
    write_comps: CompMask256,
    read_res: UInt64 = 0,
    write_res: UInt64 = 0,
    exclusive: UInt8 = 0,
    flush_after: UInt8 = 0,
) -> Int:
    var n = Int(sched.system_count)
    if n >= MAX_SCHEDULE_SYSTEMS or sched.systems_ptr == 0:
        return -1
    var arr = Pointer[SystemNode, MutUntrackedOrigin](unsafe_from_address=Int(sched.systems_ptr))
    arr[unsafe_offset=n] = SystemNode(
        fn_addr, ctx_addr, read_comps, write_comps, read_res, write_res,
        0, exclusive, flush_after, 1, 0, 0, 0, 0,
    )
    sched.system_count = UInt32(n + 1)
    sched.built = 0
    return n


def schedule_add_system(
    mut sched: EcsSchedule,
    fn_addr: UInt64,
    ctx_addr: UInt64,
    read_comps: CompMask128,
    write_comps: CompMask128,
    read_res: UInt64 = 0,
    write_res: UInt64 = 0,
    exclusive: UInt8 = 0,
    flush_after: UInt8 = 0,
) -> Int:
    return schedule_add_system_256(
        sched,
        fn_addr,
        ctx_addr,
        CompMask256.from_mask128(read_comps),
        CompMask256.from_mask128(write_comps),
        read_res,
        write_res,
        exclusive,
        flush_after,
    )


def schedule_build(mut sched: EcsSchedule) -> UInt32:
    """
    Greedy list-scheduling preserving registration order dependencies:
    places each system into the earliest wave >= max(conflicting predecessors' wave + 1).
    """
    var n = Int(sched.system_count)
    if n == 0 or sched.systems_ptr == 0:
        sched.wave_count = 0
        sched.built = 1
        return 0
    var arr = Pointer[SystemNode, MutUntrackedOrigin](unsafe_from_address=Int(sched.systems_ptr))
    var order = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(sched.wave_order_ptr))
    var starts = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(sched.wave_starts_ptr))

    var max_w = 0
    for i in range(n):
        var cur = arr[unsafe_offset=i]
        var w = 0
        for j in range(i):
            var prev = arr[unsafe_offset=j]
            if systems_conflict(prev, cur) or prev.flush_after != 0:
                var pw = Int(prev.wave_index) + 1
                if pw > w:
                    w = pw
        if w >= MAX_SCHEDULE_WAVES:
            w = MAX_SCHEDULE_WAVES - 1
        cur.wave_index = UInt16(w)
        arr[unsafe_offset=i] = cur
        if w > max_w:
            max_w = w

    var n_waves = max_w + 1
    var cursor = 0
    for w in range(n_waves):
        starts[unsafe_offset=w] = UInt16(cursor)
        for i in range(n):
            if Int(arr[unsafe_offset=i].wave_index) == w:
                order[unsafe_offset=cursor] = UInt16(i)
                cursor += 1
    starts[unsafe_offset=n_waves] = UInt16(cursor)
    sched.wave_count = UInt32(n_waves)
    sched.built = 1
    return UInt32(n_waves)


def verify_registry_layouts():
    comptime assert size_of[CompMask128]() == 16, "CompMask128 must be 16 bytes"
    comptime assert size_of[CompMask256]() == 32, "CompMask256 must be 32 bytes"
    comptime assert size_of[FieldDesc]() == 48, "FieldDesc must be 48 bytes"
    comptime assert size_of[CompPlanarLayout]() == 64, "CompPlanarLayout must be 64 bytes"
    comptime assert size_of[CompNameEntry]() == 32, "CompNameEntry must be 32 bytes"
    comptime assert size_of[ComponentDesc]() == 64, "ComponentDesc must be 64 bytes"
    comptime assert size_of[ResourceSlot]() == 32, "ResourceSlot must be 32 bytes"
    comptime assert size_of[EventRecord]() == 32, "EventRecord must be 32 bytes"
    comptime assert size_of[EventChannel]() == 32, "EventChannel must be 32 bytes"
    comptime assert size_of[SystemNode]() == 112, "SystemNode must be 112 bytes"
