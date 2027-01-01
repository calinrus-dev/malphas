"""A game loaded in another process goes on as the one that was saved: tick, entity handles, bodies, motions and skin clocks."""

from std.benchmark import keep
from std.memory import OpaquePointer
from std.sys import argv, size_of
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    MESH_POOL_BUILTIN, AnimClipDesc, FileTable, FrameState, GlbImport, GlbInstance, GlbMesh, GpuTelemetry, HostIoTable,
    HostRenderTable,
)
from anim_runtime.skin_runtime import SKIN_RUNTIME_MAX_SLOTS, _graph_at, skin_runtime_get_slot
from animation.cues import CueKind
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_set_typed, ecs_spawn_archetype
from math.vec import Vec3f
from physics import (
    BODY_FLAG_ALIVE, BODY_FLAG_SLEEPING, SHAPE_HULL, body_handle_make, physics_set_angular_velocity, physics_set_velocity,
    physics_world_required_bytes,
)
from physics.contact_cache import patches_at
from scene.gpu_slots import world_from_hook
from scene.scene_animation import AnimBlend, AnimCues
from scene.scene_components import ANIM_COMP_FLAG_FSM, Joint, SceneAnimator, rhi_register_scene_components
from scene.scene_refs import ROLE_MOVE, MeshAssetRef, ecs_bind_role, ecs_ensure_mesh_asset_cid, ecs_resolve_role
from scene.scene_state import scene_root
from sim_runtime import FIXED_DT, ProjectIo, sim_apply_impulse, sim_crossed_cues, sim_motions
from sim_runtime.replay import _mix_bodies, _sum_poses, ecs_world_state_hash_fnv64
from sim_runtime.joint_resource import sim_joint_travel, sim_set_joint
from scene_fixtures import _list, _remove, disk_write
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_addr, _trk_begin, _trk_end
from test_project_play_player_parity import RING_BYTES, Rig, Stage, _c_str, _posix_read_file, _posix_write_file, _use
from test_savegame import (
    LOAD, SAVE, SAVE_TICK, Bench, Fuel, Script, _ask, _file, _lines, _play, _reach, _rename, _script, _sealed, _state,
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
comptime STACK_TICK: UInt64 = 45  # The column sleeps and the other stack does not yet
comptime ROLE_SLAB: UInt64 = 7
comptime SPINNER: Float32 = 12  # Where these stand along X
comptime MOTOR: Float32 = 18
comptime LARGE: Float32 = 54
comptime SMALL: Float32 = 57
comptime SOLID: UInt64 = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
comptime MOVING: UInt64 = SOLID | COMP_VELOCITY
comptime TETRA_MESH: UInt32 = 5


def _tetra_file() -> Pointer[GlbImport, MutUntrackedOrigin]:
    """The only .glb, where `test_savegame` keeps a path."""
    return Pointer(to=_script()[].glb).unsafe_bitcast[GlbImport]()


def _import_tetra(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    result: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    if not path and mesh != TETRA_MESH: return -1
    result.unsafe_bitcast[GlbImport]()[] = _tetra_file()[]
    return 0


def _box(mut world: World, mask: UInt64, x: Float32, y: Float32, size: Vec3f = Vec3f(1, 1, 1)) -> UInt64:
    return ecs_spawn_archetype(
        world.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, scene_root(world), x, y, 0, 0, 0, 0, size.x, size.y, size.z)


def _fly(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """The project of `test_savegame`, which in the tick that saves pushes a box, and trades a slab for two boxes in the air.
    Each custom cue also pushes the box, so a cue that is lost or read twice changes the hash."""
    var saves = _script()[].ask & SAVE != 0
    var rc = _play(world, keys, dt_bits, layout)
    ref w = world_from_hook(world)
    var pushes = Float32(0)
    for crossed in sim_crossed_cues(w): pushes += Float32(crossed.cue.payload_u32)
    if pushes > 0 and not sim_apply_impulse(w, ecs_resolve_role(w, ROLE_MOVE), Vec3f(0.0, pushes, 0.0)): return -1
    if saves and not sim_apply_impulse(w, ecs_resolve_role(w, ROLE_MOVE), Vec3f(1.5, 0.0, -0.5)): return -1
    if saves and w.despawn(Entity.from_raw(ecs_resolve_role(w, ROLE_SLAB))):  # One takes the body slot of the slab.
        for x in [60, 63]: _ = _box(w, MOVING, Float32(x), 20)
    return rc


def _new_scene(bench: Bench, mut s: EditorWorldState) raises -> FrameState:
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(bench.pio))
    assert_true(editor_dispatch_command(s, f, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    return f


def _author_stacks(bench: Bench, paths: List[String]) raises:
    """A column on a slab, a stack that still has to land, a box in the air, a motor, four boxes for `_stir`, and a tetrahedron
    from a file: at rest under a box, and in motion at three scales. `_stir` removes the first to register its hull."""
    var s = EditorWorldState()
    var f = _new_scene(bench, s)
    assert_true(ecs_bind_role(s.ecs, _test_alloc_pages, _test_free_pages, ROLE_SLAB, _box(s.ecs, SOLID, 0, 0.5)))
    for i in range(4): _ = _box(s.ecs, MOVING, 0, 1.5 + Float32(i))
    for i in range(3):
        var box = _box(s.ecs, MOVING, 6, 1.2 + 1.02 * Float32(i))
        if i == 2: assert_true(ecs_bind_role(s.ecs, _test_alloc_pages, _test_free_pages, ROLE_MOVE, box))
    _ = _box(s.ecs, MOVING, SPINNER, 60, Vec3f(1, 2, 0.5))
    var arm = Joint.hinge(0, Vec3f(MOTOR - 0.5, 3, 0), Vec3f(-0.5, 0, 0), Vec3f(0, 0, 1), speed=2, force=30)
    assert_true(sim_set_joint(s.ecs, _box(s.ecs, MOVING, MOTOR, 3), arm))
    for x in [24, 28, 32, 36]: _ = _box(s.ecs, MOVING, Float32(x), 100)
    _ = _box(s.ecs, MOVING, 42.4, 2.2)
    var tetra = MeshAssetRef.empty()
    var name = StaticString("tetra.glb").as_bytes()
    for k in range(len(name)): tetra.path[k] = name[k]
    var cid = ecs_ensure_mesh_asset_cid(s.ecs, _test_alloc_pages, _test_free_pages)
    var large = _box(s.ecs, MOVING, LARGE, 3, Vec3f(1.3, 1.3, 1.3)); var small = _box(s.ecs, MOVING, SMALL, 0.6, Vec3f(0.7, 0.7, 0.7))
    for shown in [large, small, _box(s.ecs, SOLID, 42, 0.5, Vec3f(4, 1, 4)), _box(s.ecs, MOVING, 50, 0.9)]:
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, shown, cid, tetra))
    for path in paths: assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, _c_str(path)), Int32(0))
    editor_world_destroy(s, _test_free_pages)


