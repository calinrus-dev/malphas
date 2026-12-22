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
    Changed, Cold, EcsError, Entity, Mut, MutSlab, MutTile, OnDeletePolicy, Opt, PagePtr,
    Query, Read, Schedule, Sparse, Spawner, SystemCtx, TriggerKind, With, Without, World,
    WorldRef, scale_col_4x,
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
struct HitEvent(TrivialRegisterPassable):
    var attacker: Entity
    var victim: Entity
    var damage: Float32


struct Likes:
    pass


struct OwnedBy:
    pass


def _make_world(cap: Int = 4096) raises -> World:
    try:
        return World.create(_test_alloc, _test_free, max_entities=cap)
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
