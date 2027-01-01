"""Component identity in scene files: released scenes, types that no code reads, and projects with types of one name."""

from std.benchmark import keep
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import EVENT_POINTER_MOV, FRAME_FLAG_PROJECT, FrameState
from audio import MalphasAudioWorld
from ecs import Entity, PersistedComponent, World
from ecs.archetype import entity_index, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.registry import COMP_FLAG_FOREIGN, COMP_FLAG_UNBOUND
from ecs.world import ecs_propagate_waves
from ecs.world_basis import KeepScale, WorldBasis
from ecs.world_migrate import ecs_claim_names, ecs_migrate_components
from ecs.world_storage import ecs_component_rows, ecs_find_component_by_hash
from physics import PhysicsWorld, physics_world_destroy
from scene.gpu_slots import world_from_hook
from scene.scene_animation import AnimCues
from scene.scene_camera import SceneCamera
from scene.scene_components import (
    LIGHT_KIND_DIRECTIONAL, LIGHT_KIND_POINT, LIGHT_KIND_SPOT, MaterialCoverage, PbrMaterial, SceneAnimator, SceneEnvironment,
    Collider, SceneLight,
)
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, AuthoredMeshRef, SceneRoleBindings, ecs_get_authored_mesh, ecs_resolve_role
from scene_fixtures import disk_io, disk_read, disk_remove_dir, disk_temp_dir, disk_write, name_scene, run, use_project
from sim_runtime import LogText, ProjectIo, SystemsTick, sim_load_mscene, sim_restart_authored, sim_world_destroy
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_workbench_inspect import _check
from test_workbench_inspector import _send, _tool
from test_workbench_scene_safety import assert_saved_animation
from vfs.archive import vfs_fnv1a_64_span
from vfs.vfs import (
    MSCENE_FLAG_FIELD_TABLE, VFS_ERR_ALLOC, VFS_ERR_CORRUPT, VFS_OK,MsceneCamera, MsceneView, mscene_load_span, vfs_rd_u32_span,
    vfs_wr_u32_span, vfs_wr_u64_span,
)
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_OPEN_PROJECT, CMD_PLAY_STOP, CMD_PLAY_TOGGLE, CMD_REDO, CMD_SAVE_SCENE, CMD_UNDO,
)
from workbench.play_session import scene_load_mscene_path
from workbench.state import LOG_ERR, LOG_INFO, LOG_WARN, UNDO_DEFAULT_SNAP_BYTES, EditorWorldState, editor_log_at, editor_log_count


@fieldwise_init
struct Health(Copyable, Movable):
    """What the first project calls `Health`."""

    var points: Float32
    var lives: Int32


@fieldwise_init
struct OtherHealth(Copyable, Movable, PersistedComponent):
    """What the second one does, and what a later build of the first one does."""

    comptime COMPONENT_NAME: StaticString = "Health"
    var shield: Float64


@fieldwise_init
struct Vitals(TrivialRegisterPassable, PersistedComponent):
    """A component of the project when it saved its scene."""

    comptime COMPONENT_NAME: StaticString = "game.Vitals"
    var points: Float32
    var lives: Int
    var team: Int32
    var immortal: Bool


struct VitalsNow(TrivialRegisterPassable, Defaultable, PersistedComponent):
    """The same component in a later build."""

    comptime COMPONENT_NAME: StaticString = "game.Vitals"
    var points: Float32
    var armor: Float32
    var lives: Float32
    var immortal: Bool

    def __init__(out self):
        self.points = 0
        self.armor = 10
        self.lives = 1
        self.immortal = False


@fieldwise_init
struct Orphan(Copyable, Movable):
    """A component that the project no longer has."""

    var weight: Float32


@fieldwise_init
struct Retired(Copyable, Movable, PersistedComponent):
    """A type of the engine that this build does not have."""

    comptime COMPONENT_NAME: StaticString = "malphas.Retired"
    var pose: Float32
    var value: Int64


@fieldwise_init
struct Passing(Copyable, Movable):
    """A component that no object keeps."""

    var ticks: UInt32


struct Marked(TrivialRegisterPassable):
    """A tag of the project."""

    def __init__(out self): pass