def _body_at(mut rig: Rig, x: Float32) raises -> Int:
    ref physics = rig.physics()[]
    for b in range(physics.high_water):
        var alive = physics.u32_col(physics.off_flags)[unsafe_offset=b] & BODY_FLAG_ALIVE != 0
        if alive and physics.u64_col(physics.off_entity)[unsafe_offset=b] != 0 and abs(physics.f32_col(physics.off_px)[unsafe_offset=b] - x) < 1:
            return b
    raise Error("no body there")


def _stir(mut rig: Rig) raises:
    """Settings that no host changes, a spin, and five bodies that go while two come, which get their slots the other way round."""
    ref physics = rig.physics()[]
    physics.gravity_x = 0.1; physics.gravity_y = -7; physics.gravity_z = 0.2
    physics.solver_substeps = 6
    var b = _body_at(rig, SPINNER)
    physics_set_angular_velocity(
        physics, body_handle_make(UInt32(b), physics.u32_col(physics.off_gen)[unsafe_offset=b]), Vec3f(3, 1, 0.5))
    _reach(rig, 3)
    assert_true(_body_at(rig, LARGE) < _body_at(rig, SMALL))  # So the hull of the file was registered at its scale
    for x in [24, 28, 32, 36, Int(LARGE)]:
        var entity = physics.u64_col(physics.off_entity)[unsafe_offset=_body_at(rig, Float32(x))]
        assert_true(rig.world()[].despawn(Entity.from_raw(entity)))
    for x in [66, 70]: _ = _box(rig.world()[], MOVING, Float32(x), 100)
    _reach(rig, 4)
    var first = _body_at(rig, 66); var second = _body_at(rig, 70)
    var entities = physics.u64_col(physics.off_entity)
    assert_true((first < second) != (entities[unsafe_offset=first] & 0xFFFFFFFF < entities[unsafe_offset=second] & 0xFFFFFFFF))


