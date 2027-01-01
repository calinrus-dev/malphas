"""Objects that a project copies from a template while the game runs, and the matrix that places its HUD markers.

Run it from the root of the repository: the saved game is of the scene of examples/project.
"""

from std.benchmark import keep
from std.ffi import external_call
from std.math import pi
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from abi.host import FileEntry, FileTable, FrameState, HostIoTable
from anim_runtime.skin_runtime import SkinRuntime
from audio import MalphasAudioWorld
from ecs import ChildOf, CoreDisabled, Entity, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_DISABLED, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import ecs_frame, ecs_spawn_archetype
from hud import HudDrawList, HudMarker, HudRect, project_world_marker
from input import InputActionMap
from math.vec import Vec3f
from physics import INVALID_BODY, PhysicsWorld, physics_world_destroy
from renderer.planner import SceneView, rhi_keep_poses
from renderer.pose_blend import PoseBlend
from scene.scene_components import COLLIDER_BOX, PRIM_CUBE, Collider, Joint, SceneCamera, rhi_register_scene_components
from scene.scene_refs import ecs_bind_role, ecs_role_hash_bytes
from scene.scene_runtime import scene_step_simulation, scene_world_init
from scene.scene_state import scene_set_camera, scene_set_root, scene_state_get, scene_state_set
from sim_runtime import (
    FIXED_DT, HUD_OVERLAY_ANCHORS, HudBuffer, HudFrame, LogText, SimClock, find_role, get_position, set_position,
    sim_bind_hud_resource, sim_body_of, sim_build_physics, sim_change_scene, sim_enter_scene, sim_hud, sim_load_game, sim_save_game, sim_spawn, sim_step_physics_with_audio, sim_view_projection, sim_world_destroy,
    sim_write_save, spawn_copy,
)
from sim_runtime.replay import ecs_world_state_hash_fnv64

comptime SOLID = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
comptime SCRATCH: UInt64 = 4096
comptime AT_FDCWD: Int32 = -100


@fieldwise_init
struct Armor(TrivialRegisterPassable):
    """A component of a project."""
    var plates: UInt32


struct Marked(TrivialRegisterPassable):
    """A tag of a project."""
    def __init__(out self): pass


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


def _remove(root: Pointer[UInt8, ImmAnyOrigin], file: Pointer[UInt8, ImmAnyOrigin]) abi("C") -> Int32:
    return -1


def _list(
    root: Pointer[UInt8, ImmAnyOrigin], folder: Pointer[UInt8, ImmAnyOrigin],
    files: Optional[Pointer[FileEntry, MutUntrackedOrigin]], capacity: UInt32,
) abi("C") -> Int32:
    return -1


def _object(mut world: World, parent: UInt64, at: Vec3f, hidden: Bool = False) -> Entity:
    """A box of 1 m, which has a body unless it is hidden."""
    var made = Entity.from_raw(ecs_spawn_archetype(
        world.raw_mut(), _alloc, _free, SOLID | COMP_DISABLED if hidden else SOLID, 0, parent, at.x, at.y, at.z,
    ))
    _ = world.insert(made, Collider(COLLIDER_BOX, 1.0, 1.0, 1.0, 0.6, 0.2, 1.0))
    return made


struct Stage(Movable):
    """A scene whose role `box` is a hidden box with a hidden child, 1 m to its right."""

    var world: World
    var root: UInt64
    var template: Entity
    var child: Entity

    def __init__(out self) raises:
        self.world = World.empty()
        assert_equal(scene_world_init(self.world, _alloc, 1, 256, _free), Int32(0))
        _ = rhi_register_scene_components(self.world, _alloc, _free)
        self.root = ecs_spawn_archetype(self.world.raw_mut(), _alloc, _free, SOLID, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
        scene_set_root(self.world, self.root)
        self.template = _object(self.world, self.root, Vec3f(0.0, 2.0, 0.0), hidden=True)
        self.child = _object(self.world, self.template.raw(), Vec3f(1.0, 0.0, 0.0), hidden=True)
        assert_true(self.world.insert(self.template, Armor(7)) and self.world.add_tag[Marked](self.child))
        var role = StaticString("box")
        assert_true(ecs_bind_role(
            self.world, _alloc, _free, ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length()), self.template.raw()
        ))

    def settle(mut self):
        """What the host does between the tick of a project and the next physics step."""
        _ = scene_step_simulation(self.world, 0.0, 1, None, False)


