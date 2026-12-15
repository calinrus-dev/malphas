from std.bit import count_trailing_zeros
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn, verify_types_layouts
from ecs.registry import (
    STORAGE_PLANAR_SOA,
    STORAGE_TAG_ZERO,
    DTYPE_F32,
    DTYPE_U32,
    FIELD_FLAG_GPU_POD,
    FIELD_FLAG_PLANAR_SOA,
    FIELD_FLAG_UI_SLIDER,
    FIELD_FLAG_UI_ANGLE,
    FIELD_FLAG_UI_READONLY,
    FIELD_FLAG_UI_VEC3_GROUP,
    FIELD_LEAF_SHIFT,
    MAX_COMPONENTS,
    MAX_FIELD_DESCS,
    MAX_EVENT_CHANNELS,
    EVENT_CHANNEL_CAP,
    CompMask256,
    LifecycleFn,
    FieldDesc,
    CompPlanarLayout,
    CompNameEntry,
    ComponentDesc,
    ResourceSlot,
    EventChannel,
    verify_registry_layouts,
)
from ecs.sparse_rel import (
    SparsePoolHeader,
    RelationStore,
    sparse_pool_destroy,
    relation_store_destroy,
    verify_sparse_rel_layouts,
)
from ecs.slab import (
    SLAB_FLAG_DIRECT_PAL,
    SLAB_FLAG_COLD_DIRECT_PAL,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    COMP_RENDER,
    COMP_HIERARCHY,
    COMP_PREFAB,
    COMP_DISABLED,
    COL_LOCAL_X,
    COL_LOCAL_Y,
    COL_LOCAL_Z,
    COL_VEL_X,
    COL_VEL_Y,
    COL_VEL_Z,
    COL_WORLD_X,
    COL_WORLD_Y,
    COL_WORLD_Z,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_YAW,
    COL_PACKED_META,
    COL_GPU_SLOT,
    COL_DATA_0,
    slab_header,
    verify_slab_layouts,
)
from ecs.archetype import (
    INVALID_ENTITY,
    DEFAULT_MAX_ENTITIES,
    MAX_ARCHETYPES,
    ARCH_HASH_SLOTS,
    MAX_DEPTH_LEVELS,
    MAX_OBSERVERS,
    MAX_QUERY_CACHE_MATCHES,
    MAX_QUERY_CACHES,
    MAX_WORKERS,
    CMDS_PER_WORKER,
    CMD_PAYLOAD_BYTES_PER_WORKER,
    OBS_ON_ADD,
    OBS_ON_REMOVE,
    OBS_ON_SET,
    ObserverFn,
    HierarchyNode,
    EntityRecord,
    PrefabTemplate,
    Archetype,
    DeferredCommand,
    ObserverEntry,
    QueryCache,
    make_entity_id,
    entity_index,
    entity_generation,
    verify_archetype_layouts,
)
from ecs.query import IntegrateJobCtx

comptime ECS_WORLD_SCHEMA_HASH: UInt64 = 0x6563735F76365F01
comptime SNAPSHOT_MAGIC: UInt64 = 0x4D414C50534E4150  # "MALPSNAP"

# Layout offsets inside POOL_ARCHETYPES_BYTES (819,200 B = 800 KiB, all 64B aligned)
comptime OFF_ARCHETYPES: Int = 0                                   # 1024 * 512 = 524,288 B
comptime OFF_ARCH_HASH: Int = 524288                               # 2048 * 2   =   4,096 B
comptime OFF_PREFABS: Int = 528384                                 #   32 * 32  =   1,024 B
comptime OFF_OBSERVERS: Int = 529408                               #   32 * 32  =   1,024 B
comptime OFF_COMP_REGISTRY: Int = 530432                           #  256 * 64  =  16,384 B
comptime OFF_SPARSE_POOLS: Int = 546816                            #   32 * 64  =   2,048 B
comptime OFF_RESOURCES: Int = 548864                               #   64 * 32  =   2,048 B
comptime OFF_RESOURCE_ARENA: Int = 550912                          # 16,384 B
comptime OFF_EVENT_CHANNELS: Int = 567296                          #   16 * 32  =     512 B
comptime OFF_ARENA_BLOCKS: Int = 567808                            # 2048 * 8   =  16,384 B
comptime OFF_QUERY_SCRATCH: Int = 584192                           # 64 * 1024 * 2 = 131,072 B
comptime OFF_FIELD_DESCS: Int = 715264                             # 1024 * 48  =  49,152 B
comptime OFF_SCHEDULE_SYSTEMS: Int = 764416                        #   32 * 112 =   3,584 B
comptime OFF_SCHEDULE_ORDER: Int = 768000                          #   32 * 2   =      64 B
comptime OFF_SCHEDULE_STARTS: Int = 768064                         #   33 * 2   =      66 B
comptime OFF_SCHEDULE_CTX: Int = 768192                            # 64 B
comptime OFF_WORKER_CMD_COUNTS: Int = 768256                       #   16 * 64  =   1,024 B (64B padded)
comptime OFF_DEPTH_LEVEL_PTRS: Int = 769280                        #   32 * 8   =     256 B
comptime OFF_DEPTH_LEVEL_CAPS: Int = 769536                        #   32 * 4   =     128 B
comptime OFF_DEPTH_COUNTS: Int = 769664                            #   32 * 4   =     128 B
comptime OFF_DEPTH_CLEAN: Int = 769792                             #   32 * 1   =      32 B
comptime OFF_COMP_PLANAR_LAYOUTS: Int = 769856                     #  256 * 64  =  16,384 B
comptime OFF_COMP_NAMES: Int = 786240                              #  256 * 32  =   8,192 B
comptime POOL_ARCHETYPES_BYTES: UInt64 = 819200                    # 800 KiB

