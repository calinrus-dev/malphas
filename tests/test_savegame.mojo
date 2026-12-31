"""A project saves its game and loads it, in Workbench Play and the Player."""

from std.benchmark import keep
from std.ffi import external_call
from std.hash import Hasher
from std.memory import OpaquePointer
from std.sys import argv, size_of
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, FRAME_FLAG_CLOSE_APPROVED, FRAME_FLAG_POINTER_CAPTURE, MESH_POOL_BUILTIN, MOUSE_LEFT,
    FileTable, GpuTelemetry, HostIoTable, HostRenderTable, HostTable,
)
from ecs import Entity, MutRes, ReadRes, SavedState, SessionState, StateReader, StateWriter, SystemCtx, World
from ecs.planar_meta import schema_hash_of
from ecs.registry import MAX_RESOURCES, RESOURCE_HELD
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_get_telemetry, ecs_set_typed, ecs_spawn_archetype
from ecs.world_storage import ecs_claim_resource, ecs_restore_resources, ecs_save_resources
from scene.gpu_slots import world_from_hook
from scene.scene_refs import MeshAssetRef, ecs_ensure_mesh_asset_cid
from scene.scene_state import scene_capture_pointer, scene_root, scene_state_get
from sim_runtime import (
    FIXED_DT, ProjectIo, SaveResult, sim_change_scene, sim_load_game, sim_request_quit, sim_save_game, sim_save_result,
)
from sim_runtime.project_runtime import SIM_MAX_SNAP_BYTES, SIM_MAX_STATE_BYTES
from sim_runtime.replay import ecs_world_state_hash_fnv64
from scene_fixtures import _list, _remove, disk_read, disk_write
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_addr, _trk_begin, _trk_end
from test_project_play_player_parity import RING_BYTES, Rig, Stage, _c_str, _posix_read_file, _posix_write_file, _use
from vfs.vfs import (
    MSCENE_FLAG_STATE, VFS_ERR_CORRUPT, VFS_ERR_MAGIC, VFS_OK, MsceneView, mscene_load, vfs_fnv1a_64_span, vfs_rd_u32_span,
    vfs_wr_u32_span, vfs_wr_u64_span,
)
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import CMD_NEW_SCENE, CMD_PLAY_STOP, EditorCommand, editor_dispatch_command
from workbench.play_session import scene_load_mscene_path, scene_save_mscene_path
from workbench.state import EDITOR_MODE_EDIT, LOG_ERR, LOG_WARN, EditorWorldState, editor_log_at, editor_log_count

comptime SAVE_TICK: UInt64 = 31  # Odd, so that a frame of 30 FPS still has a tick left
comptime SAVE = 1
comptime LOAD = 2
comptime QUIT = 4
comptime BETA = 8
comptime FAIL_WRITE = 1
comptime FAIL_RENAME = 2


struct Script(TrivialRegisterPassable):
    """What the test, its project and its host tell each other, behind the tracker."""

    var ask: UInt64  # Sum of SAVE, LOAD, QUIT and BETA for the next tick, or 0
    var slot: StaticString
    var accepted: Bool
    var fail: UInt64
    var made: UInt64  # `Pack` values, and those destroyed
    var ended: UInt64
    var extra: UInt64  # Bytes that `Pack` writes too many
    var greedy: Bool  # `Pack` reads more than it wrote
    var idle: Bool  # The project does not touch its state
    var lines: UInt64
    var length: UInt64
    var text: StaticTuple[UInt8, 160]  # The last line of the Player
    var glb: StaticTuple[UInt8, 320]  # The path that the last scene asked for


def _script() -> Pointer[Script, MutUntrackedOrigin]:
    return Pointer[Script, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 128)


struct Pack(Movable, SavedState):
    """Owns a page, whose first word is a handle."""

    comptime STATE_NAME: StaticString = "test.pack"
    var page: OpaquePointer[MutUntrackedOrigin]
    var ticks: UInt64

    def __init__(out self):
        self.page = _test_alloc_pages(4096, 64).value()
        self.ticks = 0
        _script()[].made += 1

    def __init__(out self, mut data: StateReader):
        self = Self()
        self.ticks = data.read[UInt64]()
        data.read_bytes(Span(unsafe_ptr=self.page.unsafe_bitcast[UInt8](), length=13))
        if _script()[].greedy: self.ticks += data.read[UInt64]()

    def __deinit__(deinit self):
        _test_free_pages(self.page, 4096)
        _script()[].ended += 1

    def save(self, mut data: StateWriter):
        data.write(self.ticks)
        data.write_bytes(Span(unsafe_ptr=self.page.unsafe_bitcast[UInt8](), length=13))
        for _ in range(_script()[].extra): data.write(UInt8(7))

    def __hash__(self, mut hasher: Some[Hasher]):
        self.ticks.__hash__(hasher)
        self.page.unsafe_bitcast[UInt64]()[].__hash__(hasher)


