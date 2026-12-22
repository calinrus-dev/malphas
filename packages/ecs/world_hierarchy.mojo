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
    INVALID_ENTITY, MAX_DEPTH_LEVELS, HierarchyNode, EntityRecord, make_depth_alive, entity_index, entity_generation,
)
from ecs.world_core import EcsWorld, _alloc_raw, _round_page_4k, _copy_raw_bytes, ecs_is_alive
from ecs.world_storage import _ensure_relations_init, _ensure_wave_slots
from ecs.world_wave_plan import _wave_plan_matches, _compile_wave_plan, _execute_wave_plan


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
    if run >= 2:
        world.depth_clean()[unsafe_offset=32 + d] = 1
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


def _heal_depth_bucket(mut world: EcsWorld, d: Int):
    """
    Self-healing O(N) run-length pass: recomputes exact contiguous same-slab/same-parent/consecutive-row
    run lengths in HierarchyNode.flags and restores depth_clean[d] = 1 so full W=8 SIMD wave throughput
    recovers automatically after despawns, transitions, or reparenting.
    """
    var cnt = Int(world.depth_counts()[unsafe_offset=d])
    if cnt <= 0 or world.depth_level_ptrs()[unsafe_offset=d] == 0:
        world.depth_clean()[unsafe_offset=d] = 1
        world.depth_clean()[unsafe_offset=32 + d] = 0
        return
    var bucket = world.depth_bucket_at(d)
    var prev = bucket[unsafe_offset=0]
    var run = 1
    var max_run = 1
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
            if run > max_run:
                max_run = run
        else:
            run = 1
        cur.flags = UInt16(run)
        bucket[unsafe_offset=i] = cur
        prev = cur
    world.depth_clean()[unsafe_offset=d] = 1
    world.depth_clean()[unsafe_offset=32 + d] = UInt8(1) if max_run >= 2 else UInt8(0)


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
    crec.depth_and_alive = make_depth_alive(depth, 1)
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
    crec.depth_and_alive = make_depth_alive(new_depth, 1)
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
        var queue = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.worklist_ptr))
        var q_cap = Int(world.relations.max_entities)
        var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))
        var tgt_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))
        var co_rel = world.childof_rel_id
        var q_head = 0
        var q_tail = 1
        queue[unsafe_offset=0] = child_entity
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
                    krec.depth_and_alive = make_depth_alive(kd_new, 1)
                    ents[unsafe_offset=kidx] = krec
                    world.depth_clean()[unsafe_offset=kd_new] = 0
                    if q_tail < q_cap:
                        queue[unsafe_offset=q_tail] = kid
                        q_tail += 1
    world.waves_dirty = 1
    return True


@always_inline
def _bind_core_lw_ptrs(
    s: UInt64,
    mut lx: Pointer[Float32, MutUntrackedOrigin], mut ly: Pointer[Float32, MutUntrackedOrigin], mut lz: Pointer[Float32, MutUntrackedOrigin],
    mut wx: Pointer[Float32, MutUntrackedOrigin], mut wy: Pointer[Float32, MutUntrackedOrigin], mut wz: Pointer[Float32, MutUntrackedOrigin],
):
    var sh = slab_header(s)[]
    if sh.active_col_mask == 0x1C7:
        var sb = slab_planar_base(s, sh)
        var st = Int(sh.col_stride_64) << 6
        lx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=sb)
        ly = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=sb + st)
        lz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=sb + st * 2)
        wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=sb + st * 3)
        wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=sb + st * 4)
        wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=sb + st * 5)
    else:
        lx = slab_col_f32(s, COL_LOCAL_X); ly = slab_col_f32(s, COL_LOCAL_Y); lz = slab_col_f32(s, COL_LOCAL_Z)
        wx = slab_col_f32(s, COL_WORLD_X); wy = slab_col_f32(s, COL_WORLD_Y); wz = slab_col_f32(s, COL_WORLD_Z)


@always_inline
def _bind_core_w_ptrs(
    ps: UInt64,
    mut wx: Pointer[Float32, MutUntrackedOrigin], mut wy: Pointer[Float32, MutUntrackedOrigin], mut wz: Pointer[Float32, MutUntrackedOrigin],
):
    var ph = slab_header(ps)[]
    if ph.active_col_mask == 0x1C7:
        var pb = slab_planar_base(ps, ph)
        var pst = Int(ph.col_stride_64) << 6
        wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=pb + pst * 3)
        wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=pb + pst * 4)
        wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=pb + pst * 5)
    else:
        wx = slab_col_f32(ps, COL_WORLD_X); wy = slab_col_f32(ps, COL_WORLD_Y); wz = slab_col_f32(ps, COL_WORLD_Z)


