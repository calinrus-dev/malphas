"""Per-slot skeletal animation graph: AnimStateMachine, blend space, BoneMask layers, and Two-Bone / LookAt IK."""

from std.math import sqrt
from std.sys import size_of
from abi.host import AnimClipDesc, SkinDesc
from math import Quat, Vec3f
from math.vec import TILE_WIDTH, TileF32
from animation import (
    ANIM_TRIGGER_NONE,
    ANIM_VELOCITY_STEP_S,
    MAX_ANIM_BONES,
    MAX_ANIM_STATES,
    AnimStateMachine,
    BlendSpace1D,
    BlendWeights,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    SkeletonAsset,
    anim_solve_look_at_ik,
    anim_solve_two_bone_ik,
    anim_velocity_sample,
    apply_additive_pose,
    blend_poses_weighted,
    make_additive_pose,
    skeleton_build_branch_mask,
)
from animation.skeleton import transpose_lanes
from scene.scene_animation import AnimBlend, MorphWeights

comptime Float4 = SIMD[DType.float32, 4]

comptime SKIN_PATH_TRANSLATION: UInt32 = 0
comptime SKIN_PATH_ROTATION: UInt32 = 1
comptime SKIN_PATH_SCALE: UInt32 = 2
comptime SKIN_PATH_WEIGHTS: UInt32 = 3  # Morph weights 0-3. The next path has 4-7

comptime SKIN_IK_LOOK_AT: UInt32 = 1
comptime SKIN_IK_TWO_BONE: UInt32 = 2
comptime SKIN_BONE_AUTO: UInt32 = 0xFFFFFFFF


enum SkinIkMode(TrivialRegisterPassable, Equatable):
    """Typed form of the `SKIN_IK_*` tags stored in `SceneAnimator.ik_mode`."""

    case none
    case look_at
    case two_bone

    @staticmethod
    @always_inline
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 1: return SkinIkMode.look_at
            case 2: return SkinIkMode.two_bone
            case _: return SkinIkMode.none


@fieldwise_init
struct SkinChannel(TrivialRegisterPassable):
    """16-byte baked clip channel (mirrors the PAL `ManimChannel16` layout)."""
    var joint_index: UInt32  # Of a channel of weights, the mesh index in the pack
    var target_path: UInt32
    var key_offset: UInt32
    var key_count: UInt32


@fieldwise_init
struct SkinLayerConfig(Copyable, Movable, TrivialRegisterPassable):
    """32-byte partial-body BoneMask or additive animation layer configuration."""
    var clip_idx: UInt32
    var root_bone: UInt32
    var weight: Float32
    var time_s: Float32
    var speed: Float32
    var additive: UInt32
    var enabled: UInt32
    var moved_s: Float32  # By the last tick, before any wrap

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0.0, 0.0, 1.0, 0, 0, 0.0)


@fieldwise_init
struct SkinIkConfig(Copyable, Movable, TrivialRegisterPassable):
    """64-byte per-slot LookAt or Two-Bone IK effector configuration."""
    var mode: SkinIkMode
    var root_bone: UInt32
    var mid_bone: UInt32
    var end_bone: UInt32
    var weight: Float32
    var max_angle_rad: Float32
    var pad0: UInt32
    var pad1: UInt32
    var target_x: Float32
    var target_y: Float32
    var target_z: Float32
    var pad2: Float32
    var pole_x: Float32
    var pole_y: Float32
    var pole_z: Float32
    var pad3: Float32

    @staticmethod
    def empty() -> Self:
        return Self(
            SkinIkMode.none, SKIN_BONE_AUTO, SKIN_BONE_AUTO, 0,
            0.0, 1.2, 0, 0,
            0.0, 0.0, 0.0, 0.0,
            0.0, 0.0, 1.0, 0.0,
        )


