"""A project binds its own input map and keeps settings between sessions, through the ticks that both hosts run.

Run it from the root of the repository: the scene is that of examples/project.
"""

from std.benchmark import keep
from std.ffi import external_call
from std.hash import Hasher
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.utils import StaticTuple

from abi.host import FileEntry, FileTable, FrameState, HostIoTable
from anim_runtime.skin_runtime import SkinRuntime
from audio import MalphasAudioWorld
from ecs import SavedState, SessionState, StateReader, StateWriter, World
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, INPUT_EVENT_NONE, InputActionMap
from physics import PhysicsWorld, physics_world_destroy
from scene.gpu_slots import world_from_hook
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    FIXED_DT, HudBuffer, LogText, ProjectIo, SessionTape, SimClock, SimHost, SystemsTick, make_third_person_input_map, sim_bind_input,
    sim_change_scene, sim_enter_scene, sim_load_game, sim_load_settings, sim_save_game, sim_settings_note, sim_step_frame,
    sim_store_settings, sim_world_destroy, sim_write_save,
)
from sim_runtime.project_manifest import project_file_path
from sim_runtime.settings import SETTINGS_MAX_BYTES
from vfs.vfs import vfs_fnv1a_64_span, vfs_wr_u64_span

comptime AT_FDCWD: Int32 = -100
comptime FIRE: Int = 2
comptime K: UInt32 = UInt32(ord("K"))
comptime FOLDER: Int = 512  # Offsets in the page of a `Game`
comptime SCRATCH: Int = 1024
comptime SCRATCH_BYTES: UInt64 = 2048
comptime ROOM: Int = Int(SETTINGS_MAX_BYTES) - 48  # What `Volume` can add: 32 bytes of header, 8 of `level` and 8 of checksum


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _read(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var fd = external_call["openat", Int32](AT_FDCWD, path, Int32(0))
    out_size[] = UInt64(max(external_call["lseek", Int](fd, Int(0), Int32(2)), 0))
    _ = external_call["lseek", Int](fd, Int(0), Int32(0))
    var got = external_call["read", Int](fd, dst, Int(cap)) if out_size[] <= cap else -2
    _ = external_call["close", Int32](fd)
    return 0 if got > 0 else Int32(min(got, -1))


def _read_denied(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    """The answer of a host to a file without read permission, which is also the one to a missing file."""
    out_size[] = 0
    return -1


def _read_breaks(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    """A disk that gives the size of a file and then fails to read it."""
    out_size[] = 48
    return -3


def _write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    var fd = external_call["creat", Int32](path, UInt32(0o600))
    var put = external_call["write", Int](fd, data, Int(size))
    _ = external_call["close", Int32](fd)
    return 0 if put == Int(size) else -1


def _rename(
    root: Pointer[UInt8, ImmAnyOrigin], source: Pointer[UInt8, ImmAnyOrigin], target: Pointer[UInt8, ImmAnyOrigin], flags: UInt32
) abi("C") -> Int32:
    var folder = external_call["openat", Int32](AT_FDCWD, root, Int32(0))
    var rc = external_call["renameat", Int32](folder, source, folder, target)
    _ = external_call["close", Int32](folder)
    return rc


def _rename_fails(
    root: Pointer[UInt8, ImmAnyOrigin], source: Pointer[UInt8, ImmAnyOrigin], target: Pointer[UInt8, ImmAnyOrigin], flags: UInt32
) abi("C") -> Int32:
    return -1


def _remove(root: Pointer[UInt8, ImmAnyOrigin], file: Pointer[UInt8, ImmAnyOrigin]) abi("C") -> Int32:
    var folder = external_call["openat", Int32](AT_FDCWD, root, Int32(0))
    var rc = external_call["unlinkat", Int32](folder, file, Int32(0))
    _ = external_call["close", Int32](folder)
    return rc


def _list(
    root: Pointer[UInt8, ImmAnyOrigin], folder: Pointer[UInt8, ImmAnyOrigin],
    files: Optional[Pointer[FileEntry, MutUntrackedOrigin]], capacity: UInt32,
) abi("C") -> Int32:
    return -1


def _list_settings(
    root: Pointer[UInt8, ImmAnyOrigin], folder: Pointer[UInt8, ImmAnyOrigin],
    files: Optional[Pointer[FileEntry, MutUntrackedOrigin]], capacity: UInt32,
) abi("C") -> Int32:
    """A folder with a saved game and the settings."""
    for i in range(2):
        var name = (StaticString("settings.mset") if i == 1 else StaticString("save.msave")).as_bytes()
        var entry = FileEntry(StaticTuple[UInt8, 64](fill=0), 48, 1)
        for k in range(len(name)): entry.name[k] = name[k]
        files.value()[unsafe_offset=i] = entry
    return 2


@fieldwise_init
struct Seen(SessionState, TrivialRegisterPassable):
    """What the last tick read of `FIRE`, and whether the next one binds it to K."""

    var bind: Bool
    var down: Bool
    var pressed: Bool


def _play(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    ref w = world_from_hook(world)
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    var kept = w.resource[Seen]()
    var bind = kept.value().get().bind if kept else False
    if bind:
        var map = make_third_person_input_map()
        _ = map.rebind_key_action(FIRE, K)
        bind = not sim_bind_input(w, map)
    _ = w.insert_resource(Seen(bind, held.action_down(FIRE), held.action_just_pressed(FIRE)))
    return 0


struct Volume(Movable, SavedState):
    """A level, and as many zeros as a test wants."""

    comptime STATE_NAME: StaticString = "test.volume"
    var level: UInt64
    var zeros: Int

    def __init__(out self, level: UInt64, zeros: Int = 0):
        self.level = level
        self.zeros = zeros

    def __init__(out self, mut data: StateReader):
        self.level = data.read[UInt64]()
        self.zeros = data.remaining
        for _ in range(self.zeros): _ = data.read[UInt8]()

    def save(self, mut data: StateWriter):
        data.write(self.level)
        for _ in range(self.zeros): data.write(UInt8(0))

    def __hash__(self, mut hasher: Some[Hasher]):
        self.level.__hash__(hasher)


struct WideVolume(Movable, SavedState):
    """The same name with more fields, as in a later build of the project."""

    comptime STATE_NAME: StaticString = "test.volume"
    var levels: SIMD[DType.uint64, 2]

    def __init__(out self, mut data: StateReader):
        var left = data.read[UInt64]()
        self.levels = SIMD[DType.uint64, 2](left, data.read[UInt64]())

    def save(self, mut data: StateWriter):
        data.write(self.levels[0])
        data.write(self.levels[1])

    def __hash__(self, mut hasher: Some[Hasher]):
        self.levels[0].__hash__(hasher)


def _root() -> Pointer[UInt8, ImmAnyOrigin]:
    return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(StaticString("examples/project\0").unsafe_ptr()))


struct Game(Movable):
    """What a host keeps of a running project. The page holds the tables, the folder of the saves and the scratch."""

    var page: Pointer[UInt8, MutUntrackedOrigin]
    var world: World
    var physics: PhysicsWorld
    var audio: MalphasAudioWorld
    var skin: SkinRuntime
    var keys: InputActionMap
    var clock: SimClock
    var frame: FrameState
    var host: SimHost

    def __init__(out self) raises:
        var page = _alloc(4096, 64).value().unsafe_bitcast[UInt8]()
        var name = StaticString("/tmp/malphas-input-XXXXXX").as_bytes()  # mkdtemp rewrites it in place.
        for i in range(len(name)): page[unsafe_offset=FOLDER + i] = name[i]
        assert_true(external_call["mkdtemp", Int](page.unsafe_offset(FOLDER)) != 0)
        page.unsafe_bitcast[FileTable]()[] = FileTable(_remove, _rename, _list, UInt64(Int(page) + FOLDER))
        var io = page.unsafe_offset(64).unsafe_bitcast[HostIoTable]()
        io[] = HostIoTable(_read, _write, 0, 0, 0, UInt64(Int(page)))
        var function: SystemsTick = _play
        var tick = Pointer(to=function).unsafe_bitcast[UInt64]()[]
        keep(function)
        var service = ProjectIo(io[], UInt64(Int(_root())), tick, 1, 0, StaticTuple[UInt8, 80](fill=0))
        self.page = page
        self.world = World.empty()
        self.physics = PhysicsWorld.empty()
        self.audio = MalphasAudioWorld.empty()
        self.skin = SkinRuntime.empty()
        self.keys = make_third_person_input_map()
        self.clock = SimClock()
        self.frame = FrameState(
            0, 0.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        )
        self.frame.io_table_ptr = UInt64(Int(io))
        self.host = SimHost(
            service, _root().unsafe_origin_cast[ImmUntrackedOrigin](), UInt64(Int(page) + SCRATCH), SCRATCH_BYTES, HudBuffer(),
            0, 0, 0, 0, True, False, True, False, None,
        )
        assert_true(self.clock.blend.reserve(_alloc))
        assert_equal(scene_world_init(self.world, _alloc, 1, 256, _free), Int32(0))
        assert_true(sim_change_scene(self.world, "main"))
        self.enter()

    def files(self) -> Pointer[FileTable, MutUntrackedOrigin]:
        return self.page.unsafe_bitcast[FileTable]()

    def folder(self) -> Pointer[UInt8, ImmAnyOrigin]:
        return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(self.page) + FOLDER)

    def enter(mut self) raises:
        """Loads what the project asked for."""
        var note = LogText(); var save_note = LogText()
        var entered = sim_enter_scene(
            self.world, self.physics, self.audio, self.skin, self.keys, self.clock, self.frame, _root(), _alloc, _free, note,
            save_note,
        )
        assert_true(Bool(entered), String(note.view()))
        _free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(entered.value().ptr)), entered.value().cap)

    def tick(mut self, kind: UInt32 = INPUT_EVENT_NONE, code: UInt32 = K) raises -> Seen:
        """A frame of one tick with an event before it."""
        self.clock.open_input(self.keys, 0)
        self.keys.push_event(kind, code, 0.0, 0.0)
        var tape = SessionTape()
        assert_equal(sim_step_frame(
            self.world, self.physics, self.audio, self.skin, self.keys, self.clock, tape, self.frame, self.host, FIXED_DT,
        ), 1)
        return self.world.resource[Seen]().value().get()

    def path(self) -> Array[UInt8, 304]:
        return project_file_path(self.folder(),StaticString("settings.mset").as_bytes())

    def settings_file(self) raises -> List[UInt8]:
        var bytes = List[UInt8](length=Int(SETTINGS_MAX_BYTES), fill=0)
        var size = UInt64(0)
        var path = self.path()
        assert_equal(self.host.service.value().base.read_file(path.unsafe_ptr().as_imm(), Span(bytes), size), Int32(0))
        keep(path)
        bytes.resize(Int(size), 0)
        return bytes^

    def put_settings_file(self, bytes: List[UInt8]) raises:
        var path = self.path()
        assert_equal(self.host.service.value().base.write_file(path.unsafe_ptr().as_imm(), Span(bytes)), Int32(0))
        keep(path)

    def close(mut self) raises:
        """Also fails if a temporary file is left in the folder."""
        var folder = self.folder()
        for name in [StaticString("settings.mset\0"), StaticString("slot1.msave\0")]: _ = _remove(folder, name.unsafe_ptr())
        assert_equal(external_call["rmdir", Int32](folder), 0)
        physics_world_destroy(self.physics, _free)
        self.clock.blend.release(_free)
        sim_world_destroy(self.world, _free)
        _free(self.page.unsafe_bitcast[NoneType](), 4096)


