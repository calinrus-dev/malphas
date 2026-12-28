"""Timeline cues of the skin slots, and the ones that a tick crosses."""

from std.utils import StaticTuple
from animation.cues import AnimCue, AnimCueTrack, CueKind, collect_cues_in_step
from animation.curves import WRAP_CLAMP, WRAP_LOOP
from anim_runtime.skin_anim_graph import skin_get_clip_desc
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_MAX_SLOTS, SkinRuntime, _graph_at, skin_runtime_advance, skin_runtime_get_slot,
)

comptime SLOT_CUE_CAPACITY: Int = 32


struct SlotCues(Copyable, Movable):
    """The cues of each skin slot, sorted by time, in storage of the host: `SLOT_CUE_CAPACITY` places per slot."""

    var cues: Optional[Pointer[AnimCue, MutUntrackedOrigin]]
    var counts: StaticTuple[UInt16, SKIN_RUNTIME_MAX_SLOTS]

    def __init__(out self):
        self.cues = None
        self.counts = StaticTuple[UInt16, SKIN_RUNTIME_MAX_SLOTS](fill=0)


@fieldwise_init
struct CrossedCue(TrivialRegisterPassable):
    var slot: Int
    var cue: AnimCue


def skin_cues_advance[o: MutOrigin, //](
    cues: SlotCues, mut skin: SkinRuntime, dt: Float32, crossed: Span[CrossedCue, o]
) -> Int:
    """Moves the clocks of every slot by `dt` and writes the cues that they crossed, by slot and in playback order.

    Returns how many were written. Those that do not fit in `crossed` are dropped.
    """
    var written = 0
    var step = Array[AnimCue, SLOT_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    for slot in range(Int(skin.slot_count)):
        var before = skin_runtime_get_slot(skin, slot)
        var clip = before.active_clip; var start = before.time_s; var speed = before.speed
        var graph = _graph_at(skin, slot)
        if graph[].fsm_enabled != 0 and graph[].fsm.state_count > 0:
            var state = graph[].fsm.states[graph[].fsm.current_state]
            clip = UInt32(max(Int(state.clip_idx), 0))
            start = graph[].fsm.current_time_s
            speed *= state.speed
        skin_runtime_advance(skin, slot, dt)
        var count = Int(cues.counts[slot])
        if not cues.cues or count == 0 or before.playing == 0 or before.skel.bone_count == 0:
            continue
        var first = cues.cues.value().unsafe_offset(slot * SLOT_CUE_CAPACITY)
        var track = AnimCueTrack(Span(unsafe_ptr=first, length=SLOT_CUE_CAPACITY))
        track.count = count
        var desc = skin_get_clip_desc(before.desc, clip)
        var wrap = WRAP_LOOP if desc.looping != 0 else WRAP_CLAMP
        var found = collect_cues_in_step(track, start, start + dt * speed, desc.duration, wrap, Span(step))
        for i in range(min(found, len(crossed) - written)):
            crossed[written] = CrossedCue(slot, step[i])
            written += 1
    return written
