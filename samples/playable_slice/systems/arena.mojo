"""Beacons to collect and the checkpoint pad. The scene places them, and a role names each one."""

from std.bit import count_trailing_zeros
from std.sys import size_of
from abi.host import AllocPagesFn, FreePagesFn
from audio import AUDIO_MAT_METAL
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import COL_SCALE_X, slab_col_f32
from ecs.world import ecs_get_pos_checked, ecs_register_resource, ecs_set_local_pos
from foley import FoleyKind
from gameplay import CheckpointTracker, CollectibleSet, RespawnPose, TriggerContacts, TriggerSystem
from math.vec import Vec3f
from scene.acoustic_material import AcousticMaterial, ecs_set_acoustic_material
from scene.gpu_slots import scene_resource
from scene.scene_refs import ecs_resolve_role, ecs_role_hash_bytes
from sim_runtime import CueQueue, sim_register_level_hull

from .effects import CHECKPOINT, PICKUP, emit_burst, emit_foley, emit_strike
from .motion import BEACONS, MOTION_RESOURCE_HASH, BeaconPose, SliceMotion

comptime ROLES: Array[StaticString, 4] = ["beacon_0", "beacon_1", "beacon_2", "checkpoint"]
comptime PAD: Int = 3  # Trigger ID of the checkpoint. The beacons come before it.
comptime BEACON_RADIUS: Float32 = 0.35
comptime PAD_SINK: Float32 = 0.06
comptime PAD_STRIKE: Float32 = 0.9  # m/s
comptime BEACON_SIZE: Float32 = 0.4  # As in build_scene.py.


struct SliceArena(Copyable, Movable):
    """Triggers of the room, one per entry of `ROLES`, and what the player has reached."""

    var triggers: TriggerSystem
    var contacts: TriggerContacts
    var beacons: CollectibleSet
    var checkpoints: CheckpointTracker
    var centers: Array[Vec3f, 4]
    var pad_hull_id: UInt32

    def __init__(out self, world: World, spawn: Vec3f):
        self.triggers = TriggerSystem()
        self.contacts = TriggerContacts.none()
        self.beacons = CollectibleSet()
        self.checkpoints = CheckpointTracker(RespawnPose(spawn, 0.0))
        self.centers = Array[Vec3f, 4](fill=Vec3f(0.0, 0.0, 0.0))
        self.pad_hull_id = 0
        for i in range(PAD + 1):
            var at = Vec3f(0.0, 0.0, 0.0)
            _ = ecs_get_pos_checked(world.raw(), _entity(world, i), at.x, at.y, at.z)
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
        if self.pad_hull_id == 0:
            var verts: Array[Vec3f, 8] = [
                Vec3f(-0.45, -0.06, -0.45), Vec3f(0.45, -0.06, -0.45),
                Vec3f(0.45, -0.06, 0.45), Vec3f(-0.45, -0.06, 0.45),
                Vec3f(-0.35, 0.06, -0.35), Vec3f(0.35, 0.06, -0.35),
                Vec3f(0.35, 0.06, 0.35), Vec3f(-0.35, 0.06, 0.35),
            ]
            self.pad_hull_id = sim_register_level_hull(world, verts.unsafe_ptr().as_imm(), 8)
            _ = verts[0]
            var pad_ent = _entity(world, PAD)
            if pad_ent != INVALID_ENTITY and world.raw().alloc_fn_addr != 0 and world.raw().free_fn_addr != 0:
                var a_addr = world.raw().alloc_fn_addr
                var f_addr = world.raw().free_fn_addr
                var alloc_fn = Pointer(to=a_addr).unsafe_bitcast[AllocPagesFn]()[]
                var free_fn = Pointer(to=f_addr).unsafe_bitcast[FreePagesFn]()[]
                _ = ecs_set_acoustic_material(world, alloc_fn, free_fn, pad_ent, AcousticMaterial.metal())
        if not scene_resource[SliceMotion](world, MOTION_RESOURCE_HASH):
            _ = ecs_register_resource(world.raw_mut(), MOTION_RESOURCE_HASH, size_of[SliceMotion](), 32)
            scene_resource[SliceMotion](world, MOTION_RESOURCE_HASH).value()[] = SliceMotion()
        ref motion = scene_resource[SliceMotion](world, MOTION_RESOURCE_HASH).value()[]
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
            if entity == INVALID_ENTITY:  # Collected before, or deleted in Workbench during Play.
                continue
            if poses[i].size > 0.0:
                _set_size(world, entity, BEACON_SIZE * poses[i].size)
                ecs_set_local_pos(world.raw_mut(), entity, self.centers[i].x, self.centers[i].y + poses[i].lift, self.centers[i].z)
            else:
                _ = world.despawn(Entity.from_raw(entity))
        var pad = self.centers[PAD]
        var pad_entity = _entity(world, PAD)
        if pad_entity != INVALID_ENTITY:
            ecs_set_local_pos(world.raw_mut(), pad_entity, pad.x, pad.y - (PAD_SINK if self.checkpoints.active else 0.0), pad.z)
        return flashes


def _set_size(mut world: World, entity: UInt64, size: Float32):
    """Writes the three scale columns. The `ecs_set_local_pos` that follows marks the row for the renderer."""
    var record = world.raw().entities()[unsafe_offset=Int(entity_index(entity))]
    for axis in range(3):
        slab_col_f32(record.slab_ptr, COL_SCALE_X + axis)[unsafe_offset=Int(record.row_in_slab)] = size


def _entity(world: World, trigger: Int) -> UInt64:
    var role = materialize[ROLES]()[trigger]
    return ecs_resolve_role(world, ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length()))
