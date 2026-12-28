"""A world put back to a snapshot repeats the bits of the first run."""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from math import Quat, Vec3f
from physics import *
from physics.snapshot import physics_world_grow

comptime DT: Float32 = 1.0 / 60.0


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def large_only(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    if n < 1 << 20:
        return None
    return alloc(n, a)


def free(ptr: OpaquePointer[MutUntrackedOrigin], n: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


def rig(cap: Int, joints: Int) raises -> Tuple[PhysicsWorld, PhysicsJointBank]:
    var w = PhysicsWorld.empty()
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_world_init(w, alloc, cap), 0)
    assert_equal(physics_joint_bank_init(bank, alloc, joints, 256), 0)
    return (w^, bank^)


def build(mut w: PhysicsWorld, mut bank: PhysicsJointBank):
    """A pile that falls, a column that sleeps by then, and a hanging chain that a motor bends."""
    w.sleep_delay_sec = 0.3
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    for i in range(60):
        var p = Vec3f(Float32(i % 4) * 0.45, 0.5 + 0.5 * Float32(i // 16), Float32((i // 4) % 4) * 0.45)
        var half = Vec3f(0.2, 0.2, 0.2)
        _ = physics_spawn_body(w, BodyDesc.dynamic_box(p, half) if i % 2 == 0 else BodyDesc.dynamic_sphere(p, 0.2))
    for i in range(4):
        _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(20, 0.25 + 0.5 * Float32(i), 0), Vec3f(0.25, 0.25, 0.25)))
    var last = physics_spawn_body(w, BodyDesc.static_box(Vec3f(5, 5, 0), Vec3f(0.1, 0.1, 0.1)))
    for i in range(6):
        var next = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(5.25 + 0.5 * Float32(i), 5, 0), Vec3f(0.2, 0.05, 0.05)))
        var joint = physics_joint_add(bank, JOINT_HINGE, last, next, Vec3f(0.25 if i > 0 else Float32(0), 0, 0), Vec3f(-0.25, 0, 0))
        _ = physics_joint_set_limits(bank, joint, -0.4, 0.4)
        _ = physics_joint_set_motor(bank, joint, 1, 2)
        last = next


def play(mut w: PhysicsWorld, mut bank: PhysicsJointBank) -> UInt64:
    """Steps on, knocks the column over, swaps a body for another one, and hashes what comes out."""
    var h = UInt64(0xCBF29CE484222325)
    for i in range(60):
        physics_step(w, bank, DT)
        if i == 5:
            var hammer = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(18, 1.5, 0), 0.3, 5))
            physics_set_velocity(w, hammer, Vec3f(20, 0, 0))
            h = (h ^ hammer) * 0x100000001B3
        if i == 10:
            _ = physics_despawn_body(w, body_handle_make(3, w.u32_col(w.off_gen)[unsafe_offset=3]))
            h = (h ^ physics_spawn_body(w, BodyDesc.static_box(Vec3f(0.5, 0.1, 0.5), Vec3f(0.1, 0.1, 0.1)))) * 0x100000001B3
        h = (h ^ UInt64(physics_collect_events(w, bank))) * 0x100000001B3
    return digest(w, h)


def digest(w: PhysicsWorld, seed: UInt64) -> UInt64:
    var h = seed
    for off in [w.off_px, w.off_py, w.off_pz, w.off_qx, w.off_qy, w.off_qz, w.off_qw, w.off_vx, w.off_wy, w.off_flags, w.off_gen]:
        for i in range(w.high_water):
            h = (h ^ UInt64(w.u32_col(off)[unsafe_offset=i])) * 0x100000001B3
    return h


def test_a_snapshot_repeats_the_same_bits() raises:
    var w, bank = rig(128, 16)
    build(w, bank)
    for _ in range(30):
        physics_step(w, bank, DT)
    assert_equal(w.stats.sleeping_count, 4)
    var bytes = physics_snapshot_bytes(w, bank)
    var buffer = List[UInt8](length=Int(bytes), fill=0)
    var at = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buffer.unsafe_ptr()))
    assert_equal(physics_snapshot_save(w, bank, at, bytes - 1), 0)
    assert_equal(physics_snapshot_save(w, bank, at, bytes), bytes)
    var first = play(w, bank)
    for _ in range(2):
        assert_true(physics_snapshot_load(w, bank, at, bytes))
        assert_equal(play(w, bank), first)
    # Another world of the same capacity takes it, whatever it held. One of another size does not.
    var w2, bank2 = rig(128, 16)
    _ = physics_spawn_body(w2, BodyDesc.dynamic_box(Vec3f(0, 0, 0), Vec3f(1, 1, 1)))
    physics_step(w2, bank2, DT)
    assert_true(physics_snapshot_load(w2, bank2, at, bytes))
    assert_equal(play(w2, bank2), first)
    var w3, bank3 = rig(256, 16)
    assert_false(physics_snapshot_load(w3, bank3, at, bytes))
    _ = len(buffer)