comptime POOL_CMDS_BYTES: UInt64 = UInt64(MAX_WORKERS * CMDS_PER_WORKER * 48)
comptime POOL_CMD_PAYLOAD_BYTES: UInt64 = UInt64(MAX_WORKERS * CMD_PAYLOAD_BYTES_PER_WORKER)
comptime POOL_EVENTS_BYTES: UInt64 = UInt64(MAX_EVENT_CHANNELS * 2 * EVENT_CHANNEL_CAP * 32)
comptime MAX_SLAB_SCRATCH: Int = 4096
comptime SLAB_ARENA_BLOCK_BYTES: UInt64 = 65536
comptime MAX_ARENA_BLOCKS: Int = 2048

comptime PREFAB_MONOLITH: UInt32 = 1
comptime PREFAB_AMBER: UInt32 = 2
comptime PREFAB_EMERALD: UInt32 = 3
comptime PREFAB_PEDESTAL: UInt32 = 4
comptime PREFAB_WALL_CRIMSON: UInt32 = 5
comptime PREFAB_WALL_TEAL: UInt32 = 6
comptime PREFAB_WALL_BACK: UInt32 = 7
comptime PREFAB_COLUMN: UInt32 = 8
comptime PREFAB_LIGHT_CANOPY: UInt32 = 9
comptime PREFAB_CHROME_ORB: UInt32 = 10
comptime PREFAB_GOLD_ORB: UInt32 = 11


@always_inline
def fnv1a_64(bytes_ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int) -> UInt64:
    var h: UInt64 = 14695981039346656037
    for i in range(length):
        h ^= UInt64(bytes_ptr[unsafe_offset=i])
        h *= 1099511628211
    return h


@fieldwise_init
struct EntityTelemetry(TrivialRegisterPassable):
    var alive: UInt32
    var archetype_idx: UInt32
    var slab_bytes: UInt32
    var depth_level: UInt32
    var prefab_id: UInt32
    var has_velocity: UInt32
    var local_x: Float32
    var local_y: Float32
    var local_z: Float32
    var world_x: Float32
    var world_y: Float32
    var world_z: Float32


