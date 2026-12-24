from std.memory import OpaquePointer
from std.bit import count_trailing_zeros
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn, verify_types_layouts
from ecs.registry import (
    STORAGE_PLANAR_SOA, STORAGE_TAG_ZERO, DTYPE_F32, DTYPE_U32,
    FIELD_FLAG_GPU_POD, FIELD_FLAG_PLANAR_SOA, FIELD_FLAG_UI_SLIDER,
    FIELD_FLAG_UI_ANGLE, FIELD_FLAG_UI_READONLY, FIELD_FLAG_UI_VEC3_GROUP, FIELD_LEAF_SHIFT,
    MAX_COMPONENTS, MAX_FIELD_DESCS, MAX_EVENT_CHANNELS, EVENT_CHANNEL_CAP,
    CompMask256, LifecycleFn, FieldDesc, CompPlanarLayout, CompNameEntry,
    ComponentDesc, ResourceSlot, EventChannel, verify_registry_layouts,
)
from ecs.sparse_rel import (
    SparsePoolHeader, RelationStore, sparse_pool_destroy, relation_store_destroy, verify_sparse_rel_layouts,
)
from ecs.slab import (
    SLAB_FLAG_DIRECT_PAL, SLAB_FLAG_COLD_DIRECT_PAL,
    COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, COMP_RENDER, COMP_HIERARCHY, COMP_PREFAB, COMP_DISABLED,
    COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_VEL_X, COL_VEL_Y, COL_VEL_Z,
    COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_YAW, COL_PACKED_META, COL_GPU_SLOT, COL_DATA_0, slab_header, verify_slab_layouts,
)
from ecs.archetype import (
    INVALID_ENTITY, DEFAULT_MAX_ENTITIES, MAX_ARCHETYPES, ARCH_HASH_SLOTS, MAX_WORLD_HOOKS,
    MAX_DEPTH_LEVELS, MAX_OBSERVERS, MAX_QUERY_CACHE_MATCHES, MAX_QUERY_CACHES,
    MAX_WORKERS, CMDS_PER_WORKER, CMD_PAYLOAD_BYTES_PER_WORKER,
    OBS_ON_ADD, OBS_ON_REMOVE, OBS_ON_SET, OBS_COMP_ID_MASK, HOOK_MASK_DYN_SENTINEL,
    ObserverFn, WorldHookFn, HierarchyNode, EntityRecord, WorldHookEntry, Archetype,
    DeferredCommand, ObserverEntry, QueryCache, make_entity_id, entity_index,
    entity_generation, verify_archetype_layouts,
)
from ecs.query import IntegrateJobCtx
from ecs.world_layout import (
    ECS_WORLD_SCHEMA_HASH, SNAPSHOT_MAGIC,
    OFF_ARCHETYPES, OFF_ARCH_HASH, OFF_WORLD_HOOKS, OFF_OBSERVERS, OFF_COMP_REGISTRY,
    OFF_SPARSE_POOLS, OFF_RESOURCES, OFF_RESOURCE_ARENA, OFF_EVENT_CHANNELS,
    OFF_ARENA_BLOCKS, OFF_QUERY_SCRATCH, OFF_FIELD_DESCS, OFF_WORKER_CMD_COUNTS,
    OFF_DEPTH_LEVEL_PTRS, OFF_DEPTH_LEVEL_CAPS, OFF_DEPTH_COUNTS, OFF_DEPTH_CLEAN,
    OFF_COMP_PLANAR_LAYOUTS, OFF_COMP_NAMES,
    POOL_ARCHETYPES_BYTES, POOL_CMDS_BYTES, POOL_CMD_PAYLOAD_BYTES, POOL_EVENTS_BYTES,
    MAX_SLAB_SCRATCH, SLAB_ARENA_BLOCK_BYTES, MAX_ARENA_BLOCKS,
    fnv1a_64, EntityTelemetry,
)