def test_a_tall_column_goes_on_from_a_snapshot() raises:
    """Its contacts hold offsets from earlier steps, which the poses do not tell."""
    var w, bank = rig(64, 16)
    w.sleep_delay_sec = 1e9
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0, 0.6))
    for i in range(40):
        var box = BodyDesc.dynamic_box(Vec3f(0, 0.25 + 0.5 * Float32(i), 0), Vec3f(0.25, 0.25, 0.25), 1, 0, 0.6)
        box.vel = Vec3f(0.2 if i == 39 else Float32(0), 0, 0)
        _ = physics_spawn_body(w, box)
    for _ in range(600):
        physics_step(w, bank, DT)
    var bytes = physics_snapshot_bytes(w, bank)
    var buffer = List[UInt8](length=Int(bytes), fill=0)
    var at = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buffer.unsafe_ptr()))
    assert_equal(physics_snapshot_save(w, bank, at, bytes), bytes)
    for _ in range(60):
        physics_step(w, bank, DT)
    var w2, bank2 = rig(64, 16)
    assert_true(physics_snapshot_load(w2, bank2, at, bytes))
    for _ in range(60):
        physics_step(w2, bank2, DT)
    assert_equal(digest(w2, 0), digest(w, 0))
    _ = len(buffer)


def test_a_world_that_grows_repeats_the_same_bits() raises:
    """It moves while the pile falls, the column was just woken and a box sleeps in a groove, with settings of its own."""
    var corners = [Vec3f(21, 0.9, -3), Vec3f(21, 0.9, 3), Vec3f(23, 0.4, -3), Vec3f(23, 0.4, 3), Vec3f(25, 0.9, -3), Vec3f(25, 0.9, 3)]
    var triangles: List[UInt32] = [0, 1, 2, 1, 3, 2, 2, 3, 4, 3, 5, 4]
    var groove = PhysicsMesh.empty()
    assert_equal(physics_mesh_build(
        groove, alloc, free, Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(corners.unsafe_ptr())), 6,
        Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(triangles.unsafe_ptr())), 4,
    ), 0)
    var expected = UInt64(0)
    for grows in [False, True]:
        var w, bank = rig(128, 16)
        build(w, bank)
        w.gravity_x = 0.1; w.gravity_y = -9; w.gravity_z = 0.2; w.solver_substeps = 6
        w.sleep_lin_vel2 = 0.25; w.sleep_ang_vel2 = 1
        _ = physics_spawn_mesh(w, groove, Vec3f(0, 0, 0))
        _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(23, 0.65, 0), Vec3f(0.2, 0.2, 0.2)))
        for _ in range(30):
            physics_step(w, bank, DT)
        assert_true(w.stats.sleeping_count >= 5)
        _ = physics_despawn_body(w, body_handle_make(64, w.u32_col(w.off_gen)[unsafe_offset=64]))  # Top of the column
        if grows:
            assert_false(physics_world_grow(w, large_only, free, 512))  # No memory for the second block
            assert_equal(w.capacity, 128)
            assert_true(physics_world_grow(w, alloc, free, 512))
            assert_equal(w.capacity, 512)
            # So does the bank of the chain, which its motors bend against their limits
            assert_false(physics_joint_bank_grow(bank, large_only, free, 40))
            assert_equal(bank.joint_cap, 16)
            assert_true(physics_joint_bank_grow(bank, alloc, free, 40))
            assert_equal(bank.joint_cap, 40)
        var bits = play(w, bank)
        if grows:
            assert_equal(bits, expected)
        expected = bits
    physics_mesh_destroy(groove, free)
    _ = (len(corners), len(triangles))


def test_a_fixed_body_keeps_no_trace_of_a_joint() raises:
    """A turned ramp loses the box that hung from it. What lands there next moves the same after a load."""
    var w, bank = rig(64, 16)
    var ramp = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(4, 0.1, 1)))
    physics_set_orientation(w, ramp, Quat.from_axis_angle(Vec3f(0, 0, 1), 0.5))
    var hung = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0, -2, 0), Vec3f(0.2, 0.2, 0.2)))
    _ = physics_joint_add(bank, JOINT_DISTANCE, ramp, hung, Vec3f(0, 0, 0), Vec3f(0, 0, 0), 2)
    for _ in range(10):
        physics_step(w, bank, DT)
    _ = physics_despawn_body(w, hung)
    physics_step(w, bank, DT)
    var bytes = physics_snapshot_bytes(w, bank)
    var buffer = List[UInt8](length=Int(bytes), fill=0)
    var at = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buffer.unsafe_ptr()))
    assert_equal(physics_snapshot_save(w, bank, at, bytes), bytes)
    var first = UInt64(0)
    for round in range(2):
        for i in range(3):
            _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(Float32(i) - 1, 1.5, 0.1), Vec3f(0.2, 0.2, 0.2)))
        for _ in range(60):
            physics_step(w, bank, DT)
        if round == 0:
            first = digest(w, 0)
            assert_true(physics_snapshot_load(w, bank, at, bytes))
    assert_equal(digest(w, 0), first)
    _ = len(buffer)