def _author_fall(bench: Bench, path: String) raises:
    """Three boxes 200 m up, and three objects with one skin: a state machine with a layer, a blend space and clip 1."""
    var s = EditorWorldState()
    var f = _new_scene(bench, s)
    var root = scene_root(s.ecs)
    for i in range(3):
        var box = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, MOVING, 0, root, Float32(i) * 4, 200, 0)
        if i == 1: assert_true(ecs_bind_role(s.ecs, _test_alloc_pages, _test_free_pages, ROLE_MOVE, box))
    var cid = rhi_register_scene_components(s.ecs, _test_alloc_pages, _test_free_pages).animator_cid
    for i in range(3):
        var walker = ecs_spawn_archetype(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, SOLID, 0, root, Float32(i) * 4, 0.5, 9)
        var animator = SceneAnimator.default(0)
        if i == 0: animator.clip_index = 1
        if i == 1: assert_true(s.ecs.insert(Entity.from_raw(walker), AnimBlend(1.5, 0.0, 2.0, 0.0, 0.0, 0, 1, 0, 0)))
        if i == 2:
            animator.flags = ANIM_COMP_FLAG_FSM
            animator.layer_clip = 1; animator.layer_root_bone = 1; animator.layer_weight = 0.5
            # The tick that saves crosses the first cue, and the state machine takes that trigger in the next one, which
            # also crosses the second cue. In that one the project reads the third cue, which only acts in clip 0.
            var cues = AnimCues()
            cues.count = 3
            cues.time_s[2] = 0.51; cues.kind[2] = CueKind.custom.to_u32(); cues.payload_u32[2] = 1; cues.clip[2] = 1
            cues.time_s[0] = 0.51; cues.kind[0] = CueKind.gameplay.to_u32(); cues.payload_u32[0] = 1
            cues.time_s[1] = 0.525; cues.kind[1] = CueKind.audio.to_u32(); cues.payload_f32[1] = 1.0
            assert_true(s.ecs.insert(Entity.from_raw(walker), cues))
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, walker, cid, animator))
    assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, _c_str(path)), Int32(0))
    editor_world_destroy(s, _test_free_pages)


def _contact_ids(mut rig: Rig) -> UInt64:
    """The corners that the contacts of the awake bodies name."""
    ref physics = rig.physics()[]
    var total = UInt64(physics.arrays.patch_count)
    for i in range(physics.arrays.patch_count):
        ref p = patches_at(physics, physics.arrays.cache_a)[unsafe_offset=i]
        for k in range(Int(p.count)): total = total * 1099511628211 + UInt64(p.id[k])
    return total


