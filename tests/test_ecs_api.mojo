"""End-to-end tests for the safe Mojo 1.3.0 Public ECS API (`ecs` top-level exports).

Zero untracked pointers or raw unsafe memory ops in user ECS test code: exercises
owned `World`, variadic `spawn`/`spawn_batch_into`, all 3 `Query` tiers,
`Changed[T]` per-component multi-reader skip, `Opt[T]`, `Cold[T]`, `Sparse[T]`,
`Commands`, `Res`/`ResMut`, `EventWriter`/`EventReader`, `Observer`, `Schedule`,
`ChildOf` hierarchy propagation, M:N relations, and snapshots.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math.vec import TILE_WIDTH, TileF32
from ecs import (
    AccessMarker, Changed, ChildOf, Cold, CoreDisabled, CorePrefab, DispatchJobsFn, EcsError, Entity, Mut, MutSlab,
    MutTile, OnDeletePolicy, Opt, PagePtr, Query, Read, Schedule, Sparse, Spawner, StorageClass, SystemCtx, TriggerKind,
    With, Without, World, WorldRef, scale_col_4x,
)


# =========================================================================
# Minimal Standalone Test Allocator (C11 aligned_alloc/free + memset)
# =========================================================================
def _test_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var a = UInt64(align) if align >= 64 else UInt64(64)
    var s = (size + a - 1) & ~(a - 1)
    if s == 0:
        s = a
    var p = external_call["aligned_alloc", PagePtr](a, s)
    if Int(p) == 0:
        return None
    _ = external_call["memset", PagePtr](p, Int32(0), s)
    return p


def _test_free(ptr: PagePtr, size: UInt64) abi("C"):
    _ = size
    if Int(ptr) != 0:
        external_call["free", NoneType](ptr)


# =========================================================================
# Pure User Component, Tag, Resource, Event, and Relation Types
# =========================================================================
@fieldwise_init
struct Pos(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct Vel(TrivialRegisterPassable):
    var vx: Float32
    var vy: Float32
    var vz: Float32


@fieldwise_init
struct WorldPos(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct DataVal(TrivialRegisterPassable):
    var v: Float32


@fieldwise_init
struct Shield(TrivialRegisterPassable):
    var hp: Float32


@fieldwise_init
struct Metadata(TrivialRegisterPassable):
    var tag_id: UInt64
    var score: Float64


@fieldwise_init
struct ActiveTag(TrivialRegisterPassable):
    pass


@fieldwise_init
struct FrozenTag(TrivialRegisterPassable):
    pass


@fieldwise_init
struct SimConfig(TrivialRegisterPassable):
    var dt: Float32
    var ticks: UInt32


@fieldwise_init
struct Hits(TrivialRegisterPassable):
    var n: Int64


@fieldwise_init
struct HitEvent(TrivialRegisterPassable):
    var attacker: Entity
    var victim: Entity
    var damage: Float32


struct Likes:
    pass


struct OwnedBy:
    pass


def _make_world(cap: Int = 4096, jobs: Optional[DispatchJobsFn] = None) raises -> World:
    try:
        return World.create(_test_alloc, _test_free, max_entities=cap, dispatch_jobs=jobs)
    except e:
        raise Error("World.create failed")


def _fail_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    _ = size
    _ = align
    return None


# =========================================================================
# 1. Owned World Lifecycle, Variadic Spawn, Batch Spawn, CRUD & Tags
# =========================================================================
def test_world_lifecycle_spawn_and_crud() raises:
    var oom_caught = False
    try:
        var _bad = World.create(_fail_alloc, _test_free, max_entities=4096)
    except e:
        oom_caught = (e == EcsError.out_of_memory)
    assert_true(oom_caught)

    var world = _make_world()
    assert_equal(world.entity_count(), 0)
    assert_false(Entity.INVALID.is_valid())

    var e1 = world.spawn(Pos(1.0, 2.0, 3.0), Vel(4.0, 5.0, 6.0))
    var e2 = world.spawn(Pos(10.0, 20.0, 30.0), Vel(-1.0, 0.0, 1.0), ActiveTag())
    assert_true(e1.is_valid() and e2.is_valid() and e1 != e2)
    assert_true(world.is_alive(e1) and world.is_alive(e2))
    assert_true(world.has[Pos](e1) and world.has[Vel](e1) and not world.has[ActiveTag](e1))
    assert_true(world.has[ActiveTag](e2))

    var p1 = world.get[Pos](e1)
    assert_true(Bool(p1))
    assert_almost_equal(p1.value().x, Float32(1.0), atol=1e-6)
    assert_almost_equal(p1.value().z, Float32(3.0), atol=1e-6)

    var pos_cid = world.register[Pos]()
    assert_true(pos_cid.is_valid())
    assert_true(world.set(e1, pos_cid, Pos(7.0, 8.0, 9.0)))
    assert_almost_equal(world.get(e1, pos_cid).value().y, Float32(8.0), atol=1e-6)

    assert_true(world.insert(e1, Shield(50.0)))
    assert_almost_equal(world.get[Shield](e1).value().hp, Float32(50.0), atol=1e-6)
    assert_true(world.remove[Shield](e1))
    assert_false(Bool(world.get[Shield](e1)))
    assert_true(world.add_tag[ActiveTag](e1))
    assert_true(world.has[ActiveTag](e1))

    var empty_ents = List[Entity](length=8, fill=Entity.INVALID)
    assert_equal(world.spawn_empty_batch[Pos, Vel](8, Span(empty_ents)), 8)
    assert_true(world.is_alive(empty_ents[7]))

    # Cached-archetype Spawner (2 planar + ZST tag, 1 planar, tag-only) + ComponentId overloads
    var sp_pv = world.spawner[Pos, Vel, ActiveTag]()
    assert_true(sp_pv.is_valid())
    var e3 = sp_pv.spawn(world, Pos(11.0, 12.0, 13.0), Vel(1.0, 2.0, 3.0), ActiveTag())
    assert_true(world.has[ActiveTag](e3))
    assert_almost_equal(world.get(e3, pos_cid).value().z, Float32(13.0), atol=1e-6)
    var sp_tag = world.spawner[ActiveTag]()
    var e4 = sp_tag.spawn(world, ActiveTag())
    assert_true(world.has[ActiveTag](e4))
    var shield_cid = world.register[Shield]()
    assert_true(world.insert(e4, shield_cid, Shield(75.0)))
    assert_true(world.has(e4, shield_cid))
    assert_almost_equal(world.get(e4, shield_cid).value().hp, Float32(75.0), atol=1e-6)
    assert_true(world.insert(e4, shield_cid, Shield(99.0)))
    assert_almost_equal(world.get(e4, shield_cid).value().hp, Float32(99.0), atol=1e-6)
    assert_true(world.remove(e4, shield_cid))
    assert_false(world.has(e4, shield_cid))

    # Batch spawn from user AoS buffers into planar SoA
    var pos_in = List[Pos](capacity=64)
    var vel_in = List[Vel](capacity=64)
    var ents = List[Entity](length=64, fill=Entity.INVALID)
    for i in range(64):
        pos_in.append(Pos(Float32(i), Float32(i) * 2.0, Float32(i) * 3.0))
        vel_in.append(Vel(1.0, 0.5, -0.5))
    var n_spawned = world.spawn_batch_into[Pos, Vel](Span(pos_in), Span(vel_in), Span(ents))
    assert_equal(n_spawned, 64)
    assert_almost_equal(world.get[Pos](ents[37]).value().x, Float32(37.0), atol=1e-5)
    assert_almost_equal(world.get[Vel](ents[37]).value().vy, Float32(0.5), atol=1e-5)

    assert_true(world.despawn(e1))
    assert_false(world.is_alive(e1))
    assert_false(Bool(world.get[Pos](e1)))
    world^.destroy()


# =========================================================================
# 2. All 3 Zero-Unsafe Query Tiers + With/Without/Opt + Auto-Dirty Changed[T]
# =========================================================================
def _slab_integrate_kernel[o: MutOrigin](slab: MutSlab[o, Mut[Pos], Read[Vel], Without[FrozenTag]]):
    slab.fma_all[Pos, Vel](Float32(0.5))


def _tile_scale_kernel[o: MutOrigin](tile: MutTile[o, Mut[DataVal]]):
    tile.store[DataVal, "v"](tile.load[DataVal, "v"]() * TileF32(2.0))


def _slab_par_kernel[o: MutOrigin](slab: MutSlab[o, Mut[Pos], Read[Vel], Without[FrozenTag]], dt: Float32):
    slab.fma_all[Pos, Vel](dt)


def test_query_three_tiers_and_filters() raises:
    var world = _make_world()
    # Register query BEFORE spawning entities (verifies auto-registration of planar + Without[T])
    var q_slab = world.query[Mut[Pos], Read[Vel], Without[FrozenTag]]()
    var active_ents = List[Entity](capacity=32)
    for i in range(32):
        var e = world.spawn(Pos(Float32(i), 0.0, 0.0), Vel(2.0, 4.0, 6.0), DataVal(1.5))
        active_ents.append(e)
    var frozen = world.spawn(Pos(100.0, 0.0, 0.0), Vel(9.0, 9.0, 9.0), FrozenTag())
    var shielded = world.spawn(Pos(5.0, 0.0, 0.0), Vel(1.0, 0.0, 0.0), Shield(25.0))

    # Tier 1: Row iteration (safe get/set + Opt[Shield])
    var q_row = world.query[Mut[Pos], Read[Vel], Opt[Shield], Without[FrozenTag]]()
    var shielded_seen = 0
    for row in q_row.iter(world):
        var p = row.get[Pos]()
        var v = row.get[Vel]()
        var sh = row.opt[Shield]()
        if sh:
            shielded_seen += 1
            assert_almost_equal(sh.value().hp, Float32(25.0), atol=1e-6)
        row.set(Pos(p.x + v.vx * 0.5, p.y + v.vy * 0.5, p.z + v.vz * 0.5))
    assert_equal(shielded_seen, 1)
    assert_almost_equal(world.get[Pos](active_ents[0]).value().x, Float32(1.0), atol=1e-5)
    assert_almost_equal(world.get[Pos](frozen).value().x, Float32(100.0), atol=1e-5)

    # Tier 2: Named Span per slab + each_slab + par_each_slab callback
    for slab in q_slab.slabs(world):
        var px = slab.mut_col[Pos, "x"]()
        var vx = slab.col[Vel, "vx"]()
        for i in range(len(slab)):
            px[i] += vx[i] * Float32(0.5)
    assert_almost_equal(world.get[Pos](active_ents[0]).value().x, Float32(2.0), atol=1e-5)
    q_slab.each_slab[_slab_integrate_kernel](world)
    assert_almost_equal(world.get[Pos](active_ents[0]).value().x, Float32(3.0), atol=1e-5)
    assert_almost_equal(world.get[Pos](shielded).value().x, Float32(6.5), atol=1e-5)
    assert_true(q_slab.par_each_slab[Float32, _slab_par_kernel](world, Float32(0.5)) >= 1)
    assert_almost_equal(world.get[Pos](active_ents[0]).value().x, Float32(4.0), atol=1e-5)

    # Tier 3: W=8 SIMD tiles (`for tile in q.tiles(world)` + `each_tiles`)
    var q_data = world.query[Mut[DataVal]]()
    for tile in q_data.tiles(world):
        tile.store[DataVal, "v"](tile.load[DataVal, "v"]() + TileF32(0.5))
    q_data.each_tiles[_tile_scale_kernel](world)
    assert_almost_equal(world.get[DataVal](active_ents[15]).value().v, Float32(4.0), atol=1e-5)

    # Read-only query on immutable world
    var q_ro = world.query[Read[DataVal]]()
    var sum_v: Float32 = 0.0
    for slab in q_ro.read_slabs(world):
        var vs = slab.col[DataVal, "v"]()
        for i in range(len(slab)):
            sum_v += vs[i]
    assert_almost_equal(sum_v, Float32(32.0 * 4.0), atol=1e-4)


def _split_dispatch(fn_addr: UInt64, ctx_addr: UInt64, count: UInt32, grain: UInt32) abi("C"):
    _ = grain
    var job = Pointer(to=fn_addr).unsafe_bitcast[def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None]()[]
    for i in range(Int(count), 0, -1):
        job(ctx_addr, UInt32(i - 1), UInt32(i), UInt32(i & 7))


def test_par_each_slab_runs_one_job_per_slab() raises:
    var world = _make_world(jobs=_split_dispatch)
    for i in range(2000):
        _ = world.spawn(Pos(Float32(i), 0.0, 0.0), Vel(2.0, 0.0, 0.0))
    var q = world.query[Mut[Pos], Read[Vel], Without[FrozenTag]]()
    assert_true(q.par_each_slab[Float32, _slab_par_kernel](world, Float32(0.5)) > 1)
    var sum_x: Float64 = 0.0
    for row in q.iter(world):
        sum_x += Float64(row.get[Pos]().x)
    assert_equal(sum_x, Float64(1999 * 1000 + 2000))


def test_changed_per_component_two_readers() raises:
    var world = _make_world()
    var ents = List[Entity](capacity=64)
    for i in range(64):
        ents.append(world.spawn(Pos(Float32(i), 0.0, 0.0), WorldPos(0.0, 0.0, 0.0)))

    var r1 = world.query[Read[Pos], Mut[WorldPos], Changed[Pos]]()
    var r2 = world.query[Read[Pos], Mut[WorldPos], Changed[Pos]]()

    # Initial pass: both readers see all 64 newly-spawned entities (8 tiles)
    var r1_tiles = 0
    for tile in r1.tiles(world):
        tile.store[WorldPos, "x"](tile.load[Pos, "x"]())
        r1_tiles += 1
    var r2_tiles = 0
    for _ in r2.tiles(world):
        r2_tiles += 1
    assert_equal(r1_tiles, 8)
    assert_equal(r2_tiles, 8)

    # Next epoch with NO Pos writes: Mut[WorldPos] above must NOT false-trigger Changed[Pos]!
    _ = world.advance_epoch()
    var r1_clean = 0
    for _ in r1.tiles(world):
        r1_clean += 1
    assert_equal(r1_clean, 0)

    # Mutate ONLY 1 entity's Pos: both independent readers see ONLY 1 dirty tile!
    _ = world.advance_epoch()
    assert_true(world.set(ents[17], Pos(999.0, 0.0, 0.0)))
    var r1_sparse = 0
    for tile in r1.tiles(world):
        tile.store[WorldPos, "x"](tile.load[Pos, "x"]())
        r1_sparse += 1
    var r2_sparse = 0
    for _ in r2.tiles(world):
        r2_sparse += 1
    assert_equal(r1_sparse, 1)
    assert_equal(r2_sparse, 1)
    assert_almost_equal(world.get[WorldPos](ents[17]).value().x, Float32(999.0), atol=1e-5)


# =========================================================================
# 3. Cold[T], Sparse[T], Commands, Resources, Events, Observer, Schedule
# =========================================================================
def _on_pos_added(mut world: WorldRef, e: Entity):
    if world.is_alive(e):
        _ = world.set(e, DataVal(42.0))


def _sys_bump(mut ctx: SystemCtx):
    var _cmds = ctx.commands()
    _ = ctx.world.epoch()


def test_cold_sparse_commands_res_events_observer_schedule() raises:
    var world = _make_world()

    # Cold[T] & Sparse[T] auto-routing
    var e = world.spawn(Pos(1.0, 2.0, 3.0), Cold(Metadata(77, 3.5)), Sparse(Shield(80.0)))
    assert_equal(world.get[Cold[Metadata]](e).value().value.tag_id, UInt64(77))
    assert_almost_equal(world.get[Sparse[Shield]](e).value().value.hp, Float32(80.0), atol=1e-6)
    assert_true(world.remove[Sparse[Shield]](e))
    assert_false(world.has[Sparse[Shield]](e))

    # Typed Resources
    assert_true(world.insert_resource(SimConfig(0.016, 1)))
    var cfg = world.resource[SimConfig]()
    assert_true(Bool(cfg))
    assert_almost_equal(cfg.value().get().dt, Float32(0.016), atol=1e-6)
    var cfg_mut = world.resource_mut[SimConfig]()
    cfg_mut.value().get().ticks = 9
    assert_equal(world.resource[SimConfig]().value().get().ticks, UInt32(9))

    # Typed double-buffered Events (2 independent readers)
    var writer = world.event_writer[HitEvent]()
    var er1 = world.event_reader[HitEvent]()
    var er2 = world.event_reader[HitEvent]()
    assert_true(writer.send(HitEvent(e, e, 12.5)))
    assert_true(writer.send(HitEvent(e, e, 7.5)))
    var sum1: Float32 = 0.0
    for ev in er1.read(world):
        sum1 += ev.damage
    world.swap_events()
    var sum2: Float32 = 0.0
    for ev in er2.read(world):
        sum2 += ev.damage
    assert_almost_equal(sum1, Float32(20.0), atol=1e-5)
    assert_almost_equal(sum2, Float32(20.0), atol=1e-5)

    # Typed Commands (pre-registered ComponentId fast path for lock-free worker push)
    var data_cid = world.register[DataVal]()
    var tag_cid = world.register[ActiveTag]()
    var cmds = world.commands()
    assert_true(cmds.insert(e, data_cid, DataVal(5.0)))
    assert_true(cmds.add_tag(e, tag_cid))
    assert_true(world.flush_commands() >= 2)
    assert_almost_equal(world.get(e, data_cid).value().v, Float32(5.0), atol=1e-5)
    assert_true(world.has(e, tag_cid))
    assert_true(cmds.remove(e, tag_cid))
    assert_true(world.flush_commands() >= 1)
    assert_false(world.has(e, tag_cid))

    # Typed 256-ID Observer on dynamic user struct
    assert_true(world.observe[Pos, TriggerKind.on_add, _on_pos_added]())
    var obs_e = world.spawn(Pos(0.0, 0.0, 0.0), DataVal(0.0))
    assert_almost_equal(world.get[DataVal](obs_e).value().v, Float32(42.0), atol=1e-5)

    # Typed DAG Schedule (conflict-free waves, zero fn_addr/ctx_addr)
    var sched = world.schedule()
    assert_true(sched.add_system[_sys_bump, Read[Pos], Mut[DataVal]](world) >= 0)
    assert_true(sched.add_system[_sys_bump, Read[DataVal]](world) >= 0)
    assert_equal(sched.build(), UInt32(2))
    assert_equal(sched.run(world), UInt32(2))

    # Opt and Changed are reads, and a second schedule does not replace the systems of the first
    var filters = world.schedule()
    _ = filters.add_system[_sys_bump, Mut[DataVal]](world)
    _ = filters.add_system[_sys_bump, Read[Pos], Opt[DataVal]](world)
    _ = filters.add_system[_sys_bump, Mut[DataVal]](world)
    _ = filters.add_system[_sys_bump, Read[Pos], Changed[DataVal]](world)
    assert_equal(filters.build(), UInt32(4))
    assert_equal(sched.run(world), UInt32(2))

    # Deferred removal of a sparse component and deferred reparent of user Pos + WorldPos
    var sparse_e = world.spawn(DataVal(1.0), Sparse(Shield(5.0)))
    var parent = world.spawn(Pos(10.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var child = world.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var deferred = world.commands()
    assert_true(deferred.remove[Sparse[Shield]](sparse_e) and deferred.reparent(child, parent))
    _ = world.flush_commands()
    assert_false(world.has[Sparse[Shield]](sparse_e))
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    assert_equal(world.get[WorldPos](child).value().x, Float32(11.0))


# =========================================================================
# 4. Hierarchy Propagation, M:N Relations & Snapshot Roundtrip
# =========================================================================
def test_hierarchy_relations_and_snapshot() raises:
    var world = _make_world()

    # Generic WavePlan propagation on user Pos + WorldPos
    var root = world.spawn(Pos(10.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var child = world.spawn(Pos(5.0, 2.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var grand = world.spawn(Pos(1.0, 3.0, 4.0), WorldPos(0.0, 0.0, 0.0))
    assert_true(world.reparent(child, root))
    assert_true(world.reparent(grand, child))
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    var gw = world.get[WorldPos](grand).value()
    assert_almost_equal(gw.x, Float32(16.0), atol=1e-5)
    assert_almost_equal(gw.y, Float32(5.0), atol=1e-5)
    assert_almost_equal(gw.z, Float32(4.0), atol=1e-5)

    # Typed M:N Relations + OnDeletePolicy.cascade
    var a = world.spawn(Pos(1.0, 0.0, 0.0))
    var b = world.spawn(Pos(2.0, 0.0, 0.0))
    assert_true(world.add_relation[Likes](a, b, OnDeletePolicy.remove))
    assert_true(world.has_relation[Likes](a, b))
    assert_true(world.has_any_relation[Likes](a))
    var tgts = List[Entity](length=8, fill=Entity.INVALID)
    assert_equal(world.relation_targets[Likes](a, Span(tgts)), 1)
    assert_true(tgts[0] == b)
    assert_true(world.add_relation[OwnedBy](a, b, OnDeletePolicy.cascade))
    assert_true(world.despawn(b))
    assert_false(world.is_alive(a))

    # Safe Snapshot Save / Load Roundtrip (schema pre-registered on destination world)
    var snap = List[UInt8](length=65536, fill=0)
    var saved = world.save_snapshot(Span(snap), exact_handles=True)
    assert_true(saved > 0)
    var world2 = _make_world()
    _ = world2.register[Pos]()
    _ = world2.register[WorldPos]()
    try:
        _ = world2.load_snapshot(Span(snap)[0:saved], replace_existing=True)
    except e:
        raise Error("load_snapshot failed")
    assert_equal(world2.entity_count(), world.entity_count())
    assert_almost_equal(world2.get[Pos](grand).value().z, Float32(4.0), atol=1e-5)
    assert_almost_equal(world2.get[WorldPos](grand).value().x, Float32(16.0), atol=1e-5)
    assert_equal(world2.despawn_recursive(root), 3)
    assert_equal(world2.entity_count(), 0)


def _first() -> Entity:
    return Entity.from_parts(1, 0)


def _count_hit(mut world: WorldRef, e: Entity):
    var h = world.get[Hits](_first())
    if h:
        _ = world.set(_first(), Hits(h.value().n + 1))


def _grow_dying(mut world: WorldRef, e: Entity):
    _ = world.set(e, Shield(1.0))


def _grow_first(mut world: WorldRef, e: Entity):
    _ = world.set(_first(), Shield(1.0))


struct _Check:
    """Generic helpers. Test discovery cannot reference a parametric free function."""

    @staticmethod
    def rows[*Ts: AccessMarker](mut q: Query[*Ts], mut world: World) raises -> Int:
        var n = 0
        for row in q.read_iter(world):
            assert_true(world.is_alive(row.entity()))
            n += 1
        return n

    @staticmethod
    def sees[*Ts: AccessMarker](mut q: Query[*Ts], mut world: World, e: Entity) -> Bool:
        var found = False
        for row in q.read_iter(world):
            found = found or row.entity() == e
        return found

    @staticmethod
    def touch(mut q: Query[Mut[DataVal], Changed[DataVal]], mut world: World, other: Entity) -> Int:
        """Rewrites every row of `q` and, before the first, sets `other` as an observer would."""
        var n = 0
        var observer = WorldRef(UInt64(Int(Pointer(to=world.raw()))))
        for row in q.iter(world):
            if n == 0:
                _ = observer.set(other, DataVal(-1.0))
            row.set(DataVal(Float32(n)))
            n += 1
        return n

    @staticmethod
    def despawn_under[callback: def(mut WorldRef, Entity) thin -> None](victim: Int) raises:
        var world = _make_world()
        _ = world.register[Shield]()
        assert_true(world.observe[Pos, TriggerKind.on_remove, callback]())
        var ents = List[Entity]()
        for i in range(10):
            ents.append(world.spawn(Pos(Float32(i), 0.0, 0.0), DataVal(Float32(i))))
        assert_true(world.despawn(ents[victim]))
        for i in range(10):
            assert_equal(world.is_alive(ents[i]), i != victim)
            if i != victim:
                assert_equal(world.get[Pos](ents[i]).value().x, Float32(i))
        var q = world.query[Read[Pos]]()
        assert_equal(Self.rows(q, world), 9)
        assert_equal(world.entity_count(), 9)


def test_despawn_callback_moves_rows() raises:
    _Check.despawn_under[_grow_dying](3)
    _Check.despawn_under[_grow_first](9)


def test_despawn_after_a_batch_that_found_no_room() raises:
    var world = _make_world(4096)          # slot 0 is reserved: room for 4095
    var full = List[Entity](length=1024, fill=Entity.INVALID)
    var rest = List[Entity](length=3071, fill=Entity.INVALID)
    assert_equal(world.spawn_empty_batch[DataVal](1024, Span(full)), 1024)
    assert_equal(world.spawn_empty_batch[Pos](3071, Span(rest)), 3071)
    assert_equal(world.spawn_empty_batch[DataVal](1, Span(rest)), 0)
    for i in range(1024):
        assert_true(world.set(full[i], DataVal(Float32(i))))
    assert_true(world.despawn(full[0]))
    for i in range(1, 1024):
        assert_equal(world.get[DataVal](full[i]).value().v, Float32(i))


def test_observers_fire_on_every_route() raises:
    var world = _make_world()
    _ = world.spawn(Hits(0))
    _ = world.register[ActiveTag]()
    for _ in range(2):                      # the second call finds both observers in place
        assert_true(world.observe[ActiveTag, TriggerKind.on_add, _count_hit]())
        assert_true(world.observe[DataVal, TriggerKind.on_add, _count_hit]())
    var sp = world.spawner[Pos, ActiveTag]()
    _ = sp.spawn(world, Pos(0.0, 0.0, 0.0), ActiveTag())
    var ents = List[Entity](length=4, fill=Entity.INVALID)
    _ = world.spawn_empty_batch[Pos, ActiveTag](4, Span(ents))
    assert_equal(world.get[Hits](_first()).value().n, Int64(5))
    _ = world.spawn_empty_batch[DataVal, Pos](4, Span(ents))
    assert_equal(world.get[Hits](_first()).value().n, Int64(9))

    assert_true(world.observe[Sparse[Shield], TriggerKind.on_add, _count_hit]())
    assert_true(world.observe[Sparse[Shield], TriggerKind.on_set, _count_hit]())
    assert_true(world.observe[Sparse[Shield], TriggerKind.on_remove, _count_hit]())
    var e = world.spawn(Pos(0.0, 0.0, 0.0), Sparse(Shield(1.0)))
    var base = world.get[Hits](_first()).value().n
    _ = world.set(e, Sparse(Shield(2.0)))          # on_set
    _ = world.remove[Sparse[Shield]](e)            # on_remove
    _ = world.insert(e, Sparse(Shield(3.0)))       # on_add + on_set
    _ = world.despawn(e)                           # on_remove
    assert_equal(world.get[Hits](_first()).value().n - base, Int64(5))


@no_inline
def _nested_scan(mut world: World) -> Tuple[Int, Int]:
    var rows = 0
    var wrong = 0
    var outer = world.query[Read[Pos], Read[Vel]]()
    for s1 in outer.read_slabs(world):     # last use of `outer`: the iterator must not point into it
        var inner = Query[Read[DataVal], Read[Pos]]()
        for s2 in inner.read_slabs(world):
            rows += len(s2) & 0
        var xs = s1.col[Pos, "x"]()
        var vs = s1.col[Vel, "vx"]()
        for i in range(len(s1)):
            rows += 1
            if xs[i] != 1.0 or vs[i] != 2.0:
                wrong += 1
    return (rows, wrong)


def test_query_iterators_and_match_sets_are_independent() raises:
    var world = _make_world()
    var pos = Pos(1.0, 1.0, 1.0)
    var vel = Vel(2.0, 2.0, 2.0)
    for _ in range(4):
        _ = world.spawn(pos, vel)
        _ = world.spawn(Shield(9.0), pos, vel)
        _ = world.spawn(DataVal(9.0), pos, vel)
        _ = world.insert(world.spawn(Shield(9.0), DataVal(9.0), pos), vel)
        _ = world.insert(world.spawn(Hits(9), DataVal(9.0), pos), vel)
    var scan = _nested_scan(world)
    assert_true(scan[0] == 20 and scan[1] == 0)

    # More live queries than the world has scratch slots
    var first = world.query[Read[DataVal]]()
    assert_equal(_Check.rows(first, world), 12)
    var others = List[Query[Read[Hits]]]()
    for i in range(64):
        others.append(world.query[Read[Hits]]())
        assert_equal(_Check.rows(others[i], world), 4)
    assert_equal(_Check.rows(first, world), 12)


def _fill_cold[o: MutOrigin](slab: MutSlab[o, Mut[Cold[Metadata]]], tag: UInt64):
    var col = slab.mut_blob[Cold[Metadata]]()
    for i in range(len(col)):
        col[i].value.tag_id = tag


def test_cold_and_sparse_query_markers() raises:
    var world = _make_world()
    var ents = List[Entity](length=4, fill=Entity.INVALID)
    # An empty batch leaves the cold chunk unallocated: rows read as zero until the first write.
    _ = world.spawn_empty_batch[DataVal, Cold[Metadata]](4, Span(ents))
    var cold = world.query[Read[Cold[Metadata]]]()
    assert_equal(_Check.rows(cold, world), 4)
    for row in cold.read_iter(world):
        assert_equal(row.get[Cold[Metadata]]().value.tag_id, UInt64(0))
    var cold_mut = world.query[Mut[Cold[Metadata]]]()
    _ = cold_mut.par_each_slab[UInt64, _fill_cold](world, UInt64(3))
    assert_equal(world.get[Cold[Metadata]](ents[2]).value().value.tag_id, UInt64(3))

    var holder = world.spawn(Pos(1.0, 0.0, 0.0), Sparse(Shield(5.0)))
    _ = world.spawn(Pos(2.0, 0.0, 0.0))
    var with_s = world.query[Read[Pos], With[Sparse[Shield]]]()
    var without_s = world.query[Read[Pos], Without[Sparse[Shield]]]()
    var read_s = world.query[Read[Pos], Read[Sparse[Shield]]]()
    assert_true(_Check.rows(with_s, world) == 1 and _Check.rows(without_s, world) == 1)
    for row in read_s.read_iter(world):
        assert_true(row.entity() == holder)
        assert_equal(row.get[Sparse[Shield]]().value.hp, Float32(5.0))
    var mut_s = world.query[Read[Pos], Mut[Sparse[Shield]]]()
    for row in mut_s.iter(world):
        row.set(Sparse(Shield(42.0)))
    assert_equal(world.get[Sparse[Shield]](holder).value().value.hp, Float32(42.0))


def test_changed_filters_combine_and_follow_moved_rows() raises:
    var world = _make_world()
    var ents = List[Entity]()
    for i in range(600):                    # more than one slab
        ents.append(world.spawn(DataVal(Float32(i)), Shield(Float32(i)), Cold(Metadata(UInt64(i), 0.0))))
    var shield = world.query[Read[Shield], Changed[Shield]]()
    var both = world.query[Read[DataVal], Changed[DataVal], Changed[Shield]]()
    var cold = world.query[Read[DataVal], Changed[Cold[Metadata]]]()
    assert_equal(_Check.rows(shield, world), 600)
    assert_equal(_Check.rows(both, world), 600)
    assert_equal(_Check.rows(cold, world), 600)

    _ = world.advance_epoch()
    _ = world.set(ents[1], DataVal(3.0))
    assert_equal(_Check.rows(shield, world), 0)
    assert_equal(_Check.rows(both, world), 0)
    assert_equal(_Check.rows(cold, world), 0)

    # Swap-remove moves the last row, written this epoch, to a slab without a write of its own
    _ = world.advance_epoch()
    _ = world.set(ents[599], Shield(99.0))
    _ = world.set(ents[599], Cold(Metadata(77, 0.0)))
    _ = world.despawn(ents[0])
    assert_true(_Check.sees(shield, world, ents[599]))
    assert_true(_Check.sees(cold, world, ents[599]))


def test_stale_and_foreign_handles_are_rejected() raises:
    var world = _make_world()
    var a = world.spawn(DataVal(1.0))
    var b = world.spawn(DataVal(2.0))
    assert_true(world.add_relation[Likes](a, b))
    assert_true(world.despawn(a))
    var reused = world.spawn(DataVal(3.0))
    assert_equal(reused.index(), a.index())
    assert_true(world.add_relation[Likes](reused, b))
    var tgts = List[Entity](length=4, fill=Entity.INVALID)
    assert_false(world.has_relation[Likes](a, b) or world.has_any_relation[Likes](a))
    assert_equal(world.relation_targets[Likes](a, Span(tgts)), 0)
    assert_false(world.remove_relation[Likes](a, b))
    assert_true(world.has_relation[Likes](reused, b))

    # A ComponentId and a Spawner made for another world
    var other = _make_world()
    var foreign_id = other.register[Pos]()
    assert_false(world.set(b, foreign_id, Pos(-1.0, -1.0, -1.0)) or world.has(b, foreign_id))
    assert_equal(world.get[DataVal](b).value().v, Float32(2.0))
    var sp = other.spawner[Vel, Pos]()
    var e = sp.spawn(world, Vel(4.0, 5.0, 6.0), Pos(7.0, 8.0, 9.0))
    assert_equal(world.get[Pos](e).value().x, Float32(7.0))
    assert_equal(world.get[Vel](e).value().vz, Float32(6.0))
    assert_false(world.has[DataVal](e))

    # A query of another world finds nothing until the types that it requires exist here
    var both = other.query[Read[DataVal], Read[Hits]]()
    var held = other.query[Read[DataVal], With[Sparse[Metadata]]]()
    assert_equal(_Check.rows(both, world) + _Check.rows(held, world), 0)
    _ = world.spawn(DataVal(4.0), Hits(1))
    assert_true(world.insert(b, Sparse(Metadata(1, 0.0))))
    assert_true(_Check.rows(both, world) == 1 and _Check.rows(held, world) == 1)

    # Storage follows from the type, so another class is refused
    assert_false(world.register[Shield](StorageClass.table_blob).is_valid())

    # A type first seen as a tag still stores its fields
    assert_true(world.add_tag[Shield](b))
    assert_equal(world.get[Shield](world.spawn(Shield(8.0))).value().hp, Float32(8.0))


def test_exact_snapshot_restores_handles_and_hierarchy() raises:
    var world = _make_world()
    var recycled = world.spawn(DataVal(1.0))
    for _ in range(65536):
        _ = world.despawn(recycled)
        recycled = world.spawn(DataVal(2.0))
    var parent = world.spawn(Pos(10.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var child = world.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    assert_true(world.reparent(child, parent))
    var sp = world.spawner[Pos, Vel]()
    var snap = List[UInt8](length=1 << 18, fill=0)
    var saved = world.save_snapshot(Span(snap), exact_handles=True)
    _ = sp.spawn(world, Pos(0.0, 0.0, 0.0), Vel(0.0, 0.0, 0.0))
    try:
        _ = world.load_snapshot(Span(snap)[0:saved], replace_existing=True)
    except e:
        raise Error("load_snapshot failed")
    assert_true(world.is_alive(recycled))

    # A cached spawner outlives the slabs that the load freed
    var spawned = sp.spawn(world, Pos(7.0, 8.0, 9.0), Vel(1.0, 1.0, 1.0))
    assert_equal(world.get[Pos](spawned).value().x, Float32(7.0))
    assert_equal(world.entity_count(), 4)

    _ = world.set(parent, Pos(20.0, 0.0, 0.0))
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    assert_equal(world.get[WorldPos](child).value().x, Float32(21.0))
    assert_false(world.reparent(parent, child))

    # Appending to a world with free slots must not hand out dead entities
    var small = _make_world()
    _ = small.spawn(DataVal(1.0))
    saved = small.save_snapshot(Span(snap), exact_handles=True)
    var emptied = _make_world()
    var ents = List[Entity](length=30, fill=Entity.INVALID)
    _ = emptied.spawn_empty_batch[DataVal](30, Span(ents))
    for i in range(30):
        _ = emptied.despawn(ents[i])
    try:
        _ = emptied.load_snapshot(Span(snap)[0:saved], replace_existing=False)
    except e:
        raise Error("append failed")
    assert_equal(emptied.spawn_empty_batch[DataVal](20, Span(ents)), 20)
    for i in range(20):
        assert_true(emptied.is_alive(ents[i]))


def test_tiles_outside_the_view_read_zeros_and_write_nothing() raises:
    var world = _make_world()
    var other = world.spawn(DataVal(5.0))
    for i in range(3):
        _ = world.spawn(Pos(Float32(i), 0.0, 0.0))
    var q = world.query[Mut[Pos]]()
    var junk = SIMD[DType.float32, TILE_WIDTH](1234.0)
    for slab in q.slabs(world):
        var p = slab.mut_planar[Pos]()
        for t in range(-64, 64):
            if t == 0:
                continue
            p.store_tile["x"](t, junk)
            p.store_tile_idx[1](t, junk)
            assert_equal(p.load_tile["x"](t)[0], 0.0)
            assert_equal(slab.planar[Pos]().load_tile_idx[0](t)[0], 0.0)
        assert_equal(p.load_tile["x"](0)[2], 2.0)
        assert_equal(p.load_tile["x", DType.float32, 16](0)[2], 2.0)
        assert_equal(p.load_tile_idx[1](0)[0], 0.0)
    assert_equal(world.get[DataVal](other).value().v, 5.0)


def test_core_marker_tags_disable_and_hide_entities() raises:
    var world = _make_world()
    var a = world.spawn(Pos(0.0, 0.0, 0.0))
    var b = world.spawn(Pos(1.0, 0.0, 0.0))
    var live = world.query[Read[Pos]]()
    var off = world.query[Read[Pos], With[CoreDisabled]]()
    assert_true(world.add_tag[CoreDisabled](a) and world.add_tag[CorePrefab](b))
    assert_true(world.has[CoreDisabled](a) and world.has[CorePrefab](b))
    var rows = 0
    for _ in live.read_iter(world):
        rows += 1
    assert_equal(rows, 0)
    for _ in off.read_iter(world):
        rows += 1
    assert_equal(rows, 1)
    assert_true(world.remove[CoreDisabled](a) and world.remove[CorePrefab](b))
    for _ in live.read_iter(world):
        rows += 1
    assert_equal(rows, 3)


def test_snapshot_loads_with_another_registration_order() raises:
    var world = _make_world()
    var ents = List[Entity]()
    for i in range(70):  # Enough rows for the planar columns to be saved as columns
        ents.append(world.spawn(Pos(Float32(i), 2.0, 3.0), Vel(4.0, Float32(i), 6.0)))
    var snap = List[UInt8](length=1 << 16, fill=0)
    var saved = world.save_snapshot(Span(snap), exact_handles=True)

    var swapped = _make_world()
    _ = swapped.register[Vel]()
    _ = swapped.register[Pos]()
    var fresh = _make_world()
    try:
        _ = swapped.load_snapshot(Span(snap)[0:saved])
        _ = fresh.load_snapshot(Span(snap)[0:saved])
    except e:
        raise Error("load_snapshot failed")
    _ = fresh.register[Pos]()
    for i in range(70):
        var pos = swapped.get[Pos](ents[i]).value()
        var vel = swapped.get[Vel](ents[i]).value()
        assert_true(pos.x == Float32(i) and pos.z == 3.0 and vel.vx == 4.0 and vel.vy == Float32(i))
        pos = fresh.get[Pos](ents[i]).value()
        assert_true(pos.x == Float32(i) and pos.y == 2.0 and pos.z == 3.0)


def test_hierarchy_skips_ancestors_without_the_columns() raises:
    var world = _make_world()
    var folder = world.spawn(DataVal(1.0))
    var child = world.spawn(Pos(1.0, 2.0, 3.0), WorldPos(0.0, 0.0, 0.0))
    var grand = world.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    assert_true(world.reparent(child, folder) and world.reparent(grand, child))
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    assert_equal(world.get[WorldPos](child).value().x, Float32(1.0))
    assert_equal(world.get[WorldPos](grand).value().x, Float32(2.0))


def test_hierarchy_runs_down_chains_of_consecutive_rows() raises:
    comptime N = 60
    var world = _make_world()
    var ents = List[Entity](capacity=N)
    var parents = List[Int](capacity=N)
    for i in range(N):
        # Ten rows per tree: a chain with one branch at its seventh node.
        parents.append(-1 if i % 10 == 0 else (i - 3 if i % 10 == 6 else i - 1))
        ents.append(world.spawn(Pos(Float32(i), 0.0, 0.0), WorldPos(0.0, 0.0, 0.0)))
        if parents[i] >= 0:
            assert_true(world.reparent(ents[i], ents[parents[i]]))
    parents[24] = 13
    assert_true(world.reparent(ents[24], ents[13]))
    assert_equal(world.propagate_hierarchy[Pos, WorldPos](), UInt32(N))
    for i in range(N):
        var expected: Float32 = 0.0
        var j = i
        while j >= 0:
            expected += Float32(j)
            j = parents[j]
        assert_equal(world.get[WorldPos](ents[i]).value().x, expected)


def test_hierarchy_row_layouts_reach_every_node() raises:
    var layouts: List[List[Int]] = [[1, -1, -1, 2], [-1, 0, 1, -1, -1, 4, 5, 6, 7, 8, 3]]
    for fan in range(1, 10):                # nine roots, then `fan` consecutive children under each row
        var tree = List[Int]()
        for i in range(9 + 27 * fan):
            tree.append(-1 if i < 9 else (i - 9) // fan)
        layouts.append(tree^)
    for parents in layouts:
        var n = len(parents)
        var world = _make_world()
        var in_place = _make_world()        # local and world positions share one column
        var ents = List[Entity]()
        var alone = List[Entity]()
        for i in range(n):
            var pos = Pos(Float32(i + 1), Float32(2 * i), -1.0)
            ents.append(world.spawn(pos, WorldPos(0.0, 0.0, 0.0)))
            alone.append(in_place.spawn(pos))
        for i in range(n):
            if parents[i] >= 0:
                assert_true(world.reparent(ents[i], ents[parents[i]]))
                assert_true(in_place.reparent(alone[i], alone[parents[i]]))
        assert_equal(in_place.propagate_hierarchy[Pos, Pos](), UInt32(n))
        var moved = world.query[Read[WorldPos], Changed[WorldPos]]()
        for watched in range(2):            # the second pass moves the first row and all below it, and stamps them
            _ = world.set(ents[0], Pos(Float32(1 + 50 * watched), 0.0, -1.0))
            assert_equal(world.propagate_hierarchy[Pos, WorldPos](), UInt32(n))
            var moves = 0
            for i in range(n):
                var x = 0
                var y = 0
                var z = 0
                var below = False
                var j = i
                while j >= 0:
                    x += j + 1
                    y += 2 * j
                    z -= 1
                    below = below or j == 0
                    j = parents[j]
                moves += Int(below)
                var w = world.get[WorldPos](ents[i]).value()
                assert_true(w.x == Float32(x + (50 * watched if below else 0)) and w.y == Float32(y) and w.z == Float32(z))
                var p = in_place.get[Pos](alone[i]).value()
                assert_true(p.x == Float32(x) and p.y == Float32(y) and p.z == Float32(z))
            var stamped = _Check.rows(moved, world)
            assert_true(moves <= stamped <= n)
            _ = world.advance_epoch()
        _ = world.propagate_hierarchy[Pos, WorldPos]()
        assert_equal(_Check.rows(moved, world), 0)


def test_hierarchy_with_more_than_65535_slab_pairs() raises:
    comptime KIDS = 70000
    var world = _make_world(KIDS + 8)
    var ents = List[Entity](capacity=KIDS + 2)
    ents.append(world.spawn(Pos(10.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0)))
    ents.append(world.spawn(Pos(20.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0), DataVal(0.0)))
    for i in range(KIDS):
        ents.append(world.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0)))
        _ = world.reparent(ents[i + 2], ents[i & 1])
    assert_equal(world.propagate_hierarchy[Pos, WorldPos](), UInt32(KIDS + 2))
    for i in range(KIDS):
        assert_equal(world.get[WorldPos](ents[i + 2]).value().x, Float32(21.0) if (i & 1) != 0 else Float32(11.0))


def test_childof_relation_is_the_hierarchy() raises:
    var world = _make_world()
    var first = world.spawn(DataVal(1.0))
    var second = world.spawn(DataVal(2.0))
    var child = world.spawn(DataVal(3.0))
    var found = List[Entity](length=2, fill=Entity.INVALID)

    assert_true(world.add_relation[ChildOf](child, first))
    assert_true(world.reparent(child, second))
    assert_true(world.has_relation[ChildOf](child, second) and world.has_any_relation[ChildOf](child))
    assert_false(world.has_relation[ChildOf](child, first))
    assert_equal(world.relation_targets[ChildOf](child, Span(found)), 1)
    assert_true(found[0] == second)
    assert_equal(world.relation_sources[ChildOf](second, Span(found)), 1)
    assert_true(found[0] == child)

    # Cycles, cascade policies and payloads are refused and leave the parent alone
    assert_false(world.add_relation[ChildOf](second, child))
    assert_false(world.add_relation[ChildOf](child, first, OnDeletePolicy.cascade))
    assert_false(world.add_relation[ChildOf](child, first, payload=1))
    assert_false(world.remove_relation[ChildOf](child, first))
    assert_true(world.has_relation[ChildOf](child, second))
    assert_true(world.remove_relation[ChildOf](child, second))
    assert_false(world.has_any_relation[ChildOf](child))

    # Deferred forms, including an unrelate queued before the parent link exists
    var deferred = world.commands()
    assert_true(deferred.relate[ChildOf](child, first) and deferred.unrelate[ChildOf](child, first))
    assert_true(deferred.relate[ChildOf](second, first))
    assert_false(deferred.relate[ChildOf](child, second, payload=1))
    _ = world.flush_commands()
    assert_false(world.has_any_relation[ChildOf](child))
    assert_true(world.has_relation[ChildOf](second, first))

    assert_true(world.add_relation[ChildOf](child, second, OnDeletePolicy.exclusive_remove))
    _ = world.despawn_recursive(first)
    assert_false(world.is_alive(second) or world.is_alive(child))


def test_changed_sees_each_write_once() raises:
    var world = _make_world()
    var ents = List[Entity]()
    for i in range(24):
        ents.append(world.spawn(DataVal(Float32(i)), Shield(0.0), Cold(Metadata(UInt64(i), 0.0))))
    # Shield and DataVal use different stamp storage: the first column lives in the slab header.
    var first = world.query[Read[DataVal], Changed[DataVal]]()
    var second = world.query[Read[Shield], Changed[Shield]]()
    var cold = world.query[Read[DataVal], Changed[Cold[Metadata]]]()
    assert_true(_Check.rows(first, world) == 24 and _Check.rows(second, world) == 24 and _Check.rows(cold, world) == 24)

    for advance in range(2):                # read in the epoch of the write, then in the next one
        _ = world.set(ents[9], DataVal(1.0))
        _ = world.set(ents[17], Shield(1.0))
        _ = world.set(ents[9], Cold(Metadata(1, 0.0)))
        if advance == 1:
            _ = world.advance_epoch()
        assert_true(_Check.sees(first, world, ents[9]) and _Check.sees(second, world, ents[17]) and _Check.sees(cold, world, ents[9]))
        assert_equal(_Check.rows(first, world) + _Check.rows(second, world) + _Check.rows(cold, world), 0)

    # A query skips what it writes itself, but not another write to the same tile during its loop
    var bump = world.query[Mut[DataVal], Changed[DataVal]]()
    _ = _Check.touch(bump, world, Entity.INVALID)
    assert_equal(_Check.touch(bump, world, Entity.INVALID), 0)
    _ = world.set(ents[0], DataVal(2.0))
    assert_equal(_Check.touch(bump, world, ents[0]), 8)
    assert_equal(_Check.touch(bump, world, Entity.INVALID), 8)


def test_propagation_marks_the_children_it_moves() raises:
    var world = _make_world()
    var root = world.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var still = world.spawn(Pos(5.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var kids = List[Entity]()
    for i in range(64):                     # runs, pairs and single rows of the wave plan
        kids.append(world.spawn(Pos(Float32(i), 0.0, 0.0), WorldPos(0.0, 0.0, 0.0), Shield(0.0)))
    for i in range(64):
        if i < 32 or 33 <= i <= 40:
            assert_true(world.reparent(kids[i], still if i >= 32 else (kids[i - 1] if i % 5 == 1 else root)))
    var moved = world.query[Read[WorldPos], Changed[WorldPos]]()
    var locals = world.query[Read[Pos], Changed[Pos]]()
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    assert_equal(_Check.rows(moved, world), 66)     # nothing had read WorldPos before this move
    _ = _Check.rows(locals, world)

    _ = world.advance_epoch()
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    assert_equal(_Check.rows(moved, world), 0)

    _ = world.set(root, Pos(2.0, 0.0, 0.0))
    _ = _Check.rows(locals, world)
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    var seen = List[Bool](length=64, fill=False)
    for row in moved.read_iter(world):
        for i in range(64):
            seen[i] = seen[i] or row.entity() == kids[i]
    for i in range(64):
        assert_equal(seen[i], i < 32)
    assert_equal(_Check.rows(locals, world), 0)

    # Children 33 to 40 are one SIMD step over two tiles, and only the last one is in the second tile
    _ = world.set(still, Pos(6.0, 0.0, 0.0))
    _ = world.propagate_hierarchy[Pos, WorldPos]()
    assert_true(_Check.sees(moved, world, kids[40]))


def test_changed_starts_over_in_another_world() raises:
    var home = _make_world()
    _ = home.spawn(Pos(0.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var q1 = home.query[Read[WorldPos], Changed[WorldPos]]()
    var q2 = home.query[Read[WorldPos], Changed[WorldPos]]()
    for _ in range(4):
        _ = home.advance_epoch()
    assert_true(_Check.rows(q1, home) == 1 and _Check.rows(q2, home) == 1)

    # The clock of the other world is ahead of the ticks, and its rows are older than them
    var other = _make_world()
    var root = other.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    var child = other.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
    assert_true(other.reparent(child, root))
    _ = other.spawn(WorldPos(0.0, 0.0, 0.0), Shield(0.0))
    for _ in range(20):
        _ = other.advance_epoch()
    _ = other.propagate_hierarchy[Pos, WorldPos]()
    assert_equal(_Check.rows(q1, other), 3)
    assert_equal(_Check.rows(q2, other), 3)
    assert_equal(_Check.rows(q1, other) + _Check.rows(q2, other), 0)


def test_query_resets_across_reused_world_address() raises:
    for _ in range(32):
        var home = _make_world()
        _ = home.spawn(Pos(1.0, 2.0, 3.0), WorldPos(0.0, 0.0, 0.0))
        var q1 = home.query[Read[WorldPos], Changed[WorldPos]]()
        var q2 = home.query[Read[WorldPos], Changed[WorldPos]]()
        var q_pos = home.query[Read[Pos]]()
        for _ in range(4):
            _ = home.advance_epoch()
        assert_equal(_Check.rows(q1, home), 1)
        assert_equal(_Check.rows(q2, home), 1)
        assert_equal(_Check.rows(q_pos, home), 1)
        home^.destroy()

        var other = _make_world()
        # Register a different first component so Pos gets a new cid at the same archetype_generation.
        _ = other.spawn(Shield(9.0), Pos(4.0, 5.0, 6.0), WorldPos(1.0, 2.0, 3.0))
        var root = other.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
        var child = other.spawn(Pos(1.0, 0.0, 0.0), WorldPos(0.0, 0.0, 0.0))
        assert_true(other.reparent(child, root))
        for _ in range(20):
            _ = other.advance_epoch()
        _ = other.propagate_hierarchy[Pos, WorldPos]()
        assert_equal(_Check.rows(q1, other), 3)
        assert_equal(_Check.rows(q2, other), 3)
        assert_equal(_Check.rows(q1, other) + _Check.rows(q2, other), 0)
        var pos_sum = Float32(0.0)
        var pos_n = 0
        for row in q_pos.read_iter(other):
            pos_sum += row.get[Pos]().x
            pos_n += 1
        assert_equal(pos_n, 3)
        assert_almost_equal(pos_sum, Float32(6.0), atol=1e-5)
        other^.destroy()


def test_changed_survives_the_end_of_the_epoch_counter() raises:
    var world = _make_world()
    var ents = List[Entity]()
    for i in range(24):
        ents.append(world.spawn(DataVal(Float32(i)), Shield(0.0), Cold(Metadata(UInt64(i), 0.0))))
    var first = world.query[Read[DataVal], Changed[DataVal]]()
    var second = world.query[Read[Shield], Changed[Shield]]()
    var cold = world.query[Read[DataVal], Changed[Cold[Metadata]]]()
    assert_true(_Check.rows(first, world) == 24 and _Check.rows(second, world) == 24 and _Check.rows(cold, world) == 24)

    world.raw_mut().change_epoch = 0xFFFFFFFE
    for _ in range(4):
        _ = world.set(ents[9], DataVal(1.0))
        _ = world.set(ents[17], Shield(1.0))
        _ = world.set(ents[9], Cold(Metadata(1, 0.0)))
        assert_true(_Check.sees(first, world, ents[9]) and _Check.sees(second, world, ents[17]) and _Check.sees(cold, world, ents[9]))
        assert_equal(_Check.rows(first, world) + _Check.rows(second, world) + _Check.rows(cold, world), 0)
    _ = world.set(ents[9], DataVal(2.0))
    assert_equal(_Check.rows(first, world), 8)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
