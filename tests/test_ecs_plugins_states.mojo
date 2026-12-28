"""Plugins, stages, the fixed-timestep clock and state machines through the safe `ecs` exports."""

from std.ffi import external_call
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from ecs import (
    App, AppError, EventReader, FixedTime, FrameTime, Mut, NextState, PagePtr, Plugin, Read, ReadRes, Stage,
    State, SystemCtx, World, on_enter, on_exit, run_if_state,
)
from ecs.registry import EVENT_CHANNEL_CAP


def _test_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var a = max(UInt64(align), 64)
    var s = (size + a - 1) & ~(a - 1)
    var p = external_call["aligned_alloc", PagePtr](a, s)
    if Int(p) == 0:
        return None
    _ = external_call["memset", PagePtr](p, Int32(0), s)
    return p


def _test_free(ptr: PagePtr, size: UInt64) abi("C"):
    _ = size
    external_call["free", NoneType](ptr)


def _build_app[setup: def(mut App) raises AppError thin -> None]() raises -> App:
    var world: World
    try:
        world = World.create(_test_alloc, _test_free, max_entities=256)
    except e:
        raise Error("World.create failed")
    try:
        var app = App(world^)
        app.insert_resource(Trace())
        setup(app)
        return app^
    except e:
        raise Error("App setup failed")


# =========================================================================
# Trace of the systems that ran
# =========================================================================
struct Trace(Copyable):
    var codes: Array[UInt8, 128]
    var count: Int

    def __init__(out self):
        self.codes = Array[UInt8, 128](fill=0); self.count = 0


def _log[code: StaticString](mut world: World):
    ref trace = world.resource_mut[Trace]().value().get()
    trace.codes[trace.count] = code.as_bytes()[0]
    trace.count += 1


def _take_trace(mut app: App) -> String:
    """Returns what ran since the last call."""
    var out = String()
    ref trace = app.world.resource_mut[Trace]().value().get()
    for i in range(trace.count):
        out += chr(Int(trace.codes[i]))
    trace.count = 0
    return out


# =========================================================================
# Plugins
# =========================================================================
struct CorePlugin(Plugin):
    @staticmethod
    def build(mut app: App) raises AppError:
        app.add_exclusive_system[_log["c"]](Stage.update)


struct PhysicsPlugin(Plugin):
    @staticmethod
    def build(mut app: App) raises AppError:
        _ = app.add_plugin[CorePlugin]()
        app.add_exclusive_system[_log["p"]](Stage.update)


struct GamePlugin(Plugin):
    @staticmethod
    def build(mut app: App) raises AppError:
        _ = app.add_plugin[PhysicsPlugin]()
        _ = app.add_plugin[CorePlugin]()
        app.add_exclusive_system[_log["g"]](Stage.update)


struct CycleA(Plugin):
    @staticmethod
    def build(mut app: App) raises AppError:
        _ = app.add_plugin[CycleB]()


struct CycleB(Plugin):
    @staticmethod
    def build(mut app: App) raises AppError:
        _ = app.add_plugin[CycleA]()


def _setup_plugins(mut app: App) raises AppError:
    if app.add_plugin[GamePlugin]() and not app.add_plugin[GamePlugin]() and not app.add_plugin[CorePlugin]():
        app.add_exclusive_system[_log["."]](Stage.last)


def test_plugins_build_once_after_their_dependencies() raises:
    var app = _build_app[_setup_plugins]()
    app.update(0.0)
    assert_equal(_take_trace(app), "cpg.")


def _setup_nothing(mut app: App) raises AppError:
    pass


def _declared(mut ctx: SystemCtx):
    pass