@fieldwise_init
struct EcsWorld(Copyable, Movable):
    """
    Malphas Planar ECS — Standalone Freestanding Production ECS World:
    - 256-bit dynamic component registry (planar W=8 SIMD + per-field STORAGE_TABLE_PLANAR_SOA + AoS + Cold + SparsePool)
    - Fixed-tile chunks (8 -> 64 -> 512) + true Hot/Cold sibling chunks + GPU_SWARM residency hooks
    - O(1) uniform_epoch + 4-channel dirty masks + flat contiguous slab_ptrs arrays per Archetype
    - 16-worker lock-free deferred commands + payload arena + self-healing 32-level depth waves
    - Complete atomic binary World Snapshot (planar + per-field SoA + hot/cold + sparse + M:N relations + exact handles)
    """
    var schema_hash: UInt64
    var entities_ptr: UInt64
    var entities_bytes: UInt64
    var archetypes_ptr: UInt64
    var aux_ptr: UInt64
    var aux_bytes: UInt64
    var cmds_ptr: UInt64
    var cmd_payload_ptr: UInt64
    var events_ptr: UInt64
    var alloc_fn_addr: UInt64
    var free_fn_addr: UInt64
    var relations: RelationStore
    var childof_rel_id: UInt32
    var isa_rel_id: UInt32
    var max_entities: UInt32
    var next_entity_index: UInt32
    var free_count: UInt32
    var alive_entity_count: UInt32
    var active_gpu_count: UInt32
    var archetype_count: UInt32
    var archetype_generation: UInt32
    var comp_count: UInt32
    var field_desc_count: UInt32
    var sparse_pool_count: UInt32
    var resource_count: UInt32
    var resource_arena_used: UInt32
    var event_channel_count: UInt32
    var prefab_count: UInt32
    var observer_count: UInt32
    var observer_mask: UInt64
    var comp_hook_mask_lo: UInt64
    var change_epoch: UInt32
    var waves_dirty: UInt32
    var total_promotions: UInt32
    var last_flushed_tiles: UInt32
    var last_worker_count: UInt32
    var sim_running: UInt32
    var sim_time: Float32
    var cam_yaw: Float32
    var cam_pitch: Float32
    var cam_dist: Float32
    var cam_target_x: Float32
    var cam_target_y: Float32
    var cam_target_z: Float32
    var root_entity_id: UInt64
    var spawn_cursor: UInt32
    var arena_block_count: UInt32
    var arena_cur_ptr: UInt64
    var arena_end_ptr: UInt64
    var free_slab_1k: UInt64
    var free_slab_2k: UInt64
    var free_slab_4k: UInt64
    var free_slab_16k: UInt64
    var retired_direct_slabs: UInt64
    var last_arch_mask_lo: UInt64
    var last_arch_mask_hi: UInt64
    var last_arch_mask_w2: UInt64
    var last_arch_mask_w3: UInt64
    var last_arch_prefab: UInt64
    var last_arch_idx: Int32
    var has_pending_cmds: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            RelationStore.empty(),
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            1, 0, 0, 0, 1, 0,
            0.0, 0.0, 0.0, 0.0, 0.0, 0.72, 0.0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, -1, 0,
        )

    @always_inline
    def entities(self) -> Pointer[EntityRecord, MutUntrackedOrigin]:
        return Pointer[EntityRecord, MutUntrackedOrigin](unsafe_from_address=Int(self.entities_ptr))

    @always_inline
    def archetypes(self) -> Pointer[Archetype, MutUntrackedOrigin]:
        return Pointer[Archetype, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_ARCHETYPES)

    @always_inline
    def arch_hash(self) -> Pointer[Int16, MutUntrackedOrigin]:
        return Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_ARCH_HASH)

    @always_inline
    def prefabs(self) -> Pointer[PrefabTemplate, MutUntrackedOrigin]:
        return Pointer[PrefabTemplate, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_PREFABS)

    @always_inline
    def observers(self) -> Pointer[ObserverEntry, MutUntrackedOrigin]:
        return Pointer[ObserverEntry, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_OBSERVERS)

    @always_inline
    def comp_descs(self) -> Pointer[ComponentDesc, MutUntrackedOrigin]:
        return Pointer[ComponentDesc, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_COMP_REGISTRY)

    @always_inline
    def field_descs(self) -> Pointer[FieldDesc, MutUntrackedOrigin]:
        return Pointer[FieldDesc, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_FIELD_DESCS)

    @always_inline
    def comp_planar_layouts_addr(self) -> UInt64:
        return self.archetypes_ptr + UInt64(OFF_COMP_PLANAR_LAYOUTS)

    @always_inline
    def comp_planar_layouts(self) -> Pointer[CompPlanarLayout, MutUntrackedOrigin]:
        return Pointer[CompPlanarLayout, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_COMP_PLANAR_LAYOUTS)

    @always_inline
    def comp_names(self) -> Pointer[CompNameEntry, MutUntrackedOrigin]:
        return Pointer[CompNameEntry, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_COMP_NAMES)

    @always_inline
    def sparse_pools(self) -> Pointer[SparsePoolHeader, MutUntrackedOrigin]:
        return Pointer[SparsePoolHeader, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_SPARSE_POOLS)

    @always_inline
    def resources(self) -> Pointer[ResourceSlot, MutUntrackedOrigin]:
        return Pointer[ResourceSlot, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_RESOURCES)

    @always_inline
    def resource_arena_addr(self) -> UInt64:
        return self.archetypes_ptr + UInt64(OFF_RESOURCE_ARENA)

    @always_inline
    def event_channels(self) -> Pointer[EventChannel, MutUntrackedOrigin]:
        return Pointer[EventChannel, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_EVENT_CHANNELS)

    @always_inline
    def arena_blocks(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_ARENA_BLOCKS)

    @always_inline
    def query_scratch(self, slot: Int) -> UInt64:
        var clamped = slot if slot >= 0 and slot < MAX_QUERY_CACHES else (slot & (MAX_QUERY_CACHES - 1))
        return self.archetypes_ptr + UInt64(OFF_QUERY_SCRATCH + clamped * MAX_QUERY_CACHE_MATCHES * 2)

    @always_inline
    def worker_cmd_count_ptr(self, worker_id: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.archetypes_ptr) + OFF_WORKER_CMD_COUNTS + (worker_id & (MAX_WORKERS - 1)) * 64
        )

    @always_inline
    def worker_payload_used_ptr(self, worker_id: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.archetypes_ptr) + OFF_WORKER_CMD_COUNTS + (worker_id & (MAX_WORKERS - 1)) * 64 + 4
        )

    @always_inline
    def worker_payload_base(self, worker_id: Int) -> UInt64:
        return self.cmd_payload_ptr + UInt64((worker_id & (MAX_WORKERS - 1)) * CMD_PAYLOAD_BYTES_PER_WORKER)

    @always_inline
    def depth_level_ptrs(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_DEPTH_LEVEL_PTRS)

    @always_inline
    def depth_level_caps(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_DEPTH_LEVEL_CAPS)

    @always_inline
    def depth_counts(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_DEPTH_COUNTS)

    @always_inline
    def depth_clean(self) -> Pointer[UInt8, MutUntrackedOrigin]:
        return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_DEPTH_CLEAN)

    @always_inline
    def depth_bucket_at(self, d: Int) -> Pointer[HierarchyNode, MutUntrackedOrigin]:
        return Pointer[HierarchyNode, MutUntrackedOrigin](
            unsafe_from_address=Int(self.depth_level_ptrs()[unsafe_offset=d])
        )

    @always_inline
    def free_list(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.aux_ptr))

    @always_inline
    def wave_slots(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.aux_ptr) + Int(self.max_entities) * 4)

    @always_inline
    def gpu_slot_owners(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(self.aux_ptr) + Int(self.max_entities) * 8)

    @always_inline
    def job_ctx(self) -> Pointer[IntegrateJobCtx, MutUntrackedOrigin]:
        var off = Int(self.max_entities) * 16
        return Pointer[IntegrateJobCtx, MutUntrackedOrigin](unsafe_from_address=Int(self.aux_ptr) + off)

    @always_inline
    def slab_scratch(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        var off = Int(self.max_entities) * 16 + 128
        return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(self.aux_ptr) + off)

    @always_inline
    def worker_cmds(self, worker_id: Int) -> Pointer[DeferredCommand, MutUntrackedOrigin]:
        var base = Int(self.cmds_ptr) + (worker_id & (MAX_WORKERS - 1)) * CMDS_PER_WORKER * size_of[DeferredCommand]()
        return Pointer[DeferredCommand, MutUntrackedOrigin](unsafe_from_address=base)


