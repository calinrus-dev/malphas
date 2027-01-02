"""The clock of a running game and its tick of 1/60 s, the same for Workbench Play and the Player."""

from abi.host import FrameState, GpuTelemetry, ParticleEmitter, host_emit_particles
from anim_runtime.skin_cues import AnimCue, CueKind, skin_cues_step
from anim_runtime.skin_instances import skin_runtime_posed, skin_runtime_sync_ecs
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_POSES, SkinRuntime, skin_runtime_fsm_trigger, skin_runtime_get_slot, skin_runtime_rewind,
)
from audio import MUSIC_PATH_BYTES, MalphasAudioWorld, audio_play_foley, foley_kind_from_u32
from ecs import Entity, World
from ecs.types import DispatchJobsFn
from ecs.world import ecs_get_telemetry
from input import MAX_INPUT_ACTIONS, InputActionMap, RawInputEvent
from math.vec import Vec3f
from physics import PhysicsWorld
from renderer.planner import rhi_keep_poses
from renderer.pose_blend import PoseBlend
from scene.scene_animation import SCENE_CUE_CAPACITY
from scene.scene_camera import scene_follow_camera
from scene.scene_runtime import scene_step_simulation
from scene.scene_state import scene_sim_running
from sim_runtime.clip_resource import CLIP_CAPACITY, sim_clips, sim_drain_clips
from sim_runtime.crossed_cue_resource import CrossedCue, sim_clear_crossed_cues, sim_push_crossed_cue
from sim_runtime.hud_resource import HudBuffer, sim_bind_hud_resource
from sim_runtime.input_resource import sim_take_input
from sim_runtime.physics_resource import sim_bind_physics_resource
from sim_runtime.project_manifest import ProjectIo
from sim_runtime.project_runtime import (
    sim_bind_host_swarm_resource, sim_mark_synced_positions, sim_step_physics_with_audio, sim_tick_project_systems,
)
from sim_runtime.ragdoll import sim_drain_handovers, sim_sync_ragdolls
from sim_runtime.scene_request import sim_quit_requested, sim_save_requested, sim_scene_requested
from sim_runtime.session_tape import TAPE_DROP, TAPE_VIEW, SessionTape, TapeMode
from sim_runtime.settings import sim_bind_settings

comptime FIXED_DT: Float32 = 1.0 / 60.0
comptime MAX_FRAME_SECONDS: Float32 = 0.25
comptime DISPLAY_SLACK: Float32 = 0.002  # The frame times of a display vary by less
comptime DISPLAY_PULL: Float64 = 0.0001  # Per frame, 0.6 % of a tick


struct ClipPath(Copyable, Movable):
    """A copy of the UTF-8 path of a sound. A path longer than any that a host opens is cut between two characters."""

    var _bytes: Array[UInt8, MUSIC_PATH_BYTES]
    var _count: Int

    def __init__(out self, path: StringSpan = ""):
        var source = path.as_bytes()
        self._bytes = Array[UInt8, MUSIC_PATH_BYTES](fill=0)
        self._count = min(len(source), MUSIC_PATH_BYTES)
        while self._count < len(source) and source[self._count] & 0xC0 == 0x80:
            self._count -= 1
        for i in range(self._count):
            self._bytes[i] = source[i]

    def view(ref self) -> StringSpan[origin_of(self._bytes)]:
        return StringSpan(unsafe_from_utf8=Span(self._bytes)[0:self._count])


