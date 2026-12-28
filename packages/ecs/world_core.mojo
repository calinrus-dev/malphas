from std.bit import count_trailing_zeros
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn, verify_types_layouts
from ecs.registry import (
    COMP_FLAG_RETIRED, MAX_COMPONENTS, MAX_FIELD_DESCS, MAX_EVENT_CHANNELS, MAX_RESOURCES, EVENT_CHANNEL_CAP, RESOURCE_DROP,
    RESOURCE_HELD,
    CompMask256, LifecycleFn, FieldDesc, CompPlanarLayout, CompNameEntry,
    ComponentDesc, ResourceOpFn, ResourceSlot, EventChannel, EventRecord, verify_registry_layouts,
)
from ecs.sparse_rel import (
    SparsePoolHeader, RelationStore, sparse_pool_destroy, relation_store_destroy, verify_sparse_rel_layouts,
)
from ecs.slab import (
    SLAB_FLAG_DIRECT_PAL, SLAB_FLAG_COLD_DIRECT_PAL,
    COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, COMP_RENDER, COMP_HIERARCHY, COMP_PREFAB, COMP_DISABLED,
    slab_header, verify_slab_layouts,
)
from ecs.archetype import (
    INVALID_ENTITY, DEFAULT_MAX_ENTITIES, MAX_ARCHETYPES, ARCH_HASH_SLOTS, MAX_WORLD_HOOKS,
    MAX_DEPTH_LEVELS, MAX_OBSERVERS, MAX_QUERY_CACHE_MATCHES, MAX_QUERY_CACHES,
    MAX_WORKERS, CMDS_PER_WORKER, CMD_PAYLOAD_BYTES_PER_WORKER,
    OBS_ON_ADD, OBS_ON_REMOVE, OBS_ON_SET, HOOK_MASK_DYN_SENTINEL,
    ObserverFn, WorldHookFn, HierarchyNode, EntityRecord, WorldHookEntry, Archetype,
    DeferredCommand, ObserverEntry, QueryCache, make_entity_id, entity_index,
    entity_generation, verify_archetype_layouts,
)
from ecs.core_components import CORE_FIELD_COUNT, _init_core_comp_metadata
from ecs.query import IntegrateJobCtx
from ecs.world_layout import (
    ECS_WORLD_SCHEMA_HASH, SNAPSHOT_MAGIC,
    OFF_ARCHETYPES, OFF_ARCH_HASH, OFF_WORLD_HOOKS, OFF_OBSERVERS, OFF_COMP_REGISTRY,
    OFF_SPARSE_POOLS, OFF_RESOURCES, OFF_EVENT_CHANNELS,
    OFF_ARENA_BLOCKS, OFF_QUERY_SCRATCH, OFF_FIELD_DESCS, OFF_WORKER_CMD_COUNTS,
    OFF_DEPTH_LEVEL_PTRS, OFF_DEPTH_LEVEL_CAPS, OFF_DEPTH_COUNTS, OFF_DEPTH_CLEAN,
    OFF_COMP_PLANAR_LAYOUTS, OFF_COMP_NAMES, OFF_FIELD_DEFAULTS,
    POOL_ARCHETYPES_BYTES, POOL_CMDS_BYTES, POOL_CMD_PAYLOAD_BYTES, POOL_EVENTS_BYTES,
    MAX_SLAB_SCRATCH, SLAB_ARENA_BLOCK_BYTES, MAX_ARENA_BLOCKS,
    EntityTelemetry,
)
from ecs.world_memory import (
    _alloc_raw, _fn_alloc_to_u64, _fn_free_to_u64, _round_page_4k,
    _copy_raw_bytes, _zero_raw_bytes, entity_buffer, free_link, free_pages,
)

