"""Standalone deterministic ECS tick replay, FNV-64 checkpoint & snapshot parity tests.

Compiles with `-I packages -I modules --Werror` (depends on `ecs`, `math`, `scene`, and `sim_runtime`).
Verifies:
1. 120-tick scripted input session replayed twice from scratch yields bit-identical
   FNV-64 world hashes at every checkpoint despite distinct heap allocation addresses.
2. Mid-run exact-handle ECS snapshot restore at tick 59 followed by replay of ticks
   60..119 yields bit-identical FNV-64 hashes at every subsequent checkpoint.
3. Canonical binary `replay_encode` / `replay_decode` roundtrip plus typed `ReplayStatus`
   error detection (`err_null`, `err_overflow`, `err_magic`, `err_version`, `err_corrupt`).
4. Perturbing a single input tick is immediately caught by `replay_verify_checkpoints`
   with `ReplayStatus.err_mismatch` and the exact diverging checkpoint tick.
"""

from std.benchmark import keep
from std.collections import List
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_true
from ecs import (
    COMP_HIERARCHY,
    COMP_RENDER,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    EcsWorld,
    ecs_spawn_archetype,
    ecs_world_destroy,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
)
from ecs.archetype import entity_index
from ecs.slab import (
    COL_LOCAL_Y,
    COL_VEL_X,
    COL_VEL_Y,
    COL_VEL_Z,
    COL_YAW,
    slab_col_f32,
)
from scene.scene_runtime import scene_step_simulation, scene_world_init
from scene.scene_state import scene_set_sim_running, scene_sim_time
from sim_runtime.replay import (
    REPLAY_CHECKPOINT_BYTES,
    REPLAY_EVENT_BYTES,
    REPLAY_HEADER_BYTES,
    REPLAY_MAGIC,
    REPLAY_VERSION,
    ReplayCheckpoint,
    ReplayHeader,
    ReplayStatus,
    ReplayTickEvent,
    ecs_world_state_hash_fnv64,
    replay_decode,
    replay_encode,
    replay_encoded_size,
    replay_verify_checkpoints,
    verify_replay_layouts,
)

comptime TOTAL_TICKS: Int = 120
comptime CHECKPOINT_INTERVAL: Int = 15
comptime SNAPSHOT_TICK: Int = 59
comptime FIXED_DT: Float32 = Float32(1.0 / 60.0)
comptime SESSION_SEED: UInt64 = 0x5EED1234C0DE5678

comptime ACT_IMPULSE_Y: UInt32 = 1 << 0
comptime ACT_BRAKE: UInt32 = 1 << 1
comptime ACT_SPIN_BOOST: UInt32 = 1 << 2
comptime BTN_STRAFE: UInt32 = 1 << 0


def _test_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var a = UInt64(align) if align >= 64 else UInt64(64)
    var s = (size + a - 1) & ~(a - 1)
    if s == 0:
        s = a
    var p = external_call["aligned_alloc", Int](a, s)
    if p == 0:
        return None
    _ = external_call["memset", Int](p, Int32(0), s)
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _test_free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    _ = size
    if Int(ptr) != 0:
        external_call["free", NoneType](ptr)


def _build_scripted_inputs() -> List[ReplayTickEvent]:
    var events = List[ReplayTickEvent](capacity=TOTAL_TICKS)
    for t in range(TOTAL_TICKS):
        var mask: UInt32 = 0
        var ax = Float32(0.0)
        var ay = Float32(0.0)
        var px = Float32(t) * Float32(0.025) - Float32(1.5)
        var py = Float32(0.5)
        var btns: UInt32 = 0
        if t >= 4 and t < 40:
            ax = Float32(1.0)
            ay = Float32(0.25)
        elif t >= 40 and t < 80:
            ax = Float32(-0.75)
            ay = Float32(0.5)
            btns = BTN_STRAFE
        elif t >= 80 and t < 110:
            ax = Float32(0.5)
            ay = Float32(-0.5)
        if t == 12 or t == 52 or t == 92:
            mask |= ACT_IMPULSE_Y
        if t == 36 or t == 76:
            mask |= ACT_BRAKE
        if t >= 60 and t < 90:
            mask |= ACT_SPIN_BOOST
        events.append(ReplayTickEvent(UInt32(t), mask, ax, ay, px, py, btns, 0))
    return events^