@fieldwise_init
struct Tour(SavedState, SessionState, TrivialRegisterPassable):
    comptime STATE_NAME: StaticString = "test.tour"
    var ticks: UInt64
    var paused: Bool

    def __init__(out self, mut data: StateReader):
        self.ticks = data.read[UInt64]()
        self.paused = data.read[Bool]()

    def save(self, mut data: StateWriter):
        data.write(self.ticks)
        data.write(self.paused)

    def __hash__(self, mut hasher: Some[Hasher]):
        self.ticks.__hash__(hasher)


@fieldwise_init
struct Loose(TrivialRegisterPassable):
    var ticks: UInt64


@fieldwise_init
struct Fuel(TrivialRegisterPassable):
    var left: Float32
    var pumps: UInt32


@fieldwise_init
struct Cargo(TrivialRegisterPassable):
    var words: StaticTuple[UInt64, 256]


def _play(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    ref w = world_from_hook(world)
    ref script = _script()[]
    if not script.idle:
        var kept = w.take_resource[Pack]()
        if not kept:
            kept = Pack()
            var spare = w.spawn(Fuel(50.0, 0))  # Its handle has a generation, and goes into the state.
            _ = w.despawn(spare)
            var tank = w.spawn(Fuel(100.0, 0))
            kept.value().page.unsafe_bitcast[UInt64]()[] = tank.raw()
            scene_capture_pointer(w, True)
        var pack = kept.take()
        pack.ticks += 1
        var tank = Entity.from_raw(pack.page.unsafe_bitcast[UInt64]()[])
        var fuel = w.get[Fuel](tank).value()
        fuel.left -= 0.25
        fuel.pumps += 1
        _ = w.insert(tank, fuel)
        _ = w.insert_resource(pack^)
        var tour = w.resource[Tour]()
        _ = w.insert_resource(Tour(tour.value().get().ticks + 1 if tour else 1, True))
        var loose = w.resource[Loose]()
        _ = w.insert_resource(Loose(loose.value().get().ticks + 1 if loose else 1))
    var ask = script.ask
    script.ask = 0
    if ask != 0: script.accepted = True
    if ask & LOAD != 0: script.accepted = sim_load_game(w, script.slot)
    if ask & QUIT != 0: sim_request_quit(w)
    if ask & BETA != 0: script.accepted = sim_change_scene(w, "beta") and script.accepted
    if ask & SAVE != 0: script.accepted = sim_save_game(w, script.slot) and script.accepted
    return 0


def _write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return -2 if _script()[].fail == FAIL_WRITE else _posix_write_file(path, data, size, flags)


def _rename(
    root: Pointer[UInt8, ImmAnyOrigin], source: Pointer[UInt8, ImmAnyOrigin], target: Pointer[UInt8, ImmAnyOrigin], flags: UInt32
) abi("C") -> Int32:
    if _script()[].fail == FAIL_RENAME or flags != 1: return -11
    var folder = external_call["openat", Int32](Int32(0), root, Int32(0))
    var rc = external_call["renameat", Int32](folder, source, folder, target)
    _ = external_call["close", Int32](folder)
    return rc


def _no_glb(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    imported: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    for i in range(320 if path else 0):
        _script()[].glb[i] = path.value()[unsafe_offset=i]
        if path.value()[unsafe_offset=i] == 0: break
    return -1


def _no_skin(ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, desc: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    return -1


def _no_instances(
    ctx: OpaquePointer[MutUntrackedOrigin], pairs: Optional[Pointer[UInt32, ImmAnyOrigin]], count: UInt32,
    first_mesh: Pointer[UInt32, MutUntrackedOrigin],
) abi("C") -> Int32:
    return -1


def _keep_log(level: UInt32, text: Pointer[UInt8, ImmAnyOrigin], length: UInt32) abi("C"):
    ref script = _script()[]
    script.lines += 1
    script.length = min(UInt64(length), 160)
    for i in range(Int(script.length)): script.text[i] = text[unsafe_offset=i]


struct Bench(TrivialRegisterPassable):
    """The project, its folder and the folder of its saved games."""

    var pio: Pointer[ProjectIo, MutUntrackedOrigin]
    var files: Pointer[FileTable, MutUntrackedOrigin]
    var stage: Stage

    def __init__(out self, pio: Pointer[ProjectIo, MutUntrackedOrigin], files: Pointer[FileTable, MutUntrackedOrigin], stage: Stage):
        self.pio = pio
        self.files = files
        self.stage = stage

    def open(self, folder: String, player: Bool) raises -> Rig:
        self.pio[].root = UInt64(Int(folder.as_bytes().unsafe_ptr()))
        var rig = Rig(self.stage, player)
        if player: rig.at[HostTable](512)[].log_msg_fn = _keep_log
        _script()[].lines = 0
        return rig^


def _lines(rig: Rig) -> List[String]:
    """What a host has to say: the console of Workbench, or the last line of the Player for each of its lines."""
    var out = List[String]()
    if rig.player:
        for _ in range(_script()[].lines):
            var line = String("")
            for i in range(Int(_script()[].length)): line += chr(Int(_script()[].text[i]))
            out.append(line)
        return out^
    for i in range(editor_log_count(rig.wb)):
        var line = editor_log_at(rig.wb, i)
        if line.level != LOG_ERR and line.level != LOG_WARN: continue
        var text = String("")
        for k in range(Int(line.length)): text += chr(Int(line.text[k]))
        # No host here has the .glb, or keeps the list of projects.
        if not text.endswith("show as cubes") and not text.endswith("session only"): out.append(text)
    return out^


def _reach(mut rig: Rig, tick: UInt64, fps: Int = 60) raises:
    while rig.clock()[].ticks < tick: rig.draw(Float32(1.0) / Float32(fps))
    assert_equal(rig.clock()[].ticks, tick)


def _ask(mut rig: Rig, ask: UInt64, slot: StaticString = "slot1", fps: Int = 60) raises:
    """Plays the frame whose first tick asks."""
    _script()[].ask = ask
    _script()[].slot = slot
    while _script()[].ask != 0: rig.draw(Float32(1.0) / Float32(fps))


def _state(mut rig: Rig) -> Tuple[UInt64, UInt64]:
    """Ticks of `Pack` and `Tour`."""
    var pack = rig.world()[].resource[Pack](); var tour = rig.world()[].resource[Tour]()
    return (pack.value().get().ticks if pack else 0, tour.value().get().ticks if tour else 0)


def _file(saves: String, name: String) -> List[UInt8]:
    return disk_read(String(saves[byte=0 : saves.byte_length() - 1]) + "/" + name)


def _author(bench: Bench, path: String, boxes: Int) raises:
    """Boxes that fall, and an object of a .glb that lies next to the scene."""
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(bench.pio))
    assert_true(editor_dispatch_command(s, f, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    var solid = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY | COMP_VELOCITY
    for i in range(boxes):
        var box = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, scene_root(s.ecs), Float32(i) * 0.4, 2 + Float32(i), 0)
        if i != 0: continue
        var tree = MeshAssetRef.empty()
        var name = StaticString("tree.glb").as_bytes()
        for k in range(len(name)): tree.path[k] = name[k]
        var cid = ecs_ensure_mesh_asset_cid(s.ecs, _test_alloc_pages, _test_free_pages)
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, box, cid, tree))
    assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, _c_str(path)), Int32(0))
    editor_world_destroy(s, _test_free_pages)


