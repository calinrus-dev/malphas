from std.memory import OpaquePointer
from std.bit import count_trailing_zeros
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from math.vec import TILE_WIDTH
from ecs.sparse_rel import (
    WILDCARD_TARGET, RelationEdge, relation_store_ensure_edge_cap, relation_add_pair, relation_remove_pair,
)
from ecs.slab import (
    COMP_TRANSFORM, COMP_WORLD, COMP_HIERARCHY,
    COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z,
    slab_header, slab_planar_base, slab_col_f32, slab_mark_row_epoch,
)
from ecs.archetype import (
    ENTITY_FLAG_QUEUED, INVALID_ENTITY, MAX_DEPTH_LEVELS, HierarchyNode, EntityRecord, entity_index, entity_generation,
)
from ecs.world_core import EcsWorld, _alloc_raw, _round_page_4k, _copy_raw_bytes, ecs_is_alive
from ecs.world_storage import _ensure_relations_init, _ensure_wave_slots, ecs_has_relation
from ecs.world_basis import BasisCols, BasisPass, orient_rows
from ecs.world_wave_plan import _wave_plan_matches, _compile_wave_plan, _execute_wave_plan

comptime WAVE_COMPS = COMP_TRANSFORM | COMP_WORLD


# =========================================================================
# 32-Level Dynamic Hierarchy Wave Buckets (Pay-for-What-You-Use + Self-Heal)
# =========================================================================
def _depth_bucket_ensure(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, d: Int) -> Bool:
    var d_ptrs = world.depth_level_ptrs()
    var d_caps = world.depth_level_caps()
    var d_cnts = world.depth_counts()
    var cur_cap = Int(d_caps[unsafe_offset=d])
    var cur_cnt = Int(d_cnts[unsafe_offset=d])
    if cur_cnt < cur_cap and d_ptrs[unsafe_offset=d] != 0:
        return True
    var new_cap = 256 if cur_cap == 0 else cur_cap * 2
    var new_bytes = _round_page_4k(UInt64(new_cap * size_of[HierarchyNode]()))
    var new_ptr = _alloc_raw(alloc_fn, new_bytes)
    if new_ptr == 0:
        return False
    var old_ptr = d_ptrs[unsafe_offset=d]
    if old_ptr != 0 and cur_cnt > 0:
        _copy_raw_bytes(new_ptr, old_ptr, cur_cnt * size_of[HierarchyNode]())
        var old_bytes = _round_page_4k(UInt64(cur_cap * size_of[HierarchyNode]()))
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(old_ptr)), old_bytes)
    d_ptrs[unsafe_offset=d] = new_ptr
    d_caps[unsafe_offset=d] = UInt32(new_cap)
    return True


def _depth_bucket_add(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    entity_id: UInt64,
    parent_entity: UInt64,
    self_slab: UInt64,
    self_row: UInt16,
    parent_slab: UInt64,
    parent_row: UInt16,
    depth: Int,
) -> Int32:
    var d = min(max(depth, 0), MAX_DEPTH_LEVELS - 1)
    if not _ensure_wave_slots(world, alloc_fn) or not _depth_bucket_ensure(world, alloc_fn, free_fn, d):
        return -1
    var counts = world.depth_counts()
    var cnt = Int(counts[unsafe_offset=d])
    var bucket = world.depth_bucket_at(d)
    # flags stores exact contiguous same-slab, same-parent, consecutive-row run length ending here
    var run: UInt16 = 1
    if cnt > 0:
        var prev = bucket[unsafe_offset=cnt - 1]
        if prev.self_slab == self_slab and Int(prev.self_row) + 1 == Int(self_row):
            if d == 0 or (
                prev.parent_entity == parent_entity
                and prev.parent_slab == parent_slab
                and prev.parent_row == parent_row
            ):
                run = UInt16(min(Int(prev.flags) + 1, 65535))
    bucket[unsafe_offset=cnt] = HierarchyNode(
        entity_id, parent_entity, self_slab, parent_slab, UInt16(d), self_row, parent_row, run
    )
    counts[unsafe_offset=d] = UInt32(cnt + 1)
    world.wave_plan_dirty = 1
    return Int32(cnt)


