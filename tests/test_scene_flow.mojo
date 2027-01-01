"""A project goes from one of its scenes to another or quits, in Workbench Play and the Player."""

from std.benchmark import keep
from std.sys import argv
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_KEY, EVENT_KEY_UP, EVENT_POINTER_BTN, EVENT_POINTER_MOV, FRAME_FLAG_CLOSE_APPROVED, FRAME_FLAG_POINTER_CAPTURE,
    KEY_ENTER, KEY_UP, MESH_POOL_BUILTIN, MOUSE_LEFT, MOUSE_RELEASE_BIT, GpuTelemetry, HostIoTable,
    SwarmTable,
)
from ecs import SessionState, World
from ecs.archetype import INVALID_ENTITY
from ecs.planar_meta import _fnv_u64
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_spawn_archetype
from input import INPUT_KEY_SPACE, InputActionMap
from scene.gpu_slots import world_from_hook
from scene.scene_state import scene_capture_pointer, scene_root, scene_sim_running
from sim_runtime import (
    FIXED_DT, GAMEPLAY_ACTION_JUMP, ProjectIo, SystemsTick, make_third_person_input_map, sim_bind_input, sim_change_scene,
    sim_configure_voxels, sim_cues, sim_request_quit,
)
from foley import FoleyKind
from math.vec import Vec3f
from std.memory import OpaquePointer
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_addr, _trk_begin, _trk_end
from test_project_play_player_parity import (
    RING_BYTES, Rig, Stage, _c_str, _logged, _posix_read_file, _posix_write_file, _use,
)
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import CMD_NEW_SCENE, CMD_PLAY_STEP, CMD_PLAY_STOP, CMD_PLAY_TOGGLE, EditorCommand, editor_dispatch_command
from workbench.play_session import scene_save_mscene_path
from systems.menu import tick_menu
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState

comptime ASK_TICK: UInt64 = 31  # Odd, so that a frame of 30 FPS still has a tick left


struct Script(TrivialRegisterPassable):
    """What the test and its project tell each other, behind the tracker."""

    var ask: UInt64  # Case of `_ask`, or 0
    var ended: UInt64  # `Trip` values that were destroyed
    var ended_local: UInt64
    var answers: UInt64  # One bit per call of `sim_change_scene`, the first one lowest
    var capture: UInt64  # Bit 0 in the first scene, bit 1 in the next one


def _script() -> Pointer[Script, MutUntrackedOrigin]:
    return Pointer[Script, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 128)


struct Trip(Movable, SessionState):
    """Goes along, and owns a page."""

    var page: OpaquePointer[MutUntrackedOrigin]
    var ticks: UInt64
    var scenes: UInt64

    def __init__(out self):
        self.page = _test_alloc_pages(4096, 64).value()
        self.ticks = 0
        self.scenes = 0

    def __deinit__(deinit self):
        _test_free_pages(self.page, 4096)
        _script()[].ended += 1


struct Visit(Movable):
    """Stays in its scene."""

    var ticks: UInt64
    var held: UInt64
    var jumps: UInt64
    var buffered: UInt64
    var releases: UInt64

    def __init__(out self):
        self.ticks = 0
        self.held = 0
        self.jumps = 0
        self.buffered = 0
        self.releases = 0

    def __deinit__(deinit self):
        _script()[].ended_local += 1


@fieldwise_init
struct Early(TrivialRegisterPassable):
    var value: UInt32


@fieldwise_init
struct Late(TrivialRegisterPassable):
    var first: Float32
    var second: Float32


def _ask(mut w: World, ask: UInt64):
    """The names of a case, in the order of the calls."""
    var answers = UInt64(0)
    var names = List[StaticString]()
    if ask == 1: names = ["beta"]
    elif ask == 2: names = ["alpha", "beta", "../beta", "", "be/ta", "a_name_of_thirty_two_characters_"]
    elif ask == 3: names = ["gamma"]  # The file is there, the manifest does not list it.
    elif ask == 4: names = ["broken"]
    elif ask == 5: names = ["lost"]
    elif ask == 6: names = ["Beta"]
    elif ask == 10 or ask == 11: names = ["beta"]
    if ask == 9 or ask == 10: sim_request_quit(w)
    for i in range(len(names)):
        answers |= UInt64(Int(sim_change_scene(w, names[i]))) << UInt64(i)
    if ask == 11: sim_request_quit(w)
    _script()[].answers = answers