def _only_child(world: World, parent: Entity) raises -> Entity:
    var found = Array[Entity, 4](fill=Entity.INVALID)
    assert_equal(world.relation_sources[ChildOf](parent, Span(found)), 1)
    return found[0]


def test_copy_of_a_hidden_template() raises:
    var stage = Stage()
    var before = stage.world.entity_count()
    assert_false(Bool(find_role(stage.world, "box")))
    var made = sim_spawn(stage.world, "box", Vec3f(5.0, 1.0, 0.0), Float32(pi / 2))
    assert_true(Bool(made))
    var copy = made.value()
    assert_equal(stage.world.entity_count(), before + 2)
    assert_equal(get_position(stage.world, copy).value().x, 5.0)
    assert_equal(stage.world.get[Armor](copy).value().plates, 7)

    var part = _only_child(stage.world, copy)
    assert_true(part != stage.child and stage.world.has[Marked](part))
    assert_true(stage.world.has[CoreDisabled](stage.template) and stage.world.has[CoreDisabled](stage.child))
    assert_false(stage.world.has[CoreDisabled](copy) or stage.world.has[CoreDisabled](part))
    # A quarter turn about +Y brings the child from +X to -Z of its parent.
    var at = ecs_frame(stage.world.raw(), part.raw()).at
    assert_almost_equal(at.x, 5.0, atol=1e-5)
    assert_almost_equal(at.y, 1.0, atol=1e-5)
    assert_almost_equal(at.z, -1.0, atol=1e-5)
    assert_false(Bool(find_role(stage.world, "box")))  # The role stays with the template.
    sim_world_destroy(stage.world, _free)


def test_body_from_the_next_step() raises:
    var stage = Stage()
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    assert_true(sim_build_physics(physics, stage.world, _alloc, _free))
    var made = sim_spawn(stage.world, "box", Vec3f(5.0, 1.0, 0.0), 0.0).value()
    var part = _only_child(stage.world, made)
    stage.settle()
    assert_equal(sim_body_of(physics, made), INVALID_BODY)
    var scratch = _alloc(SCRATCH, 64).value()
    _ = sim_step_physics_with_audio(stage.world, physics, audio, UInt64(Int(scratch)), SCRATCH, FIXED_DT)
    assert_true(sim_body_of(physics, made) != INVALID_BODY and sim_body_of(physics, part) != INVALID_BODY)
    assert_equal(sim_body_of(physics, stage.template), INVALID_BODY)
    assert_equal(sim_body_of(physics, stage.child), INVALID_BODY)
    _free(scratch, SCRATCH)
    physics_world_destroy(physics, _free)
    sim_world_destroy(stage.world, _free)


def test_nothing_stays_of_a_refused_copy() raises:
    var stage = Stage()
    var before = stage.world.entity_count()
    assert_false(Bool(sim_spawn(stage.world, "barrel", Vec3f(0.0, 0.0, 0.0), 0.0)))
    assert_equal(stage.world.entity_count(), before)

    var last = Entity.INVALID
    while stage.world.entity_count() + 2 < Int(stage.world.raw().max_entities):  # Slot 0 holds none
        last = _object(stage.world, stage.root, Vec3f(0.0, 0.0, 0.0))
    for room in [1, 0]:  # The copy takes two slots.
        before = stage.world.entity_count()
        assert_equal(before + 1 + room, Int(stage.world.raw().max_entities))
        assert_false(Bool(sim_spawn(stage.world, "box", Vec3f(0.0, 0.0, 0.0), 0.0)))
        assert_equal(stage.world.entity_count(), before)
        if room == 1: _ = _object(stage.world, stage.root, Vec3f(0.0, 0.0, 0.0))
    assert_true(stage.world.despawn(last))
    assert_false(Bool(sim_spawn(stage.world, "box", Vec3f(0.0, 0.0, 0.0), 0.0)))
    last = _only_child(stage.world, stage.template)
    assert_true(last == stage.child and stage.world.despawn(last))
    assert_true(Bool(sim_spawn(stage.world, "box", Vec3f(0.0, 0.0, 0.0), 0.0)))
    sim_world_destroy(stage.world, _free)