def _depth_bucket_remove(mut world: EcsWorld, wave_slot: Int32, depth: Int):
    if wave_slot < 0:
        return
    var d = min(max(depth, 0), MAX_DEPTH_LEVELS - 1)
    var counts = world.depth_counts()
    var cnt = Int(counts[unsafe_offset=d])
    var slot = Int(wave_slot)
    if slot >= cnt or world.depth_level_ptrs()[unsafe_offset=d] == 0:
        return
    var bucket = world.depth_bucket_at(d)
    var last = cnt - 1
    if slot != last:
        var moved = bucket[unsafe_offset=last]
        bucket[unsafe_offset=slot] = moved
        var midx = Int(entity_index(moved.self_entity))
        if world.wave_slots_ptr != 0:
            world.wave_slots()[unsafe_offset=midx] = UInt32(slot + 1)
        world.depth_clean()[unsafe_offset=d] = 0
    counts[unsafe_offset=d] = UInt32(last)
    world.wave_plan_dirty = 1


def _detach_hierarchy_node(mut world: EcsWorld, entity_idx: Int):
    """Drops an entity's wave node. An entity without a node always has depth 0."""
    var ws1 = world.wave_slot_of(entity_idx)
    if ws1 > 0:
        var ents = world.entities()
        _depth_bucket_remove(world, Int32(ws1 - 1), ents[unsafe_offset=entity_idx].depth())
        world.wave_slots()[unsafe_offset=entity_idx] = 0
        ents[unsafe_offset=entity_idx].set_depth(0)
        world.waves_dirty = 1


def _heal_depth_bucket(mut world: EcsWorld, d: Int):
    """
    Self-healing O(N) run-length pass: recomputes exact contiguous same-slab/same-parent/consecutive-row
    run lengths in HierarchyNode.flags and restores depth_clean[d] = 1 so full W=8 SIMD wave throughput
    recovers automatically after despawns, transitions, or reparenting.
    """
    var cnt = Int(world.depth_counts()[unsafe_offset=d])
    if cnt <= 0 or world.depth_level_ptrs()[unsafe_offset=d] == 0:
        world.depth_clean()[unsafe_offset=d] = 1
        return
    var bucket = world.depth_bucket_at(d)
    var prev = bucket[unsafe_offset=0]
    var run = 1
    prev.flags = UInt16(1)
    bucket[unsafe_offset=0] = prev
    for i in range(1, cnt):
        var cur = bucket[unsafe_offset=i]
        var same_run = (
            cur.self_slab != 0
            and prev.self_slab == cur.self_slab
            and Int(prev.self_row) + 1 == Int(cur.self_row)
        )
        if same_run and d > 0:
            same_run = (
                cur.parent_slab != 0
                and prev.parent_slab == cur.parent_slab
                and prev.parent_row == cur.parent_row
                and prev.parent_entity == cur.parent_entity
            )
        if same_run:
            run = min(run + 1, 65535)
        else:
            run = 1
        cur.flags = UInt16(run)
        bucket[unsafe_offset=i] = cur
        prev = cur
    world.depth_clean()[unsafe_offset=d] = 1


@always_inline
def _sync_node_self_ptr(mut world: EcsWorld, entity_idx: Int, rec: EntityRecord):
    var ws1 = world.wave_slot_of(entity_idx)
    if ws1 > 0:
        var d = rec.depth()
        if world.depth_level_ptrs()[unsafe_offset=d] != 0:
            var bucket = world.depth_bucket_at(d)
            var slot = Int(ws1 - 1)
            var node = bucket[unsafe_offset=slot]
            node.self_slab = rec.slab_ptr
            node.self_row = rec.row_in_slab
            bucket[unsafe_offset=slot] = node
            world.wave_plan_dirty = 1