def _reads_other(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    ref w = world_from_hook(world)
    _ = w.register[Marked]()
    _ = w.register[OtherHealth]()
    _ = w.register[VitalsNow]()
    return 0


def _reads_first(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    _ = world_from_hook(world).register[Health]()
    return 0


def _reads_both(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    ref w = world_from_hook(world)
    _ = w.register[OtherHealth]()
    _ = w.register[Health]()
    return 0


def _session(dir: String, scene: String) raises -> EditorWorldState:
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(s, dir)
    name_scene(s, scene)
    return s^


def _warnings(s: EditorWorldState, news: Bool = False) -> List[String]:
    """The warnings and errors of the console, or with `news` the lines about types that changed without a loss."""
    var out = List[String]()
    for i in range(editor_log_count(s)):
        var line = editor_log_at(s, i)
        if line.level == LOG_INFO if news else (line.level == LOG_WARN or line.level == LOG_ERR):
            var text = String("")
            for k in range(Int(line.length)):
                text += chr(Int(line.text[k]))
            if not news or text.endswith("updated to the current fields"): out.append(text)
    return out^


def _three_with[T: Copyable & Deinitable](mut s: EditorWorldState, mut f: FrameState, name: String, value: T) raises:
    """A new scene that no file has yet."""
    assert_true(run(s, f, CMD_NEW_SCENE))
    name_scene(s, name)
    for _ in range(3):
        assert_true(_tool(s, f, '{"tool":"spawn_primitive","kind":"first"}'))
        var e = Entity.from_raw(s.selected_entity_id)
        _ = s.ecs.insert(e, value.copy())
        # The snapshot keeps the empty archetypes that these leave.
        assert_true(s.ecs.add_tag[Marked](e) and s.ecs.insert(e, Passing(1)))
        assert_true(s.ecs.remove[Marked](e) and s.ecs.remove[Passing](e))


def _schema(file: List[UInt8], hash: UInt64) raises -> Optional[Tuple[Int, Int, String]]:
    """Id, size and name of the entry with a hash."""
    var view = MsceneView.empty()
    assert_true(mscene_load_span(Span(file), view).is_ok())
    for i in range(view.header.schema_count):
        var entry = view.schema_at(i).value()
        if entry.schema_hash == hash:
            var name = String("")
            for k in range(32):
                if entry.name_byte(k) != 0:
                    name += chr(Int(entry.name_byte(k)))
            return (Int(entry.comp_id), Int(entry.size), name)
    return None


def _expect_release_scene(w: World) raises:
    """What `tests/fixtures/scenes/README.md` says of the v0.1.0 scene. The objects are in slots 2 to 12."""
    ref raw = w.raw()
    assert_equal(w.entity_count(), 12)
    for kind in range(1, 7):
        assert_equal(ecs_get_authored_mesh(w, make_entity_id(UInt32(kind + 1), raw.generation_of(kind + 1))), UInt32(kind))
    assert_equal(entity_index(ecs_resolve_role(w, ROLE_SPIN)), UInt32(2))
    assert_equal(entity_index(ecs_resolve_role(w, ROLE_MOVE)), UInt32(3))
    def at(i: Int) {imm} -> Entity:
        return Entity.from_raw(make_entity_id(UInt32(i), w.raw().generation_of(i)))
    assert_equal(w.get[PbrMaterial](at(2)).value().roughness, Float32(0.125))
    assert_equal(w.get[MaterialCoverage](at(2)).value().opacity, Float32(0.75))
    assert_equal(w.get[SceneLight](at(8)).value().intensity, Float32(21.5))
    assert_equal(w.get[SceneLight](at(8)).value().kind, LIGHT_KIND_POINT)
    assert_equal(w.get[SceneLight](at(9)).value().kind, LIGHT_KIND_SPOT)
    assert_equal(w.get[SceneLight](at(10)).value().kind, LIGHT_KIND_DIRECTIONAL)
    assert_equal(w.get[SceneCamera](at(11)).value().fov_deg, Float32(72.5))
    assert_equal(w.get[SceneEnvironment](at(12)).value().exposure_ev100, Float32(1.75))
    assert_equal(w.get[SceneAnimator](at(12)).value().speed, Float32(0.5))


def _load_player(
    mut w: World, f: FrameState, path: String, mut snap: UInt64, mut cap: UInt64, mut size: UInt64, mut note: LogText,
) -> Int32:
    var cam = MsceneCamera.default()
    var flags: UInt32 = 0; var cubes = False
    var c = path + "\0"
    var rc = sim_load_mscene(
        w, f.io_table_ptr, c.as_bytes().unsafe_ptr().as_imm(), _test_alloc_pages,
        _test_free_pages, cam, flags, snap, cap, size, note, cubes,
    )
    keep(c)
    return rc


def check_first_release(mut f: FrameState, dir: String) raises:
    var raw = open("tests/fixtures/scenes/v0.1.0.mscene", "r").read_bytes()
    var mesh = _schema(raw, 0xF3C7AA637DE820F1).value()
    var roles = _schema(raw, 0x4588A2E076F373A7).value()
    assert_equal(mesh[1], 8)
    assert_equal(roles[1], 128)
    var view = MsceneView.empty()
    assert_true(mscene_load_span(Span(raw), view).is_ok())
    assert_equal(view.header.field_count, UInt32(0))
    assert_equal(vfs_rd_u32_span(Span(raw), Int(view.header.payload_offset) + 24).value() & 0x20, UInt32(0))
    disk_write(dir + "/main.mscene", raw)

    var s = _session(dir, "main")
    assert_true(run(s, f, CMD_LOAD_SCENE))
    _expect_release_scene(s.ecs)
    assert_equal(len(_warnings(s)), 0)
    assert_true(run(s, f, CMD_SAVE_SCENE))
    editor_world_destroy(s, _test_free_pages)

    var saved = disk_read(dir + "/main.mscene")
    assert_true(mscene_load_span(Span(saved), view).is_ok())
    assert_true((view.header.flags & MSCENE_FLAG_FIELD_TABLE) != 0)
    for i in range(view.header.schema_count):
        var entry = view.schema_at(i).value()
        assert_true(entry.comp_id < 8 or entry.schema_hash >= 0x10000)
    # Nothing is left of the types that moved to another module.
    assert_true(not _schema(saved, 0xF3C7AA637DE820F1) and not _schema(saved, 0x4588A2E076F373A7))
    assert_equal(_schema(saved, 0x63EBAF2CAFB4482F).value()[2], "malphas.AuthoredMeshRef")
    assert_equal(_schema(saved, 0x6FA9A513A16E1D29).value()[2], "malphas.SceneRoleBindings")
    assert_equal(schema_hash_of[AuthoredMeshRef](), UInt64(0x63EBAF2CAFB4482F))
    assert_equal(schema_hash_of[SceneRoleBindings](), UInt64(0x6FA9A513A16E1D29))

    # The Player opens both files alike.
    for old in [True, False]:
        if old:
            disk_write(dir + "/main.mscene", raw)
        else:
            disk_write(dir + "/main.mscene", saved)
        var w = World.empty()
        var snap: UInt64 = 0
        var cap: UInt64 = 0
        var size: UInt64 = 0
        var note = LogText()
        assert_equal(_load_player(w, f, dir + "/main.mscene", snap, cap, size, note), VFS_OK)
        assert_equal(note.view().byte_length(), 0)
        _expect_release_scene(w)
        sim_world_destroy(w, _test_free_pages)
        _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap)), cap)