struct SimClock(Movable):
    """The ticks of a game, the poses of the last two, and what they leave for the input map and the log of the host."""

    var scene: SIMD[DType.uint8, 32]  # Name of the running scene, for a saved game. Empty without a project
    var ticks: UInt64  # Since the scene started. A saved game brings its own
    var awaiting_first_tick: Bool  # No tick has run in this world yet, also when a saved game brought `ticks`
    var rewind_poses: Bool  # The next tick starts the poses anew: a frame drawn before it must not start a crossfade
    var debt: Float64  # Frame time minus tick time: from -FIXED_DT to 0 after a frame, give or take DISPLAY_SLACK
    var blend: PoseBlend  # The host calls `reserve` before the first tick
    var keys_read: Bool  # A tick has read the input map since the last `open_input`
    var keys_held: UInt32  # `action_down_mask` that the last tick saw
    var keys_bound: Bool  # The project has called `sim_bind_input`, so R is its own. Also in the next scene
    var refused: Bool  # The project library was built with other shared types. The host logs it once
    var told_full: Bool  # `sim_world_full` has told the host in this scene
    var failed_clips: Array[ClipPath, CLIP_CAPACITY]  # Copies, because a later tick of the frame can reuse the text
    var failed_clip_count: Int

    def __init__(out self):
        self.scene = SIMD[DType.uint8, 32](0)
        self.ticks = 0
        self.awaiting_first_tick = True
        self.rewind_poses = True
        self.debt = 0.0
        self.blend = PoseBlend()
        self.keys_read = False
        self.keys_held = 0
        self.keys_bound = False
        self.refused = False
        self.told_full = False
        self.failed_clips = Array[ClipPath, CLIP_CAPACITY](fill=ClipPath())
        self.failed_clip_count = 0

    def alpha(self) -> Float32:
        """Where the frame lies in the last tick, from 0 to 1."""
        return Float32(min(max(1.0 + self.debt / Float64(FIXED_DT), 0.0), 1.0))

    def restart(mut self):
        """As a new clock, except for the scene and the pages of `blend`."""
        var pages = self.blend.entries; var scene = self.scene
        self = Self()
        self.scene = scene
        self.blend.entries = pages
        self.blend.forget()

    def enter_scene(mut self, mut keys: InputActionMap, scene: SIMD[DType.uint8, 32]):
        """Tick 0 of another world, with the keys that are down but no buffered press."""
        for action in range(MAX_INPUT_ACTIONS): _ = keys.consume_buffered(action)
        self.scene = scene
        self.ticks = 0
        self.awaiting_first_tick = True
        self.rewind_poses = True
        self.told_full = False
        self.debt = 0.0
        self.blend.forget()

    def open_input(mut self, mut keys: InputActionMap, modifiers: UInt32):
        """Before the events of a frame. What no tick has read yet stays in the map."""
        if self.keys_read:
            keys.begin_frame(FIXED_DT, modifiers)
            self.keys_read = False
        keys.modifiers = modifiers

    def drop_input(mut self, mut keys: InputActionMap):
        """Forgets what no tick has read, and releases for the next tick what the last one saw held."""
        keys.begin_frame(FIXED_DT if self.keys_read else Float32(0.0), keys.modifiers)
        keys.release_all()
        keys.action_edge_released_mask = self.keys_held
        self.keys_read = False


comptime WORLD_FULL: StaticString = "The scene is full: 65,535 entities. New ones are not created"


def sim_world_full(world: World, mut clock: SimClock) -> Bool:
    """Whether the world has no slot for another entity. True once per scene, so that the host logs `WORLD_FULL` once."""
    if clock.told_full or world.entity_count() + 1 < Int(world.raw().max_entities):  # Slot 0 holds none
        return False
    clock.told_full = True
    return True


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
    var hud_x: UInt32  # Where the HUD starts in the window
    var hud_y: UInt32
    var hud_pointer: Bool  # The pointer is for the game and not for a panel of the host
    var materials_published: Bool
    var builtin_pool: Bool
    var animate_demo: Bool
    var dispatch_jobs: Optional[DispatchJobsFn]


def _act_on_cue(
    cue: AnimCue, pose: Int, mut world: World, mut skin: SkinRuntime, mut audio: MalphasAudioWorld, tick: UInt64,
    gpu_telemetry_ptr: UInt64,
):
    """Acts where the object with the pose stands. Payload 0 is a plain footstep."""
    var owner = skin_runtime_get_slot(skin, pose).owner
    var place = ecs_get_telemetry(world.raw(), owner)
    var at = Vec3f(place.world_x, place.world_y, place.world_z)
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
        case CueKind.gameplay:  # Trigger of the state machine of the pose
            skin_runtime_fsm_trigger(skin, pose, cue.payload_u32)
        case CueKind.custom:  # For the systems of the project, in the next tick
            sim_push_crossed_cue(world, CrossedCue(Entity.from_raw(owner), cue))


def sim_sync_skins(mut world: World, mut skin: SkinRuntime, mut blend: PoseBlend, take_triggers: Bool = True):
    """Gives the animated entities their poses, and `blend` the meshes that show them."""
    sim_drain_handovers(world, skin)
    _ = skin_runtime_sync_ecs(world, skin, take_triggers)
    blend.posed = skin_runtime_posed(skin)
    blend.posed_first = skin.first_mesh


def sim_sync_skins(
    mut world: World, mut skin: SkinRuntime, mut blend: PoseBlend, physics: PhysicsWorld, take_triggers: Bool = True
):
    """As above, and gives the bones of ragdolls to their bodies. Once per tick, as it keeps the bodies of the last one."""
    sim_sync_skins(world, skin, blend, take_triggers=take_triggers)
    sim_sync_ragdolls(world, physics, skin)