def _refresh_parent_wave_ptrs(mut world: EcsWorld):
    if world.waves_dirty == 0:
        return
    var ents = world.entities()
    var max_e = Int(world.max_entities)
    var counts = world.depth_counts()
    var d_ptrs = world.depth_level_ptrs()
    for d in range(1, MAX_DEPTH_LEVELS):
        var cnt = Int(counts[unsafe_offset=d])
        if cnt == 0 or d_ptrs[unsafe_offset=d] == 0:
            continue
        var bucket = world.depth_bucket_at(d)
        for i in range(cnt):
            var node = bucket[unsafe_offset=i]
            var pidx = Int(entity_index(node.parent_entity))
            if pidx > 0 and pidx < max_e:
                var prec = ents[unsafe_offset=pidx]
                if prec.is_alive() and world.generation_of(pidx) == entity_generation(node.parent_entity):
                    node.parent_slab = prec.slab_ptr
                    node.parent_row = prec.row_in_slab
                else:
                    node.parent_slab = 0
                    node.parent_row = 0
            else:
                node.parent_slab = 0
                node.parent_row = 0
            bucket[unsafe_offset=i] = node
    world.waves_dirty = 0
    world.wave_plan_dirty = 1


def _is_ancestor_of(world: EcsWorld, candidate_anc: UInt64, node_entity: UInt64) -> Bool:
    """Bounded cycle check walking parent pointers; fails closed (True) if step budget exhausts."""
    if world.wave_slots_ptr == 0:
        return False
    var ents = world.entities()
    var max_e = Int(world.max_entities)
    var ws = world.wave_slots()
    var d_ptrs = world.depth_level_ptrs()
    var max_steps = Int(world.alive_entity_count) + 2
    var cur = node_entity
    var steps = 0
    while cur != INVALID_ENTITY and steps < max_steps:
        if cur == candidate_anc:
            return True
        var idx = Int(entity_index(cur))
        if idx <= 0 or idx >= max_e:
            return False
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive() or world.generation_of(idx) != entity_generation(cur):
            return False
        var ws1 = ws[unsafe_offset=idx]
        if ws1 == 0 or d_ptrs[unsafe_offset=rec.depth()] == 0:
            return False
        cur = world.depth_bucket_at(rec.depth())[unsafe_offset=Int(ws1 - 1)].parent_entity
        steps += 1
    return cur != INVALID_ENTITY


def _subtree_fits(world: EcsWorld, entity: UInt64, depth: Int) -> Bool:
    """Check proposed depths before moving any wave entries. Recursion stops at the depth limit."""
    if depth >= MAX_DEPTH_LEVELS:
        return False
    if world.relations.edges_ptr == 0:
        return True
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))
    var heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))
    var cur = Int(heads[unsafe_offset=Int(entity_index(entity))])
    while cur >= 0:
        var edge = edges[unsafe_offset=cur]
        if edge.rel_id == world.childof_rel_id and ecs_is_alive(world, edge.source_entity):
            if not _subtree_fits(world, edge.source_entity, depth + 1):
                return False
        cur = Int(edge.next_tgt_edge)
    return True


def _ensure_root_in_wave0(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    entity_id: UInt64,
):
    """Registers a root parent into depth_bucket[0] if not yet tracked in wave_slots."""
    var idx = Int(entity_index(entity_id))
    if world.wave_slot_of(idx) > 0:
        return
    var rec = world.entities()[unsafe_offset=idx]
    var ws = _depth_bucket_add(
        world, alloc_fn, free_fn, entity_id, INVALID_ENTITY,
        rec.slab_ptr, rec.row_in_slab, 0, 0, 0,
    )
    if world.wave_slots_ptr != 0:
        world.wave_slots()[unsafe_offset=idx] = UInt32(ws + 1) if ws >= 0 else UInt32(0)


