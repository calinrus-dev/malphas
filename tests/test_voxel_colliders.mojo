"""Chunks of voxels as colliders: rays, a character, bodies over a border, edits while a body rests, and their memory."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from audio import MalphasAudioWorld
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_propagate_waves, ecs_spawn_archetype
from math.vec import Vec3f
from physics import (
    INVALID_BODY, PhysicsWorld, RaycastHit, physics_get_position, physics_get_velocity, physics_is_sleeping, physics_raycast,
    physics_world_destroy,
)
from scene.scene_components import COLLIDER_BOX, Collider, rhi_register_scene_components
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    FIXED_DT, ThirdPersonController, ThirdPersonInput, sim_bind_motion_resource, sim_bind_physics_resource, sim_body_of,
    sim_build_physics, sim_set_velocity, sim_set_voxel_collider, sim_step_physics_with_audio, sim_world_destroy,
)
from sim_runtime.project_runtime import sim_load_snapshot

comptime STATIC = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
comptime DOWN = Vec3f(0.0, -1.0, 0.0)
comptime FLAT = Vec3f(1.0, 0.5, 1.0)  # Size of a voxel
# Holds the address of two counts: the live pages, and one more than the pages that `_alloc` still gives, or 0 for no limit.
comptime PAGES: StaticString = "MALPHAS_VOXEL_TEST_PAGES\0"


def _pages() -> Optional[Pointer[Int, MutUntrackedOrigin]]:
    var text = external_call["getenv", Int](PAGES.unsafe_ptr())
    if text == 0:
        return None
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=external_call["atoll", Int](text))


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var live = _pages()
    if live:
        ref left = live.value()[unsafe_offset=1]
        if left == 1: return None
        if left > 1: left -= 1
        live.value()[] += 1
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    var live = _pages()
    if live: live.value()[] -= 1
    external_call["free", NoneType](ptr)


struct Stage(Movable):
    """A world over the ground plane, and its bodies."""

    var world: World
    var physics: PhysicsWorld

    def __init__(out self) raises:
        self.world = World.empty()
        self.physics = PhysicsWorld.empty()
        assert_equal(scene_world_init(self.world, _alloc, 1, 256, _free), Int32(0))
        _ = rhi_register_scene_components(self.world, _alloc, _free)
        assert_true(sim_build_physics(self.physics, self.world, _alloc, _free))
        sim_bind_motion_resource(self.world)

    def spawn(mut self, at: Vec3f, size: Vec3f, mask: UInt64 = STATIC) -> Entity:
        return Entity.from_raw(ecs_spawn_archetype(
            self.world.raw_mut(), _alloc, _free, mask, 0, INVALID_ENTITY, at.x, at.y, at.z, 0, 0, 0, size.x, size.y, size.z,
        ))

    def step(mut self, ticks: Int):
        var audio = MalphasAudioWorld.empty()
        var scratch = Array[UInt8, 64](fill=0)
        for _ in range(ticks):
            _ = sim_step_physics_with_audio(
                self.world, self.physics, audio, UInt64(Int(scratch.unsafe_ptr())), 64, FIXED_DT
            )
            sim_bind_physics_resource(self.world, self.physics)
            _ = ecs_propagate_waves(self.world.raw_mut())
        keep(scratch)

    def ray(self, origin: Vec3f, way: Vec3f = DOWN) -> RaycastHit:
        return physics_raycast(self.physics, origin, way, 20.0)

    def close(mut self):
        physics_world_destroy(self.physics, _free)
        sim_world_destroy(self.world, _free)


def _set(mut world: World, chunk: Entity, solid: List[UInt8], nx: Int, ny: Int, nz: Int) -> Bool:
    return sim_set_voxel_collider(world, chunk, Span(solid), nx, ny, nz)


def _flip(mut solid: List[UInt8], voxel: Int):
    solid[voxel >> 3] ^= UInt8(1) << UInt8(voxel & 7)


def _block(voxels: Int) -> List[UInt8]:
    """That many solid voxels."""
    var solid = List[UInt8](length=(voxels + 7) // 8, fill=0)
    for voxel in range(voxels):
        _flip(solid, voxel)
    return solid^


def test_ray_and_character_on_a_step() raises:
    var stage = Stage()
    var chunk = stage.spawn(Vec3f(0.0, 1.0, 0.0), Vec3f(1.0, 0.25, 1.0))
    var solid = _block(8 * 2 * 8)
    for z in range(8):
        for x in range(4):
            _flip(solid, x + 8 * (1 + 2 * z))
    assert_true(_set(stage.world, chunk, solid, 8, 2, 8))
    stage.step(1)
    assert_almost_equal(stage.ray(Vec3f(2.0, 5.0, 4.0)).distance, 3.75, atol=1e-4)
    assert_almost_equal(stage.ray(Vec3f(6.0, 5.0, 4.0)).distance, 3.5, atol=1e-4)
    assert_almost_equal(stage.ray(Vec3f(8.5, 5.0, 4.0)).distance, 5.0, atol=1e-4)  # Beside the chunk, the ground
    # Each side of the chunk, and the riser of the step at x = 4.
    var ways: List[Vec3f] = [
        Vec3f(1.0, 0.0, 0.0), Vec3f(-1.0, 0.0, 0.0), Vec3f(0.0, 0.0, 1.0), Vec3f(0.0, 0.0, -1.0), Vec3f(0.0, 1.0, 0.0),
    ]
    var starts: List[Vec3f] = [
        Vec3f(2.0, 1.375, 3.3), Vec3f(10.0, 1.1, 3.3), Vec3f(3.3, 1.1, -2.0), Vec3f(3.3, 1.1, 10.0), Vec3f(3.3, 0.5, 3.3),
    ]
    for i in range(len(ways)):
        var hit = stage.ray(starts[i], ways[i])
        assert_almost_equal(hit.distance, Float32(2.0 if i < 4 else 0.5), atol=1e-4)
        assert_almost_equal(hit.normal.dot(ways[i]), -1.0, atol=1e-5)

    var hero = ThirdPersonController.spawn(Vec3f(2.0, 1.25 + 0.915, 4.0))
    for _ in range(75):
        hero.step(
            stage.physics, Vec3f(1.0, 0.0, 0.0), Vec3f(0.0, 0.0, 1.0), ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, False), FIXED_DT,
        )
    assert_true(hero.body.position.x > 5.0, String("stopped at x = ", hero.body.position.x))
    assert_almost_equal(hero.body.position.y, 1.5 + 0.915, atol=0.02)
    stage.close()


def test_box_slides_over_the_border_of_two_chunks() raises:
    """Without friction at 4 m/s, over x = 8: two chunks meet there, or one goes on."""
    var heights = List[Float32]()
    var speeds = List[Float32]()
    for chunks in [1, 2]:
        var stage = Stage()
        var side = 16 // chunks
        for i in range(chunks):
            var chunk = stage.spawn(Vec3f(Float32(8 * i), 1.0, 0.0), FLAT)
            assert_true(_set(stage.world, chunk, _block(side * 4), side, 1, 4))
        var box = stage.spawn(Vec3f(4.0, 1.9, 2.0), Vec3f(0.8, 0.8, 0.8), STATIC | COMP_VELOCITY)
        assert_true(stage.world.insert(box, Collider(COLLIDER_BOX, 1.0, 1.0, 1.0, 0.0, 0.0, 1.0)))
        assert_true(sim_set_velocity(stage.world, box, Vec3f(4.0, 0.0, 0.0)))
        for tick in range(90):
            stage.step(1)
            var body = sim_body_of(stage.physics, box)
            var height = physics_get_position(stage.physics, body).y
            var speed = physics_get_velocity(stage.physics, body).x
            if chunks == 1:
                heights.append(height)
                speeds.append(speed)
                continue
            assert_almost_equal(height, heights[tick], atol=0.005, msg=String("height at tick ", tick))
            assert_almost_equal(speed, speeds[tick], atol=0.05, msg=String("speed at tick ", tick))
        assert_true(physics_get_position(stage.physics, sim_body_of(stage.physics, box)).x > 9.5)
        stage.close()


def test_fragment_falls_when_its_voxel_goes() raises:
    var stage = Stage()
    var chunk = stage.spawn(Vec3f(0.0, 1.0, 0.0), FLAT)
    var solid = _block(5 * 3 * 5)
    assert_true(_set(stage.world, chunk, solid, 5, 3, 5))
    var fragment = stage.spawn(Vec3f(2.5, 2.7, 2.5), Vec3f(0.4, 0.4, 0.4), STATIC | COMP_VELOCITY)
    stage.step(150)
    var body = sim_body_of(stage.physics, fragment)
    assert_true(physics_is_sleeping(stage.physics, body))
    assert_almost_equal(physics_get_position(stage.physics, body).y, 2.7, atol=0.01)

    _flip(solid, 2 + 5 * (2 + 3 * 2))
    assert_true(_set(stage.world, chunk, solid, 5, 3, 5))
    stage.step(1)
    assert_false(physics_is_sleeping(stage.physics, body))
    stage.step(150)
    assert_true(physics_is_sleeping(stage.physics, body))
    assert_almost_equal(physics_get_position(stage.physics, body).y, 2.2, atol=0.01)
    stage.close()


def _count_pages() -> Pointer[Int, MutUntrackedOrigin]:
    var count = _alloc(64, 64).value().unsafe_bitcast[Int]()
    var address = String(Int(count), "\0")
    _ = external_call["setenv", Int32](PAGES.unsafe_ptr(), address.unsafe_ptr(), Int32(1))
    keep(address)
    return count


def _stop_counting(count: Pointer[Int, MutUntrackedOrigin]):
    _ = external_call["unsetenv", Int32](PAGES.unsafe_ptr())
    _free(count.unsafe_bitcast[NoneType](), 64)


def test_set_without_memory_keeps_no_geometry() raises:
    """Each page that a first call asks for is refused in turn. Once one succeeds, as many are live as without a refusal."""
    var count = _count_pages()
    var clean = 0
    for refuse in [False, True]:
        var stage = Stage()
        var chunk = stage.spawn(Vec3f(0.0, 1.0, 0.0), FLAT)
        stage.step(1)
        var refusals = 0
        while refuse:
            count[unsafe_offset=1] = refusals + 1
            var done = _set(stage.world, chunk, _block(64), 4, 4, 4)
            count[unsafe_offset=1] = 0
            if done: break
            assert_false(stage.world.has[Collider](chunk), String("a collider after refusal ", refusals))
            refusals += 1
        if not refuse: assert_true(_set(stage.world, chunk, _block(64), 4, 4, 4))
        assert_true(refusals > 3 or not refuse)
        stage.step(2)
        assert_almost_equal(stage.ray(Vec3f(2.0, 5.0, 2.0)).distance, 2.0, atol=1e-4)
        if not refuse: clean = count[]
        assert_equal(count[], clean)
        stage.close()
        assert_equal(count[], 0)
    _stop_counting(count)


def test_edits_keep_the_page_count() raises:
    var count = _count_pages()
    var stage = Stage()
    var chunk = stage.spawn(Vec3f(0.0, 1.0, 0.0), FLAT)
    var solid = _block(512)
    assert_true(_set(stage.world, chunk, solid, 8, 8, 8))
    stage.step(2)
    var first = count[]
    for edit in range(100):
        for _ in range(1 + edit % 2):  # Every other tick sets the chunk twice, and no body takes the first of the two.
            _flip(solid, edit * 37 % 512)
            assert_true(_set(stage.world, chunk, solid, 8, 8, 8))
            _flip(solid, (edit * 91 + 5) % 512)
        stage.step(1)
        assert_equal(count[], first, msg=String("pages after edit ", edit))

    # Without a solid voxel the chunk has no body, and its points, shape and triangles are gone.
    for _ in range(3):
        assert_true(_set(stage.world, chunk, List[UInt8](length=64, fill=0), 8, 8, 8))
        stage.step(1)
        assert_equal(sim_body_of(stage.physics, chunk), INVALID_BODY)
        assert_equal(count[], first - 3)
        assert_almost_equal(stage.ray(Vec3f(4.0, 10.0, 4.0)).distance, 10.0, atol=1e-4)
        assert_true(_set(stage.world, chunk, _block(512), 8, 8, 8))
        stage.step(1)
        assert_equal(count[], first)
        assert_almost_equal(stage.ray(Vec3f(4.0, 10.0, 4.0)).distance, 5.0, atol=1e-4)

    # The next chunk that is set takes the place of one whose entity is gone.
    assert_true(stage.world.despawn(chunk))
    stage.step(1)
    var other = stage.spawn(Vec3f(0.0, 1.0, 0.0), FLAT)
    assert_true(_set(stage.world, other, _block(512), 8, 8, 8))
    stage.step(2)
    assert_equal(count[], first)
    stage.close()
    assert_equal(count[], 0)
    _stop_counting(count)


def test_refused_chunks_change_nothing() raises:
    var stage = Stage()
    var chunk = stage.spawn(Vec3f(0.0, 1.0, 0.0), FLAT)
    var solid = _block(64)
    assert_true(_set(stage.world, chunk, solid, 4, 4, 4))
    assert_false(_set(stage.world, chunk, _block(72), 4, 4, 4))
    assert_false(_set(stage.world, chunk, _block(56), 4, 4, 4))
    assert_false(_set(stage.world, chunk, solid, -4, -4, 4))
    assert_false(_set(stage.world, chunk, List[UInt8](), 0, 4, 4))
    assert_false(_set(stage.world, chunk, List[UInt8](), 1 << 32, 1 << 32, 1))
    stage.step(1)
    assert_almost_equal(stage.ray(Vec3f(2.0, 5.0, 2.0)).distance, 2.0, atol=1e-4)

    var mover = stage.spawn(Vec3f(10.0, 1.0, 0.0), FLAT, STATIC | COMP_VELOCITY)
    assert_false(_set(stage.world, mover, solid, 4, 4, 4))
    assert_false(stage.world.has[Collider](mover))
    assert_true(stage.world.despawn(mover))
    assert_false(_set(stage.world, mover, solid, 4, 4, 4))
    var sizes: List[Vec3f] = [
        Vec3f(1.0, 0.0, 1.0), Vec3f(-1.0, 0.5, 1.0), Vec3f(-1.0, -0.5, 1.0), Vec3f(-1.0, -0.5, -1.0),
        Vec3f(1.0, Float32(0.0) / Float32(0.0), 1.0),
    ]
    for size in sizes:
        var bad = stage.spawn(Vec3f(10.0, 1.0, 0.0), size)
        assert_false(_set(stage.world, bad, solid, 4, 4, 4))
        assert_true(stage.world.despawn(bad))
    stage.close()


def test_chunks_set_again_after_a_load() raises:
    """In another order, so the id that one chunk brings from the file is now that of the other."""
    comptime ROOM = 1 << 20
    var stage = Stage()
    var low = stage.spawn(Vec3f(0.0, 1.0, 0.0), FLAT)
    var high = stage.spawn(Vec3f(10.0, 1.0, 0.0), FLAT)
    assert_true(_set(stage.world, low, _block(16), 4, 1, 4))
    assert_true(_set(stage.world, high, _block(64), 4, 4, 4))
    stage.step(1)
    var file = _alloc(ROOM, 64).value()
    var size = stage.world.save_snapshot(Span(unsafe_ptr=file.unsafe_bitcast[UInt8](), length=ROOM), exact_handles=True)
    assert_true(size > 0)

    var loaded = Stage()
    var fresh = World.empty()
    assert_true(sim_load_snapshot(stage.world, fresh, UInt64(Int(file)), UInt64(size), _alloc, _free))
    physics_world_destroy(loaded.physics, _free)
    sim_world_destroy(loaded.world, _free)
    loaded.world = fresh^
    loaded.physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(loaded.physics, loaded.world, _alloc, _free))
    loaded.step(1)
    assert_true(_set(loaded.world, high, _block(64), 4, 4, 4))
    assert_true(_set(loaded.world, low, _block(16), 4, 1, 4))
    loaded.step(1)
    assert_almost_equal(loaded.ray(Vec3f(2.0, 10.0, 2.0)).distance, 8.5, atol=1e-4)
    assert_almost_equal(loaded.ray(Vec3f(12.0, 10.0, 2.0)).distance, 7.0, atol=1e-4)
    loaded.close()
    stage.close()
    _free(file, ROOM)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