def _cue_owner(w: World) raises -> UInt64:
    for i in range(1, Int(w.raw().next_entity_index)):
        var eid = make_entity_id(UInt32(i), w.raw().generation_of(i))
        if w.has[AnimCues](Entity.from_raw(eid)): return eid
    raise Error("no object with cues")


def check_cues_release(mut f: FrameState, dir: String) raises:
    """Cues that v0.4.0 saved without a clip act in every clip. The fixture comes from a build of that tag."""
    comptime OLD: UInt64 = 0x43307548862A6511
    var raw = open("tests/fixtures/scenes/v0.4.0-cues.mscene", "r").read_bytes()
    assert_equal(_schema(raw, OLD).value()[1], 776)
    disk_write(dir + "/cues.mscene", raw)
    var w = World.empty()
    var snap: UInt64 = 0; var cap: UInt64 = 0; var size: UInt64 = 0
    var note = LogText()
    assert_equal(_load_player(w, f, dir + "/cues.mscene", snap, cap, size, note), VFS_OK)
    assert_equal(note.view().byte_length(), 0)
    assert_saved_animation(w, _cue_owner(w), scoped=False)
    sim_world_destroy(w, _test_free_pages)
    _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap)), cap)

    for old in [True, False]:  # The file of v0.4.0, and what this editor saves of it
        var s = _session(dir, "cues")
        assert_true(run(s, f, CMD_LOAD_SCENE))
        assert_saved_animation(s.ecs, _cue_owner(s.ecs), scoped=False)
        assert_equal(len(_warnings(s)), 0)
        var news = _warnings(s, news=True)
        assert_equal(len(news), Int(old))
        if old: assert_equal(news[0], "malphas.AnimCues (objects: 1): updated to the current fields")
        assert_true(run(s, f, CMD_SAVE_SCENE))
        editor_world_destroy(s, _test_free_pages)
        assert_true(not _schema(disk_read(dir + "/cues.mscene"), OLD))


def check_deleted_object(mut f: FrameState, dir: String) raises:
    """An archetype without objects keeps ids that no entry lists, and that this version gives to other components."""
    var old = open("tests/fixtures/scenes/v0.2.1-deleted-object.mscene", "r").read_bytes()
    assert_true(Bool(_schema(old, schema_hash_of[Collider]())) and not _schema(old, schema_hash_of[WorldBasis]()))
    disk_write(dir + "/deleted.mscene", old)
    for _ in range(2):  # The file of v0.2.1, and what this editor saves of it
        var s = _session(dir, "deleted")
        assert_true(run(s, f, CMD_LOAD_SCENE))
        assert_equal(s.ecs.entity_count(), 2)
        assert_true(Bool(s.ecs.get[Collider](Entity.from_raw(make_entity_id(2, s.ecs.raw().generation_of(2))))))
        assert_equal(len(_warnings(s)), 0)
        assert_true(run(s, f, CMD_SAVE_SCENE))
        editor_world_destroy(s, _test_free_pages)