def test_bound_map_acts_from_the_next_tick() raises:
    """K is down before the bind, in the tick that binds and after it, and only a new press counts as one."""
    var game = Game()
    var seen = game.tick(INPUT_EVENT_KEY)
    assert_false(seen.down or game.clock.keys_bound)  # R still restarts.
    assert_true(game.world.insert_resource(Seen(True, False, False)))
    seen = game.tick()
    assert_false(seen.down or seen.pressed or seen.bind)
    assert_true(game.clock.keys_bound)
    for _ in range(3):
        seen = game.tick()
        assert_true(seen.down and not seen.pressed)
    assert_false(game.tick(INPUT_EVENT_KEY_UP).down)
    seen = game.tick(INPUT_EVENT_KEY)
    assert_true(seen.down and seen.pressed)
    game.close()


def test_bound_map_survives_scenes_and_loads() raises:
    var game = Game()
    _ = game.tick(INPUT_EVENT_KEY)
    assert_true(game.world.insert_resource(Seen(True, False, False)))
    _ = game.tick()
    assert_true(sim_save_game(game.world, "slot1"))
    var note = LogText()
    assert_true(sim_write_save(
        game.world, game.physics, game.skin, game.clock, game.frame, _root(), _alloc, _free, note), String(note.view()))
    for load in [False, True]:  # The scene that runs is a restart.
        assert_true(sim_load_game(game.world, "slot1") if load else sim_change_scene(game.world, "main"))
        game.enter()
        var seen = game.tick()
        assert_true(seen.down and not seen.pressed and game.clock.keys_bound)
    game.clock.restart()  # Play after a Stop in Workbench
    assert_false(game.clock.keys_bound)
    game.close()


