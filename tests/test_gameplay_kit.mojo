"""Spring-arm camera against real colliders, trigger volumes, pickups, respawns and jump timing."""

from std.ffi import external_call
from std.math import isfinite, nan, sqrt
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from gameplay import (
    MAX_TRIGGERS, CheckpointTracker, CollectibleSet, JumpAssist, RespawnPose, SpringArmCamera, TriggerContacts,
    TriggerSystem,
)
from math import HALF_PI, Vec3f
from physics import (
    BodyDesc, CharacterConfig, CharacterState, PhysicsWorld, physics_get_position, physics_move_character,
    physics_overlap_sphere, physics_set_trigger, physics_spawn_body, physics_step, physics_world_destroy,
    physics_world_init,
)
from renderer.planner import build_orbit_camera_gpu

comptime DT: Float32 = 1.0 / 60.0
comptime RUN_TICKS: Int = 600
# Final value of the scripted run at every optimization level, with or without `--fp-mode contract=off`. The arena has no
# loose bodies: the compiler chooses which products of the solver it fuses. Any change of the motion moves this value.
comptime RUN_CHECKSUM: UInt64 = 9610857161899599898


def _alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(max(align_bytes, UInt32(64))), Int((size_bytes + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


def _world() raises -> PhysicsWorld:
    var world = PhysicsWorld.empty()
    assert_equal(physics_world_init(world, _alloc, 64), Int32(0))
    return world^


def _wall(mut world: PhysicsWorld, center: Vec3f, half: Vec3f) -> UInt64:
    return physics_spawn_body(world, BodyDesc.static_box(center, half))


def _touches_solid(world: PhysicsWorld, eye: Vec3f, radius: Float32) -> Bool:
    var found = external_call["malloc", Int](8)
    var out = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=found)
    var count = physics_overlap_sphere(world, eye, radius, out, 1)
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=found))
    return count != 0


def test_arm_stops_before_a_wall_and_recovers() raises:
    var world = _world()
    _ = _wall(world, Vec3f(0.0, 2.0, 2.5), Vec3f(4.0, 3.0, 0.1))  # Near face at z = 2.4
    var zone = _wall(world, Vec3f(0.0, 1.5, 1.2), Vec3f(2.0, 2.0, 0.3))
    assert_true(physics_set_trigger(world, zone, True))  # Trigger bodies do not stop the arm.
    var target = Vec3f(0.0, 0.9, 0.0)
    var cam = SpringArmCamera(target)
    cam.orbit(HALF_PI, 0.0)
    for _ in range(60):
        cam.update(world, target, DT)
    assert_false(cam.occluded)
    assert_almost_equal(cam.arm_length, cam.cfg.arm_length, atol=1e-4)

    cam.orbit(-HALF_PI, 0.0)  # The wall now stands between the target and the full arm.
    cam.update(world, target, DT)
    assert_true(cam.occluded)
    assert_true(cam.eye.z > 2.0 and cam.eye.z <= 2.4 - cam.cfg.probe_radius)

    cam.orbit(HALF_PI, 0.0)
    var last = cam.arm_length
    for tick in range(150):
        cam.update(world, target, DT)
        assert_true(cam.arm_length >= last and cam.arm_length - last < 0.15)
        if tick == 0:
            assert_true(cam.arm_length < 3.0)
        last = cam.arm_length
    assert_false(cam.occluded)
    assert_almost_equal(cam.arm_length, cam.cfg.arm_length, atol=1e-2)
    physics_world_destroy(world, _free)