def _go_on(mut rig: Rig, fps: Int, walker: Bool = False, saved: UInt64 = SAVE_TICK) raises -> List[UInt64]:
    """What the 61 ticks after the save lead to: hashes, voices and the handles of two new entities, or of a new walker."""
    assert_equal(_state(rig), (saved, saved))  # A state that no type has claimed yet does not enter the hash.
    var notes: List[UInt64] = [rig.hash()]
    _reach(rig, saved + 1)
    notes.append(rig.hash())
    # Voices stop with a load, and the stacks had some.
    notes.append(UInt64(rig.voices()) if saved == SAVE_TICK else UInt64(rig.physics()[].stats.contact_count))
    notes.append(_contact_ids(rig))
    _reach(rig, saved + 5, fps)
    notes.append(rig.hash())
    if walker:
        notes.append(rig.world()[].spawn(SceneAnimator.default(0)).raw())
        _reach(rig, saved + 7, fps)
        assert_equal(skin_runtime_get_slot(rig.skin()[], 0).time_s, 2 * FIXED_DT)  # Not the clock of the empty slot
    else:
        for _ in range(2): notes.append(rig.world()[].spawn(Fuel(1.0, 0)).raw())
    _reach(rig, saved + 61, fps)
    notes.append(rig.hash())
    return notes^


def _note(saves: String, name: String, notes: List[UInt64]) raises:
    var bytes = List[UInt8](length=8 * len(notes), fill=0)
    for i in range(len(notes)): _ = vfs_wr_u64_span(Span(bytes), 8 * i, notes[i])
    disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/" + name, bytes)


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
        assert_equal(len(sim_crossed_cues(rig.world()[])), 1)
        for i in range(2): assert_true(skin_runtime_get_slot(rig.skin()[], SKIN_RUNTIME_MAX_SLOTS + i).time_s > 0.0)
        assert_equal(rig.voices(), 0)
        var notes = _go_on(rig, 60)
        assert_equal(notes[2], UInt64(1))
        if player: assert_equal(notes, expected)
        expected = notes^
        for line in _lines(rig): raise Error(line)
        rig.close()
    _note(saves, "notes", expected)


def _soil(mut rig: Rig):
    """Puts NaN where no step reads: the bounds of the ground, the speed of the free slots, and islands that do not sleep."""
    ref physics = rig.physics()[]
    physics.u32_col(physics.off_min_y)[] = NAN_BITS
    for b in range(physics.high_water):
        var flags = physics.u32_col(physics.off_flags)[unsafe_offset=b]
        if flags == 0: physics.u32_col(physics.off_vx)[unsafe_offset=b] = NAN_BITS
        if flags & BODY_FLAG_SLEEPING == 0: physics.u32_col(physics.arrays.island)[unsafe_offset=b] = NAN_BITS


def check_save_stacks(bench: Bench, game: String, saves: String) raises:
    var expected = List[UInt64](); var records = List[List[UInt8]]()
    for player in [False, True]:
        var rig = bench.open(game, player)
        _stir(rig)
        _reach(rig, STACK_TICK - 1)
        if player: _soil(rig)
        var slot = StaticString("stack-player") if player else StaticString("stack-play")
        _ask(rig, SAVE, slot)
        assert_true(_script()[].accepted)
        assert_equal(rig.clock()[].ticks, STACK_TICK)
        ref physics = rig.physics()[]
        assert_true(physics.stats.sleeping_count >= 4 and physics.arrays.frozen_count >= 4)
        assert_equal((physics.free_count, sim_motions(rig.world()[]).value()[].count), (3, 1))
        var pressed = Float32(0)
        for i in range(physics.arrays.patch_count):
            pressed = max(pressed, patches_at(physics, physics.arrays.cache_a)[unsafe_offset=i].jn.reduce_max())
        assert_true(pressed > 0)
        assert_true(abs(physics.f32_col(physics.off_wx)[unsafe_offset=_body_at(rig, SPINNER)]) > 1)
        var stand = physics.u32_col(physics.off_flags)[unsafe_offset=_body_at(rig, 6)]
        assert_equal(stand & BODY_FLAG_SLEEPING, UInt32(0))
        var arm = physics.u64_col(physics.off_entity)[unsafe_offset=_body_at(rig, MOTOR)]
        assert_true(sim_joint_travel(rig.world()[], arm) > 0.5)
        for x in [Float32(50), SMALL]:
            assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=_body_at(rig, x)], SHAPE_HULL)
        var landed = False
        for i in range(physics.arrays.patch_count):
            ref p = patches_at(physics, physics.arrays.cache_a)[unsafe_offset=i]
            landed |= UInt32(_body_at(rig, SMALL)) in [p.body_a, p.body_b]
        assert_true(landed)
        assert_equal(physics.mesh_count, 1)
        var file = _file(saves, String(slot) + ".msave"); var at = _record(file, "malphas.physics")
        records.append(List[UInt8](Span(file)[at : at + 40 + Int(_word(file, at + 32))]))
        var notes = _go_on(rig, 60, saved=STACK_TICK)
        if player: assert_equal(notes, expected)
        expected = notes^
        for line in _lines(rig): raise Error(line)
        rig.close()
    assert_true(records[0] == records[1])
    _note(saves, "stack-notes", expected)


