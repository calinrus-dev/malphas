"""A recorded Play session gives another world the same ticks at another frame rate, and a bad recording is refused.

Run it from the root of the repository: the scene is that of examples/project.
"""

from std.benchmark import keep
from std.hash import Hashable, Hasher
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_true

from abi.host import HostIoTable
from ecs import SessionState, World
from input import (
    FNV64_OFFSET_BASIS, INPUT_EVENT_GAMEPAD_AXIS, INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, INPUT_EVENT_POINTER_BTN,
    INPUT_EVENT_POINTER_DELTA, INPUT_EVENT_POINTER_MOV, INPUT_KEY_SPACE, INPUT_MOD_SHIFT, INPUT_MOUSE_LEFT,
    INPUT_MOUSE_RELEASE_BIT, INPUT_PAD_AXIS_LX, InputActionMap, RawInputEvent, RecordedInput,
)
from scene.gpu_slots import world_from_hook
from sim_runtime import (
    FIXED_DT, SessionTape, SystemsTick, TapeMode, sim_change_scene, sim_hud, sim_scene_requested, sim_step_frame,
)
from sim_runtime.replay import (
    REPLAY_EVENT_BYTES, REPLAY_HEADER_BYTES, ReplayCheckpoint, ReplayHeader, ReplayStatus, replay_decode, replay_encode,
    replay_encoded_size, replay_fnv64_mix_f32, replay_fnv64_mix_u32, sim_state_hash,
)
from sim_runtime.session_tape import TAPE_MAX_BYTES, TAPE_VIEW
from sim_runtime.project_manifest import project_file_path
from test_project_input import Game, _alloc, _free, _remove, _root, _write

comptime FRAMES: Int = 400  # At 144 Hz, 166 ticks
comptime SCENE_TICK: UInt64 = 100


@fieldwise_init
struct Trace(Hashable, SessionState, TrivialRegisterPassable):
    """A hash of all that the ticks of a session read from their host."""

    var seen: UInt64
    var ticks: UInt64

    def __hash__(self, mut hasher: Some[Hasher]):
        self.seen.__hash__(hasher)


