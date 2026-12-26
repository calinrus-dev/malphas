"""Deterministic Sanctum arena: physics, controller, spring-arm camera and audio cues of the vertical slice."""

from std.math import cos, sin
from abi.host import AllocPagesFn, FreePagesFn
from audio import MalphasAudioWorld, audio_world_destroy, audio_world_init
from gameplay import SpringArmCamera
from math.vec import Vec3f
from physics import (
    INVALID_BODY, BodyDesc, PhysicsWorld, physics_set_trigger, physics_spawn_body, physics_world_destroy,
    physics_world_init,
)
from sim_runtime import (
    GameplayTriggerKind, LocomotionState, ThirdPersonController, ThirdPersonInput, controller_emit_audio,
    encode_trigger_entity_tag, gameplay_trigger_to_u32, locomotion_state_to_u32,
)


@fieldwise_init
struct GameplayStepReport(Copyable, Movable):
    """Summary of one deterministic Sanctum gameplay tick."""

    var locomotion: LocomotionState
    var entered_trigger: GameplayTriggerKind
    var active_trigger: GameplayTriggerKind
    var emitted_footstep: Bool
    var emitted_landing: Bool
    var camera_occluded: Bool
    var camera_dist: Float32
    var player_pos: Vec3f
    var audio_cues: UInt32


struct SanctumDemoArena(Copyable, Movable):
    """Deterministic Sanctum vertical-slice arena: floor, pedestal, step platform, wall & triggers."""

    var physics: PhysicsWorld
    var audio: MalphasAudioWorld
    var controller: ThirdPersonController
    var camera: SpringArmCamera
    var floor_body: UInt64
    var pedestal_body: UInt64
    var step_platform_body: UInt64
    var wall_body: UInt64
    var checkpoint_trigger_body: UInt64
    var goal_trigger_body: UInt64
    var tick_count: UInt64
    var audio_cues_emitted: UInt32
    var has_audio: UInt32

    def __init__(out self):
        self.physics = PhysicsWorld.empty(); self.audio = MalphasAudioWorld()
        self.controller = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
        self.camera = SpringArmCamera(self.controller.body.position)
        self.floor_body = INVALID_BODY; self.pedestal_body = INVALID_BODY
        self.step_platform_body = INVALID_BODY; self.wall_body = INVALID_BODY
        self.checkpoint_trigger_body = INVALID_BODY; self.goal_trigger_body = INVALID_BODY
        self.tick_count = 0; self.audio_cues_emitted = 0; self.has_audio = 0


def _spawn_trigger(
    mut physics: PhysicsWorld, pos: Vec3f, ext: Vec3f, kind: GameplayTriggerKind, zone_id: UInt32
) -> UInt64:
    var h = physics_spawn_body(physics, BodyDesc.static_box(pos, ext, user_entity_id=encode_trigger_entity_tag(kind, zone_id)))
    _ = physics_set_trigger(physics, h, True)
    return h


def sanctum_demo_init(
    mut arena: SanctumDemoArena, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, enable_audio: Bool = True
) -> Int32:
    """Constructs the deterministic Sanctum vertical-slice physics, audio & gameplay world."""
    sanctum_demo_destroy(arena, free_fn)
    guard physics_world_init(arena.physics, alloc_fn, 64) == 0 else:
        return -1

    arena.floor_body = physics_spawn_body(arena.physics, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.1, 0.75))
    arena.step_platform_body = physics_spawn_body(arena.physics, BodyDesc.static_box(Vec3f(0.0, Float32(0.12), Float32(-8.1)), Vec3f(Float32(2.6), Float32(0.12), Float32(4.9))))
    arena.wall_body = physics_spawn_body(arena.physics, BodyDesc.static_box(Vec3f(Float32(1.85), Float32(2.0), Float32(-7.2)), Vec3f(Float32(0.30), Float32(2.0), Float32(3.2))))
    arena.pedestal_body = physics_spawn_body(arena.physics, BodyDesc.static_box(Vec3f(0.0, Float32(0.75), Float32(-11.5)), Vec3f(Float32(1.1), Float32(0.75), Float32(1.1))))
    arena.checkpoint_trigger_body = _spawn_trigger(arena.physics, Vec3f(0.0, Float32(1.1), Float32(-4.2)), Vec3f(Float32(1.8), Float32(1.1), Float32(0.5)), GameplayTriggerKind.checkpoint, 1)
    arena.goal_trigger_body = _spawn_trigger(arena.physics, Vec3f(0.0, Float32(1.2), Float32(-9.0)), Vec3f(Float32(2.2), Float32(1.4), Float32(1.2)), GameplayTriggerKind.goal, 2)

    if enable_audio:
        if audio_world_init(arena.audio, alloc_fn, free_fn) != 0:
            physics_world_destroy(arena.physics, free_fn)
            return -2
        arena.has_audio = 1

    arena.controller = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
    arena.camera = SpringArmCamera(arena.controller.body.position)
    arena.tick_count = 0; arena.audio_cues_emitted = 0
    return 0


