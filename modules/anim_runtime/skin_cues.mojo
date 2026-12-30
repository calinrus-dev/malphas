"""Timeline cues of the objects that drive the skins, and the ones that a tick crosses."""

from std.math import isfinite
from animation.cues import AnimCue, AnimCueTrack, CueKind, collect_cues_in_step
from animation.curves import WRAP_CLAMP, WRAP_LOOP
from anim_runtime.skin_anim_graph import skin_get_clip_desc, skin_graph_rate
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_POSES, SkinRuntime, _graph_at, _has_pose, skin_runtime_advance, skin_runtime_get_slot,
)
from ecs import Entity, World
from scene.scene_animation import SCENE_CUE_CAPACITY, AnimCues


@fieldwise_init
struct CrossedCue(TrivialRegisterPassable):
    var slot: Int  # The pose, of a slot or of an instance
    var owner: UInt64  # The object that has the pose and holds the cue
    var cue: AnimCue


def skin_cue_track[o: MutOrigin, //](world: World, object: UInt64, places: Span[AnimCue, o]) -> AnimCueTrack[o]:
    """The valid cues of an object, sorted by time in `places`."""
    var track = AnimCueTrack(places)
    var c = world.get[AnimCues](Entity.from_raw(object)).or_else(AnimCues())
    for i in range(min(Int(c.count), SCENE_CUE_CAPACITY)):
        if isfinite(c.payload_f32[i]):
            _ = track.insert(AnimCue(c.tag_hash[i], c.time_s[i], c.kind[i], c.payload_u32[i], c.payload_f32[i]))
    return track^


def skin_cues_advance[o: MutOrigin, //](
    world: World, mut skin: SkinRuntime, dt: Float32, crossed: Span[CrossedCue, o]
) -> Int:
    """Moves the clocks of every pose by `dt` and writes the cues that they crossed, by pose and in playback order.

    Returns how many were written. Those that do not fit in `crossed` are dropped.
    """
    var written = 0
    var places = Array[AnimCue, SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    var step = Array[AnimCue, SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    for slot in range(SKIN_RUNTIME_POSES):
        if not _has_pose(skin, slot): continue
        var before = skin_runtime_get_slot(skin, slot)
        var clip = before.active_clip; var start = before.time_s; var speed = before.speed
        var graph = _graph_at(skin, slot)
        if graph[].fsm_enabled != 0 and graph[].fsm.state_count > 0:
            var state = graph[].fsm.states[graph[].fsm.current_state]
            clip = UInt32(max(Int(state.clip_idx), 0))
            start = graph[].fsm.current_time_s
            speed *= state.speed
        speed *= skin_graph_rate(graph[].blend, before.desc, clip)
        skin_runtime_advance(skin, slot, dt)
        if before.playing == 0 or before.skel.bone_count == 0:
            continue
        var track = skin_cue_track(world, before.owner, Span(places))
        var desc = skin_get_clip_desc(before.desc, clip)
        var wrap = WRAP_LOOP if desc.looping != 0 else WRAP_CLAMP
        var found = collect_cues_in_step(track, start, start + dt * speed, desc.duration, wrap, Span(step))
        for i in range(min(found, len(crossed) - written)):
            crossed[written] = CrossedCue(slot, before.owner, step[i])
            written += 1
    return written
