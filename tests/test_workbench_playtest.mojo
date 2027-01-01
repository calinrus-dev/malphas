"""Agent tools of a Play session: `play_step` with ticks and held keys, `play_record`, `play_replay`, `play_state` and
`read_log`."""

from std.benchmark import keep
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import FRAME_FLAG_PROJECT, VK_CAP_REBAR, FrameState, VkCaps
from ecs import Entity, PersistedComponent
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_get_pos_checked, ecs_set_local_pos, ecs_spawn_archetype
from input import INPUT_EVENT_KEY, INPUT_KEY_ENTER, INPUT_MOD_SHIFT, InputActionMap, RawInputEvent
from scene.gpu_slots import world_from_hook
from scene.scene_refs import ROLE_MOVE, ecs_resolve_role
from scene.scene_state import scene_root
from scene_fixtures import WRITE_FAILS, disk_counter, disk_io, disk_remove_dir, disk_temp_dir, run, use_project
from sim_runtime import GAMEPLAY_ACTION_JUMP, ProjectIo, SystemsTick, sim_unbind_project_components
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_workbench_inspect import _check
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import CMD_NEW_SCENE
from workbench.play_query import ai_serialize_play_state_json
from workbench.state import (
    EDITOR_MODE_PAUSED, EDITOR_MODE_PLAY, LOG_ERR, LOG_INFO, EditorWorldState, editor_log,
)
from workbench.state_fmt import LabelText