def _tour(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    ref w = world_from_hook(world)
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    var kept = w.take_resource[Trip]()
    if not kept:
        kept = Trip()
    var trip = kept.take()
    var here = w.take_resource[Visit]()
    if not here:
        here = Visit()
        trip.scenes += 1
    var visit = here.take()
    trip.ticks += 1
    visit.ticks += 1
    visit.held += UInt64(Int(held.action_down(GAMEPLAY_ACTION_JUMP)))
    visit.jumps += UInt64(Int(held.action_just_pressed(GAMEPLAY_ACTION_JUMP)))
    visit.buffered += UInt64(Int(held.action_buffered(GAMEPLAY_ACTION_JUMP)))
    visit.releases += UInt64(Int(held.action_just_released(GAMEPLAY_ACTION_JUMP)))
    # In the second scene the types get their ids in another order.
    if trip.scenes == 2:
        _ = w.register[Late]()
        _ = w.register[Early]()
    else:
        _ = w.register[Early]()
        _ = w.register[Late]()
    scene_capture_pointer(w, (_script()[].capture >> (trip.scenes - 1)) & 1 != 0)
    if trip.scenes == 1 and visit.ticks == ASK_TICK - 1:
        _ = sim_cues(w).value()[].play_foley(FoleyKind.pickup_chime, Vec3f(0.0, 0.0, 0.0))
    if trip.scenes == 1 and (visit.ticks == ASK_TICK or visit.ticks == ASK_TICK + 5):
        _ask(w, _script()[].ask)
    _ = w.insert_resource(trip^)
    _ = w.insert_resource(visit^)
    return 0


def _bind_k(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Jumps with K instead of Space."""
    var map = make_third_person_input_map()
    _ = map.rebind_key_action(GAMEPLAY_ACTION_JUMP, UInt32(ord("K")))
    _ = sim_bind_input(world_from_hook(world), map)
    return 0


def _menu(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Only the pause menu of samples/playable_slice."""
    ref w = world_from_hook(world)
    _ = tick_menu(w, Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[])
    return 0


def _author(mut pio: ProjectIo, path: String, boxes: Int, guiding: UInt32) raises:
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=pio.base)))
    assert_true(editor_dispatch_command(s, f, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    var solid = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY | COMP_VELOCITY
    for i in range(boxes):
        _ = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, scene_root(s.ecs), Float32(i) * 0.4, 2 + Float32(i), 0)
    f.sirius_guiding_enabled = guiding
    assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, _c_str(path)), Int32(0))
    editor_world_destroy(s, _test_free_pages)


def _reach(mut rig: Rig, tick: UInt64, fps: Int) raises:
    while rig.clock()[].ticks < tick:
        rig.draw(Float32(1.0) / Float32(fps))
    assert_equal(rig.clock()[].ticks, tick)


def _notes(mut rig: Rig, fps: Int) raises -> List[UInt64]:
    var notes = List[UInt64]()
    for tick in [60, 120]:
        _reach(rig, UInt64(tick), fps)
        notes.append(rig.hash())
    return notes^


def _registry(world: World) -> UInt64:
    """The components of a world with their ids and fields."""
    var hash = UInt64(0xCBF29CE484222325)
    for cid in range(8, Int(world.raw().comp_count)):
        var desc = world.raw().comp_descs()[unsafe_offset=cid]
        hash = _fnv_u64(hash, desc.name_hash)
        for i in range(Int(desc.field_desc_count)):
            hash = _fnv_u64(hash, world.raw().field_descs()[unsafe_offset=Int(desc.field_desc_start) + i].name_hash)
    return hash


def _open(mut pio: ProjectIo, folder: String, stage: Stage, player: Bool, ask: UInt64, capture: UInt64 = 0) raises -> Rig:
    pio.root = UInt64(Int(folder.as_bytes().unsafe_ptr()))
    _script()[].ask = ask
    _script()[].ended = 0
    _script()[].ended_local = 0
    _script()[].capture = capture
    _logged()[] = 0
    return Rig(stage, player)