def _alloc_raw(alloc_fn: AllocPagesFn, size_bytes: UInt64) -> UInt64:
    var p = alloc_fn(size_bytes, 64)
    if not p:
        return 0
    return UInt64(Int(p.value()))


@always_inline
def _fn_alloc_to_u64(alloc_fn: AllocPagesFn) -> UInt64:
    var f = alloc_fn
    return Pointer(to=f).unsafe_bitcast[UInt64]()[]


@always_inline
def _fn_free_to_u64(free_fn: FreePagesFn) -> UInt64:
    var f = free_fn
    return Pointer(to=f).unsafe_bitcast[UInt64]()[]


@always_inline
def _record_pal_fns(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    if world.alloc_fn_addr == 0:
        world.alloc_fn_addr = _fn_alloc_to_u64(alloc_fn)
    if world.free_fn_addr == 0:
        world.free_fn_addr = _fn_free_to_u64(free_fn)


@always_inline
def _round_page_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


@always_inline
def _zero_u64_aligned(addr: UInt64, size_bytes: UInt64):
    """Freestanding 256-bit SIMD zero-fill for PAL allocations."""
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    var n_u64 = Int(size_bytes >> 3)
    var z = SIMD[DType.uint64, 4](0)
    var i = 0
    while i + 4 <= n_u64:
        p.unsafe_store(i, z)
        i += 4
    while i < n_u64:
        p[unsafe_offset=i] = 0
        i += 1


@always_inline
def _copy_raw_bytes(dst_addr: UInt64, src_addr: UInt64, n: Int):
    var i = 0
    while i + 8 <= n:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = (
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(src_addr) + i)[]
        )
        i += 8
    while i + 4 <= n:
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = (
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(src_addr) + i)[]
        )
        i += 4
    while i < n:
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = (
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(src_addr) + i)[]
        )
        i += 1