def sanctum_demo_destroy(mut arena: SanctumDemoArena, free_fn: FreePagesFn):
    """Releases all PAL allocations held by SanctumDemoArena."""
    if arena.has_audio != 0:
        audio_world_destroy(arena.audio, free_fn)
    physics_world_destroy(arena.physics, free_fn)
    arena = SanctumDemoArena()


def sanctum_demo_step(mut arena: SanctumDemoArena, inp: ThirdPersonInput, dt: Float32) -> GameplayStepReport:
    """Advances the Sanctum vertical-slice arena by one deterministic fixed tick."""
    arena.camera.orbit(inp.orbit_yaw, inp.orbit_pitch)
    var s = sin(arena.camera.yaw)
    var c = cos(arena.camera.yaw)
    arena.controller.step(arena.physics, Vec3f(-s, 0.0, -c), Vec3f(c, 0.0, -s), inp, dt)
    arena.camera.update(arena.physics, arena.controller.body.position, dt)
    var cues = controller_emit_audio(arena.controller, arena.audio) if arena.has_audio != 0 else UInt32(0)
    arena.audio_cues_emitted += cues
    if dt > Float32(0.0):
        arena.tick_count += 1
    return GameplayStepReport(
        arena.controller.locomotion.copy(), arena.controller.entered_trigger.copy(),
        arena.controller.active_trigger.copy(), arena.controller.last_step_emitted_footstep,
        arena.controller.last_step_emitted_landing, arena.camera.occluded,
        arena.camera.arm_length, arena.controller.body.position, cues,
    )


def _fnv_mix_u32(h: UInt64, v: UInt32) -> UInt64:
    return (h ^ UInt64(v)) * UInt64(1099511628211)


def _fnv_mix_f32(h: UInt64, v: Float32) -> UInt64:
    var x = Float32(0.0) if v == Float32(0.0) else v
    return _fnv_mix_u32(h, Pointer(to=x).unsafe_bitcast[UInt32]()[])


def _fnv_mix_vec3(h: UInt64, v: Vec3f) -> UInt64:
    return _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(h, v.x), v.y), v.z)


def sanctum_demo_state_hash(arena: SanctumDemoArena) -> UInt64:
    """Exact bit-level FNV-1a digest of controller, camera, triggers & audio cue counters."""
    var h = UInt64(14695981039346656037)
    h = _fnv_mix_vec3(_fnv_mix_vec3(h, arena.controller.body.position), arena.controller.body.velocity)
    h = _fnv_mix_u32(_fnv_mix_f32(h, arena.controller.facing_yaw), arena.controller.body.grounded)
    h = _fnv_mix_u32(_fnv_mix_u32(h, locomotion_state_to_u32(arena.controller.locomotion)), arena.controller.footstep_count)
    h = _fnv_mix_u32(_fnv_mix_u32(h, arena.controller.landing_count), arena.controller.trigger_enter_count)
    h = _fnv_mix_u32(_fnv_mix_u32(h, arena.controller.goal_reached), gameplay_trigger_to_u32(arena.controller.active_trigger))
    h = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(h, arena.camera.yaw), arena.camera.pitch), arena.camera.arm_length)
    h = _fnv_mix_u32(_fnv_mix_vec3(h, arena.camera.eye), UInt32(Int(arena.camera.occluded)))
    return _fnv_mix_u32(_fnv_mix_u32(h, arena.audio_cues_emitted), UInt32(arena.tick_count & 0xFFFFFFFF))