def _basis(w: World, eid: UInt64) raises -> List[Float32]:
    var b = w.get[WorldBasis](Entity.from_raw(eid)).value()
    return [b.xx, b.xy, b.xz, b.yx, b.yy, b.yz, b.zx, b.zy, b.zz]


def _expect_turned(mut w: World, child: UInt64, basis: List[Float32]) raises:
    """The child derives the same axes again from the loaded components, and nothing else has its tag."""
    _ = ecs_propagate_waves(w.raw_mut(), True)
    var found = _basis(w, child)
    for i in range(9):
        assert_almost_equal(found[i], basis[i], String("leaf ", i), atol=1e-5)
    assert_equal(ecs_component_rows(w.raw(), Int(w.component_id[KeepScale]().raw())), 2)


def check_keep_scale(mut f: FrameState, dir: String) raises:
    """A tag keeps its meaning in a session and in a Player that register the tag of the project before it."""
    var systems: SystemsTick = _reads_other
    # The scene of v0.2.1 has bit 8 set and no entry for it.
    var old = open("tests/fixtures/scenes/v0.2.1-keep-scale.mscene", "r").read_bytes()
    assert_true(not _schema(old, schema_hash_of[KeepScale]()))
    disk_write(dir + "/main.mscene", old)
    var s = _session(dir, "main")
    assert_true(run(s, f, CMD_LOAD_SCENE))
    var child = make_entity_id(3, s.ecs.raw().generation_of(3))
    # Its parent has twice the size and is rolled 90 degrees. The child takes the roll and not the size.
    var unit: List[Float32] = [0.0, 1.0, 0.0, -1.0, 0.0, 0.0, 0.0, 0.0, 1.0]
    _expect_turned(s.ecs, child, unit)
    var before = _basis(s.ecs, child)
    # One that this editor saves, with a tag of the project on the parent.
    _ = s.ecs.add_tag[Marked](Entity.from_raw(make_entity_id(2, s.ecs.raw().generation_of(2))))
    assert_true(run(s, f, CMD_SAVE_SCENE))
    editor_world_destroy(s, _test_free_pages)
    assert_true(Bool(_schema(disk_read(dir + "/main.mscene"), schema_hash_of[KeepScale]())))

    s = _session(dir, "main")
    _ = s.ecs.register[Marked]()
    assert_true(run(s, f, CMD_LOAD_SCENE))
    _expect_turned(s.ecs, child, before)
    assert_equal(ecs_component_rows(s.ecs.raw(), Int(s.ecs.component_id[Marked]().raw())), 1)
    editor_world_destroy(s, _test_free_pages)

    var w = World.empty()
    var snap: UInt64 = 0
    var cap: UInt64 = 0
    var size: UInt64 = 0
    var note = LogText()
    assert_equal(_load_player(w, f, dir + "/main.mscene", snap, cap, size, note), VFS_OK)
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld()
    for restart in [False, True]:
        if restart:
            assert_true(sim_restart_authored(
                w, physics, audio, snap, size, MsceneCamera.default(), _test_alloc_pages, _test_free_pages,
            ))
        var tick = systems
        assert_equal(tick(UInt64(Int(Pointer(to=w))), 0, 0, 0), Int32(0))
        _expect_turned(w, child, before)
        assert_equal(ecs_component_rows(w.raw(), Int(w.component_id[Marked]().raw())), 1)
    physics_world_destroy(physics, _test_free_pages)
    sim_world_destroy(w, _test_free_pages)
    _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap)), cap)