@always_inline
def _zero_raw_bytes(dst_addr: UInt64, n: Int):
    var i = 0
    while i + 8 <= n:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = 0
        i += 8
    while i + 4 <= n:
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = 0
        i += 4
    while i < n:
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = 0
        i += 1


def _make_core_field_desc(
    name: StringSlice, comp_id: UInt32, byte_off: UInt16, dtype: UInt8, col_id: Int, ui_flags: UInt32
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


def _init_core_comp_metadata(mut world: EcsWorld):
    """Registers CompNameEntry and FieldDesc metadata for core planar components cid 0..7."""
    var names = world.comp_names()
    names[unsafe_offset=0] = CompNameEntry.from_slice("Transform")
    names[unsafe_offset=1] = CompNameEntry.from_slice("Velocity")
    names[unsafe_offset=2] = CompNameEntry.from_slice("WorldTransform")
    names[unsafe_offset=3] = CompNameEntry.from_slice("Render")
    names[unsafe_offset=4] = CompNameEntry.from_slice("Hierarchy")
    names[unsafe_offset=5] = CompNameEntry.from_slice("Prefab")
    names[unsafe_offset=6] = CompNameEntry.from_slice("Disabled")
    names[unsafe_offset=7] = CompNameEntry.from_slice("Data")

    var fds = world.field_descs()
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

    var descs = world.comp_descs()
    descs[unsafe_offset=0] = ComponentDesc(0x1001, 0, 0, 0, 0, 0, 0, 12, 64, STORAGE_PLANAR_SOA, 0, -1, 0, 3)
    descs[unsafe_offset=1] = ComponentDesc(0x1002, 0, 0, 0, 0, 0, 1, 12, 64, STORAGE_PLANAR_SOA, 0, -1, 3, 3)
    descs[unsafe_offset=2] = ComponentDesc(0x1003, 0, 0, 0, 0, 0, 2, 12, 64, STORAGE_PLANAR_SOA, 0, -1, 6, 3)
    descs[unsafe_offset=3] = ComponentDesc(0x1004, 0, 0, 0, 0, 0, 3, 24, 64, STORAGE_PLANAR_SOA, 0, -1, 9, 6)
    descs[unsafe_offset=4] = ComponentDesc(0x1005, 0, 0, 0, 0, 0, 4, 0, 1, STORAGE_TAG_ZERO, 0, -1, 0, 0)
    descs[unsafe_offset=5] = ComponentDesc(0x1006, 0, 0, 0, 0, 0, 5, 0, 1, STORAGE_TAG_ZERO, 0, -1, 0, 0)
    descs[unsafe_offset=6] = ComponentDesc(0x1007, 0, 0, 0, 0, 0, 6, 0, 1, STORAGE_TAG_ZERO, 0, -1, 0, 0)
    descs[unsafe_offset=7] = ComponentDesc(0x1008, 0, 0, 0, 0, 0, 7, 4, 64, STORAGE_PLANAR_SOA, 0, -1, 15, 1)
    world.field_desc_count = 16


def ecs_world_init(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    sim_running: UInt32 = 0,
    max_entities: Int = DEFAULT_MAX_ENTITIES,
    free_fn: Optional[FreePagesFn] = None,
) -> Int32:
    """Initializes a lean, pay-for-what-you-use EcsWorld with zero leaks on partial init failure."""
    var cap = (max(max_entities, 1024) + 1) & ~1
    var ent_bytes = _round_page_4k(UInt64(cap * size_of[EntityRecord]()))
    var aux_bytes = _round_page_4k(UInt64(cap * 16 + 128 + MAX_SLAB_SCRATCH * 8))

    var ep = _alloc_raw(alloc_fn, ent_bytes)
    var ap = _alloc_raw(alloc_fn, POOL_ARCHETYPES_BYTES)
    var xp = _alloc_raw(alloc_fn, aux_bytes)
    if ep == 0 or ap == 0 or xp == 0:
        if free_fn:
            var ff = free_fn.value()
            if ep != 0:
                ff(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ep)), ent_bytes)
            if ap != 0:
                ff(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ap)), POOL_ARCHETYPES_BYTES)
            if xp != 0:
                ff(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(xp)), aux_bytes)
        return -1

    _zero_u64_aligned(ep, ent_bytes)
    _zero_u64_aligned(xp + UInt64(cap * 4), UInt64(cap * 4))
    _zero_u64_aligned(ap + UInt64(OFF_COMP_REGISTRY), UInt64(OFF_QUERY_SCRATCH - OFF_COMP_REGISTRY))
    _zero_u64_aligned(ap + UInt64(OFF_FIELD_DESCS), POOL_ARCHETYPES_BYTES - UInt64(OFF_FIELD_DESCS))

    var alloc_addr = _fn_alloc_to_u64(alloc_fn)
    var free_addr: UInt64 = _fn_free_to_u64(free_fn.value()) if free_fn else UInt64(0)

    world = EcsWorld(
        ECS_WORLD_SCHEMA_HASH,
        ep, ent_bytes, ap, xp, aux_bytes, 0, 0, 0, alloc_addr, free_addr,
        RelationStore.empty(),
        0, 0, UInt32(cap), 1, 0, 0, 0, 0, 1, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1, 0, 0, 0, 1, sim_running,
        0.0, 0.048, 0.24, 6.85, 0.0, 1.05, 0.0, INVALID_ENTITY, 0, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, -1, 0,
    )

    var ah = world.arch_hash()
    for i in range(ARCH_HASH_SLOTS):
        ah[unsafe_offset=i] = -1

    var dc = world.depth_clean()
    for d in range(MAX_DEPTH_LEVELS):
        dc[unsafe_offset=d] = 1

    _init_core_comp_metadata(world)

    var base_dyn = COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var base_static = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var pfs = world.prefabs()
    pfs[unsafe_offset=0]  = PrefabTemplate(PREFAB_MONOLITH,     1, 0, base_dyn,    0.95, 1.48, 0.95,  0.42)
    pfs[unsafe_offset=1]  = PrefabTemplate(PREFAB_AMBER,        2, 1, base_dyn,    1.12, 1.12, 1.12,  0.00)
    pfs[unsafe_offset=2]  = PrefabTemplate(PREFAB_EMERALD,      3, 2, base_dyn,    1.22, 1.22, 1.22, -0.52)
    pfs[unsafe_offset=3]  = PrefabTemplate(PREFAB_PEDESTAL,     4, 3, base_static, 6.20, 0.36, 4.60,  0.00)
    pfs[unsafe_offset=4]  = PrefabTemplate(PREFAB_WALL_CRIMSON, 5, 3, base_static, 0.28, 3.10, 4.50,  0.00)
    pfs[unsafe_offset=5]  = PrefabTemplate(PREFAB_WALL_TEAL,    6, 3, base_static, 0.28, 3.10, 4.50,  0.00)
    pfs[unsafe_offset=6]  = PrefabTemplate(PREFAB_WALL_BACK,    7, 3, base_static, 6.20, 3.10, 0.28,  0.00)
    pfs[unsafe_offset=7]  = PrefabTemplate(PREFAB_COLUMN,       7, 4, base_static, 0.62, 2.95, 0.62,  0.00)
    pfs[unsafe_offset=8]  = PrefabTemplate(PREFAB_LIGHT_CANOPY, 8, 5, base_static, 2.80, 0.14, 1.65,  0.00)
    pfs[unsafe_offset=9]  = PrefabTemplate(PREFAB_CHROME_ORB,  10, 1, base_dyn,    0.76, 0.76, 0.76,  0.00)
    pfs[unsafe_offset=10] = PrefabTemplate(PREFAB_GOLD_ORB,     9, 1, base_dyn,    0.68, 0.68, 0.68,  0.00)
    world.prefab_count = 11
    return 0