def ecs_attach_hierarchy_node(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    child_entity: UInt64,
    parent_entity: UInt64 = INVALID_ENTITY,
) -> Bool:
    """Fast O(1) spawn-time hierarchy attachment for user ChildOf entities (core or planar components)."""
    if not ecs_is_alive(world, child_entity) or child_entity == parent_entity:
        return False
    var ents = world.entities()
    var cidx = Int(entity_index(child_entity))
    var crec = ents[unsafe_offset=cidx]
    var depth = 0
    var p_slab: UInt64 = 0
    var p_row: UInt16 = 0
    var valid_p = parent_entity != INVALID_ENTITY and ecs_is_alive(world, parent_entity)
    if valid_p:
        var pidx = Int(entity_index(parent_entity))
        if world.wave_slot_of(pidx) == 0:
            _ensure_root_in_wave0(world, alloc_fn, free_fn, parent_entity)
        var prec = ents[unsafe_offset=pidx]
        depth = prec.depth() + 1
        if depth >= MAX_DEPTH_LEVELS:
            return False
        p_slab = prec.slab_ptr
        p_row = prec.row_in_slab
    var ws = _depth_bucket_add(
        world, alloc_fn, free_fn, child_entity, parent_entity if valid_p else INVALID_ENTITY,
        crec.slab_ptr, crec.row_in_slab, p_slab, p_row, depth,
    )
    if ws < 0:
        return False
    if world.wave_slots_ptr != 0:
        world.wave_slots()[unsafe_offset=cidx] = UInt32(ws + 1)
    crec.set_depth(depth)
    ents[unsafe_offset=cidx] = crec
    if valid_p and _ensure_relations_init(world, alloc_fn, free_fn):
        if world.relations.free_edge_head < 0 and world.relations.edge_used >= world.relations.edge_cap:
            _ = relation_store_ensure_edge_cap(world.relations, alloc_fn, free_fn)
        _ = relation_add_pair(world.relations, child_entity, world.childof_rel_id, parent_entity)
    return True


def ecs_reparent(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    child_entity: UInt64,
    new_parent_entity: UInt64,
    require_core_comps: Bool = True,
) -> Bool:
    """
    Cycle-checked dynamic reparenting across 32 depth levels:
    rejects self-parenting, dead parents, depth overflows, and ancestor cycles; updates child
    and all descendants via unbounded RelationStore BFS (supports both core and user planar entities).
    """
    if not ecs_is_alive(world, child_entity) or child_entity == new_parent_entity:
        return False
    var ents = world.entities()
    var archs = world.archetypes()
    var cidx = Int(entity_index(child_entity))
    var crec = ents[unsafe_offset=cidx]
    if require_core_comps:
        var req_child = COMP_HIERARCHY | COMP_TRANSFORM | COMP_WORLD
        if (archs[unsafe_offset=Int(crec.archetype_idx)].comp_mask & req_child) != req_child:
            return False
    var valid_p = False
    var new_depth: Int = 0
    var p_slab: UInt64 = 0
    var p_row: UInt16 = 0
    if new_parent_entity != INVALID_ENTITY:
        if not ecs_is_alive(world, new_parent_entity):
            return False
        var pidx_n = Int(entity_index(new_parent_entity))
        var prec = ents[unsafe_offset=pidx_n]
        if require_core_comps and (archs[unsafe_offset=Int(prec.archetype_idx)].comp_mask & COMP_WORLD) == 0:
            return False
        if _is_ancestor_of(world, child_entity, new_parent_entity):
            return False
        if not require_core_comps and world.wave_slot_of(pidx_n) == 0:
            _ensure_root_in_wave0(world, alloc_fn, free_fn, new_parent_entity)
            prec = ents[unsafe_offset=pidx_n]
        valid_p = True
        new_depth = prec.depth() + 1
        p_slab = prec.slab_ptr
        p_row = prec.row_in_slab

    if not _subtree_fits(world, child_entity, new_depth):
        return False
    var old_depth = crec.depth()
    var old_ws1 = world.wave_slot_of(cidx)
    if old_ws1 > 0:
        _depth_bucket_remove(world, Int32(old_ws1 - 1), old_depth)
    var new_ws = _depth_bucket_add(
        world, alloc_fn, free_fn, child_entity, new_parent_entity if valid_p else INVALID_ENTITY,
        crec.slab_ptr, crec.row_in_slab, p_slab, p_row, new_depth,
    )
    if world.wave_slots_ptr != 0:
        world.wave_slots()[unsafe_offset=cidx] = UInt32(new_ws + 1) if new_ws >= 0 else UInt32(0)
    crec.set_depth(new_depth)
    ents[unsafe_offset=cidx] = crec
    world.depth_clean()[unsafe_offset=new_depth] = 0
    # A new parent changes the world transform even at the same depth. The next wave marks descendants.
    slab_mark_row_epoch(crec.slab_ptr, Int(crec.row_in_slab), world.change_epoch)

    if _ensure_relations_init(world, alloc_fn, free_fn):
        if valid_p:
            if world.relations.free_edge_head < 0 and world.relations.edge_used >= world.relations.edge_cap:
                _ = relation_store_ensure_edge_cap(world.relations, alloc_fn, free_fn)
            _ = relation_add_pair(world.relations, child_entity, world.childof_rel_id, new_parent_entity)
        else:
            _ = relation_remove_pair(world.relations, child_entity, world.childof_rel_id, WILDCARD_TARGET)

    # Unbounded BFS updating depth_level + wave bucket for every descendant directly from RelationEdges
    if world.childof_rel_id != 0 and world.relations.edges_ptr != 0 and world.relations.worklist_ptr != 0:
        # A despawn in progress owns the entries below worklist_base. Its pending victims are skipped:
        # each one turns its surviving children into roots when it dies.
        var queue = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.worklist_ptr))
        var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))
        var tgt_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))
        var co_rel = world.childof_rel_id
        var q_head = Int(world.relations.worklist_base)
        var q_tail = q_head + 1
        queue[unsafe_offset=q_head] = child_entity
        while q_head < q_tail:
            var par = queue[unsafe_offset=q_head]
            q_head += 1
            var pidx = Int(entity_index(par))
            var par_rec = ents[unsafe_offset=pidx]
            var par_d = par_rec.depth()
            var cur_e = Int(tgt_heads[unsafe_offset=pidx])
            while cur_e >= 0:
                var ce = edges[unsafe_offset=cur_e]
                cur_e = Int(ce.next_tgt_edge)
                if ce.rel_id != co_rel:
                    continue
                var kid = ce.source_entity
                if not ecs_is_alive(world, kid):
                    continue
                var kidx = Int(entity_index(kid))
                var krec = ents[unsafe_offset=kidx]
                if (krec.depth_and_alive & ENTITY_FLAG_QUEUED) != 0:
                    continue
                var kd_old = krec.depth()
                var kd_new = par_d + 1
                if kd_new != kd_old:
                    var kws1 = world.wave_slot_of(kidx)
                    if kws1 > 0:
                        _depth_bucket_remove(world, Int32(kws1 - 1), kd_old)
                    var n_kws = _depth_bucket_add(
                        world, alloc_fn, free_fn, kid, par,
                        krec.slab_ptr, krec.row_in_slab, par_rec.slab_ptr, par_rec.row_in_slab, kd_new,
                    )
                    if world.wave_slots_ptr != 0:
                        world.wave_slots()[unsafe_offset=kidx] = UInt32(n_kws + 1) if n_kws >= 0 else UInt32(0)
                    krec.set_depth(kd_new)
                    ents[unsafe_offset=kidx] = krec
                    world.depth_clean()[unsafe_offset=kd_new] = 0
                    queue[unsafe_offset=q_tail] = kid
                    q_tail += 1
    world.waves_dirty = 1
    return True


