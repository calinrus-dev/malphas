"""Beacons to collect and the checkpoint pad. The scene places them, and a role names each one."""

from std.bit import count_trailing_zeros
from audio import AUDIO_MAT_METAL
from ecs import Entity, World
from foley import FoleyKind
from gameplay import CheckpointTracker, CollectibleSet, RespawnPose, TriggerContacts, TriggerSystem
from math.vec import Vec3f
from scene.acoustic_material import AcousticMaterial
from sim_runtime import CueQueue, find_role, get_position, set_position, set_scale

from .effects import CHECKPOINT, PICKUP, emit_burst, emit_foley, emit_strike
from .motion import BEACONS, BeaconPose, SliceMotion

comptime ROLES: Array[StaticString, 4] = ["beacon_0", "beacon_1", "beacon_2", "checkpoint"]
comptime PAD: Int = 3  # Trigger ID of the checkpoint. The beacons come before it.
comptime BEACON_RADIUS: Float32 = 0.35
comptime PAD_SINK: Float32 = 0.06
comptime PAD_STRIKE: Float32 = 0.9  # m/s
comptime BEACON_SIZE: Float32 = 0.4  # As in build_scene.py.


struct SliceArena(Movable):
    """Triggers of the room, one per entry of `ROLES`, and what the player has reached."""

    var triggers: TriggerSystem
    var contacts: TriggerContacts
    var beacons: CollectibleSet
    var checkpoints: CheckpointTracker
    var centers: Array[Vec3f, 4]

    def __init__(out self, world: World, spawn: Vec3f):
        self.triggers = TriggerSystem()
        self.contacts = TriggerContacts.none()
        self.beacons = CollectibleSet()
        self.checkpoints = CheckpointTracker(RespawnPose(spawn, 0.0))
        self.centers = Array[Vec3f, 4](fill=Vec3f(0.0, 0.0, 0.0))
        for i in range(PAD + 1):
            var at = get_position(world, _entity(world, i)).or_else(Vec3f(0.0, 0.0, 0.0))
            self.centers[i] = at
            if i == PAD:
                _ = self.triggers.add_box(at + Vec3f(0.0, 1.0, 0.0), Vec3f(0.35, 1.0, 0.35))
                self.checkpoints.add(i, RespawnPose(at + Vec3f(0.0, 1.4, 0.0), 0.0))
            else:
                _ = self.triggers.add_sphere(at, BEACON_RADIUS)
                self.beacons.add(i)

    def touch(mut self, position: Vec3f, radius: Float32, swarm: UInt64, mut cues: CueQueue) -> Bool:
        """Moves the player to `position` and returns whether it collected a beacon or reached the checkpoint."""
        self.triggers.update(self.contacts, position, radius)
        var fresh = self.beacons.collect(self.contacts.entered)
        var reached = self.checkpoints.visit(self.contacts.entered)
        var changed = fresh != 0 or reached
        while fresh != 0:
            var beacon = Int(count_trailing_zeros(fresh))
            emit_burst(swarm, PICKUP, self.centers[beacon], 0.0)
            emit_foley(cues, FoleyKind.pickup_chime, self.centers[beacon], 0.8, UInt32(beacon))
            fresh &= fresh - 1
        if reached:
            emit_burst(swarm, CHECKPOINT, self.centers[PAD], 0.0)
            emit_strike(cues, "pad", AUDIO_MAT_METAL, self.centers[PAD], PAD_STRIKE)
        return changed

    def show(mut self, mut world: World, respawned: Bool, dt: Float32) -> Tuple[Float32, Float32]:
        """Moves the beacons with their tweens, removes the collected ones and sinks the pad once it is active.

        Returns how strongly the HUD flashes for the score and for a respawn."""
        if not world.resource[SliceMotion]():
            if not world.insert_resource(SliceMotion()): return (0.0, 0.0)  # The host logs it. The beacons stand still
            _ = world.insert(_entity(world, PAD), AcousticMaterial.metal())
        ref motion = world.resource_mut[SliceMotion]().value().get()
        var poses = Array[BeaconPose, BEACONS](fill=BeaconPose(0.0, 0.0))
        for i in range(BEACONS):
            if self.beacons.is_collected(i):
                motion.collect(i)
        if respawned:
            motion.respawn()
        motion.pool.tick(dt)
        for i in range(BEACONS):
            poses[i] = motion.beacon(i)
        var flashes = (motion.flash(motion.score_flash), motion.flash(motion.respawn_flash))

        for i in range(BEACONS):
            var entity = _entity(world, i)
            if not entity.is_valid():  # Collected before, or deleted in Workbench during Play.
                continue
            if poses[i].size > 0.0:
                set_scale(world, entity, Vec3f(1.0, 1.0, 1.0) * (BEACON_SIZE * poses[i].size))
                set_position(world, entity, self.centers[i] + Vec3f(0.0, poses[i].lift, 0.0))
            else:
                _ = world.despawn(entity)
        var sink = PAD_SINK if self.checkpoints.active else Float32(0.0)
        set_position(world, _entity(world, PAD), self.centers[PAD] - Vec3f(0.0, sink, 0.0))
        return flashes


def _entity(world: World, trigger: Int) -> Entity:
    return find_role(world, materialize[ROLES]()[trigger]).or_else(Entity.INVALID)