def test_joints_hold_on_to_the_copy() raises:
    """A joint inside the template ties the same parts of the copy. One to the ground moves and turns with it."""
    var stage = Stage()
    var origin = Vec3f(0.0, 0.0, 0.0)
    assert_true(stage.world.insert(stage.child, Joint.fixed(stage.template.raw(), Vec3f(0.5, 0.0, 0.0), origin)))
    assert_true(stage.world.insert(stage.template, Joint.hinge(0, Vec3f(1.0, 2.0, 0.0), origin, Vec3f(1.0, 0.0, 0.0))))
    var made = sim_spawn(stage.world, "box", Vec3f(5.0, 1.0, 0.0), Float32(pi / 2)).value()
    var inner = stage.world.get[Joint](_only_child(stage.world, made)).value()
    assert_equal(inner.target_entity, made.raw())
    assert_equal(inner.anchor_ax, 0.5)
    var outer = stage.world.get[Joint](made).value()
    assert_equal(outer.target_entity, 0)
    var expected: List[Float32] = [5.0, 1.0, -1.0, 0.0, 0.0, -1.0]
    var got: List[Float32] = [
        outer.anchor_ax, outer.anchor_ay, outer.anchor_az, outer.axis_x, outer.axis_y, outer.axis_z,
    ]
    for i in range(6): assert_almost_equal(got[i], expected[i], atol=1e-5)
    sim_world_destroy(stage.world, _free)


def test_joint_to_a_hidden_parent_keeps_its_anchor() raises:
    var stage = Stage()
    var origin = Vec3f(0.0, 0.0, 0.0)
    assert_true(stage.world.insert(stage.child, Joint.fixed(0, Vec3f(0.5, 0.0, 0.0), origin)))
    var made = spawn_copy(stage.world, stage.template, Vec3f(5.0, 1.0, 0.0)).value()
    assert_true(stage.world.has[CoreDisabled](made))
    var joint = stage.world.get[Joint](_only_child(stage.world, made)).value()
    assert_equal(joint.anchor_ax, 0.5)
    assert_equal(joint.anchor_ay, 0.0)
    sim_world_destroy(stage.world, _free)


def test_visible_child_of_a_hidden_parent_holds_on_to_the_ground() raises:
    """The parent has no body while it is hidden, so the anchor is in the world and moves with the copy."""
    var stage = Stage()
    var origin = Vec3f(0.0, 0.0, 0.0)
    var visible = _object(stage.world, stage.template.raw(), Vec3f(2.0, 0.0, 0.0))
    assert_true(stage.world.despawn(stage.child))
    assert_true(stage.world.insert(visible, Joint.fixed(0, Vec3f(2.0, 2.0, 0.0), origin)))
    var made = spawn_copy(stage.world, stage.template, Vec3f(5.0, 1.0, 0.0)).value()
    assert_true(stage.world.has[CoreDisabled](made))
    var joint = stage.world.get[Joint](_only_child(stage.world, made)).value()
    assert_almost_equal(joint.anchor_ax, 7.0, atol=1e-5)
    assert_almost_equal(joint.anchor_ay, 1.0, atol=1e-5)
    sim_world_destroy(stage.world, _free)


def test_copied_parent_counts_as_a_body_where_it_stands() raises:
    """An object without mesh or collider has a body only above y = -0.2. Here the template is below and its copy above."""
    var stage = Stage()
    var origin = Vec3f(0.0, 0.0, 0.0)
    var bare = Entity.from_raw(ecs_spawn_archetype(
        stage.world.raw_mut(), _alloc, _free, SOLID, 0, stage.root, 0.0, -5.0, 0.0,
    ))
    var child = _object(stage.world, bare.raw(), Vec3f(1.0, 0.0, 0.0))
    assert_true(stage.world.insert(child, Joint.fixed(0, Vec3f(0.5, 0.0, 0.0), origin)))
    stage.settle()
    var made = spawn_copy(stage.world, bare, Vec3f(5.0, 1.0, 0.0)).value()
    var joint = stage.world.get[Joint](_only_child(stage.world, made)).value()
    assert_equal((joint.anchor_ax, joint.anchor_ay), (Float32(0.5), Float32(0.0)))
    sim_world_destroy(stage.world, _free)


