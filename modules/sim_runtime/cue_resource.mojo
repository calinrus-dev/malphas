"""Sounds that a project system asks for, as an ECS resource. The host plays them after the tick."""

from std.sys import size_of
from ecs import World
from ecs.world import EcsWorld, ecs_register_resource
from foley import FoleyKind
from math.vec import Vec3f
from scene.gpu_slots import scene_resource

comptime RESOURCE_CUES_HASH: UInt64 = 0x4D4C504853435545  # "MLPHSCUE"
comptime CUE_CAPACITY: Int = 32


@fieldwise_init
struct SoundCue(TrivialRegisterPassable):
    """32 bytes: a foley one-shot, or a strike on the modal bank of a material when `material` is not negative."""

    var x: Float32
    var y: Float32
    var z: Float32
    var level: Float32
    """Intensity of a one-shot from 0 to 1, or speed of a strike in m/s."""
    var occlusion: Float32
    var seed: UInt32
    var kind: FoleyKind
    var material: Int32

    comptime SILENT: Self = Self(0.0, 0.0, 0.0, 0.0, 0.0, 0, FoleyKind.footstep, -1)


struct CueQueue(Copyable, Movable):
    """Sounds of one tick, in order. One that does not fit is lost."""

    var count: Int
    var cues: Array[SoundCue, CUE_CAPACITY]

    def __init__(out self):
        comptime assert size_of[SoundCue]() == 32, "SoundCue must be 32 bytes"
        self.count = 0
        self.cues = Array[SoundCue, CUE_CAPACITY](fill=SoundCue.SILENT)

    def play_foley(
        mut self, kind: FoleyKind, at: Vec3f, intensity: Float32 = 1.0, seed: UInt32 = 0, occlusion: Float32 = 0.0
    ) -> Bool:
        """Takes the arguments of `audio_play_foley`. Returns False when the queue is full."""
        return self._push(SoundCue(at.x, at.y, at.z, intensity, occlusion, seed, kind, -1))

    def strike(mut self, material: Int32, at: Vec3f, speed: Float32) -> Bool:
        """Strikes an `AUDIO_MAT_*` material at `speed` in m/s. Returns False when the queue is full."""
        return self._push(SoundCue(at.x, at.y, at.z, speed, 0.0, 0, FoleyKind.footstep, material))

    def _push(mut self, cue: SoundCue) -> Bool:
        if self.count >= CUE_CAPACITY:
            return False
        self.cues[self.count] = cue
        self.count += 1
        return True


def sim_bind_cue_resource(mut ecs: EcsWorld):
    """Publishes an empty queue. `sim_tick_project_systems` binds it before each tick and plays it after."""
    if not sim_cues(ecs):
        _ = ecs_register_resource(ecs, RESOURCE_CUES_HASH, size_of[CueQueue]())
        sim_cues(ecs).value()[] = CueQueue()
    sim_cues(ecs).value()[].count = 0


def sim_cues(ref world: EcsWorld) -> Optional[Pointer[CueQueue, origin_of(world)]]:
    """The queue to push sounds into during a project tick. None before the first one."""
    return scene_resource[CueQueue](world, RESOURCE_CUES_HASH)


def sim_cues(ref world: World) -> Optional[Pointer[CueQueue, origin_of(world)]]:
    var p = scene_resource[CueQueue](world._raw, RESOURCE_CUES_HASH)
    if not p:
        return None
    return p.value().unsafe_origin_cast[origin_of(world)]()