def _init_scene(mut world: EcsWorld) raises -> List[UInt64]:
    var rc = scene_world_init(world, _test_alloc, UInt32(1), 1024, _test_free)
    assert_equal(rc, Int32(0))

    var mask_dyn = COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var mask_child = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY

    var ids = List[UInt64](capacity=6)
    var root = ecs_spawn_archetype(world, _test_alloc, _test_free, mask_dyn, 0, 0, 0.0, 1.0, 0.0, 0.2, 0.0, -0.1)
    var body_a = ecs_spawn_archetype(world, _test_alloc, _test_free, mask_dyn, 0, 0, -2.0, 0.5, 1.5, 0.5, 0.1, 0.0)
    var body_b = ecs_spawn_archetype(world, _test_alloc, _test_free, mask_dyn, 0, 0, 2.5, 0.75, -1.25, -0.4, 0.0, 0.3)
    var child_a = ecs_spawn_archetype(world, _test_alloc, _test_free, mask_child, 0, body_a, 0.5, 0.25, -0.5)
    var child_b = ecs_spawn_archetype(world, _test_alloc, _test_free, mask_child, 0, body_b, -0.5, 0.5, 0.5)

    _set_entity_yaw(world, body_a, 0.25)
    _set_entity_yaw(world, body_b, -0.5)
    _set_entity_yaw(world, child_a, 0.1)
    _set_entity_yaw(world, child_b, -0.2)

    ids.append(root)
    ids.append(body_a)
    ids.append(body_b)
    ids.append(child_a)
    ids.append(child_b)
    return ids^


def _set_entity_yaw(mut world: EcsWorld, eid: UInt64, yaw: Float32):
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var r = Int(rec.row_in_slab)
    slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=r] = yaw


def _apply_input_and_step(
    mut world: EcsWorld,
    ids: List[UInt64],
    ev: ReplayTickEvent,
    dt: Float32,
):
    var hero = ids[1]
    var partner = ids[2]
    var rec_h = world.entities()[unsafe_offset=Int(entity_index(hero))]
    var rh = Int(rec_h.row_in_slab)
    var vx_h = slab_col_f32(rec_h.slab_ptr, COL_VEL_X)
    var vy_h = slab_col_f32(rec_h.slab_ptr, COL_VEL_Y)
    var vz_h = slab_col_f32(rec_h.slab_ptr, COL_VEL_Z)
    var yaw_h = slab_col_f32(rec_h.slab_ptr, COL_YAW)

    vx_h[unsafe_offset=rh] += ev.axis_x * Float32(4.0) * dt
    vz_h[unsafe_offset=rh] += ev.axis_y * Float32(3.5) * dt
    if (ev.action_mask & ACT_IMPULSE_Y) != 0:
        vy_h[unsafe_offset=rh] += Float32(6.0)
    if (ev.action_mask & ACT_BRAKE) != 0:
        vx_h[unsafe_offset=rh] *= Float32(0.5)
        vz_h[unsafe_offset=rh] *= Float32(0.5)
    var spin_rate = Float32(2.0) if (ev.action_mask & ACT_SPIN_BOOST) != 0 else Float32(0.5)
    yaw_h[unsafe_offset=rh] += (spin_rate + ev.pointer_x * Float32(0.25)) * dt
    vy_h[unsafe_offset=rh] -= Float32(9.81) * dt

    if (ev.buttons & BTN_STRAFE) != 0:
        var rec_p = world.entities()[unsafe_offset=Int(entity_index(partner))]
        var rp = Int(rec_p.row_in_slab)
        slab_col_f32(rec_p.slab_ptr, COL_VEL_X)[unsafe_offset=rp] -= ev.axis_x * Float32(2.0) * dt

    _ = scene_step_simulation(world, dt, UInt64(ev.tick), None, False, False)

    # Deterministic ground clamp after integration.
    var ly_h = slab_col_f32(rec_h.slab_ptr, COL_LOCAL_Y)
    if ly_h[unsafe_offset=rh] < Float32(0.0):
        ly_h[unsafe_offset=rh] = Float32(0.0)
        vy_h[unsafe_offset=rh] = Float32(0.0)