def test_group_turns_with_its_children() raises:
    """A group is not drawn, so it has no yaw column."""
    var stage = Stage()
    var group = ecs_spawn_archetype(
        stage.world.raw_mut(), _alloc, _free, SOLID & ~COMP_RENDER, 0, stage.root, 0.0, 0.0, 0.0
    )
    _ = _object(stage.world, group, Vec3f(1.0, 0.0, 0.0))
    var role = StaticString("group")
    assert_true(ecs_bind_role(
        stage.world, _alloc, _free, ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length()), group
    ))
    var made = sim_spawn(stage.world, "group", Vec3f(5.0, 1.0, 0.0), Float32(pi / 2)).value()
    var at = ecs_frame(stage.world.raw(), _only_child(stage.world, made).raw()).at
    assert_almost_equal(at.x, 5.0, atol=1e-5)
    assert_almost_equal(at.y, 1.0, atol=1e-5)
    assert_almost_equal(at.z, -1.0, atol=1e-5)
    sim_world_destroy(stage.world, _free)


def test_saved_game_with_copies() raises:
    var folder = Array[UInt8, 32](fill=0)  # mkdtemp rewrites the template in place.
    var template = StaticString("/tmp/malphas-spawn-XXXXXX").as_bytes()
    for i in range(len(template)): folder[i] = template[i]
    assert_true(external_call["mkdtemp", Int](folder.unsafe_ptr()) != 0)
    var files = FileTable(_remove, _rename, _list, UInt64(Int(folder.unsafe_ptr())))
    var io = HostIoTable(_read, _write, 0, 0, 0, UInt64(Int(Pointer(to=files))))
    var frame = FrameState(
        0, 0.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var root = StaticString("examples/project\0").unsafe_ptr()
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 256, _free), Int32(0))
    var physics = PhysicsWorld.empty(); var audio = MalphasAudioWorld.empty(); var skin = SkinRuntime.empty()
    var keys = InputActionMap.empty(); var clock = SimClock(); var note = LogText(); var save_note = LogText()
    assert_true(clock.blend.reserve(_alloc))
    assert_true(sim_change_scene(world, "main"))
    var scene = sim_enter_scene(world, physics, audio, skin, keys, clock, frame, root, _alloc, _free, note, save_note)
    assert_true(Bool(scene), String(note.view()))

    var cube = find_role(world, "spin", starter=2, mesh=PRIM_CUBE).value()
    var role = StaticString("spin")
    assert_true(ecs_bind_role(
        world, _alloc, _free, ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length()), cube.raw()
    ))
    _ = _object(world, cube.raw(), Vec3f(1.0, 0.0, 0.0))
    var made = sim_spawn(world, "spin", Vec3f(4.0, 1.0, 0.0), 0.5).value()
    var part = _only_child(world, made)
    assert_true(world.insert(made, Armor(3)))
    _ = scene_step_simulation(world, 0.0, 1, None, False)
    assert_true(sim_save_game(world, "slot1"))
    note = LogText()
    assert_true(sim_write_save(world, physics, skin, clock, frame, root, _alloc, _free, note), String(note.view()))
    var saved = ecs_world_state_hash_fnv64(world)
    var count = world.entity_count()

    assert_equal(world.despawn_recursive(made), 2)
    assert_true(sim_load_game(world, "slot1"))
    note = LogText()
    var loaded = sim_enter_scene(world, physics, audio, skin, keys, clock, frame, root, _alloc, _free, note, save_note)
    assert_true(Bool(loaded), String(note.view()))
    assert_equal(world.entity_count(), count)
    assert_equal(ecs_world_state_hash_fnv64(world), saved)
    assert_true(_only_child(world, made) == part)
    assert_equal(world.get[Armor](made).value().plates, 3)

    for authored in [scene.value(), loaded.value()]:
        _free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(authored.ptr)), authored.cap)
    physics_world_destroy(physics, _free)
    clock.blend.release(_free)
    sim_world_destroy(world, _free)
    var handle = external_call["openat", Int32](AT_FDCWD, folder.unsafe_ptr(), Int32(0))
    assert_equal(external_call["unlinkat", Int32](handle, StaticString("slot1.msave\0").unsafe_ptr(), Int32(0)), 0)
    _ = external_call["close", Int32](handle)
    assert_equal(external_call["rmdir", Int32](folder.unsafe_ptr()), 0)
    keep(io); keep(files); keep(folder)


