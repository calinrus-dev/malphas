"""Per-slot skeletal animation graph: AnimStateMachine, BoneMask layers, and Two-Bone / LookAt IK."""

from std.math import sqrt
from std.sys import size_of
from abi.host import AnimClipDesc, SkinDesc
from math import Quat, Vec3f
from animation import (
    ANIM_TRIGGER_NONE,
    ANIM_VELOCITY_STEP_S,
    MAX_ANIM_STATES,
    AnimStateMachine,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    SkeletonAsset,
    anim_pose_apply_additive,
    anim_pose_blend_masked,
    anim_pose_make_additive,
    anim_solve_look_at_ik,
    anim_solve_two_bone_ik,
    anim_velocity_sample,
    skeleton_build_branch_mask,
)

comptime SKIN_PATH_TRANSLATION: UInt32 = 0
comptime SKIN_PATH_ROTATION: UInt32 = 1
comptime SKIN_PATH_SCALE: UInt32 = 2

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
    var joint_index: UInt32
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
    var pad0: UInt32

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0.0, 0.0, 1.0, 0, 0, 0)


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


struct SkinGraphSlot(Copyable, Movable):
    """Per-slot animation graph state (AnimStateMachine + partial-body layer + IK)."""
    var fsm: AnimStateMachine
    var fsm_enabled: UInt32
    var default_clip_triggers: Bool
    var layer: SkinLayerConfig
    var ik: SkinIkConfig

    def __init__(out self):
        self.fsm = AnimStateMachine()
        self.fsm_enabled = 0
        self.default_clip_triggers = False
        self.layer = SkinLayerConfig.empty()
        self.ik = SkinIkConfig.empty()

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
    if clip_idx == 0 and d.clip_channel_count > 0 and d.clip_channels_ptr != 0:
        return AnimClipDesc(
            d.clip_channels_ptr, d.clip_times_ptr, d.clip_values_ptr,
            d.clip_channel_count, d.clip_keyframe_count, d.clip_duration, d.clip_looping,
        )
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


def _sample_channel(c: AnimClipDesc, ch: SkinChannel, t: Float32, mut out_v: SIMD[DType.float32, 4]):
    var n = Int(ch.key_count)
    if n <= 0 or c.times_ptr == 0 or c.values_ptr == 0:
        return
    var times = skin_desc_span[Float32](c, c.times_ptr, Int(c.keyframe_count)).unsafe_ptr()
    var vals = skin_desc_span[Float32](c, c.values_ptr, Int(c.keyframe_count) * 4).unsafe_ptr()
    var base = Int(ch.key_offset)
    var i0 = base
    var i1 = base
    var alpha: Float32 = 0.0
    if n > 1 and t > times[unsafe_offset=base]:
        if t >= times[unsafe_offset=base + n - 1]:
            i0 = base + n - 1
            i1 = i0
        else:
            var lo = 0
            var hi = n - 1
            while lo + 1 < hi:
                var mid = (lo + hi) >> 1
                if times[unsafe_offset=base + mid] <= t:
                    lo = mid
                else:
                    hi = mid
            i0 = base + lo
            i1 = base + hi
            var dt = times[unsafe_offset=i1] - times[unsafe_offset=i0]
            if dt > Float32(1e-6):
                alpha = (t - times[unsafe_offset=i0]) / dt
    var a0 = i0 * 4
    var a1 = i1 * 4
    var va = SIMD[DType.float32, 4](
        vals[unsafe_offset=a0 + 0], vals[unsafe_offset=a0 + 1], vals[unsafe_offset=a0 + 2], vals[unsafe_offset=a0 + 3]
    )
    var vb = SIMD[DType.float32, 4](
        vals[unsafe_offset=a1 + 0], vals[unsafe_offset=a1 + 1], vals[unsafe_offset=a1 + 2], vals[unsafe_offset=a1 + 3]
    )
    if ch.target_path == SKIN_PATH_ROTATION:
        var dot = va[0] * vb[0] + va[1] * vb[1] + va[2] * vb[2] + va[3] * vb[3]
        if dot < 0.0:
            vb = -vb
        var q = va * (Float32(1.0) - alpha) + vb * alpha
        var nrm = sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3])
        out_v = q * (Float32(1.0) / nrm) if nrm > Float32(1e-6) else SIMD[DType.float32, 4](0.0, 0.0, 0.0, 1.0)
    else:
        out_v = va * (Float32(1.0) - alpha) + vb * alpha


