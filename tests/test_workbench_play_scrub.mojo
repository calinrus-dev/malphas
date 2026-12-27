"""Scrub, branch and evict a recorded Play timeline against a real ECS world."""

from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from ecs import COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, Entity, World, ecs_get_telemetry, ecs_spawn_archetype
from ecs.world import ecs_set_local_pos
from sim_runtime.replay import ecs_world_state_hash_fnv64
from vfs.scene_fmt import MsceneCamera
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_get_telemetry, ecs_spawn_archetype
from scene.scene_state import scene_root
from workbench.app import editor_world_destroy, editor_world_init
from workbench.play_scrub import (
    MAX_PREVIEW_CLIENTS, MultiClientPreviewTable, PlayScrubTimeline, ScrubMode, ScrubStatus,
)
from workbench.play_session import pie_enter, pie_scrub_step, pie_step_physics, pie_stop, pie_toggle_pause
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PAUSED, EditorWorldState

comptime BODIES = 12
comptime DT = Float32(1.0 / 60.0)


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var a = max(UInt64(align), 64)
    var bytes = (size + a - 1) & ~(a - 1)
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](a, bytes)
    _ = external_call["memset", OpaquePointer[MutUntrackedOrigin]](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


@fieldwise_init
struct Health(TrivialRegisterPassable):
    var points: Int64
    var last_tick: UInt64


@fieldwise_init
struct Expected(Copyable, Movable):
    """What the original run held after one tick."""
    var hash: UInt64
    var x: List[Float32]


struct Sim(Movable):
    var world: World
    var bodies: List[Entity]
    var health: Entity

    def __init__(out self) raises:
        try:
            self.world = World.create(_alloc, _free, max_entities=1024)
        except:
            raise Error("world allocation failed")
        self.bodies = List[Entity]()
        for i in range(BODIES):
            self.bodies.append(Entity.from_raw(ecs_spawn_archetype(
                self.world.raw_mut(), _alloc, _free, COMP_TRANSFORM | COMP_WORLD | COMP_VELOCITY, 0, 0,
                Float32(i), 0, 0,
            )))
        self.health = self.world.spawn(Health(1000, 0))

    def step(mut self, tick: Int, speed: Float32 = 1.0):
        for i in range(BODIES):
            var x = ecs_get_telemetry(self.world.raw(), self.bodies[i].raw()).local_x
            _ = ecs_set_local_pos(
                self.world.raw_mut(), self.bodies[i].raw(), x + speed * Float32(i + 1) * DT, Float32(tick), 0,
            )
        _ = self.world.set(self.health, Health(Int64(1000 - tick), UInt64(tick)))

    def expected(self) -> Expected:
        var x = List[Float32]()
        for e in self.bodies:
            x.append(ecs_get_telemetry(self.world.raw(), e.raw()).local_x)
        return Expected(ecs_world_state_hash_fnv64(self.world.raw()), x^)

    def check(self, tick: Int, want: Expected) raises:
        var got = self.expected()
        assert_equal(got.hash, want.hash)
        for i in range(BODIES):
            assert_equal(got.x[i], want.x[i])
            assert_equal(ecs_get_telemetry(self.world.raw(), self.bodies[i].raw()).local_y, Float32(tick))
        var health = self.world.get[Health](self.health).value()
        assert_equal(health.points, Int64(1000 - tick))
        assert_equal(health.last_tick, UInt64(tick))


def _timeline(max_bytes: Int, max_frames: Int) raises -> PlayScrubTimeline:
    var t = PlayScrubTimeline.create(_alloc, _free, max_bytes, max_frames)
    assert_true(Bool(t))
    return t.take()


def _record(mut sim: Sim, mut t: PlayScrubTimeline, first: Int, last: Int) raises -> List[Expected]:
    var out = List[Expected]()
    for tick in range(first, last + 1):
        sim.step(tick)
        assert_true(t.record_world(sim.world, UInt64(tick), Float64(tick) / 60.0) == ScrubStatus.ok)
        out.append(sim.expected())
    return out^


def test_seek_and_step_restore_exact_ticks() raises:
    var sim = Sim()
    var t = _timeline(1 << 20, 64)
    assert_true(t.seek_tick(1, sim.world) == ScrubStatus.empty)
    var want = _record(sim, t, 1, 60)
    assert_equal(t.frame_count(), 60)
    assert_true(t.mode() == ScrubMode.live)
    t.pause()
    assert_true(t.mode() == ScrubMode.paused_inspect)

    for tick in [10, 45, 1, 60]:
        assert_true(t.seek_tick(UInt64(tick), sim.world) == ScrubStatus.ok)
        sim.check(tick, want[tick - 1])
        assert_equal(t.frame(t.cursor()).value().sim_time_s, Float64(tick) / 60.0)
    assert_true(t.mode() == ScrubMode.paused_inspect)
    assert_true(t.step_frame(1, sim.world) == ScrubStatus.out_of_range)
    assert_true(t.step_frame(-1, sim.world) == ScrubStatus.ok)
    sim.check(59, want[58])
    assert_true(t.mode() == ScrubMode.scrubbing)
    assert_true(t.step_frame(1, sim.world) == ScrubStatus.ok)
    sim.check(60, want[59])

    assert_true(t.seek_index(0, sim.world) == ScrubStatus.ok)
    assert_true(t.step_frame(-1, sim.world) == ScrubStatus.out_of_range)
    assert_true(t.seek_tick(61, sim.world) == ScrubStatus.out_of_range)
    assert_equal(t.cursor(), 0)
    sim.check(1, want[0])


def test_seek_restores_despawned_and_removes_later_entities() raises:
    var sim = Sim()
    var t = _timeline(1 << 20, 64)
    var want = _record(sim, t, 1, 2)
    var victim = sim.bodies[3]
    assert_true(sim.world.despawn(victim))
    var late = sim.world.spawn(Health(1, 1))
    assert_true(t.record_world(sim.world, 3, 0.05) == ScrubStatus.ok)
    assert_true(t.seek_tick(2, sim.world) == ScrubStatus.ok)
    sim.check(2, want[1])
    assert_false(sim.world.is_alive(late))
    assert_true(t.seek_tick(3, sim.world) == ScrubStatus.ok)
    assert_false(sim.world.is_alive(victim))
    assert_true(sim.world.is_alive(late))


def test_eviction_keeps_surviving_frames() raises:
    var probe_sim = Sim()
    var probe = _timeline(1 << 20, 1)
    _ = _record(probe_sim, probe, 1, 1)
    var size = probe.frame(0).value().byte_len
    # Frame limit, then a byte limit whose end never lines up with a frame.
    for limits in [(1 << 20, 7), (size * 5 + size // 2, 64)]:
        var sim = Sim()
        var t = _timeline(limits[0], limits[1])
        var want = List[Expected]()
        for tick in range(1, 61):
            # The world grows, so frame sizes change while the arena wraps.
            if tick % 9 == 0:
                _ = sim.world.spawn(Health(Int64(tick), 0))
            want.extend(_record(sim, t, tick, tick))
        var n = t.frame_count()
        assert_true(n >= 2 and n <= 7)
        assert_true(t.seek_tick(UInt64(60 - n), sim.world) == ScrubStatus.out_of_range)
        for i in range(n):
            var tick = 60 - n + 1 + i
            assert_equal(t.frame(i).value().tick, UInt64(tick))
            assert_true(t.seek_index(i, sim.world) == ScrubStatus.ok)
            sim.check(tick, want[tick - 1])


def test_oversized_snapshot_keeps_history() raises:
    var sim = Sim()
    var probe = _timeline(1 << 20, 1)
    _ = _record(sim, probe, 1, 1)
    var t = _timeline(probe.frame(0).value().byte_len + 128, 8)
    var want = _record(sim, t, 2, 2)
    for _ in range(64):
        _ = sim.world.spawn(Health(0, 0))
    assert_true(t.record_world(sim.world, 3, 0.05) == ScrubStatus.buffer_full)
    assert_equal(t.frame_count(), 1)
    assert_true(t.seek_tick(2, sim.world) == ScrubStatus.ok)
    sim.check(2, want[0])
    assert_false(Bool(PlayScrubTimeline.create(_alloc, _free, 0, 8)))
    assert_false(Bool(PlayScrubTimeline.create(_alloc, _free, 4096, 0)))


def test_resume_branches_from_cursor() raises:
    var sim = Sim()
    var t = _timeline(1 << 20, 64)
    var want = _record(sim, t, 1, 60)
    assert_true(t.seek_tick(20, sim.world) == ScrubStatus.ok)
    assert_true(t.record_world(sim.world, 61, 0) == ScrubStatus.out_of_range)
    assert_equal(t.frame_count(), 60)
    t.resume_from_cursor()
    assert_true(t.mode() == ScrubMode.live)
    assert_equal(t.frame_count(), 20)
    assert_true(t.record_world(sim.world, 20, 0) == ScrubStatus.out_of_range)

    var branch = List[Expected]()
    for tick in range(21, 41):
        sim.step(tick, speed=-2.0)
        assert_true(t.record_world(sim.world, UInt64(tick), Float64(tick) / 60.0) == ScrubStatus.ok)
        branch.append(sim.expected())
        assert_true(branch[tick - 21].hash != want[tick - 1].hash)
    assert_equal(t.frame_count(), 40)
    assert_true(t.seek_tick(41, sim.world) == ScrubStatus.out_of_range)
    assert_true(t.seek_tick(30, sim.world) == ScrubStatus.ok)
    sim.check(30, branch[9])
    assert_true(t.seek_tick(20, sim.world) == ScrubStatus.ok)
    sim.check(20, want[19])

    # The same inputs from the same frame reproduce the first run.
    t.resume_from_cursor()
    var again = _record(sim, t, 21, 40)
    for i in range(20):
        assert_equal(again[i].hash, want[20 + i].hash)


def test_preview_clients_sync_and_desync() raises:
    var sim = Sim()
    var t = _timeline(1 << 20, 64)
    _ = _record(sim, t, 1, 30)
    var table = MultiClientPreviewTable()
    var camera = MsceneCamera.default()
    for id in range(MAX_PREVIEW_CLIENTS):
        assert_equal(table.register(UInt32(100 + id), camera, t.frame(0).value()).value(), id)
    assert_false(Bool(table.register(200, camera, t.frame(0).value())))
    assert_true(table.unregister(103))
    assert_false(Bool(table.register(100, camera, t.frame(0).value())))
    assert_equal(table.register(200, camera, t.frame(0).value()).value(), 3)
    camera.yaw = 1.5
    assert_true(table.set_camera(101, camera))
    assert_equal(table.slots[1].camera.yaw, Float32(1.5))
    assert_equal(table.slots[0].camera.yaw, MsceneCamera.default().yaw)
    assert_equal(table.detect_desync(t), 0)

    # A client world loads a frame without moving the Play cursor, then diverges.
    var client = Sim()
    assert_true(t.load_tick(25, client.world) == ScrubStatus.ok)
    assert_equal(t.cursor(), 29)
    assert_true(table.report_tick(101, 25, client.expected().hash))
    assert_equal(table.detect_desync(t), 0)
    client.step(26, speed=3.0)
    assert_true(table.report_tick(101, 26, client.expected().hash))
    assert_true(table.set_muted(101, True))
    assert_equal(table.detect_desync(t), 1)
    assert_true(table.slots[1].desync and table.slots[1].muted)
    assert_true(table.report_tick(101, 28, t.frame(27).value().state_hash))
    assert_equal(table.detect_desync(t), 0)

    # Dropping tick 28 leaves the client on a branch that no longer exists.
    assert_true(t.seek_tick(10, sim.world) == ScrubStatus.ok)
    t.resume_from_cursor()
    assert_equal(table.detect_desync(t), 1)
    assert_false(table.report_tick(999, 1, 0))


def test_workbench_pie_scrub_session() raises:
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _alloc, _free), Int32(0))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_RENDER | COMP_VELOCITY
    var box = ecs_spawn_archetype(state.ecs.raw_mut(), _alloc, _free, mask, 0, scene_root(state.ecs.raw()), 0.0, 5.0, 0.0)
    assert_true(pie_enter(state, _alloc, _free))
    assert_true(Bool(state.pie_scrub))
    assert_equal(state.pie_scrub.value().frame_count(), 1)
    for _ in range(12):
        pie_step_physics(state, Float32(1.0 / 60.0))
    var low_y = ecs_get_telemetry(state.ecs.raw(), box).world_y
    assert_true(low_y < Float32(4.9))
    pie_toggle_pause(state)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    assert_true(state.pie_scrub.value().mode() == ScrubMode.paused_inspect)
    assert_true(pie_scrub_step(state, -6, _alloc, _free))
    assert_true(state.pie_scrub.value().mode() == ScrubMode.scrubbing)
    var mid_y = ecs_get_telemetry(state.ecs.raw(), box).world_y
    assert_true(mid_y > low_y)
    assert_true(pie_stop(state, _alloc, _free))
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    assert_false(Bool(state.pie_scrub))
    editor_world_destroy(state, _free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
