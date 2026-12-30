"""A game loaded in another process goes on as the one that was saved: tick, entity handles, queued motions and skin clocks."""

from std.benchmark import keep
from std.memory import OpaquePointer
from std.sys import argv, size_of
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import MESH_POOL_BUILTIN, AnimClipDesc, FileTable, GpuTelemetry, HostIoTable, HostRenderTable
from anim_runtime.skin_runtime import SKIN_RUNTIME_MAX_SLOTS, _graph_at, skin_runtime_get_slot
from animation.cues import CueKind
from ecs import Entity
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_set_typed, ecs_spawn_archetype
from math.vec import Vec3f
from scene.gpu_slots import world_from_hook
from scene.scene_animation import AnimBlend, AnimCues
from scene.scene_components import ANIM_COMP_FLAG_FSM, SceneAnimator, rhi_register_scene_components
from scene.scene_refs import ROLE_MOVE, ecs_bind_role, ecs_resolve_role
from scene.scene_state import scene_root
from sim_runtime import FIXED_DT, ProjectIo, sim_apply_impulse, sim_motions
from sim_runtime.replay import _sum_poses, ecs_world_state_hash_fnv64, replay_fnv64_mix_u64
from scene_fixtures import _list, _remove, disk_write
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_project_play_player_parity import RING_BYTES, Rig, Stage, _c_str, _posix_read_file, _posix_write_file, _use
from test_savegame import (
    LOAD, SAVE, SAVE_TICK, Bench, Fuel, Script, _ask, _file, _lines, _no_glb, _play, _reach, _rename, _script, _sealed, _state,
)
from test_skin_runtime import (
    OFF_CLIPS, OFF_TAKES, STATE_BYTES, _make_mock_state, _test_free, _u32p, mock_describe, mock_set_instances,
    mock_set_morph_weights, mock_set_palette,
)
from vfs.vfs import vfs_rd_u32_span, vfs_rd_u64_span, vfs_wr_u64_span
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import CMD_NEW_SCENE, EditorCommand, editor_dispatch_command
from workbench.play_session import scene_save_mscene_path
from workbench.state import EditorWorldState

comptime NAN_BITS: UInt32 = 0x7FC00000


def _fly(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """The project of `test_savegame`, which pushes a box in the tick that saves."""
    var saves = _script()[].ask & SAVE != 0
    var rc = _play(world, keys, dt_bits, layout)
    ref w = world_from_hook(world)
    if saves and not sim_apply_impulse(w, ecs_resolve_role(w, ROLE_MOVE), Vec3f(1.5, 0.0, -0.5)): return -1
    return rc


def _author_fall(bench: Bench, path: String) raises:
    """Three boxes 200 m up, and three objects with one skin: a state machine with a layer, a blend space and clip 1."""
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(bench.pio))
    assert_true(editor_dispatch_command(s, f, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    var solid = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var root = scene_root(s.ecs)
    for i in range(3):
        var box = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid | COMP_VELOCITY, 0, root, Float32(i) * 4, 200, 0)
        if i == 1: assert_true(ecs_bind_role(s.ecs, _test_alloc_pages, _test_free_pages, ROLE_MOVE, box))
    var cid = rhi_register_scene_components(s.ecs, _test_alloc_pages, _test_free_pages).animator_cid
    for i in range(3):
        var walker = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, solid, 0, root, Float32(i) * 4, 0.5, 9)
        var animator = SceneAnimator.default(0)
        if i == 0: animator.clip_index = 1
        if i == 1: assert_true(s.ecs.insert(Entity.from_raw(walker), AnimBlend(1.5, 0.0, 2.0, 0.0, 0.0, 0, 1, 0, 0)))
        if i == 2:
            animator.flags = ANIM_COMP_FLAG_FSM
            animator.layer_clip = 1; animator.layer_root_bone = 1; animator.layer_weight = 0.5
            # The tick that saves crosses the first cue, and the state machine takes that trigger in the next one, which
            # also crosses the second cue.
            var cues = AnimCues()
            cues.count = 2
            cues.time_s[0] = 0.51; cues.kind[0] = CueKind.gameplay.to_u32(); cues.payload_u32[0] = 1
            cues.time_s[1] = 0.525; cues.kind[1] = CueKind.audio.to_u32(); cues.payload_f32[1] = 1.0
            assert_true(s.ecs.insert(Entity.from_raw(walker), cues))
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, walker, cid, animator))
    assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, _c_str(path)), Int32(0))
    editor_world_destroy(s, _test_free_pages)