def test_the_next_sync_sees_a_load() raises:
    """A box that slept through the snapshot is written again, though it does not wake."""
    var w, bank = rig(64, 16)
    w.sleep_delay_sec = 0.3
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    var box = [physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(1, 0.5, 0), Vec3f(0.5, 0.5, 0.5)))]
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_true(physics_is_sleeping(w, box[0]))
    var x = [Float32(0)]; var y = [Float32(0)]; var z = [Float32(0)]; var dirty = [UInt64(0)]
    assert_equal(physics_sync_to_spans(w, Span(box), Span(x), Span(y), Span(z), Span(dirty)), 1)
    var bytes = physics_snapshot_bytes(w, bank)
    var buffer = List[UInt8](length=Int(bytes), fill=0)
    var at = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buffer.unsafe_ptr()))
    assert_equal(physics_snapshot_save(w, bank, at, bytes), bytes)
    physics_set_position(w, box[0], Vec3f(5, 3, 0))
    physics_step(w, bank, DT)
    _ = physics_sync_to_spans(w, Span(box), Span(x), Span(y), Span(z), Span(dirty))
    assert_equal(x[0], Float32(5))
    assert_true(physics_snapshot_load(w, bank, at, bytes))
    _ = physics_sync_to_spans(w, Span(box), Span(x), Span(y), Span(z), Span(dirty))
    assert_equal(x[0], Float32(1))
    assert_true(physics_is_sleeping(w, box[0]))
    _ = len(buffer)


def check_index(w: PhysicsWorld, ids: List[UInt64]) raises:
    """Compares `physics_body_of` with a look at every body."""
    for id in ids:
        var found = INVALID_BODY
        for b in range(w.high_water):
            if (w.u32_col(w.off_flags)[unsafe_offset=b] & BODY_FLAG_ALIVE) != 0 and w.u64_col(w.off_entity)[unsafe_offset=b] == id:
                found = body_handle_make(UInt32(b), w.u32_col(w.off_gen)[unsafe_offset=b])
        assert_equal(physics_body_of(w, id), found)


def test_a_body_is_found_by_its_entity() raises:
    """While bodies come and go, and in a world that was loaded, has grown or was emptied."""
    var w, bank = rig(64, 16)
    var ids = List[UInt64]()
    for i in range(1, 41):
        ids.append(UInt64(i) | (UInt64(i % 3) << 32))  # As the ECS numbers them
        ids.append(UInt64(i) * 4096)                   # As addresses do
    var seed = UInt64(7)
    for turn in range(3000):
        seed = seed * 6364136223846793005 + 1442695040888963407
        var id = ids[Int(seed >> 33) % len(ids)]
        var body = physics_body_of(w, id)
        if body != INVALID_BODY:
            if turn % 3 == 0:  # A client of the SDK can write to this column
                w.u64_col(w.off_entity)[unsafe_offset=body_handle_index(body)] = ids[turn % len(ids)]
            assert_true(physics_despawn_body(w, body))
        elif w.body_count < w.capacity:
            body = physics_spawn_body(w, BodyDesc.static_sphere(Vec3f(Float32(turn), 0, 0), 0.4, user_entity_id=id))
            assert_equal(physics_body_of(w, id), body)
        if turn % 100 == 0:
            check_index(w, ids)
    assert_equal(physics_body_of(w, 0), INVALID_BODY)
    _ = physics_spawn_body(w, BodyDesc.static_sphere(Vec3f(0, 5, 0), 0.4))  # Of no entity
    assert_equal(physics_body_of(w, 0), INVALID_BODY)

    var bytes = physics_snapshot_bytes(w, bank)
    var buffer = List[UInt8](length=Int(bytes), fill=0)
    var at = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buffer.unsafe_ptr()))
    assert_equal(physics_snapshot_save(w, bank, at, bytes), bytes)
    var w2, bank2 = rig(64, 16)
    for i in range(30):
        _ = physics_spawn_body(w2, BodyDesc.static_sphere(Vec3f(Float32(i), 0, 0), 0.4, user_entity_id=ids[79 - i]))
    assert_true(physics_snapshot_load(w2, bank2, at, bytes))
    check_index(w2, ids)
    assert_true(physics_world_grow(w2, alloc, free, 200))
    check_index(w2, ids)
    physics_world_reset(w2)
    check_index(w2, ids)
    _ = len(buffer)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