def check_round_trip(bench: Bench, game: String, saves: String) raises:
    """The world, its handles and the state are those of the save. Then both hosts play the same 60 ticks at any rate,
    whichever of them wrote the file."""
    var authored = String(game[byte=0 : game.byte_length() - 1])
    var expected = List[UInt64]()
    for writer in [False, True]:
        var rig = bench.open(game, writer)
        _reach(rig, 30, 30)
        var debt = rig.clock()[].debt
        _ask(rig, SAVE, fps=30)
        assert_equal(rig.clock()[].ticks, SAVE_TICK)
        assert_true(rig.clock()[].debt > debt)  # The other tick of this frame is still to come.
        assert_true(_script()[].accepted and sim_save_result(rig.world()[]) == SaveResult.done)
        var saved = ecs_world_state_hash_fnv64(rig.world()[])
        assert_equal(len(_file(saves, "slot1.msave.new")), 0)
        _reach(rig, SAVE_TICK + 30)
        assert_true(ecs_world_state_hash_fnv64(rig.world()[]) != saved)
        _script()[].glb = StaticTuple[UInt8, 320](fill=0)
        _ask(rig, LOAD)
        assert_equal(rig.clock()[].ticks, SAVE_TICK)
        assert_equal(ecs_world_state_hash_fnv64(rig.world()[]), saved)
        assert_equal(scene_state_get(rig.world()[]).capture_pointer, UInt32(1))
        assert_equal(_state(rig), (SAVE_TICK, SAVE_TICK))
        assert_true(not rig.world()[].resource[Loose]())
        assert_true(sim_save_result(rig.world()[]) == SaveResult.none)
        var tank = rig.world()[].resource[Pack]().value().get().page.unsafe_bitcast[UInt64]()[]
        assert_equal(rig.world()[].get[Fuel](Entity.from_raw(tank)).value().pumps, UInt32(SAVE_TICK))
        var beside = (authored + "/tree.glb").as_bytes()
        for i in range(len(beside)): assert_equal(_script()[].glb[i], beside[i])
        _reach(rig, SAVE_TICK + 10)
        assert_equal(_state(rig), (SAVE_TICK + 10, SAVE_TICK + 10))
        assert_equal(_script()[].ended + 1, _script()[].made)
        for line in _lines(rig): raise Error(line)
        rig.close()
        for reader in [False, True]:
            for fps in [30, 60, 144]:
                rig = bench.open(game, reader)
                _ask(rig, LOAD, fps=fps)
                _reach(rig, SAVE_TICK + 60, fps)
                expected.append(rig.hash())
                assert_equal(expected[len(expected) - 1], expected[len(expected) // 7 * 6] if writer else expected[0], String("reader ", reader, " fps ", fps))
                rig.close()


def check_fresh_process(bench: Bench, other: String, saves: String) raises:
    """Another process, in another scene, has not used the types yet. They can still wait when it saves or changes scene."""
    for player in [False, True]:
        var rig = bench.open(other, player)
        _script()[].idle = True
        _ask(rig, LOAD)
        assert_equal(rig.clock()[].ticks, SAVE_TICK)
        _ask(rig, SAVE, "again")
        assert_true(sim_save_result(rig.world()[]) == SaveResult.done)
        _ask(rig, LOAD, "again")
        _script()[].idle = False
        assert_equal(_state(rig), (SAVE_TICK, SAVE_TICK))
        rig.draw(FIXED_DT)
        assert_equal(_state(rig), (SAVE_TICK + 1, SAVE_TICK + 1))
        _script()[].idle = True
        _ask(rig, LOAD)
        _ask(rig, BETA)
        assert_equal(rig.clock()[].ticks, UInt64(0))
        assert_equal(_state(rig), (UInt64(0), SAVE_TICK))  # Only the `SessionState` goes on.
        _script()[].idle = False
        for line in _lines(rig): assert_true(line.endswith("no loaded type reads it"), line)  # `Fuel`, while idle
        rig.close()


def _sealed(good: List[UInt8], at: Int, value: UInt32) raises -> List[UInt8]:
    """A file with another u32 and the right checksums."""
    var bad = good.copy()
    _ = vfs_wr_u32_span(Span(bad), at, value)
    var end = Int(vfs_rd_u32_span(Span(good), 72).value() + vfs_rd_u32_span(Span(good), 80).value())
    _ = vfs_wr_u64_span(Span(bad), 88, vfs_fnv1a_64_span(Span(bad)[96:end].as_imm()))
    var covered = bad.copy()
    covered.resize(96, 0)
    covered.extend(Span(bad)[(end + 7) & ~7 : len(bad) - 8])
    _ = vfs_wr_u64_span(Span(bad), len(bad) - 8, vfs_fnv1a_64_span(Span(covered).as_imm()))
    return bad^


def _with_records(good: List[UInt8], state: Int, name: StaticString, count: Int, size: Int) raises -> List[UInt8]:
    """A file with `count` more records of `size` bytes each, 8 more than a multiple of 16, before the others."""
    var records = List[UInt8](length=count * (40 + size), fill=0)
    for i in range(count):
        var at = i * (40 + size)
        for k in range(name.byte_length()): records[at + k] = name.as_bytes()[k]
        if count > 1: records[at + name.byte_length()] = UInt8(33 + i)
        _ = vfs_wr_u32_span(Span(records), at + 32, UInt32(size))
    var file = List[UInt8](Span(good)[: state + 48])
    file.extend(Span(records))
    file.extend(Span(good)[state + 48 :])
    for at in [80, state + 8]:
        _ = vfs_wr_u32_span(Span(file), at, vfs_rd_u32_span(Span(good), at).value() + UInt32(len(records)))
    return _sealed(file, state + 12, vfs_rd_u32_span(Span(good), state + 12).value() + UInt32(count))


def check_refused(bench: Bench, game: String, saves: String) raises:
    """A file that does not load says why once, and the game goes on as if nobody had asked."""
    comptime NAMES: Array[StaticString, 2] = ["odd", "even"]
    var good = _file(saves, "slot1.msave")
    var view = MsceneView.empty()
    assert_equal(mscene_load(good.unsafe_ptr().as_imm().unsafe_origin_cast[ImmAnyOrigin](), UInt64(len(good)), view), VFS_OK)
    var snapshot = Int(view.header.payload_offset); var state = snapshot - Int(view.state_size)
    var table = Int(view.fields_ptr - view.base_ptr)
    var files = List[List[UInt8]](); var why = List[String]()
    for size in [0, 7, 95, 96 + 20, state + 20, state + 60, snapshot + 40, table - 1, table + 50, len(good) - 1]:
        files.append(good.copy())
        files[len(files) - 1].resize(size, 0)
        why.append(" is damaged")
    for at in [24, 90, 100, state + 5, state + 90, snapshot + 200, table + 9, len(good) - 3]:
        files.append(good.copy())
        files[len(files) - 1][at] ^= 0x10
        why.append(" is damaged")
    var section = view.state_size
    var cases: List[Tuple[Int, UInt32, StaticString]] = [
        (state, UInt32(0), StaticString(" is damaged")), (state + 8, UInt32(0), StaticString(" is damaged")),
        (state + 8, UInt32(section) + 8, StaticString(" is damaged")), (state + 8, UInt32(section) - 16, StaticString(" is damaged")),
        (state + 8, UInt32(0xFFFFFFF0), StaticString(" is damaged")),
        (state + 12, UInt32(0), StaticString(" is damaged")), (state + 12, vfs_rd_u32_span(Span(good), state + 12).value() + 1, StaticString(" is damaged")),
        (state + 12, UInt32(0xFFFFFFFF), StaticString(" is damaged")), (state + 48, UInt32(0), StaticString(" is damaged")),
        (state + 48 + 32, UInt32(0xFFFFFFFF), StaticString(" is damaged")), (state + 48 + 32, UInt32(section), StaticString(" is damaged")),
        (state + 44, UInt32(0x7A000000), StaticString(" is damaged")), (state + 76, UInt32(0x7A000000), StaticString(" is damaged")),
        (12, UInt32(2), StaticString(" is not a scene")),
        (8, UInt32(2), StaticString(" needs a newer Malphas (format 2)")),
        (12, UInt32(14), StaticString(" needs a newer Malphas (flags 0x0008)")),
        (snapshot + 8, UInt32(3), StaticString(" needs a newer Malphas (snapshot 3)")),
    ]
    for case_ in cases:
        files.append(_sealed(good, case_[0], case_[1]))
        why.append(String(case_[2]))
    files.append(_file(game, "alpha.mscene"))
    why.append(" is not a scene")
    files.append(_sealed(good, state + 16, 0x7A7A7A7A))
    why.append("zzzza is not one of the scenes of malphas.project")
    files.append(_with_records(good, state, "malphas.unknown", 1, Int(SIM_MAX_STATE_BYTES) - 40))
    why.append(" is too large")
    files.append(_with_records(good, state, "test.many", MAX_RESOURCES + 1, 8))
    why.append("Out of memory for the saved game")
    for player in [False, True]:
        var rig = bench.open(game, player)
        _reach(rig, 100)
        var expected = rig.hash()
        rig.close()
        rig = bench.open(game, player)
        var world = rig.world()[].raw().entities_ptr; var bodies = rig.physics()[].storage_ptr
        for i in range(len(files)):
            var slot = materialize[NAMES]()[i % 2]
            disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/" + slot + ".msave", files[i])
            var before = len(_lines(rig))
            _ask(rig, LOAD, slot)
            assert_true(_script()[].accepted)
            var lines = _lines(rig)
            assert_equal(len(lines), before + 1)
            assert_equal(lines[before], why[i] if not why[i].startswith(" ") else String(slot) + ".msave" + why[i], String("case ", i))
            assert_equal((rig.world()[].raw().entities_ptr, rig.physics()[].storage_ptr), (world, bodies))
        disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/full.msave", good)
        var track = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr())
        track[unsafe_offset=5] = UInt64((len(good) + 4095) & ~4095)  # The pages of the file
        _ask(rig, LOAD, "full")
        track[unsafe_offset=5] = 0
        assert_equal(_lines(rig)[len(_lines(rig)) - 1], "Cannot read full.msave")
        _ask(rig, LOAD, "none")
        assert_equal(_lines(rig)[len(_lines(rig)) - 1], "Cannot read none.msave")
        _ask(rig, LOAD, "none")
        assert_true(not _script()[].accepted)
        _ask(rig, LOAD, "../slot1")
        assert_true(not _script()[].accepted)
        _reach(rig, 100)
        assert_equal(rig.hash(), expected)
        _ask(rig, SAVE, "none")  # A slot that could not load can, once there is a file.
        _ask(rig, LOAD, "none")
        assert_true(_script()[].accepted)
        assert_equal(rig.clock()[].ticks, UInt64(101))
        # An unknown record of the engine is skipped, and the last of two records with one name counts.
        for name in [StaticString("malphas.unknown"), StaticString("test.tour")]:
            var quiet = len(_lines(rig))
            disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/even.msave", _with_records(good, state, name, 1, 8))
            _ask(rig, LOAD, "even")
            assert_equal((rig.clock()[].ticks, len(_lines(rig))), (SAVE_TICK, quiet), name)
            assert_equal(_state(rig), (SAVE_TICK, SAVE_TICK), name)
        disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/even.msave", good)
        _script()[].greedy = True
        _ask(rig, LOAD, "even")
        rig.draw(FIXED_DT)
        _script()[].greedy = False
        assert_equal(_state(rig), (UInt64(1), SAVE_TICK + 1))
        assert_equal(_lines(rig)[len(_lines(rig)) - 1], "A value in the saved game does not fit its type, so that state starts anew")
        var count = len(_lines(rig))
        rig.run(3, FIXED_DT)
        assert_equal(len(_lines(rig)), count)
        if not player:  # The editor would lose the state with the next save.
            var path = String(saves[byte=0 : saves.byte_length() - 1]) + "/slot1.msave\0"
            assert_equal(scene_load_mscene_path(rig.wb, rig.frame()[], _test_alloc_pages, _test_free_pages, _c_str(path)), VFS_ERR_MAGIC)
            keep(path)
        rig.close()
        _ = external_call["unlink", Int32](_c_str(String(saves[byte=0 : saves.byte_length() - 1]) + "/none.msave\0"))


def check_released_reader(saves: String) raises:
    """The reader of v0.3.0 knows bits 0 and 1. It checks the size of a file before its flags, so the section has to be in the payload."""
    var good = _file(saves, "slot1.msave")
    var end = vfs_rd_u32_span(Span(good), 72).value() + vfs_rd_u32_span(Span(good), 80).value()
    var fields = vfs_rd_u32_span(Span(good), 68).value()
    assert_equal(vfs_rd_u32_span(Span(good), 12).value(), MSCENE_FLAG_STATE | 2)
    assert_equal(((end + 7) & ~7) + fields * 48 + 8, UInt32(len(good)))


def check_failed_save(bench: Bench, game: String, saves: String) raises:
    """The file that was there stays, and no other one. The game goes on, even if the same tick asks to quit or to load."""
    var track = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr())
    var before = _file(saves, "slot1.msave")
    for player in [False, True]:
        var rig = bench.open(game, player)
        for case_ in range(7):
            var why = StaticString("Cannot write slot1.msave")
            if case_ == 0: _script()[].fail = FAIL_WRITE
            if case_ == 1: _script()[].fail = FAIL_RENAME
            if case_ == 2: track[unsafe_offset=5] = 1 << 20; why = "Out of memory for slot1.msave"
            if case_ == 3: bench.files[].save_root = 0; why = "This host has no folder for saved games"
            if case_ == 4: _script()[].extra = 1 << 20; why = "slot1.msave is too large"
            if case_ == 5:
                for _ in range(Int(SIM_MAX_SNAP_BYTES) // size_of[Cargo]()): _ = rig.world()[].spawn(Cargo(StaticTuple[UInt64, 256](fill=7)))
                why = "slot1.msave is too large"
            if case_ == 6: rig.clock()[].scene[0] = 0; why = "Cannot save: the running scene is not one of the scenes of malphas.project"
            var count = len(_lines(rig))
            var world = rig.world()[].raw().entities_ptr
            _ask(rig, UInt64(SAVE | (QUIT if case_ % 2 == 0 else LOAD)))
            var lines = _lines(rig)
            assert_equal((len(lines), lines[len(lines) - 1]), (count + 1, String(why)))
            assert_true(sim_save_result(rig.world()[]) == SaveResult.failed)
            assert_equal(rig.world()[].raw().entities_ptr, world)
            assert_true(rig.frame()[].frame_flags & FRAME_FLAG_CLOSE_APPROVED == 0 if player else rig.wb.mode != EDITOR_MODE_EDIT)
            if case_ == 3:
                _ask(rig, LOAD)
                assert_equal(_lines(rig)[count + 1], String(why))
            bench.files[].save_root = UInt64(Int(saves.as_bytes().unsafe_ptr()))
            track[unsafe_offset=5] = 0
            _script()[].fail = 0
            _script()[].extra = 0
            assert_true(_file(saves, "slot1.msave") == before)
            assert_equal(len(_file(saves, "slot1.msave.new")), 0)
        rig.close()


def check_after_load(bench: Bench, game: String, saves: String) raises:
    """Stop and R go back to the scene, without the state. A save comes before a quit and a load of the same tick."""
    for player in [False, True]:
        var rig = bench.open(game, player)
        var authored = rig.wb.pie_authored.raw().entities_ptr; var selected = rig.wb.pie_saved_selected
        _reach(rig, 60)
        var expected = rig.hash()
        _ask(rig, LOAD)
        rig.run(5, FIXED_DT)
        if player:
            rig.send(EVENT_KEY, UInt32(ord("R")))
            rig.draw(FIXED_DT)
            assert_equal(_script()[].ended, _script()[].made - 1)
            _reach(rig, 60)
            assert_equal(rig.hash(), expected)
        else:
            rig.command(CMD_PLAY_STOP)
            assert_equal((rig.wb.ecs.raw().entities_ptr, rig.wb.selected_entity_id), (authored, selected))
            assert_equal(_script()[].ended, _script()[].made)
        rig.close()
        for ask in [SAVE | QUIT, LOAD | QUIT, SAVE | LOAD]:
            rig = bench.open(game, player)
            _reach(rig, 7)
            var world = rig.world()[].raw().entities_ptr
            _ask(rig, UInt64(ask), StaticString("slot1") if ask == LOAD | QUIT else StaticString("last"))
            assert_equal(len(_file(saves, "last.msave")) != 0, ask != LOAD | QUIT)
            if ask == SAVE | LOAD:
                assert_equal((rig.clock()[].ticks, _state(rig)[0]), (UInt64(8), UInt64(8)))
            elif player:
                assert_true(rig.frame()[].frame_flags & FRAME_FLAG_CLOSE_APPROVED != 0)
                assert_equal(rig.world()[].raw().entities_ptr, world)
            else:
                assert_equal(rig.wb.mode, EDITOR_MODE_EDIT)
            rig.close()
            _ = external_call["unlink", Int32](_c_str(String(saves[byte=0 : saves.byte_length() - 1]) + "/last.msave\0"))


def check_pointer(bench: Bench, game: String) raises:
    """The pointer stays held when a new scene loads a game in its first tick, before the project asks for it again."""
    for player in [False, True]:
        var rig = bench.open(game, player)
        _script()[].idle = True
        _reach(rig, 2)
        _ask(rig, SAVE, "idle")
        _script()[].idle = False  # The next tick asks for the pointer.
        rig.draw(FIXED_DT)
        ref f = rig.frame()[]
        rig.send(EVENT_POINTER_BTN, MOUSE_LEFT, Float32(f.vp_x) + 9.0, Float32(f.vp_y) + 9.0)
        rig.draw(FIXED_DT)
        assert_true(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE != 0)
        _script()[].idle = True
        _ask(rig, BETA)
        assert_equal(rig.clock()[].ticks, UInt64(0))
        _ask(rig, LOAD, "idle")
        assert_equal((rig.clock()[].ticks, scene_state_get(rig.world()[]).capture_pointer), (UInt64(3), UInt32(0)))
        assert_true(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE != 0, String("load, player ", player))
        _script()[].idle = False
        for _ in range(2):
            rig.draw(FIXED_DT)
            assert_true(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE != 0, String("after the load, player ", player))
        rig.close()


def _world() raises -> World:
    try:
        return World.create(_test_alloc_pages, _test_free_pages, max_entities=64)
    except e:
        raise Error("no memory")


def check_requests() raises:
    var w = _world()
    for name in ["con", "AUX", "Nul", "prn", "com1", "COM9", "lpt1", "Lpt9"]:
        assert_true(not sim_save_game(w, name) and not sim_load_game(w, name), name)
    for name in ["co", "cons", "com", "com0", "com10", "lpt", "c-n1", "aux1", "slot"]:
        assert_true(sim_save_game(w, name) and sim_load_game(w, name), name)
    w^.destroy()


def check_state_lookup() raises:
    """Finds a state by its name: beside the slot of an older `STATE_NAME`, and in a schedule before anyone reads it."""
    var w = _world()
    assert_equal(ecs_claim_resource(w.raw_mut(), 1, schema_hash_of[Tour](), size_of[Tour]()), 0)
    ref older = w.raw_mut().resources()[unsafe_offset=0]
    older.flags = RESOURCE_HELD
    older.block[Tour, MutUntrackedOrigin]()[] = Tour(3, False)
    assert_true(not w.resource[Tour]())
    assert_true(w.insert_resource(Tour(5, True)))
    assert_equal(w.resource[Tour]().value().get().ticks, UInt64(5))
    var page = _test_alloc_pages(4096, 64).value()
    var data = StateWriter(page.unsafe_bitcast[UInt8](), 4096, 0)
    assert_equal(ecs_save_resources(w.raw(), data), UInt32(1))
    var fresh = _world()
    assert_true(fresh.insert_resource(Loose(1)))
    var schedule = fresh.schedule()
    assert_equal(schedule.add_system[_no_system, ReadRes[Tour]](fresh), -1)
    assert_true(ecs_restore_resources(fresh.raw_mut(), page.unsafe_bitcast[UInt8](), 1))
    assert_equal(schedule.add_system[_no_system, ReadRes[Tour], MutRes[Loose]](fresh), 0)
    assert_equal((schedule._raw.systems[0].read_res, schedule._raw.systems[0].write_res), (UInt64(2), UInt64(1)))
    assert_equal(fresh.resource[Tour]().value().get().ticks, UInt64(5))
    _test_free_pages(page, 4096)
    fresh^.destroy()
    w^.destroy()


def _no_system(mut ctx: SystemCtx):
    pass


def main() raises:
    var tracker = _trk_begin()
    for i in range(size_of[Script]()): _script().unsafe_bitcast[UInt8]()[unsafe_offset=i] = 0
    var game = String(argv()[1]) + "\0"
    var other = String(argv()[2]) + "\0"
    var saves = String(argv()[3]) + "\0"
    var part = String(argv()[4])
    var render = _test_alloc_pages(64, 64).value().unsafe_bitcast[HostRenderTable]()
    render[].ctx = render.unsafe_bitcast[NoneType]()
    render[].skin_describe = _no_skin
    render[].skin_set_instances = _no_instances
    render[].import_glb = _no_glb
    var files = FileTable(_remove, _rename, _list, UInt64(Int(saves.as_bytes().unsafe_ptr())))
    var pio = ProjectIo(
        HostIoTable(_posix_read_file, _write, 0, UInt64(Int(render)), 0, UInt64(Int(Pointer(to=files)))), 0, 0, 1, 0, StaticTuple[UInt8, 80](fill=0),
    )
    var gpu = GpuTelemetry.empty()
    gpu.reserved0 = MESH_POOL_BUILTIN
    gpu.mesh_count = 3
    var ui = _test_alloc_pages(16384 * 64, 64).value()
    var camera = _test_alloc_pages(20480, 64).value()
    var ring = _test_alloc_pages(RING_BYTES, 64).value()
    var bench = Bench(
        Pointer(to=pio).unsafe_origin_cast[MutUntrackedOrigin](), Pointer(to=files).unsafe_origin_cast[MutUntrackedOrigin](),
        Stage(
            UInt64(Int(Pointer(to=pio))), UInt64(Int(ui)), UInt64(Int(camera)), UInt64(Int(Pointer(to=gpu))), UInt64(Int(ring))),
    )
    _use(pio, _play)
    if part == "round":
        check_requests()
        check_state_lookup()
        _author(bench, String(argv()[1]) + "/alpha.mscene\0", 3)
        _author(bench, String(argv()[1]) + "/beta.mscene\0", 5)
        check_round_trip(bench, game, saves)
        check_released_reader(saves)
    elif part == "fresh": check_fresh_process(bench, other, saves)
    elif part == "refused": check_refused(bench, game, saves)
    elif part == "failed": check_failed_save(bench, game, saves)
    elif part == "after": check_after_load(bench, game, saves)
    elif part == "pointer": check_pointer(bench, game)
    else: raise Error("No such part")
    assert_equal(_script()[].made, _script()[].ended)
    keep(pio); keep(files); keep(gpu); keep(game); keep(other); keep(saves)
    _test_free_pages(render.unsafe_bitcast[NoneType](), 64)
    _test_free_pages(ui, 16384 * 64)
    _test_free_pages(camera, 20480)
    _test_free_pages(ring, RING_BYTES)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    print("PASS SAVEGAME", part)
