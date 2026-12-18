"""Zero-heap Animation State Machine with smooth crossfade transitions & exit-time triggers."""

from std.math import floor
from .blend import anim_pose_blend
from .skeleton import AnimClipAsset, anim_clip_sample_pose
from .types import PoseBuffer

comptime MAX_ANIM_STATES: Int = 16
comptime MAX_ANIM_TRANSITIONS: Int = 32
comptime ANIM_TRIGGER_NONE: UInt32 = 0xFFFFFFFF


@fieldwise_init
struct AnimState(Copyable, Movable, TrivialRegisterPassable):
    var clip_idx: Int32
    var speed: Float32
    var looping: Bool

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(-1, 1.0, True)

    @always_inline
    def _sample_pose(self, clip: AnimClipAsset, time_s: Float32, mut out_pose: PoseBuffer):
        """Override looping on a local descriptor while sharing the keyframes."""
        var state_clip = clip.copy()
        state_clip.looping = UInt32(1 if self.looping else 0)
        anim_clip_sample_pose(state_clip, time_s, out_pose)


@fieldwise_init
struct AnimTransition(Copyable, Movable, TrivialRegisterPassable):
    var from_state: Int32
    var to_state: Int32
    var trigger_id: UInt32
    var fade_duration_s: Float32
    var exit_time_norm: Float32  # <= 0.0 means immediate on trigger; > 0.0 auto-fires at normalized time

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(-1, -1, ANIM_TRIGGER_NONE, 0.2, -1.0)

    @always_inline
    def crosses_exit(self, start: Float32, end: Float32, duration: Float32, looping: Bool) -> Bool:
        """Check the first exit in (start, end] before wrapping the sample clock."""
        if self.exit_time_norm <= 0.0 or duration <= Float32(1e-4) or end <= start:
            return False
        var target = self.exit_time_norm * duration
        if looping and self.exit_time_norm <= 1.0:
            target += floor(start / duration) * duration
            if target <= start:
                target += duration
        return start < target and target <= end