def check_kept(mut f: FrameState, dir: String) raises:
    """A component that nothing reads stays in the file, and the log says so once."""
    var author = _session(dir, "retired")
    _three_with(author, f, "retired", Retired(1.5, -7))
    assert_true(run(author, f, CMD_SAVE_SCENE))
    editor_world_destroy(author, _test_free_pages)
    var saved = disk_read(dir + "/retired.mscene")
    var s = _session(dir, "retired")
    assert_true(run(s, f, CMD_LOAD_SCENE))
    assert_equal(_warnings(s), ["malphas.Retired (objects: 3): kept, no loaded type reads it"])
    # A field called `value` is only dropped from the path in `Cold` and `Sparse`.
    s.selected_entity_id = make_entity_id(2, s.ecs.raw().generation_of(2))
    _check(s, f, '{"tool":"inspect_entity","component":"Retired"}', '"fields":{"pose":1.5000,"value":-7}')
    assert_true(run(s, f, CMD_SAVE_SCENE) and disk_read(dir + "/retired.mscene") == saved)
    editor_world_destroy(s, _test_free_pages)

    # The console waits for the first tick, because the code of the project can still read the component.
    author = _session(dir, "health")
    _three_with(author, f, "health", Orphan(1.5))
    assert_true(run(author, f, CMD_SAVE_SCENE))
    editor_world_destroy(author, _test_free_pages)
    saved = disk_read(dir + "/health.mscene")
    s = _session(dir, "health")
    assert_true(run(s, f, CMD_LOAD_SCENE))
    assert_equal(len(_warnings(s)), 0)
    for build in range(1, 3):
        Pointer[ProjectIo, MutUntrackedOrigin](unsafe_from_address=Int(f.io_table_ptr))[].generation = UInt32(build)
        assert_true(run(s, f, CMD_PLAY_TOGGLE))
        for _ in range(3):
            f.frame_index += 1
            _send(s, f, EVENT_POINTER_MOV, 0)
        assert_true(run(s, f, CMD_PLAY_STOP))
        var lines = _warnings(s)
        assert_equal(len(lines), build)
        assert_equal(lines[build - 1], "Orphan (objects: 3): kept, no loaded type reads it")
    assert_true(run(s, f, CMD_SAVE_SCENE) and disk_read(dir + "/health.mscene") == saved)
    editor_world_destroy(s, _test_free_pages)


def _expect_vitals(w: World) raises:
    for i in range(2, 5):
        var v = w.get[VitalsNow](Entity.from_raw(make_entity_id(UInt32(i), w.raw().generation_of(i)))).value()
        assert_true(v.points == 80 and v.armor == 10 and v.lives == 1 and v.immortal)


def check_new_fields(mut f: FrameState, dir: String) raises:
    """The build that reads a scene has other fields. Play, Stop, Undo, Save and a restart in the Player agree."""
    var author = _session(dir, "vitals")
    _three_with(author, f, "vitals", Vitals(80, 3, -2, True))
    assert_true(run(author, f, CMD_SAVE_SCENE))
    editor_world_destroy(author, _test_free_pages)
    var saved = disk_read(dir + "/vitals.mscene")
    var s = _session(dir, "vitals")
    assert_true(run(s, f, CMD_LOAD_SCENE))
    for build in range(3, 5):  # `check_kept` used the generations before
        Pointer[ProjectIo, MutUntrackedOrigin](unsafe_from_address=Int(f.io_table_ptr))[].generation = UInt32(build)
        assert_true(run(s, f, CMD_PLAY_TOGGLE))
        for _ in range(3):
            f.frame_index += 1
            _send(s, f, EVENT_POINTER_MOV, 0)
        _expect_vitals(s.ecs)
        assert_true(run(s, f, CMD_PLAY_STOP))
        _expect_vitals(s.ecs)
        assert_equal(_warnings(s), ["game.Vitals.lives (objects: 3): reset, Int64 to Float32", "game.Vitals.team (objects: 3): dropped"])
        assert_equal(_warnings(s, news=True), ["game.Vitals (objects: 3): updated to the current fields"])
    assert_true(disk_read(dir + "/vitals.mscene") == saved)
    # The first step of the history has the old type.
    assert_true(_tool(s, f, '{"tool":"spawn_primitive","kind":"first"}'))
    assert_true(run(s, f, CMD_UNDO))
    assert_equal(s.ecs.entity_count(), 4)
    _expect_vitals(s.ecs)
    assert_true(run(s, f, CMD_SAVE_SCENE))
    editor_world_destroy(s, _test_free_pages)
    var now = disk_read(dir + "/vitals.mscene")
    assert_true(not _schema(now, schema_hash_of[Vitals]()) and Bool(_schema(now, schema_hash_of[VitalsNow]())))

    disk_write(dir + "/vitals.mscene", saved)
    var w = World.empty()
    var snap: UInt64 = 0
    var cap: UInt64 = 0
    var size: UInt64 = 0
    var note = LogText()
    assert_equal(_load_player(w, f, dir + "/vitals.mscene", snap, cap, size, note), VFS_OK)
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld()
    assert_equal(_reads_other(UInt64(Int(Pointer(to=w))), 0, 0, 0), Int32(0))
    ecs_claim_names(w.raw_mut())  # As at the end of a tick
    assert_true(ecs_migrate_components(w.raw_mut(), _test_alloc_pages, _test_free_pages))
    _expect_vitals(w)
    # The restart has the values before the next tick, from the registry of the running game.
    assert_true(sim_restart_authored(w, physics, audio, snap, size, MsceneCamera.default(), _test_alloc_pages, _test_free_pages))
    _expect_vitals(w)
    physics_world_destroy(physics, _test_free_pages)
    sim_world_destroy(w, _test_free_pages)
    _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap)), cap)