@fieldwise_init
struct EcsWorld(Copyable, Movable):
    """Malphas Planar ECS standalone freestanding world container.

    Supports 256-bit dynamic components (planar SIMD, per-field SoA, AoS, cold siblings,
    sparse pools), fixed-tile chunks, 16-worker deferred commands, 32-level depth waves,
    and atomic exact-handle binary snapshots.
    """
    var schema_hash: UInt64
    var entities_ptr: UInt64
    var entities_bytes: UInt64
    var archetypes_ptr: UInt64
    var aux_ptr: UInt64
    var aux_bytes: UInt64
    var wave_slots_ptr: UInt64
    var wave_plan_ptr: UInt64
    var wave_plan_bytes: UInt64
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
    var archetype_count: UInt32
    var archetype_generation: UInt32
    var comp_count: UInt32
    var field_desc_count: UInt32
    var sparse_pool_count: UInt32
    var resource_count: UInt32
    var resource_arena_used: UInt32
    var event_channel_count: UInt32
    var world_hook_count: UInt32
    var observer_count: UInt32
    var observer_mask: UInt64
    var comp_hook_mask_lo: UInt64
    var change_epoch: UInt32
    var waves_dirty: UInt32
    var wave_plan_dirty: UInt32
    var total_promotions: UInt32
    var last_flushed_tiles: UInt32
    var last_worker_count: UInt32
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
    # Query loops alive now. Rows must stay where they are for them, so the calls that would move or free one refuse.
    var readers: UInt32
    # `ecs_propagate_waves` has seen every rotation written up to this epoch.
    var rotation_epoch: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            RelationStore.empty(),
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            1, 0, 1, 0, 0, 1, 0,
            0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, -1, 0, 0, 0,
        )

    @always_inline
    def entities(self) -> Pointer[EntityRecord, MutUntrackedOrigin]:
        return Pointer[EntityRecord, MutUntrackedOrigin](unsafe_from_address=Int(self.entities_ptr))

    @always_inline
    def generations(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        var off = Int(self.max_entities) * size_of[EntityRecord]()
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.entities_ptr) + off)

    @always_inline
    def generation_of(self, idx: Int) -> UInt32:
        return self.generations()[unsafe_offset=idx]

    @always_inline
    def archetypes(self) -> Pointer[Archetype, MutUntrackedOrigin]:
        return Pointer[Archetype, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_ARCHETYPES)

    @always_inline
    def arch_hash(self) -> Pointer[Int16, MutUntrackedOrigin]:
        return Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_ARCH_HASH)

    @always_inline
    def world_hooks(self) -> Pointer[WorldHookEntry, MutUntrackedOrigin]:
        return Pointer[WorldHookEntry, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + OFF_WORLD_HOOKS)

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
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.wave_slots_ptr))

    @always_inline
    def wave_slot_of(self, idx: Int) -> UInt32:
        if self.wave_slots_ptr == 0:
            return 0
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.wave_slots_ptr))[unsafe_offset=idx]

    @always_inline
    def job_ctx(self) -> Pointer[IntegrateJobCtx, MutUntrackedOrigin]:
        var off = Int(self.max_entities) * 4
        return Pointer[IntegrateJobCtx, MutUntrackedOrigin](unsafe_from_address=Int(self.aux_ptr) + off)

    @always_inline
    def slab_scratch(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        var off = Int(self.max_entities) * 4 + 128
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
    max_entities: Int = DEFAULT_MAX_ENTITIES,
    free_fn: Optional[FreePagesFn] = None,
) -> Int32:
    """Initializes a lean, pay-for-what-you-use EcsWorld with zero leaks on partial init failure."""
    var cap = (max(max_entities, 1024) + 1) & ~1
    var ent_bytes = _round_page_4k(UInt64(cap * (size_of[EntityRecord]() + 4)))
    var aux_bytes = _round_page_4k(UInt64(cap * 4 + 128 + MAX_SLAB_SCRATCH * 8))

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
    _zero_u64_aligned(ap + UInt64(OFF_WORLD_HOOKS), UInt64(OFF_QUERY_SCRATCH - OFF_WORLD_HOOKS))
    _zero_u64_aligned(ap + UInt64(OFF_FIELD_DESCS), POOL_ARCHETYPES_BYTES - UInt64(OFF_FIELD_DESCS))

    var alloc_addr = _fn_alloc_to_u64(alloc_fn)
    var free_addr: UInt64 = _fn_free_to_u64(free_fn.value()) if free_fn else UInt64(0)

    world = EcsWorld(
        ECS_WORLD_SCHEMA_HASH,
        ep, ent_bytes, ap, xp, aux_bytes, 0, 0, 0, 0, 0, 0, alloc_addr, free_addr,
        RelationStore.empty(),
        0, 0, UInt32(cap), 1, 0, 0, 0, 1, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1, 0, 1, 0, 0, 1, 0,
        0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, -1, 0, 0, 0,
    )

    var ah = world.arch_hash()
    for i in range(ARCH_HASH_SLOTS):
        ah[unsafe_offset=i] = -1

    var dc = world.depth_clean()
    for d in range(MAX_DEPTH_LEVELS):
        dc[unsafe_offset=d] = 1

    _init_core_comp_metadata(world)
    return 0