def check_load(
    bench: Bench, game: String, saves: String, notes_name: String, slots: List[StaticString], saved: UInt64
) raises:
    """In another process, so that no address is that of the save."""
    var expected = _file(saves, notes_name)
    for slot in slots:
        for reader in [False, True]:
            for fps in [30, 60, 144]:
                var rig = bench.open(game, reader)
                _ask(rig, LOAD, slot, fps)
                assert_equal(rig.clock()[].ticks, saved)
                var notes = _go_on(rig, fps, saved=saved)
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


def _word(file: List[UInt8], at: Int) raises -> UInt32:
    return vfs_rd_u32_span(Span(file), at).value()


def _record(file: List[UInt8], name: StaticString) raises -> Int:
    var bytes = name.as_bytes()
    for at in range(len(file) - len(bytes)):
        var k = 0
        while k < len(bytes) and file[at + k] == bytes[k]: k += 1
        if k == len(bytes): return at
    raise Error(name)


def _play_bad(mut rig: Rig, saves: String, file: List[UInt8], tick: UInt64, saved: UInt64) raises -> List[UInt64]:
    """What a load of `file` leads to: hashes, and the handles of two entities that take the free slots."""
    disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/bad.msave", file)
    _ask(rig, LOAD, "bad")
    assert_equal(rig.clock()[].ticks, tick)
    assert_equal(_state(rig), (saved, saved))
    var notes: List[UInt64] = [rig.hash()]
    for _ in range(2): notes.append(rig.world()[].spawn(Fuel(1.0, 0)).raw())
    _reach(rig, tick + 60, 30)
    notes.append(rig.hash())
    return notes^


def check_damaged(bench: Bench, game: String, saves: String) raises:
    """Damage to each of the records but that of the physics."""
    var good = _file(saves, "play.msave")
    var clock = _record(good, "malphas.clock"); var entities = _record(good, "malphas.entities")
    var motions = _record(good, "malphas.motions"); var skins = _record(good, "malphas.skins")
    var cues = _record(good, "malphas.cues")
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
        (motions + 48, UInt32(65536), StaticString(" motions")), (motions + 60, NAN_BITS, StaticString(" motions")),
        (motions + 68, UInt32(2), StaticString(" motions")),
        (cues + 32, UInt32(44), StaticString(" cues")), (cues + 40, UInt32(2), StaticString(" cues")),
        (cues + 44, UInt32(2), StaticString(" cues")), (cues + 44, UInt32(0xFFFFFFFF), StaticString(" cues")),
        (cues + 48, UInt32(65536), StaticString(" cues")), (cues + 64, NAN_BITS, StaticString(" cues")),
        (cues + 76, NAN_BITS, StaticString(" cues")), (cues + 84, UInt32(1), StaticString(" cues")),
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
    _check_refused(bench, game, saves, good, files, why, [clock, entities, motions, cues, skins], SAVE_TICK)

    # Without the clock the ticks start anew, but the saved poses go on, also in the first tick.
    disk_write(String(saves[byte=0 : saves.byte_length() - 1]) + "/bad.msave", files[1])
    for player in [False, True]:
        var rig = bench.open(game, player)
        _ask(rig, LOAD, "bad")
        assert_equal(rig.clock()[].ticks, UInt64(0))
        for tick in range(2):
            _reach(rig, UInt64(tick))
            for i in range(2):  # The blend space, whose clock runs faster, and clip 1
                var time_s = skin_runtime_get_slot(rig.skin()[], SKIN_RUNTIME_MAX_SLOTS + i).time_s
                assert_true(time_s > (Float32(SAVE_TICK) + Float32(tick) - 0.5) * FIXED_DT, String("tick ", tick, " pose ", i))
        rig.close()


