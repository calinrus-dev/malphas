"""Composable `Plugin`s and the `App` that owns a `World` and runs its stages.

    struct MovementPlugin(Plugin):
        @staticmethod
        def build(mut app: App) raises AppError:
            _ = app.add_plugin[InputPlugin]()
            app.add_system[integrate, Mut[Pos], Read[Vel]](run_if_state[GameMode.play](Stage.fixed_update))

A frame runs startup (first frame only), pending state transitions (exit, switch, enter), first, fixed_update
(zero or more times), update, post_update and last. Events live for two frames; with systems in fixed_update, a frame
without a fixed step does not count, so those systems can read every event. Registration and frames allocate nothing beyond the `World`.
"""

from std.reflection import reflect
from ecs.access import AccessMarker
from ecs.api import World
from ecs.handle import SystemCtx
from ecs.planar_meta import schema_hash_of
from ecs.states import (
    AppError, FixedTime, FrameTime, NextState, ScheduleSet, Stage, StageSlot, State,
    _StateStep, _begin_transition, _frame_seconds, _settle_state, _switch_state,
)

comptime MAX_PLUGINS: Int = 64
comptime MAX_STATE_MACHINES: Int = 16


trait Plugin:
    """Unit of registration. `build` adds the plugins it depends on first, then its own resources and systems."""

    @staticmethod
    def build(mut app: App) raises AppError:
        ...


@fieldwise_init
struct _PluginRecord(TrivialRegisterPassable):
    var type_hash: UInt64
    var built: Bool


@fieldwise_init
struct _StateMachine(TrivialRegisterPassable):
    var begin: _StateStep
    var switch: _StateStep
    var settle: _StateStep


struct App(Movable):
    """Owns a `World`, the systems of each `Stage`, the plugins added so far and the registered state machines."""

    var world: World
    var schedules: ScheduleSet
    var _plugins: Array[_PluginRecord, MAX_PLUGINS]
    var _plugin_count: Int
    var _machines: Array[Optional[_StateMachine], MAX_STATE_MACHINES]
    var _machine_count: Int
    var _started: Bool
    var _hold_events: Bool   # no fixed step has run since the last swap

    def __init__(out self, var world: World) raises AppError:
        """Takes the world and adds `FrameTime` and a 64 Hz `FixedTime`; insert another `FixedTime` to change the rate."""
        self.world = world^
        self.schedules = ScheduleSet()
        self._plugins = Array[_PluginRecord, MAX_PLUGINS](fill=_PluginRecord(0, False)); self._plugin_count = 0
        self._machines = Array[Optional[_StateMachine], MAX_STATE_MACHINES](fill=None); self._machine_count = 0
        self._started = False; self._hold_events = False
        self.insert_resource(FrameTime(0.0, 0))
        self.insert_resource(FixedTime())

    def add_plugin[P: Plugin](mut self) raises AppError -> Bool:
        """Builds `P` unless it was added before. Returns whether it was built, and raises on a dependency cycle.
        A failed build leaves its earlier registrations behind, so discard the `App` instead of retrying."""
        comptime assert "<unprintable>" not in reflect[P].name(), (
            "a plugin is identified by its type name, which does not show function parameters"
        )
        comptime type_hash = schema_hash_of[P]()
        for i in range(self._plugin_count):
            if self._plugins[i].type_hash == type_hash:
                if not self._plugins[i].built:
                    raise AppError.plugin_cycle
                return False
        if self._plugin_count == MAX_PLUGINS:
            raise AppError.capacity_exceeded
        var slot = self._plugin_count
        self._plugins[slot] = _PluginRecord(type_hash, False)
        self._plugin_count += 1
        P.build(self)
        self._plugins[slot].built = True
        return True

    def insert_resource[T: Movable & Deinitable](mut self, var value: T) raises AppError:
        if not self.world.insert_resource(value^):
            raise AppError.capacity_exceeded

    def add_system[func: def(mut SystemCtx) thin -> None, *Ts: AccessMarker](
        mut self, slot: StageSlot, flush_after: Bool = False
    ) raises AppError:
        """Adds a system with declared access; resources named in `Ts` must have been inserted."""
        self.schedules.add_system[func, *Ts](self.world, slot, flush_after)

    def add_exclusive_system[func: def(mut World) thin -> None](mut self, slot: StageSlot) raises AppError:
        """Adds a system that has the whole `World`, for queries, resources and events."""
        self.schedules.add_exclusive_system[func](slot)

    def init_state[S: TrivialRegisterPassable & Equatable](mut self, initial: S) raises AppError -> Bool:
        """Adds `State[S]` and `NextState[S]`. A second call keeps the first machine and returns False."""
        if self.world.resource[State[S]]():
            return False
        if self._machine_count == MAX_STATE_MACHINES:
            raise AppError.capacity_exceeded
        self.insert_resource(NextState[S](initial))
        self.insert_resource(State[S](initial))
        self._machines[self._machine_count] = _StateMachine(_begin_transition[S], _switch_state[S], _settle_state[S])
        self._machine_count += 1
        return True

    def update(mut self, dt: Float64):
        """Runs one frame of `dt` seconds, clamped to 0.25 s; a negative or non-finite `dt` counts as zero."""
        var delta = _frame_seconds(dt)
        ref time = self.world.resource_mut[FrameTime]().value().get()
        time.delta_seconds = delta; time.frame += 1
        if delta == 0.0 or not self._hold_events:
            self.world.swap_events()
            self._hold_events = delta > 0.0 and self.schedules.system_count(Stage.fixed_update) > 0
        if not self._started:
            self._started = True
            _ = self.schedules.run(Stage.startup, self.world)
        self._apply_transitions()
        _ = self.schedules.run(Stage.first, self.world)
        self.world.resource_mut[FixedTime]().value().get()._accumulate(delta)
        while self.world.resource_mut[FixedTime]().value().get()._advance():
            _ = self.schedules.run(Stage.fixed_update, self.world)
            self._hold_events = False
        _ = self.schedules.run(Stage.update, self.world)
        _ = self.schedules.run(Stage.post_update, self.world)
        _ = self.schedules.run(Stage.last, self.world)

    def _apply_transitions(mut self):
        var changing = False
        for i in range(self._machine_count):
            changing = self._machines[i].value().begin(self.world) or changing
        if not changing:
            return
        _ = self.schedules.run(Stage.state_exit, self.world)
        for i in range(self._machine_count):
            _ = self._machines[i].value().switch(self.world)
        _ = self.schedules.run(Stage.state_enter, self.world)
        for i in range(self._machine_count):
            _ = self._machines[i].value().settle(self.world)
