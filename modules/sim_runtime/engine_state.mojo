"""The state of the engine that the ECS snapshot of a saved game lacks: one optional record `malphas.*` for each part."""

from std.math import isfinite
from std.sys import size_of
from anim_runtime.skin_runtime import SkinRuntime
from anim_runtime.skin_state import SAVED_POSE_BYTES, skin_state_count, skin_state_load, skin_state_save
from ecs import StateReader, StateWriter, World
from ecs.archetype import entity_index
from ecs.planar_meta import saved_name_hash
from ecs.saved_state import SavedRecord
from ecs.world_storage import ecs_restore_free_list
from sim_runtime.frame_step import SimClock
from sim_runtime.motion_resource import MOTION_CAPACITY, BodyMotion, MotionKind, MotionQueue, sim_bind_motion_resource, sim_motions
from sim_runtime.scene_ids import LogText
from vfs.vfs import MSCENE_STATE_HEADER_BYTES

comptime _LAYOUT: UInt32 = 1
comptime _MOTION_BYTES: Int = 24
comptime _CLOCK: StaticString = "malphas.clock"
comptime _ENTITIES: StaticString = "malphas.entities"
comptime _MOTIONS: StaticString = "malphas.motions"
comptime _SKINS: StaticString = "malphas.skins"


def _begin(mut data: StateWriter, name: StaticString, size: Int):
    """Starts a record of `size` bytes with its layout."""
    var start = data.size
    data.write_bytes(name.as_bytes())
    while data.size < start + 32: data.write(UInt8(0))
    data.write(UInt32(size)); data.write(UInt32(0)); data.write(_LAYOUT)


def sim_save_engine_state(world: World, skin: SkinRuntime, clock: SimClock, mut data: StateWriter) -> UInt32:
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


def _load_skins(mut data: StateReader, mut world: World, mut skin: SkinRuntime) -> Bool:
    var count = Int(data.read[UInt32]())
    return data.ok and skin_state_load(world, skin, data, count)


def sim_restore_engine_state(
    section: Pointer[UInt8, MutUntrackedOrigin], mut world: World, mut skin: SkinRuntime, mut clock: SimClock
) -> LogText:
    """Puts the records of a saved game over a world with its bodies, a clock at tick 0 and rewound skins. One that does not
    fit changes nothing, and its name is in the text that comes back."""
    var refused = LogText()
    var names: Array[StaticString, 4] = [_CLOCK, _ENTITIES, _MOTIONS, _SKINS]
    for i in range(len(names)):
        var name = names[i]; var found = _find(section, name)
        if not found: continue
        ref data = found.value()
        var fits = data.read[UInt32]() == _LAYOUT
        if fits:
            if name == _CLOCK: fits = _load_clock(data, clock)
            elif name == _ENTITIES: fits = _load_entities(data, world)
            elif name == _MOTIONS: fits = _load_motions(data, world)
            else: fits = _load_skins(data, world, skin)
        if not fits: refused.append(" "); refused.append(name[byte=8:])
    return refused^