def _hash(mut rig: Rig, walker: Bool) -> UInt64:
    """The hash of the game. After a despawn it leaves out the bodies, as a load closes the gaps between them."""
    if not walker: return rig.hash()
    return replay_fnv64_mix_u64(ecs_world_state_hash_fnv64(rig.world()[]), _sum_poses(rig.skin()[]))


def _go_on(mut rig: Rig, fps: Int, walker: Bool = False) raises -> List[UInt64]:
    """What the 61 ticks after the save lead to: hashes, voices and the handles of two new entities, or of a new walker."""
    assert_equal(_state(rig), (SAVE_TICK, SAVE_TICK))  # A state that no type has claimed yet does not enter the hash.
    var notes: List[UInt64] = [_hash(rig, walker)]
    _reach(rig, SAVE_TICK + 1)
    notes.append(_hash(rig, walker))
    notes.append(UInt64(rig.voices()))
    _reach(rig, SAVE_TICK + 5, fps)
    notes.append(_hash(rig, walker))
    if walker:
        notes.append(rig.world()[].spawn(SceneAnimator.default(0)).raw())
        _reach(rig, SAVE_TICK + 7, fps)
        assert_equal(skin_runtime_get_slot(rig.skin()[], 0).time_s, 2 * FIXED_DT)  # Not the clock of the empty slot
    else:
        for _ in range(2): notes.append(rig.world()[].spawn(Fuel(1.0, 0)).raw())
    _reach(rig, SAVE_TICK + 61, fps)
    notes.append(_hash(rig, walker))
    return notes^


def check_save(bench: Bench, game: String, saves: String) raises:
    var expected = List[UInt64]()
    for player in [False, True]:
        var rig = bench.open(game, player)
        _reach(rig, SAVE_TICK - 1)
        var spare = List[Entity]()
        for _ in range(6): spare.append(rig.world()[].spawn(Fuel(1.0, 0)))
        # From the higher index to the lower one, as a load without the order gives them back in the other.
        for i in [4, 1]: assert_true(rig.world()[].despawn(spare[i]))
        _ask(rig, SAVE, StaticString("player") if player else StaticString("play"))
        assert_true(_script()[].accepted)
        assert_equal(rig.clock()[].ticks, SAVE_TICK)
        assert_equal((rig.world()[].raw().free_count, sim_motions(rig.world()[]).value()[].count), (UInt32(2), 1))
        assert_equal(_graph_at(rig.skin()[], 0)[].fsm.pending_trigger, UInt32(1))
        for i in range(2): assert_true(skin_runtime_get_slot(rig.skin()[], SKIN_RUNTIME_MAX_SLOTS + i).time_s > 0.0)
        assert_equal(rig.voices(), 0)
        var notes = _go_on(rig, 60)
        assert_equal(notes[2], UInt64(1))
        if player: assert_equal(notes, expected)
        expected = notes^
        for line in _lines(rig): raise Error(line)
        rig.close()
    var bytes = List[UInt8](length=8 * len(expected), fill=0)
    for i in range(len(expected)): _ = vfs_wr_u64_span(Span(bytes), 8 * i, expected[i])
    disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/notes", bytes)


def check_load(bench: Bench, game: String, saves: String) raises:
    """In another process, so that no address is that of the save."""
    var expected = _file(saves, "notes")
    for slot in [StaticString("play"), StaticString("player")]:
        for reader in [False, True]:
            for fps in [30, 60, 144]:
                var rig = bench.open(game, reader)
                _ask(rig, LOAD, slot, fps)
                assert_equal(rig.clock()[].ticks, SAVE_TICK)
                var notes = _go_on(rig, fps)
                for i in range(len(notes)):
                    var what = String(slot, " reader ", reader, " fps ", fps, " note ", i)
                    assert_equal(notes[i], vfs_rd_u64_span(Span(expected), 8 * i).value(), what)
                for line in _lines(rig): raise Error(line)
                rig.close()