def _leave(mut rig: Rig, fps: Int) raises:
    """Plays until the frame that changes the scene."""
    _reach(rig, 30, fps)
    assert_true(rig.voices() > 0)
    var before = rig.world()[].raw().entities_ptr
    for _ in range(fps):
        rig.draw(Float32(1.0) / Float32(fps))
        if rig.world()[].raw().entities_ptr != before:
            assert_equal((rig.clock()[].ticks, rig.voices()), (UInt64(0), 0))
            return
    raise Error("The scene did not change")


def check_arrival(mut pio: ProjectIo, stage: Stage, flow: String, direct: String) raises:
    """A scene plays the same whether another one leads to it or the project starts there."""
    var expected = List[UInt64]()
    for player in [False, True]:
        for fps in [30, 60, 144]:
            var rig = _open(pio, direct, stage, player, 0)
            var notes = _notes(rig, fps)
            rig.close()
            if len(expected) == 0:
                expected = notes.copy()
            for ask in [1, 2]:  # 2: the last valid name of a tick counts.
                rig = _open(pio, flow, stage, player, UInt64(ask))
                _leave(rig, fps)
                assert_equal(_script()[].answers, UInt64(1 if ask == 1 else 3))
                assert_equal((_script()[].ended, _script()[].ended_local), (UInt64(0), UInt64(1)))
                assert_equal(rig.frame()[].sirius_guiding_enabled, UInt32(0))
                var arrived = _notes(rig, fps)
                for i in range(2):
                    assert_equal(notes[i], expected[i], String("direct player ", player, " fps ", fps, " note ", i))
                    assert_equal(arrived[i], expected[i], String("arrived player ", player, " fps ", fps, " note ", i))
                var kept = rig.world()[].take_resource[Trip]()
                var trip = kept.take()
                assert_equal((trip.scenes, trip.ticks), (UInt64(2), ASK_TICK + 120))
                assert_true(rig.world()[].insert_resource(trip^))
                if player:  # R starts the scene that runs, without the state of the session.
                    rig.send(EVENT_KEY, UInt32(ord("R")))
                    rig.draw(Float32(1.0) / Float32(fps))
                    assert_equal(_script()[].ended, UInt64(1))
                    _script()[].ask = 0
                    var again = _notes(rig, fps)
                    for i in range(2):
                        assert_equal(again[i], expected[i], String("R note ", i))
                rig.close()
            assert_equal(_logged()[], UInt64(0))


def check_refusals(mut pio: ProjectIo, stage: Stage, flow: String) raises:
    """A scene that does not load leaves the game as it was, says so once and is not tried again."""
    var track = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr())
    for player in [False, True]:
        var rig = _open(pio, flow, stage, player, 0)
        var expected = _notes(rig, 60)
        rig.close()
        for ask in [3, 4, 5, 6, 8]:
            rig = _open(pio, flow, stage, player, UInt64(1 if ask == 8 else ask))
            _reach(rig, 30, 30)
            var world = rig.world()[].raw().entities_ptr
            var bodies = rig.physics()[].storage_ptr
            var live = track[] - track[unsafe_offset=1]
            track[unsafe_offset=5] = 500000 if ask == 8 else 0  # The pool of a world does not fit.
            rig.draw(Float32(1.0) / 30.0)
            track[unsafe_offset=5] = 0
            assert_equal(_script()[].answers, UInt64(1))
            assert_equal((rig.world()[].raw().entities_ptr, rig.physics()[].storage_ptr), (world, bodies))
            assert_equal(track[] - track[unsafe_offset=1], live + 1)  # The request
            var notes = _notes(rig, 30)
            assert_equal(_script()[].answers, UInt64(0))
            for i in range(2):
                assert_equal(notes[i], expected[i], String("ask ", ask, " player ", player, " note ", i))
            if player:
                assert_equal(_logged()[], UInt64(1))
            rig.close()