def ecs_remove_parent(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, child_entity: UInt64, parent_entity: UInt64,
) -> Bool:
    """Makes the child a root when `parent_entity` is its current parent."""
    return ecs_has_relation(world, child_entity, world.childof_rel_id, parent_entity) and ecs_reparent(
        world, alloc_fn, free_fn, child_entity, INVALID_ENTITY, require_core_comps=False
    )


@fieldwise_init
struct CoreCols(TrivialRegisterPassable):
    """Local and world position columns of one slab."""
    var lx: Pointer[Float32, MutUntrackedOrigin]
    var ly: Pointer[Float32, MutUntrackedOrigin]
    var lz: Pointer[Float32, MutUntrackedOrigin]
    var wx: Pointer[Float32, MutUntrackedOrigin]
    var wy: Pointer[Float32, MutUntrackedOrigin]
    var wz: Pointer[Float32, MutUntrackedOrigin]

    @staticmethod
    @always_inline
    def unbound() -> Self:
        var p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
        return Self(p, p, p, p, p, p)

    @staticmethod
    @always_inline
    def of(s: UInt64) -> Self:
        var sh = slab_header(s)[]
        if sh.active_col_mask == 0x1C7:
            var p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=slab_planar_base(s, sh))
            var n = (Int(sh.col_stride_64) << 6) // size_of[Float32]()
            return Self(
                p, p.unsafe_offset(n), p.unsafe_offset(n * 2),
                p.unsafe_offset(n * 3), p.unsafe_offset(n * 4), p.unsafe_offset(n * 5),
            )
        return Self(
            slab_col_f32(s, COL_LOCAL_X), slab_col_f32(s, COL_LOCAL_Y), slab_col_f32(s, COL_LOCAL_Z),
            slab_col_f32(s, COL_WORLD_X), slab_col_f32(s, COL_WORLD_Y), slab_col_f32(s, COL_WORLD_Z),
        )

    @always_inline
    def copy_row(self, r: Int):
        self.wx[unsafe_offset=r] = self.lx[unsafe_offset=r]
        self.wy[unsafe_offset=r] = self.ly[unsafe_offset=r]
        self.wz[unsafe_offset=r] = self.lz[unsafe_offset=r]

    @always_inline
    def copy_tile(self, r: Int):
        self.wx.unsafe_store(r, self.lx.unsafe_load[width=TILE_WIDTH](r))
        self.wy.unsafe_store(r, self.ly.unsafe_load[width=TILE_WIDTH](r))
        self.wz.unsafe_store(r, self.lz.unsafe_load[width=TILE_WIDTH](r))