def ecs_world_destroy(mut world: EcsWorld, free_fn: FreePagesFn):
    if world.archetypes_ptr != 0:
        var archs = world.archetypes()
        for a in range(Int(world.archetype_count)):
            var arch = archs[unsafe_offset=a]
            var cur = arch.head_slab_ptr
            while cur != 0:
                var hdr = slab_header(cur)[]
                var nxt = hdr.next_slab_ptr
                if hdr.cold_slab_ptr != 0 and (hdr.slab_flags & SLAB_FLAG_COLD_DIRECT_PAL) != 0:
                    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(hdr.cold_slab_ptr)), UInt64(hdr.cold_capacity_bytes))
                if (hdr.slab_flags & SLAB_FLAG_DIRECT_PAL) != 0:
                    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(cur)), UInt64(hdr.capacity_bytes))
                cur = nxt
            if arch.slab_ptrs_ptr != 0 and arch.slab_ptrs_cap > 0:
                var arr_bytes = _round_page_4k(UInt64(Int(arch.slab_ptrs_cap) * 8))
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr)), arr_bytes)

        var ret = world.retired_direct_slabs
        while ret != 0:
            var nxt = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ret))[unsafe_offset=0]
            var rbytes = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ret))[unsafe_offset=1]
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ret)), rbytes)
            ret = nxt

        var blocks = world.arena_blocks()
        for b in range(Int(world.arena_block_count)):
            var bp = blocks[unsafe_offset=b]
            if bp != 0:
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(bp)), SLAB_ARENA_BLOCK_BYTES)
        var pools = world.sparse_pools()
        for sp in range(Int(world.sparse_pool_count)):
            sparse_pool_destroy(pools[unsafe_offset=sp], free_fn)
        var d_ptrs = world.depth_level_ptrs()
        var d_caps = world.depth_level_caps()
        for d in range(MAX_DEPTH_LEVELS):
            var dp = d_ptrs[unsafe_offset=d]
            if dp != 0:
                var bytes = _round_page_4k(UInt64(Int(d_caps[unsafe_offset=d]) * size_of[HierarchyNode]()))
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(dp)), bytes)
    relation_store_destroy(world.relations, free_fn)
    if world.entities_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.entities_ptr)), world.entities_bytes)
    if world.archetypes_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.archetypes_ptr)), POOL_ARCHETYPES_BYTES)
    if world.aux_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.aux_ptr)), world.aux_bytes)
    if world.cmds_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.cmds_ptr)), POOL_CMDS_BYTES)
    if world.cmd_payload_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.cmd_payload_ptr)), POOL_CMD_PAYLOAD_BYTES)
    if world.events_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.events_ptr)), POOL_EVENTS_BYTES)
    world = EcsWorld.empty()


