"""Zero-heap Animation State Machine with inertialized transitions & exit-time triggers."""

from std.bit import count_trailing_zeros
from std.math import floor
from .inertia import ANIM_VELOCITY_STEP_S, PoseInertializer, anim_velocity_sample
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
    """Leaves `from_state` (-1: any) at an exit time, on a trigger, or at the exit time once the trigger is set."""
    var from_state: Int32
    var to_state: Int32
    var trigger_id: UInt32  # ANIM_TRIGGER_NONE: the exit time is enough
    var fade_duration_s: Float32
    var exit_time_norm: Float32  # In clip lengths. <= 0.0: the trigger is enough

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(-1, -1, ANIM_TRIGGER_NONE, 0.2, -1.0)

    @always_inline
    def crosses_exit(
        self, start: Float32, end: Float32, duration: Float32, looping: Bool, loops: Int = 0
    ) -> Bool:
        """Check the first exit in (start, end] before wrapping the sample clock. `loops` counts the cycles
        already wrapped out of `start`, for exits above 1.0."""
        if self.exit_time_norm <= 0.0 or duration <= Float32(1e-4) or end <= start:
            return False
        var target = self.exit_time_norm * duration
        if looping and self.exit_time_norm > 1.0:
            target = (self.exit_time_norm - Float32(loops)) * duration
        elif looping:
            target += floor(start / duration) * duration
            if target <= start:
                target += duration
        return start < target and target <= end

    @always_inline
    def exit_is_behind(
        self, start: Float32, end: Float32, duration: Float32, looping: Bool, loops: Int
    ) -> Bool:
        """Whether no later step can cross the exit, so that a trigger alone is enough. A loop crosses an exit up
        to 1.0 in every cycle. A clip without a duration, or one that plays backwards, crosses none."""
        if duration <= Float32(1e-4) or end < start:
            return True
        if looping and self.exit_time_norm <= 1.0:
            return False
        return (self.exit_time_norm - Float32(loops)) * duration <= start