def check_orphan(bench: Bench, game: String) raises:
    """A slot that lost all its walkers, the last one at twice the speed and with a layer, goes on as the saved one."""
    for player in [False, True]:
        var rig = bench.open(game, player)
        _reach(rig, SAVE_TICK - 2)
        var owner = Entity.from_raw(skin_runtime_get_slot(rig.skin()[], 0).owner)
        var animator = rig.world()[].get[SceneAnimator](owner).value()
        assert_equal(animator.layer_weight, Float32(0.5))
        animator.speed = 2.0
        assert_true(rig.world()[].insert(owner, animator))
        _reach(rig, SAVE_TICK - 1)
        assert_equal(skin_runtime_get_slot(rig.skin()[], 0).speed, Float32(2.0))
        for i in range(SKIN_RUNTIME_MAX_SLOTS, SKIN_RUNTIME_MAX_SLOTS + 2):
            assert_true(rig.world()[].despawn(Entity.from_raw(skin_runtime_get_slot(rig.skin()[], i).owner)))
        assert_true(rig.world()[].despawn(owner))
        _ask(rig, SAVE, "orphan")
        assert_true(_script()[].accepted)
        assert_equal(skin_runtime_get_slot(rig.skin()[], 0).owner, INVALID_ENTITY)
        var expected = _go_on(rig, 60, walker=True)
        for fps in [30, 60]:
            _ask(rig, LOAD, "orphan", fps)
            assert_equal(rig.clock()[].ticks, SAVE_TICK)
            assert_equal(_go_on(rig, fps, walker=True), expected)
        for line in _lines(rig): raise Error(line)
        rig.close()


def _record(file: List[UInt8], name: StaticString) raises -> Int:
    var bytes = name.as_bytes()
    for at in range(len(file) - len(bytes)):
        var k = 0
        while k < len(bytes) and file[at + k] == bytes[k]: k += 1
        if k == len(bytes): return at
    raise Error(name)


def _play_bad(mut rig: Rig, saves: String, file: List[UInt8], tick: UInt64) raises -> List[UInt64]:
    """What a load of `file` leads to: hashes, and the handles of two entities that take the free slots."""
    disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/bad.msave", file)
    _ask(rig, LOAD, "bad")
    assert_equal(rig.clock()[].ticks, tick)
    assert_equal(_state(rig), (SAVE_TICK, SAVE_TICK))
    var notes: List[UInt64] = [rig.hash()]
    for _ in range(2): notes.append(rig.world()[].spawn(Fuel(1.0, 0)).raw())
    _reach(rig, tick + 60, 30)
    notes.append(rig.hash())
    return notes^


