"""Timeline cues of the objects that drive the skins, and the ones that a tick crosses."""

from std.math import isfinite
from abi.host import SkinDesc
from animation.cues import AnimCue, AnimCueTrack, CueKind, collect_cues_in_step
from animation.curves import WRAP_CLAMP, WRAP_LOOP
from anim_runtime.skin_anim_graph import skin_get_clip_desc, skin_graph_rate
from anim_runtime.skin_runtime import SkinRuntime, _graph_at, _has_pose, skin_runtime_advance, skin_runtime_get_slot
from ecs import Entity, World
from scene.scene_animation import SCENE_CUE_CAPACITY, AnimCues


def skin_cue_track[o: MutOrigin, //](world: World, object: UInt64, places: Span[AnimCue, o]) -> AnimCueTrack[o]:
    """The valid cues of an object, sorted by time in `places`."""
    var track = AnimCueTrack(places)
    var c = world.get[AnimCues](Entity.from_raw(object)).or_else(AnimCues())
    for i in range(min(Int(c.count), SCENE_CUE_CAPACITY)):
        if isfinite(c.payload_f32[i]):
            _ = track.insert(AnimCue(c.tag_hash[i], c.time_s[i], c.kind[i], c.payload_u32[i], c.payload_f32[i], c.clip[i]))
    return track^


def _collect[a: MutOrigin, b: MutOrigin, //](
    cues: AnimCueTrack[a], d: SkinDesc, clock: UInt32, scope: UInt32, every: Bool, start: Float32, step: Float32,
    crossed: Span[AnimCue, b],
) -> Int:
    """The cues of clip `scope`, and with `every` those of every clip, that a step on the clock of clip `clock` crosses."""
    var places = Array[AnimCue, SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    var track = AnimCueTrack(Span(places))
    var desc = skin_get_clip_desc(d, clock)
    var own = skin_get_clip_desc(d, scope).duration
    for i in range(cues.count):
        var cue = cues.storage[i]
        if cue.clip != scope + 1 and not (every and cue.clip == 0): continue
        # The quotient first: a cue at the end of its clip must not round past the end of the clock.
        if cue.clip != 0 and scope != clock: cue.time_s = cue.time_s / own * desc.duration
        _ = track.insert(cue)
    var wrap = WRAP_LOOP if desc.looping != 0 else WRAP_CLAMP
    return collect_cues_in_step(track, start, start + step, desc.duration, wrap, crossed)


def skin_cues_step[o: MutOrigin, //](
    world: World, mut skin: SkinRuntime, pose: Int, dt: Float32, crossed: Span[AnimCue, o]
) -> Int:
    """Moves the clocks of a pose by `dt` and writes the cues that they crossed: those of the base and then those of the
    layer, each in playback order. Returns how many. `crossed` has room for `2 * SCENE_CUE_CAPACITY`."""
    if not _has_pose(skin, pose): return 0
    var before = skin_runtime_get_slot(skin, pose)
    var clip = before.active_clip; var start = before.time_s; var speed = before.speed
    var graph = _graph_at(skin, pose)
    if graph[].fsm_enabled != 0 and graph[].fsm.state_count > 0:
        var state = graph[].fsm.states[graph[].fsm.current_state]
        clip = UInt32(max(Int(state.clip_idx), 0))
        start = graph[].fsm.current_time_s
        speed *= state.speed
    speed *= skin_graph_rate(graph[].blend, before.desc, clip)
    var scope = graph[].blend.heaviest(clip)
    var layer = graph[].layer
    skin_runtime_advance(skin, pose, dt)
    if before.playing == 0 or before.skel.bone_count == 0: return 0
    var places = Array[AnimCue, SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    var track = skin_cue_track(world, before.owner, Span(places))
    var found = _collect(track, before.desc, clip, scope, True, start, dt * speed, crossed[:SCENE_CUE_CAPACITY])
    if layer.enabled != 0 and layer.weight > Float32(1e-4):
        var step = dt * (layer.speed * before.speed)
        found += _collect(track, before.desc, layer.clip_idx, layer.clip_idx, False, layer.time_s, step, crossed[found:])
    return found


def skin_cue_clock(skin: SkinRuntime, pose: Int) -> Tuple[UInt32, Float32]:
    """The clip on screen and the time in it, which for a blend space are those of its heaviest clip."""
    var s = skin_runtime_get_slot(skin, pose)
    var clip = _graph_at(skin, pose)[].blend.heaviest(s.active_clip)
    if clip == s.active_clip: return (clip, s.time_s)
    return (clip, s.time_s / skin_get_clip_desc(s.desc, s.active_clip).duration * skin_get_clip_desc(s.desc, clip).duration)
