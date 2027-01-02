"""Joints, acoustic materials, roles and project components, set from the Inspector and by an agent."""

from std.benchmark import keep
from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_KEY, EVENT_POINTER_MOV, EVENT_POINTER_SCROLL, EVENT_TEXT_CHAR, FRAME_FLAG_PROJECT, KEY_BACKSPACE, KEY_ENTER,
    FrameState,
)
from ecs import Entity
from ecs.archetype import make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.planar_typed import ecs_register_typed, ecs_set_typed
from ecs.registry import COMP_FLAG_FOREIGN, COMP_FLAG_UNBOUND, STORAGE_SPARSE_SET, CompNameEntry
from ecs.world import ecs_get_telemetry, ecs_has_component, ecs_set_local_pos
from ecs.world_storage import ecs_find_component_by_hash, ecs_register_component
from scene.acoustic_material import ACOUSTIC_MAT_WOOD, AcousticMaterial
from scene.gpu_slots import world_from_hook
from scene.scene_components import JOINT_COMP_HINGE, JOINT_COMP_SLIDER, rhi_lookup_scene_comp_ids
from scene.scene_refs import ecs_role_bindings, ecs_role_hash_bytes
from scene_fixtures import disk_io, disk_read, disk_remove_dir, disk_temp_dir, name_scene, run, use_project
from sim_runtime import ProjectIo, SystemsTick, sim_joint_travel
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_workbench_inspect import _check
from test_workbench_inspector import _click, _label_at, _label_y, _send, _tool
from ui.ui import ICON_TRASH, UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_DUPLICATE, CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_PLAY_STOP, CMD_PLAY_TOGGLE, CMD_REDO, CMD_SAVE_SCENE, CMD_UNDO,
)
from workbench.joints import joint_of
from workbench.state import EditorWorldState

comptime POST: Int = 2  # Index of the cube that holds the door, and of the door
comptime DOOR: Int = 3


@fieldwise_init
struct Health(Copyable, Movable):
    """A component of the project."""

    var points: Float32
    var lives: Int
    var team: Int32
    var immortal: Bool


@fieldwise_init
struct Marker(Copyable, Movable):
    """Another one, which the project keeps in a sparse pool."""

    var seen: Bool