def check_damaged_physics(bench: Bench, game: String, saves: String) raises:
    var good = _file(saves, "stack-play.msave")
    var record = _record(good, "malphas.physics")
    var head = record + 48
    var rows = Int(_word(good, head + 8)); var free = Int(_word(good, head + 16)); var joints = Int(_word(good, head + 28))
    var patches = Int(_word(good, head + 20) + _word(good, head + 24))
    var bodies = head + 72; var joint = bodies + 8 * rows
    var columns = joint + 144 * joints; var stack = columns + 4 * 38 * rows
    var patch = stack + 4 * free; var owner = patch + 112 * patches; var shape = owner + 8 * joints
    var flags = columns + 4 * 32 * rows; var hull = 0
    while _word(good, columns + 4 * (35 * rows + hull)) != SHAPE_HULL: hull += 1
    var cases: List[Tuple[Int, UInt32]] = [
        (record + 32, _word(good, record + 32) - 1), (record + 40, UInt32(2)), (record + 44, _word(good, record + 44) + 1),
        (record + 44, UInt32(0xFFFFFFFF)), (head, UInt32(1)), (head + 8, UInt32(rows + 1)), (head + 8, UInt32(0xFFFFFFFF)),
        (head + 12, UInt32(0)), (head + 12, _word(good, head + 12) + 4), (head + 12, UInt32(65608)),
        (head + 16, UInt32(free + 1)), (head + 20, UInt32(0xFFFFFFFF)), (head + 24, UInt32(0xFFFFFFFF)),
        (head + 28, UInt32(joints + 1)), (head + 28, UInt32(0xFFFFFFFF)), (head + 32, UInt32(0)), (head + 32, UInt32(257)),
        (head + 36, UInt32(2)), (head + 44, NAN_BITS), (head + 68, UInt32(0x7F800000)),
        (bodies + 8 * hull, UInt32(65536)), (columns + 4 * hull, NAN_BITS), (flags + 4 * hull, UInt32(0x103)), (flags, UInt32(3)),
        (flags + 4 * hull, UInt32(2)), (flags + 4 * hull, UInt32(0)), (columns + 4 * (35 * rows + hull), UInt32(6)),
        (columns + 4 * (37 * rows + hull), UInt32(hull + 1)), (stack, UInt32(rows)), (stack, UInt32(hull)),
        (stack, _word(good, stack + 4)), (joint, UInt32(4)), (joint + 24, NAN_BITS), (joint + 132, UInt32(4)),
        (joint + 136, UInt32(6)), (joint + 140, NAN_BITS), (patch, UInt32(rows)), (patch + 4, UInt32(rows)),
        (patch + 8, UInt32(5)), (patch + 16, NAN_BITS), (patch + 52, UInt32(0x7F800000)), (patch + 108, NAN_BITS),
        (owner, UInt32(65536)), (shape, UInt32(rows)), (shape + 4, NAN_BITS),
        (columns + 4 * hull, UInt32(0x7E967699)), (columns + 4 * (6 * rows + hull), UInt32(0x7149F2CA)),  # 1e38 and 1e30
        (columns + 4 * (13 * rows + hull), UInt32(0xBF800000)), (columns + 4 * (16 * rows + hull), UInt32(0xBF800000)),
        (columns + 4 * (17 * rows + hull), UInt32(0xBF800000)),
    ]
    var files = List[List[UInt8]]()
    for case_ in cases: files.append(_sealed(good, case_[0], case_[1]))
    files.append(_sealed(_sealed(good, bodies + 8 * hull, 0), bodies + 8 * hull + 4, 0))
    # A free slot whose island is far outside, and a body whose island is that slot.
    var gone = Int(_word(good, stack)); var linked = gone + 1; var islands = columns + 4 * 37 * rows
    while _word(good, flags + 4 * linked) == 0: linked += 1
    assert_true(linked < rows)
    files.append(_sealed(_sealed(good, islands + 4 * gone, UInt32(0xFFFFFFF0)), islands + 4 * linked, UInt32(gone)))
    var why = List[String](length=len(files), fill=" physics")
    _check_refused(bench, game, saves, good, files, why, [record], STACK_TICK)

    # There is memory for the bodies of the entities, but not for a saved world of the largest capacity.
    var track = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr())
    var large = _sealed(good, head + 12, 65600)
    for player in [False, True]:
        var rig = bench.open(game, player)
        var without = _play_bad(rig, saves, _sealed(good, record + 8, 0x78636F6C), STACK_TICK, STACK_TICK)
        assert_equal(len(_lines(rig)), 0)
        track[unsafe_offset=5] = physics_world_required_bytes(65600)
        var notes = _play_bad(rig, saves, large, STACK_TICK, STACK_TICK)
        track[unsafe_offset=5] = 0
        assert_equal(notes, without)
        assert_equal(_lines(rig), [String("Out of memory for the saved bodies, which start anew")])
        rig.close()


