"""Custom timeline cues that the last tick crossed, as an ECS resource. Project systems read them in the next tick."""

from std.sys import size_of
from anim_runtime.skin_cues import AnimCue
from ecs import Entity, World
from ecs.world import ecs_register_resource
from scene.gpu_slots import scene_resource

comptime RESOURCE_CROSSED_CUES_HASH: UInt64 = 0x4D4C504858435545  # "MLPHXCUE"
comptime CROSSED_CUE_CAPACITY: Int = 256


@fieldwise_init
struct CrossedCue(TrivialRegisterPassable):
    var entity: Entity  # The object whose animation crossed it. An earlier system of the tick can have removed it
    var cue: AnimCue


struct CrossedCues(Copyable, Movable):
    """In order of entity index, as the order of the poses follows the session. Each entity keeps its playback order."""

    var count: Int
    var dropped: Bool
    var reported: Bool
    var cues: Array[CrossedCue, CROSSED_CUE_CAPACITY]

    def __init__(out self):
        comptime assert size_of[CrossedCue]() == 40, "CrossedCue must be 40 bytes"
        self.count = 0
        self.dropped = False
        self.reported = False
        self.cues = Array[CrossedCue, CROSSED_CUE_CAPACITY](fill=CrossedCue(Entity.INVALID, AnimCue(0, 0.0, 0, 0, 0.0)))

    def push(mut self, crossed: CrossedCue):
        """Inserts behind the cues of the same entity. A full queue loses the last cue of the highest entity."""
        var at = self.count
        while at > 0 and self.cues[at - 1].entity.index() > crossed.entity.index(): at -= 1
        if self.count == CROSSED_CUE_CAPACITY:
            self.dropped = True
            if at == self.count: return
            self.count -= 1
        for i in range(self.count, at, -1): self.cues[i] = self.cues[i - 1]
        self.cues[at] = crossed
        self.count += 1


def _queue(ref world: World) -> Optional[Pointer[CrossedCues, origin_of(world)]]:
    return scene_resource[CrossedCues](world, RESOURCE_CROSSED_CUES_HASH)


def sim_bind_crossed_cues(mut ecs: World):
    """Publishes an empty queue in a world without one. `sim_tick_project_systems` binds it before each tick."""
    if not _queue(ecs):
        if ecs_register_resource(ecs.raw_mut(), RESOURCE_CROSSED_CUES_HASH, size_of[CrossedCues]()) < 0: return  # No memory
        _queue(ecs).value()[] = CrossedCues()


def sim_crossed_cues(world: World) -> Span[CrossedCue, origin_of(world)]:
    """The `custom` cues that the last tick crossed, for any number of systems. Empty in the first tick of a world.
    Read them before a change to the world."""
    var found = _queue(world)
    if not found: return Span[CrossedCue, origin_of(world)]()
    ref queue = found.value()[]
    return Span(unsafe_ptr=queue.cues.unsafe_ptr().unsafe_origin_cast[origin_of(world)](), length=queue.count)


def sim_clear_crossed_cues(mut ecs: World):
    var found = _queue(ecs)
    if found: found.value()[].count = 0


def sim_push_crossed_cue(mut ecs: World, crossed: CrossedCue):
    """Without a project there is no queue, and the cue is lost."""
    var found = _queue(ecs)
    if found: found.value()[].push(crossed)


def sim_crossed_cues_overflowed(mut ecs: World) -> Bool:
    """Whether the queue has dropped a cue. True once per world, so that the host logs it once."""
    var found = _queue(ecs)
    if not found or not found.value()[].dropped or found.value()[].reported: return False
    found.value()[].reported = True
    return True