def ecs_register_world_hook(
    mut world: EcsWorld,
    tag_hash: UInt64,
    on_reset_fn: UInt64,
    on_destroy_fn: UInt64,
    on_snapshot_fn: UInt64 = 0,
) -> Int:
    """Idempotently registers world reset/destroy/snapshot lifecycle callbacks for external modules."""
    if world.archetypes_ptr == 0 or tag_hash == 0:
        return -1
    var hooks = world.world_hooks()
    var n = Int(world.world_hook_count)
    for i in range(n):
        if hooks[unsafe_offset=i].tag_hash == tag_hash:
            hooks[unsafe_offset=i] = WorldHookEntry(tag_hash, on_reset_fn, on_destroy_fn, on_snapshot_fn)
            return i
    if n >= MAX_WORLD_HOOKS:
        return -1
    hooks[unsafe_offset=n] = WorldHookEntry(tag_hash, on_reset_fn, on_destroy_fn, on_snapshot_fn)
    world.world_hook_count = UInt32(n + 1)
    return n


def _fire_world_hooks_reset(mut world: EcsWorld, free_fn: FreePagesFn):
    if world.archetypes_ptr == 0 or world.world_hook_count == 0:
        return
    var w_addr = UInt64(Int(Pointer(to=world)))
    var f_addr = _fn_free_to_u64(free_fn)
    var hooks = world.world_hooks()
    for i in range(Int(world.world_hook_count)):
        var fn_addr = hooks[unsafe_offset=i].on_reset_fn
        if fn_addr != 0:
            var fp = Pointer(to=fn_addr).unsafe_bitcast[WorldHookFn]()[]
            fp(w_addr, f_addr)


def _fire_world_hooks_destroy(mut world: EcsWorld, free_fn: FreePagesFn):
    if world.archetypes_ptr == 0 or world.world_hook_count == 0:
        return
    var w_addr = UInt64(Int(Pointer(to=world)))
    var f_addr = _fn_free_to_u64(free_fn)
    var hooks = world.world_hooks()
    for i in range(Int(world.world_hook_count)):
        var fn_addr = hooks[unsafe_offset=i].on_destroy_fn
        if fn_addr != 0:
            var fp = Pointer(to=fn_addr).unsafe_bitcast[WorldHookFn]()[]
            fp(w_addr, f_addr)


def _fire_world_hooks_snapshot(mut world: EcsWorld, alloc_fn: AllocPagesFn):
    if world.archetypes_ptr == 0 or world.world_hook_count == 0:
        return
    var w_addr = UInt64(Int(Pointer(to=world)))
    var a_addr = _fn_alloc_to_u64(alloc_fn)
    var hooks = world.world_hooks()
    for i in range(Int(world.world_hook_count)):
        var fn_addr = hooks[unsafe_offset=i].on_snapshot_fn
        if fn_addr != 0:
            var fp = Pointer(to=fn_addr).unsafe_bitcast[WorldHookFn]()[]
            fp(w_addr, a_addr)


def ecs_world_destroy(mut world: EcsWorld, free_fn: FreePagesFn):
    if world.archetypes_ptr != 0:
        _fire_world_hooks_destroy(world, free_fn)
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
    if world.wave_slots_ptr != 0:
        var ws_bytes = _round_page_4k(UInt64(Int(world.max_entities) * 4))
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.wave_slots_ptr)), ws_bytes)
    if world.wave_plan_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr)), world.wave_plan_bytes)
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
    return rec.is_alive() and world.generation_of(idx) == entity_generation(entity_id)


@always_inline
def _alloc_entity_handle(mut world: EcsWorld) -> UInt64:
    var idx: UInt32
    if world.free_count > 0:
        world.free_count -= 1
        idx = world.free_list()[unsafe_offset=Int(world.free_count)]
    else:
        if world.next_entity_index >= world.max_entities:
            return INVALID_ENTITY
        idx = world.next_entity_index
        world.next_entity_index += 1
    var gen = world.generation_of(Int(idx))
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
    world.observers()[unsafe_offset=n] = ObserverEntry(comp_mask, fn_addr, user_ctx, hook_kind, 1, OBS_COMP_ID_MASK)
    world.observer_count = UInt32(n + 1)
    world.observer_mask |= comp_mask
    return n