def _run_session(
    events: List[ReplayTickEvent],
    capture_snapshot: Bool,
    mut out_snap_buf: List[UInt8],
    mut out_snap_bytes: UInt64,
    mut out_initial_hash: UInt64,
    mut out_final_hash: UInt64,
) raises -> List[ReplayCheckpoint]:
    var world = EcsWorld.empty()
    var ids = _init_scene(world)
    out_initial_hash = ecs_world_state_hash_fnv64(world)
    var cps = List[ReplayCheckpoint](capacity=TOTAL_TICKS // CHECKPOINT_INTERVAL)

    for t in range(TOTAL_TICKS):
        _apply_input_and_step(world, ids, events[t], FIXED_DT)
        if (t + 1) % CHECKPOINT_INTERVAL == 0:
            var h = ecs_world_state_hash_fnv64(world)
            cps.append(ReplayCheckpoint(UInt32(t), world.alive_entity_count, h, scene_sim_time(world), 0))
        if capture_snapshot and t == SNAPSHOT_TICK:
            out_snap_bytes = ecs_world_snapshot_save(
                world,
                UInt64(Int(out_snap_buf.unsafe_ptr())),
                UInt64(len(out_snap_buf)),
                exact_handles=True,
            )

    out_final_hash = ecs_world_state_hash_fnv64(world)
    ecs_world_destroy(world, _test_free)
    return cps^


def test_deterministic_replay_and_midrun_snapshot() raises:
    verify_replay_layouts()

    var events = _build_scripted_inputs()
    var snap_buf = List[UInt8](length=131072, fill=0)
    var snap_bytes: UInt64 = 0
    var init_a: UInt64 = 0
    var final_a: UInt64 = 0
    var cps_a = _run_session(events, True, snap_buf, snap_bytes, init_a, final_a)
    assert_equal(len(cps_a), TOTAL_TICKS // CHECKPOINT_INTERVAL)
    assert_true(snap_bytes > UInt64(64))

    # Run 2 from scratch: bit-identical initial, checkpoint, and final FNV-64 hashes.
    var dummy_snap = List[UInt8](length=64, fill=0)
    var dummy_bytes: UInt64 = 0
    var init_b: UInt64 = 0
    var final_b: UInt64 = 0
    var cps_b = _run_session(events, False, dummy_snap, dummy_bytes, init_b, final_b)
    assert_equal(init_a, init_b)
    assert_equal(final_a, final_b)

    var mismatch_tick: UInt32 = 0
    var st = replay_verify_checkpoints(
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps_a.unsafe_ptr())),
        len(cps_a),
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps_b.unsafe_ptr())),
        len(cps_b),
        mismatch_tick,
    )
    assert_true(st == ReplayStatus.ok)

    # Run 3 from mid-run exact-handle snapshot (tick 59 -> replay ticks 60..119).
    var snap_world = EcsWorld.empty()
    var snap_ids = _init_scene(snap_world)
    var restored = ecs_world_snapshot_load(
        snap_world,
        _test_alloc,
        _test_free,
        UInt64(Int(snap_buf.unsafe_ptr())),
        snap_bytes,
        0,
        True,
    )
    assert_equal(restored, Int32(5))
    scene_set_sim_running(snap_world, 1)
    var mid_cp_idx = (SNAPSHOT_TICK + 1) // CHECKPOINT_INTERVAL - 1
    assert_equal(ecs_world_state_hash_fnv64(snap_world), cps_a[mid_cp_idx].state_hash)

    var cps_tail = List[ReplayCheckpoint](capacity=len(cps_a) - (mid_cp_idx + 1))
    for t in range(SNAPSHOT_TICK + 1, TOTAL_TICKS):
        _apply_input_and_step(snap_world, snap_ids, events[t], FIXED_DT)
        if (t + 1) % CHECKPOINT_INTERVAL == 0:
            var h = ecs_world_state_hash_fnv64(snap_world)
            cps_tail.append(ReplayCheckpoint(UInt32(t), snap_world.alive_entity_count, h, scene_sim_time(snap_world), 0))

    assert_equal(ecs_world_state_hash_fnv64(snap_world), final_a)
    var expected_tail = List[ReplayCheckpoint](capacity=len(cps_tail))
    for i in range(mid_cp_idx + 1, len(cps_a)):
        expected_tail.append(cps_a[i])
    var tail_mismatch: UInt32 = 0
    var tail_st = replay_verify_checkpoints(
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(expected_tail.unsafe_ptr())),
        len(expected_tail),
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps_tail.unsafe_ptr())),
        len(cps_tail),
        tail_mismatch,
    )
    assert_true(tail_st == ReplayStatus.ok)
    ecs_world_destroy(snap_world, _test_free)
    keep(snap_buf)

    # Binary encode/decode roundtrip and typed ReplayStatus error paths.
    var hdr = ReplayHeader(
        REPLAY_MAGIC,
        REPLAY_VERSION,
        FIXED_DT,
        SESSION_SEED,
        UInt32(TOTAL_TICKS),
        UInt32(CHECKPOINT_INTERVAL),
        UInt32(len(events)),
        UInt32(len(cps_a)),
        init_a,
        final_a,
        0,
    )
    var need = replay_encoded_size(len(events), len(cps_a))
    assert_equal(
        need,
        REPLAY_HEADER_BYTES + len(events) * REPLAY_EVENT_BYTES + len(cps_a) * REPLAY_CHECKPOINT_BYTES,
    )

    var bin = List[UInt8](length=need, fill=0)
    var ev_in = Pointer[ReplayTickEvent, ImmAnyOrigin](unsafe_from_address=Int(events.unsafe_ptr()))
    var cp_in = Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps_a.unsafe_ptr()))
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(bin.unsafe_ptr()))
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bin.unsafe_ptr()))
    var written = 0

    assert_true(replay_encode(hdr, ev_in, len(events), cp_in, len(cps_a), None, need, written) == ReplayStatus.err_null)
    assert_true(replay_encode(hdr, None, len(events), cp_in, len(cps_a), dst, need, written) == ReplayStatus.err_null)
    assert_true(replay_encode(hdr, ev_in, len(events), cp_in, len(cps_a), dst, need - 1, written) == ReplayStatus.err_overflow)
    assert_true(replay_encode(hdr, ev_in, len(events), cp_in, len(cps_a), dst, need, written) == ReplayStatus.ok)
    assert_equal(written, need)

    var dec_hdr = ReplayHeader.empty()
    var dec_events = List[ReplayTickEvent](length=TOTAL_TICKS, fill=ReplayTickEvent.empty())
    var dec_cps = List[ReplayCheckpoint](length=len(cps_a), fill=ReplayCheckpoint.empty())
    var dec_ev_p = Pointer[ReplayTickEvent, MutUntrackedOrigin](unsafe_from_address=Int(dec_events.unsafe_ptr()))
    var dec_cp_p = Pointer[ReplayCheckpoint, MutUntrackedOrigin](unsafe_from_address=Int(dec_cps.unsafe_ptr()))

    assert_true(replay_decode(None, need, dec_hdr, dec_ev_p, TOTAL_TICKS, dec_cp_p, len(cps_a)) == ReplayStatus.err_null)
    assert_true(replay_verify_checkpoints(None, 1, cp_in, 1, mismatch_tick) == ReplayStatus.err_null)
    assert_true(replay_decode(src, REPLAY_HEADER_BYTES - 1, dec_hdr, dec_ev_p, TOTAL_TICKS, dec_cp_p, len(cps_a)) == ReplayStatus.err_corrupt)
    assert_true(replay_decode(src, need - 1, dec_hdr, dec_ev_p, TOTAL_TICKS, dec_cp_p, len(cps_a)) == ReplayStatus.err_corrupt)
    assert_true(replay_decode(src, need, dec_hdr, dec_ev_p, TOTAL_TICKS - 1, dec_cp_p, len(cps_a)) == ReplayStatus.err_overflow)

    bin[0] ^= 0xFF
    assert_true(replay_decode(src, need, dec_hdr, dec_ev_p, TOTAL_TICKS, dec_cp_p, len(cps_a)) == ReplayStatus.err_magic)
    bin[0] ^= 0xFF

    bin[8] = 99
    assert_true(replay_decode(src, need, dec_hdr, dec_ev_p, TOTAL_TICKS, dec_cp_p, len(cps_a)) == ReplayStatus.err_version)
    bin[8] = UInt8(REPLAY_VERSION)

    bin[need - 1] ^= 0x01
    assert_true(replay_decode(src, need, dec_hdr, dec_ev_p, TOTAL_TICKS, dec_cp_p, len(cps_a)) == ReplayStatus.err_corrupt)
    bin[need - 1] ^= 0x01

    assert_true(replay_decode(src, need, dec_hdr, dec_ev_p, TOTAL_TICKS, dec_cp_p, len(cps_a)) == ReplayStatus.ok)
    assert_equal(dec_hdr.seed, SESSION_SEED)
    assert_equal(dec_hdr.tick_count, UInt32(TOTAL_TICKS))
    assert_equal(dec_hdr.initial_hash, init_a)
    assert_equal(dec_hdr.final_hash, final_a)
    assert_equal(dec_events[52].action_mask, events[52].action_mask)
    assert_equal(dec_cps[len(cps_a) - 1].state_hash, cps_a[len(cps_a) - 1].state_hash)

    # Perturb a single input tick (tick 47) -> checkpoint verifier detects exact mismatch at tick 59!
    dec_events[47].axis_x += Float32(0.001)
    var init_p: UInt64 = 0
    var final_p: UInt64 = 0
    var cps_perturbed = _run_session(dec_events, False, dummy_snap, dummy_bytes, init_p, final_p)
    assert_equal(init_p, init_a)
    assert_true(final_p != final_a)

    var bad_tick: UInt32 = 0
    var bad_st = replay_verify_checkpoints(
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(dec_cps.unsafe_ptr())),
        len(dec_cps),
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps_perturbed.unsafe_ptr())),
        len(cps_perturbed),
        bad_tick,
    )
    assert_true(bad_st == ReplayStatus.err_mismatch)
    assert_equal(bad_tick, UInt32(59))

    keep(bin)
    keep(events)
    keep(cps_a)
    keep(cps_b)
    keep(dec_events)
    keep(dec_cps)
    keep(cps_perturbed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