@no_inline
def sim_tick(
    mut world: World, mut physics: PhysicsWorld, mut audio: MalphasAudioWorld, mut skin: SkinRuntime,
    keys: InputActionMap, mut clock: SimClock, gpu_telemetry_ptr: UInt64, host: SimHost,
):
    """Physics, the project, the hierarchy and the skins, without anything of the rendered frame. With the project first,
    the solver would overwrite a `set_position` of the same tick."""
    _ = sim_step_physics_with_audio(
        world, physics, audio, host.scratch_ptr, host.scratch_cap, FIXED_DT, host.materials_published, host.builtin_pool,
        host.dispatch_jobs,
    )
    if host.service:
        var service = host.service.value()
        sim_bind_host_swarm_resource(world, gpu_telemetry_ptr)
        sim_bind_physics_resource(world, physics)
        sim_bind_settings(world, service.base)
        sim_bind_hud_resource(
            world, host.hud, host.hud_width, host.hud_height, host.hud_x, host.hud_y, host.hud_pointer, keys,
        )
        clock.refused = sim_tick_project_systems(world, audio, keys, FIXED_DT, service.tick, host.dispatch_jobs) != 0
        for i in range(sim_drain_clips(world, audio, service.base, host.root.value())):
            if clock.failed_clip_count < CLIP_CAPACITY:
                clock.failed_clips[clock.failed_clip_count] = ClipPath(sim_clips(world).value()[].requests[i].path)
                clock.failed_clip_count += 1
    sim_mark_synced_positions(world, physics)
    # Only frame 0 of a host marks the whole world as changed, for its renderer.
    _ = scene_step_simulation(world, FIXED_DT, 1, host.dispatch_jobs, Bool(host.dispatch_jobs), host.animate_demo)
    scene_follow_camera(world)

    if clock.rewind_poses: skin_runtime_rewind(skin, driven_only=True)
    clock.rewind_poses = False
    sim_sync_skins(world, skin, clock.blend, physics)
    sim_clear_crossed_cues(world)
    var crossed = Array[AnimCue, 2 * SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    for pose in range(SKIN_RUNTIME_POSES):
        for i in range(skin_cues_step(world, skin, pose, FIXED_DT, Span(crossed))):
            _act_on_cue(crossed[i], pose, world, skin, audio, clock.ticks, gpu_telemetry_ptr)
    clock.ticks += 1
    clock.awaiting_first_tick = False
    rhi_keep_poses(world, clock.blend)


def _tape_input(mut tape: SessionTape, mut keys: InputActionMap, mut clock: SimClock, mut host: SimHost):
    """Records the HUD of the host for the next tick, or replays the input and the HUD of that tick in their order."""
    if tape.mode == TapeMode.recording:
        var size = host.hud_width | host.hud_height << 16
        tape.see(RawInputEvent(TAPE_VIEW | UInt32(host.hud_pointer), size, Float32(host.hud_x), Float32(host.hud_y)))
    if tape.mode != TapeMode.replaying: return
    var next = tape.next_input()
    while next:
        var event = next.value().event
        if event.kind == TAPE_DROP:
            clock.drop_input(keys)
        else:
            clock.open_input(keys, next.value().modifiers)
            keys.push_event(event.kind, event.code, event.x, event.y)
        next = tape.next_input()
    host.hud_width = tape.view.code & 0xFFFF; host.hud_height = tape.view.code >> 16
    host.hud_x = UInt32(tape.view.x); host.hud_y = UInt32(tape.view.y)
    host.hud_pointer = tape.view.kind & 1 != 0


def sim_step_frame(
    mut world: World, mut physics: PhysicsWorld, mut audio: MalphasAudioWorld, mut skin: SkinRuntime,
    mut keys: InputActionMap, mut clock: SimClock, mut tape: SessionTape, frame: FrameState, host: SimHost, seconds: Float32,
) -> Int:
    """Runs ticks until the game has caught up with a frame of `seconds`, or a replay ends, and returns how many."""
    var game = host.copy()
    if scene_sim_running(world) == 0:
        clock.debt = 0.0
        clock.drop_input(keys)
        return 0
    guard seconds > 0.0 else:  # NaN too
        return 0
    var time = min(seconds, MAX_FRAME_SECONDS)
    clock.debt = min(clock.debt + Float64(time), 2.0 * Float64(MAX_FRAME_SECONDS))  # A save per tick runs one per frame
    # A frame within the slack of a whole number of ticks runs that number, so that jitter does not repeat or skip one.
    var whole = Int(time / FIXED_DT + 0.5)
    var slack = DISPLAY_SLACK if whole > 0 and abs(time - Float32(whole) * FIXED_DT) < DISPLAY_SLACK else Float32(0.0)
    var ticks = 0
    while scene_sim_running(world) != 0 and clock.debt > Float64(-slack if ticks < whole else slack):
        _tape_input(tape, keys, clock, game)
        if clock.keys_read:
            keys.begin_frame(FIXED_DT, keys.modifiers)
        keys.evaluate(FIXED_DT)
        sim_tick(world, physics, audio, skin, keys, clock, frame.gpu_telemetry_ptr, game)
        if sim_take_input(world, keys): clock.keys_bound = True
        clock.keys_read = True
        clock.keys_held = keys.action_down_mask
        clock.debt -= Float64(FIXED_DT)
        ticks += 1
        if not tape.end_tick(world, physics, skin, clock.ticks): break
        if sim_scene_requested(world) or sim_quit_requested(world) or sim_save_requested(world)[0] != 0:  # The host acts first.
            break
    if scene_sim_running(world) == 0:  # The last tick stopped it
        clock.debt = 0.0
    elif slack > 0.0:
        clock.debt -= min(max(clock.debt, -DISPLAY_PULL), DISPLAY_PULL)
    return ticks