def ecs_register_observer_comp_id(
    mut world: EcsWorld,
    comp_id: Int,
    hook_kind: UInt32,
    fn_addr: UInt64,
    user_ctx: UInt64 = 0,
) -> Int:
    """Registers a reactive observer on any 256-ID component (0..255)."""
    var n = Int(world.observer_count)
    if n >= MAX_OBSERVERS or comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return -1
    var lo_bit = (UInt64(1) << UInt64(comp_id)) if comp_id < 64 else UInt64(0)
    world.observers()[unsafe_offset=n] = ObserverEntry(lo_bit, fn_addr, user_ctx, hook_kind, 1, UInt16(comp_id))
    world.observer_count = UInt32(n + 1)
    world.observer_mask |= lo_bit if comp_id < 64 else HOOK_MASK_DYN_SENTINEL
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
def _fire_observers_comp_id(mut world: EcsWorld, comp_id: Int, hook_kind: UInt32, entity_id: UInt64):
    """Zero-cost fast skip for 256-ID component observers (bits 0..63 + dynamic 64..255)."""
    if comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return
    if comp_id < 64:
        if (world.observer_mask & (UInt64(1) << UInt64(comp_id))) == 0:
            return
    elif (world.observer_mask & HOOK_MASK_DYN_SENTINEL) == 0:
        return
    var w_addr = UInt64(Int(Pointer(to=world)))
    var obs = world.observers()
    var cid_kind = UInt32(comp_id & 0xFFFF) | (hook_kind << 16)
    for i in range(Int(world.observer_count)):
        var o = obs[unsafe_offset=i]
        if o.active == 0 or o.hook_kind != hook_kind or o.fn_addr == 0:
            continue
        var matched = Int(o.comp_id) == comp_id
        if not matched and o.comp_id == OBS_COMP_ID_MASK and comp_id < 64:
            matched = (o.comp_mask & (UInt64(1) << UInt64(comp_id))) != 0
        if matched:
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


@always_inline
def _has_callbacks(world: EcsWorld, m: CompMask256) -> Bool:
    return ((world.observer_mask | world.comp_hook_mask_lo) & (m.w0 | HOOK_MASK_DYN_SENTINEL)) != 0


@always_inline
def _has_comp_callbacks(world: EcsWorld, comp_id: Int) -> Bool:
    var bit = UInt64(1) << UInt64(comp_id) if comp_id < 64 else HOOK_MASK_DYN_SENTINEL
    return ((world.observer_mask | world.comp_hook_mask_lo) & bit) != 0


def _fire_entity_callbacks(mut world: EcsWorld, m: CompMask256, hook_kind: UInt32, entity_id: UInt64):
    """Runs the observers and then the lifecycle hooks of every component and tag in `m`."""
    _fire_observers(world, m.w0, hook_kind, entity_id)
    if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
        for cid in range(64, Int(world.comp_count)):
            if m.has(cid):
                _fire_observers_comp_id(world, cid, hook_kind, entity_id)
    _fire_lo_comp_lifecycles(world, m.w0, hook_kind, entity_id)
    if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
        for cid in range(64, Int(world.comp_count)):
            if m.has(cid):
                _fire_comp_lifecycle(world, cid, hook_kind, entity_id)


def verify_ecs_layouts():
    verify_types_layouts()
    verify_registry_layouts()
    verify_sparse_rel_layouts()
    verify_slab_layouts()
    verify_archetype_layouts()
    comptime assert size_of[Archetype]() * MAX_ARCHETYPES <= OFF_ARCH_HASH, "Archetypes overflow hash table offset"
    comptime assert OFF_FIELD_DESCS + MAX_FIELD_DESCS * size_of[FieldDesc]() <= OFF_WORKER_CMD_COUNTS, "FieldDescs overflow the command counters"
    comptime assert OFF_DEPTH_CLEAN + 64 <= OFF_COMP_PLANAR_LAYOUTS, "Depth clean overflows CompPlanarLayout"
    comptime assert OFF_COMP_PLANAR_LAYOUTS + MAX_COMPONENTS * size_of[CompPlanarLayout]() <= OFF_COMP_NAMES, "CompPlanarLayout overflows CompNameEntry"
    comptime assert OFF_COMP_NAMES + MAX_COMPONENTS * size_of[CompNameEntry]() <= Int(POOL_ARCHETYPES_BYTES), "CompNameEntry overflows POOL_ARCHETYPES_BYTES"
    comptime assert size_of[EcsWorld]() <= 4096, "EcsWorld header must fit in 4 KiB"