struct SkinBlend(Copyable, Movable):
    """Clips that play in place of `clips[0]`, on its clock."""
    var space: BlendSpace1D  # Without samples the clip plays alone
    var clips: Array[UInt32, 4]
    var param: Float32
    var param_before: Float32  # That of the sync before, to show a pose inside the tick

    def __init__(out self):
        self.space = BlendSpace1D()
        self.clips = Array[UInt32, 4](fill=0)
        self.param = 0.0
        self.param_before = 0.0

    def replaces(self, clip: UInt32) -> Bool:
        return self.space.count > 0 and clip == self.clips[0]

    def heaviest(self, clip: UInt32) -> UInt32:
        """The clip that weighs most while `clip` plays, and the first of two alike."""
        if not self.replaces(clip): return clip
        var w = self.space.evaluate(self.param)
        return self.clips[Int(w.indices[1 if w.weights[1] > w.weights[0] else 0])]


struct SkinGraphSlot(Copyable, Movable):
    """Per-slot animation graph state (AnimStateMachine + blend space + partial-body layer + IK)."""
    var fsm: AnimStateMachine
    var fsm_enabled: UInt32
    var default_clip_triggers: Bool
    var blend: SkinBlend
    var blend_before: SkinBlend  # That of the last tick, whose pose a transition starts from
    var layer: SkinLayerConfig
    var ik: SkinIkConfig
    var morph_offset: Array[Float32, TILE_WIDTH]  # What a transition adds to the morph weights at its start. `fsm.inertia` has its clock

    def __init__(out self):
        self.fsm = AnimStateMachine()
        self.fsm_enabled = 0
        self.default_clip_triggers = False
        self.blend = SkinBlend()
        self.blend_before = SkinBlend()
        self.layer = SkinLayerConfig.empty()
        self.ik = SkinIkConfig.empty()
        self.morph_offset = Array[Float32, TILE_WIDTH](fill=0.0)

    @staticmethod
    def empty() -> Self:
        return Self()


