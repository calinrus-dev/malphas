from std.sys import size_of
from ecs.registry import CompMask128, CompMask256

comptime ENTITY_PAIR_FLAG: UInt64 = UInt64(1) << 63
comptime ENTITY_GEN_MASK: UInt32 = 0x7FFFFFFF
comptime INVALID_ENTITY: UInt64 = 0
comptime REL_ISA: UInt32 = 1

# Archetype flags (Archetype.arch_flags)
comptime ARCH_FLAG_ADAPTIVE_PLANAR: UInt8 = 1 << 0  # Pure 4B/8B planar user archetype using adaptive 1K..16K SlabArena

# ObserverEntry.comp_id sentinel for legacy 64-bit bitmask observers
comptime OBS_COMP_ID_MASK: UInt16 = 0xFFFF
# Sentinel bit in EcsWorld.comp_hook_mask_lo / observer_mask for zero-cost dynamic (cid >= 64) skip
comptime HOOK_MASK_DYN_SENTINEL: UInt64 = UInt64(1) << 63
# Archetype residency classes (reserved in Archetype.residency)
comptime RESIDENCY_CPU_HOT: UInt8 = 0
comptime RESIDENCY_GPU_SWARM: UInt8 = 1

comptime DEFAULT_MAX_ENTITIES: Int = 4096
comptime MAX_ARCHETYPES: Int = 1024
comptime ARCH_HASH_SLOTS: Int = 2048      # Power-of-two O(1) open-addressing archetype table
comptime MAX_WORLD_HOOKS: Int = 16
comptime MAX_DEPTH_LEVELS: Int = 32       # Deep hierarchies (skeletal rigs, nested UI, 24+ levels)
comptime MAX_OBSERVERS: Int = 32
comptime MAX_QUERY_CACHE_MATCHES: Int = 1024  # Zero silent truncation (matches 100% of archetypes)
comptime MAX_QUERY_CACHES: Int = 64
comptime MAX_WORKERS: Int = 64            # Matches 64-thread PAL JobPool (0..63, zero aliasing)
comptime CMDS_PER_WORKER: Int = 2048      # Lock-free per-worker deferred command rings (131,072 total)
comptime CMD_PAYLOAD_BYTES_PER_WORKER: Int = 65536  # 64 KiB lock-free per-worker payload arena

# Deferred CommandBuffer opcodes (recorded lock-free per worker_id, flushed deterministically)
comptime CMD_NONE: UInt32 = 0
comptime CMD_DESPAWN: UInt32 = 1
comptime CMD_ADD_COMP: UInt32 = 2
comptime CMD_REMOVE_COMP: UInt32 = 3
comptime CMD_SET_POS: UInt32 = 4
comptime CMD_SPAWN: UInt32 = 5
comptime CMD_REPARENT: UInt32 = 6
comptime CMD_DESPAWN_RECURSIVE: UInt32 = 7
comptime CMD_SET_BLOB: UInt32 = 8         # Hot or Cold dynamic blob write from worker payload arena
comptime CMD_SET_SPARSE: UInt32 = 9       # Non-fragmenting SparsePool write from worker payload arena
comptime CMD_ADD_RELATION: UInt32 = 10    # M:N relation add (entity_id, rel_id=comp_id, target=aux_u64, payload=payload_len)
comptime CMD_REMOVE_RELATION: UInt32 = 11 # M:N relation remove (entity_id, rel_id=comp_id, target=aux_u64)
comptime CMD_SEND_EVENT: UInt32 = 12      # Pull event emit (channel=comp_id, a=entity_id, b=aux_u64, u64=extra_u64, f0=x, f1=y)

# Reactive Observer hook kinds
comptime OBS_ON_ADD: UInt32 = 0
comptime OBS_ON_REMOVE: UInt32 = 1
comptime OBS_ON_SET: UInt32 = 2
comptime OBS_ON_REPLACE: UInt32 = 3

# Bit 6 inside EntityRecord.depth_and_alive: O(1) deduplication flag for iterative cascades/BFS
comptime ENTITY_FLAG_QUEUED: UInt8 = 0x40
comptime ENTITY_FLAG_POSITION_SYNCED: UInt8 = 0x80

# <=4 scalar C-ABI args: (world_addr, user_ctx, entity_id, comp_id_and_kind)
comptime ObserverFn = def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None
# 2 scalar C-ABI args: (world_addr, aux_fn_addr)
comptime WorldHookFn = def(UInt64, UInt64) thin abi("C") -> None