def check_two_projects(mut f: FrameState, dir: String, other: String) raises:
    """The second project opens in the session of the first, and neither takes the data of the other."""
    var author = _session(other, "main")
    _three_with(author, f, "main", OtherHealth(0.25))
    assert_true(run(author, f, CMD_SAVE_SCENE))
    editor_world_destroy(author, _test_free_pages)

    var s = _session(dir, "first")
    _three_with(s, f, "first", Health(80, 3))
    assert_true(run(s, f, CMD_SAVE_SCENE))
    var first = ecs_find_component_by_hash(s.ecs.raw(), schema_hash_of[Health]())
    assert_equal(s.ecs.raw().comp_descs()[unsafe_offset=first].flags & COMP_FLAG_UNBOUND, UInt8(0))
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + other + '"}'))
    assert_equal(s.ecs.raw().comp_descs()[unsafe_offset=first].flags & COMP_FLAG_UNBOUND, COMP_FLAG_UNBOUND)
    assert_equal(ecs_component_rows(s.ecs.raw(), first), 0)
    var second = ecs_find_component_by_hash(s.ecs.raw(), schema_hash_of[OtherHealth]())
    assert_true(second != first and ecs_component_rows(s.ecs.raw(), second) == 3)
    _ = s.ecs.register[OtherHealth]()
    assert_equal(s.ecs.get[OtherHealth](Entity.from_raw(make_entity_id(4, s.ecs.raw().generation_of(4)))).value().shield, 0.25)
    assert_equal(len(_warnings(s)), 0)
    assert_true(run(s, f, CMD_SAVE_SCENE))

    # Back in the first project, the name means its own type again, before and after its code runs.
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + dir + '"}'))
    assert_equal(ecs_component_rows(s.ecs.raw(), first), 3)
    for registered in [False, True]:
        if registered: _ = s.ecs.register[Health]()
        assert_true(_tool(s, f, '{"tool":"spawn_primitive","kind":"first"}'))
        assert_true(_tool(s, f, '{"tool":"add_component","component":"Health"}'))
        assert_equal(ecs_component_rows(s.ecs.raw(), first), 5 if registered else 4)
        assert_equal(ecs_component_rows(s.ecs.raw(), second), 0)
    assert_equal(s.ecs.get[Health](Entity.from_raw(make_entity_id(4, s.ecs.raw().generation_of(4)))).value().lives, 3)
    editor_world_destroy(s, _test_free_pages)
    for project in [(dir, "first"), (other, "main")]:
        s = _session(project[0], project[1])
        _ = s.ecs.register[Health]()
        _ = s.ecs.register[OtherHealth]()
        assert_true(run(s, f, CMD_LOAD_SCENE))
        var at = Entity.from_raw(make_entity_id(4, s.ecs.raw().generation_of(4)))
        assert_equal(Bool(s.ecs.get[Health](at)), project[0] == dir)
        assert_equal(Bool(s.ecs.get[OtherHealth](at)), project[0] == other)
        editor_world_destroy(s, _test_free_pages)


def check_history_between_projects(mut f: FrameState, dir: String, other: String) raises:
    """Undo and Redo cross the opening of the second project. The scenes are those of `check_two_projects`."""
    var s = _session(dir, "first")
    assert_true(run(s, f, CMD_LOAD_SCENE))
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + other + '"}'))
    var first = ecs_find_component_by_hash(s.ecs.raw(), schema_hash_of[Health]())
    var second = ecs_find_component_by_hash(s.ecs.raw(), schema_hash_of[OtherHealth]())
    assert_true(run(s, f, CMD_UNDO))
    for step in range(2):
        var open = first if step == 0 else second
        var closed = second if step == 0 else first
        assert_equal(ecs_component_rows(s.ecs.raw(), open), 3)
        assert_equal(ecs_component_rows(s.ecs.raw(), closed), 0)
        assert_equal(s.ecs.raw().comp_descs()[unsafe_offset=open].flags & COMP_FLAG_FOREIGN, UInt8(0))
        assert_equal(s.ecs.raw().comp_descs()[unsafe_offset=closed].flags & COMP_FLAG_FOREIGN, COMP_FLAG_FOREIGN)
        if step == 1: break
        # The first project plays, and its `Health` registers with the one of the second still in the session.
        var systems: SystemsTick = _reads_first
        ref io = Pointer[ProjectIo, MutUntrackedOrigin](unsafe_from_address=Int(f.io_table_ptr))[]
        var tick = io.tick
        io.tick = Pointer(to=systems).unsafe_bitcast[UInt64]()[]
        assert_true(run(s, f, CMD_PLAY_TOGGLE))
        for _ in range(3):
            f.frame_index += 1
            _send(s, f, EVENT_POINTER_MOV, 0)
        assert_true(run(s, f, CMD_PLAY_STOP))
        io.tick = tick
        assert_equal(s.ecs.raw().comp_descs()[unsafe_offset=first].flags & COMP_FLAG_UNBOUND, UInt8(0))
        assert_equal(ecs_component_rows(s.ecs.raw(), first), 3)
        assert_true(run(s, f, CMD_REDO))
    assert_true(run(s, f, CMD_SAVE_SCENE))
    editor_world_destroy(s, _test_free_pages)
    var saved = disk_read(other + "/main.mscene")
    assert_true(Bool(_schema(saved, schema_hash_of[OtherHealth]())) and not _schema(saved, schema_hash_of[Health]()))