def _trace(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    ref w = world_from_hook(world)
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    var trace = Trace(FNV64_OFFSET_BASIS, 0)
    var kept = w.resource[Trace]()
    if kept: trace = kept.value().get()
    var hud = sim_hud(w).value()[].copy()
    var masks: Array[UInt32, 6] = [
        held.action_down_mask, held.action_prev_mask, held.action_edge_pressed_mask, held.action_edge_released_mask,
        held.modifiers, UInt32(hud.input.over_hud),
    ]
    var values: Array[Float32, 8] = [
        held.mouse_x, held.mouse_y, held.mouse_dx, held.mouse_dy, held.gamepad_axes[0], hud.width, hud.height, hud.input.x,
    ]
    for i in range(6): trace.seen = replay_fnv64_mix_u32(trace.seen, masks[i])
    for i in range(8): trace.seen = replay_fnv64_mix_f32(trace.seen, values[i])
    trace.ticks += 1
    if trace.ticks == SCENE_TICK: _ = sim_change_scene(w, "main")
    _ = w.insert_resource(trace)
    return 0


def _open(width: UInt32) raises -> Game:
    var game = Game()
    var function: SystemsTick = _trace
    game.host.service.value().tick = Pointer(to=function).unsafe_bitcast[UInt64]()[]
    keep(function)
    game.host.hud.reserve(_alloc)
    game.host.hud_width = width
    game.host.hud_height = 360
    return game^


def _close(mut game: Game, mut tape: SessionTape) raises:
    tape.release(_free)
    game.host.hud.release(_free)
    game.close()


def _step(mut game: Game, mut tape: SessionTape, seconds: Float32) raises:
    _ = sim_step_frame(
        game.world, game.physics, game.audio, game.skin, game.keys, game.clock, tape, game.frame, game.host, seconds,
    )
    if sim_scene_requested(game.world): game.enter()


def _hash(game: Game) -> UInt64:
    return sim_state_hash(game.world, game.physics, game.skin, game.clock.ticks)


def _live(mut game: Game, mut tape: SessionTape, modifiers: UInt32, events: List[RawInputEvent], seconds: Float32) raises:
    game.clock.open_input(game.keys, modifiers)
    tape.ingest(game.keys, modifiers, events.unsafe_ptr(), len(events))
    _step(game, tape, seconds)


def _saved(game: Game, tape: SessionTape) raises -> List[UInt8]:
    """The bytes of the file that a finished tape writes, which goes away again."""
    ref io = game.host.service.value().base
    var path = project_file_path(game.folder(), StaticString("walk.mlrp").as_bytes())
    assert_true(tape.save(io, path.unsafe_ptr().as_imm(), _alloc, _free))
    var file = List[UInt8](length=tape.size(), fill=0)
    var size = UInt64(0)
    assert_equal(io.read_file(path.unsafe_ptr().as_imm(), Span(file), size), Int32(0))
    assert_equal(Int(size), tape.size())
    keep(path)
    assert_equal(_remove(game.folder(), StaticString("walk.mlrp\0").unsafe_ptr()), Int32(0))
    return file^


def _session(mut game: Game, mut tape: SessionTape) raises:
    """Pointer, button, gamepad, keys, dropped input, another HUD and a scene change."""
    assert_true(tape.make_room(_alloc, _free))
    tape.mode = TapeMode.recording
    assert_true(tape.begin(game.world))
    for i in range(FRAMES):
        assert_true(tape.make_room(_alloc, _free))
        if i == 200: game.host.hud_width = 800
        if i == 210: game.host.hud_x = 24
        if i == 220: game.host.hud_pointer = False
        if 150 <= i < 156:  # Two ticks, with a press that the first of them still sees as held
            tape.drop()
            game.clock.drop_input(game.keys)
            _step(game, tape, 1.0 / 144.0)
            continue
        var events = List[RawInputEvent]()
        var at = Float32(i)
        for half in range(2):
            var kind = INPUT_EVENT_POINTER_DELTA if i >= 300 else INPUT_EVENT_POINTER_MOV
            events.append(RawInputEvent(kind, 0, 20.0 + at * 0.5 + Float32(half) * 0.25, 30.0 + at * 0.25))
        if i == 20: events.append(RawInputEvent(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 30.0, 35.0))
        if i == 30: events.append(RawInputEvent(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT | INPUT_MOUSE_RELEASE_BIT, 35.0, 37.5))
        if i == 40: events.append(RawInputEvent(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LX, 0.5, 0.0))
        if i == 149: events.append(RawInputEvent(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0))
        if i == 156: events.append(RawInputEvent(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0))
        _live(game, tape, INPUT_MOD_SHIFT if 80 <= i < 120 else UInt32(0), events, 1.0 / 144.0)
    tape.finish(_hash(game))


def _replay(mut tape: SessionTape, file: List[UInt8], check: Bool) raises -> UInt64:
    """Runs a file in a world of its own, at 30 Hz and with a host of another size. Returns the last state hash."""
    var game = _open(320)
    tape = SessionTape()
    assert_equal(tape.decode(Span(file), check, _alloc, _free), "")
    assert_equal(tape.begin(World.empty()), not check)  # Only a replay that compares hashes needs the recorded world.
    assert_true(tape.begin(game.world))
    while not tape.over(): _step(game, tape, 1.0 / 30.0)
    var last = _hash(game)
    tape.finish(last)
    _close(game, tape)
    return last


def _encoded(header: ReplayHeader, events: List[RecordedInput], checks: List[ReplayCheckpoint]) raises -> List[UInt8]:
    var file = List[UInt8](length=replay_encoded_size(len(events), len(checks)), fill=0)
    var written = 0
    assert_true(replay_encode(header, Span(events), Span(checks), Span(file), written) == ReplayStatus.ok)
    return file^


def test_replay_ends_in_the_recorded_state() raises:
    var game = _open(640)
    var tape = SessionTape()
    _session(game, tape)
    assert_true(tape.mode == TapeMode.recorded)
    var ticks = tape.ticks
    assert_true(UInt32(160) < ticks < UInt32(175))
    assert_true(tape.size() < REPLAY_HEADER_BYTES + 220 * REPLAY_EVENT_BYTES)  # The motion of a tick is one event.
    var file = _saved(game, tape)
    var last = _hash(game)
    _close(game, tape)

    assert_equal(_replay(tape, file, True), last)
    assert_true(tape.mode == TapeMode.replayed)
    assert_equal((tape.ticks, tape.mismatch), (ticks, UInt32(0)))

    # One motion between ticks 60 and 120 differs.
    var header = ReplayHeader.empty()
    var events = List[RecordedInput](length=220, fill=RecordedInput(0, 0, RawInputEvent(0, 0, 0.0, 0.0)))
    var checks = List[ReplayCheckpoint](length=8, fill=ReplayCheckpoint.empty())
    assert_true(replay_decode(Span(file), header, Span(events), Span(checks)) == ReplayStatus.ok)
    events.resize(Int(header.event_count), RecordedInput(0, 0, RawInputEvent(0, 0, 0.0, 0.0)))
    checks.resize(Int(header.checkpoint_count), ReplayCheckpoint.empty())
    for i in range(len(events)):
        if events[i].tick == 80 and events[i].event.kind == INPUT_EVENT_POINTER_MOV: events[i].event.x += 1.0
    var changed = _encoded(header, events, checks)
    _ = _replay(tape, changed, True)
    assert_true(tape.mode == TapeMode.diverged)
    assert_equal((tape.ticks, tape.mismatch), (UInt32(120), UInt32(120)))
    assert_true(_replay(tape, changed, False) != last)
    assert_true(tape.mode == TapeMode.replayed)
    assert_equal(tape.ticks, ticks)


def _no_pages(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    return None


def _read_huge(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    out_size[] = TAPE_MAX_BYTES + 1
    return -2


def _problem(file: Span[UInt8, _]) -> StaticString:
    """Of a host without memory, so that only a file that passes every check before an allocation runs out of it."""
    var tape = SessionTape()
    return tape.decode(file, True, _no_pages, _free)


def test_bad_files_allocate_nothing() raises:
    var header = ReplayHeader.empty()
    header.tick_count = 10
    header.checkpoint_interval = 60
    var events: List[RecordedInput] = [RecordedInput(3, 0, RawInputEvent(INPUT_EVENT_KEY, 65, 0.0, 0.0))]
    var none = List[ReplayCheckpoint]()
    var file = _encoded(header, events, none)
    assert_equal(_problem(Span(file)), "Out of memory for the recording")
    for version in [1, 3]:
        file[8] = UInt8(version)
        assert_equal(_problem(Span(file)), "The recording is of another Malphas version")
    file[8] = 2
    for size in [0, REPLAY_HEADER_BYTES - 1, REPLAY_HEADER_BYTES, len(file) - 1]:
        assert_equal(_problem(Span(file)[:size]), "The recording is damaged")
    for at in [0, 24, 35, 48, 56, REPLAY_HEADER_BYTES, len(file) - 1]:  # 35 asks for over 4 billion events.
        file[at] ^= 0xFF
        assert_equal(_problem(Span(file)), "The recording is damaged")
        file[at] ^= 0xFF
    header.tick_count = 60  # Without its checkpoint
    var unmarked = _encoded(header, events, none)
    assert_equal(_problem(Span(unmarked)), "The recording is damaged")

    # A hash that fits does not make the events fit.
    header.tick_count = 10
    var nan = Float32(0.0) / Float32(0.0)
    var bad: List[RecordedInput] = [
        RecordedInput(10, 0, RawInputEvent(INPUT_EVENT_KEY, 65, 0.0, 0.0)),
        RecordedInput(3, 0, RawInputEvent(INPUT_EVENT_POINTER_MOV, 0, nan, 0.0)),
        RecordedInput(3, 0, RawInputEvent(TAPE_VIEW, 0, -1.0, 0.0)),
    ]
    for i in range(len(bad)):
        events[0] = bad[i]
        var tape = SessionTape()
        var wrong = _encoded(header, events, none)
        assert_equal(tape.decode(Span(wrong), True, _alloc, _free), "The recording is damaged")
        assert_true(tape.mode == TapeMode.idle)
        tape.release(_free)

    var io = HostIoTable(_read_huge, _write, 0, 0, 0)
    assert_equal(io.file_size(_root()), TAPE_MAX_BYTES + 1)
    var tape = SessionTape()
    assert_equal(tape.load(io, _root(), True, _no_pages, _free), "The recording is over 4 MiB")


def test_full_tape_stops() raises:
    """The game goes on without it, and what it has is a whole recording."""
    var game = _open(640)
    var tape = SessionTape()
    tape.mode = TapeMode.recording
    var events = List[RawInputEvent]()
    for i in range(64):
        events.append(RawInputEvent(INPUT_EVENT_KEY_UP if i % 2 != 0 else INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0))
    while tape.make_room(_alloc, _free): _live(game, tape, 0, events, FIXED_DT)
    var ticks = tape.ticks
    tape.finish(_hash(game))
    assert_true(tape.mode == TapeMode.recorded)
    var size = tape.size()
    assert_true(TAPE_MAX_BYTES - 4096 < UInt64(size) <= TAPE_MAX_BYTES)
    _live(game, tape, 0, events, FIXED_DT)
    assert_equal((tape.size(), tape.ticks), (size, ticks))
    var file = _saved(game, tape)
    var again = SessionTape()
    assert_equal(again.decode(Span(file), True, _alloc, _free), "")
    assert_equal(again.header.tick_count, ticks)
    again.release(_free)
    _close(game, tape)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