def check_input(mut pio: ProjectIo, stage: Stage, flow: String) raises:
    """A key held through the change stays down without a second press. The pointer stays with a game that asks again."""
    for player in [False, True]:
        for capture in [1, 3]:
            var rig = _open(pio, flow, stage, player, 1, UInt64(capture))
            rig.draw(FIXED_DT)
            ref f = rig.frame()[]
            var x = Float32(f.vp_x) + 9.0
            var y = Float32(f.vp_y) + 9.0
            rig.send(EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
            _reach(rig, 30, 60)
            assert_true(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE != 0)
            rig.send(EVENT_KEY, INPUT_KEY_SPACE)  # The tick that asks sees the press.
            rig.draw(FIXED_DT)
            assert_equal(rig.clock()[].ticks, UInt64(0))
            assert_true(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE != 0)
            rig.run(2, FIXED_DT)
            assert_equal(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE != 0, capture == 3)
            rig.send(EVENT_KEY_UP, INPUT_KEY_SPACE)
            rig.run(2, FIXED_DT)
            var left = rig.world()[].take_resource[Visit]()
            var visit = left.take()
            assert_equal((visit.ticks, visit.held, visit.jumps, visit.releases), (UInt64(4), UInt64(2), UInt64(0), UInt64(1)))
            assert_equal(visit.buffered, UInt64(0))  # From the first tick on, inside the 0.12 s of the old press.
            rig.close()


def check_workbench(mut pio: ProjectIo, stage: Stage, flow: String) raises:
    """Stop goes back to the open scene, with its components, selection and GI switch, also after a failed load. A step
    while paused leaves the game paused."""
    var registry = List[UInt64]()
    for ask in [0, 1, 4]:
        var rig = _open(pio, flow, stage, False, UInt64(ask))
        var authored = rig.wb.pie_authored.raw().entities_ptr
        var selected = rig.wb.pie_saved_selected
        _reach(rig, 30, 60)
        rig.command(CMD_PLAY_TOGGLE)
        rig.command(CMD_PLAY_STEP)
        rig.draw(FIXED_DT)
        if ask == 1:
            assert_equal(rig.clock()[].ticks, UInt64(0))
            assert_equal(rig.wb.selected_entity_id, scene_root(rig.wb.ecs))
        assert_equal(_script()[].answers, UInt64(Int(ask != 0)))
        assert_equal(rig.wb.pie_left_scene, ask == 1)
        rig.run(3, FIXED_DT)
        assert_equal(scene_sim_running(rig.wb.ecs), UInt32(0))
        assert_equal(rig.clock()[].ticks, UInt64(0) if ask == 1 else ASK_TICK)
        rig.command(CMD_PLAY_TOGGLE)
        rig.run(20, FIXED_DT)
        rig.wb.selected_entity_id = INVALID_ENTITY
        if ask == 1:  # Two objects of the other scene, the main one with the id of the saved selection.
            rig.wb.selected_entity_id = selected
            assert_true(rig.wb.tree_selection.reserve(2, _test_alloc_pages, _test_free_pages))
            rig.wb.tree_selection.ids()[unsafe_offset=0] = selected
            rig.wb.tree_selection.ids()[unsafe_offset=1] = selected + 1
            rig.wb.tree_selection.count = 2
            rig.wb.tree_selection.primary = selected
        rig.command(CMD_PLAY_STOP)
        assert_equal(rig.wb.tree_selection.count, 0)
        assert_equal((rig.wb.ecs.raw().entities_ptr, rig.wb.selected_entity_id), (authored, selected))
        assert_equal(rig.frame()[].sirius_guiding_enabled, UInt32(1))
        assert_equal(_script()[].ended, UInt64(1))
        registry.append(_registry(rig.wb.ecs))
        rig.close()
    assert_equal(registry[0], registry[1])
    assert_equal(registry[0], registry[2])


def check_stop_drops_the_map(mut pio: ProjectIo, stage: Stage, flow: String) raises:
    """Play after a Stop has the default map, not the one that the project bound in the session before."""
    _use(pio, _bind_k)
    var rig = _open(pio, flow, stage, False, 0)
    rig.run(2, FIXED_DT)
    assert_true(rig.clock()[].keys_bound)
    rig.command(CMD_PLAY_STOP)
    _use(pio, _tour)  # It binds no map.
    rig.command(CMD_PLAY_TOGGLE)
    assert_true(not rig.clock()[].keys_bound)
    for code in [UInt32(ord("K")), INPUT_KEY_SPACE]:
        rig.send(EVENT_KEY, code)
        rig.run(2, FIXED_DT)
        rig.send(EVENT_KEY_UP, code)
        rig.run(2, FIXED_DT)
        var jumps = rig.world()[].resource[Visit]().value().get().jumps
        assert_equal(jumps, UInt64(Int(code == INPUT_KEY_SPACE)))
    rig.close()


@fieldwise_init
struct VoxelHost(TrivialRegisterPassable):
    """The voxel pool of a renderer, and how it was last configured."""

    var swarm: SwarmTable
    var configures: UInt64
    var slots: UInt32


def _configure(ctx: OpaquePointer[MutUntrackedOrigin], count: UInt32, mode: UInt32) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[VoxelHost]()[]
    host.configures += 1
    host.slots = count
    return 0


def _no_write(
    ctx: OpaquePointer[MutUntrackedOrigin], first: UInt32, voxels: OpaquePointer[ImmAnyOrigin], count: UInt32
) abi("C") -> Int32:
    return -1


def check_voxels(mut pio: ProjectIo, stage: Stage, flow: String) raises:
    """Stop frees the voxels of the game once, and leaves a pool alone that the game did not configure."""
    var page = _test_alloc_pages(4096, 64).value()
    ref host = page.unsafe_bitcast[VoxelHost]()[]
    ref gpu = Pointer[GpuTelemetry, MutUntrackedOrigin](unsafe_from_address=Int(stage.gpu))[]
    gpu.swarm_table_ptr = UInt64(Int(page))
    for slots in [0, 32]:
        host = VoxelHost(SwarmTable(page, _configure, _no_write, 1024, 0), 0, 0)
        var rig = _open(pio, flow, stage, False, 0)
        rig.run(2, FIXED_DT)
        if slots != 0:
            assert_true(sim_configure_voxels(rig.world()[], slots))
            assert_equal((host.configures, host.slots), (UInt64(1), UInt32(32)))
        rig.command(CMD_PLAY_STOP)
        rig.run(2, FIXED_DT)
        rig.close()
        assert_equal((host.configures, host.slots), (UInt64(2 if slots != 0 else 0), UInt32(0)))
    gpu.swarm_table_ptr = 0
    _test_free_pages(page, 4096)


def _check_quit(mut rig: Rig, authored: UInt64, selected: UInt64) raises:
    """After the frame that quits. The next one must not find the request again."""
    ref f = rig.frame()[]
    assert_equal(f.frame_flags & FRAME_FLAG_CLOSE_APPROVED != 0, rig.player)
    assert_equal(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE, UInt32(0))
    if rig.player:
        f.frame_flags &= ~FRAME_FLAG_CLOSE_APPROVED
    else:
        assert_equal(rig.wb.mode, EDITOR_MODE_EDIT)
        assert_equal((rig.wb.ecs.raw().entities_ptr, rig.wb.selected_entity_id), (authored, selected))
        assert_equal(f.sirius_guiding_enabled, UInt32(1))
    rig.draw(FIXED_DT)
    assert_equal(f.frame_flags & FRAME_FLAG_CLOSE_APPROVED, UInt32(0))


def check_quit(mut pio: ProjectIo, stage: Stage, flow: String) raises:
    """The rest of the frame has no tick, and a scene asked for before (11) or after (10) the quit does not load."""
    for player in [False, True]:
        for ask in [9, 10, 11]:
            var rig = _open(pio, flow, stage, player, UInt64(ask), 3)
            var authored = rig.wb.pie_authored.raw().entities_ptr
            var selected = rig.wb.pie_saved_selected
            rig.draw(FIXED_DT)
            ref f = rig.frame()[]
            rig.send(EVENT_POINTER_BTN, MOUSE_LEFT, Float32(f.vp_x) + 9.0, Float32(f.vp_y) + 9.0)
            _reach(rig, 30, 60)
            assert_true(f.frame_flags & FRAME_FLAG_POINTER_CAPTURE != 0)
            var world = rig.world()[].raw().entities_ptr
            rig.draw(4.0 * FIXED_DT)
            assert_equal(_script()[].answers, UInt64(Int(ask != 9)))
            if player:
                assert_equal((rig.clock()[].ticks, rig.world()[].raw().entities_ptr), (ASK_TICK, world))
            else:  # Stop has destroyed the world of the game. A tick more would have counted in `Trip`.
                assert_equal((_script()[].ended, _script()[].ended_local), (UInt64(1), UInt64(1)))
            _check_quit(rig, authored, selected)
            rig.close()
            assert_equal(_logged()[], UInt64(0))


def check_slice_menu(mut pio: ProjectIo, stage: Stage, flow: String) raises:
    """QUIT of the playable slice, with the keyboard and with a click."""
    for player in [False, True]:
        for click in [False, True]:
            var rig = _open(pio, flow, stage, player, 0)
            var authored = rig.wb.pie_authored.raw().entities_ptr
            var selected = rig.wb.pie_saved_selected
            rig.run(2, FIXED_DT)
            rig.send(EVENT_KEY, UInt32(ord("P")))
            rig.run(2, FIXED_DT)
            rig.send(EVENT_KEY_UP, UInt32(ord("P")))
            rig.run(2, FIXED_DT)
            if click:
                ref f = rig.frame()[]
                var scale = min(Float32(f.vp_w) / 1920.0, Float32(f.vp_h) / 1080.0)
                var x = Float32(f.vp_x) + Float32(f.vp_w) * 0.5
                var y = Float32(f.vp_y) + Float32(f.vp_h) * 0.5 + 240.0 * scale  # Two buttons below RESPAWN
                rig.send(EVENT_POINTER_MOV, 0, x, y)
                rig.draw(FIXED_DT)
                rig.send(EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
                rig.draw(FIXED_DT)
                rig.send(EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)
            else:
                rig.send(EVENT_KEY, KEY_UP)  # From the first button to the last one
                rig.draw(FIXED_DT)
                rig.send(EVENT_KEY, KEY_ENTER)
            rig.draw(FIXED_DT)
            _check_quit(rig, authored, selected)
            rig.close()


def main() raises:
    var tracker = _trk_begin()
    var flow = String(argv()[1]) + "\0"
    var direct = String(argv()[2]) + "\0"
    var pio = ProjectIo(
        HostIoTable(_posix_read_file, _posix_write_file, 0, 0, 0), 0, 0, 1, 0, StaticTuple[UInt8, 80](fill=0),
    )
    _author(pio, String(argv()[1]) + "/alpha.mscene\0", 2, 1)
    _author(pio, String(argv()[1]) + "/gamma.mscene\0", 2, 1)
    for folder in [String(argv()[1]), String(argv()[2])]:
        _author(pio, folder + "/beta.mscene\0", 5, 0)
    var gpu = GpuTelemetry.empty()
    gpu.reserved0 = MESH_POOL_BUILTIN
    gpu.mesh_count = 3
    var ui = _test_alloc_pages(16384 * 64, 64).value()
    var camera = _test_alloc_pages(20480, 64).value()
    var ring = _test_alloc_pages(RING_BYTES, 64).value()
    var stage = Stage(
        UInt64(Int(Pointer(to=pio))), UInt64(Int(ui)), UInt64(Int(camera)), UInt64(Int(Pointer(to=gpu))), UInt64(Int(ring)))
    _use(pio, _tour)
    var part = String(argv()[3]) if len(argv()) > 3 else String("all")
    if part == "all" or part == "arrival": check_arrival(pio, stage, flow, direct)
    if part == "all" or part == "refusals": check_refusals(pio, stage, flow)
    if part == "all" or part == "input": check_input(pio, stage, flow)
    if part == "all" or part == "workbench": check_workbench(pio, stage, flow)
    if part == "all" or part == "workbench": check_stop_drops_the_map(pio, stage, flow)
    if part == "all" or part == "workbench": check_voxels(pio, stage, flow)
    if part == "all" or part == "quit": check_quit(pio, stage, flow)
    _use(pio, _menu)
    if part == "all" or part == "quit": check_slice_menu(pio, stage, flow)
    keep(pio); keep(gpu); keep(flow); keep(direct)
    _test_free_pages(ui, 16384 * 64)
    _test_free_pages(camera, 20480)
    _test_free_pages(ring, RING_BYTES)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    print("PASS SCENE FLOW | same scene from another one or from the start, refusals, input, Stop, quit")