def check_one_of_two_types(mut f: FrameState, dir: String) raises:
    """The scene has one of two types with the same name, and the other one is in the session before it."""
    var s = _session(dir, "first")
    var other = s.ecs.register[OtherHealth]().raw()
    assert_true(run(s, f, CMD_LOAD_SCENE))
    var health = ecs_find_component_by_hash(s.ecs.raw(), schema_hash_of[Health]())
    assert_true(ecs_component_rows(s.ecs.raw(), health) == 3 and ecs_component_rows(s.ecs.raw(), other) == 0)
    var systems: SystemsTick = _reads_both
    ref io = Pointer[ProjectIo, MutUntrackedOrigin](unsafe_from_address=Int(f.io_table_ptr))[]
    var tick = io.tick
    io.tick = Pointer(to=systems).unsafe_bitcast[UInt64]()[]
    for _ in range(2):
        assert_true(run(s, f, CMD_PLAY_TOGGLE))
        for _ in range(3):
            f.frame_index += 1
            _send(s, f, EVENT_POINTER_MOV, 0)
        assert_true(run(s, f, CMD_PLAY_STOP))
        assert_true(ecs_component_rows(s.ecs.raw(), health) == 3 and ecs_component_rows(s.ecs.raw(), other) == 0)
        assert_equal(_warnings(s), ["Health (objects: 3): kept, two types use this name"])
    io.tick = tick
    assert_true(run(s, f, CMD_SAVE_SCENE))
    editor_world_destroy(s, _test_free_pages)
    var saved = disk_read(dir + "/first.mscene")
    assert_true(Bool(_schema(saved, schema_hash_of[Health]())) and not _schema(saved, schema_hash_of[OtherHealth]()))


