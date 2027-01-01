"""The state of the engine that the ECS snapshot of a saved game lacks: one optional record `malphas.*` for each part."""

from std.benchmark import keep
from std.math import isfinite
from std.sys import size_of
from abi.host import HostRenderTable
from anim_runtime.skin_cues import AnimCue
from anim_runtime.skin_runtime import SkinRuntime
from anim_runtime.skin_state import SAVED_POSE_BYTES, skin_state_count, skin_state_load, skin_state_save
from ecs import Entity, StateReader, StateWriter, World
from ecs.archetype import entity_index
from ecs.planar_meta import saved_name_hash
from ecs.saved_state import SavedRecord
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_get_planar_fast, ecs_has_component
from ecs.world_storage import ecs_restore_free_list
from math.vec import Vec3f
from physics import BODY_FLAG_ALIVE, SHAPE_HULL, PhysicsJointBank, PhysicsWorld
from physics.saved_state import (
    PhysicsStateHeader, physics_state_bytes, physics_state_check, physics_state_entities, physics_state_load, physics_state_save,
)
from scene.scene_components import LevelColliderRef
from sim_runtime.crossed_cue_resource import (
    CROSSED_CUE_CAPACITY, CrossedCue, sim_bind_crossed_cues, sim_crossed_cues, sim_push_crossed_cue,
)
from sim_runtime.frame_step import SimClock
from sim_runtime.joint_resource import _ensure_joints, _scene_joints
from sim_runtime.level_colliders import sim_bind_mesh_host, sim_level_scale, sim_level_shape, sim_take_mesh_collider
from sim_runtime.motion_resource import MOTION_CAPACITY, BodyMotion, MotionKind, MotionQueue, sim_bind_motion_resource, sim_motions
from sim_runtime.project_runtime import _BodyIds, _sim_body_desc, sim_build_physics
from sim_runtime.scene_ids import LogText
from vfs.vfs import MSCENE_STATE_HEADER_BYTES

comptime _LAYOUT: UInt32 = 1
comptime _MOTION_BYTES: Int = 24
comptime _SHAPE_BYTES: Int = 16
comptime _CUE_BYTES: Int = 40
comptime _CLOCK: StaticString = "malphas.clock"
comptime _ENTITIES: StaticString = "malphas.entities"
comptime _PHYSICS: StaticString = "malphas.physics"
comptime _MOTIONS: StaticString = "malphas.motions"
comptime _CUES: StaticString = "malphas.cues"
comptime _SKINS: StaticString = "malphas.skins"


def _begin(mut data: StateWriter, name: StaticString, size: Int):
    """Starts a record of `size` bytes with its layout."""
    var start = data.size
    data.write_bytes(name.as_bytes())
    while data.size < start + 32: data.write(UInt8(0))
    data.write(UInt32(size)); data.write(UInt32(0)); data.write(_LAYOUT)


def _has_geometry(physics: PhysicsWorld, b: Int) -> Bool:
    """Whether a body has the shape of a hull or a mesh, at an address of this process."""
    var alive = physics.u32_col(physics.off_flags)[unsafe_offset=b] & BODY_FLAG_ALIVE != 0
    return alive and physics.u32_col(physics.off_shape)[unsafe_offset=b] >= SHAPE_HULL


def _save_physics(world: World, physics: PhysicsWorld, mut data: StateWriter):
    """The world of the bodies, then the entity of each joint and the scale of each hull and mesh."""
    var none = PhysicsJointBank.empty(); var bank = Pointer(to=none).unsafe_origin_cast[MutUntrackedOrigin]()
    var joints = _scene_joints(world)
    if joints: bank = Pointer(to=joints.value()[].bank)
    var bytes = physics_state_bytes(physics, bank[]); var shapes = 0
    for b in range(physics.high_water): shapes += Int(_has_geometry(physics, b))
    _begin(data, _PHYSICS, 8 + bytes + 8 * bank[].joint_count + _SHAPE_BYTES * shapes)
    data.write(UInt32(shapes))
    if data.size + bytes <= data.capacity: physics_state_save(physics, bank[], data.place.unsafe_offset(data.size))
    data.size += bytes
    for k in range(bank[].joint_count): data.write(joints.value()[].owners[unsafe_offset=k])
    for b in range(physics.high_water):
        if not _has_geometry(physics, b): continue
        data.write(UInt32(b)); data.write(sim_level_scale(world, physics.u64_col(physics.off_hull)[unsafe_offset=b]))
    data.pad(8)
    keep(none)