def _mark(world: World, point: Vec3f) -> HudMarker:
    return project_world_marker(sim_view_projection(world, 1600.0, 900.0), point, HudRect(0.0, 0.0, 1600.0, 900.0))


def test_view_projection_in_both_camera_modes() raises:
    """What the camera looks at is in the middle, with the camera of the scene and with the orbit of the project."""
    var stage = Stage()
    var camera = _object(stage.world, stage.root, Vec3f(1.0, 2.0, 5.0))
    for lens in [SceneCamera.perspective(), SceneCamera.orthographic()]:
        assert_true(stage.world.insert(camera, lens))
        for orbit in [False, True]:
            var target = Vec3f(1.0, 2.0, 0.0)  # A camera without rotation looks along -Z.
            if orbit:
                target = Vec3f(-3.0, 1.0, 4.0)
                scene_set_camera(stage.world, 0.7, 0.3, 5.0, target.x, target.y, target.z)
            var seen = _mark(stage.world, target)
            assert_true(seen.on_screen)
            assert_almost_equal(seen.position.x, 800.0, atol=0.05)
            assert_almost_equal(seen.position.y, 450.0, atol=0.05)
            assert_almost_equal(seen.depth, Float32(5.0) if lens.proj_kind == SceneCamera.perspective().proj_kind else Float32(1.0), atol=1e-4)
            assert_true(_mark(stage.world, target + Vec3f(0.0, 0.5, 0.0)).position.y < 440.0)
        var state = scene_state_get(stage.world)
        state.orbit_leads = 0  # As after a restart
        scene_state_set(stage.world, state)
    sim_world_destroy(stage.world, _free)


def test_anchored_quads_follow_the_camera_between_ticks() raises:
    var stage = Stage()
    var camera = _object(stage.world, stage.root, Vec3f(0.0, 2.0, 5.0))
    assert_true(stage.world.insert(camera, SceneCamera.perspective()))
    var blend = PoseBlend()
    assert_true(blend.reserve(_alloc))
    stage.settle()
    rhi_keep_poses(stage.world, blend)
    set_position(stage.world, camera, Vec3f(1.0, 2.0, 5.0))
    stage.settle()
    rhi_keep_poses(stage.world, blend)

    var buffer = HudBuffer()
    buffer.reserve(_alloc)
    sim_bind_hud_resource(stage.world, buffer, 1600, 900, 0, 0, False, InputActionMap.empty())
    var point = Vec3f(0.5, 2.5, 0.0)
    var drawn = _mark(stage.world, point).position
    ref overlay = sim_hud(stage.world).value()[]
    var list = HudDrawList(overlay.storage(), HudRect(0.0, 0.0, 1600.0, 900.0))
    for _ in range(3): list.push(HudRect(drawn.x, drawn.y, 10.0, 10.0), 0xFFFFFFFF)
    overlay.count = list.count
    overlay.anchor(point, 1, 1)
    for _ in range(HUD_OVERLAY_ANCHORS): overlay.anchor(Vec3f(0.0, 2.0, 9.0), 0, 3)  # Behind the camera. The last has no room
    assert_equal(overlay.anchor_count, HUD_OVERLAY_ANCHORS)

    for view in [SceneView.game, SceneView.paused]:
        for alpha in [Float32(0.5), Float32(1.0)]:
            var halfway = view == SceneView.game and alpha < 1.0
            set_position(stage.world, camera, Vec3f(Float32(0.5 if halfway else 1.0), 2.0, 5.0))
            var expected = _mark(stage.world, point).position
            set_position(stage.world, camera, Vec3f(1.0, 2.0, 5.0))
            for _ in range(2):  # Drawing a frame leaves the quads of the tick as they are.
                var frame = HudFrame(stage.world, sim_hud(stage.world).value()[], view, blend, alpha)
                assert_equal(len(frame.view()), 3)
                assert_almost_equal(frame.view()[1].x, expected.x, atol=0.01)
                assert_almost_equal(frame.view()[1].y, expected.y, atol=0.01)
                for i in [0, 2]: assert_equal((frame.view()[i].x, frame.view()[i].y), (drawn.x, drawn.y))
                if not halfway: assert_equal(frame.view()[1].x, drawn.x)
                else: assert_true(frame.view()[1].x > drawn.x + 10.0)
    buffer.release(_free)
    blend.release(_free)
    sim_world_destroy(stage.world, _free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
