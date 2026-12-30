"""A project with its own scene pack: Workbench opens it, edits each of two objects that share a skin, and shows the pose
of each in the first frame of Play and of another scene."""

from std.benchmark import keep
from std.memory import OpaquePointer
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import EVENT_POINTER_MOV, FRAME_FLAG_PROJECT, FrameState, GpuTelemetry, MESH_POOL_BUILTIN
from anim_runtime.skin_instances import skin_runtime_owner, skin_runtime_posed
from anim_runtime.skin_runtime import skin_runtime_get_slot, skin_runtime_release, skin_runtime_state
from ecs.archetype import entity_index
from ecs.planar_typed import ecs_get_typed, ecs_set_typed
from renderer.planner import DirtyXformPacket
from scene.scene_components import SceneAnimator, rhi_lookup_scene_comp_ids
from scene_fixtures import disk_io, disk_remove_dir, disk_temp_dir, disk_write, run
from sim_runtime import ProjectIo, sim_change_scene
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_skin_runtime import OFF_TAKES, STATE_BYTES, _make_frame, _make_mock_state, _test_free, _u32p
from test_workbench_inspector import _click, _label_at, _send, _tool
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import CMD_PLAY_STOP, CMD_PLAY_TOGGLE, CMD_SAVE_SCENE, CMD_UNDO
from workbench.state import EditorWorldState

comptime RING_PACKETS = 256
comptime FIRST_INSTANCE = 16


def draw(mut s: EditorWorldState, mut f: FrameState):
    f.frame_index += 1
    _send(s, f, EVENT_POINTER_MOV, 0)


def animator(s: EditorWorldState, eid: UInt64) raises -> SceneAnimator:
    var a = SceneAnimator.default(0)
    assert_true(ecs_get_typed[SceneAnimator](s.ecs.raw(), eid, rhi_lookup_scene_comp_ids(s.ecs).animator_cid, a))
    return a


def clips(s: EditorWorldState) -> Tuple[UInt32, UInt32]:
    """The clip of the driver of the slot, and that of the instance."""
    return (skin_runtime_get_slot(s.skin, 0).active_clip, skin_runtime_get_slot(s.skin, FIRST_INSTANCE).active_clip)


def mesh_of(f: FrameState, eid: UInt64) -> UInt32:
    """The mesh in the last packet of an entity in this frame, or 0."""
    var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(f.upload_ring_ptr))
    var mesh = UInt32(0)
    for i in range(Int(f.dirty_packet_count)):
        if ring[unsafe_offset=i].entity_id == entity_index(eid): mesh = ring[unsafe_offset=i].mesh_asset_id
    return mesh


def check_open(mut s: EditorWorldState, mut f: FrameState, dir: String, other: String) raises:
    """Only the project that started the host has its pack in the renderer."""
    assert_equal(s.document.project.length, Int32(len(dir.as_bytes())))
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + dir + '"}'))
    assert_true(not _tool(s, f, String('{"tool":"open_project","path":"') + other + '"}'))
    var gpu = Pointer[GpuTelemetry, MutUntrackedOrigin](unsafe_from_address=Int(f.gpu_telemetry_ptr))
    gpu[].reserved0 = MESH_POOL_BUILTIN
    draw(s, f)
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + other + '"}'))
    gpu[].reserved0 = 0
    draw(s, f)
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + dir + '"}'))