def sim_save_engine_state(
    world: World, physics: PhysicsWorld, skin: SkinRuntime, clock: SimClock, mut data: StateWriter
) -> UInt32:
    """Writes the records and returns how many. An empty list has none."""
    var count = UInt32(1)
    _begin(data, _CLOCK, 16)
    data.write(UInt32(0)); data.write(clock.ticks)

    ref raw = world.raw()
    if raw.free_count != 0:
        var bytes = 4 * Int(raw.free_count)
        _begin(data, _ENTITIES, 16 + bytes)
        data.write(raw.next_entity_index); data.write(raw.free_count); data.write(UInt32(0))
        data.write_bytes(Span(unsafe_ptr=raw.free_list().unsafe_bitcast[UInt8](), length=bytes))
        data.pad(8)
        count += 1

    if physics.storage_ptr != 0:
        _save_physics(world, physics, data)
        count += 1

    var queue = sim_motions(world)
    var motions = queue.value()[].count if queue else 0
    if motions != 0:
        _begin(data, _MOTIONS, 8 + motions * _MOTION_BYTES)
        data.write(UInt32(motions))
        for i in range(motions):
            var motion = queue.value()[].motions[i]
            data.write(motion.entity)
            data.write(motion.x); data.write(motion.y); data.write(motion.z)
            data.write(UInt32(Int(motion.kind == MotionKind.velocity)))
        count += 1

    var cues = sim_crossed_cues(world)
    if len(cues) != 0:
        _begin(data, _CUES, 8 + len(cues) * _CUE_BYTES)
        data.write(UInt32(len(cues)))
        for i in range(len(cues)):
            var cue = cues[i].cue
            data.write(cues[i].entity.raw()); data.write(cue.tag_hash); data.write(cue.time_s); data.write(cue.kind)
            data.write(cue.payload_u32); data.write(cue.payload_f32); data.write(cue.clip); data.write(UInt32(0))
        count += 1

    var poses = skin_state_count(skin)
    if poses != 0:
        _begin(data, _SKINS, 8 + poses * SAVED_POSE_BYTES)
        data.write(UInt32(poses))
        skin_state_save(skin, data)
        count += 1
    return count