def test_registration_errors() raises:
    var app = _build_app[_setup_nothing]()
    var errors = List[AppError]()
    try:
        _ = app.add_plugin[CycleA]()
    except e:
        errors.append(e)
    try:
        app.add_system[_declared, ReadRes[Missing]](Stage.update)
    except e:
        errors.append(e)
    try:
        for _ in range(33):
            app.add_exclusive_system[_log["x"]](Stage.update)
    except e:
        errors.append(e)
    assert_equal(len(errors), 3)
    assert_true(errors[0] == AppError.plugin_cycle)
    assert_true(errors[1] == AppError.not_registered)
    assert_true(errors[2] == AppError.capacity_exceeded)


# =========================================================================
# Stages & fixed timestep
# =========================================================================
def _setup_stages(mut app: App) raises AppError:
    # Registered backwards: the stage decides the order.
    app.add_exclusive_system[_log["L"]](Stage.last)
    app.add_exclusive_system[_log["P"]](Stage.post_update)
    app.add_exclusive_system[_log["U"]](Stage.update)
    app.add_exclusive_system[_log["x"]](Stage.fixed_update)
    app.add_exclusive_system[_log["F"]](Stage.first)
    app.add_exclusive_system[_log["S"]](Stage.startup)
    app.insert_resource(FixedTime(hz=50))


def test_stages_run_in_order_with_whole_fixed_steps() raises:
    var app = _build_app[_setup_stages]()
    var nan = Float64(0.0) / Float64(0.0)
    # dt, trace, steps so far. The step is 20 ms and a frame is clamped to 250 ms.
    var frames: List[Tuple[Float64, String, Int]] = [
        (0.0, "SFUPL", 0),
        (0.019, "FUPL", 0),
        (0.001, "FxUPL", 1),
        (0.05, "FxxUPL", 3),
        (0.01, "FxUPL", 4),
        (-1.0, "FUPL", 4),
        (nan, "FUPL", 4),
        (100.0, "FxxxxxxxxxxxxUPL", 16),
        (0.01, "FxUPL", 17),
    ]
    for i in range(len(frames)):
        app.update(frames[i][0])
        assert_equal(_take_trace(app), frames[i][1])
        assert_equal(app.world.resource[FixedTime]().value().get().ticks(), UInt64(frames[i][2]))
    assert_equal(app.world.resource[FrameTime]().value().get().frame, UInt64(len(frames)))
    assert_almost_equal(app.world.resource[FixedTime]().value().get().overstep(), 0.0, atol=1e-12)


def test_equal_rates_step_once_per_frame() raises:
    var app = _build_app[_setup_nothing]()
    for hz in [30, 60, 64, 144]:
        _ = app.world.insert_resource(FixedTime(hz=UInt32(hz)))
        for _ in range(1000):
            app.update(1.0 / Float64(hz))
        assert_equal(app.world.resource[FixedTime]().value().get().ticks(), UInt64(1000))


# =========================================================================
# Declared access, events and commands
# =========================================================================
@fieldwise_init
struct Pos(TrivialRegisterPassable):
    var x: Float32


@fieldwise_init
struct Vel(TrivialRegisterPassable):
    var x: Float32


@fieldwise_init
struct Moved(TrivialRegisterPassable):
    var system: UInt32


struct Missing:
    pass


@fieldwise_init
struct Seen(TrivialRegisterPassable):
    var sum: UInt32
    var epoch: UInt32


def _emit[id: UInt32](mut ctx: SystemCtx):
    _ = ctx.commands().emit(Moved(id))


def _integrate(mut world: World):
    var dt = Float32(world.resource[FixedTime]().value().get().step_seconds())
    var q = world.query[Mut[Pos], Read[Vel]]()
    for slab in q.slabs(world):
        slab.fma_all[Pos, Vel](dt)


def _collect(mut world: World):
    var reader = world.event_reader[Moved]()
    var sum: UInt32 = 0
    for ev in reader.read(world):
        sum = sum * 10 + ev.system
    world.resource_mut[Seen]().value().get().sum = sum