def _walk(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Moves along X at two units per second, twice as fast with Shift. Z counts jump presses and Y jump releases."""
    ref w = world_from_hook(world)
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    var bits = dt_bits
    var step = Float32(2) * Pointer(to=bits).unsafe_bitcast[Float32]()[] * held.axis(0)
    if (held.modifiers & INPUT_MOD_SHIFT) != 0:
        step *= 2
    var x: Float32 = 0
    var y: Float32 = 0
    var z: Float32 = 0
    var hero = ecs_resolve_role(w, ROLE_MOVE)
    if not ecs_get_pos_checked(w.raw(), hero, x, y, z):
        return -1
    y += Float32(1) if held.action_just_released(GAMEPLAY_ACTION_JUMP) else Float32(0)
    z += Float32(1) if held.action_just_pressed(GAMEPLAY_ACTION_JUMP) else Float32(0)
    ecs_set_local_pos(w.raw_mut(), hero, x + step, y, z)
    return 0


@fieldwise_init
struct Stamina(TrivialRegisterPassable, PersistedComponent):
    """A component of the project when it saved its scene."""

    comptime COMPONENT_NAME: StaticString = "game.Stamina"
    var points: Float32


@fieldwise_init
struct StaminaNow(TrivialRegisterPassable, PersistedComponent):
    """The same component in a later build."""

    comptime COMPONENT_NAME: StaticString = "game.Stamina"
    var points: Float32
    var rest: Float32


def _walk_later(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _ = world_from_hook(world).register[StaminaNow]()
    return _walk(world, keys, dt_bits, layout)


def _frames(mut s: EditorWorldState, mut f: FrameState, count: Int):
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    for _ in range(count):
        _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
        f.frame_index += 1


def check_play(mut s: EditorWorldState, mut f: FrameState) raises:
    var root = scene_root(s.ecs)
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    # Entity 2 rests at (1, 2, 0). Entity 3 has Velocity and falls.
    s.selected_entity_id = ecs_spawn_archetype(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, root, 1, 2, 0)
    _check(s, f, '{"tool":"bind_role","role":"move"}', '"ok":true')
    s.selected_entity_id = ecs_spawn_archetype(
        s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask | COMP_VELOCITY, 0, root, 9, 90, 0,
    )
    _check(s, f, '{"tool":"bind_role","role":"spin"}', '"ok":true')

    # Play starts paused at tick 0 and waits for a step. A repeated pause request is a no-op.
    _check(s, f, '{"tool":"play_step"}', '"error":"not_playing"', 0)
    _check(s, f, '{"tool":"play_state"}', '"playing":false,"paused":false,"tick":0,')
    for _ in range(2):
        _check(s, f, '{"tool":"play_toggle","paused":true}', '"ok":true')
        _frames(s, f, 2)
        _check(s, f, '{"tool":"play_state"}', '"playing":true,"paused":true,"tick":0,"pending_ticks":0,')

    # 60 ticks are one second of game time at any host frame time.
    f.dt_seconds = 0.5
    _check(s, f, '{"tool":"play_step","ticks":60,"keys":["D"]}', '"ok":true')
    _frames(s, f, 1)
    _check(s, f, '{"tool":"play_state"}', '"tick":1,"pending_ticks":59,')
    _frames(s, f, 62)
    _check(s, f, '{"tool":"play_state"}', '"paused":true,"tick":60,"pending_ticks":0,"generation":1,"systems_status":"Systems ready",')
    _check(s, f, '{"tool":"play_state","role":"move"}', '"error_count":0,"roles":[{"role":"move","entity_id":2,"position":[3.0000,')
    _check(s, f, '{"tool":"play_state","role":"move"}', ',2.0000,0.0000],"velocity":[0.0000,0.0000,0.0000]}]}')
    _check(s, f, '{"tool":"play_state"}', '{"role":"spin","entity_id":3,"position":[9.0000,')
    _check(s, f, '{"tool":"play_state"}', '"velocity":[0.0000,-')
    _check(s, f, '{"tool":"play_state","role":"nobody"}', '"roles":[]}')

    # A key held by consecutive steps is a single press, even with idle frames between them. The next step releases it.
    for keys in ['["SPACE"]', '["SPACE","SHIFT","d"]', '[]']:
        var hold = String('{"tool":"play_step","ticks":3,"keys":') + String(keys) + "}"
        _check(s, f, hold, '"ok":true')
        _frames(s, f, 6)
    _check(s, f, '{"tool":"play_state","role":"move"}', '"tick":69,')
    _check(s, f, '{"tool":"play_state","role":"move"}', '"position":[3.2000,3.0000,1.0000]')

    # During a running Play, a step holds its keys for its ticks only.
    f.dt_seconds = 1.0 / 60.0
    _check(s, f, '{"tool":"play_toggle"}', '"ok":true')
    _check(s, f, '{"tool":"play_step","ticks":3,"keys":["A"]}', '"ok":true')
    _frames(s, f, 5)
    assert_equal(s.mode, EDITOR_MODE_PLAY)
    _check(s, f, '{"tool":"play_state","role":"move"}', '"paused":false,"tick":74,"pending_ticks":0,')
    _check(s, f, '{"tool":"play_state","role":"move"}', '"systems_status":"Systems active"')
    _check(s, f, '{"tool":"play_state","role":"move"}', '"position":[3.1000,3.0000,1.0000]')

    # Pausing cancels the remaining ticks.
    _check(s, f, '{"tool":"play_step","ticks":600}', '"ok":true')
    _check(s, f, '{"tool":"play_toggle","paused":true}', '"ok":true')
    _frames(s, f, 2)
    assert_equal(s.mode, EDITOR_MODE_PAUSED)
    _check(s, f, '{"tool":"play_state"}', '"tick":74,"pending_ticks":0,')

    for args in ['"ticks":0', '"ticks":601', '"ticks":1.5', '"ticks":"9"', '"keys":"D"', '"keys":["F13"]', '"keys":[""]',
                 '"keys":[4]', '"keys":[["D"]]', '"keys":["A","B","C","D","E","F","G","H","I"]', '"keys":["D"],"keys":["A"]']:
        var bad = String('{"tool":"play_step",') + String(args) + "}"
        _check(s, f, bad, '"error":"unknown_or_malformed_tool"', 0)
    assert_equal(s.pie_steps, UInt32(0))
    _check(s, f, '{"tool":"play_stop"}', '"ok":true')
    _frames(s, f, 1)
    _check(s, f, '{"tool":"play_state","role":"move"}', '"position":[1.0000,2.0000,0.0000]')


def check_state_hash(mut s: EditorWorldState, mut f: FrameState) raises:
    """The same steps end in the same reply. An authored move of an entity without a role changes it."""
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var bystander = ecs_spawn_archetype(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, scene_root(s.ecs), 5, 5, 5)
    var replies = List[List[UInt8]]()
    for session in range(3):
        if session == 2:
            ecs_set_local_pos(s.ecs.raw_mut(), bystander, 5, 5, 6)
        _check(s, f, '{"tool":"play_toggle","paused":true}', '"ok":true')
        _frames(s, f, 2)
        _check(s, f, '{"tool":"play_step","ticks":20,"keys":["D"]}', '"ok":true')
        _frames(s, f, 22)
        var reply = List[UInt8](length=4096, fill=0)
        ai_serialize_play_state_json(s, f, LabelText[32](), reply.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](), 4095)
        replies.append(reply^)
        _check(s, f, '{"tool":"play_stop"}', '"ok":true')
        _frames(s, f, 1)
    assert_true(replies[0] == replies[1])
    assert_true(replies[0] != replies[2])


def check_tape(mut s: EditorWorldState, mut f: FrameState) raises:
    """A key of the user comes back in a replay, which pauses at its end. Steps wait for the end of a tape."""
    for args in ['"name":"../walk"', '"paused":true', '"name":"walk","check":true']:
        var bad = String('{"tool":"play_record",') + String(args) + "}"
        _check(s, f, bad, '"error":"unknown_or_malformed_tool"', 0)
    _check(s, f, '{"tool":"play_replay","name":"walk"}', '"detail":"No recording with this name', 0)
    _check(s, f, '{"tool":"play_state"}', '"playing":false')

    _check(s, f, '{"tool":"play_record","name":"walk"}', '"ok":true')
    var press = Array[RawInputEvent, 1](fill=RawInputEvent(INPUT_EVENT_KEY, UInt32(ord("D")), 0.0, 0.0))
    f.input_events_ptr = UInt64(Int(press.unsafe_ptr()))
    f.input_count = 1
    _frames(s, f, 1)
    f.input_count = 0
    keep(press)
    _frames(s, f, 30)
    _check(s, f, '{"tool":"play_step"}', '"error":"tape_active"', 0)
    _check(s, f, '{"tool":"play_record","name":"other"}', '"error":"pie_active"', 0)
    _frames(s, f, 40)
    _check(s, f, '{"tool":"play_state"}', '"tape":{"mode":"recording","file":"walk.mlrp","ticks":71,')
    _check(s, f, '{"tool":"play_stop"}', '"ok":true')
    _check(s, f, '{"tool":"play_state"}', '"tape":{"mode":"recorded","file":"walk.mlrp","ticks":71,')

    _check(s, f, '{"tool":"play_replay","name":"walk","paused":true}', '"ok":true')
    _frames(s, f, 2)
    _check(s, f, '{"tool":"play_state"}', '"tape":{"mode":"replaying","file":"walk.mlrp","ticks":0,')
    _check(s, f, '{"tool":"play_toggle"}', '"ok":true')
    _frames(s, f, 20)
    _check(s, f, '{"tool":"play_toggle","paused":true}', '"ok":true')
    _frames(s, f, 3)
    _check(s, f, '{"tool":"play_toggle"}', '"ok":true')
    _frames(s, f, 53)
    _check(s, f, '{"tool":"play_state"}', '"paused":true,"tick":71,')
    _check(s, f, '{"tool":"play_state"}', '"tape":{"mode":"replayed","file":"walk.mlrp","ticks":71,')
    _check(s, f, '{"tool":"play_state","role":"move"}', '"position":[3.3667,2.0000,0.0000]')
    _check(s, f, '{"tool":"play_step"}', '"ok":true')
    _frames(s, f, 2)
    _check(s, f, '{"tool":"play_stop"}', '"ok":true')
    _frames(s, f, 1)

    # A refused request leaves the result of the last tape. Another scene is refused before its first tick.
    var hero = ecs_resolve_role(s.ecs, ROLE_MOVE)
    ecs_set_local_pos(s.ecs.raw_mut(), hero, 1, 2, 5)
    _check(s, f, '{"tool":"play_replay","name":"none"}', '"detail":"No recording with this name', 0)
    _check(s, f, '{"tool":"play_replay","name":"walk"}', '"detail":"The recording started from another scene"', 0)
    _check(s, f, '{"tool":"play_state"}', '"playing":false')
    _check(s, f, '{"tool":"play_state"}', '"tape":{"mode":"replayed","file":"walk.mlrp","ticks":71,')
    _check(s, f, '{"tool":"play_replay","name":"walk","check":false}', '"ok":true')
    _check(s, f, '{"tool":"play_stop"}', '"ok":true')
    ecs_set_local_pos(s.ecs.raw_mut(), hero, 1, 2, 0)

    _check(s, f, '{"tool":"play_record","name":"lost"}', '"ok":true')
    _frames(s, f, 3)
    disk_counter(WRITE_FAILS)[] = 1
    _check(s, f, '{"tool":"play_stop"}', '"ok":true,"tool":"play_stop","detail":"The recording was not written"}')
    disk_counter(WRITE_FAILS)[] = 0
    _check(s, f, '{"tool":"play_state"}', '"tape":{"mode":"idle","file":"lost.mlrp"')


def check_migrating_tape(mut s: EditorWorldState, mut f: FrameState) raises:
    """The first tick of the recording moves a component to a newer type, and Stop keeps that. It is still the same scene."""
    var hero = Entity.from_raw(ecs_resolve_role(s.ecs, ROLE_MOVE))
    assert_true(s.ecs.insert(hero, Stamina(5)))
    sim_unbind_project_components(s.ecs)  # As if an earlier build had saved the scene
    ref io = Pointer[ProjectIo, MutUntrackedOrigin](unsafe_from_address=Int(f.io_table_ptr))[]
    var tick = io.tick
    var later: SystemsTick = _walk_later
    io.tick = Pointer(to=later).unsafe_bitcast[UInt64]()[]
    _check(s, f, '{"tool":"play_record","name":"walk"}', '"ok":true')
    _frames(s, f, 5)
    _check(s, f, '{"tool":"play_stop"}', '"ok":true')
    assert_equal(s.ecs.get[StaminaNow](hero).value().points, Float32(5))
    _check(s, f, '{"tool":"play_replay","name":"walk"}', '"ok":true')
    _frames(s, f, 8)
    _check(s, f, '{"tool":"play_state"}', '"tape":{"mode":"replayed","file":"walk.mlrp","ticks":5,')
    _check(s, f, '{"tool":"play_stop"}', '"ok":true')
    _frames(s, f, 1)
    io.tick = tick


def check_palette_tape(mut s: EditorWorldState, mut f: FrameState) raises:
    """The palette records and replays the file with the name of the open scene, which has none yet."""
    for replay in [False, True]:
        s.cmd_palette_open = 1
        var typed: StaticString = "record play"
        var expected: StaticString = '"tape":{"mode":"recording","file":"scene.mlrp"'
        if replay:
            typed = "replay rec"
            expected = '"tape":{"mode":"replaying","file":"scene.mlrp"'
        var query = typed.as_bytes()
        for i in range(len(query)): s.cmd_palette_buf[i] = query[i]
        s.cmd_palette_len = Int32(len(query))
        _frames(s, f, 1)
        assert_equal(s.palette_count, 1)
        var enter = Array[RawInputEvent, 1](fill=RawInputEvent(INPUT_EVENT_KEY, INPUT_KEY_ENTER, 0.0, 0.0))
        f.input_events_ptr = UInt64(Int(enter.unsafe_ptr()))
        f.input_count = 1
        _frames(s, f, 1)
        f.input_count = 0
        keep(enter)
        assert_equal(s.cmd_palette_open, UInt32(0))
        _check(s, f, '{"tool":"play_state"}', expected)
        _frames(s, f, 3)
        _check(s, f, '{"tool":"play_stop"}', '"ok":true,"tool":"play_stop"}')
        _frames(s, f, 1)


def check_log(mut s: EditorWorldState, mut f: FrameState) raises:
    """The newest page by default, or lines from an offset. Clear keeps the error count."""
    s.log_total = 0
    s.now_s = 1.5
    for i in range(20):
        editor_log(s, LOG_ERR if i == 3 else LOG_INFO, 'bad "name"' if i == 3 else "fine")
    _check(s, f, '{"tool":"play_state"}', '"error_count":1,')
    _check(s, f, '{"tool":"read_log"}', '"total":20,"lines":[{"line":4,')
    _check(s, f, '{"tool":"read_log"}', '],"next_offset":20}')
    _check(
        s, f, '{"tool":"read_log","offset":3,"limit":1}',
        '"lines":[{"line":3,"time_s":1.50,"level":"error","text":"bad \\"name\\""}],"next_offset":4}',
    )
    _check(s, f, '{"tool":"read_log","offset":99}', '"lines":[],"next_offset":20}')
    for args in ['"limit":0', '"limit":65', '"offset":-1', '"offset":"3"']:
        var bad = String('{"tool":"read_log",') + String(args) + "}"
        _check(s, f, bad, '"error":"invalid_page"', 0)

    # The ring keeps 64 lines. Long lines overflow one reply, and the next page resumes at `next_offset`.
    for _ in range(64):
        editor_log(s, LOG_INFO, "a line with as many bytes as the Console keeps, which is eighty of them in each line")
    _check(s, f, '{"tool":"read_log","offset":0,"limit":64}', '"total":84,"lines":[{"line":20,', absent='"next_offset":84}')
    _check(s, f, '{"tool":"read_log","offset":68,"limit":64}', '],"next_offset":84}')


def main() raises:
    var track = _trk_begin()
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var folder = disk_temp_dir()
    var root = folder + "\0"
    var walk: SystemsTick = _walk
    var service = ProjectIo(
        disk_io(), UInt64(Int(root.as_bytes().unsafe_ptr())), Pointer(to=walk).unsafe_bitcast[UInt64]()[],
        1, 0, StaticTuple[UInt8, 80](fill=0),
    )
    var f = _make_empty_frame()
    var prims = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(prims))
    assert_true(run(s, f, CMD_NEW_SCENE))
    use_project(s, folder)
    f.frame_index = 1
    f.frame_flags = FRAME_FLAG_PROJECT
    f.io_table_ptr = UInt64(Int(Pointer(to=service)))
    _frames(s, f, 1)
    check_play(s, f)
    check_state_hash(s, f)
    check_log(s, f)
    check_tape(s, f)
    check_migrating_tape(s, f)
    check_palette_tape(s, f)
    keep(root); keep(service)
    editor_world_destroy(s, _test_free_pages)
    disk_remove_dir(folder, ["walk.mlrp", "scene.mlrp","+untitled.mscene.recovery"])
    _test_free_pages(prims, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