def check_far_body(bench: Bench, game: String) raises:
    """Steps carry a body past the limit of a spawn, and a load leaves it there."""
    for player in [False, True]:
        var rig = bench.open(game, player)
        _ask(rig, LOAD, "stack-play")
        ref physics = rig.physics()[]
        var b = _body_at(rig, SPINNER)
        var body = body_handle_make(UInt32(b), physics.u32_col(physics.off_gen)[unsafe_offset=b])
        while physics.f32_col(physics.off_px)[unsafe_offset=b] < 2e6:
            physics_set_velocity(physics, body, Vec3f(1e6, 0, 0))
            rig.draw(FIXED_DT)
            assert_true(rig.clock()[].ticks < STACK_TICK + 200)
        _ask(rig, SAVE, "far")
        assert_true(_script()[].accepted)
        var x = physics.f32_col(physics.off_px)[unsafe_offset=b]
        # `Tour` moves across loads as a `SessionState` resource and `Loose` is not saved, so compare ticks, ECS, bodies, and poses.
        var saved = (rig.clock()[].ticks, ecs_world_state_hash_fnv64(rig.world()[]), _mix_bodies(0, physics), _sum_poses(rig.skin()[]))
        rig.draw(FIXED_DT)
        _ask(rig, LOAD, "far")
        var loaded = (rig.clock()[].ticks, ecs_world_state_hash_fnv64(rig.world()[]), _mix_bodies(0, rig.physics()[]), _sum_poses(rig.skin()[]))
        assert_equal(physics.f32_col(physics.off_px)[unsafe_offset=b], x)
        assert_equal(loaded, saved)
        for line in _lines(rig): raise Error(line)
        rig.close()