@always_inline
def make_entity_id(index: UInt32, generation: UInt32) -> UInt64:
    return UInt64(index) | (UInt64(generation & ENTITY_GEN_MASK) << 32)


@always_inline
def entity_index(entity_id: UInt64) -> UInt32:
    return UInt32(entity_id & 0xFFFFFFFF)


@always_inline
def entity_generation(entity_id: UInt64) -> UInt32:
    return UInt32((entity_id >> 32) & 0x7FFFFFFF)


@always_inline
def make_schema_pair(relation_id: UInt32, target_id: UInt32) -> UInt64:
    """Encodes low-cardinality schema pairs such as (IsA, Prefab) into 64 bits."""
    return ENTITY_PAIR_FLAG | ((UInt64(relation_id) & 0x0FFFFFFF) << 28) | (UInt64(target_id) & 0x0FFFFFFF)


@always_inline
def pair_target_id(pair: UInt64) -> UInt32:
    return UInt32(pair & 0x0FFFFFFF)


@always_inline
def compute_archetype_hash_256(
    w0: UInt64,
    w1: UInt64,
    w2: UInt64,
    w3: UInt64,
    prefab_pair: UInt64,
) -> UInt64:
    var h = (
        w0
        ^ (w1 * 0xBF58476D1CE4E5B9)
        ^ (w2 * 0x94D049BB133111EB)
        ^ (w3 * 0x517CC1B727220A95)
        ^ (prefab_pair * 0x9E3779B97F4A7C15)
    )
    h ^= h >> 33
    h *= 0xFF51AFD7ED558CCD
    h ^= h >> 33
    return h | 1


@always_inline
def compute_archetype_hash(comp_mask_lo: UInt64, comp_mask_hi: UInt64, prefab_pair: UInt64) -> UInt64:
    return compute_archetype_hash_256(comp_mask_lo, comp_mask_hi, 0, 0, prefab_pair)


@fieldwise_init
struct HierarchyNode(TrivialRegisterPassable):
    """
    40-byte node stored in contiguous depth_level wave pools (0..31) instead of splitting
    archetypes per (ChildOf, parent), preserving 100% W=8 SIMD occupancy.
    Caches direct self/parent slab pointers for zero-indirection wave sweeps.
    """
    var self_entity: UInt64
    var parent_entity: UInt64
    var self_slab: UInt64
    var parent_slab: UInt64
    var depth_level: UInt16
    var self_row: UInt16
    var parent_row: UInt16
    var flags: UInt16


@always_inline
def make_depth_alive(depth: Int, alive: Int) -> UInt8:
    return UInt8(((depth & 31) << 1) | (alive & 1))


@fieldwise_init
struct EntityRecord(TrivialRegisterPassable):
    """
    16-byte O(1) entity locator (4 records per 64B cache line):
    caches col0_block = (128 + epoch_col_bytes + ent_col_bytes) >> 6 and 5-bit depth_level (0..31).
    """
    var slab_ptr: UInt64
    var archetype_idx: UInt16
    var row_in_slab: UInt16
    var _pad_u16: UInt16
    var col0_block: UInt8
    var depth_and_alive: UInt8   # bit 0 = alive, bits 1..5 = depth_level (0..31)

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0)

    @always_inline
    def is_alive(self) -> Bool:
        return (self.depth_and_alive & 1) != 0

    @always_inline
    def depth(self) -> Int:
        return Int((self.depth_and_alive >> 1) & 31)

    @always_inline
    def set_depth(mut self, depth: Int):
        """Replaces the depth level and keeps the alive, queued and synced flags."""
        self.depth_and_alive = (self.depth_and_alive & ~UInt8(31 << 1)) | UInt8((depth & 31) << 1)


@fieldwise_init
struct WorldHookEntry(TrivialRegisterPassable):
    """32-byte world lifecycle hook (reset, destroy, snapshot-load) for external modules."""
    var tag_hash: UInt64
    var on_reset_fn: UInt64
    var on_destroy_fn: UInt64
    var on_snapshot_fn: UInt64


@fieldwise_init
struct ArchetypeEdge(TrivialRegisterPassable):
    """Edge-cached O(1) archetype transition edge (add/remove component ID 0..255)."""
    var comp_id: UInt32
    var is_remove: UInt32
    var target_arch: Int32
    var pad0: UInt32


