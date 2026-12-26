"""A step split over threads gives the bits of a step on one."""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from math import Quat, Vec3f
from physics import *

comptime DT: Float32 = 1.0 / 60.0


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
struct Item(TrivialRegisterPassable):
    var function: UInt64
    var context: UInt64
    var index: UInt32
    var end: UInt32


def run_item(arg: UInt64) abi("C") -> UInt64:
    var item = Pointer[Item, MutUntrackedOrigin](unsafe_from_address=Int(arg))[]
    var function = Pointer(to=item.function).unsafe_bitcast[def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None]()[]
    function(item.context, item.index, item.end, 0)
    return 0


def in_one_call(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host without threads."""
    var item = Item(function, context, 0, items)
    _ = run_item(UInt64(Int(Pointer(to=item))))
    _ = item.end


def on_threads[N: Int](function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host of `N` threads: one more for each of the first `N - 1` items, and the caller for the rest."""
    var list = Array[Item, 16](fill=Item(function, context, 0, 0))
    var ids = Array[UInt64, 16](fill=0)
    var run: def(UInt64) thin abi("C") -> UInt64 = run_item
    for i in range(Int(items)):
        list[i] = Item(function, context, UInt32(i), UInt32(i + 1))
        var arg = UInt64(Int(Pointer(to=list[i])))
        if i < N - 1:
            _ = external_call["pthread_create", Int32](
                UInt64(Int(Pointer(to=ids[i]))), UInt64(0), Pointer(to=run).unsafe_bitcast[UInt64]()[], arg
            )
        else:
            _ = run_item(arg)
    for i in range(min(N - 1, Int(items))):
        _ = external_call["pthread_join", Int32](ids[i], UInt64(0))
    _ = list[0].end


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
    """A pit that fills with bouncing bodies, a plate under many of them, six chains, a bullet, a trigger
    and a pile that falls asleep."""
    _ = physics_world_init(w, memory, 400)
    _ = physics_joint_bank_init(bank, memory, 48, 4096)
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
    var serial: DispatchJobsFn = in_one_call
    var two: DispatchJobsFn = on_threads[2]
    var five: DispatchJobsFn = on_threads[5]
    var sixteen: DispatchJobsFn = on_threads[16]
    var mesh = PhysicsMesh.empty()
    uneven_field(mesh)
    var expected = List[UInt64]()
    for host in [Optional[DispatchJobsFn](None), Optional(serial), Optional(two), Optional(five), Optional(sixteen)]:
        var w = PhysicsWorld.empty()
        var bank = PhysicsJointBank.empty()
        scene(w, bank, mesh, alloc)
        var stepper = PhysicsFixedStepper.empty()
        _ = physics_stepper_init(stepper, alloc, 400)
        var stopped = UInt32(0)
        for i in range(60):
            assert_equal(physics_step_fixed(w, stepper, bank, DT, host), 1)
            stopped += w.stats.ccd_hits
            if i % 20 == 19:
                if not host:
                    expected.append(digest(w, bank))
                else:
                    assert_equal(digest(w, bank), expected[i // 20])
        assert_true(w.stats.contact_count > 300 and w.stats.sleeping_count == 5 and stopped > 0)
    physics_mesh_destroy(mesh, free)


def nobody(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host that runs nothing: a step that asks it for threads leaves the world where it was."""
    pass


def hang_strings(mut w: PhysicsWorld, mut bank: PhysicsJointBank, x: Float32, tied: Bool):
    """16 strings of 8 balls that swing down. Tied to each other they are a net, whose joints all close loops."""
    var ids = List[UInt64]()
    for i in range(144):
        var p = Vec3f(x + Float32(i % 16), 0, Float32(i // 16))
        ids.append(physics_spawn_body(w, BodyDesc.static_sphere(p, 0.25) if i < 16 else BodyDesc.dynamic_sphere(p, 0.25)))
        if i >= 16:
            _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 16], ids[i], Vec3f(0, 0, 0.5), Vec3f(0, 0, -0.5))
            if tied and i % 16 > 0:
                _ = physics_joint_add(bank, JOINT_DISTANCE, ids[i - 1], ids[i], Vec3f(0.5, 0, 0), Vec3f(-0.5, 0, 0))


def asks_for_threads(mut w: PhysicsWorld, mut bank: PhysicsJointBank) -> Bool:
    var host: DispatchJobsFn = nobody
    var before = digest(w, bank)
    physics_step(w, bank, DT, host)
    return digest(w, bank) == before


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
                hang_strings(w, bank, 0, False)
            if scene != 0:
                hang_strings(w, bank, 40, True)
            for _ in range(60):
                physics_step(w, bank, DT, host)
            if host:
                assert_equal(digest(w, bank), expected)
            expected = digest(w, bank)
            assert_equal(asks_for_threads(w, bank), scene != 1)
            if scene == 0:
                # Joints that went with their bodies count no longer.
                for i in range(16, 144):
                    _ = physics_despawn_body(w, body_handle_make(UInt32(i), w.u32_col(w.off_gen)[unsafe_offset=i]))
                _ = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0, 9, 0), 0.25))
                physics_step(w, bank, DT)
                assert_false(asks_for_threads(w, bank))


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
