"""Batches of worlds: the layout of their arrays, resets, actions and threads."""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import CompilationTarget, argv
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite

from math import Vec3f
from physics import *

comptime DT: Float32 = 1.0 / 60.0
comptime BOXES: Int = 5
comptime MAP_PRIVATE_ANON: Int32 = 0x1002 if CompilationTarget.is_macos() else 0x22


def alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Pages of its own, so that a test can ask whether they are still mapped."""
    return OpaquePointer[MutUntrackedOrigin](
        unsafe_from_address=external_call["mmap", Int](Int(0), Int(n), Int32(3), MAP_PRIVATE_ANON, Int32(-1), Int(0))
    )


def free(ptr: OpaquePointer[MutUntrackedOrigin], n: UInt64) abi("C") -> None:
    _ = external_call["munmap", Int32](Int(ptr), Int(n))


def mapped(address: Int) -> Bool:
    return external_call["msync", Int32](address & ~4095, Int(1), Int32(1)) == 0


@fieldwise_init
struct Item(TrivialRegisterPassable):
    var function: UInt64
    var context: UInt64
    var index: UInt32


def run_item(arg: UInt64) abi("C") -> UInt64:
    var item = Pointer[Item, MutUntrackedOrigin](unsafe_from_address=Int(arg))[]
    var function = Pointer(to=item.function).unsafe_bitcast[def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None]()[]
    function(item.context, item.index, item.index + 1, 0)
    return 0


def on_threads(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A thread per item."""
    var list = Array[Item, 16](fill=Item(function, context, 0))
    var ids = Array[UInt64, 16](fill=0)
    var run: def(UInt64) thin abi("C") -> UInt64 = run_item
    for i in range(Int(items)):
        list[i].index = UInt32(i)
        _ = external_call["pthread_create", Int32](
            UInt64(Int(Pointer(to=ids[i]))), UInt64(0), Pointer(to=run).unsafe_bitcast[UInt64]()[],
            UInt64(Int(Pointer(to=list[i]))),
        )
    for i in range(Int(items)):
        _ = external_call["pthread_join", Int32](ids[i], UInt64(0))
    _ = list[0].index