@always_inline
def ecs_advance_epoch(mut world: EcsWorld) -> UInt32:
    world.change_epoch += 1
    return world.change_epoch


@always_inline
def ecs_is_alive(world: EcsWorld, entity_id: UInt64) -> Bool:
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities):
        return False
    var rec = world.entities()[unsafe_offset=idx]
    return rec.is_alive() and rec.generation == entity_generation(entity_id)


@always_inline
def _alloc_entity_handle(mut world: EcsWorld) -> UInt64:
    var ents = world.entities()
    var idx: UInt32
    if world.free_count > 0:
        world.free_count -= 1
        idx = world.free_list()[unsafe_offset=Int(world.free_count)]
    else:
        if world.next_entity_index >= world.max_entities:
            return INVALID_ENTITY
        idx = world.next_entity_index
        world.next_entity_index += 1
    var gen = ents[unsafe_offset=Int(idx)].generation
    return make_entity_id(idx, gen)


@always_inline
def _release_unused_entity_slot(mut world: EcsWorld, idx: UInt32):
    world.free_list()[unsafe_offset=Int(world.free_count)] = idx
    world.free_count += 1


# =========================================================================
# Query Cache & Reactive Observers / Component Lifecycle Hooks
# =========================================================================
def ecs_make_query_cache(
    world: EcsWorld,
    slot: Int,
    include_lo: UInt64,
    exclude_lo: UInt64 = COMP_DISABLED | COMP_PREFAB,
    include_hi: UInt64 = 0,
    exclude_hi: UInt64 = 0,
    any_lo: UInt64 = 0,
    any_hi: UInt64 = 0,
) -> QueryCache:
    return QueryCache.create(
        include_lo, exclude_lo, world.query_scratch(slot),
        include_hi, exclude_hi, any_lo, any_hi,
    )


def ecs_make_query_cache_256(
    world: EcsWorld,
    slot: Int,
    include: CompMask256,
    exclude: CompMask256 = CompMask256.from_lo(COMP_DISABLED | COMP_PREFAB),
    any_of: CompMask256 = CompMask256.zero(),
) -> QueryCache:
    return QueryCache.create_256(include, exclude, any_of, world.query_scratch(slot))