def _systems(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Registers `Health` and shows the points of the door as the X of the post."""
    ref w = world_from_hook(world)
    _ = w.register[Health]()
    var health = w.get[Health](Entity.from_raw(make_entity_id(UInt32(DOOR), w.raw().generation_of(DOOR))))
    if health:
        ecs_set_local_pos(w.raw_mut(), make_entity_id(UInt32(POST), w.raw().generation_of(POST)), health.value().points, 0, 0)
    return 0


def _door(s: EditorWorldState) -> UInt64:
    return make_entity_id(UInt32(DOOR), s.ecs.raw().generation_of(DOOR))


def _post(s: EditorWorldState) -> UInt64:
    return make_entity_id(UInt32(POST), s.ecs.raw().generation_of(POST))


def _open(mut s: EditorWorldState, mut f: FrameState, dir: String, scene: String) raises:
    """A post at (0, 3, 0) and a selected door with Velocity beside it, in a window that shows the whole Inspector."""
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_true(run(s, f, CMD_NEW_SCENE))
    use_project(s, dir)
    name_scene(s, scene)
    assert_true(_tool(s, f, '{"tool":"spawn_primitive","kind":"first","x":0,"y":3,"z":0}'))
    assert_true(_tool(s, f, '{"tool":"spawn_primitive","kind":"first","x":1.5,"y":3,"z":0}'))
    assert_true(_tool(s, f, '{"tool":"toggle_velocity"}'))
    _send(s, f, EVENT_POINTER_MOV, 0)


def _press(mut s: EditorWorldState, mut f: FrameState, label: StringSpan, below: Float32 = 0) raises:
    var at = _label_at(s, f, label, Float32(f.fb_width) - s.right_w, below)
    assert_true(Bool(at), String("Missing ") + String(label))
    _click(s, f, at.value()[0], at.value()[1])
    _send(s, f, EVENT_POINTER_MOV, 0)


def _add(mut s: EditorWorldState, mut f: FrameState, label: StringSpan) raises:
    _press(s, f, "+ Components")
    _press(s, f, label)


def _type(mut s: EditorWorldState, mut f: FrameState, y: Float32, text: StringSpan):
    """Replaces the contents of the field at the right end of a row."""
    _click(s, f, 1200, y)
    for _ in range(12):
        _send(s, f, EVENT_KEY, KEY_BACKSPACE)
    for ch in text.as_bytes():
        _send(s, f, EVENT_TEXT_CHAR, UInt32(ch))
    _send(s, f, EVENT_KEY, KEY_ENTER)
    _send(s, f, EVENT_POINTER_MOV, 0)


def _set(mut s: EditorWorldState, mut f: FrameState, component: String, field: String, value: String) -> Bool:
    var names = String('{"tool":"set_field","component":"') + component + '","field":"' + field
    return _tool(s, f, names + '","value":' + value + "}")


def _expect_same_file(
    mut ui: EditorWorldState, mut f1: FrameState, mut agent: EditorWorldState, mut f2: FrameState, dir: String,
) raises:
    """A scene also stores the clock of its world, so the session with fewer frames catches up first."""
    while agent.ecs.epoch() < ui.ecs.epoch():
        _send(agent, f2, EVENT_POINTER_MOV, 0)
    while ui.ecs.epoch() < agent.ecs.epoch():
        _send(ui, f1, EVENT_POINTER_MOV, 0)
    assert_true(run(ui, f1, CMD_SAVE_SCENE) and run(agent, f2, CMD_SAVE_SCENE))
    var by_hand = disk_read(dir + "/ui.mscene")
    assert_true(len(by_hand) > 0 and by_hand == disk_read(dir + "/agent.mscene"))


def check_joint(
    mut ui: EditorWorldState, mut f1: FrameState, mut agent: EditorWorldState, mut f2: FrameState, dir: String,
) raises:
    _add(ui, f1, "Joint")
    var start = ui.undo.cursor
    # The new joint holds the door where it stands, tied to the ground.
    var held = joint_of(ui.ecs, _door(ui)).value()
    assert_equal(held.kind, JOINT_COMP_HINGE)
    assert_equal(held.anchor_ax, Float32(1.5))
    assert_equal(held.anchor_ay, Float32(3))
    _ = _label_y(ui, f1, "Holds on to the ground")

    _press(ui, f1, "Hinge")
    _press(ui, f1, "Slider")
    assert_equal(joint_of(ui.ecs, _door(ui)).value().kind, JOINT_COMP_SLIDER)
    assert_true(run(ui, f1, CMD_UNDO))
    assert_equal(joint_of(ui.ecs, _door(ui)).value().kind, JOINT_COMP_HINGE)

    assert_true(_tool(agent, f2, '{"tool":"add_component","component":"Joint"}'))
    var rows: List[Tuple[String, String, String]] = [
        ("Other object (ID)", "target_entity", "2"), ("Stiffness", "stiffness", "0.5"), ("Low limit", "low_limit", "-0.5"),
        ("High limit", "high_limit", "0.5"), ("Motor speed", "motor_speed", "2"), ("Motor force", "motor_force", "50"),
    ]
    for row in rows:
        _type(ui, f1, _label_y(ui, f1, row[0]), row[2])
        assert_true(_set(agent, f2, "Joint", row[1], row[2]), row[1])
    assert_equal(ui.undo.cursor, start + 6)
    # Tied to the post, 1.5 to its left, the anchor is in the frame of the post.
    held = joint_of(ui.ecs, _door(ui)).value()
    assert_equal(held.target_entity, _post(ui))
    assert_equal(held.anchor_ax, Float32(1.5))
    assert_equal(held.anchor_ay, Float32(0))
    _ = _label_y(ui, f1, "Holds on to Cube #2") if ui.meshes.published else _label_y(ui, f1, "Holds on to Mesh #2")
    _expect_same_file(ui, f1, agent, f2, dir)

    # A move leaves the anchor behind until it is set again.
    assert_true(_tool(ui, f1, '{"tool":"set_transform","x":2.5}'))
    _send(ui, f1, EVENT_POINTER_MOV, 0)
    _press(ui, f1, "Anchor here")
    assert_equal(joint_of(ui.ecs, _door(ui)).value().anchor_ax, Float32(2.5))
    # Without a length a distance joint is a ball joint, whose cone has an axis and an angle.
    for field, value in [("kind", "1"), ("rest_length", "2")]:
        assert_true(_set(ui, f1, "Joint", String(field), String(value)))
        _send(ui, f1, EVENT_POINTER_MOV, 0)
        for label in ["Axis", "Cone", "High limit"]:
            var shown = _label_at(ui, f1, label, Float32(f1.fb_width) - ui.right_w)
            assert_equal(Bool(shown), field == "kind", String(label))
        for label in ["Limits", "Low limit", "Motor speed"]:
            assert_true(not _label_at(ui, f1, label, Float32(f1.fb_width) - ui.right_w), String(label))
    # It keeps its length, up from the door and then on the side where the other anchor was.
    for y in [Float32(2), Float32(0)]:
        _send(ui, f1, EVENT_POINTER_MOV, 0)
        _press(ui, f1, "Anchor here")
        held = joint_of(ui.ecs, _door(ui)).value()
        assert_equal(held.anchor_ay, y)
        assert_equal(held.anchor_ax, Float32(2.5 if y == 2 else 0.5))
        assert_true(_set(ui, f1, "Joint", "anchor_ax", "0") and _set(ui, f1, "Joint", "anchor_ay", "0"))
    # A copy takes both anchors along.
    assert_true(run(ui, f1, CMD_DUPLICATE))
    assert_almost_equal(joint_of(ui.ecs, ui.selected_entity_id).value().anchor_ax, Float32(0.65), atol=1e-5)
    assert_true(run(ui, f1, CMD_UNDO))
    # Without Velocity on either side it holds nothing, and the section says so.
    ui.selected_entity_id = _door(ui)
    assert_true(_tool(ui, f1, '{"tool":"toggle_velocity"}'))
    _send(ui, f1, EVENT_POINTER_MOV, 0)
    _ = _label_y(ui, f1, "Neither object has Velocity")
    while ui.undo.cursor > start + 6:
        assert_true(run(ui, f1, CMD_UNDO))

    var serial = agent.undo.serial
    var refused: List[Tuple[String, String]] = [
        ("kind", "4"), ("kind", "1.5"), ("target_entity", "3"), ("target_entity", "99"), ("stiffness", "2"), ("mass", "1"),
    ]
    for bad in refused:
        assert_true(not _set(agent, f2, "Joint", bad[0], bad[1]), bad[0])
    for name in ["Joint", "Wheel", "SceneRoleBindings", "Velocity", ""]:
        assert_true(not _tool(agent, f2, String('{"tool":"add_component","component":"') + String(name) + '"}'), String(name))
    agent.ai.writes_locked = 1
    for tool in ['add_component","component":"AcousticMaterial', 'remove_component","component":"Joint', 'unbind_role","role":"move']:
        _check(agent, f2, String('{"tool":"') + String(tool) + '"}', '"error":"writes_locked"', 0)
    _check(agent, f2, '{"tool":"inspect_entity"}', '"component":"Joint","comp_id":')
    for name in ['""', '5', '"Wheel"', '"JointWithANameOfThirtyTwoLetters"']:
        _check(agent, f2, String('{"tool":"inspect_entity","component":') + String(name) + "}", '"ok":false', 0)
    agent.ai.writes_locked = 0
    assert_equal(agent.undo.serial, serial)


def check_travel(mut s: EditorWorldState, mut f: FrameState) raises:
    """The motor turns the door to its upper limit, and both the Inspector and the agent read the angle."""
    _check(s, f, '{"tool":"inspect_entity","component":"Joint"}', '"target_entity":2,', absent="travel")
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    for _ in range(60):
        _send(s, f, EVENT_POINTER_MOV, 0)
    assert_almost_equal(sim_joint_travel(s.ecs, _door(s)), Float32(0.5), atol=0.02)
    _ = _label_y(s, f, "Angle 0.5")
    _check(s, f, '{"tool":"inspect_entity","component":"Joint"}', '"travel":0.5')

    # The profiler shows the counts of the last step and no schedule of its own.
    s.profiler_open = 1
    s.profiler_history.tab = 2
    for _ in range(2):
        _send(s, f, EVENT_POINTER_MOV, 0)
    var bodies = s.physics.stats
    assert_equal(bodies.active_dynamic + bodies.sleeping_count, UInt32(1))
    var counts = String("Physics ") + String(bodies.active_dynamic) + " awake | " + String(bodies.sleeping_count) + " asleep | "
    assert_true(Bool(_label_at(s, f, counts + String(bodies.contact_count) + " contacts", 0)))
    for invented in ["Schedule", "parallel waves", "W0 x"]:
        assert_true(not _label_at(s, f, invented, 0), String(invented))
    s.profiler_open = 0
    assert_true(run(s, f, CMD_PLAY_STOP))
    _send(s, f, EVENT_POINTER_MOV, 0)


def check_material_and_role(
    mut ui: EditorWorldState, mut f1: FrameState, mut agent: EditorWorldState, mut f2: FrameState, dir: String,
) raises:
    _add(ui, f1, "Acoustic material")
    _press(ui, f1, "Metal", _label_y(ui, f1, "Acoustic material"))
    _press(ui, f1, "Wood")
    _type(ui, f1, _label_y(ui, f1, "Gain"), "1.5")
    assert_true(_tool(agent, f2, '{"tool":"add_component","component":"AcousticMaterial"}'))
    assert_true(_set(agent, f2, "AcousticMaterial", "material", "2") and _set(agent, f2, "AcousticMaterial", "gain", "1.5"))
    assert_true(not _set(agent, f2, "AcousticMaterial", "gain", "2.5"))
    var sound = ui.ecs.get[AcousticMaterial](Entity.from_raw(_door(ui))).value()
    assert_equal(sound.material, ACOUSTIC_MAT_WOOD)
    assert_equal(sound.gain, Float32(1.5))

    _add(ui, f1, "Role")
    _type(ui, f1, _label_y(ui, f1, "New role, then Enter"), "gate")
    assert_true(_tool(agent, f2, '{"tool":"bind_role","role":"gate"}'))
    _check(ui, f1, '{"tool":"inspect_entity"}', '"roles":["gate"]')
    _check(agent, f2, '{"tool":"inspect_entity"}', '"roles":["gate"]')
    _expect_same_file(ui, f1, agent, f2, dir)

    # A click on a role that the object has takes it away.
    var gate = ecs_role_hash_bytes(StaticString("gate").unsafe_ptr(), 4)
    _press(ui, f1, "gate")
    assert_equal(ecs_role_bindings(ui.ecs).find_slot(gate), -1)
    assert_true(run(ui, f1, CMD_UNDO))
    assert_equal(ecs_role_bindings(ui.ecs).get_target(0), _door(ui))
    assert_true(_tool(agent, f2, '{"tool":"unbind_role","role":"gate"}'))
    assert_true(not _tool(agent, f2, '{"tool":"unbind_role","role":"gate"}'))
    assert_true(run(agent, f2, CMD_UNDO))


def check_removal(
    mut ui: EditorWorldState, mut f1: FrameState, mut agent: EditorWorldState, mut f2: FrameState, dir: String,
) raises:
    """The bin in the header of a section removes its component, as `remove_component` does."""
    var cid = rhi_lookup_scene_comp_ids(ui.ecs).joint_cid
    var before = joint_of(ui.ecs, _door(ui)).value()
    _send(ui, f1, EVENT_POINTER_MOV, 0)
    var y = _label_y(ui, f1, "Joint")
    var cells = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f1.ui_primitives_ptr))
    var x: Float32 = 0
    for i in range(Int(ui.ui_ctx.prim_count)):
        var icon = cells[unsafe_offset=i]
        if icon.glyph_or_tex_id == ICON_TRASH and icon.y0 < y and icon.y1 > y:
            x = (icon.x0 + icon.x1) * 0.5
    _click(ui, f1, x, y)
    assert_true(not ecs_has_component(ui.ecs.raw(), _door(ui), cid))
    assert_true(_tool(agent, f2, '{"tool":"remove_component","component":"Joint"}'))
    assert_true(not _tool(agent, f2, '{"tool":"remove_component","component":"Joint"}'))
    _expect_same_file(ui, f1, agent, f2, dir)
    assert_true(run(ui, f1, CMD_UNDO))
    var back = joint_of(ui.ecs, _door(ui)).value()
    assert_equal(back.target_entity, before.target_entity)
    assert_equal(back.motor_force, before.motor_force)
    assert_true(run(ui, f1, CMD_REDO))
    assert_true(not joint_of(ui.ecs, _door(ui)))


def _play_once(mut s: EditorWorldState, mut f: FrameState) raises -> Float32:
    """Runs a few ticks of the project, and returns where its systems put the post."""
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    for _ in range(3):
        _send(s, f, EVENT_POINTER_MOV, 0)
    var x = ecs_get_telemetry(s.ecs.raw(), _post(s)).local_x
    assert_true(run(s, f, CMD_PLAY_STOP))
    _send(s, f, EVENT_POINTER_MOV, 0)
    return x


def check_project_component(
    mut ui: EditorWorldState, mut f1: FrameState, mut agent: EditorWorldState, mut f2: FrameState, dir: String,
) raises:
    """The first Play teaches the editor what the project registers. A scene keeps its values."""
    assert_true(not _tool(agent, f2, '{"tool":"add_component","component":"Health"}'))
    assert_equal(_play_once(ui, f1), Float32(0))
    assert_equal(_play_once(agent, f2), Float32(0))
    _add(ui, f1, "Health")
    _type(ui, f1, _label_y(ui, f1, "Points"), "80")
    _type(ui, f1, _label_y(ui, f1, "Lives"), "3")
    _type(ui, f1, _label_y(ui, f1, "Team"), "-2")
    _click(ui, f1, 985, _label_y(ui, f1, "Immortal"))
    assert_true(_tool(agent, f2, '{"tool":"add_component","component":"Health"}'))
    for value in [("points", "80"), ("lives", "3"), ("team", "-2"), ("immortal", "1")]:
        assert_true(_set(agent, f2, "Health", value[0], value[1]), value[0])
    for value in [("lives", "2.5"), ("immortal", "2"), ("team", "20000000")]:
        assert_true(not _set(agent, f2, "Health", value[0], value[1]), value[0])
    _expect_same_file(ui, f1, agent, f2, dir)
    assert_equal(_play_once(ui, f1), Float32(80))

    # A new session has the name and the fields from the file, before the project runs.
    var saved = disk_read(dir + "/ui.mscene")
    var fresh = EditorWorldState()
    assert_equal(editor_world_init(fresh, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(fresh, dir)
    name_scene(fresh, "ui")
    assert_true(run(fresh, f1, CMD_LOAD_SCENE))
    fresh.selected_entity_id = _door(fresh)
    var stored: StaticString = '"fields":{"points":80.0000,"lives":3,"team":-2,"immortal":true}'
    _check(fresh, f1, '{"tool":"inspect_entity","component":"Health"}', stored)
    _send(fresh, f1, EVENT_POINTER_MOV, 0)
    _ = _label_y(fresh, f1, "Points")
    assert_true(run(fresh, f1, CMD_SAVE_SCENE) and disk_read(dir + "/ui.mscene") == saved)
    assert_equal(_play_once(fresh, f1), Float32(80))
    _check(fresh, f1, '{"tool":"inspect_entity","component":"Health"}', stored)
    check_types(fresh, f1)
    editor_world_destroy(fresh, _test_free_pages)


def check_types(mut s: EditorWorldState, mut f: FrameState) raises:
    """What the project does to its types: a sparse one, one with new fields, and more than fit in the window."""
    ref raw = s.ecs.raw_mut()
    var marker = ecs_register_typed[Marker](raw, _test_alloc_pages, _test_free_pages, STORAGE_SPARSE_SET)
    assert_true(ecs_set_typed(raw, _test_alloc_pages, _test_free_pages, _door(s), marker, Marker(False)))
    _send(s, f, EVENT_POINTER_MOV, 0)
    _click(s, f, 985, _label_y(s, f, "Seen"))
    _check(s, f, '{"tool":"inspect_entity","component":"Marker"}', '"fields":{"seen":true}')

    var names: List[String] = ["Health", "Collider", "Velocity"]
    for i in range(3, 101):
        names.append(String("Part") + String(i))
    var newer = Int(raw.comp_count)
    for i in range(101):
        assert_equal(ecs_register_component(raw, _test_alloc_pages, 0x50415254 + UInt64(i), 4, 4), newer + i)
        raw.comp_names()[unsafe_offset=newer + i] = CompNameEntry.from_slice(names[i])
    # The door keeps the component of a project that closed. Another object gets the one of this project.
    var closed = ecs_find_component_by_hash(raw, schema_hash_of[Health]())
    raw.comp_descs()[unsafe_offset=closed].flags = COMP_FLAG_UNBOUND | COMP_FLAG_FOREIGN
    assert_true(_set(s, f, "Health", "points", "70"))
    s.selected_entity_id = _post(s)
    assert_true(_tool(s, f, '{"tool":"add_component","component":"Health"}'))
    assert_true(ecs_has_component(s.ecs.raw(), _post(s), newer))
    assert_true(_tool(s, f, '{"tool":"remove_component","component":"Health"}'))
    _send(s, f, EVENT_POINTER_MOV, 0)
    _press(s, f, "+ Components")
    var left = Float32(f.fb_width) - s.right_w
    assert_true(not _label_at(s, f, "Health", left, _label_y(s, f, "Health") + 8) and not _label_at(s, f, "Part100", left))
    assert_true(Bool(_label_at(s, f, "Collider", left, _label_y(s, f, "Collider") + 8)))
    _send(s, f, EVENT_POINTER_MOV, 0, 1100, 1200)
    for _ in range(30):
        _send(s, f, EVENT_POINTER_SCROLL, 0, 0, -1)
    _press(s, f, "Part100")
    assert_true(ecs_has_component(s.ecs.raw(), _post(s), newer + 100))
    # A name of the engine means its own component, unless + Components does not offer that one.
    for name in ["Collider", "Velocity"]:
        assert_true(_tool(s, f, String('{"tool":"add_component","component":"') + String(name) + '"}'), String(name))
    assert_true(ecs_has_component(s.ecs.raw(), _post(s), rhi_lookup_scene_comp_ids(s.ecs).collider_cid))
    assert_true(ecs_has_component(s.ecs.raw(), _post(s), newer + 2))


def main() raises:
    var track = _trk_begin()
    var dir = disk_temp_dir()
    var root = dir + "\0"
    var systems: SystemsTick = _systems
    var service = ProjectIo(
        disk_io(), UInt64(Int(root.as_bytes().unsafe_ptr())), Pointer(to=systems).unsafe_bitcast[UInt64]()[],
        1, 0, StaticTuple[UInt8, 80](fill=0),
    )
    var prims = _test_alloc_pages(2 * 16384 * 64, 64).value()
    var ui = EditorWorldState()
    var agent = EditorWorldState()
    var f1 = _make_empty_frame()
    f1.fb_height = 2400
    f1.frame_flags = FRAME_FLAG_PROJECT
    f1.io_table_ptr = UInt64(Int(Pointer(to=service)))
    var f2 = f1
    f1.ui_primitives_ptr = UInt64(Int(prims))
    f2.ui_primitives_ptr = UInt64(Int(prims)) + 16384 * 64
    _open(ui, f1, dir, "ui")
    _open(agent, f2, dir, "agent")
    check_joint(ui, f1, agent, f2, dir)
    check_travel(ui, f1)
    check_material_and_role(ui, f1, agent, f2, dir)
    check_removal(ui, f1, agent, f2, dir)
    check_project_component(ui, f1, agent, f2, dir)
    editor_world_destroy(ui, _test_free_pages)
    editor_world_destroy(agent, _test_free_pages)
    disk_remove_dir(dir, ["ui.mscene", "agent.mscene"])
    _test_free_pages(prims, 2 * 16384 * 64)
    keep(root); keep(service)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