def test_settings_round_trip() raises:
    var game = Game()
    assert_false(sim_store_settings(game.world, Volume(1)))  # No tick has bound the files yet.
    _ = game.tick()
    assert_false(Bool(sim_load_settings[Volume](game.world)))
    assert_equal(sim_settings_note(game.world).byte_length(), 0)  # The first session has no file, which is no fault.
    assert_true(sim_store_settings(game.world, Volume(7)))
    assert_true(sim_store_settings(game.world, Volume(8)))
    assert_true(sim_change_scene(game.world, "main"))
    game.enter()
    _ = game.tick()
    assert_equal(sim_load_settings[Volume](game.world).value().level, 8)

    game.files()[].rename_file_fn = _rename_fails
    assert_false(sim_store_settings(game.world, Volume(9)))
    assert_equal(sim_load_settings[Volume](game.world).value().level, 8)
    game.files()[].save_root = 0  # As on Android
    assert_false(sim_store_settings(game.world, Volume(9)))
    assert_false(Bool(sim_load_settings[Volume](game.world)))
    assert_equal(sim_settings_note(game.world).byte_length(), 0)
    game.close()


def _check_refused(mut game: Game, why: StaticString) raises:
    """None, and one line for the log."""
    assert_false(Bool(sim_load_settings[Volume](game.world)), String(why))
    var note = sim_settings_note(game.world)
    assert_true(note.startswith(why), String(note))
    assert_equal(sim_settings_note(game.world).byte_length(), 0)