def _check_refused(
    bench: Bench, game: String, saves: String, good: List[UInt8], files: List[List[UInt8]], why: List[String],
    records: List[Int], saved: UInt64,
) raises:
    """A record that does not fit is left out with one line in the log, and the game plays on as from a file without it."""
    for player in [False, True]:
        var rig = bench.open(game, player)
        var without = List[UInt64]()
        for i in range(len(files)):
            var tick = UInt64(0) if why[i].startswith(" clock") else saved
            var before = len(_lines(rig))
            if i == 0 or why[i] != why[i - 1]:
                var file = good.copy()
                for record in records:  # An unknown name is not a damaged record.
                    var name = String(" ")
                    var at = record + 8
                    while good[at] != 0: name += chr(Int(good[at])); at += 1
                    if name in why[i]: file = _sealed(file, record + 8, 0x78636F6C)
                without = _play_bad(rig, saves, file, tick, saved)
                assert_equal(len(_lines(rig)), before, why[i])
            assert_equal(_play_bad(rig, saves, files[i], tick, saved), without, String("case ", i))
            var lines = _lines(rig)
            assert_equal(len(lines), before + 1, String("case ", i))
            assert_equal(lines[before], "bad.msave has records that do not fit and start anew:" + why[i])
        rig.close()


def main() raises:
    var tracker = _trk_begin()
    for i in range(size_of[Script]()): _script().unsafe_bitcast[UInt8]()[unsafe_offset=i] = 0
    var game = String(argv()[1]) + "\0"
    var other = String(argv()[2]) + "\0"  # Opens the scene with the stacks
    var saves = String(argv()[3]) + "\0"
    var part = String(argv()[4])
    var mock = _make_mock_state()
    _u32p(mock, OFF_TAKES)[] = 1
    Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=mock + OFF_CLIPS)[unsafe_offset=1].duration = 0.75
    var render = HostRenderTable(
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), mock_set_instances, mock_describe, mock_set_palette, 1,
        mock_set_morph_weights, 0, _import_tetra,
    )
    var points: List[Float32] = [-0.5, -0.5, -0.5, 0.5, -0.5, -0.5, 0, -0.5, 0.5, 0, 0.5, 0]
    var corners: List[UInt32] = [0, 1, 2, 0, 3, 1, 1, 3, 2, 2, 3, 0]
    var mesh = GlbMesh(
        points.unsafe_ptr().as_imm().unsafe_origin_cast[ImmUntrackedOrigin](),
        corners.unsafe_ptr().as_imm().unsafe_origin_cast[ImmUntrackedOrigin](), 4, 12,
    )
    var object = GlbInstance(
        StaticTuple[Float32, 3](fill=0), 1, StaticTuple[Float32, 4](fill=1), StaticTuple[Float32, 3](fill=0), 1, 1, 0, 0, 0, 0, 0, 0, 0)
    _tetra_file()[] = GlbImport(
        UInt64(Int(Pointer(to=object))), UInt64(Int(Pointer(to=mesh))), 0, 1, 1, TETRA_MESH, 11, StaticTuple[UInt8, 96](fill=0))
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
        _author_stacks(bench, [String(argv()[1]) + "/beta.mscene\0", String(argv()[2]) + "/beta.mscene\0"])
        check_save_stacks(bench, other, saves)
    elif part == "load": check_load(bench, game, saves, "notes", ["play", "player"], SAVE_TICK)
    elif part == "stacks": check_load(bench, game, saves, "stack-notes", ["stack-play", "stack-player"], STACK_TICK)
    elif part == "orphan": check_orphan(bench, game)
    elif part == "damaged": check_damaged(bench, game, saves)
    elif part == "damaged-physics":
        check_damaged_physics(bench, game, saves)
        check_far_body(bench, game)
    else: raise Error("No such part")
    assert_equal(_script()[].made, _script()[].ended)
    keep(pio); keep(files); keep(render); keep(gpu); keep(game); keep(other); keep(saves)
    keep(points); keep(corners); keep(mesh); keep(object)
    _test_free_pages(ui, 16384 * 64)
    _test_free_pages(camera, 20480)
    _test_free_pages(ring, RING_BYTES)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    print("PASS SAVEGAME", part)