@always_inline
def _row_tile_dirty(s: UInt64, r: Int) -> Bool:
    return (slab_header(s)[].dirty_pos.changed_sim_mask & (UInt64(1) << UInt64((r >> 3) & 63))) != 0


@always_inline
def _starts_sibling_tile(bucket: Pointer[HierarchyNode, MutUntrackedOrigin], i: Int, cnt: Int) -> Bool:
    return i + TILE_WIDTH <= cnt and bucket[unsafe_offset=i + TILE_WIDTH - 1].flags >= UInt16(TILE_WIDTH)


def ecs_propagate_waves(mut world: EcsWorld, force_all: Bool = False) -> UInt32:
    """
    Propagates all active hierarchy waves (0..31) with self-healing depth_clean[d]
    and mathematically verified O(1) W=8 SIMD sibling coalescing.
    A child adds the position of its parent. With a `WorldBasis` on both, it also takes the rotation and the scale.
    """
    _refresh_parent_wave_ptrs(world)
    var bases = BasisPass.begin(world)
    if bases.basis < 0:
        return _propagate_waves[False](world, force_all, bases)
    var updated = _propagate_waves[True](world, force_all, bases)
    bases.end(world)
    return updated


def _propagate_waves[oriented: Bool](mut world: EcsWorld, force_all: Bool, bases: BasisPass) -> UInt32:
    var updated = _propagate_flat_slabs[oriented](world, bases)
    if force_all and not oriented and _ensure_wave_plan(world, 0, 2):
        return updated + _execute_wave_plan[False](world)
    updated += _propagate_roots[oriented](world, force_all, bases)
    updated += _propagate_children[oriented](world, force_all, bases)
    return updated


def _propagate_flat_slabs[oriented: Bool](world: EcsWorld, bases: BasisPass) -> UInt32:
    """Copies the dirty tiles of archetypes that have a transform but no hierarchy component."""
    var upright = BasisCols.none().row(0)
    var updated: UInt32 = 0
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var arch_p = archs.unsafe_offset(a)
        var amask = arch_p[].comp_mask
        if (amask & WAVE_COMPS) != WAVE_COMPS or (amask & COMP_HIERARCHY) != 0:
            continue
        var n_slabs = Int(arch_p[].slab_count)
        var cur = arch_p[].head_slab_ptr
        var use_arr = arch_p[].slab_ptrs_ptr != 0
        var s_idx = 0
        while (s_idx < n_slabs) if use_arr else (cur != 0):
            var s_addr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))[unsafe_offset=s_idx] if use_arr else cur
            var hdr = slab_header(s_addr)
            var mask = hdr[].dirty_pos.changed_sim_mask
            if mask != 0:
                var cols = CoreCols.of(s_addr)
                var turn = BasisCols.of(arch_p, s_addr, bases.basis, bases.rotation) if oriented else BasisCols.none()
                while mask != 0:
                    var tile = Int(count_trailing_zeros(mask))
                    mask &= mask - 1
                    var o = tile * TILE_WIDTH
                    cols.copy_tile(o)
                    comptime if oriented:
                        if turn.basis != 0:
                            orient_rows(turn, upright, o, TILE_WIDTH)
                    updated += UInt32(TILE_WIDTH)
            if use_arr:
                s_idx += 1
            else:
                cur = hdr[].next_slab_ptr
    return updated


