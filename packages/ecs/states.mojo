"""Frame stages, run conditions, fixed-timestep clock and typed state machines on top of `World` and `Schedule`."""

from std.math import isfinite
from std.reflection import reflect
from ecs.access import AccessMarker
from ecs.api import Schedule, World
from ecs.handle import SystemCtx
from ecs.registry import CompMask256, MAX_SCHEDULE_SYSTEMS, SystemRunFn, schedule_add_system_256

comptime RunCondition = def(World) thin -> Bool
comptime _STAGE_COUNT: Int = 8
comptime _NS_PER_SECOND: UInt64 = 1_000_000_000
comptime _MAX_FRAME_SECONDS: Float64 = 0.25   # a longer frame would queue more fixed steps than it can catch up on


enum AppError(TrivialRegisterPassable, Equatable):
    """Registration failure of an `App`, a `Plugin` or a `ScheduleSet`."""

    case capacity_exceeded
    case not_registered
    case plugin_cycle


# =========================================================================
# Stages & Run Conditions
# =========================================================================
enum Stage(TrivialRegisterPassable, Equatable):
    """Frame stage. `state_exit` and `state_enter` run only in a frame with a transition; see `on_exit` and `on_enter`."""

    case startup
    case state_exit
    case state_enter
    case first
    case fixed_update
    case update
    case post_update
    case last

    def _index(self) -> Int:
        match self:
            case Stage.startup:
                return 0
            case Stage.state_exit:
                return 1
            case Stage.state_enter:
                return 2
            case Stage.first:
                return 3
            case Stage.fixed_update:
                return 4
            case Stage.update:
                return 5
            case Stage.post_update:
                return 6
            case Stage.last:
                return 7


struct StageSlot(Copyable):
    """Where a system is registered: a stage and an optional condition, evaluated each time the stage starts."""

    var stage: Stage
    var condition: Optional[RunCondition]

    @implicit
    def __init__(out self, stage: Stage):
        self.stage = stage; self.condition = None

    def __init__(out self, stage: Stage, condition: RunCondition):
        self.stage = stage; self.condition = condition


# =========================================================================
# ScheduleSet
# =========================================================================
def _exclusive_trampoline[func: def(mut World) thin -> None](
    world_addr: UInt64, ctx_addr: UInt64, worker_id: UInt32, last_epoch: UInt32
) abi("C"):
    # `Schedule.run` passes the address of `World._raw`, which is also the address of its `World`.
    comptime assert reflect[World].field_offset[name="_raw"]() == 0, "EcsWorld must be the first field of World"
    _ = ctx_addr; _ = worker_id; _ = last_epoch
    func(Pointer[World, MutAnyOrigin](unsafe_from_address=Int(world_addr))[])


struct _StageSchedule(Movable):
    var schedule: Schedule
    var conditions: Array[Optional[RunCondition], MAX_SCHEDULE_SYSTEMS]

    def __init__(out self):
        self.schedule = Schedule()
        self.conditions = Array[Optional[RunCondition], MAX_SCHEDULE_SYSTEMS](fill=None)

    def run(mut self, mut world: World) -> UInt32:
        var n = Int(self.schedule._raw.system_count)
        if n == 0:
            return 0
        var last_epochs = Array[UInt32, MAX_SCHEDULE_SYSTEMS](fill=0)
        for i in range(n):
            last_epochs[i] = self.schedule._raw.systems[i].last_run_epoch
            if self.conditions[i]:
                self.schedule._raw.systems[i].enabled = UInt8(1) if self.conditions[i].value()(world) else UInt8(0)
        var waves = self.schedule.run(world)
        # A skipped system keeps its epoch, so it sees the changes made meanwhile when it runs again.
        for i in range(n):
            if self.schedule._raw.systems[i].enabled == 0:
                # An epoch ahead of the world predates a restart of the counter.
                self.schedule._raw.systems[i].last_run_epoch = last_epochs[i] if last_epochs[i] <= world.epoch() else 0
        return waves


struct ScheduleSet(Movable):
    """One `Schedule` per `Stage`, with up to `MAX_SCHEDULE_SYSTEMS` systems each and no heap storage."""

    var _stages: Array[_StageSchedule, _STAGE_COUNT]

    def __init__(out self):
        self._stages = [
            _StageSchedule(), _StageSchedule(), _StageSchedule(), _StageSchedule(),
            _StageSchedule(), _StageSchedule(), _StageSchedule(), _StageSchedule(),
        ]

    def add_system[func: def(mut SystemCtx) thin -> None, *Ts: AccessMarker](
        mut self, mut world: World, slot: StageSlot, flush_after: Bool = False
    ) raises AppError:
        """Adds a system that may share a wave with others whose `Ts` do not conflict."""
        ref stage = self._stages[slot.stage._index()]
        if Int(stage.schedule._raw.system_count) == MAX_SCHEDULE_SYSTEMS:
            raise AppError.capacity_exceeded
        var node = stage.schedule.add_system[func, *Ts](world, flush_after=flush_after)
        if node < 0:
            raise AppError.not_registered
        stage.conditions[node] = slot.condition

    def add_exclusive_system[func: def(mut World) thin -> None](mut self, slot: StageSlot) raises AppError:
        """Adds a system that has the whole `World` and a wave of its own, in registration order."""
        ref stage = self._stages[slot.stage._index()]
        var fp: SystemRunFn = _exclusive_trampoline[func]
        var node = schedule_add_system_256(
            stage.schedule._raw, Pointer(to=fp).unsafe_bitcast[UInt64]()[], 0,
            CompMask256.zero(), CompMask256.zero(), exclusive=1,
        )
        if node < 0:
            raise AppError.capacity_exceeded
        stage.conditions[node] = slot.condition

    def system_count(self, stage: Stage) -> Int:
        return Int(self._stages[stage._index()].schedule._raw.system_count)

    def run(mut self, stage: Stage, mut world: World) -> UInt32:
        """Runs one stage and returns its number of waves."""
        return self._stages[stage._index()].run(world)


