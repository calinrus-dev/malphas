"""One tick of a running game, the same for Workbench Play and the Player."""

from abi.host import GpuTelemetry, ParticleEmitter, host_emit_particles
from anim_runtime.skin_cues import AnimCue, CrossedCue, CueKind, SlotCues, skin_cues_advance
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_MAX_SLOTS, SkinRuntime, skin_runtime_fsm_trigger, skin_runtime_owner, skin_runtime_sync_ecs,
)
from audio import MalphasAudioWorld, audio_play_foley, foley_kind_from_u32
from ecs import World
from ecs.archetype import INVALID_ENTITY
from ecs.types import DispatchJobsFn
from ecs.world import ecs_get_telemetry
from input import InputActionMap
from math.vec import Vec3f
from physics import PhysicsWorld
from scene.scene_camera import scene_follow_camera
from scene.scene_runtime import scene_step_simulation
from sim_runtime.clip_resource import CLIP_CAPACITY, sim_clips, sim_drain_clips
from sim_runtime.hud_resource import HudBuffer, sim_bind_hud_resource
from sim_runtime.physics_resource import sim_bind_physics_resource
from sim_runtime.project_manifest import ProjectIo
from sim_runtime.project_runtime import (
    sim_bind_host_swarm_resource, sim_mark_synced_positions, sim_step_physics_with_audio, sim_tick_project_systems,
)


struct SimClock(Movable):
    """The ticks of a game, and what they leave for the log of the host."""

    var ticks: UInt64  # Since the world was loaded
    var refused: Bool  # The project library was built with other shared types. The host logs it once
    var failed_clips: Array[StaticString, CLIP_CAPACITY]  # Text of the project library, to log in the same frame
    var failed_clip_count: Int

    def __init__(out self):
        self.ticks = 0
        self.refused = False
        self.failed_clips = Array[StaticString, CLIP_CAPACITY](fill="")
        self.failed_clip_count = 0

    def restart(mut self):
        self = Self()


@fieldwise_init
struct SimHost(Copyable, Movable):
    """What only the host knows, the same for all ticks of a frame."""

    var service: Optional[ProjectIo]  # Of the open project. `base` reads its files
    var root: Optional[Pointer[UInt8, ImmUntrackedOrigin]]  # `service.root`, the folder of the project as a C string
    var scratch_ptr: UInt64
    var scratch_cap: UInt64
    var hud: HudBuffer
    var hud_width: UInt32
    var hud_height: UInt32
    var materials_published: Bool
    var builtin_pool: Bool
    var animate_demo: Bool
    var dispatch_jobs: Optional[DispatchJobsFn]


def _act_on_cue(
    crossed: CrossedCue, world: World, mut skin: SkinRuntime, mut audio: MalphasAudioWorld, tick: UInt64,
    gpu_telemetry_ptr: UInt64,
):
    """Acts where the entity that drives the slot stands, or at the listener without one. Payload 0 is a plain footstep."""
    var cue = crossed.cue
    var at = audio.listener
    var owner = skin_runtime_owner(world, crossed.slot)
    if owner != INVALID_ENTITY:
        var pose = ecs_get_telemetry(world.raw(), owner)
        at = Vec3f(pose.world_x, pose.world_y, pose.world_z)
    match CueKind.from_u32(cue.kind):
        case CueKind.audio:  # Kind of foley, intensity
            var level = min(cue.payload_f32, Float32(1.0)) if cue.payload_f32 > 0.0 else Float32(1.0)
            _ = audio_play_foley(audio, foley_kind_from_u32(cue.payload_u32), at, level, UInt32(tick))
        case CueKind.vfx:  # Particles, m/s
            var count = cue.payload_u32 if cue.payload_u32 != 0 else UInt32(60)
            var speed = cue.payload_f32 if cue.payload_f32 > 0.0 else Float32(1.1)
            var dust = ParticleEmitter(
                at.x, at.y, at.z, 0.2, 0.0, 1.0, 0.0, speed, 0.9, 0.75, 0.55, 0.018,
                0.75, 0.5, 3.0, 1.2, 0.4, at.y, 0.02, count,
            )
            var gpu = GpuTelemetry.at(gpu_telemetry_ptr)
            _ = host_emit_particles(gpu.value().swarm_table_ptr if gpu else 0, dust)
        case CueKind.gameplay:  # Trigger of the state machine of the slot
            skin_runtime_fsm_trigger(skin, crossed.slot, cue.payload_u32)
        case CueKind.custom:
            pass  # Its tag is for the code of a project, which has no way to read it yet.


@no_inline
def sim_tick(
    mut world: World, mut physics: PhysicsWorld, mut audio: MalphasAudioWorld, mut skin: SkinRuntime, cues: SlotCues,
    keys: InputActionMap, mut clock: SimClock, gpu_telemetry_ptr: UInt64, host: SimHost, dt: Float32,
):
    """Physics, the project, the hierarchy and the skins, without anything of the rendered frame. With the project first,
    the solver would overwrite a `set_position` of the same tick."""
    _ = sim_step_physics_with_audio(
        world, physics, audio, host.scratch_ptr, host.scratch_cap, dt, host.materials_published, host.builtin_pool,
        host.dispatch_jobs,
    )
    if host.service:
        var service = host.service.value()
        sim_bind_host_swarm_resource(world, gpu_telemetry_ptr)
        sim_bind_physics_resource(world, physics)
        sim_bind_hud_resource(world, host.hud, host.hud_width, host.hud_height)
        clock.refused = sim_tick_project_systems(world, audio, keys, dt, service.tick, host.dispatch_jobs) != 0
        for i in range(sim_drain_clips(world, audio, service.base, host.root.value())):
            if clock.failed_clip_count < CLIP_CAPACITY:
                clock.failed_clips[clock.failed_clip_count] = sim_clips(world).value()[].requests[i].path
                clock.failed_clip_count += 1
    sim_mark_synced_positions(world, physics)
    # Only frame 0 of a host marks the whole world as changed, for its renderer.
    _ = scene_step_simulation(world, dt, 1, host.dispatch_jobs, Bool(host.dispatch_jobs), host.animate_demo)
    scene_follow_camera(world)

    _ = skin_runtime_sync_ecs(world, skin)
    var crossed = Array[CrossedCue, SKIN_RUNTIME_MAX_SLOTS * 8](fill=CrossedCue(0, AnimCue(0, 0.0, 0, 0, 0.0)))
    for i in range(skin_cues_advance(cues, skin, dt, Span(crossed))):
        _act_on_cue(crossed[i], world, skin, audio, clock.ticks, gpu_telemetry_ptr)
    clock.ticks += 1