def test_eye_stays_clear_in_a_corner() raises:
    """Full trauma, a shoulder against one wall and a target that jumps past the end of another one."""
    var world = _world()
    _ = _wall(world, Vec3f(0.75, 2.0, 0.0), Vec3f(0.1, 4.0, 6.0))
    _ = _wall(world, Vec3f(-3.0, 2.0, 1.2), Vec3f(3.0, 4.0, 0.1))
    var cam = SpringArmCamera(Vec3f(0.2, 0.9, 0.0))
    for tick in range(720):
        var side = Float32(2.2) if (tick // 90) % 2 == 1 else Float32(0.0)
        cam.orbit(0.05, Float32(0.02 if (tick // 60) % 2 == 0 else -0.02))
        cam.add_trauma(1.0)
        cam.update(world, Vec3f(0.2, 0.9, side), DT)
        assert_false(_touches_solid(world, cam.eye, 0.2))
    physics_world_destroy(world, _free)


def test_eye_stays_clear_of_a_falling_box() raises:
    var world = _world()
    _ = _wall(world, Vec3f(0.0, -0.5, 0.0), Vec3f(6.0, 0.5, 6.0))
    var loose_box = physics_spawn_body(world, BodyDesc.dynamic_box(Vec3f(0.4, 4.0, 2.0), Vec3f(0.4, 0.4, 0.4)))
    var target = Vec3f(0.0, 0.9, 0.0)
    var cam = SpringArmCamera(target)
    var occluded_ticks = 0
    for _ in range(90):
        physics_step(world, DT)
        cam.update(world, target, DT)
        assert_false(_touches_solid(world, cam.eye, 0.2))
        occluded_ticks += Int(cam.occluded)
    assert_almost_equal(physics_get_position(world, loose_box).y, 0.4, atol=0.01)
    assert_true(occluded_ticks > 5 and occluded_ticks < 30)  # Only while it crosses the arm
    assert_true(cam.arm_length > 3.0)
    physics_world_destroy(world, _free)


def test_follow_does_not_depend_on_the_step() raises:
    var world = _world()
    var coarse = SpringArmCamera(Vec3f(0.0, 0.0, 0.0))
    var fine = coarse.copy()
    var goal = Vec3f(3.0, 1.0, -2.0)
    for _ in range(12):
        coarse.update(world, goal, 1.0 / 30.0)
    for _ in range(96):
        fine.update(world, goal, 1.0 / 240.0)
    assert_true(coarse.eye.distance(fine.eye) < 1e-4)
    assert_true(coarse.anchor.distance(goal + Vec3f(0.0, coarse.cfg.pivot_height, 0.0)) > 1e-3)
    physics_world_destroy(world, _free)


def test_trauma_peaks_and_decays_to_zero() raises:
    var world = _world()
    var target = Vec3f(0.0, 0.9, 0.0)
    var still = SpringArmCamera(target)
    still.update(world, target, DT)
    var peaks = Array[Float32, 2](fill=0.0)
    for level in range(2):
        var cam = SpringArmCamera(target)
        cam.add_trauma(Float32(0.5 if level == 0 else 7.0))
        for _ in range(60):
            cam.update(world, target, DT)
            var moved = cam.eye.distance(still.eye)
            assert_true(moved <= cam.cfg.shake_distance * sqrt(Float32(3.0)))
            assert_true(abs(cam.view_yaw - cam.yaw) <= cam.cfg.shake_angle)
            peaks[level] = max(peaks[level], moved)
        assert_equal(cam.trauma, 0.0)
        assert_equal(cam.eye.distance(still.eye), 0.0)
        assert_equal(cam.view_yaw, cam.yaw)
        assert_equal(cam.view_pitch, cam.pitch)
    assert_true(peaks[0] > 0.01 and peaks[1] > 2.0 * peaks[0])
    physics_world_destroy(world, _free)


def test_orbit_view_matches_the_renderer() raises:
    """The renderer keeps 0.2 between eye and focus. A shorter arm must not push the eye back into the wall."""
    var world = _world()
    _ = _wall(world, Vec3f(0.0, 1.0, 0.75), Vec3f(4.0, 4.0, 0.4))
    var cam = SpringArmCamera(Vec3f(0.0, 0.9, 0.0))
    cam.add_trauma(1.0)
    cam.update(world, Vec3f(0.0, 0.9, 0.0), DT)
    assert_true(cam.arm_length < 0.2)
    var focus, distance = cam.orbit_view()
    var gpu = build_orbit_camera_gpu(1.0, cam.view_yaw, cam.view_pitch, distance, focus.x, focus.y, focus.z)
    assert_almost_equal(gpu.cam_local_x, cam.eye.x, atol=1e-5)
    assert_almost_equal(gpu.cam_local_y, cam.eye.y, atol=1e-5)
    assert_almost_equal(gpu.cam_local_z, cam.eye.z, atol=1e-5)
    physics_world_destroy(world, _free)


def test_triggers_enter_stay_and_exit() raises:
    var triggers = TriggerSystem()
    var box = triggers.add_box(Vec3f(0.0, 0.0, 0.0), Vec3f(1.0, 1.0, 1.0)).value()
    var ball = triggers.add_sphere(Vec3f(2.0, 0.0, 0.0), 1.5).value()
    var a = TriggerContacts.none()
    var b = TriggerContacts.none()
    var in_box = UInt64(1) << UInt64(box)
    var in_ball = UInt64(1) << UInt64(ball)
    triggers.update(b, Vec3f(9.0, 0.0, 0.0))
    # x, entered, stayed, exited
    var steps = [
        (Float32(-3.0), UInt64(0), UInt64(0), UInt64(0)),
        (Float32(-1.0), in_box, UInt64(0), UInt64(0)),
        (Float32(0.8), in_ball, in_box, UInt64(0)),
        (Float32(0.9), UInt64(0), in_box | in_ball, UInt64(0)),
        (Float32(1.5), UInt64(0), in_ball, in_box),
        (Float32(-3.0), UInt64(0), UInt64(0), in_ball),
        (Float32(-3.0), UInt64(0), UInt64(0), UInt64(0)),
    ]
    for step in steps:
        triggers.update(a, Vec3f(step[0], 0.0, 0.0))
        assert_equal(a.entered, step[1])
        assert_equal(a.stayed(), step[2])
        assert_equal(a.exited, step[3])
    assert_equal(b.inside, 0)

    # A sphere actor meets the corner of the box by its distance, not by the box around it.
    triggers.update(a, Vec3f(-1.4, 1.4, 0.0), 0.5)
    assert_equal(a.inside, 0)
    triggers.update(a, Vec3f(-1.3, 1.3, 0.0), 0.5)
    assert_equal(a.inside, in_box)

    while triggers.count < MAX_TRIGGERS:
        _ = triggers.add_sphere(Vec3f(50.0, 0.0, 0.0), 1.0)
    assert_false(Bool(triggers.add_box(Vec3f(0.0, 0.0, 0.0), Vec3f(1.0, 1.0, 1.0))))
    triggers.update(b, Vec3f(50.0, 0.0, 0.0))
    assert_equal(b.entered, ~UInt64(3))


def test_pickups_and_checkpoints() raises:
    var pickups = CollectibleSet()
    pickups.add(0, 5)
    pickups.add(63, 10)
    assert_equal(pickups.collect(0b11), 0b01)  # Trigger 1 is not a pickup.
    assert_equal(pickups.collect(0b01), 0)
    assert_equal(pickups.score, 5)
    assert_equal(pickups.collect(UInt64(1) << 63), UInt64(1) << 63)
    assert_true(pickups.is_collected(63) and not pickups.is_collected(1))
    assert_equal(pickups.score, 15)
    assert_equal(pickups.collected_count(), pickups.total_count())
    pickups.reset()
    assert_equal(pickups.score, 0)
    assert_equal(pickups.collect(0b01), 0b01)

    var track = CheckpointTracker(RespawnPose(Vec3f(0.0, 1.0, 0.0), 0.0))
    for trigger in [2, 5, 63]:
        track.add(trigger, RespawnPose(Vec3f(Float32(trigger), 1.0, 0.0), 0.5))
    assert_false(track.visit(0b1000))
    assert_equal(track.respawn().position.x, 0.0)
    assert_true(track.visit(0b100100))
    assert_equal(track.respawn().position.x, 5.0)
    assert_false(track.visit(0b100100))
    assert_true(track.visit(UInt64(1) << 63))
    assert_false(track.visit(~UInt64(0)))
    assert_equal(track.respawn().position.x, 63.0)
    track.reset()
    assert_equal(track.respawn().position.x, 0.0)


def _jump_after(ticks_in_air: Int, rate: Int) -> Bool:
    var jump = JumpAssist(0.1, 0.1)
    var dt = Float32(1.0) / Float32(rate)
    _ = jump.step(True, False, dt)
    for _ in range(ticks_in_air - 1):
        _ = jump.step(False, False, dt)
    return jump.step(False, True, dt)


def _jump_on_landing(ticks_early: Int, rate: Int) -> Bool:
    var jump = JumpAssist(0.1, 0.1)
    var dt = Float32(1.0) / Float32(rate)
    var early = jump.step(False, True, dt)
    for _ in range(ticks_early - 1):
        early = jump.step(False, False, dt) or early
    return jump.step(True, False, dt) and not early


def test_jump_windows_close_at_the_same_time_at_any_rate() raises:
    for rate in [30, 60, 120, 240, 1000]:
        var window = rate // 10
        assert_true(_jump_after(window - 1, rate) and _jump_on_landing(window - 1, rate))
        assert_false(_jump_after(window, rate) or _jump_on_landing(window, rate))

    var jump = JumpAssist(0.0, 0.0)
    assert_true(jump.step(True, True, DT))
    assert_false(jump.step(False, True, DT))
    jump = JumpAssist()
    assert_true(jump.step(True, True, DT))
    assert_false(jump.step(False, True, DT))  # The jump also closed the coyote window.
    assert_true(jump.step(True, False, DT))  # That second press is still in the buffer.
    assert_false(jump.step(True, False, DT))


def _mix(hash: UInt64, v: Vec3f) -> UInt64:
    var h = hash
    for value in [v.x, v.y, v.z]:
        h = (h ^ UInt64(value.to_bits())) * UInt64(1099511628211)
    return h


@fieldwise_init
struct RunResult(Copyable, Movable):
    var checksum: UInt64
    var score: UInt32
    var jumps: Int
    var landings: Int
    var respawns: Int
    var occluded_ticks: Int
    var shortest_arm: Float32
    var checkpoint: Int


def _run() raises -> RunResult:
    """A character laps a walled arena with a pit and pickups while the camera orbits and shakes."""
    var world = _world()
    # The floor leaves a pit at 6 < x < 8.
    _ = _wall(world, Vec3f(0.0, -0.5, 0.0), Vec3f(6.0, 0.5, 6.0))
    _ = _wall(world, Vec3f(10.0, -0.5, 0.0), Vec3f(2.0, 0.5, 6.0))
    _ = _wall(world, Vec3f(3.0, 2.0, 2.2), Vec3f(9.0, 3.0, 0.2))
    _ = _wall(world, Vec3f(3.0, 2.0, -2.2), Vec3f(9.0, 3.0, 0.2))
    _ = _wall(world, Vec3f(-5.0, 2.0, 0.0), Vec3f(0.2, 3.0, 6.0))
    _ = _wall(world, Vec3f(11.0, 2.0, 0.0), Vec3f(0.2, 3.0, 6.0))

    var triggers = TriggerSystem()
    var pickups = CollectibleSet()
    var start = RespawnPose(Vec3f(-3.0, 0.95, 0.0), 0.0)
    var track = CheckpointTracker(start)
    for x in [Float32(-1.0), Float32(2.0), Float32(9.0)]:
        pickups.add(triggers.add_sphere(Vec3f(x, 0.9, 0.0), 0.4).value(), 10)
    track.add(
        triggers.add_box(Vec3f(4.0, 1.0, 0.0), Vec3f(0.3, 1.0, 2.0)).value(), RespawnPose(Vec3f(4.0, 0.95, 0.0), 0.0)
    )
    var pit = triggers.add_box(Vec3f(7.0, -4.0, 0.0), Vec3f(3.0, 1.0, 6.0)).value()

    var body = CharacterState.at(start.position)
    var contacts = TriggerContacts.none()
    var jump = JumpAssist()
    var cam = SpringArmCamera(start.position)
    var result = RunResult(14695981039346656037, 0, 0, 0, 0, 0, cam.cfg.arm_length, -1)
    for tick in range(RUN_TICKS):
        # The first approach falls into the pit. The next one, and the way back, jump at its edge.
        var speed = Float32(4.0) if tick < 440 else Float32(-4.0)
        var edge = Float32(6.0) if speed > 0.0 else Float32(8.0)
        var press = result.respawns > 0 and abs(body.position.x - edge) < 0.3
        var grounded = body.grounded != 0 and body.velocity.y <= 0.0
        if jump.step(grounded, press, DT):
            body.velocity.y = 7.0
            result.jumps += 1
        elif grounded:
            body.velocity.y = 0.0
        body.velocity.y -= 20.0 * DT
        var fall = body.velocity.y
        physics_move_character(world, CharacterConfig.humanoid(), body, Vec3f(speed, fall, 0.0) * DT)
        if body.grounded != 0 and not grounded and fall < -2.0:
            result.landings += 1
            cam.add_trauma(-fall * 0.08)

        triggers.update(contacts, body.position, 0.35)
        _ = pickups.collect(contacts.entered)
        _ = track.visit(contacts.entered)
        if contacts.entered >> UInt64(pit) & 1 != 0:
            body = CharacterState.at(track.respawn().position)
            cam.snap_to(body.position)
            result.respawns += 1
        cam.orbit(0.021, Float32(0.01 if tick % 120 < 60 else -0.01))
        cam.update(world, body.position, DT)
        assert_false(_touches_solid(world, cam.eye, 0.15))

        result.occluded_ticks += Int(cam.occluded)
        result.shortest_arm = min(result.shortest_arm, cam.arm_length)
        result.checksum = _mix(_mix(result.checksum, body.position), cam.eye)
        result.checksum = _mix(result.checksum, Vec3f(cam.view_yaw, cam.view_pitch, cam.trauma))
        result.checksum = (result.checksum ^ contacts.inside ^ UInt64(pickups.score) << 32) * UInt64(1099511628211)
    result.score = pickups.score
    result.checkpoint = track.active.value()
    physics_world_destroy(world, _free)
    return result^


def test_scripted_run_has_the_same_bits() raises:
    var run = _run()
    print(
        "gameplay run:", RUN_TICKS, "ticks, score", run.score, "jumps", run.jumps, "landings", run.landings, "respawns",
        run.respawns, "occluded", run.occluded_ticks, "shortest arm", run.shortest_arm, "checksum", run.checksum,
    )
    assert_equal(run.score, 30)
    assert_equal(run.respawns, 1)
    assert_equal(run.checkpoint, 3)
    assert_equal(run.jumps, 2)
    assert_true(run.landings >= 2)
    assert_true(run.occluded_ticks > 100 and run.shortest_arm < 2.5)
    assert_equal(run.checksum, RUN_CHECKSUM)



def test_trigger_bounds_nan_and_camera_guards() raises:
    var triggers = TriggerSystem()
    assert_equal(triggers.add_sphere(Vec3f(0.0, 0.0, 0.0), 0.5).value(), 0)
    var contacts = TriggerContacts.none()
    triggers.update(contacts, Vec3f(nan[DType.float32](), 0.0, 0.0), 0.0)
    assert_equal(contacts.inside, UInt64(0))
    triggers.update(contacts, Vec3f(0.0, 0.0, 0.0), Float32(-2.0))
    assert_equal(contacts.inside, UInt64(0))

    var cp = CheckpointTracker(RespawnPose(Vec3f(0.0, 0.0, 0.0), 0.0))
    cp.add(-1, RespawnPose(Vec3f(1.0, 0.0, 0.0), 0.0))
    cp.add(MAX_TRIGGERS, RespawnPose(Vec3f(2.0, 0.0, 0.0), 0.0))
    cp.add(63, RespawnPose(Vec3f(9.0, 0.0, 0.0), 0.0))
    assert_true(cp.visit(UInt64(1) << 63))
    assert_equal(cp.active.value(), 63)
    assert_false(cp.visit(UInt64(1) << 63))

    var pickups = CollectibleSet()
    pickups.add(-1, 99)
    pickups.add(MAX_TRIGGERS, 99)
    assert_false(pickups.is_collected(-1))
    assert_false(pickups.is_collected(MAX_TRIGGERS))
    pickups.add(63, 5)
    assert_equal(pickups.total_count(), 1)
    assert_equal(pickups.collect(UInt64(1) << 63), UInt64(1) << 63)
    assert_true(pickups.is_collected(63))
    assert_equal(pickups.score, UInt32(5))

    var world = _world()
    var cam = SpringArmCamera(Vec3f(0.0, 0.9, 0.0))
    cam.add_trauma(0.5)
    cam.add_trauma(nan[DType.float32]())
    assert_equal(cam.trauma, Float32(0.5))
    cam.add_trauma(10.0)
    assert_equal(cam.trauma, Float32(1.0))
    var eye_before = cam.eye
    for bad_dt in [Float32(0.0), Float32(-1.0), nan[DType.float32]()]:
        cam.update(world, Vec3f(2.0, 0.9, 0.0), bad_dt)
        assert_equal(cam.eye.distance(eye_before), Float32(0.0))
        assert_equal(cam.trauma, Float32(1.0))
    cam.shake_phase = Float32(1.0e12)
    cam.update(world, Vec3f(2.0, 0.9, 0.0), DT)
    assert_true(isfinite(cam.eye.x) and isfinite(cam.eye.y) and isfinite(cam.eye.z))
    assert_true(isfinite(cam.view_yaw) and isfinite(cam.view_pitch))
    physics_world_destroy(world, _free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