def skin_sample_clip_pose(skel: SkeletonAsset, c: AnimClipDesc, time_s: Float32, mut pose: PoseBuffer):
    var jc = Int(skel.bone_count)
    pose.reset_identity(jc)
    for b in range(jc):
        pose.set_bone(b, skel.bind_transform(b))
    if c.channel_count == 0 or c.channels_ptr == 0:
        return
    for ch in skin_desc_span[SkinChannel](c, c.channels_ptr, Int(c.channel_count)):
        var j = Int(ch.joint_index)
        if j >= jc:
            continue
        var v = SIMD[DType.float32, 4](0.0, 0.0, 0.0, 1.0)
        _sample_channel(c, ch, time_s, v)
        var bt = pose.get_bone(j)
        if ch.target_path == SKIN_PATH_TRANSLATION:
            bt.pos = Vec3f(v[0], v[1], v[2])
        elif ch.target_path == SKIN_PATH_ROTATION:
            bt.rot = Quat(v[0], v[1], v[2], v[3])
        elif ch.target_path == SKIN_PATH_SCALE:
            bt.scale = Vec3f(v[0], v[1], v[2])
        pose.set_bone(j, bt)


def skin_graph_init_default_fsm(mut g: SkinGraphSlot, clip_count: UInt32):
    """Map trigger k to clip k unless an explicit transition takes priority."""
    g.fsm = AnimStateMachine()
    g.default_clip_triggers = True
    var n = min(Int(clip_count) if clip_count > 0 else 1, MAX_ANIM_STATES)
    for ci in range(n):
        _ = g.fsm.add_state(ci, 1.0, True)


def skin_graph_step(mut g: SkinGraphSlot, d: SkinDesc, dt: Float32, speed: Float32):
    """Advances FSM state/transitions and the optional partial-body layer clock."""
    if g.fsm_enabled != 0 and g.fsm.state_count > 0:
        var cur = g.fsm.states.unsafe_ptr()[unsafe_offset=g.fsm.current_state]
        var cur_c = skin_get_clip_desc(d, UInt32(max(Int(cur.clip_idx), 0)))
        var trigger = g.fsm.pending_trigger
        var fired = g.fsm.step(dt, speed, cur_c.duration, cur_c.looping != 0)
        var waiting = g.fsm.pending_trigger != ANIM_TRIGGER_NONE
        if not fired and not waiting and g.default_clip_triggers and trigger < UInt32(g.fsm.state_count):
            g.fsm.force_state(Int(trigger), 0.25)

    if g.layer.enabled != 0 and g.layer.weight > Float32(1e-4):
        var lc = skin_get_clip_desc(d, g.layer.clip_idx)
        g.layer.time_s = skin_advance_clip_time(g.layer.time_s, dt, g.layer.speed * speed, lc)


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
    """Start a decay from what `from_clip` shows, offset included, to `to_clip`. `from_holding` says that a
    one-shot source already stands still at an end."""
    var a = skin_get_clip_desc(d, from_clip)
    var b = skin_get_clip_desc(d, to_clip)
    var time_s = from_time_s
    var speed = from_speed
    if a.looping == 0:
        time_s = min(max(time_s, Float32(0.0)), a.duration)
        if from_holding:
            speed = 0.0
    var back = anim_velocity_sample(time_s, speed, a.duration, a.looping != 0, -ANIM_VELOCITY_STEP_S)
    var ahead = anim_velocity_sample(to_time_s, to_speed, b.duration, b.looping != 0, ANIM_VELOCITY_STEP_S)
    var source = PoseBuffer(0)
    var source_other = PoseBuffer(0)
    var target = PoseBuffer(0)
    var target_other = PoseBuffer(0)
    skin_sample_clip_pose(skel, a, time_s, source)
    skin_sample_clip_pose(skel, a, back[0], source_other)
    skin_sample_clip_pose(skel, b, to_time_s, target)
    skin_sample_clip_pose(skel, b, ahead[0], target_other)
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


def skin_graph_apply_post_base(skel: SkeletonAsset, d: SkinDesc, g: SkinGraphSlot, mut pose: PoseBuffer):
    """Applies partial-body BoneMask/additive layer and analytic Two-Bone or LookAt IK onto `pose`."""
    var jc = Int(skel.bone_count)
    if jc <= 0:
        return

    if g.layer.enabled != 0 and g.layer.weight > Float32(1e-4):
        var lc = skin_get_clip_desc(d, g.layer.clip_idx)
        var layer_pose = PoseBuffer(0)
        skin_sample_clip_pose(skel, lc, g.layer.time_s, layer_pose)
        var mask = BoneMask(jc)
        skeleton_build_branch_mask(skel, Int(g.layer.root_bone), mask)
        var out_pose = PoseBuffer(0)
        if g.layer.additive != 0:
            var ref_pose = PoseBuffer(0)
            skin_sample_clip_pose(skel, lc, Float32(0.0), ref_pose)
            var delta = PoseBuffer(0)
            anim_pose_make_additive(layer_pose, ref_pose, delta)
            var add_full = PoseBuffer(0)
            anim_pose_apply_additive(pose, delta, g.layer.weight, add_full)
            anim_pose_blend_masked(pose, add_full, mask, Float32(1.0), out_pose)
        else:
            anim_pose_blend_masked(pose, layer_pose, mask, g.layer.weight, out_pose)
        pose = out_pose^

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


def verify_skin_graph_layouts():
    comptime assert size_of[SkinChannel]() == 16
    comptime assert size_of[SkinLayerConfig]() == 32
    comptime assert size_of[SkinIkConfig]() == 64