def check_edits(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    var id = String(entity_index(instance))
    assert_equal((skin_runtime_owner(s.ecs, s.skin, 0), skin_runtime_posed(s.skin)[0]), (driver, instance))
    assert_true(_tool(s, f, String('{"tool":"set_animation","entity_id":') + id + ',"slot":0,"action":1,"value":1}'))
    draw(s, f)
    assert_equal((animator(s, driver).clip_index, animator(s, instance).clip_index), (UInt32(0), UInt32(1)))
    assert_equal(clips(s), (UInt32(0), UInt32(1)))
    assert_true(run(s, f, CMD_UNDO))
    draw(s, f)
    assert_equal(clips(s), (UInt32(0), UInt32(0)))
    # The group of the scene has no pose, and a request without an object still edits the driver.
    assert_true(not _tool(s, f, '{"tool":"set_animation","entity_id":1,"slot":0,"action":1,"value":1}'))
    assert_true(_tool(s, f, '{"tool":"set_animation","slot":0,"action":1,"value":1}'))
    assert_equal(animator(s, driver).clip_index, UInt32(1))
    assert_true(run(s, f, CMD_UNDO))

    # The card of the Inspector edits the selected object.
    assert_true(_tool(s, f, String('{"tool":"set_selection","entity_id":') + id + "}"))
    draw(s, f)
    draw(s, f)
    var button = _label_at(s, f, "C1", Float32(f.fb_width) - s.right_w)
    assert_true(button)
    _click(s, f, button.value()[0], button.value()[1])
    assert_equal((animator(s, driver).clip_index, animator(s, instance).clip_index), (UInt32(0), UInt32(1)))


def check_first_frames(mut s: EditorWorldState, mut f: FrameState, instance: UInt64) raises:
    f.dt_seconds = 0.004  # Less than a tick
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    for scene in range(2):
        draw(s, f)
        assert_equal(s.clock.ticks, UInt64(1 - scene))
        assert_equal(clips(s), (UInt32(0), UInt32(1)))
        assert_equal((skin_runtime_posed(s.skin)[0], mesh_of(f, instance)), (instance, s.skin.first_mesh))
        if scene == 0:
            assert_true(sim_change_scene(s.ecs, "main"))
            f.dt_seconds = 1.0 / 60.0
    # A system that picks the clip in the first tick starts it at once, as in a scene that no frame has shown.
    var a = animator(s, instance)
    a.clip_index = 0
    var cid = rhi_lookup_scene_comp_ids(s.ecs).animator_cid
    assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, instance, cid, a))
    draw(s, f)
    assert_equal((s.clock.ticks, clips(s)[1]), (UInt64(1), UInt32(0)))
    assert_equal(skin_runtime_state(s.skin, FIRST_INSTANCE)[11], Float32(0.0))
    assert_true(run(s, f, CMD_PLAY_STOP))


def main() raises:
    var track = _trk_begin()
    var dir = disk_temp_dir(); var other = disk_temp_dir(); var root = dir + "\0"
    var manifest = List[UInt8]()
    manifest.extend(StaticString("schema=1\nscenes=main\nassets=a\nsystems=s\nwidth=1280\nheight=720\npak=bars\n").as_bytes())
    var mock = _make_mock_state(); var tbl = 0; var addr = 0
    _ = _make_frame(mock, tbl, addr)
    _u32p(mock, OFF_TAKES)[] = 1
    var io = ProjectIo(disk_io(), UInt64(Int(root.as_bytes().unsafe_ptr())), 0, 0, 0, StaticTuple[UInt8, 80](fill=0))
    io.base.render_table_ptr = UInt64(tbl)
    var gpu = GpuTelemetry.empty()
    gpu.mesh_count = 3
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    f.gpu_telemetry_ptr = UInt64(Int(Pointer(to=gpu)))
    f.fb_width = 1440; f.fb_height = 1600
    f.dt_seconds = 1.0 / 60.0
    var cells = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(cells))
    var ring = _test_alloc_pages(RING_PACKETS * 80, 64).value()
    f.upload_ring_ptr = UInt64(Int(ring))
    f.upload_ring_capacity = RING_PACKETS

    # Two objects with the skin of the slot. The last one drives it.
    var ids = List[UInt64]()
    for folder in [other, dir]:
        disk_write(folder + "/malphas.project", manifest)
        var author = EditorWorldState()
        assert_equal(editor_world_init(author, _test_alloc_pages, _test_free_pages), Int32(0))
        assert_true(_tool(author, f, '{"tool":"new_scene"}'))
        ids.clear()
        for _ in range(2):
            assert_true(_tool(author, f, '{"tool":"spawn_primitive","kind":"first"}'))
            assert_true(_tool(author, f, '{"tool":"add_animation"}'))
            ids.append(author.selected_entity_id)
        var bytes = folder.as_bytes()
        for i in range(len(bytes)): author.document.project.root[i] = bytes[i]
        author.document.project.length = Int32(len(bytes))
        assert_true(_tool(author, f, '{"tool":"save_scene","name":"main"}'))
        editor_world_destroy(author, _test_free_pages)

    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    f.frame_flags = FRAME_FLAG_PROJECT
    f.frame_index = 0
    _send(s, f, EVENT_POINTER_MOV, 0)
    check_open(s, f, dir, other)
    draw(s, f)
    check_edits(s, f, ids[0], ids[1])
    assert_true(run(s, f, CMD_SAVE_SCENE))
    check_first_frames(s, f, ids[0])

    skin_runtime_release(s.skin, f, _test_free_pages)
    editor_world_destroy(s, _test_free_pages)
    for folder in [dir, other]: disk_remove_dir(folder, ["main.mscene", "malphas.project"])
    _test_free_pages(cells, 16384 * 64)
    _test_free_pages(ring, RING_PACKETS * 80)
    keep(root); keep(io); keep(gpu)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 48)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
    print("PASS WORKBENCH SKIN INSTANCES")