struct AnimStateMachine(Copyable, Movable):
    """
    Fixed-capacity freestanding animation FSM with inertialized transitions.

    `current_time_s` is the phase inside the clip and `loops` the cycles completed since the state was entered.
    Only the current state plays. `prev_state` and `prev_time_s` hold the pose that was on screen when the last
    transition started, which `sample_pose` keeps showing until the offset to the target has been measured.
    `holding` marks a one-shot pose that stands still at an end of its clip, `prev_holding` the same for that
    source: the clock alone cannot tell it from the step that has just arrived there.
    """
    var states: Array[AnimState, MAX_ANIM_STATES]
    var transitions: Array[AnimTransition, MAX_ANIM_TRANSITIONS]
    var state_count: Int
    var transition_count: Int
    var exits: Array[UInt32, MAX_ANIM_STATES]  # Per state, bit `i` set when `transitions[i]` can leave it
    var last_exit_norm: Array[Float32, MAX_ANIM_STATES]  # Per state, the latest of those exits, 1.0 at least

    var current_state: Int
    var current_time_s: Float32
    var loops: Int
    var prev_state: Int
    var prev_time_s: Float32
    var blend_elapsed_s: Float32
    var blend_duration_s: Float32
    var pending_trigger: UInt32
    var inertia: PoseInertializer
    var inertia_pending: Bool
    var holding: Bool
    var prev_holding: Bool

    def __init__(out self):
        self.states = Array[AnimState, MAX_ANIM_STATES](fill=AnimState.empty())
        self.transitions = Array[AnimTransition, MAX_ANIM_TRANSITIONS](fill=AnimTransition.empty())
        self.state_count = 0
        self.transition_count = 0
        self.exits = Array[UInt32, MAX_ANIM_STATES](fill=0)
        self.last_exit_norm = Array[Float32, MAX_ANIM_STATES](fill=1.0)
        self.current_state = 0
        self.current_time_s = 0.0
        self.loops = 0
        self.prev_state = -1
        self.prev_time_s = 0.0
        self.blend_elapsed_s = 0.0
        self.blend_duration_s = 0.0
        self.pending_trigger = ANIM_TRIGGER_NONE
        self.inertia = PoseInertializer()
        self.inertia_pending = False
        self.holding = False
        self.prev_holding = False

    def add_state(mut self, clip_idx: Int, speed: Float32 = 1.0, looping: Bool = True) -> Int:
        if self.state_count >= MAX_ANIM_STATES:
            return -1
        var idx = self.state_count
        self.states.unsafe_ptr()[unsafe_offset=idx] = AnimState(Int32(clip_idx), speed, looping)
        self.state_count += 1
        if idx == self.current_state:
            self.holding = speed < 0.0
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
        for s in range(MAX_ANIM_STATES):
            if from_state == s or from_state == -1:
                self.exits[s] |= UInt32(1) << UInt32(idx)
                self.last_exit_norm[s] = max(self.last_exit_norm[s], exit_time_norm)
        return idx

    def trigger(mut self, trigger_id: UInt32):
        """Set the trigger of the next step. It replaces one that still waits for an exit time."""
        self.pending_trigger = trigger_id

    def force_state(mut self, state_idx: Int, fade_duration_s: Float32 = 0.15):
        if state_idx < 0 or state_idx >= self.state_count or state_idx == self.current_state:
            return
        if fade_duration_s > Float32(1e-4):
            # A second request before the offset is measured keeps the pose that is still on screen.
            if not self.inertia_pending:
                self.prev_state = self.current_state
                self.prev_time_s = self.current_time_s
                self.prev_holding = self.holding
            self.inertia_pending = True
            self.blend_elapsed_s = 0.0
            self.blend_duration_s = fade_duration_s
        else:
            self._end_blend()
            self.inertia.reset()
        self.current_state = state_idx
        self.current_time_s = 0.0
        self.loops = 0
        # A state that plays backwards is entered at its end.
        self.holding = self.states.unsafe_ptr()[unsafe_offset=state_idx].speed < 0.0

    def track_hold(mut self, start: Float32, speed: Float32, duration: Float32, looping: Bool, dt_seconds: Float32):
        """A one-shot holds once a whole step starts at the end it plays toward."""
        if looping:
            self.holding = False
        elif dt_seconds > 0.0:
            self.holding = (speed > 0.0 and start >= duration * Float32(0.99999)) or (
                speed < 0.0 and start <= duration * Float32(1e-5)
            )

    def _end_blend(mut self):
        self.prev_state = -1
        self.blend_elapsed_s = 0.0
        self.blend_duration_s = 0.0
        self.inertia_pending = False

    def is_blending(self) -> Bool:
        return self.prev_state >= 0 and self.blend_duration_s > Float32(1e-4)

    def blend_alpha(self) -> Float32:
        if not self.is_blending():
            return Float32(1.0)
        return min(max(self.blend_elapsed_s / self.blend_duration_s, Float32(0.0)), Float32(1.0))

    def step(
        mut self,
        dt_seconds: Float32,
        speed_scale: Float32,
        duration: Float32,
        looping: Bool,
    ) -> Bool:
        """
        Advance the clock of the current state, whose clip is `duration` seconds long, and take at most one
        transition. A trigger lasts one step, or until the exit time if a transition of the state waits for it.
        Returns whether a transition matched. After it, a caller that samples poses measures the pending offset.
        """
        var st = self.states.unsafe_ptr()[unsafe_offset=self.current_state]
        var start = self.current_time_s
        var end = start + dt_seconds * st.speed * speed_scale
        var loops = self.loops
        self.track_hold(start, st.speed * speed_scale, duration, looping, dt_seconds)

        self.inertia.advance(dt_seconds)
        if self.is_blending():
            self.blend_elapsed_s += dt_seconds
            if self.blend_elapsed_s >= self.blend_duration_s:
                self._end_blend()

        if duration > Float32(1e-4):
            if looping:
                var cycles = Int(floor(end / duration))
                var phase = end - Float32(cycles) * duration
                if phase < 0.0:
                    phase += duration
                    cycles -= 1
                if phase >= duration:
                    phase = 0.0
                    cycles += 1
                self.current_time_s = phase
                self.loops += cycles
            else:
                # A one-shot clock only has to reach the last exit that can leave the state.
                var last = self.last_exit_norm.unsafe_ptr()[unsafe_offset=self.current_state]
                self.current_time_s = min(max(end, Float32(0.0)), last * duration)

        var waiting = False
        var exits = self.exits.unsafe_ptr()[unsafe_offset=self.current_state]
        while exits != 0:
            var tr = self.transitions.unsafe_ptr()[unsafe_offset=Int(count_trailing_zeros(exits))]
            exits &= exits - 1
            var triggered = tr.trigger_id != ANIM_TRIGGER_NONE
            if triggered and tr.trigger_id != self.pending_trigger:
                continue
            var at_exit = tr.crosses_exit(start, end, duration, looping, loops)
            if triggered and not at_exit:
                at_exit = tr.exit_time_norm <= 0.0 or tr.exit_is_behind(start, end, duration, looping, loops)
                waiting = waiting or not at_exit
            if at_exit:
                self.pending_trigger = ANIM_TRIGGER_NONE
                self.force_state(Int(tr.to_state), tr.fade_duration_s)
                return True
        if not waiting:
            self.pending_trigger = ANIM_TRIGGER_NONE
        return False

    def _measure_pending(mut self, clips: Pointer[AnimClipAsset, ImmAnyOrigin], clip_count: Int):
        if not self.inertia_pending:
            return
        self.inertia_pending = False
        var src = self.states.unsafe_ptr()[unsafe_offset=self.prev_state]
        var dst = self.states.unsafe_ptr()[unsafe_offset=self.current_state]
        var sidx = Int(src.clip_idx)
        var didx = Int(dst.clip_idx)
        if sidx < 0 or sidx >= clip_count or didx < 0 or didx >= clip_count:
            return
        var time_s = self.prev_time_s
        var speed = src.speed
        var duration = clips[unsafe_offset=sidx].duration
        if not src.looping:
            # Sample the pose on screen: the clock may run past the clip for a later exit.
            time_s = min(max(time_s, Float32(0.0)), duration)
            if self.prev_holding:
                speed = 0.0
        var back = anim_velocity_sample(time_s, speed, duration, src.looping, -ANIM_VELOCITY_STEP_S)
        var ahead = anim_velocity_sample(
            self.current_time_s, dst.speed, clips[unsafe_offset=didx].duration, dst.looping, ANIM_VELOCITY_STEP_S
        )
        var source = PoseBuffer(0)
        var source_other = PoseBuffer(0)
        var target = PoseBuffer(0)
        var target_other = PoseBuffer(0)
        src._sample_pose(clips[unsafe_offset=sidx], time_s, source)
        src._sample_pose(clips[unsafe_offset=sidx], back[0], source_other)
        dst._sample_pose(clips[unsafe_offset=didx], self.current_time_s, target)
        dst._sample_pose(clips[unsafe_offset=didx], ahead[0], target_other)
        self.inertia.begin(source, source_other, back[1], target, target_other, ahead[1], self.blend_duration_s)

    def update(
        mut self,
        dt_seconds: Float32,
        clips: Pointer[AnimClipAsset, ImmAnyOrigin],
        clip_count: Int,
    ):
        if self.state_count <= 0 or self.current_state < 0 or self.current_state >= self.state_count:
            return
        self._measure_pending(clips, clip_count)
        var st = self.states.unsafe_ptr()[unsafe_offset=self.current_state]
        var curr_dur: Float32 = 1.0
        var looping = False
        var cidx = Int(st.clip_idx)
        if cidx >= 0 and cidx < clip_count:
            curr_dur = clips[unsafe_offset=cidx].duration
            looping = st.looping
        _ = self.step(max(dt_seconds, Float32(0.0)), 1.0, curr_dur, looping)
        self._measure_pending(clips, clip_count)

    def sample_pose(
        self,
        clips: Pointer[AnimClipAsset, ImmAnyOrigin],
        clip_count: Int,
        mut out_pose: PoseBuffer,
    ):
        if self.state_count <= 0 or self.current_state < 0 or self.current_state >= self.state_count:
            return
        var idx = self.prev_state if self.inertia_pending else self.current_state
        var st = self.states.unsafe_ptr()[unsafe_offset=idx]
        var cidx = Int(st.clip_idx)
        if cidx < 0 or cidx >= clip_count:
            return
        var time_s = self.prev_time_s if self.inertia_pending else self.current_time_s
        st._sample_pose(clips[unsafe_offset=cidx], time_s, out_pose)
        self.inertia.apply(out_pose)