@fieldwise_init
struct EcsWorld(Movable):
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
    var resource_refused: UInt32  # 1 once a value found no block or slot, 2 once the host has logged it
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
        """One generation per entity index, after the records."""
        # As an offset from `entities()` the sum joins the index of every liveness check and costs lookups 1 %.
        var off = Int(self.max_entities) * size_of[EntityRecord]()
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.entities_ptr) + off)

    @always_inline
    def generation_of(self, idx: Int) -> UInt32:
        return self.generations()[unsafe_offset=idx]

    @always_inline
    def _pool[T: AnyType](self, off: Int) -> Pointer[T, MutUntrackedOrigin]:
        """The table of `T` that `world_layout` places at the `OFF_*` offset `off` of the archetype pool."""
        return Pointer[T, MutUntrackedOrigin](unsafe_from_address=Int(self.archetypes_ptr) + off)

    @always_inline
    def archetypes(self) -> Pointer[Archetype, MutUntrackedOrigin]:
        return self._pool[Archetype](OFF_ARCHETYPES)

    @always_inline
    def arch_hash(self) -> Pointer[Int16, MutUntrackedOrigin]:
        return self._pool[Int16](OFF_ARCH_HASH)

    @always_inline
    def world_hooks(self) -> Pointer[WorldHookEntry, MutUntrackedOrigin]:
        return self._pool[WorldHookEntry](OFF_WORLD_HOOKS)

    @always_inline
    def observers(self) -> Pointer[ObserverEntry, MutUntrackedOrigin]:
        return self._pool[ObserverEntry](OFF_OBSERVERS)

    @always_inline
    def comp_descs(self) -> Pointer[ComponentDesc, MutUntrackedOrigin]:
        return self._pool[ComponentDesc](OFF_COMP_REGISTRY)

    @always_inline
    def field_descs(self) -> Pointer[FieldDesc, MutUntrackedOrigin]:
        return self._pool[FieldDesc](OFF_FIELD_DESCS)

    @always_inline
    def comp_planar_layouts(self) -> Pointer[CompPlanarLayout, MutUntrackedOrigin]:
        return self._pool[CompPlanarLayout](OFF_COMP_PLANAR_LAYOUTS)

    @always_inline
    def comp_names(self) -> Pointer[CompNameEntry, MutUntrackedOrigin]:
        return self._pool[CompNameEntry](OFF_COMP_NAMES)

    @always_inline
    def field_defaults(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return self._pool[UInt64](OFF_FIELD_DEFAULTS)

    @always_inline
    def sparse_pools(self) -> Pointer[SparsePoolHeader, MutUntrackedOrigin]:
        return self._pool[SparsePoolHeader](OFF_SPARSE_POOLS)

    @always_inline
    def resources(self) -> Pointer[ResourceSlot, MutUntrackedOrigin]:
        return self._pool[ResourceSlot](OFF_RESOURCES)

    @always_inline
    def event_channels(self) -> Pointer[EventChannel, MutUntrackedOrigin]:
        return self._pool[EventChannel](OFF_EVENT_CHANNELS)

    @always_inline
    def events(self) -> Pointer[EventRecord, MutUntrackedOrigin]:
        """Two banks of `EVENT_CHANNEL_CAP` records per channel. Only once a channel exists."""
        return Pointer[EventRecord, MutUntrackedOrigin](unsafe_from_address=Int(self.events_ptr))

    @always_inline
    def arena_blocks(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return self._pool[UInt64](OFF_ARENA_BLOCKS)

    @always_inline
    def query_scratch(self, slot: Int) -> UInt64:
        var clamped = slot if slot >= 0 and slot < MAX_QUERY_CACHES else (slot & (MAX_QUERY_CACHES - 1))
        return self.archetypes_ptr + UInt64(OFF_QUERY_SCRATCH + clamped * MAX_QUERY_CACHE_MATCHES * 2)

    @always_inline
    def worker_cmd_count_ptr(self, worker_id: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self._pool[UInt32](OFF_WORKER_CMD_COUNTS + (worker_id & (MAX_WORKERS - 1)) * 64)

    @always_inline
    def worker_payload_used_ptr(self, worker_id: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.worker_cmd_count_ptr(worker_id).unsafe_offset(1)

    @always_inline
    def worker_payload_base(self, worker_id: Int) -> UInt64:
        return self.cmd_payload_ptr + UInt64((worker_id & (MAX_WORKERS - 1)) * CMD_PAYLOAD_BYTES_PER_WORKER)

    @always_inline
    def depth_level_ptrs(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return self._pool[UInt64](OFF_DEPTH_LEVEL_PTRS)

    @always_inline
    def depth_level_caps(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self._pool[UInt32](OFF_DEPTH_LEVEL_CAPS)

    @always_inline
    def depth_counts(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self._pool[UInt32](OFF_DEPTH_COUNTS)

    @always_inline
    def depth_clean(self) -> Pointer[UInt8, MutUntrackedOrigin]:
        return self._pool[UInt8](OFF_DEPTH_CLEAN)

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
        return self.wave_slots()[unsafe_offset=idx] if self.wave_slots_ptr != 0 else UInt32(0)

    @always_inline
    def job_ctx(self) -> Pointer[IntegrateJobCtx, MutUntrackedOrigin]:
        """The job context follows the free list, and the slab scratch follows the context."""
        return self.free_list().unsafe_offset(Int(self.max_entities)).unsafe_bitcast[IntegrateJobCtx]()

    @always_inline
    def slab_scratch(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return self.job_ctx().unsafe_offset(1).unsafe_bitcast[UInt64]()

    @always_inline
    def worker_cmds(self, worker_id: Int) -> Pointer[DeferredCommand, MutUntrackedOrigin]:
        var ring = (worker_id & (MAX_WORKERS - 1)) * CMDS_PER_WORKER
        return Pointer[DeferredCommand, MutUntrackedOrigin](unsafe_from_address=Int(self.cmds_ptr)).unsafe_offset(ring)


@always_inline
def world_at[origin: Origin](world_addr: UInt64) -> Pointer[EcsWorld, origin]:
    """The world whose address a C callback, a job or a query cursor carries."""
    return Pointer[EcsWorld, origin](unsafe_from_address=Int(world_addr))


@always_inline
def _record_pal_fns(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    if world.alloc_fn_addr == 0:
        world.alloc_fn_addr = _fn_alloc_to_u64(alloc_fn)
    if world.free_fn_addr == 0:
        world.free_fn_addr = _fn_free_to_u64(free_fn)


def ecs_world_init(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    max_entities: Int = DEFAULT_MAX_ENTITIES,
    free_fn: Optional[FreePagesFn] = None,
) -> Int32:
    """Initializes a lean, pay-for-what-you-use EcsWorld."""
    var cap = (max(max_entities, 1024) + 1) & ~1
    var ent_bytes = _round_page_4k(UInt64(cap * (size_of[EntityRecord]() + 4)))
    var aux_bytes = _round_page_4k(UInt64(cap * 4 + 128 + MAX_SLAB_SCRATCH * 8))

    # One block, because glibc trims its heap at twice the largest block it has unmapped. Split in three, the
    # tables of a destroyed world pull its chunks over that limit and the next world faults every page in again.
    var ep = _alloc_raw(alloc_fn, ent_bytes + POOL_ARCHETYPES_BYTES + aux_bytes)
    if ep == 0:
        return -1
    var ap = ep + ent_bytes
    var xp = ap + POOL_ARCHETYPES_BYTES

    _zero_raw_bytes(ep, Int(ent_bytes))
    _zero_raw_bytes(ap + UInt64(OFF_WORLD_HOOKS), OFF_QUERY_SCRATCH - OFF_WORLD_HOOKS)
    _zero_raw_bytes(ap + UInt64(OFF_FIELD_DESCS), Int(POOL_ARCHETYPES_BYTES) - OFF_FIELD_DESCS)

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

    _init_core_comp_metadata(world.comp_names(), world.field_descs(), world.comp_descs())
    world.field_desc_count = CORE_FIELD_COUNT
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


def _release_chunks(mut world: EcsWorld, free_fn: FreePagesFn):
    """Frees every chunk, chunk table, arena block and depth bucket."""
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        ref arch = archs[unsafe_offset=a]
        var cur = arch.head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)[]
            if (hdr.slab_flags & SLAB_FLAG_COLD_DIRECT_PAL) != 0:
                free_pages(free_fn, hdr.cold_slab_ptr, UInt64(hdr.cold_capacity_bytes))
            if (hdr.slab_flags & SLAB_FLAG_DIRECT_PAL) != 0:
                free_pages(free_fn, cur, UInt64(hdr.capacity_bytes))
            cur = hdr.next_slab_ptr
        free_pages(free_fn, arch.slab_ptrs_ptr, _round_page_4k(UInt64(arch.slab_ptrs_cap) * 8))

    while world.retired_direct_slabs != 0:
        var slab = world.retired_direct_slabs
        world.retired_direct_slabs = free_link(slab)[]
        free_pages(free_fn, slab, free_link(slab)[unsafe_offset=1])

    var blocks = world.arena_blocks()
    for b in range(Int(world.arena_block_count)):
        free_pages(free_fn, blocks[unsafe_offset=b], SLAB_ARENA_BLOCK_BYTES)
    world.arena_block_count = 0
    world.arena_cur_ptr = 0
    world.arena_end_ptr = 0
    world.free_slab_1k = 0
    world.free_slab_2k = 0
    world.free_slab_4k = 0
    world.free_slab_16k = 0

    var buckets = world.depth_level_ptrs()
    var caps = world.depth_level_caps()
    for d in range(MAX_DEPTH_LEVELS):
        free_pages(
            free_fn, buckets[unsafe_offset=d], _round_page_4k(UInt64(Int(caps[unsafe_offset=d]) * size_of[HierarchyNode]()))
        )
        buckets[unsafe_offset=d] = 0
        caps[unsafe_offset=d] = 0


def ecs_drop_resource(world: EcsWorld, res_id: Int):
    """Destroys the value in a slot, if it holds one. The block stays."""
    ref slot = world.resources()[unsafe_offset=res_id]
    if (slot.flags & RESOURCE_HELD) != 0 and slot.op_fn != 0:
        var op = Pointer(to=slot.op_fn).unsafe_bitcast[ResourceOpFn]()[]
        _ = op(slot.block[NoneType, MutUntrackedOrigin](), RESOURCE_DROP, 0)
    slot.flags &= ~RESOURCE_HELD


def ecs_world_destroy(mut world: EcsWorld, free_fn: FreePagesFn):
    if world.archetypes_ptr != 0:
        _fire_world_hooks_destroy(world, free_fn)  # They can still read resources
        for i in range(Int(world.resource_count)):
            ecs_drop_resource(world, i)
            free_pages(free_fn, world.resources()[unsafe_offset=i].address, UInt64(world.resources()[unsafe_offset=i].size_bytes))
        _release_chunks(world, free_fn)
        var pools = world.sparse_pools()
        for sp in range(Int(world.sparse_pool_count)):
            sparse_pool_destroy(pools[unsafe_offset=sp], free_fn)
    relation_store_destroy(world.relations, free_fn)
    var pool = world.entities_ptr + world.entities_bytes
    if world.archetypes_ptr == pool and world.aux_ptr == pool + POOL_ARCHETYPES_BYTES:
        free_pages(free_fn, world.entities_ptr, world.entities_bytes + POOL_ARCHETYPES_BYTES + world.aux_bytes)
    else:  # A live reload handed over a world from a core that allocated the tables apart.
        free_pages(free_fn, world.entities_ptr, world.entities_bytes)
        free_pages(free_fn, world.archetypes_ptr, POOL_ARCHETYPES_BYTES)
        free_pages(free_fn, world.aux_ptr, world.aux_bytes)
    free_pages(free_fn, world.wave_slots_ptr, _round_page_4k(UInt64(world.max_entities) * 4))
    free_pages(free_fn, world.wave_plan_ptr, world.wave_plan_bytes)
    free_pages(free_fn, world.cmds_ptr, POOL_CMDS_BYTES)
    free_pages(free_fn, world.cmd_payload_ptr, POOL_CMD_PAYLOAD_BYTES)
    free_pages(free_fn, world.events_ptr, POOL_EVENTS_BYTES)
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
def ecs_make_query_cache_256(
    world: EcsWorld,
    slot: Int,
    include: CompMask256,
    exclude: CompMask256 = CompMask256.from_lo(COMP_DISABLED | COMP_PREFAB),
    any_of: CompMask256 = CompMask256.zero(),
) -> QueryCache:
    return QueryCache.create_256(include, exclude, any_of, world.query_scratch(slot))


def ecs_register_observer_comp_id(
    mut world: EcsWorld,
    comp_id: Int,
    hook_kind: UInt32,
    fn_addr: UInt64,
    user_ctx: UInt64 = 0,
) -> Int:
    """Registers a reactive observer on any 256-ID component (0..255). One that is already there keeps its slot."""
    var n = Int(world.observer_count)
    if comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return -1
    var obs = world.observers()
    for i in range(n):
        var o = obs[unsafe_offset=i]
        if Int(o.comp_id) == comp_id and o.hook_kind == hook_kind and o.fn_addr == fn_addr and o.user_ctx == user_ctx:
            return i
    if n >= MAX_OBSERVERS:
        return -1
    var lo_bit = (UInt64(1) << UInt64(comp_id)) if comp_id < 64 else UInt64(0)
    obs[unsafe_offset=n] = ObserverEntry(lo_bit, fn_addr, user_ctx, hook_kind, 1, UInt16(comp_id))
    world.observer_count = UInt32(n + 1)
    world.observer_mask |= lo_bit if comp_id < 64 else HOOK_MASK_DYN_SENTINEL
    return n


def ecs_clear_callbacks(mut world: EcsWorld):
    """Forgets every observer, world hook and component hook. Calls none, because their code may be gone."""
    world.observer_count = 0
    world.observer_mask = 0
    world.world_hook_count = 0
    world.comp_hook_mask_lo = 0
    var descs = world.comp_descs()
    for cid in range(Int(world.comp_count)):
        ref desc = descs[unsafe_offset=cid]
        desc.on_add_fn = 0
        desc.on_remove_fn = 0
        desc.on_set_fn = 0
        desc.dtor_fn = 0
        if (desc.flags & COMP_FLAG_RETIRED) == 0: desc.hook_ctx = 0  # It can point to the former names of a type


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
        if Int(o.comp_id) == comp_id:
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
    comptime assert OFF_RESOURCES + MAX_RESOURCES * size_of[ResourceSlot]() <= OFF_EVENT_CHANNELS, "ResourceSlots overflow the event channels"
    comptime assert OFF_FIELD_DESCS + MAX_FIELD_DESCS * size_of[FieldDesc]() <= OFF_WORKER_CMD_COUNTS, "FieldDescs overflow the command counters"
    comptime assert OFF_DEPTH_CLEAN + 64 <= OFF_COMP_PLANAR_LAYOUTS, "Depth clean overflows CompPlanarLayout"
    comptime assert OFF_COMP_PLANAR_LAYOUTS + MAX_COMPONENTS * size_of[CompPlanarLayout]() <= OFF_COMP_NAMES, "CompPlanarLayout overflows CompNameEntry"
    comptime assert OFF_COMP_NAMES + MAX_COMPONENTS * size_of[CompNameEntry]() <= OFF_FIELD_DEFAULTS, "CompNameEntry overflows the field defaults"
    comptime assert OFF_FIELD_DEFAULTS + MAX_FIELD_DESCS * 8 <= Int(POOL_ARCHETYPES_BYTES), "Field defaults overflow POOL_ARCHETYPES_BYTES"
    comptime assert size_of[EcsWorld]() <= 4096, "EcsWorld header must fit in 4 KiB"