def _without_a_page(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Refuses the 4096 bytes where the ECS maps the entities of a small snapshot."""
    if size == 4096:
        return None
    return _test_alloc_pages(size, align)


def _without_undo_entry(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    if size == UNDO_DEFAULT_SNAP_BYTES:
        return None
    return _test_alloc_pages(size, align)


def check_refused(mut f: FrameState, dir: String) raises:
    """Each file that cannot open says why, and the open scene stays."""
    var s = _session(dir, "open")
    assert_true(run(s, f, CMD_NEW_SCENE))
    name_scene(s, "open")
    assert_true(_tool(s, f, '{"tool":"spawn_primitive","kind":"first"}'))
    _ = s.ecs.add_tag[Marked](Entity.from_raw(s.selected_entity_id))
    assert_true(run(s, f, CMD_SAVE_SCENE))
    var good = disk_read(dir + "/open.mscene")
    var view = MsceneView.empty()
    assert_true(mscene_load_span(Span(good), view).is_ok())
    var payload = Int(view.header.payload_offset)
    var end = payload + Int(view.header.payload_size)
    # The bit of a tag without an entry: the first archetype follows the 32 bytes of the snapshot header.
    var word = vfs_rd_u32_span(Span(good), payload + 32).value()
    var cases: List[Tuple[Int, UInt32, StaticString]] = [
        (0, UInt32(0), StaticString("open.mscene is not a scene")), (8, UInt32(0), StaticString("open.mscene is damaged")),
        (8, UInt32(2), StaticString("open.mscene needs a newer Malphas (format 2)")),
        (12, UInt32(10), StaticString("open.mscene needs a newer Malphas (flags 0x0008)")),
        (payload + 8, UInt32(3), StaticString("open.mscene needs a newer Malphas (snapshot 3)")),
        (payload + 32, word | UInt32(1) << 20, StaticString("open.mscene is damaged")),
        (12, UInt32(65538), StaticString("open.mscene has optional data 0x00010000 that a save drops")),
    ]
    var count = s.ecs.entity_count()
    for case_ in cases:
        var bad = good.copy()
        _ = vfs_wr_u32_span(Span(bad), case_[0], case_[1])
        _ = vfs_wr_u64_span(Span(bad), 88, vfs_fnv1a_64_span(Span(bad)[96:end].as_imm()))
        var covered = bad.copy()
        covered.resize(96, 0)
        covered.extend(Span(bad)[(end + 7) & ~7 : len(bad) - 8])
        _ = vfs_wr_u64_span(Span(bad), len(bad) - 8, vfs_fnv1a_64_span(Span(covered).as_imm()))
        disk_write(dir + "/open.mscene", bad)
        var before = len(_warnings(s))
        assert_equal(run(s, f, CMD_LOAD_SCENE), case_[1] == 65538, String(case_[2]))
        var lines = _warnings(s)
        assert_equal(len(lines), before + 1)
        assert_equal(lines[before], String(case_[2]))
        assert_equal(s.ecs.entity_count(), count)
        var w = World.empty()
        var snap: UInt64 = 0
        var cap: UInt64 = 0
        var size: UInt64 = 0
        var note = LogText()
        assert_equal(_load_player(w, f, dir + "/open.mscene", snap, cap, size, note) == VFS_OK, case_[1] == 65538)
        assert_equal(String(note.view()), String(case_[2]))
        if snap != 0:
            sim_world_destroy(w, _test_free_pages)
            _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap)), cap)

    # A scene without a snapshot is damaged, not too large.
    var empty = good.copy()
    empty.resize(payload, 0)
    for at in [12, 68, 80, 84]:
        _ = vfs_wr_u32_span(Span(empty), at, 0)
    _ = vfs_wr_u64_span(Span(empty), 88, vfs_fnv1a_64_span(Span(empty)[96:].as_imm()))
    disk_write(dir + "/open.mscene", empty)
    var w = World.empty()
    var snap: UInt64 = 0
    var cap: UInt64 = 0
    var size: UInt64 = 0
    var note = LogText()
    assert_equal(_load_player(w, f, dir + "/open.mscene", snap, cap, size, note), VFS_ERR_CORRUPT)
    assert_equal(String(note.view()), "open.mscene is damaged")
    assert_true(not run(s, f, CMD_LOAD_SCENE))
    var logged = _warnings(s)
    assert_equal(logged[len(logged) - 1], "open.mscene is damaged")

    # Without memory for the world or for the Undo entry, the file is not to blame.
    disk_write(dir + "/open.mscene", good)
    var path = dir + "/open.mscene\0"
    for undo in [False, True]:
        var rc: Int32
        if undo:
            rc = scene_load_mscene_path(s, f, _without_undo_entry, _test_free_pages, path.as_bytes().unsafe_ptr().as_imm())
        else:
            rc = scene_load_mscene_path(s, f, _without_a_page, _test_free_pages, path.as_bytes().unsafe_ptr().as_imm())
        assert_equal(rc, VFS_ERR_ALLOC)
        logged = _warnings(s)
        assert_equal(logged[len(logged) - 1], "Cannot read open.mscene")
        assert_equal(s.ecs.entity_count(), count)
    keep(path)
    name_scene(s, "none")
    s.document.name_len = 4
    assert_true(not run(s, f, CMD_LOAD_SCENE))
    var lines = _warnings(s)
    assert_equal(lines[len(lines) - 1], "Cannot read none.mscene")
    disk_write(dir + "/none.mscene", List[UInt8](length=66 << 20, fill=0))
    assert_true(not run(s, f, CMD_LOAD_SCENE))
    lines = _warnings(s)
    assert_equal(lines[len(lines) - 1], "none.mscene is too large")
    editor_world_destroy(s, _test_free_pages)


def main() raises:
    var track = _trk_begin()
    var dir = disk_temp_dir()
    var other = disk_temp_dir()
    var root = dir + "\0"
    var systems: SystemsTick = _reads_other
    var io = ProjectIo(
        disk_io(), UInt64(Int(root.as_bytes().unsafe_ptr())), Pointer(to=systems).unsafe_bitcast[UInt64]()[],
        1, 0, StaticTuple[UInt8, 80](fill=0),
    )
    var f = _make_empty_frame()
    f.frame_flags = FRAME_FLAG_PROJECT
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var cells = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(cells))
    var manifest = List[UInt8]()
    manifest.extend(StaticString("schema=1\nscenes=main\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n").as_bytes())
    disk_write(other + "/malphas.project", manifest)
    manifest.clear()
    manifest.extend(StaticString("schema=1\nscenes=first\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n").as_bytes())
    disk_write(dir + "/malphas.project", manifest)
    check_first_release(f, dir)
    check_cues_release(f, dir)
    check_deleted_object(f, dir)
    check_keep_scale(f, dir)
    check_kept(f, dir)
    check_new_fields(f, dir)
    check_two_projects(f, dir, other)
    check_history_between_projects(f, dir, other)
    check_one_of_two_types(f, dir)
    check_refused(f, dir)
    disk_remove_dir(dir, ["main.mscene", "cues.mscene", "deleted.mscene", "none.mscene", "retired.mscene", "health.mscene", "vitals.mscene", "first.mscene", "open.mscene", "malphas.project"])
    disk_remove_dir(other, ["main.mscene", "malphas.project"])
    _test_free_pages(cells, 16384 * 64)
    keep(root); keep(io)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