def ecs_propagate_waves(mut world: EcsWorld, force_all: Bool = False) -> UInt32:
    """
    Propagates all active hierarchy waves (0..31) with self-healing depth_clean[d]
    and mathematically verified O(1) W=8 SIMD sibling coalescing.
    """
    _refresh_parent_wave_ptrs(world)
    var d_ptrs = world.depth_level_ptrs()
    var d_cnts = world.depth_counts()
    var d_clean = world.depth_clean()
    var updated: UInt32 = 0

    var non_h_req = COMP_TRANSFORM | COMP_WORLD
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var arch_p = archs.unsafe_offset(a)
        var amask = arch_p[].comp_mask
        if (amask & non_h_req) != non_h_req or (amask & COMP_HIERARCHY) != 0:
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
                var lx = slab_col_f32(s_addr, COL_LOCAL_X)
                var ly = slab_col_f32(s_addr, COL_LOCAL_Y)
                var lz = slab_col_f32(s_addr, COL_LOCAL_Z)
                var wx = slab_col_f32(s_addr, COL_WORLD_X)
                var wy = slab_col_f32(s_addr, COL_WORLD_Y)
                var wz = slab_col_f32(s_addr, COL_WORLD_Z)
                while mask != 0:
                    var tile = Int(count_trailing_zeros(mask))
                    mask &= mask - 1
                    var o = tile * TILE_WIDTH
                    wx.unsafe_store(o, lx.unsafe_load[width=TILE_WIDTH](o))
                    wy.unsafe_store(o, ly.unsafe_load[width=TILE_WIDTH](o))
                    wz.unsafe_store(o, lz.unsafe_load[width=TILE_WIDTH](o))
                    updated += UInt32(TILE_WIDTH)
            if use_arr:
                s_idx += 1
            else:
                cur = hdr[].next_slab_ptr

    if force_all:
        if not _wave_plan_matches(world, 0, 2):
            for dh in range(MAX_DEPTH_LEVELS):
                if d_clean[unsafe_offset=dh] == 0 and d_cnts[unsafe_offset=dh] > 0:
                    _heal_depth_bucket(world, dh)
            _ = _compile_wave_plan(world, 0, 2)
        if _wave_plan_matches(world, 0, 2):
            return updated + _execute_wave_plan(world)

    var c0_s: UInt64 = 0
    var c0_lx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var c0_ly = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var c0_lz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var c0_wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var c0_wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var c0_wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)

    var d0_cnt = Int(d_cnts[unsafe_offset=0])
    if d0_cnt > 0 and d_ptrs[unsafe_offset=0] != 0:
        if d_clean[unsafe_offset=0] == 0:
            _heal_depth_bucket(world, 0)
        var d0_runs = d_clean[unsafe_offset=32] != 0
        var b0 = world.depth_bucket_at(0)
        var i0 = 0
        if force_all and not d0_runs:
            while i0 < d0_cnt:
                var node = b0[unsafe_offset=i0]
                var s = node.self_slab
                if s != 0:
                    if s != c0_s:
                        c0_s = s
                        _bind_core_lw_ptrs(s, c0_lx, c0_ly, c0_lz, c0_wx, c0_wy, c0_wz)
                    var r = Int(node.self_row)
                    c0_wx[unsafe_offset=r] = c0_lx[unsafe_offset=r]
                    c0_wy[unsafe_offset=r] = c0_ly[unsafe_offset=r]
                    c0_wz[unsafe_offset=r] = c0_lz[unsafe_offset=r]
                    updated += 1
                i0 += 1
        else:
            while i0 < d0_cnt:
                var node = b0[unsafe_offset=i0]
                var s = node.self_slab
                if s == 0:
                    i0 += 1
                    continue
                var r = Int(node.self_row)
                if not force_all and (slab_header(s)[].dirty_pos.changed_sim_mask & (UInt64(1) << UInt64((r >> 3) & 63))) == 0:
                    i0 += 1
                    continue
                if s != c0_s:
                    c0_s = s
                    _bind_core_lw_ptrs(s, c0_lx, c0_ly, c0_lz, c0_wx, c0_wy, c0_wz)
                if i0 + TILE_WIDTH <= d0_cnt and b0[unsafe_offset=i0 + TILE_WIDTH - 1].flags >= UInt16(TILE_WIDTH):
                    c0_wx.unsafe_store(r, c0_lx.unsafe_load[width=TILE_WIDTH](r))
                    c0_wy.unsafe_store(r, c0_ly.unsafe_load[width=TILE_WIDTH](r))
                    c0_wz.unsafe_store(r, c0_lz.unsafe_load[width=TILE_WIDTH](r))
                    updated += UInt32(TILE_WIDTH)
                    i0 += TILE_WIDTH
                    continue
                c0_wx[unsafe_offset=r] = c0_lx[unsafe_offset=r]
                c0_wy[unsafe_offset=r] = c0_ly[unsafe_offset=r]
                c0_wz[unsafe_offset=r] = c0_lz[unsafe_offset=r]
                updated += 1
                i0 += 1

    var cs: UInt64 = 0
    var cps: UInt64 = 0
    var s_lx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_ly = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_lz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var p_wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var p_wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var p_wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)

    for d in range(1, MAX_DEPTH_LEVELS):
        var cnt = Int(d_cnts[unsafe_offset=d])
        if cnt == 0 or d_ptrs[unsafe_offset=d] == 0:
            continue
        if d_clean[unsafe_offset=d] == 0:
            _heal_depth_bucket(world, d)
        var has_runs = d_clean[unsafe_offset=32 + d] != 0
        var bd = world.depth_bucket_at(d)
        var i = 0
        if force_all and not has_runs:
            while i < cnt:
                var node = bd[unsafe_offset=i]
                var s = node.self_slab
                var ps = node.parent_slab
                if s != 0:
                    if s != cs:
                        cs = s
                        _bind_core_lw_ptrs(s, s_lx, s_ly, s_lz, s_wx, s_wy, s_wz)
                    var r = Int(node.self_row)
                    if ps != 0:
                        if ps != cps:
                            cps = ps
                            if ps == cs:
                                p_wx = s_wx; p_wy = s_wy; p_wz = s_wz
                            else:
                                _bind_core_w_ptrs(ps, p_wx, p_wy, p_wz)
                        var pr = Int(node.parent_row)
                        s_wx[unsafe_offset=r] = p_wx[unsafe_offset=pr] + s_lx[unsafe_offset=r]
                        s_wy[unsafe_offset=r] = p_wy[unsafe_offset=pr] + s_ly[unsafe_offset=r]
                        s_wz[unsafe_offset=r] = p_wz[unsafe_offset=pr] + s_lz[unsafe_offset=r]
                        updated += 1
                        i += 1
                        while i + 1 < cnt:
                            var n0 = bd[unsafe_offset=i]
                            var n1 = bd[unsafe_offset=i + 1]
                            if n0.self_slab != cs or n0.parent_slab != cps or n1.self_slab != cs or n1.parent_slab != cps:
                                break
                            var r0 = Int(n0.self_row); var pr0 = Int(n0.parent_row)
                            var r1 = Int(n1.self_row); var pr1 = Int(n1.parent_row)
                            var ox0 = p_wx[unsafe_offset=pr0] + s_lx[unsafe_offset=r0]
                            var oy0 = p_wy[unsafe_offset=pr0] + s_ly[unsafe_offset=r0]
                            var oz0 = p_wz[unsafe_offset=pr0] + s_lz[unsafe_offset=r0]
                            var ox1 = p_wx[unsafe_offset=pr1] + s_lx[unsafe_offset=r1]
                            var oy1 = p_wy[unsafe_offset=pr1] + s_ly[unsafe_offset=r1]
                            var oz1 = p_wz[unsafe_offset=pr1] + s_lz[unsafe_offset=r1]
                            s_wx[unsafe_offset=r0] = ox0; s_wy[unsafe_offset=r0] = oy0; s_wz[unsafe_offset=r0] = oz0
                            s_wx[unsafe_offset=r1] = ox1; s_wy[unsafe_offset=r1] = oy1; s_wz[unsafe_offset=r1] = oz1
                            updated += 2
                            i += 2
                        continue
                    else:
                        s_wx[unsafe_offset=r] = s_lx[unsafe_offset=r]
                        s_wy[unsafe_offset=r] = s_ly[unsafe_offset=r]
                        s_wz[unsafe_offset=r] = s_lz[unsafe_offset=r]
                    updated += 1
                i += 1
        elif force_all:
            while i < cnt:
                var node = bd[unsafe_offset=i]
                var s = node.self_slab
                var ps = node.parent_slab
                if s == 0:
                    i += 1
                    continue
                if s != cs:
                    cs = s
                    _bind_core_lw_ptrs(s, s_lx, s_ly, s_lz, s_wx, s_wy, s_wz)
                var r = Int(node.self_row)
                if ps == 0:
                    s_wx[unsafe_offset=r] = s_lx[unsafe_offset=r]
                    s_wy[unsafe_offset=r] = s_ly[unsafe_offset=r]
                    s_wz[unsafe_offset=r] = s_lz[unsafe_offset=r]
                    updated += 1
                    i += 1
                    continue
                if ps != cps:
                    cps = ps
                    _bind_core_w_ptrs(ps, p_wx, p_wy, p_wz)
                var pr = Int(node.parent_row)
                var px = p_wx[unsafe_offset=pr]
                var py = p_wy[unsafe_offset=pr]
                var pz = p_wz[unsafe_offset=pr]
                if i + 8 <= cnt and bd[unsafe_offset=i + 7].flags >= 8:
                    s_wx.unsafe_store(r, s_lx.unsafe_load[width=8](r) + SIMD[DType.float32, 8](px))
                    s_wy.unsafe_store(r, s_ly.unsafe_load[width=8](r) + SIMD[DType.float32, 8](py))
                    s_wz.unsafe_store(r, s_lz.unsafe_load[width=8](r) + SIMD[DType.float32, 8](pz))
                    updated += 8
                    i += 8
                    continue
                if i + 4 <= cnt and bd[unsafe_offset=i + 3].flags >= 4:
                    s_wx.unsafe_store(r, s_lx.unsafe_load[width=4](r) + SIMD[DType.float32, 4](px))
                    s_wy.unsafe_store(r, s_ly.unsafe_load[width=4](r) + SIMD[DType.float32, 4](py))
                    s_wz.unsafe_store(r, s_lz.unsafe_load[width=4](r) + SIMD[DType.float32, 4](pz))
                    updated += 4
                    i += 4
                    continue
                if i + 2 <= cnt and bd[unsafe_offset=i + 1].flags >= 2:
                    s_wx.unsafe_store(r, s_lx.unsafe_load[width=2](r) + SIMD[DType.float32, 2](px))
                    s_wy.unsafe_store(r, s_ly.unsafe_load[width=2](r) + SIMD[DType.float32, 2](py))
                    s_wz.unsafe_store(r, s_lz.unsafe_load[width=2](r) + SIMD[DType.float32, 2](pz))
                    updated += 2
                    i += 2
                    continue
                s_wx[unsafe_offset=r] = px + s_lx[unsafe_offset=r]
                s_wy[unsafe_offset=r] = py + s_ly[unsafe_offset=r]
                s_wz[unsafe_offset=r] = pz + s_lz[unsafe_offset=r]
                updated += 1
                i += 1
        else:
            while i < cnt:
                var node = bd[unsafe_offset=i]
                var s = node.self_slab
                var ps = node.parent_slab
                if s == 0:
                    i += 1
                    continue
                var r = Int(node.self_row)
                var pr = Int(node.parent_row)
                if s != cs:
                    cs = s
                    _bind_core_lw_ptrs(s, s_lx, s_ly, s_lz, s_wx, s_wy, s_wz)
                if ps == 0:
                    s_wx[unsafe_offset=r] = s_lx[unsafe_offset=r]
                    s_wy[unsafe_offset=r] = s_ly[unsafe_offset=r]
                    s_wz[unsafe_offset=r] = s_lz[unsafe_offset=r]
                    updated += 1
                    i += 1
                    continue
                var s_hdr = slab_header(s)
                var p_hdr = slab_header(ps)
                var self_dirty = (s_hdr[].dirty_pos.changed_sim_mask & (UInt64(1) << UInt64((r >> 3) & 63))) != 0
                var parent_dirty = (p_hdr[].dirty_pos.changed_sim_mask & (UInt64(1) << UInt64((pr >> 3) & 63))) != 0
                if not self_dirty and not parent_dirty:
                    i += 1
                    continue
                if ps != cps:
                    cps = ps
                    p_wx = slab_col_f32(ps, COL_WORLD_X)
                    p_wy = slab_col_f32(ps, COL_WORLD_Y)
                    p_wz = slab_col_f32(ps, COL_WORLD_Z)
                var px = p_wx[unsafe_offset=pr]
                var py = p_wy[unsafe_offset=pr]
                var pz = p_wz[unsafe_offset=pr]
                s_wx[unsafe_offset=r] = px + s_lx[unsafe_offset=r]
                s_wy[unsafe_offset=r] = py + s_ly[unsafe_offset=r]
                s_wz[unsafe_offset=r] = pz + s_lz[unsafe_offset=r]
                if parent_dirty and not self_dirty:
                    slab_mark_row_epoch(s, r, world.change_epoch)
                updated += 1
                i += 1
    return updated


def ecs_propagate_planar_3f(
    mut world: EcsWorld,
    local_cid: Int,
    world_cid: Int,
    force_all: Bool = True,
) -> UInt32:
    """Propagates 32-level ChildOf hierarchy over arbitrary 3xF32 STORAGE_TABLE_PLANAR_SOA [LocalT, WorldT] via AVX2 WavePlan."""
    _ = force_all
    _refresh_parent_wave_ptrs(world)
    if not _wave_plan_matches(world, local_cid, world_cid):
        var d_cnts = world.depth_counts()
        var d_clean = world.depth_clean()
        for dh in range(MAX_DEPTH_LEVELS):
            if d_clean[unsafe_offset=dh] == 0 and d_cnts[unsafe_offset=dh] > 0:
                _heal_depth_bucket(world, dh)
        _ = _compile_wave_plan(world, local_cid, world_cid)
    if _wave_plan_matches(world, local_cid, world_cid):
        return _execute_wave_plan(world)
    return 0