def _find(section: Pointer[UInt8, MutUntrackedOrigin], name: StaticString) -> Optional[StateReader]:
    """The bytes of the first record with that name. The loader of the file has checked the sizes."""
    var place = section.unsafe_offset(MSCENE_STATE_HEADER_BYTES)
    for _ in range(section.unsafe_bitcast[UInt32]()[unsafe_offset=3]):
        var size = Int(place.unsafe_bitcast[SavedRecord]()[].size)
        var bytes = place.unsafe_offset(size_of[SavedRecord]())
        if saved_name_hash(Span(unsafe_ptr=place, length=32)) == saved_name_hash(name.as_bytes()): return StateReader(bytes, size, True)
        place = bytes.unsafe_offset((size + 7) // 8 * 8)
    return None


def _load_clock(mut data: StateReader, mut clock: SimClock) -> Bool:
    var reserved = data.read[UInt32](); var ticks = data.read[UInt64]()
    if not data.ok or data.remaining != 0 or reserved != 0: return False
    clock.ticks = ticks
    return True


def _load_entities(mut data: StateReader, mut world: World) -> Bool:
    var next = data.read[UInt32](); var count = Int(data.read[UInt32]()); var reserved = data.read[UInt32]()
    if not data.ok or data.remaining != 4 * count or reserved != 0 or next != world.raw().next_entity_index: return False
    return ecs_restore_free_list(world.raw_mut(), Span(unsafe_ptr=data.place.unsafe_bitcast[UInt32](), length=count))


def _load_physics(
    mut data: StateReader, mut world: World, mut physics: PhysicsWorld, alloc_fn: AllocPagesFn, mut no_memory: Bool
) -> Bool:
    """Fills the empty `physics` and the joints of `world`. False also with `no_memory`, and may then leave joints behind."""
    var shapes = data.read[UInt32](); var slots = Int(world.raw().max_entities); var place = data.place
    var bytes = physics_state_check(place, data.remaining, max(slots + 64, 256), slots) if data.ok else 0
    if bytes == 0: return False
    var head = place.unsafe_bitcast[PhysicsStateHeader]()[]; var joints = Int(head.joints)
    if shapes > head.rows or data.remaining != bytes + 8 * joints + _SHAPE_BYTES * Int(shapes): return False
    for entity in physics_state_entities(place):
        if Int(entity_index(entity)) >= slots: return False
    data.place = place.unsafe_offset(bytes); data.remaining -= bytes
    var ahead = StateReader(data.place, data.remaining, True)
    for _ in range(joints):
        if Int(entity_index(ahead.read[UInt64]())) >= slots: return False
    for _ in range(shapes):
        var b = ahead.read[UInt32](); var scale = ahead.read[Vec3f]()
        if b >= head.rows or not isfinite(scale.x + scale.y + scale.z): return False

    var none = PhysicsJointBank.empty(); var bank = Pointer(to=none).unsafe_origin_cast[MutUntrackedOrigin]()
    if joints != 0:
        var made = _ensure_joints(world, joints)
        if not made:
            no_memory = True
            return False
        bank = Pointer(to=made.value()[].bank)
        for k in range(joints): made.value()[].give(k, data.read[UInt64]())
    if not physics_state_load(physics, bank[], place, alloc_fn):
        no_memory = True
        return False
    keep(none)

    # A body without its geometry here has address 0, and the next tick replaces it before the step.
    var ids = _BodyIds.of(world)
    for _ in range(shapes):
        var b = Int(data.read[UInt32]()); var scale = data.read[Vec3f]()
        var entity = physics.u64_col(physics.off_entity)[unsafe_offset=b]
        var desc = _sim_body_desc(world, Int(entity_index(entity)), ids)
        if not _has_geometry(physics, b) or not desc or desc.value().user_entity_id != entity: continue
        desc.value().half_extents = scale * 0.5
        # Only that of an imported mesh has an id in this session: the project registers its own in the first tick.
        if not ecs_has_component(world.raw(), entity, ids.asset) or not sim_take_mesh_collider(world, desc.value()): continue
        var bound = ecs_get_planar_fast[LevelColliderRef](world.raw(), entity, ids.level_ref)
        var kind = physics.u32_col(physics.off_shape)[unsafe_offset=b]
        var shape = sim_level_shape(world, bound.value().shape_id, kind, scale) if bound else None
        if shape: physics.u64_col(physics.off_hull)[unsafe_offset=b] = shape.value()[].address()
    return True


def _load_motions(mut data: StateReader, mut world: World) -> Bool:
    var count = Int(data.read[UInt32]()); var queue = MotionQueue()
    if not data.ok or count > MOTION_CAPACITY or data.remaining != count * _MOTION_BYTES: return False
    for _ in range(count):
        var entity = data.read[UInt64]()
        var x = data.read[Float32](); var y = data.read[Float32](); var z = data.read[Float32]()
        var kind = data.read[UInt32]()
        if entity_index(entity) >= world.raw().max_entities or not isfinite(x + y + z) or kind > 1: return False
        _ = queue.push(BodyMotion(entity, x, y, z, MotionKind.velocity if kind == 1 else MotionKind.impulse))
    sim_bind_motion_resource(world)
    var found = sim_motions(world)
    if found: found.value()[] = queue^  # Without memory the host logs `sim_state_refused`.
    return True


def _read_cue(mut data: StateReader, world: World) -> Optional[CrossedCue]:
    var entity = data.read[UInt64](); var tag = data.read[UInt64](); var time_s = data.read[Float32]()
    var kind = data.read[UInt32](); var value = data.read[UInt32](); var weight = data.read[Float32]()
    var clip = data.read[UInt32](); var reserved = data.read[UInt32]()
    if entity_index(entity) >= world.raw().max_entities or not isfinite(time_s) or not isfinite(weight) or reserved != 0:
        return None
    return CrossedCue(Entity.from_raw(entity), AnimCue(tag, time_s, kind, value, weight, clip))


def _load_cues(mut data: StateReader, mut world: World) -> Bool:
    """Checks every cue before the first one reaches the world."""
    var count = Int(data.read[UInt32]())
    if not data.ok or count > CROSSED_CUE_CAPACITY or data.remaining != count * _CUE_BYTES: return False
    var ahead = StateReader(data.place, data.remaining, True)
    for _ in range(count):
        if not _read_cue(ahead, world): return False
    sim_bind_crossed_cues(world)  # Without memory the host logs `sim_state_refused`.
    for _ in range(count): sim_push_crossed_cue(world, _read_cue(data, world).value())
    return True


def _load_skins(mut data: StateReader, mut world: World, mut skin: SkinRuntime) -> Bool:
    var count = Int(data.read[UInt32]())
    return data.ok and skin_state_load(world, skin, data, count)


def sim_restore_world(
    section: Pointer[UInt8, MutUntrackedOrigin], mut world: World, mut physics: PhysicsWorld, alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn, host: Optional[HostRenderTable], mut refused: LogText, mut note: LogText,
) -> Bool:
    """Gives a world just read from a saved game its entity order, bodies, motions and crossed cues. `physics` is empty. A record
    that does not fit changes nothing, and its name goes to `refused`. Without that of the physics the bodies start from the entities,
    and `note` says so if it was memory that lacked. False without memory for them."""
    if host: sim_bind_mesh_host(world, host.value())
    var names: Array[StaticString, 4] = [_ENTITIES, _PHYSICS, _MOTIONS, _CUES]
    for i in range(len(names)):
        var name = names[i]; var found = _find(section, name); var fits = Bool(found); var no_memory = False
        if found:
            ref data = found.value()
            fits = data.read[UInt32]() == _LAYOUT
            if fits:
                if name == _ENTITIES: fits = _load_entities(data, world)
                elif name == _PHYSICS: fits = _load_physics(data, world, physics, alloc_fn, no_memory)
                elif name == _MOTIONS: fits = _load_motions(data, world)
                else: fits = _load_cues(data, world)
            if no_memory:
                if note.view(): note.append("; ")
                note.append("Out of memory for the saved bodies, which start anew")
            elif not fits: refused.append(" "); refused.append(name[byte=8:])
        if name == _PHYSICS and not fits and not sim_build_physics(physics, world, alloc_fn, free_fn, host): return False
    return True


def sim_restore_clocks(
    section: Pointer[UInt8, MutUntrackedOrigin], mut world: World, mut skin: SkinRuntime, mut clock: SimClock, mut refused: LogText
):
    """The same for a clock at tick 0 and rewound skins, once `world` is the running one."""
    var names: Array[StaticString, 2] = [_CLOCK, _SKINS]
    for i in range(len(names)):
        var name = names[i]; var found = _find(section, name)
        if not found: continue
        ref data = found.value()
        var fits = data.read[UInt32]() == _LAYOUT
        if fits: fits = _load_clock(data, clock) if name == _CLOCK else _load_skins(data, world, skin)
        if fits and name == _SKINS: clock.rewind_poses = False
        if not fits: refused.append(" "); refused.append(name[byte=8:])