@fieldwise_init
struct Archetype(TrivialRegisterPassable):
    """Strictly 512-byte contiguous archetype with hot/cold chunks and inline edges.

    - 256-bit CompMask256 (w0..w3)
    - Flat contiguous PAL-backed slab_ptrs array (zero linked-list walk, zero 4096-slab truncation)
    - Fixed-tile chunks (8 -> 64 -> 512) for complex entities & L1-packed 1K..16K chunks for lightweight entities
    - True Hot/Cold split: up to 32 hot planar/blob cols (blob_planar_mask) + 32 cold sibling cols
    - Residency class (RESIDENCY_CPU_HOT vs RESIDENCY_GPU_SWARM) + gpu_swarm_pool_idx
    - 12 inline Edge-cached O(1) transition edges
    """
    var archetype_hash: UInt64
    var comp_mask: UInt64              # w0: bits 0..63 (core planar + tags)
    var comp_mask_hi: UInt64           # w1: bits 64..127
    var comp_mask_w2: UInt64           # w2: bits 128..191
    var comp_mask_w3: UInt64           # w3: bits 192..255
    var prefab_pair: UInt64
    var head_slab_ptr: UInt64
    var tail_slab_ptr: UInt64
    var slab_ptrs_ptr: UInt64          # Contiguous PAL-backed UInt64[slab_ptrs_cap]
    var slab_ptrs_cap: UInt32
    var entity_count: UInt32
    var slab_count: UInt32
    var preferred_tier_tiles: UInt16   # Fixed-tile tier: 1 (8) -> 8 (64) -> 64 (512)
    var preferred_tier_kib: UInt16     # Arena tier KiB: 1 -> 2 -> 4 -> 16
    var edge_count: UInt16
    var col_count: UInt16
    var active_col_mask: UInt16
    var blob_col_count: UInt16
    var blob_bytes_per_ent: UInt16
    var cold_blob_col_count: UInt16
    var cold_blob_bytes_per_ent: UInt16
    var residency: UInt8               # RESIDENCY_CPU_HOT (0) or RESIDENCY_GPU_SWARM (1)
    var uniform_4b_leaf_count: UInt8   # Non-zero iff pure 4B-leaf planar SoA (total 4B leaf cols)
    var blob_planar_mask: UInt32       # Bit b == 1 iff hot blob slot b uses STORAGE_TABLE_PLANAR_SOA
    var cold_planar_mask: UInt32       # Bit c == 1 iff cold slot c uses planar SoA layout
    var gpu_swarm_pool_idx: Int32      # GPU_SWARM pool index (-1 on CPU_HOT)
    var planar_gran_tiles: UInt8       # Required tile multiple (1 or 2) for adaptive planar SlabArena
    var arch_flags: UInt8              # ARCH_FLAG_* bits
    var pad2: UInt16
    var pad3: UInt64
    var blob_elem_sizes: SIMD[DType.uint16, 32]
    var cold_blob_elem_sizes: SIMD[DType.uint16, 32]
    var blob_comp_ids: SIMD[DType.uint8, 32]
    var cold_blob_comp_ids: SIMD[DType.uint8, 32]
    var edge0: ArchetypeEdge
    var edge1: ArchetypeEdge
    var edge2: ArchetypeEdge
    var edge3: ArchetypeEdge
    var edge4: ArchetypeEdge
    var edge5: ArchetypeEdge
    var edge6: ArchetypeEdge
    var edge7: ArchetypeEdge
    var edge8: ArchetypeEdge
    var edge9: ArchetypeEdge
    var edge10: ArchetypeEdge
    var edge11: ArchetypeEdge

    @staticmethod
    @always_inline
    def empty() -> Self:
        var e = ArchetypeEdge(0, 0, -1, 0)
        return Self(
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0,
            RESIDENCY_CPU_HOT, 0, 0, 0, -1, 1, 0, 0, 0,
            SIMD[DType.uint16, 32](0),
            SIMD[DType.uint16, 32](0),
            SIMD[DType.uint8, 32](0),
            SIMD[DType.uint8, 32](0),
            e, e, e, e, e, e, e, e, e, e, e, e,
        )

    @always_inline
    def mask128(self) -> CompMask128:
        return CompMask128(self.comp_mask, self.comp_mask_hi)

    @always_inline
    def mask256(self) -> CompMask256:
        return CompMask256(self.comp_mask, self.comp_mask_hi, self.comp_mask_w2, self.comp_mask_w3)

    @always_inline
    def is_adaptive_planar_mode(self) -> Bool:
        return (self.arch_flags & ARCH_FLAG_ADAPTIVE_PLANAR) != 0

    @always_inline
    def is_fixed_tile_mode(self) -> Bool:
        return (self.blob_col_count > 0 or self.cold_blob_col_count > 0) and not self.is_adaptive_planar_mode()

    @always_inline
    def find_blob_slot(self, comp_id: UInt8) -> Int:
        var n = Int(self.blob_col_count)
        for i in range(n):
            if self.blob_comp_ids[i] == comp_id:
                return i
        return -1

    @always_inline
    def find_cold_slot(self, comp_id: UInt8) -> Int:
        var n = Int(self.cold_blob_col_count)
        for i in range(n):
            if self.cold_blob_comp_ids[i] == comp_id:
                return i
        return -1

    @always_inline
    def find_edge(self, comp_id: UInt32, is_remove: UInt32) -> Int32:
        var n = Int(self.edge_count)
        if n > 0 and self.edge0.comp_id == comp_id and self.edge0.is_remove == is_remove:
            return self.edge0.target_arch
        if n > 1 and self.edge1.comp_id == comp_id and self.edge1.is_remove == is_remove:
            return self.edge1.target_arch
        if n > 2 and self.edge2.comp_id == comp_id and self.edge2.is_remove == is_remove:
            return self.edge2.target_arch
        if n > 3 and self.edge3.comp_id == comp_id and self.edge3.is_remove == is_remove:
            return self.edge3.target_arch
        if n > 4 and self.edge4.comp_id == comp_id and self.edge4.is_remove == is_remove:
            return self.edge4.target_arch
        if n > 5 and self.edge5.comp_id == comp_id and self.edge5.is_remove == is_remove:
            return self.edge5.target_arch
        if n > 6 and self.edge6.comp_id == comp_id and self.edge6.is_remove == is_remove:
            return self.edge6.target_arch
        if n > 7 and self.edge7.comp_id == comp_id and self.edge7.is_remove == is_remove:
            return self.edge7.target_arch
        if n > 8 and self.edge8.comp_id == comp_id and self.edge8.is_remove == is_remove:
            return self.edge8.target_arch
        if n > 9 and self.edge9.comp_id == comp_id and self.edge9.is_remove == is_remove:
            return self.edge9.target_arch
        if n > 10 and self.edge10.comp_id == comp_id and self.edge10.is_remove == is_remove:
            return self.edge10.target_arch
        if n > 11 and self.edge11.comp_id == comp_id and self.edge11.is_remove == is_remove:
            return self.edge11.target_arch
        return -1

    @always_inline
    def cache_edge(mut self, comp_id: UInt32, is_remove: UInt32, target_arch: Int32):
        var e = ArchetypeEdge(comp_id, is_remove, target_arch, 0)
        var n = Int(self.edge_count)
        if n == 0:
            self.edge0 = e
            self.edge_count = 1
        elif n == 1:
            self.edge1 = e
            self.edge_count = 2
        elif n == 2:
            self.edge2 = e
            self.edge_count = 3
        elif n == 3:
            self.edge3 = e
            self.edge_count = 4
        elif n == 4:
            self.edge4 = e
            self.edge_count = 5
        elif n == 5:
            self.edge5 = e
            self.edge_count = 6
        elif n == 6:
            self.edge6 = e
            self.edge_count = 7
        elif n == 7:
            self.edge7 = e
            self.edge_count = 8
        elif n == 8:
            self.edge8 = e
            self.edge_count = 9
        elif n == 9:
            self.edge9 = e
            self.edge_count = 10
        elif n == 10:
            self.edge10 = e
            self.edge_count = 11
        elif n == 11:
            self.edge11 = e
            self.edge_count = 12