def pile(mut batch: VectorizedWorld, envs: Int, action: ActionKind = ActionKind.force, apart: Bool = False) raises:
    """On the ground of each environment a stack of boxes that differs from the next one, and a ball that
    falls on it, or all of them side by side. All are observed, the lowest box and the ball are controlled."""
    var host: DispatchJobsFn = on_threads
    assert_equal(physics_batch_init(batch, alloc, envs, 16, BOXES + 1, 2, action, Optional(host)), 0)
    for env in range(envs):
        ref world = batch.world_mut(env)
        _ = physics_spawn_body(world, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0.1, 0.6))
        for i in range(BOXES + 1):
            var at = Vec3f(0.02 * Float32((env + i) % 7), 0.26 + 0.52 * Float32(i), 0.03 * Float32(env % 5))
            if apart:
                at = Vec3f(2 * Float32(i), 0.26 + 0.01 * Float32(env), 0)
            var body = physics_spawn_body(
                world, BodyDesc.dynamic_box(at, Vec3f(0.25, 0.25, 0.25), 1) if i < BOXES
                else BodyDesc.dynamic_sphere(at + Vec3f(0.1, 0.5, 0), 0.2, 2)
            )
            assert_true(batch.observe(env, i, body))
            if i % BOXES == 0:
                assert_true(batch.control(env, i // BOXES, body))
        assert_true(batch.save_start(env))


def push(mut batch: VectorizedWorld, step: Int):
    var act = batch.act_data_ptr()
    for i in range(batch.num_envs() * batch.act_dim()):
        act[unsafe_offset=i] = Float32((i * 7 + step * 5) % 11 - 5) * 0.6


def digest(batch: VectorizedWorld, env: Int) -> UInt64:
    """Over the bits of the observations and contacts of an environment."""
    var h = UInt64(0xCBF29CE484222325)
    var obs = batch.obs_data_ptr().unsafe_bitcast[UInt32]()
    for i in range(env * batch.obs_dim(), (env + 1) * batch.obs_dim()):
        h = (h ^ UInt64(obs[unsafe_offset=i])) * UInt64(0x100000001B3)
    ref world = batch.world(env)
    var contacts = world.contacts_ptr().unsafe_bitcast[UInt32]()
    for i in range(Int(world.stats.contact_count) * 12):
        h = (h ^ UInt64(contacts[unsafe_offset=i])) * UInt64(0x100000001B3)
    return h


def digests(batch: VectorizedWorld) -> List[UInt64]:
    var all = List[UInt64]()
    for env in range(batch.num_envs()):
        all.append(digest(batch, env))
    return all^


def test_arrays_are_dense_aligned_and_stay_in_place() raises:
    for envs in [1, 64, 256]:
        var batch = VectorizedWorld.empty()
        pile(batch, envs)
        var obs = Int(batch.obs_data_ptr())
        var act = Int(batch.act_data_ptr())
        var mask = Int(batch.reset_mask_ptr())
        assert_equal((obs | act | mask) % 64, 0)
        assert_equal(batch.obs_shape(), (envs, 6 * 14))
        assert_equal(batch.obs_strides(), (6 * 14 * 4, 4))
        assert_equal(batch.act_shape(), (envs, 2 * 6))
        assert_equal(batch.act_strides(), (2 * 6 * 4, 4))
        assert_true(act - obs >= envs * batch.obs_dim() * 4 and mask - act >= envs * batch.act_dim() * 4)
        for i in range(5):
            push(batch, i)
            batch.step(DT, threads=8)
            batch.reset_mask_ptr()[] = 1
            assert_equal(batch.reset_masked(), 1)
        assert_true(Int(batch.obs_data_ptr()) == obs and Int(batch.act_data_ptr()) == act and Int(batch.reset_mask_ptr()) == mask)
        for env in range(envs):
            ref world = batch.world(env)
            var row = batch.obs_data_ptr().unsafe_offset(env * batch.obs_dim())
            assert_equal(row[], world.f32_col(world.off_px)[unsafe_offset=1])
            assert_equal(row[unsafe_offset=14 + 1], world.f32_col(world.off_py)[unsafe_offset=2])
        physics_batch_destroy(batch, free)


def test_a_reset_touches_only_the_masked_environments() raises:
    var free_run = VectorizedWorld.empty()
    var batch = VectorizedWorld.empty()
    pile(free_run, 64)
    pile(batch, 64)
    var start = digests(batch)
    var age = Array[Int, 64](fill=0)
    # digests[k] of an environment that ran for k steps under the actions of its age
    var history = List[List[UInt64]]()
    history.append(digests(free_run))
    for cycle in range(6):
        for _ in range(12):
            push(free_run, 0)
            push(batch, 0)
            free_run.step(DT, 2)
            batch.step(DT, 2, threads=3)
            history.append(digests(free_run))
            for env in range(64):
                age[env] += 1
                assert_equal(digest(batch, env), history[age[env]][env])
        for env in range(64):
            batch.reset_mask_ptr()[unsafe_offset=env] = 255 if env % (cycle + 2) == 1 else 0
        _ = batch.reset_masked()
        for env in range(64):
            if env % (cycle + 2) == 1:
                age[env] = 0
                assert_equal(digest(batch, env), start[env])
            assert_equal(digest(batch, env), history[age[env]][env])
            assert_equal(batch.reset_mask_ptr()[unsafe_offset=env], 0)
    physics_batch_destroy(free_run, free)
    physics_batch_destroy(batch, free)


def test_any_number_of_threads_gives_the_same_bits() raises:
    for envs, action in [(1, ActionKind.force), (64, ActionKind.velocity), (64, ActionKind.impulse), (256, ActionKind.force)]:
        var one = VectorizedWorld.empty()
        var eight = VectorizedWorld.empty()
        pile(one, envs, action)
        pile(eight, envs, action)
        var contacts = UInt32(0)
        for i in range(60):
            push(one, i)
            push(eight, i)
            one.step(DT, 2, threads=1)
            eight.step(DT, 2, threads=8)
            assert_equal(digests(one), digests(eight))
            contacts += one.world(envs - 1).stats.contact_count
        assert_true(contacts > 60)
        physics_batch_destroy(one, free)
        physics_batch_destroy(eight, free)


def test_actions_and_contacts_have_their_units() raises:
    """A body of 2 kg without gravity that gets 3 in x for two calls of three physics steps."""
    for action, speed in [(ActionKind.force, 3.0 / 2 * 0.1), (ActionKind.impulse, 3.0 / 2 * 2), (ActionKind.velocity, 3.0)]:
        var batch = VectorizedWorld.empty()
        assert_equal(physics_batch_init(batch, alloc, 2, 8, 2, 2, action), 0)
        batch.world_mut(1).gravity_y = 0
        var ball = BodyDesc.dynamic_sphere(Vec3f(0, 5, 0), 0.5, 2)
        ball.linear_damping = 0
        var body = physics_spawn_body(batch.world_mut(1), ball)
        assert_true(batch.observe(1, 0, body) and batch.control(1, 1, body))
        assert_false(batch.observe(1, 2, body) or batch.control(1, -1, body))
        batch.act_data_ptr()[unsafe_offset=batch.act_dim() + 6] = 3
        batch.act_data_ptr()[unsafe_offset=batch.act_dim() + 7] = Float32(0.0) / Float32(0.0)
        batch.step(0.05, 3)
        assert_equal(batch.obs_data_ptr()[unsafe_offset=batch.obs_dim() + 7], 0)
        batch.act_data_ptr()[unsafe_offset=batch.act_dim() + 7] = 0
        batch.step(0.05, 3)
        batch.step(0.05, 3)
        assert_almost_equal(batch.obs_data_ptr()[unsafe_offset=batch.obs_dim() + 7], Float32(speed), atol=1e-5)
        # The empty environment and the empty slot
        for i in range(batch.obs_dim()):
            assert_equal(batch.obs_data_ptr()[unsafe_offset=i], 0)
            assert_true(i < 14 or batch.obs_data_ptr()[unsafe_offset=batch.obs_dim() + i] == 0)
        physics_batch_destroy(batch, free)
    var resting = VectorizedWorld.empty()
    assert_equal(physics_batch_init(resting, alloc, 1, 8, 1, 0), 0)
    ref world = resting.world_mut(0)
    _ = physics_spawn_body(world, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
    _ = resting.observe(0, 0, physics_spawn_body(world, BodyDesc.dynamic_box(Vec3f(0, 0.5, 0), Vec3f(0.5, 0.5, 0.5), 2)))
    for _ in range(20):
        resting.step(DT)
    assert_almost_equal(resting.obs_data_ptr()[unsafe_offset=13], 2 * 9.81 * DT, atol=1e-4)
    physics_batch_destroy(resting, free)


def test_memory_goes_back_whole() raises:
    for envs in [1, 64, 256]:
        var batch = VectorizedWorld.empty()
        pile(batch, envs)
        var first = Int(Pointer(to=batch.world(0)))
        var last = batch.world(envs - 1).storage_ptr + 2 * Int(batch.world(0).storage_bytes) - 1
        batch.step(DT, threads=4)
        assert_true(mapped(first) and mapped(last))
        physics_batch_destroy(batch, free)
        assert_false(mapped(first) or mapped(last))
        assert_equal(batch.num_envs(), 0)
        physics_batch_destroy(batch, free)
    var none = VectorizedWorld.empty()
    assert_equal(physics_batch_init(none, alloc, 0, 16, 1, 1), -1)
    none.step(DT)
    assert_equal(none.reset_masked(), 0)


def never_alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    external_call["abort", NoneType]()
    return None


def null_alloc(n: UInt64, a: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    return None


def test_oversized_batch_returns_error_without_allocating() raises:
    var batch = VectorizedWorld.empty()
    var wb = Int(physics_world_required_bytes(16))
    assert_true(wb > 0)
    assert_equal(physics_batch_init(batch, never_alloc, 1 << 46, 16, 1, 1), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, 16, 1 << 58, 0), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, 16, 0, 1 << 59), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, 16, Int.max // 2 + 1, Int.max // 2 + 1), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, 1 << 27, 0, 0), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, Int.max, 0, 0), -1)
    assert_equal(physics_batch_init(batch, never_alloc, Int.max // wb, 16, 0, 0), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, 0, 0, 0), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, 16, -1, 0), -1)
    assert_equal(physics_batch_init(batch, never_alloc, 1, 16, 0, -1), -1)
    assert_equal(physics_batch_init(batch, null_alloc, 1 << 40, 16, 1, 1), -1)
    assert_equal(batch.num_envs(), 0)


def print_rows(apart: Bool) raises:
    """The bits of the observations of 120 steps, for `test_physics_batch_parity.py`."""
    var batch = VectorizedWorld.empty()
    pile(batch, 8, apart=apart)
    for i in range(120):
        push(batch, i)
        batch.step(DT, 2)
        var bits = batch.obs_data_ptr().unsafe_bitcast[UInt32]()
        var line = String()
        for k in range(8 * batch.obs_dim()):
            line += String(bits[unsafe_offset=k]) + " "
        print(line)
    physics_batch_destroy(batch, free)


def main() raises:
    if len(argv()) > 1 and argv()[1] in ["pile", "apart"]:
        return print_rows(argv()[1] == "apart")
    TestSuite.discover_tests[__functions_in_module()]().run()
