"""A step split over threads gives the bits of a step on one."""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import CompilationTarget
from std.testing import assert_equal, assert_true, TestSuite

from math import Quat, Vec3f
from physics import *
from physics.broadphase import sort_pairs, sweep_pairs
from physics.jobs import CrewPtr, JobFn, StepCrew
from physics.joint_strips import part_starts
from physics.joint_tiles import count_loop_jobs

comptime DT: Float32 = 1.0 / 60.0
comptime PROCESS_TIME: Int32 = 12 if CompilationTarget.is_macos() else 2
comptime THREAD_TIME: Int32 = 16 if CompilationTarget.is_macos() else 3


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((n + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def used_memory(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Memory that held something else before."""
    var p = alloc(n, a)
    var words = p.value().unsafe_bitcast[UInt32]()
    var x = UInt32(1)
    for i in range(Int(n) // 4):
        x ^= x << 13
        x ^= x >> 17
        x ^= x << 5
        words[unsafe_offset=i] = x
    return p


@fieldwise_init
struct Share(TrivialRegisterPassable):
    var function: UInt64
    var context: UInt64
    var begin: UInt32
    var end: UInt32
    var worker: UInt32


def run_share(arg: UInt64) abi("C") -> UInt64:
    var share = Pointer[Share, MutUntrackedOrigin](unsafe_from_address=Int(arg))[]
    var function = Pointer(to=share.function).unsafe_bitcast[JobFn]()[]
    function(share.context, share.begin, share.end, share.worker)
    return 0


def in_turn(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host without threads."""
    var job = Pointer(to=function).unsafe_bitcast[JobFn]()[]
    for i in range(items):
        job(context, i, i + 1, i)


def on_threads[N: Int](function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host of `N` threads that each take a share of the items, the caller the first one. Like the job pool, it uses no
    more threads than items."""
    var count = min(UInt32(N), items)
    var shares = Array[Share, N](fill=Share(function, context, 0, 0, 0))
    var ids = Array[UInt64, N](fill=0)
    var run: def(UInt64) thin abi("C") -> UInt64 = run_share
    var job = Pointer(to=function).unsafe_bitcast[JobFn]()[]
    for i in range(1, Int(count)):
        shares[i] = Share(function, context, items * UInt32(i) // count, items * UInt32(i + 1) // count, UInt32(i))
        _ = external_call["pthread_create", Int32](
            UInt64(Int(Pointer(to=ids[i]))), UInt64(0), Pointer(to=run).unsafe_bitcast[UInt64]()[],
            UInt64(Int(Pointer(to=shares[i]))),
        )
    job(context, 0, items // count, 0)
    for i in range(1, Int(count)):
        _ = external_call["pthread_join", Int32](ids[i], UInt64(0))
    _ = shares[0].end


comptime CALLED: UInt32 = 1 << 20


def counted(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host without threads that counts its calls in the statistics of the world."""
    CrewPtr(unsafe_from_address=Int(context))[].world()[].stats.ccd_hits += CALLED
    in_turn(function, context, items, grain)


def calls_for_threads(mut w: PhysicsWorld, mut bank: PhysicsJointBank) -> Int:
    """Makes a step and returns how many times it asked for threads."""
    var host: DispatchJobsFn = counted
    physics_step(w, bank, DT, host)
    return Int(w.stats.ccd_hits // CALLED)


def count_wrong_shares(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host without threads that counts the calls for another number of shares than the crew has jobs."""
    var crew = CrewPtr(unsafe_from_address=Int(context))
    if Int(items) != crew[].jobs or grain != 0:
        crew[].world()[].stats.ccd_hits += CALLED
    in_turn(function, context, items, grain)


def free(ptr: OpaquePointer[MutUntrackedOrigin], n: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


def uneven_field(mut mesh: PhysicsMesh) raises:
    """72 triangles, steep enough for a body to have several contacts with them."""
    var vertices = List[Vec3f]()
    var corners = List[UInt32]()
    for x in range(7):
        for z in range(7):
            vertices.append(Vec3f(Float32(x) * 0.5, Float32((x * 5 + z * 3) % 4) * 0.1, Float32(z) * 0.5))
            if x < 6 and z < 6:
                var a = UInt32(x * 7 + z)
                for k in [a, a + 1, a + 7, a + 7, a + 1, a + 8]:
                    corners.append(k)
    assert_equal(physics_mesh_build(
        mesh, alloc, free, Pointer[Vec3f, ImmAnyOrigin](unsafe_from_address=Int(vertices.unsafe_ptr())), len(vertices),
        Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(corners.unsafe_ptr())), len(corners) // 3,
    ), 0)
    _ = (len(vertices), len(corners))


def scene(mut w: PhysicsWorld, mut bank: PhysicsJointBank, mesh: PhysicsMesh, memory: PhysicsAllocFn) raises:
    """A pit that fills with bouncing bodies, a plate under many of them, six chains that hang free and one that
    falls on a mesh, a net, a bullet, a trigger and a pile that falls asleep."""
    _ = physics_world_init(w, memory, 500)
    _ = physics_joint_bank_init(bank, memory, 120, 4096)
    w.sleep_delay_sec = 0.3
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0.5, 0.6))
    for side in [Vec3f(2, 0, 0), Vec3f(-2, 0, 0), Vec3f(0, 0, 2), Vec3f(0, 0, -2)]:
        var half = Vec3f(0.1, 3, 2.2) if side.x != 0 else Vec3f(2.2, 3, 0.1)
        _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(side.x, 3, side.z), half))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0, 0.3, 0), Vec3f(1.5, 0.1, 1.5), 20))
    for i in range(240):
        var p = Vec3f(Float32(i % 6) * 0.6 - 1.5, 0.8 + 0.6 * Float32(i // 36), Float32((i // 6) % 6) * 0.6 - 1.5)
        var e = Float32(i % 3) * 0.4
        if i % 3 == 0:
            _ = physics_spawn_body(w, BodyDesc.dynamic_box(p, Vec3f(0.2, 0.25, 0.15), 1, e))
        elif i % 3 == 1:
            _ = physics_spawn_body(w, BodyDesc.dynamic_sphere(p, 0.25, 1, e))
        else:
            _ = physics_spawn_body(w, BodyDesc.dynamic_capsule(p, 0.15, 0.1, 1, e))
    _ = physics_set_trigger(w, physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 1, 0), Vec3f(1, 0.5, 1))), True)
    for c in range(6):
        var at = Vec3f(6, 5, Float32(c))
        var link = physics_spawn_body(w, BodyDesc.static_box(at, Vec3f(0.1, 0.1, 0.1)))
        for i in range(8):
            var next = physics_spawn_body(w, BodyDesc.dynamic_box(at + Vec3f(0.3 + 0.4 * Float32(i), 0, 0), Vec3f(0.18, 0.05, 0.05), 1))
            _ = physics_joint_add(bank, JOINT_DISTANCE, link, next, Vec3f(0.2 if i > 0 else Float32(0.1), 0, 0), Vec3f(-0.2, 0, 0))
            link = next
    var bullet = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(-30, 1, 0), 0.05, 0.1))
    physics_set_velocity(w, bullet, Vec3f(200, 0, 0))
    for i in range(5):
        _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(20, 0.25 + 0.5 * Float32(i), 0), Vec3f(0.25, 0.25, 0.25), 1))
    # They land after 0.6 s, too late to fall asleep
    _ = physics_spawn_mesh(w, mesh, Vec3f(40, 0, 0))
    for i in range(50):
        var p = Vec3f(40.5 + 0.5 * Float32(i % 5), 2.4 + 0.5 * Float32(i // 25), 0.5 + 0.5 * Float32(i // 5 % 5))
        _ = physics_spawn_body(w, BodyDesc.dynamic_box(p, Vec3f(0.2, 0.1, 0.15), 1) if i % 2 == 0 else BodyDesc.dynamic_capsule(p, 0.1, 0.1, 1))
    drop_chain(w, bank, Vec3f(40.6, 3.6, 1.2))
    hang_strings(w, bank, 60, 6, True)


def drop_chain(mut w: PhysicsWorld, mut bank: PhysicsJointBank, at: Vec3f, links: Int = 6):
    """Capsules on end, tied to each other."""
    var link = UInt64(0)
    for i in range(links):
        var next = physics_spawn_body(w, BodyDesc.dynamic_capsule(at + Vec3f(0.01 * Float32(i % 2), 0.5 * Float32(i), 0), 0.1, 0.13, 1))
        if i > 0:
            _ = physics_joint_add(bank, JOINT_DISTANCE, link, next, Vec3f(0, 0.25, 0), Vec3f(0, -0.25, 0))
        link = next


def digest(w: PhysicsWorld, bank: PhysicsJointBank) -> UInt64:
    """Over the bits of every pose and velocity, contact and event."""
    var h = UInt64(0xCBF29CE484222325)
    for off in [
        w.off_px, w.off_py, w.off_pz, w.off_qx, w.off_qy, w.off_qz, w.off_qw,
        w.off_vx, w.off_vy, w.off_vz, w.off_wx, w.off_wy, w.off_wz, w.off_flags,
    ]:
        for i in range(w.high_water):
            h = (h ^ UInt64(w.u32_col(off)[unsafe_offset=i])) * UInt64(0x100000001B3)
    var contacts = w.contacts_ptr().unsafe_bitcast[UInt32]()
    for i in range(Int(w.stats.contact_count) * 12):
        h = (h ^ UInt64(contacts[unsafe_offset=i])) * UInt64(0x100000001B3)
    var events = bank.events().unsafe_bitcast[UInt32]()
    for i in range(bank.event_count * 16):
        h = (h ^ UInt64(events[unsafe_offset=i])) * UInt64(0x100000001B3)
    return h


def test_any_number_of_threads_gives_the_same_bits() raises:
    var serial: DispatchJobsFn = in_turn
    var two: DispatchJobsFn = on_threads[2]
    var eight: DispatchJobsFn = on_threads[8]
    var sixteen: DispatchJobsFn = on_threads[16]
    var twenty: DispatchJobsFn = on_threads[20]
    var mesh = PhysicsMesh.empty()
    uneven_field(mesh)
    var expected = List[UInt64]()
    for host in [
        Optional[DispatchJobsFn](None), Optional(serial), Optional(two), Optional(eight), Optional(sixteen),
        Optional(twenty),
    ]:
        var w = PhysicsWorld.empty()
        var bank = PhysicsJointBank.empty()
        scene(w, bank, mesh, alloc)
        var stopped = UInt32(0)
        for i in range(60):
            physics_step(w, bank, DT, host)
            stopped += w.stats.ccd_hits
            if i % 20 == 19:
                if not host:
                    expected.append(digest(w, bank))
                else:
                    assert_equal(digest(w, bank), expected[i // 20])
        assert_true(w.stats.contact_count > 300 and w.stats.sleeping_count == 5 and stopped > 0)
    physics_mesh_destroy(mesh, free)


def hang_strings(mut w: PhysicsWorld, mut bank: PhysicsJointBank, x: Float32, side: Int, tied: Bool):
    """Strings of balls that swing down. Tied to each other they are a net, whose joints all close loops."""
    var ids = List[UInt64]()
    for i in range(side * (side // 2 + 1)):
        var p = Vec3f(x + Float32(i % side), 0, Float32(i // side)) + Vec3f(0, 9, 0)
        ids.append(physics_spawn_body(w, BodyDesc.static_sphere(p, 0.25) if i < side else BodyDesc.dynamic_sphere(p, 0.25)))
        if i >= side:
            _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - side], ids[i], Vec3f(0, 0, 0.5), Vec3f(0, 0, -0.5))
            if tied and i % side > 0:
                _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 1], ids[i], Vec3f(0.5, 0, 0), Vec3f(-0.5, 0, 0))


def test_joints_ask_for_threads_only_in_trees() raises:
    var eight: DispatchJobsFn = on_threads[8]
    for scene in range(3):  # Strings, a net, and both
        var expected = UInt64(0)
        for host in [Optional[DispatchJobsFn](None), Optional(eight)]:
            var w = PhysicsWorld.empty()
            var bank = PhysicsJointBank.empty()
            _ = physics_world_init(w, alloc, 300)
            _ = physics_joint_bank_init(bank, alloc, 400, 16)
            if scene != 1:
                hang_strings(w, bank, 0, 16, False)
            if scene != 0:
                hang_strings(w, bank, 40, 16, True)
            for _ in range(60):
                physics_step(w, bank, DT, host)
            if host:
                assert_equal(digest(w, bank), expected)
            expected = digest(w, bank)
            assert_equal(calls_for_threads(w, bank) > 0, scene != 1)
            if scene == 0:
                # Joints that went with their bodies count no longer.
                for i in range(16, 144):
                    _ = physics_despawn_body(w, body_handle_make(UInt32(i), w.u32_col(w.off_gen)[unsafe_offset=i]))
                _ = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0, 9, 0), 0.25))
                physics_step(w, bank, DT)
                assert_equal(calls_for_threads(w, bank), 0)


def test_a_step_asks_for_one_share_per_job() raises:
    """128 joints in strings have work for eight threads. More shares would wake threads that find nothing to do."""
    var host: DispatchJobsFn = count_wrong_shares
    var w = PhysicsWorld.empty()
    var bank = PhysicsJointBank.empty()
    _ = physics_world_init(w, alloc, 300)
    _ = physics_joint_bank_init(bank, alloc, 400, 16)
    hang_strings(w, bank, 0, 16, False)
    for _ in range(2):
        physics_step(w, bank, DT)
    assert_true(calls_for_threads(w, bank) > 0)
    physics_step(w, bank, DT, host)
    assert_equal(w.stats.ccd_hits // CALLED, 0)
    physics_joint_bank_destroy(bank, free)
    physics_world_destroy(w, free)


def hang_net(mut w: PhysicsWorld, mut bank: PhysicsJointBank, side: Int, by_corner: Bool):
    """The net of bench/physics/scenes.c, level and at rest. It hangs from its first row, or from one ball."""
    _ = physics_world_init(w, alloc, side * side)
    _ = physics_joint_bank_init(bank, alloc, 2 * side * side, 16)
    var ids = List[UInt64]()
    for i in range(side * side):
        var column = i % side
        var row = i // side
        var p = Vec3f(Float32(column), 0, Float32(row))
        var ball = BodyDesc.dynamic_sphere(p, 0.25, 1)
        ball.linear_damping = 0
        ball.angular_damping = 0
        ids.append(physics_spawn_body(w, BodyDesc.static_sphere(p, 0.25) if i == 0 or (row == 0 and not by_corner) else ball))
        if row > 0:
            _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - side], ids[i], Vec3f(0, 0, 0.5), Vec3f(0, 0, -0.5))
        if column > 0 and (row > 0 or by_corner):
            _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 1], ids[i], Vec3f(0.5, 0, 0), Vec3f(-0.5, 0, 0))


def test_a_large_net_takes_threads_and_keeps_its_bits() raises:
    """870 balls and 1711 joints, whose load goes down 30 paths, and 400 balls that all hang from one."""
    var two: DispatchJobsFn = on_threads[2]
    var eight: DispatchJobsFn = on_threads[8]
    var sixteen: DispatchJobsFn = on_threads[16]
    for by_corner in [False, True]:
        var expected = UInt64(0)
        for host in [Optional[DispatchJobsFn](None), Optional(two), Optional(eight), Optional(sixteen)]:
            var w = PhysicsWorld.empty()
            var bank = PhysicsJointBank.empty()
            hang_net(w, bank, 20 if by_corner else 30, by_corner)
            w.sleep_delay_sec = 1e9
            for _ in range(60):
                physics_step(w, bank, DT, host)
            if host:
                assert_equal(digest(w, bank), expected)
            expected = digest(w, bank)
            assert_equal(bank.strips, 1 if by_corner else 4)
            assert_true(bank.loop_jobs > 0 and bank.seam_colors > 0)
            assert_true(calls_for_threads(w, bank) > 0)
            physics_joint_bank_destroy(bank, free)
            physics_world_destroy(w, free)


def check_lone_tiles(mut bank: PhysicsJointBank, parts: List[Int], seam_colors: Int, lone: Int) raises:
    """`parts` has the tiles of each strip, of each seam color and of the rest."""
    bank.strips = len(parts) - seam_colors - 1
    bank.seam_colors = seam_colors
    bank.tile_count = 0
    for i in range(len(parts)):
        part_starts(bank)[unsafe_offset=i] = UInt32(bank.tile_count)
        bank.tile_count += parts[i]
    part_starts(bank)[unsafe_offset=len(parts)] = UInt32(bank.tile_count)
    assert_equal(count_loop_jobs(bank), lone)


def test_a_strip_longer_than_the_others_counts_as_work_of_one_thread() raises:
    var bank = PhysicsJointBank.empty()
    _ = physics_joint_bank_init(bank, alloc, 16, 16)
    check_lone_tiles(bank, [24, 24, 24, 24, 0], 0, 0)
    check_lone_tiles(bank, [55, 55, 55, 43, 8, 0], 1, 4)
    check_lone_tiles(bank, [90, 2, 2, 2, 0], 0, 88)
    check_lone_tiles(bank, [2, 2, 90, 2, 8, 5], 1, 93)
    check_lone_tiles(bank, [40, 30, 0], 1, 40)
    check_lone_tiles(bank, [40, 30, 7], 1, 47)
    physics_joint_bank_destroy(bank, free)


def test_a_net_of_boxes_that_bounces_keeps_its_bits() raises:
    """741 joints between 380 boxes that fall on a plane. Unlike those of a ball, the joints of a box write its turn and
    its spin in every substep."""
    var eight: DispatchJobsFn = on_threads[8]
    var sixteen: DispatchJobsFn = on_threads[16]
    comptime SIDE = 20
    var half = Vec3f(0.25, 0.1, 0.15)
    var expected = UInt64(0)
    for host in [Optional[DispatchJobsFn](None), Optional(eight), Optional(sixteen)]:
        var w = PhysicsWorld.empty()
        var bank = PhysicsJointBank.empty()
        _ = physics_world_init(w, alloc, SIDE * SIDE + 1)
        _ = physics_joint_bank_init(bank, alloc, 2 * SIDE * SIDE, 16)
        w.sleep_delay_sec = 1e9
        var ids = List[UInt64]()
        for i in range(SIDE * SIDE):
            var p = Vec3f(Float32(i % SIDE), 0, Float32(i // SIDE))
            ids.append(physics_spawn_body(w, BodyDesc.static_box(p, half) if i < SIDE else BodyDesc.dynamic_box(p, half, 1, 0.5)))
            if i >= SIDE:
                _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - SIDE], ids[i], Vec3f(0, 0, 0.5), Vec3f(0, 0, -0.5))
                if i % SIDE > 0:
                    _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 1], ids[i], Vec3f(0.5, 0, 0), Vec3f(-0.5, 0, 0))
        _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, -1, 0), Vec3f(0, 1, 0), 0.5))
        assert_equal(bank.joint_count, 741)
        var contacts = UInt32(0)
        for _ in range(60):
            physics_step(w, bank, DT, host)
            contacts += w.stats.contact_count
        assert_true(contacts > 0 and bank.loop_jobs > 1)
        if host:
            assert_equal(digest(w, bank), expected)
        expected = digest(w, bank)
        physics_joint_bank_destroy(bank, free)
        physics_world_destroy(w, free)


def test_a_net_that_sleeps_asks_for_no_threads() raises:
    var w = PhysicsWorld.empty()
    var bank = PhysicsJointBank.empty()
    hang_net(w, bank, 30, False)
    w.gravity_y = 0
    w.sleep_delay_sec = 0.3
    physics_step(w, bank, DT)
    assert_true(calls_for_threads(w, bank) > 0)
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_equal(w.stats.sleeping_count, UInt32(870))
    assert_equal(bank.loop_jobs, 0)
    assert_equal(calls_for_threads(w, bank), 0)
    physics_joint_bank_destroy(bank, free)
    physics_world_destroy(w, free)


def processor_time(clock: Int32) -> Int:
    var t = SIMD[DType.int64, 2](0)
    _ = external_call["clock_gettime", Int32](clock, Pointer(to=t))
    return Int(t[0]) * 1_000_000_000 + Int(t[1])


def drop_heap(mut w: PhysicsWorld, mut bank: PhysicsJointBank):
    """25 chains that fall over each other."""
    _ = physics_world_init(w, alloc, 400)
    _ = physics_joint_bank_init(bank, alloc, 200, 16)
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    for i in range(25):
        drop_chain(w, bank, Vec3f(0.5 * Float32(i % 5), 0.3, 0.5 * Float32(i // 5)))


comptime KEPT: UInt32 = 1 << 24


def count_kept(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host without threads that leaves the jobs at the end of each phase in the statistics of the world."""
    var crew = CrewPtr(unsafe_from_address=Int(context))
    in_turn(function, context, items, grain)
    crew[].world()[].stats.ccd_hits = UInt32(crew[].jobs) * KEPT


def test_chains_in_a_heap_keep_their_threads() raises:
    var host: DispatchJobsFn = count_kept
    var w = PhysicsWorld.empty()
    var bank = PhysicsJointBank.empty()
    drop_heap(w, bank)
    for _ in range(60):
        physics_step(w, bank, DT)
    assert_true(w.stats.contact_count > 100)
    physics_step(w, bank, DT, host)
    assert_true(w.stats.ccd_hits // KEPT >= 4, String("jobs: ", w.stats.ccd_hits // KEPT))
    physics_joint_bank_destroy(bank, free)
    physics_world_destroy(w, free)


def test_a_heap_of_chains_keeps_its_bits() raises:
    """Loose boxes that several chains push, cones and motors that let go under a contact, and a chain from a moving body."""
    var serial: DispatchJobsFn = in_turn
    var two: DispatchJobsFn = on_threads[2]
    var eight: DispatchJobsFn = on_threads[8]
    var sixteen: DispatchJobsFn = on_threads[16]
    var expected = List[UInt64]()
    for host in [
        Optional[DispatchJobsFn](None), Optional(serial), Optional(two), Optional(eight), Optional(sixteen),
    ]:
        var w = PhysicsWorld.empty()
        var bank = PhysicsJointBank.empty()
        drop_heap(w, bank)
        w.sleep_delay_sec = 1e9
        for k in range(0, 125, 3):
            _ = physics_joint_set_axis(bank, Int32(k), Vec3f(0, 1, 0))
            _ = physics_joint_set_cone(bank, Int32(k), 0.3)
        for i in range(40):
            var p = Vec3f(0.25 + 0.5 * Float32(i % 5), 0.3 + 0.5 * Float32(i // 20), 0.25 + 0.5 * Float32(i // 5 % 4))
            _ = physics_spawn_body(w, BodyDesc.dynamic_box(p, Vec3f(0.1, 0.1, 0.1), 0.5, 0.4))
        for i in range(8):
            var p = Vec3f(0.3 * Float32(i), 4, 1)
            var hub = physics_spawn_body(w, BodyDesc.dynamic_box(p, Vec3f(0.1, 0.1, 0.1), 1))
            var bar = physics_spawn_body(w, BodyDesc.dynamic_box(p + Vec3f(0, 0.3, 0), Vec3f(0.05, 0.2, 0.05), 1))
            var k = physics_joint_add(bank, JOINT_HINGE, hub, bar, Vec3f(0, 0.1, 0), Vec3f(0, -0.2, 0))
            _ = physics_joint_set_motor(bank, k, 6, 2)
        for i in range(120):
            physics_step(w, bank, DT, host)
            if i % 20 == 19:
                if not host:
                    expected.append(digest(w, bank))
                else:
                    assert_equal(digest(w, bank), expected[i // 20])
        assert_true(w.stats.contact_count > 200)
        physics_joint_bank_destroy(bank, free)
        physics_world_destroy(w, free)


def test_threads_leave_while_one_solves_joints() raises:
    """A long chain in contact gives one thread most of a step. A second one that waited for its next loop would take as
    much processor time as the first, and the same goes for the fifteen of a full crew."""
    var two: DispatchJobsFn = on_threads[2]
    var w = PhysicsWorld.empty()
    var bank = PhysicsJointBank.empty()
    _ = physics_world_init(w, alloc, 200)
    _ = physics_joint_bank_init(bank, alloc, 200, 16)
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    drop_chain(w, bank, Vec3f(0, 0.2, 0), 150)
    for _ in range(30):
        physics_step(w, bank, DT)
    assert_true(calls_for_threads(w, bank) > 0)
    var least = 1.0
    for _ in range(10):
        var own = processor_time(THREAD_TIME)
        var all = processor_time(PROCESS_TIME)
        physics_step(w, bank, DT, two)
        all = processor_time(PROCESS_TIME) - all
        own = processor_time(THREAD_TIME) - own
        least = min(least, Float64(all - own) / Float64(own))
    assert_true(least < 0.5, String("share of the second thread: ", least))


def crowd(mut w: PhysicsWorld, side: Int, gap: Float32, room: Int = 1300):
    """1280 boxes and balls, one in seven of them fixed, in layers of `side` by `side` that overlap. The floor is there
    three times, as two planes and a slab, whose pairs come before and after those of the sweep."""
    _ = physics_world_init(w, alloc, room)
    for _ in range(2):
        _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(17, -0.1, 17), Vec3f(40, 0.1, 40)))
    var half = Vec3f(0.3, 0.25, 0.2)
    for i in range(1280):
        var p = Vec3f(Float32(i % side) * gap, 0.25 + 0.45 * Float32(i // (side * side)), Float32(i // side % side) * gap)
        var body = BodyDesc.dynamic_box(p, half) if i % 3 == 0 else BodyDesc.dynamic_sphere(p, 0.25)
        body.vel = Vec3f(Float32(i * 7 % 11 - 5) * 0.2, 0, Float32(i * 5 % 13 - 6) * 0.2)
        _ = physics_spawn_body(w, BodyDesc.static_box(p, half) if i % 7 == 6 else body)


def pairs_digest(w: PhysicsWorld) -> UInt64:
    var h = UInt64(w.stats.dropped_pairs)
    for i in range(Int(w.stats.broadphase_pairs)):
        h = (h ^ w.u64_col(w.arrays.pairs)[unsafe_offset=i]) * UInt64(0x100000001B3)
    return h


def find_on(host: Optional[DispatchJobsFn], mut w: PhysicsWorld) -> Bool:
    """Finds the pairs on the threads of a host. Returns whether they shared the sweep."""
    for i in range(w.arrays.pair_cap):
        w.u64_col(w.arrays.pairs)[unsafe_offset=i] = 0
    var bank = PhysicsJointBank.empty()
    var crew = StepCrew(w, bank, host)
    var at: CrewPtr = Pointer(to=crew)
    var dropped = UInt32(0)
    var count = sweep_pairs(w, dropped, at)
    sort_pairs(w, count)
    w.stats.broadphase_pairs = UInt32(count)
    w.stats.dropped_pairs = dropped
    var shared = at[].split
    _ = crew^
    return shared


def test_a_split_sweep_finds_and_drops_the_pairs_of_a_single_one() raises:
    """The array of pairs has room to spare, then for all of them and no more, where a chunk of the dense crowd still
    overflows, then too little for those with the slab, for those of the sweep, and for any chunk."""
    var serial: DispatchJobsFn = in_turn
    var two: DispatchJobsFn = on_threads[2]
    var sixteen: DispatchJobsFn = on_threads[16]
    for side, gap in [(16, Float32(0.5)), (18, Float32(2.0))]:
        var w = PhysicsWorld.empty()
        crowd(w, side, gap)
        _ = find_on(None, w)
        var total = Int(w.stats.broadphase_pairs)
        for cap in [w.arrays.pair_cap, total, total - 64, total * 5 // 6, 64]:
            w.arrays.pair_cap = cap
            assert_equal(find_on(None, w), False)
            assert_equal(Int(w.stats.dropped_pairs), total - min(total, cap))
            var expected = pairs_digest(w)
            for host in [Optional(serial), Optional(two), Optional(sixteen)]:
                assert_equal(find_on(host, w), cap > 64)
                assert_equal(pairs_digest(w), expected)
        physics_world_destroy(w, free)


def test_a_crowd_steps_to_the_same_bits_on_any_number_of_threads() raises:
    var two: DispatchJobsFn = on_threads[2]
    var sixteen: DispatchJobsFn = on_threads[16]
    for side, gap in [(16, Float32(0.5)), (18, Float32(2.0))]:
        var expected = List[UInt64]()
        for host in [Optional[DispatchJobsFn](None), Optional(two), Optional(sixteen)]:
            var w = PhysicsWorld.empty()
            var bank = PhysicsJointBank.empty()
            crowd(w, side, gap)
            _ = physics_joint_bank_init(bank, alloc, 16, 16)
            for i in range(4):
                physics_step(w, bank, DT, host)
                if not host:
                    assert_true(w.stats.active_dynamic > 1024 and w.stats.contact_count > 500)
                    expected.append(digest(w, bank) ^ pairs_digest(w))
                else:
                    assert_equal(digest(w, bank) ^ pairs_digest(w), expected[i])
            assert_equal(calls_for_threads(w, bank), 1)
            physics_joint_bank_destroy(bank, free)
            physics_world_destroy(w, free)


def test_threads_leave_while_one_sorts_many_pairs() raises:
    """The bodies of a crowd lie so close that their pairs take one thread long to sort. The others come back for the
    contacts and change no bit."""
    var eight: DispatchJobsFn = on_threads[8]
    var expected = UInt64(0)
    for host in [Optional[DispatchJobsFn](None), Optional(eight)]:
        var w = PhysicsWorld.empty()
        var bank = PhysicsJointBank.empty()
        crowd(w, 16, 0.1, 6500)
        _ = physics_joint_bank_init(bank, alloc, 16, 16)
        for _ in range(2):
            physics_step(w, bank, DT, host)
        if host:
            assert_equal(digest(w, bank) ^ pairs_digest(w), expected)
            assert_true(calls_for_threads(w, bank) > 1)
        expected = digest(w, bank) ^ pairs_digest(w)
        physics_world_destroy(w, free)


def test_stacks_keep_their_bits_on_any_number_of_threads() raises:
    """A block of 1000 boxes, a pyramid of 465 and eight columns of 40 whose tops are pushed."""
    var eight: DispatchJobsFn = on_threads[8]
    var sixteen: DispatchJobsFn = on_threads[16]
    var half = Vec3f(0.25, 0.25, 0.25)
    var expected = UInt64(0)
    for host in [Optional[DispatchJobsFn](None), Optional(eight), Optional(sixteen)]:
        var w = PhysicsWorld.empty()
        var bank = PhysicsJointBank.empty()
        _ = physics_world_init(w, alloc, 1800)
        _ = physics_joint_bank_init(bank, alloc, 16, 16)
        w.sleep_delay_sec = 1e9
        _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0, 0.6))
        for i in range(1000):
            var p = Vec3f(Float32(i % 10), 0.5 + Float32(i // 100), Float32(i // 10 % 10)) * 0.5
            _ = physics_spawn_body(w, BodyDesc.dynamic_box(p, half, 1, 0, 0.6))
        for row in range(30):
            for i in range(30 - row):
                var p = Vec3f(Float32(i) + 0.5 * Float32(row) - 15, 0.5 + Float32(row), 20)
                _ = physics_spawn_body(w, BodyDesc.dynamic_box(p, Vec3f(0.5, 0.5, 0.5), 1, 0, 0.6))
        for i in range(320):
            var box = BodyDesc.dynamic_box(Vec3f(20 + 2 * Float32(i // 40), 0.25 + 0.5 * Float32(i % 40), 0), half, 1, 0, 0.6)
            box.vel = Vec3f(0.05 * Float32(i // 40) if i % 40 == 39 else Float32(0), 0, 0)
            _ = physics_spawn_body(w, box)
        for _ in range(30):
            physics_step(w, bank, DT, host)
        if host:
            assert_equal(digest(w, bank), expected)
        expected = digest(w, bank)
        assert_true(calls_for_threads(w, bank) > 0)
        physics_joint_bank_destroy(bank, free)
        physics_world_destroy(w, free)


def test_what_the_memory_held_before_changes_nothing() raises:
    var expected = UInt64(0)
    var mesh = PhysicsMesh.empty()
    uneven_field(mesh)
    for used in [False, True]:
        var w = PhysicsWorld.empty()
        var bank = PhysicsJointBank.empty()
        if used:
            scene(w, bank, mesh, used_memory)
        else:
            scene(w, bank, mesh, alloc)
        for _ in range(60):
            physics_step(w, bank, DT)
        _ = physics_collect_events(w, bank)
        if used:
            assert_equal(digest(w, bank), expected)
        else:
            expected = digest(w, bank)
    physics_mesh_destroy(mesh, free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