def ecs_register_observer(
    mut world: EcsWorld,
    comp_mask: UInt64,
    hook_kind: UInt32,
    fn_addr: UInt64,
    user_ctx: UInt64 = 0,
) -> Int:
    var n = Int(world.observer_count)
    if n >= MAX_OBSERVERS:
        return -1
    world.observers()[unsafe_offset=n] = ObserverEntry(comp_mask, fn_addr, user_ctx, hook_kind, 1)
    world.observer_count = UInt32(n + 1)
    world.observer_mask |= comp_mask
    return n


@always_inline
def _fire_observers(mut world: EcsWorld, comp_bit: UInt64, hook_kind: UInt32, entity_id: UInt64):
    """Zero-cost fast skip when no observer is registered on comp_bit."""
    if (world.observer_mask & comp_bit) == 0:
        return
    var w_addr = UInt64(Int(Pointer(to=world)))
    var obs = world.observers()
    var cid_kind = UInt32(count_trailing_zeros(comp_bit) & 0xFFFF) | (hook_kind << 16)
    for i in range(Int(world.observer_count)):
        var o = obs[unsafe_offset=i]
        if o.active != 0 and o.hook_kind == hook_kind and (o.comp_mask & comp_bit) != 0 and o.fn_addr != 0:
            var fp = Pointer(to=o.fn_addr).unsafe_bitcast[ObserverFn]()[]
            fp(w_addr, o.user_ctx, entity_id, cid_kind)


@always_inline
def _fire_comp_lifecycle(mut world: EcsWorld, comp_id: Int, hook_kind: UInt32, entity_id: UInt64):
    if comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return
    var desc = world.comp_descs()[unsafe_offset=comp_id]
    var w_addr = UInt64(Int(Pointer(to=world)))
    if hook_kind == OBS_ON_ADD:
        if desc.on_add_fn != 0:
            var fp = Pointer(to=desc.on_add_fn).unsafe_bitcast[LifecycleFn]()[]
            fp(w_addr, desc.hook_ctx, entity_id, UInt32(comp_id))
    elif hook_kind == OBS_ON_REMOVE:
        if desc.on_remove_fn != 0:
            var fp = Pointer(to=desc.on_remove_fn).unsafe_bitcast[LifecycleFn]()[]
            fp(w_addr, desc.hook_ctx, entity_id, UInt32(comp_id))
        if desc.dtor_fn != 0 and desc.dtor_fn != desc.on_remove_fn:
            var fp = Pointer(to=desc.dtor_fn).unsafe_bitcast[LifecycleFn]()[]
            fp(w_addr, desc.hook_ctx, entity_id, UInt32(comp_id))
    elif hook_kind == OBS_ON_SET:
        if desc.on_set_fn != 0:
            var fp = Pointer(to=desc.on_set_fn).unsafe_bitcast[LifecycleFn]()[]
            fp(w_addr, desc.hook_ctx, entity_id, UInt32(comp_id))


@always_inline
def _fire_lo_comp_lifecycles(mut world: EcsWorld, comp_mask_lo: UInt64, hook_kind: UInt32, entity_id: UInt64):
    var scan = world.comp_hook_mask_lo & comp_mask_lo
    while scan != 0:
        var cid = Int(count_trailing_zeros(scan))
        scan &= scan - 1
        _fire_comp_lifecycle(world, cid, hook_kind, entity_id)


def verify_ecs_layouts():
    verify_types_layouts()
    verify_registry_layouts()
    verify_sparse_rel_layouts()
    verify_slab_layouts()
    verify_archetype_layouts()
    comptime assert size_of[Archetype]() * MAX_ARCHETYPES <= OFF_ARCH_HASH, "Archetypes overflow hash table offset"
    comptime assert OFF_FIELD_DESCS + MAX_FIELD_DESCS * size_of[FieldDesc]() <= OFF_SCHEDULE_SYSTEMS, "FieldDescs overflow schedule"
    comptime assert OFF_DEPTH_CLEAN + 64 <= OFF_COMP_PLANAR_LAYOUTS, "Depth clean overflows CompPlanarLayout"
    comptime assert OFF_COMP_PLANAR_LAYOUTS + MAX_COMPONENTS * size_of[CompPlanarLayout]() <= OFF_COMP_NAMES, "CompPlanarLayout overflows CompNameEntry"
    comptime assert OFF_COMP_NAMES + MAX_COMPONENTS * size_of[CompNameEntry]() <= Int(POOL_ARCHETYPES_BYTES), "CompNameEntry overflows POOL_ARCHETYPES_BYTES"
    comptime assert size_of[EcsWorld]() <= 4096, "EcsWorld header must fit in 4 KiB"