def check_damaged(bench: Bench, game: String, saves: String) raises:
    """A record that does not fit is left out with one line in the log, and the game plays on as from a file without it."""
    var good = _file(saves, "play.msave")
    var clock = _record(good, "malphas.clock"); var entities = _record(good, "malphas.entities")
    var motions = _record(good, "malphas.motions"); var skins = _record(good, "malphas.skins")
    var first = skins + 48; var second = first + 72; var third = second + 72  # The slot, then two instances
    var next = vfs_rd_u32_span(Span(good), entities + 44).value()
    var cases: List[Tuple[Int, UInt32, StaticString]] = [
        (clock + 32, UInt32(12), StaticString(" clock")), (clock + 40, UInt32(2), StaticString(" clock")),
        (clock + 44, UInt32(1), StaticString(" clock")),
        (entities + 32, UInt32(20), StaticString(" entities")), (entities + 40, UInt32(2), StaticString(" entities")),
        (entities + 44, next + 1, StaticString(" entities")), (entities + 48, UInt32(1), StaticString(" entities")),
        (entities + 52, UInt32(1), StaticString(" entities")), (entities + 56, UInt32(0), StaticString(" entities")),
        (entities + 56, UInt32(1), StaticString(" entities")), (entities + 56, UInt32(0xFFFFFFFF), StaticString(" entities")),
        (entities + 60, vfs_rd_u32_span(Span(good), entities + 56).value(), StaticString(" entities")),
        (motions + 32, UInt32(28), StaticString(" motions")), (motions + 40, UInt32(0), StaticString(" motions")),
        (motions + 44, UInt32(2), StaticString(" motions")), (motions + 44, UInt32(0xFFFFFFFF), StaticString(" motions")),
        (motions + 48, UInt32(4096), StaticString(" motions")), (motions + 60, NAN_BITS, StaticString(" motions")),
        (motions + 68, UInt32(2), StaticString(" motions")),
        (skins + 32, UInt32(220), StaticString(" skins")), (skins + 40, UInt32(0), StaticString(" skins")),
        (skins + 44, UInt32(81), StaticString(" skins")), (first, UInt32(1), StaticString(" skins")),
        (first + 4, UInt32(9), StaticString(" skins")), (first + 8, UInt32(1), StaticString(" skins")),
        (first + 12, UInt32(1), StaticString(" skins")), (first + 16, UInt32(2), StaticString(" skins")),
        (first + 20, NAN_BITS, StaticString(" skins")), (first + 24, UInt32(2), StaticString(" skins")),
        (first + 24, UInt32(0xFFFFFFFF), StaticString(" skins")), (first + 36, UInt32(2), StaticString(" skins")),
        (first + 36, UInt32(0xFFFFFFFE), StaticString(" skins")), (first + 60, UInt32(0x7F800000), StaticString(" skins")),
        (first + 68, UInt32(4), StaticString(" skins")), (second, UInt32(0), StaticString(" skins")),
        (second + 8, UInt32(80), StaticString(" skins")),
        (third, vfs_rd_u32_span(Span(good), second).value(), StaticString(" skins")),
        (third + 8, UInt32(SKIN_RUNTIME_MAX_SLOTS), StaticString(" skins")),
    ]
    var files = List[List[UInt8]](); var why = List[String]()
    for case_ in cases:
        files.append(_sealed(good, case_[0], case_[1]))
        why.append(String(case_[2]))
    files.append(_sealed(_sealed(good, clock + 40, 0), skins + 40, 0))
    why.append(" clock skins")
    for player in [False, True]:
        var rig = bench.open(game, player)
        var without = List[UInt64]()
        for i in range(len(files)):
            var tick = UInt64(0) if why[i].startswith(" clock") else SAVE_TICK
            var before = len(_lines(rig))
            if i == 0 or why[i] != why[i - 1]:
                var file = good.copy()
                for record in [clock, entities, motions, skins]:  # An unknown name is not a damaged record.
                    var name = String(" ")
                    var at = record + 8
                    while good[at] != 0: name += chr(Int(good[at])); at += 1
                    if name in why[i]: file = _sealed(file, record + 8, 0x78636F6C)
                without = _play_bad(rig, saves, file, tick)
                assert_equal(len(_lines(rig)), before, why[i])
            assert_equal(_play_bad(rig, saves, files[i], tick), without, String("case ", i))
            var lines = _lines(rig)
            assert_equal(len(lines), before + 1, String("case ", i))
            assert_equal(lines[before], "bad.msave has records that do not fit and start anew:" + why[i])
        rig.close()


def main() raises:
    var tracker = _trk_begin()
    for i in range(size_of[Script]()): _script().unsafe_bitcast[UInt8]()[unsafe_offset=i] = 0
    var game = String(argv()[1]) + "\0"
    var saves = String(argv()[3]) + "\0"
    var part = String(argv()[4])
    var mock = _make_mock_state()
    _u32p(mock, OFF_TAKES)[] = 1
    Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=mock + OFF_CLIPS)[unsafe_offset=1].duration = 0.75
    var render = HostRenderTable(
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), mock_set_instances, mock_describe, mock_set_palette, 1,
        mock_set_morph_weights, 0, _no_glb,
    )
    var files = FileTable(_remove, _rename, _list, UInt64(Int(saves.as_bytes().unsafe_ptr())))
    var pio = ProjectIo(
        HostIoTable(_posix_read_file, _posix_write_file, 0, UInt64(Int(Pointer(to=render))), 0, UInt64(Int(Pointer(to=files)))),
        0, 0, 1, 0, StaticTuple[UInt8, 80](fill=0),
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
    _use(pio, _fly)
    if part == "save":
        _author_fall(bench, String(argv()[1]) + "/alpha.mscene\0")
        check_save(bench, game, saves)
    elif part == "load": check_load(bench, game, saves)
    elif part == "orphan": check_orphan(bench, game)
    elif part == "damaged": check_damaged(bench, game, saves)
    else: raise Error("No such part")
    assert_equal(_script()[].made, _script()[].ended)
    keep(pio); keep(files); keep(render); keep(gpu); keep(game); keep(saves)
    _test_free_pages(ui, 16384 * 64)
    _test_free_pages(camera, 20480)
    _test_free_pages(ring, RING_BYTES)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    print("PASS SAVEGAME", part)