@fieldwise_init
struct DeferredCommand(TrivialRegisterPassable):
    """48-byte lock-free worker-recorded structural/component/relation/event mutation command."""
    var op: UInt32
    var comp_id: UInt32       # comp_id, rel_id, or event channel_id
    var entity_id: UInt64     # primary entity (or source_entity / entity_a)
    var aux_u64: UInt64       # comp_mask_lo, new_parent, target_entity, or entity_b
    var extra_u64: UInt64     # payload arena offset (CMD_SET_BLOB/SPARSE) or event payload_u64
    var x: Float32            # pos.x or event f0
    var y: Float32            # pos.y or event f1
    var z: Float32            # pos.z
    var payload_len: UInt32   # payload byte length or relation payload_u32


@fieldwise_init
struct ObserverEntry(TrivialRegisterPassable):
    """32-byte reactive hook (OnAdd / OnRemove / OnSet / OnReplace) supporting 64-bit masks and 256-ID comps."""
    var comp_mask: UInt64
    var fn_addr: UInt64
    var user_ctx: UInt64
    var hook_kind: UInt32
    var active: UInt16
    var comp_id: UInt16  # OBS_COMP_ID_MASK (0xFFFF) for comp_mask mode, or 0..255 exact component ID


@fieldwise_init
struct QueryCache(TrivialRegisterPassable):
    """
    112-byte composable 256-bit cached query descriptor:
    supports With (include), Without (exclude), AnyOf (any), across all 256 component IDs.
    """
    var include_lo: UInt64
    var include_hi: UInt64
    var include_w2: UInt64
    var include_w3: UInt64
    var exclude_lo: UInt64
    var exclude_hi: UInt64
    var exclude_w2: UInt64
    var exclude_w3: UInt64
    var any_lo: UInt64
    var any_hi: UInt64
    var any_w2: UInt64
    var any_w3: UInt64
    var matches_ptr: UInt64
    var cached_gen: UInt32
    var match_count: UInt32

    @staticmethod
    @always_inline
    def create(
        include_lo: UInt64,
        exclude_lo: UInt64,
        matches_ptr: UInt64,
        include_hi: UInt64 = 0,
        exclude_hi: UInt64 = 0,
        any_lo: UInt64 = 0,
        any_hi: UInt64 = 0,
        include_w2: UInt64 = 0,
        include_w3: UInt64 = 0,
        exclude_w2: UInt64 = 0,
        exclude_w3: UInt64 = 0,
        any_w2: UInt64 = 0,
        any_w3: UInt64 = 0,
    ) -> Self:
        return Self(
            include_lo, include_hi, include_w2, include_w3,
            exclude_lo, exclude_hi, exclude_w2, exclude_w3,
            any_lo, any_hi, any_w2, any_w3,
            matches_ptr, 0, 0,
        )

    @staticmethod
    @always_inline
    def create_256(
        include: CompMask256,
        exclude: CompMask256,
        any_of: CompMask256,
        matches_ptr: UInt64,
    ) -> Self:
        return Self(
            include.w0, include.w1, include.w2, include.w3,
            exclude.w0, exclude.w1, exclude.w2, exclude.w3,
            any_of.w0, any_of.w1, any_of.w2, any_of.w3,
            matches_ptr, 0, 0,
        )