def _setup_access(mut app: App) raises AppError:
    _ = app.world.event_writer[Moved]()
    app.insert_resource(Seen(0, 0))
    app.insert_resource(FixedTime(hz=10))
    app.add_system[_emit[1], Mut[Pos]](Stage.update)
    app.add_system[_emit[2], Read[Vel]](Stage.update)
    app.add_exclusive_system[_collect](Stage.update)
    app.add_system[_emit[3], Read[Pos]](Stage.update)
    app.add_exclusive_system[_integrate](Stage.fixed_update)


def test_access_systems_share_waves_and_exclusive_systems_see_their_commands() raises:
    var app = _build_app[_setup_access]()
    var e = app.world.spawn(Pos(1.0), Vel(2.0))
    app.update(0.2)
    assert_almost_equal(app.world.get[Pos](e).value().x, 1.4, atol=1e-6)
    # Systems 1 and 2 ran before the exclusive one, system 3 after it.
    assert_equal(app.world.resource[Seen]().value().get().sum, UInt32(12))
    assert_equal(app.schedules.run(Stage.update, app.world), UInt32(3))


struct Inbox(Copyable):
    var reader: EventReader[Moved]
    var received: Int

    def __init__(out self, reader: EventReader[Moved]):
        self.reader = reader; self.received = 0


def _receive(mut world: World):
    var inbox = world.resource[Inbox]().value().get().copy()
    for _ in inbox.reader.read(world):
        inbox.received += 1
    _ = world.insert_resource(inbox^)


def _setup_inbox(mut app: App) raises AppError:
    app.insert_resource(Inbox(app.world.event_reader[Moved]()))
    app.add_system[_emit[1]](Stage.update)
    app.add_exclusive_system[_receive](Stage.fixed_update)


def test_fixed_systems_receive_every_event_at_a_higher_frame_rate() raises:
    var app = _build_app[_setup_inbox]()
    # Four frames per 64 Hz step; the step of frame 240 precedes the event of that frame.
    for _ in range(240):
        app.update(1.0 / 256.0)
    assert_equal(app.world.resource[Inbox]().value().get().received, 239)


def _noop_fixed(mut world: World):
    pass


def _setup_zero_dt_inbox(mut app: App) raises AppError:
    app.insert_resource(Inbox(app.world.event_reader[Moved]()))
    app.add_system[_emit[1]](Stage.update)
    app.add_exclusive_system[_receive](Stage.update)
    app.add_exclusive_system[_noop_fixed](Stage.fixed_update)


def test_zero_dt_frames_swap_events_with_fixed_systems() raises:
    var app = _build_app[_setup_zero_dt_inbox]()
    var frames = EVENT_CHANNEL_CAP + 16
    for _ in range(frames):
        app.update(0.0)
    assert_equal(app.world.resource[Inbox]().value().get().received, frames)


# =========================================================================
# State machines
# =========================================================================
enum Mode(TrivialRegisterPassable, Equatable):
    case menu
    case play
    case pause


enum Weather(TrivialRegisterPassable, Equatable):
    case menu
    case rain


def _request[mode: Mode](mut world: World):
    world.resource_mut[NextState[Mode]]().value().get().set(mode)


def _setup_states(mut app: App) raises AppError:
    _ = app.init_state(Mode.menu)
    if app.init_state(Mode.play):
        raise AppError.capacity_exceeded
    _ = app.init_state(Weather.menu)
    app.add_exclusive_system[_log["s"]](Stage.startup)
    app.add_exclusive_system[_log["M"]](on_enter[Mode.menu]())
    app.add_exclusive_system[_log["m"]](on_exit[Mode.menu]())
    app.add_exclusive_system[_log["P"]](on_enter[Mode.play]())
    app.add_exclusive_system[_log["p"]](on_exit[Mode.play]())
    app.add_exclusive_system[_log["W"]](on_enter[Weather.menu]())
    app.add_exclusive_system[_log["R"]](on_enter[Weather.rain]())
    app.add_exclusive_system[_log["1"]](run_if_state[Mode.menu](Stage.update))
    app.add_exclusive_system[_log["2"]](run_if_state[Mode.play](Stage.update))
    app.add_exclusive_system[_request[Mode.pause]](on_enter[Mode.pause]())
    app.add_exclusive_system[_log["3"]](run_if_state[Mode.pause](Stage.update))