def _propagate_roots[oriented: Bool](mut world: EcsWorld, force_all: Bool, bases: BasisPass) -> UInt32:
    """Copies local to world position for the nodes of wave 0."""
    var cnt = Int(world.depth_counts()[unsafe_offset=0])
    if cnt == 0 or world.depth_level_ptrs()[unsafe_offset=0] == 0:
        return 0
    if world.depth_clean()[unsafe_offset=0] == 0:
        _heal_depth_bucket(world, 0)
    var upright = BasisCols.none().row(0)
    var updated: UInt32 = 0
    var cs: UInt64 = 0
    var cols = CoreCols.unbound()
    var turn = BasisCols.none()
    var b0 = world.depth_bucket_at(0)
    var i = 0
    while i < cnt:
        var node = b0[unsafe_offset=i]
        var s = node.self_slab
        if s == 0 or (slab_header(s)[].comp_mask & WAVE_COMPS) != WAVE_COMPS:
            i += 1
            continue
        var r = Int(node.self_row)
        if not force_all and not _row_tile_dirty(s, r):
            i += 1
            continue
        if s != cs:
            cs = s
            cols = CoreCols.of(s)
            comptime if oriented: turn = bases.cols(world, s)
        if oriented and turn.basis != 0:
            orient_rows(turn, upright, r)
        elif _starts_sibling_tile(b0, i, cnt):
            cols.copy_tile(r)
            updated += UInt32(TILE_WIDTH)
            i += TILE_WIDTH
            continue
        cols.copy_row(r)
        updated += 1
        i += 1
    return updated


@always_inline
def _orient_siblings(cols: CoreCols, turn: BasisCols, p_turn: BasisCols, ps: UInt64, pr: Int, r: Int, n: Int):
    """Places and orients `n` sibling rows from `r` in the basis of parent row `pr`."""
    var up = p_turn.rotation_row(pr) if turn.keeps_scale else p_turn.row(pr)
    var at = Array[Float32, 3](fill=0.0)
    if ps != 0 and (slab_header(ps)[].comp_mask & COMP_WORLD) != 0:
        comptime for k in range(3):
            at[k] = slab_col_f32(ps, COL_WORLD_X + k)[unsafe_offset=pr]
    for row in range(r, r + n):
        var x = cols.lx[unsafe_offset=row]; var y = cols.ly[unsafe_offset=row]; var z = cols.lz[unsafe_offset=row]
        cols.wx[unsafe_offset=row] = at[0] + (up[0] * x + up[3] * y + up[6] * z)
        cols.wy[unsafe_offset=row] = at[1] + (up[1] * x + up[4] * y + up[7] * z)
        cols.wz[unsafe_offset=row] = at[2] + (up[2] * x + up[5] * y + up[8] * z)
    orient_rows(turn, up, r, n)


@always_inline
def _follow_local(cols: CoreCols, s: UInt64, r: Int, self_dirty: Bool, epoch: UInt32) -> UInt32:
    """Moves a node without a parent transform like a root. Returns the number of rows written."""
    if not (
        self_dirty or cols.wx[unsafe_offset=r] != cols.lx[unsafe_offset=r]
        or cols.wy[unsafe_offset=r] != cols.ly[unsafe_offset=r] or cols.wz[unsafe_offset=r] != cols.lz[unsafe_offset=r]
    ):
        return 0
    cols.copy_row(r)
    if not self_dirty:
        slab_mark_row_epoch(s, r, epoch)
    return 1


