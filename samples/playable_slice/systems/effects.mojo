"""Particle bursts and sounds of the slice, both queued for the host."""

from abi.host import ParticleEmitter
from ecs import World
from foley import FoleyKind
from math.vec import Vec3f
from sim_runtime import sim_cues, sim_emit_particles


@fieldwise_init
struct Burst(TrivialRegisterPassable):
    """Look of one effect. Speeds and lengths are in meters and seconds, and the color is linear HDR radiance."""

    var name: StaticString
    var color: Vec3f
    var count: UInt32
    var speed: Float32
    var spread: Float32  # 0 = straight up, 1 = every direction
    var size: Float32
    var lifetime: Float32
    var gravity: Float32


comptime FOOTSTEP = Burst("footstep", Vec3f(0.9, 0.75, 0.55), 60, 1.1, 0.75, 0.018, 0.5, 3.0)
comptime TAKEOFF = Burst("takeoff", Vec3f(0.8, 0.9, 1.2), 250, 2.2, 0.85, 0.02, 0.6, 4.0)
comptime LANDING = Burst("landing", Vec3f(1.2, 0.9, 0.6), 500, 2.8, 0.85, 0.022, 0.8, 6.0)
comptime PICKUP = Burst("pickup", Vec3f(5.0, 0.3, 4.0), 1500, 3.5, 1.0, 0.03, 1.8, 2.0)
comptime CHECKPOINT = Burst("checkpoint", Vec3f(0.3, 4.0, 0.8), 900, 3.2, 0.35, 0.025, 1.4, 1.5)


def emit_burst(world: World, burst: Burst, at: Vec3f, floor_y: Float32):
    """Queues `burst` for the next frame, and prints a line once the host takes it."""
    var emitter = ParticleEmitter(
        at.x, at.y, at.z, 0.2, 0.0, 1.0, 0.0, burst.speed, burst.color.x, burst.color.y, burst.color.z, burst.size,
        burst.spread, burst.lifetime, burst.gravity, 1.2, 0.4, floor_y, 0.02, burst.count,
    )
    if sim_emit_particles(world, emitter):
        print("BURST", burst.name, burst.count, at.x, at.y, at.z, flush=True)


def emit_foley(mut world: World, kind: FoleyKind, at: Vec3f, intensity: Float32, seed: UInt32 = 0):
    """Queues a one-shot at up to full intensity, and prints a line once the queue takes it."""
    var level = min(intensity, Float32(1.0))
    if sim_cues(world).value()[].play_foley(kind, at, level, seed):
        print("CUE", _foley_name(kind), level, at.x, at.y, at.z, flush=True)


def emit_strike(mut world: World, name: StaticString, material: Int32, at: Vec3f, speed: Float32):
    """Queues a strike on an `AUDIO_MAT_*` material, and prints a line once the queue takes it."""
    if sim_cues(world).value()[].strike(material, at, speed):
        print("CUE", name, speed, at.x, at.y, at.z, flush=True)


def _foley_name(kind: FoleyKind) -> StaticString:
    match kind:
        case FoleyKind.footstep: return "footstep"
        case FoleyKind.jump: return "jump"
        case FoleyKind.land: return "land"
        case FoleyKind.wall_thud: return "wall_thud"
        case FoleyKind.pickup_chime: return "pickup_chime"