@always_inline
def skin_desc_span[D: AnyType, o: ImmOrigin, //, T: AnyType](ref [o] desc: D, addr: UInt64, count: Int) -> Span[T, o]:
    """View of a non-null array that the host keeps alive as long as `desc`."""
    return Span(unsafe_ptr=Pointer[T, o](unsafe_from_address=Int(addr)), length=count)


def skin_get_clip_desc(d: SkinDesc, clip_idx: UInt32) -> AnimClipDesc:
    if d.clips_ptr != 0 and clip_idx < d.clip_count:
        return skin_desc_span[AnimClipDesc](d, d.clips_ptr, Int(d.clip_count))[Int(clip_idx)]
    return AnimClipDesc.zero()


def _skin_sample_time(start: Float32, end: Float32, c: AnimClipDesc) -> Float32:
    var dur = c.duration
    if dur <= Float32(1e-4):
        return start
    if c.looping != 0:
        var phase = end - dur * Float32(Int(end / dur))
        return phase + dur if phase < 0.0 else phase
    return min(max(end, Float32(0.0)), dur)


def skin_advance_clip_time(t: Float32, dt: Float32, speed: Float32, c: AnimClipDesc) -> Float32:
    return _skin_sample_time(t, t + dt * speed, c)


def skin_clock_before(t: Float32, lag_s: Float32, c: AnimClipDesc) -> Float32:
    """The clock `t` as it was `lag_s` seconds of the clip ago, across the seam of a loop."""
    return _skin_sample_time(t, t - lag_s, c) if lag_s != 0.0 else t


@always_inline
def _key_before[o: ImmOrigin](times: Pointer[Float32, o], n: Int, t: Float32) -> Int:
    """Last key at or before `t`, which lies between the first and last of the `n` keys."""
    var lo = 0
    var left = n - 1
    while left > 1:
        var half = left >> 1
        # Adding a product keeps the loop free of a branch that depends on the key times.
        lo += half * Int(times[unsafe_offset=lo + half] <= t)
        left -= half
    return lo


def _copy_bind_pose(skel: SkeletonAsset, mut pose: PoseBuffer):
    pose.bone_count = min(Int(skel.bone_count), MAX_ANIM_BONES)
    var dst = pose.bones.unsafe_ptr().unsafe_bitcast[Float32]()
    # Bind columns are padded to 64 bytes and the pose holds a multiple of 8 bones, so the last tile fits in both.
    for base in range(0, pose.bone_count, TILE_WIDTH):
        var c = Array[TileF32, 10](fill=TileF32(0.0))
        comptime for col in range(10):
            c[col] = skel.bind_col(col).unsafe_ptr().unsafe_load[width=TILE_WIDTH](base)
        var rows = Array[TileF32, TILE_WIDTH](uninitialized=True)
        comptime for col in range(TILE_WIDTH):
            rows[col] = c[col]
        transpose_lanes[TILE_WIDTH](rows)
        var scale_yz = c[8].interleave(c[9])
        comptime for lane in range(TILE_WIDTH):
            var o = (base + lane) * 10
            dst.unsafe_store(o, rows.unsafe_ptr()[unsafe_offset=lane])
            dst.unsafe_store(o + 8, scale_yz.slice[2, offset=lane * 2]())


def skin_sample_clip_pose(skel: SkeletonAsset, c: AnimClipDesc, time_s: Float32, mut pose: PoseBuffer):
    _copy_bind_pose(skel, pose)
    if c.channel_count == 0 or c.channels_ptr == 0 or c.times_ptr == 0 or c.values_ptr == 0:
        return
    var all_times = skin_desc_span[Float32](c, c.times_ptr, Int(c.keyframe_count)).unsafe_ptr()
    var vals = skin_desc_span[Float32](c, c.values_ptr, Int(c.keyframe_count) * 4).unsafe_ptr()
    var bones = pose.bones.unsafe_ptr()
    var prev_n = 0
    var prev_k0 = 0
    for ch in skin_desc_span[SkinChannel](c, c.channels_ptr, Int(c.channel_count)):
        var j = Int(ch.joint_index)
        if j >= pose.bone_count or ch.target_path >= SKIN_PATH_WEIGHTS:
            continue
        var n = Int(ch.key_count)
        var rotation = ch.target_path == SKIN_PATH_ROTATION
        var v = Float4(0.0, 0.0, 0.0, 1.0)
        if n > 0:
            var times = all_times.unsafe_offset(Int(ch.key_offset))
            var k0 = 0
            var k1 = 0
            var alpha: Float32 = 0.0
            if n > 1 and time_s > times[]:
                if time_s >= times[unsafe_offset=n - 1]:
                    k0 = n - 1
                    k1 = k0
                else:
                    # Channels of one clip often share their key times: try the segment of the previous one.
                    k0 = prev_k0
                    if n != prev_n or times[unsafe_offset=k0] > time_s or times[unsafe_offset=k0 + 1] <= time_s:
                        k0 = _key_before(times, n, time_s)
                    k1 = k0 + 1
                    prev_n = n
                    prev_k0 = k0
                    var dt = times[unsafe_offset=k1] - times[unsafe_offset=k0]
                    alpha = (time_s - times[unsafe_offset=k0]) / dt if dt > Float32(1e-6) else Float32(0.0)
            var keys = vals.unsafe_offset(Int(ch.key_offset) * 4)
            var va = keys.unsafe_load[width=4](k0 * 4)
            var vb = keys.unsafe_load[width=4](k1 * 4)
            if rotation:
                vb = Float4((va * vb).reduce_add()).lt(Float4(0.0)).select(-vb, vb)
            # A transition divides the difference of two samples by 1/1024 s, which amplifies a change in the
            # rounding of this product or of the norm.
            v = vb.fma(Float4(alpha), va * (Float32(1.0) - alpha))
            if rotation:
                var sq = v * v
                var nrm = sqrt(sq[0] + sq[1] + sq[2] + sq[3])
                v = v * (Float32(1.0) / nrm) if nrm > Float32(1e-6) else Float4(0.0, 0.0, 0.0, 1.0)
        if ch.target_path == SKIN_PATH_TRANSLATION:
            bones[unsafe_offset=j].pos = Vec3f(v[0], v[1], v[2])
        elif rotation:
            bones[unsafe_offset=j].rot = Quat(v[0], v[1], v[2], v[3])
        elif ch.target_path == SKIN_PATH_SCALE:
            bones[unsafe_offset=j].scale = Vec3f(v[0], v[1], v[2])


def skin_pack_morphs(d: SkinDesc) -> TileF32:
    """The morph weights of the pack, in the range of the renderer."""
    var weights = TileF32(0.0)
    if d.morph_target_count > 0:
        var baked = skin_desc_span[Float32](d, d.morph_weights_ptr, Int(d.morph_target_count))
        for t in range(len(baked)):
            weights[t] = baked[t]
    return MorphWeights.of(weights).lanes()


def _sample_clip_morphs(d: SkinDesc, c: AnimClipDesc, time_s: Float32, pack: TileF32) -> TileF32:
    """The morph weights of the mesh of `d` in a clip. Those without a channel are of the pack."""
    var weights = pack
    if c.channel_count == 0:
        return weights
    var all_times = skin_desc_span[Float32](c, c.times_ptr, Int(c.keyframe_count)).unsafe_ptr()
    var vals = skin_desc_span[Float32](c, c.values_ptr, Int(c.keyframe_count) * 4).unsafe_ptr()
    for ch in skin_desc_span[SkinChannel](c, c.channels_ptr, Int(c.channel_count)):
        if ch.target_path < SKIN_PATH_WEIGHTS or ch.joint_index != d.mesh_index:
            continue
        var n = Int(ch.key_count)
        var times = all_times.unsafe_offset(Int(ch.key_offset))
        var t = min(max(time_s, times[]), times[unsafe_offset=n - 1])
        var k0 = _key_before(times, n, t)
        var k1 = min(k0 + 1, n - 1)
        var dt = times[unsafe_offset=k1] - times[unsafe_offset=k0]
        var alpha = (t - times[unsafe_offset=k0]) / dt if dt > Float32(1e-6) else Float32(0.0)
        var keys = vals.unsafe_offset(Int(ch.key_offset) * 4)
        var v = keys.unsafe_load[width=4](k1 * 4) * alpha + keys.unsafe_load[width=4](k0 * 4) * (Float32(1.0) - alpha)
        var first = Int(ch.target_path - SKIN_PATH_WEIGHTS) * 4
        for lane in range(4):
            weights[first + lane] = v[lane]
    return weights


def skin_graph_sample_morphs(d: SkinDesc, blend: SkinBlend, clip: UInt32, time_s: Float32, alpha: Float32 = 1.0) -> TileF32:
    """The morph weights of `clip`, or of the blend space that plays in its place, over those of the pack."""
    var pack = skin_pack_morphs(d)
    var c = skin_get_clip_desc(d, clip)
    if not blend.replaces(clip):
        return MorphWeights.of(_sample_clip_morphs(d, c, time_s, pack)).lanes()
    var bw = blend.space.evaluate(blend.param_before + (blend.param - blend.param_before) * alpha)
    var mixed = TileF32(0.0)
    for i in range(bw.count):
        var part = skin_get_clip_desc(d, blend.clips[Int(bw.indices[i])])
        mixed += _sample_clip_morphs(d, part, time_s / c.duration * part.duration, pack) * bw.weights[i]
    return MorphWeights.of(mixed).lanes()


def skin_graph_morph_fade(g: SkinGraphSlot, lag_s: Float32 = 0.0) -> TileF32:
    """What is left of the morph offset of a transition, as it was `lag_s` seconds ago. It decays like the offset of a bone."""
    if g.fsm.inertia.duration_s <= 0.0:
        return TileF32(0.0)
    return g.morph_offset.unsafe_ptr().unsafe_load[width=TILE_WIDTH](0) * g.fsm.inertia._weights(lag_s)[0]


def skin_graph_moves_morphs(d: SkinDesc, g: SkinGraphSlot, clip: UInt32) -> Bool:
    """Whether a transition, `clip` or a clip of the blend space that plays in its place has morph weights for the mesh of `d`."""
    if skin_graph_morph_fade(g).ne(TileF32(0.0)).reduce_or():
        return True
    ref blend = g.blend
    var blended = blend.replaces(clip)
    for i in range(blend.space.count if blended else 1):
        var c = skin_get_clip_desc(d, blend.clips[i] if blended else clip)
        if c.channel_count == 0:
            continue
        for ch in skin_desc_span[SkinChannel](c, c.channels_ptr, Int(c.channel_count)):
            if ch.target_path >= SKIN_PATH_WEIGHTS and ch.joint_index == d.mesh_index:
                return True
    return False


def skin_graph_init_default_fsm(mut g: SkinGraphSlot, clip_count: UInt32):
    """Map trigger k to clip k unless an explicit transition takes priority."""
    g.fsm = AnimStateMachine()
    g.default_clip_triggers = True
    var n = min(Int(clip_count) if clip_count > 0 else 1, MAX_ANIM_STATES)
    for ci in range(n):
        _ = g.fsm.add_state(ci, 1.0, True)


def skin_graph_set_blend(mut g: SkinGraphSlot, d: SkinDesc, samples: Optional[AnimBlend]) -> Bool:
    """Copies the valid samples and the parameter. Returns whether they changed. Without a valid `clip0` nothing blends."""
    var blend = SkinBlend()
    if samples:
        var s = samples.value()
        var at: Array[Float32, 4] = [s.at0, s.at1, s.at2, s.at3]
        var clips: Array[UInt32, 4] = [s.clip0, s.clip1, s.clip2, s.clip3]
        for i in range(4):
            var n = blend.space.count
            if (i == 0 or n > 0) and blend.space.add_sample(at[i], skin_get_clip_desc(d, clips[i]).duration):
                blend.clips[n] = clips[i]
        var low = blend.space.thresholds[0]
        # NaN fails the comparison and plays the first sample.
        blend.param = min(s.param, blend.space.thresholds[max(blend.space.count - 1, 0)]) if s.param > low else low
    g.blend_before = g.blend.copy()
    ref old = g.blend_before
    blend.param_before = old.param if old.space.count > 0 else blend.param
    var changed = blend.space.count != old.space.count or blend.param != old.param
    for i in range(blend.space.count):
        changed |= blend.clips[i] != old.clips[i] or blend.space.thresholds[i] != old.space.thresholds[i]
    g.blend = blend^
    return changed


def skin_graph_rate(blend: SkinBlend, d: SkinDesc, clip: UInt32) -> Float32:
    """How much faster the clock of `clip` runs while the blend space, whose cycle has another length, plays in its place."""
    if not blend.replaces(clip):
        return 1.0
    return skin_get_clip_desc(d, clip).duration / blend.space.evaluate(blend.param).duration_s


def skin_graph_step(mut g: SkinGraphSlot, d: SkinDesc, dt: Float32, speed: Float32):
    """Advances FSM state/transitions and the optional partial-body layer clock."""
    if g.fsm_enabled != 0 and g.fsm.state_count > 0:
        var cur = g.fsm.states.unsafe_ptr()[unsafe_offset=g.fsm.current_state]
        var cur_c = skin_get_clip_desc(d, UInt32(max(Int(cur.clip_idx), 0)))
        var rate = skin_graph_rate(g.blend, d, UInt32(max(Int(cur.clip_idx), 0)))
        var trigger = g.fsm.pending_trigger
        var fired = g.fsm.step(dt, speed * rate, cur_c.duration, cur_c.looping != 0)
        var waiting = g.fsm.pending_trigger != ANIM_TRIGGER_NONE
        if not fired and not waiting and g.default_clip_triggers and trigger < UInt32(g.fsm.state_count):
            g.fsm.force_state(Int(trigger), 0.25)

    if g.layer.enabled != 0 and g.layer.weight > Float32(1e-4):
        var lc = skin_get_clip_desc(d, g.layer.clip_idx)
        var start = g.layer.time_s
        g.layer.time_s = skin_advance_clip_time(start, dt, g.layer.speed * speed, lc)
        g.layer.moved_s = dt * g.layer.speed * speed if lc.looping != 0 else g.layer.time_s - start


def skin_graph_inertialize(
    skel: SkeletonAsset,
    d: SkinDesc,
    mut g: SkinGraphSlot,
    from_clip: UInt32,
    from_time_s: Float32,
    from_speed: Float32,
    to_clip: UInt32,
    to_time_s: Float32,
    to_speed: Float32,
    duration_s: Float32,
    from_holding: Bool,
):
    """Start a decay of the pose and morph weights from what `from_clip` shows, offset included, to `to_clip`. `from_holding` says that a
    one-shot source already stands still at an end."""
    var a = skin_get_clip_desc(d, from_clip)
    var b = skin_get_clip_desc(d, to_clip)
    var time_s = from_time_s
    var speed = from_speed * skin_graph_rate(g.blend_before, d, from_clip)
    if a.looping == 0:
        time_s = min(max(time_s, Float32(0.0)), a.duration)
        if from_holding:
            speed = 0.0
    var back = anim_velocity_sample(time_s, speed, a.duration, a.looping != 0, -ANIM_VELOCITY_STEP_S)
    var ahead = anim_velocity_sample(to_time_s, to_speed * skin_graph_rate(g.blend, d, to_clip), b.duration, b.looping != 0, ANIM_VELOCITY_STEP_S)
    var source = PoseBuffer(0)
    var source_other = PoseBuffer(0)
    var target = PoseBuffer(0)
    var target_other = PoseBuffer(0)
    # The source is what the last tick left on screen, before the blend of this one.
    skin_graph_sample_base(skel, d, g.blend_before, from_clip, time_s, source)
    skin_graph_sample_base(skel, d, g.blend_before, from_clip, back[0], source_other)
    skin_graph_sample_base(skel, d, g.blend, to_clip, to_time_s, target)
    skin_graph_sample_base(skel, d, g.blend, to_clip, ahead[0], target_other)
    if d.morph_target_count > 0:
        var shown = skin_graph_sample_morphs(d, g.blend_before, from_clip, time_s) + skin_graph_morph_fade(g)
        g.morph_offset.unsafe_ptr().unsafe_store(0, shown - skin_graph_sample_morphs(d, g.blend, to_clip, to_time_s))
    g.fsm.inertia.begin(source, source_other, back[1], target, target_other, ahead[1], duration_s)


def skin_graph_measure_pending(skel: SkeletonAsset, d: SkinDesc, mut g: SkinGraphSlot, speed: Float32):
    """Measure the offset of a transition the FSM took since the last pose."""
    if not g.fsm.inertia_pending:
        return
    var src = g.fsm.states.unsafe_ptr()[unsafe_offset=g.fsm.prev_state]
    var dst = g.fsm.states.unsafe_ptr()[unsafe_offset=g.fsm.current_state]
    skin_graph_inertialize(
        skel, d, g,
        UInt32(max(Int(src.clip_idx), 0)), g.fsm.prev_time_s, src.speed * speed,
        UInt32(max(Int(dst.clip_idx), 0)), g.fsm.current_time_s, dst.speed * speed,
        g.fsm.blend_duration_s, g.fsm.prev_holding,
    )
    g.fsm.inertia_pending = False


def skin_graph_apply_post_base(skel: SkeletonAsset, d: SkinDesc, g: SkinGraphSlot, mut pose: PoseBuffer, alpha: Float32 = 1.0):
    """Applies partial-body BoneMask/additive layer, at `alpha` of the last tick, and analytic Two-Bone or LookAt IK."""
    var jc = Int(skel.bone_count)
    if jc <= 0:
        return

    if g.layer.enabled != 0 and g.layer.weight > Float32(1e-4):
        var lc = skin_get_clip_desc(d, g.layer.clip_idx)
        var layer_pose = PoseBuffer(0)
        var layer_time = skin_clock_before(g.layer.time_s, g.layer.moved_s * (1.0 - alpha), lc)
        skin_sample_clip_pose(skel, lc, layer_time, layer_pose)
        var mask = BoneMask(jc)
        skeleton_build_branch_mask(skel, Int(g.layer.root_bone), mask)
        var weights = mask.weights.unsafe_ptr()
        var bones = pose.bones.unsafe_ptr()
        if g.layer.additive != 0:
            var ref_pose = PoseBuffer(0)
            skin_sample_clip_pose(skel, lc, Float32(0.0), ref_pose)
            var delta = PoseBuffer(0)
            make_additive_pose(layer_pose, ref_pose, delta)
            var blended = PoseBuffer(0)
            apply_additive_pose(pose, delta, g.layer.weight, mask, blended)
            pose = blended^
        else:
            var full = g.layer.weight >= Float32(0.99999)
            for b in range(min(pose.bone_count, layer_pose.bone_count)):
                if weights[unsafe_offset=b] > 0.0:
                    var top = layer_pose.bones.unsafe_ptr()[unsafe_offset=b]
                    bones[unsafe_offset=b] = top if full else bones[unsafe_offset=b].lerp(top, g.layer.weight)

    guard g.ik.weight > Float32(1e-4) else:
        return
    var tgt = Vec3f(g.ik.target_x, g.ik.target_y, g.ik.target_z)
    match g.ik.mode:
        case SkinIkMode.none: pass
        case SkinIkMode.look_at:
            _ = anim_solve_look_at_ik(
                skel, pose, Int(g.ik.end_bone), tgt,
                Vec3f(0.0, 0.0, 1.0), g.ik.max_angle_rad, g.ik.weight,
            )
        case SkinIkMode.two_bone:
            var eb = Int(g.ik.end_bone)
            var mb = Int(g.ik.mid_bone) if g.ik.mid_bone != SKIN_BONE_AUTO else skel.parent_of(eb)
            var rb = Int(g.ik.root_bone) if g.ik.root_bone != SKIN_BONE_AUTO else (skel.parent_of(mb) if mb >= 0 else -1)
            var pole = Vec3f(g.ik.pole_x, g.ik.pole_y, g.ik.pole_z)
            _ = anim_solve_two_bone_ik(skel, pose, rb, mb, eb, tgt, pole, g.ik.weight)


def skin_graph_sample_blend_1d[o: ImmOrigin](
    skel: SkeletonAsset,
    d: SkinDesc,
    blend_space: BlendSpace1D,
    clip_indices: Span[UInt32, o],
    param: Float32,
    phase: Float32,
    mut out_pose: PoseBuffer,
) -> BlendWeights:
    """Evaluates a 1D locomotion blendspace over baked skin clips using normalized phase sync."""
    var bw = blend_space.evaluate(param)
    if bw.count <= 0:
        out_pose.bone_count = 0
        return bw
    var poses = Array[PoseBuffer, 2](fill=PoseBuffer(0))  # Only the neighbors of `param` count in 1D.
    for i in range(bw.count):
        var s_idx = Int(bw.indices[i])
        var clip_id = clip_indices[s_idx] if s_idx < len(clip_indices) else UInt32(0)
        var cd = skin_get_clip_desc(d, clip_id)
        skin_sample_clip_pose(skel, cd, phase * cd.duration, poses[i])
    _ = blend_poses_weighted(Span(poses)[:bw.count], bw.weights, out_pose)
    return bw


def skin_graph_sample_base(
    skel: SkeletonAsset, d: SkinDesc, blend: SkinBlend, clip: UInt32, time_s: Float32, mut pose: PoseBuffer,
    alpha: Float32 = 1.0,
):
    """Samples `clip`, or the blend space that plays in its place, with the parameter at `alpha` of the last tick."""
    var c = skin_get_clip_desc(d, clip)
    if not blend.replaces(clip):
        skin_sample_clip_pose(skel, c, time_s, pose)
        return
    var param = blend.param_before + (blend.param - blend.param_before) * alpha
    _ = skin_graph_sample_blend_1d(skel, d, blend.space, Span(blend.clips), param, time_s / c.duration, pose)


def verify_skin_graph_layouts():
    comptime assert size_of[SkinChannel]() == 16
    comptime assert size_of[SkinLayerConfig]() == 32
    comptime assert size_of[SkinIkConfig]() == 64
    comptime assert size_of[SkinGraphSlot]() == 19936