def test_settings_size_limit() raises:
    var game = Game()
    _ = game.tick()
    assert_true(sim_store_settings(game.world, Volume(1, ROOM)))
    assert_equal(len(game.settings_file()), Int(SETTINGS_MAX_BYTES))
    assert_false(sim_store_settings(game.world, Volume(2, ROOM + 1)))
    var kept = sim_load_settings[Volume](game.world)
    assert_true(kept.value().level == 1 and kept.value().zeros == ROOM)
    var large = game.settings_file()
    large.append(0)
    game.put_settings_file(large)
    _check_refused(game, "settings.mset is over 64 KiB")
    game.close()


def test_unreadable_settings_give_none() raises:
    var game = Game()
    _ = game.tick()
    assert_true(sim_store_settings(game.world, Volume(7)))
    var good = game.settings_file()
    assert_equal(len(good), 48)
    # Offset and value of a u32, whether the checksum matches it, and the start of the line in the log.
    var cases: List[Tuple[Int, UInt32, Bool, StaticString]] = [
        (0, UInt32(0), True, StaticString("settings.mset is damaged")),
        (8, UInt32(0), True, StaticString("settings.mset is damaged")),
        (8, UInt32(2), False, StaticString("settings.mset needs a newer Malphas")),
        (12, UInt32(1), True, StaticString("settings.mset needs a newer Malphas")),
        (16, UInt32(0), True, StaticString("settings.mset does not fit its type")),
        (24, UInt32(9), True, StaticString("settings.mset is damaged")),
        (32, UInt32(6), False, StaticString("settings.mset is damaged")),
    ]
    for case_ in cases:
        var bad = good.copy()
        for i in range(4): bad[case_[0] + i] = UInt8((case_[1] >> UInt32(8 * i)) & 0xFF)
        if case_[2]: _ = vfs_wr_u64_span(Span(bad), 40, vfs_fnv1a_64_span(Span(bad)[0:40].as_imm()))
        game.put_settings_file(bad)
        _check_refused(game, case_[3])
    for size in [1, 39, 47]:
        var short = good.copy()
        short.resize(size, 0)
        game.put_settings_file(short)
        _check_refused(game, "settings.mset is damaged")
    assert_false(Bool(sim_load_settings[Volume](game.world)))
    assert_true(sim_store_settings(game.world, Volume(7)))
    assert_equal(sim_load_settings[Volume](game.world).value().level, 7)
    assert_true(sim_settings_note(game.world).startswith("settings.mset is damaged"))  # A later load keeps the line.
    assert_false(Bool(sim_load_settings[WideVolume](game.world)))
    assert_true(sim_settings_note(game.world).startswith("settings.mset does not fit its type"))
    assert_equal(sim_load_settings[Volume](game.world).value().level, 7)
    game.close()


def test_settings_that_the_host_cannot_read_give_a_line() raises:
    """A file without read permission looks like a missing one, except in the list of its folder."""
    var game = Game()
    _ = game.tick()
    var io = game.page.unsafe_offset(64).unsafe_bitcast[HostIoTable]()
    for listed in [False, True]:
        for breaks in [False, True]:
            if listed: game.files()[].list_files_fn = _list_settings
            io[].read_file_fn = _read_denied
            if breaks: io[].read_file_fn = _read_breaks
            game.host.service.value().base = io[]
            _ = game.tick()
            if listed or breaks:
                _check_refused(game, "Cannot read settings.mset")
            else:
                assert_false(Bool(sim_load_settings[Volume](game.world)))
                assert_equal(sim_settings_note(game.world).byte_length(), 0)
    game.close()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