@always_inline
def archetype_matches(arch: Archetype, qc: QueryCache) -> Bool:
    """Tests one CPU-resident archetype against the include, exclude and any-of masks of `qc`."""
    if arch.residency != RESIDENCY_CPU_HOT:
        return False
    var w0 = arch.comp_mask
    var w1 = arch.comp_mask_hi
    var w2 = arch.comp_mask_w2
    var w3 = arch.comp_mask_w3
    if (
        (w0 & qc.include_lo) != qc.include_lo
        or (w1 & qc.include_hi) != qc.include_hi
        or (w2 & qc.include_w2) != qc.include_w2
        or (w3 & qc.include_w3) != qc.include_w3
    ):
        return False
    if (
        (w0 & qc.exclude_lo)
        | (w1 & qc.exclude_hi)
        | (w2 & qc.exclude_w2)
        | (w3 & qc.exclude_w3)
    ) != 0:
        return False
    return (qc.any_lo | qc.any_hi | qc.any_w2 | qc.any_w3) == 0 or (
        (w0 & qc.any_lo)
        | (w1 & qc.any_hi)
        | (w2 & qc.any_w2)
        | (w3 & qc.any_w3)
    ) != 0


def query_refresh_cache(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
):
    """Refreshes composable 256-bit cached archetype match list ONLY when new archetypes are created."""
    if qc.cached_gen == world_arch_gen:
        return
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var cnt = 0
    for a in range(arch_count):
        if cnt < MAX_QUERY_CACHE_MATCHES and archetype_matches(archetypes[unsafe_offset=a], qc):
            matches[unsafe_offset=cnt] = UInt16(a)
            cnt += 1
    qc.match_count = UInt32(cnt)
    qc.cached_gen = world_arch_gen


def verify_archetype_layouts():
    comptime assert size_of[HierarchyNode]() == 40, "HierarchyNode must be 40 bytes"
    comptime assert size_of[EntityRecord]() == 16, "EntityRecord must be 16 bytes"
    comptime assert size_of[WorldHookEntry]() == 32, "WorldHookEntry must be 32 bytes"
    comptime assert size_of[DeferredCommand]() == 48, "DeferredCommand must be 48 bytes"
    comptime assert size_of[ObserverEntry]() == 32, "ObserverEntry must be 32 bytes"
    comptime assert size_of[QueryCache]() == 112, "QueryCache must be 112 bytes"
    comptime assert size_of[Archetype]() == 512, "Archetype must be strictly 512 bytes"