# =========================================================================
# Clocks
# =========================================================================
@fieldwise_init
struct FrameTime(TrivialRegisterPassable):
    """Resource with the clamped duration of the current frame and the number of frames started."""

    var delta_seconds: Float64
    var frame: UInt64


struct FixedTime(TrivialRegisterPassable):
    """Resource that turns frame time into whole `Stage.fixed_update` steps. Integer nanoseconds keep it free of drift."""

    var _step_ns: UInt64
    var _accumulated_ns: UInt64
    var _ticks: UInt64

    def __init__(out self, hz: UInt32 = 64):
        """Steps per second, clamped to 1..=100000."""
        self._step_ns = _NS_PER_SECOND // UInt64(min(max(hz, 1), 100_000))
        self._accumulated_ns = 0; self._ticks = 0

    def step_seconds(self) -> Float64:
        return Float64(self._step_ns) / Float64(_NS_PER_SECOND)

    def ticks(self) -> UInt64:
        """Steps started so far, including the current one."""
        return self._ticks

    def overstep(self) -> Float64:
        """Fraction of a step left in the accumulator, for interpolation between the last two steps."""
        return Float64(self._accumulated_ns) / Float64(self._step_ns)

    def _accumulate(mut self, seconds: Float64):
        self._accumulated_ns += UInt64(seconds * Float64(_NS_PER_SECOND) + 0.5)

    def _advance(mut self) -> Bool:
        if self._accumulated_ns < self._step_ns:
            return False
        self._accumulated_ns -= self._step_ns
        self._ticks += 1
        return True


def _frame_seconds(dt: Float64) -> Float64:
    return min(max(dt, 0.0), _MAX_FRAME_SECONDS) if isfinite(dt) else 0.0


# =========================================================================
# Typed State Machines
# =========================================================================
enum _StatePhase(TrivialRegisterPassable, Equatable):
    case settled
    case exiting
    case entering


struct State[S: TrivialRegisterPassable & Equatable](TrivialRegisterPassable):
    """Resource with the current value of state machine `S`. Request a change through `NextState[S]`."""

    var _current: Self.S
    var _target: Self.S
    var _phase: _StatePhase

    def __init__(out self, initial: Self.S):
        self._current = initial; self._target = initial; self._phase = _StatePhase.entering

    def get(self) -> Self.S:
        return self._current


struct NextState[S: TrivialRegisterPassable & Equatable](TrivialRegisterPassable):
    """Resource with the requested value of `S`. The next frame applies the last request; the current value is a no-op."""

    var _value: Self.S
    var _pending: Bool

    def __init__(out self, value: Self.S):
        self._value = value; self._pending = False

    def set(mut self, value: Self.S):
        self._value = value; self._pending = True


comptime _StateStep = def(mut World) thin -> Bool


# These steps read first: `resource_mut` stamps the resource as changed.
def _begin_transition[S: TrivialRegisterPassable & Equatable](mut world: World) -> Bool:
    var state = world.resource[State[S]]().value().get()
    if state._phase == _StatePhase.entering:
        return True   # the initial value; a pending request waits for the next frame
    var next = world.resource[NextState[S]]().value().get()
    if not next._pending:
        return False
    world.resource_mut[NextState[S]]().value().get()._pending = False
    if next._value == state._current:
        return False
    ref target = world.resource_mut[State[S]]().value().get()
    target._target = next._value; target._phase = _StatePhase.exiting
    return True


def _switch_state[S: TrivialRegisterPassable & Equatable](mut world: World) -> Bool:
    if world.resource[State[S]]().value().get()._phase != _StatePhase.exiting:
        return False
    ref state = world.resource_mut[State[S]]().value().get()
    state._current = state._target; state._phase = _StatePhase.entering
    return True


def _settle_state[S: TrivialRegisterPassable & Equatable](mut world: World) -> Bool:
    if world.resource[State[S]]().value().get()._phase != _StatePhase.entering:
        return False
    world.resource_mut[State[S]]().value().get()._phase = _StatePhase.settled
    return True


def _state_matches[S: TrivialRegisterPassable & Equatable, //, value: S, phase: _StatePhase](world: World) -> Bool:
    var state = world.resource[State[S]]()
    return Bool(state) and state.value().get()._phase == phase and state.value().get()._current == value


def in_state[S: TrivialRegisterPassable & Equatable, //, value: S](world: World) -> Bool:
    """Run condition: `State[S]` holds `value`. False while `S` has no state machine."""
    var state = world.resource[State[S]]()
    return Bool(state) and state.value().get()._current == value


def run_if_state[S: TrivialRegisterPassable & Equatable, //, value: S](stage: Stage) -> StageSlot:
    return StageSlot(stage, in_state[value])


def on_enter[S: TrivialRegisterPassable & Equatable, //, value: S]() -> StageSlot:
    """Slot for systems that run once after `State[S]` becomes `value`, including the initial value."""
    return StageSlot(Stage.state_enter, _state_matches[value, _StatePhase.entering])


def on_exit[S: TrivialRegisterPassable & Equatable, //, value: S]() -> StageSlot:
    """Slot for systems that run once before `State[S]` leaves `value`."""
    return StageSlot(Stage.state_exit, _state_matches[value, _StatePhase.exiting])