struct AnimStateMachine(Copyable, Movable):
    """Fixed-capacity freestanding animation FSM with automatic crossfade blending."""
    var states: Array[AnimState, MAX_ANIM_STATES]
    var transitions: Array[AnimTransition, MAX_ANIM_TRANSITIONS]
    var state_count: Int
    var transition_count: Int

    var current_state: Int
    var current_time_s: Float32
    var prev_state: Int
    var prev_time_s: Float32
    var blend_elapsed_s: Float32
    var blend_duration_s: Float32
    var pending_trigger: UInt32

    def __init__(out self):
        self.states = Array[AnimState, MAX_ANIM_STATES](fill=AnimState.empty())
        self.transitions = Array[AnimTransition, MAX_ANIM_TRANSITIONS](fill=AnimTransition.empty())
        self.state_count = 0
        self.transition_count = 0
        self.current_state = 0
        self.current_time_s = 0.0
        self.prev_state = -1
        self.prev_time_s = 0.0
        self.blend_elapsed_s = 0.0
        self.blend_duration_s = 0.0
        self.pending_trigger = ANIM_TRIGGER_NONE

    def add_state(mut self, clip_idx: Int, speed: Float32 = 1.0, looping: Bool = True) -> Int:
        if self.state_count >= MAX_ANIM_STATES:
            return -1
        var idx = self.state_count
        self.states.unsafe_ptr()[unsafe_offset=idx] = AnimState(Int32(clip_idx), speed, looping)
        self.state_count += 1
        return idx

    def add_transition(
        mut self,
        from_state: Int,
        to_state: Int,
        trigger_id: UInt32 = ANIM_TRIGGER_NONE,
        fade_duration_s: Float32 = 0.2,
        exit_time_norm: Float32 = -1.0,
    ) -> Int:
        if self.transition_count >= MAX_ANIM_TRANSITIONS:
            return -1
        var idx = self.transition_count
        self.transitions.unsafe_ptr()[unsafe_offset=idx] = AnimTransition(
            Int32(from_state), Int32(to_state), trigger_id, max(fade_duration_s, Float32(0.0)), exit_time_norm
        )
        self.transition_count += 1
        return idx

    def trigger(mut self, trigger_id: UInt32):
        self.pending_trigger = trigger_id

    def force_state(mut self, state_idx: Int, fade_duration_s: Float32 = 0.15):
        if state_idx < 0 or state_idx >= self.state_count or state_idx == self.current_state:
            return
        if fade_duration_s > Float32(1e-4):
            self.prev_state = self.current_state
            self.prev_time_s = self.current_time_s
            self.blend_elapsed_s = 0.0
            self.blend_duration_s = fade_duration_s
        else:
            self.prev_state = -1
            self.blend_duration_s = 0.0
        self.current_state = state_idx
        self.current_time_s = 0.0

    def is_blending(self) -> Bool:
        return self.prev_state >= 0 and self.blend_duration_s > Float32(1e-4)

    def blend_alpha(self) -> Float32:
        if not self.is_blending():
            return Float32(1.0)
        return min(max(self.blend_elapsed_s / self.blend_duration_s, Float32(0.0)), Float32(1.0))

    def update(
        mut self,
        dt_seconds: Float32,
        clips: Pointer[AnimClipAsset, ImmutAnyOrigin],
        clip_count: Int,
    ):
        if self.state_count <= 0 or self.current_state < 0 or self.current_state >= self.state_count:
            return
        var dt = max(dt_seconds, Float32(0.0))
        var st = self.states.unsafe_ptr()[unsafe_offset=self.current_state]
        var start = self.current_time_s
        self.current_time_s += dt * st.speed

        if self.is_blending():
            var pst = self.states.unsafe_ptr()[unsafe_offset=self.prev_state]
            self.prev_time_s += dt * pst.speed
            self.blend_elapsed_s += dt
            if self.blend_elapsed_s >= self.blend_duration_s:
                self.prev_state = -1
                self.blend_elapsed_s = 0.0
                self.blend_duration_s = 0.0

        var curr_dur: Float32 = 1.0
        var looping = False
        var cidx = Int(st.clip_idx)
        if cidx >= 0 and cidx < clip_count:
            curr_dur = clips[unsafe_offset=cidx].duration
            looping = st.looping

        for i in range(self.transition_count):
            var tr = self.transitions.unsafe_ptr()[unsafe_offset=i]
            if Int(tr.from_state) != self.current_state and Int(tr.from_state) != -1:
                continue
            var fire_trig = (tr.trigger_id != ANIM_TRIGGER_NONE and tr.trigger_id == self.pending_trigger)
            var fire_exit = tr.trigger_id == ANIM_TRIGGER_NONE and tr.crosses_exit(
                start, self.current_time_s, curr_dur, looping
            )
            if fire_trig or fire_exit:
                self.pending_trigger = ANIM_TRIGGER_NONE
                self.force_state(Int(tr.to_state), tr.fade_duration_s)
                break
        self.pending_trigger = ANIM_TRIGGER_NONE

    def sample_pose(
        self,
        clips: Pointer[AnimClipAsset, ImmutAnyOrigin],
        clip_count: Int,
        mut out_pose: PoseBuffer,
    ):
        if self.state_count <= 0 or self.current_state < 0 or self.current_state >= self.state_count:
            return
        var st = self.states.unsafe_ptr()[unsafe_offset=self.current_state]
        var cidx = Int(st.clip_idx)
        if cidx < 0 or cidx >= clip_count:
            return
        st._sample_pose(clips[unsafe_offset=cidx], self.current_time_s, out_pose)
        if self.is_blending():
            var pst = self.states.unsafe_ptr()[unsafe_offset=self.prev_state]
            var pidx = Int(pst.clip_idx)
            if pidx >= 0 and pidx < clip_count:
                var prev_pose = PoseBuffer(out_pose.bone_count)
                pst._sample_pose(clips[unsafe_offset=pidx], self.prev_time_s, prev_pose)
                var curr_copy = out_pose.copy()
                anim_pose_blend(prev_pose, curr_copy, self.blend_alpha(), out_pose)