def test_transitions_exit_switch_enter_between_frames() raises:
    var app = _build_app[_setup_states]()
    app.update(0.0)
    assert_equal(_take_trace(app), "sMW1")

    _request[Mode.play](app.world)
    assert_true(app.world.resource[State[Mode]]().value().get().get() == Mode.menu)
    app.update(0.0)
    assert_equal(_take_trace(app), "mP2")

    # A request for the current value does nothing, and the last of several requests wins.
    _request[Mode.play](app.world)
    app.update(0.0)
    assert_equal(_take_trace(app), "2")
    _request[Mode.menu](app.world)
    _request[Mode.pause](app.world)
    app.update(0.0)
    assert_equal(_take_trace(app), "p3")
    app.update(0.0)
    assert_equal(_take_trace(app), "3")

    # A frame without a transition does not stamp the resource as changed.
    var since = app.world.epoch()
    _ = app.world.advance_epoch()
    app.update(0.0)
    assert_equal(_take_trace(app), "3")
    assert_false(app.world.resource[State[Mode]]().value().is_changed(since))

    # Two machines that change in the same frame share one exit, switch, enter sequence.
    _request[Mode.menu](app.world)
    app.world.resource_mut[NextState[Weather]]().value().get().set(Weather.rain)
    app.update(0.0)
    assert_equal(_take_trace(app), "MR1")


def _setup_startup_request(mut app: App) raises AppError:
    _setup_states(app)
    app.add_exclusive_system[_request[Mode.play]](Stage.startup)


def test_initial_state_is_entered_before_a_startup_request() raises:
    var app = _build_app[_setup_startup_request]()
    app.update(0.0)
    assert_equal(_take_trace(app), "sMW1")
    app.update(0.0)
    assert_equal(_take_trace(app), "mP2")


def _note_epoch(mut ctx: SystemCtx):
    _ = ctx.commands().emit(Moved(ctx.last_epoch))


def _read_epoch(mut world: World):
    var reader = world.event_reader[Moved]()
    for ev in reader.read(world):
        world.resource_mut[Seen]().value().get().epoch = ev.system


def _setup_gated_epoch(mut app: App) raises AppError:
    _ = app.world.event_writer[Moved]()
    app.insert_resource(Seen(0, 0))
    _ = app.init_state(Mode.play)
    app.add_system[_note_epoch](run_if_state[Mode.play](Stage.update))
    app.add_exclusive_system[_read_epoch](run_if_state[Mode.play](Stage.update))


def test_skipped_system_keeps_its_last_epoch() raises:
    var app = _build_app[_setup_gated_epoch]()
    app.update(0.0)
    var paused_at = app.world.epoch()
    _request[Mode.pause](app.world)
    for _ in range(3):
        app.update(0.0)
    _request[Mode.play](app.world)
    app.update(0.0)
    var seen = app.world.resource[Seen]().value().get().epoch
    assert_true(0 < seen <= paused_at)


def test_skipped_system_survives_an_epoch_restart() raises:
    var app = _build_app[_setup_gated_epoch]()
    app.update(0.0)
    app.world.raw_mut().change_epoch = 1000
    app.update(0.0)
    _request[Mode.pause](app.world)
    app.update(0.0)
    app.world.raw_mut().change_epoch = 2   # what `ecs_restart_epochs` does near the end of the counter
    app.update(0.0)
    _request[Mode.play](app.world)
    app.update(0.0)
    assert_equal(app.world.resource[Seen]().value().get().epoch, UInt32(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