def _propagate_children[oriented: Bool](mut world: EcsWorld, force_all: Bool, bases: BasisPass) -> UInt32:
    """Propagates waves 1..31 in depth order, so that a parent is final before its children read it."""
    var d_ptrs = world.depth_level_ptrs()
    var d_cnts = world.depth_counts()
    var d_clean = world.depth_clean()
    var updated: UInt32 = 0
    var cs: UInt64 = 0
    var cps: UInt64 = 0
    var p_turn_slab: UInt64 = 0
    var cols = CoreCols.unbound()
    var p_wx = cols.wx
    var p_wy = cols.wy
    var p_wz = cols.wz
    var turn = BasisCols.none()
    var p_turn = BasisCols.none()

    for d in range(1, MAX_DEPTH_LEVELS):
        var cnt = Int(d_cnts[unsafe_offset=d])
        if cnt == 0 or d_ptrs[unsafe_offset=d] == 0:
            continue
        if d_clean[unsafe_offset=d] == 0:
            _heal_depth_bucket(world, d)
        var bd = world.depth_bucket_at(d)
        var i = 0
        while i < cnt:
            var node = bd[unsafe_offset=i]
            var s = node.self_slab
            var ps = node.parent_slab
            if s == 0 or (slab_header(s)[].comp_mask & WAVE_COMPS) != WAVE_COMPS:
                i += 1
                continue
            var r = Int(node.self_row)
            var pr = Int(node.parent_row)
            if s != cs:
                cs = s
                cols = CoreCols.of(s)
                comptime if oriented: turn = bases.cols(world, s)
            var self_dirty = force_all or _row_tile_dirty(s, r)
            if oriented and turn.basis != 0:
                # Siblings in a row share the parent, so a whole tile of them takes one step.
                var n = TILE_WIDTH if r & 7 == 0 and _starts_sibling_tile(bd, i, cnt) else 1
                i += n
                if not self_dirty and not (ps != 0 and _row_tile_dirty(ps, pr)):
                    continue
                if ps != p_turn_slab:
                    p_turn_slab = ps
                    p_turn = bases.cols(world, ps) if ps != 0 else BasisCols.none()
                _orient_siblings(cols, turn, p_turn, ps, pr, r, n)
                if not self_dirty:
                    slab_mark_row_epoch(s, r, world.change_epoch)
                updated += UInt32(n)
                continue
            i += 1
            if ps == 0 or (slab_header(ps)[].comp_mask & COMP_WORLD) == 0:
                updated += _follow_local(cols, s, r, self_dirty, world.change_epoch)
                continue
            if not self_dirty and not _row_tile_dirty(ps, pr):
                continue
            if ps != cps:
                cps = ps
                p_wx = slab_col_f32(ps, COL_WORLD_X)
                p_wy = slab_col_f32(ps, COL_WORLD_Y)
                p_wz = slab_col_f32(ps, COL_WORLD_Z)
            var px = p_wx[unsafe_offset=pr]
            var py = p_wy[unsafe_offset=pr]
            var pz = p_wz[unsafe_offset=pr]
            cols.wx[unsafe_offset=r] = px + cols.lx[unsafe_offset=r]
            cols.wy[unsafe_offset=r] = py + cols.ly[unsafe_offset=r]
            cols.wz[unsafe_offset=r] = pz + cols.lz[unsafe_offset=r]
            if not self_dirty:
                slab_mark_row_epoch(s, r, world.change_epoch)
            updated += 1
    return updated


def _ensure_wave_plan(mut world: EcsWorld, local_cid: Int, world_cid: Int) -> Bool:
    """Heals the depth buckets and compiles the plan when the cached one does not match."""
    if _wave_plan_matches(world, local_cid, world_cid):
        return True
    var d_cnts = world.depth_counts()
    var d_clean = world.depth_clean()
    for d in range(MAX_DEPTH_LEVELS):
        if d_clean[unsafe_offset=d] == 0 and d_cnts[unsafe_offset=d] > 0:
            _heal_depth_bucket(world, d)
    _ = _compile_wave_plan(world, local_cid, world_cid)
    return _wave_plan_matches(world, local_cid, world_cid)


def ecs_propagate_planar_3f(
    mut world: EcsWorld,
    local_cid: Int,
    world_cid: Int,
    force_all: Bool = True,
    mark_moved: Bool = True,
) -> UInt32:
    """Propagates 32-level ChildOf hierarchy over arbitrary 3xF32 STORAGE_TABLE_PLANAR_SOA [LocalT, WorldT] via AVX2 WavePlan."""
    _ = force_all
    _refresh_parent_wave_ptrs(world)
    if _ensure_wave_plan(world, local_cid, world_cid):
        return _execute_wave_plan[True](world) if mark_moved else _execute_wave_plan[False](world)
    return 0
