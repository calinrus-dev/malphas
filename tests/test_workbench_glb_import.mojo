"""Import a .glb through a stand-in host, keep it in the project, take it back, and leave the scene alone when it fails."""

from std.os import mkdir
from std.memory import OpaquePointer
from std.sys import size_of
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import AiBridgeTable, FrameState, GlbImport, GlbInstance, HostRenderTable, VkCaps, VK_CAP_REBAR
from audio import MalphasAudioWorld
from ecs import World
from ecs.archetype import entity_index, make_entity_id
from ecs.planar_typed import ecs_get_typed
from ecs.slab import COL_PACKED_META, slab_col_u32, unpack_material_id
from ecs.world import ecs_get_telemetry
from ecs.world_memory import free_pages
from physics import PhysicsWorld, physics_world_destroy
from scene.scene_components import PRIM_SPHERE, MaterialCoverage, PbrMaterial, rhi_lookup_scene_comp_ids
from scene.scene_refs import ecs_get_mesh_asset
from sim_runtime import LogText, sim_load_mscene, sim_restart_authored, sim_world_destroy
from vfs.vfs import MsceneCamera
from scene_fixtures import disk_io, disk_read, disk_remove_dir, disk_temp_dir, disk_write, use_project
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.asset_browser import asset_import_tick
from workbench.commands import CMD_IMPORT_GLB, CMD_REDO, CMD_REPLACE_MESH, CMD_UNDO, EditorCommand, editor_dispatch_command
from workbench.glb_import import _portable_stem
from workbench.mesh_sources import object_mesh
from workbench.play_session import scene_load_mscene_path, scene_save_mscene_path
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EditorWorldState
from workbench.state_fmt import text_span

comptime ITEMS_BYTES: UInt64 = UInt64(size_of[GlbInstance]() * 65536)


struct Host(Movable):
    """The file that every path leads to, and the one that waits on the window."""
    var file: GlbImport
    var drop: String

    def __init__(out self, file: GlbImport):
        self.file = file
        self.drop = String("")


def host_drop(ctx: OpaquePointer[MutUntrackedOrigin], path: Pointer[UInt8, MutUntrackedOrigin], cap: UInt32) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[Host]()[]
    var n = host.drop.byte_length()
    for i in range(n):
        path[unsafe_offset=i] = host.drop.as_bytes()[i]
    if n > 0:
        path[unsafe_offset=n] = 0
    host.drop = String("")
    return Int32(n)


def host_import(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    into: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    into.unsafe_bitcast[GlbImport]()[] = ctx.unsafe_bitcast[Host]()[].file
    return 0 if ctx.unsafe_bitcast[Host]()[].file.instance_count != 0 else -1


def run(mut s: EditorWorldState, mut f: FrameState, kind: UInt16, ok: Bool, alive: UInt32) raises:
    assert_equal(editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok, ok)
    assert_equal(UInt32(s.ecs.entity_count()), alive)


def object_of(s: EditorWorldState, place: Int) -> UInt64:
    """The group of an import is selected. Its objects come after it."""
    var idx = Int(entity_index(s.selected_entity_id)) + 1 + place
    return make_entity_id(UInt32(idx), s.ecs.raw().generation_of(idx))


def material_of(s: EditorWorldState, eid: UInt64) -> Int:
    var rec = s.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    return Int(unpack_material_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]))


def drop(mut s: EditorWorldState, mut f: FrameState, host: Pointer[Host, MutUntrackedOrigin], path: String) raises -> String:
    """Drops a file on the window and returns the path that its first object keeps."""
    host[].drop = path
    asset_import_tick(s, f, _test_alloc_pages, _test_free_pages)
    assert_equal(host[].drop, "")
    var asset = ecs_get_mesh_asset(s.ecs, object_of(s, 0)).value()
    return String(StringSpan(unsafe_from_utf8=asset.file()))


def check_project(mut f: FrameState, host: Pointer[Host, MutUntrackedOrigin]) raises:
    """The project gets a copy of each file once, and a scene finds the meshes again in another session."""
    var dir = disk_temp_dir()
    for folder in ["/game", "/game/assets", "/game/assets/props"]:
        mkdir(dir + folder)
    disk_write(dir + "/Old Chair.v2.glb", [1, 2, 3, 4])
    disk_write(dir + "/game/assets/props/chair 1.glb", [1, 2, 3, 4])
    var s = EditorWorldState()
    _ = editor_world_init(s, _test_alloc_pages, _test_free_pages)
    use_project(s, dir + "/game")
    for i in range(6):
        s.document.project.assets[i] = StaticString("assets").as_bytes()[i]

    assert_equal(drop(s, f, host, dir + "/Old Chair.v2.glb"), "assets/Old_Chair_v2.glb")
    assert_equal(len(disk_read(dir + "/game/assets/Old_Chair_v2.glb")), 4)
    assert_true(StringSpan(unsafe_from_utf8=text_span(s.status_buf, Int(s.status_len))).startswith("assets/Old_Chair_v2.glb"))
    assert_equal(drop(s, f, host, dir + "/Old Chair.v2.glb"), "assets/Old_Chair_v2.glb")
    assert_equal(drop(s, f, host, dir + "/game/assets/props/chair 1.glb"), "assets/props/chair 1.glb")
    disk_write(dir + "/Old Chair.v2.glb", [1, 2, 3, 5])
    assert_equal(drop(s, f, host, dir + "/Old Chair.v2.glb"), "assets/Old_Chair_v2-2.glb")
    assert_equal(disk_read(dir + "/game/assets/Old_Chair_v2.glb")[3], 4)
    assert_equal(ecs_get_mesh_asset(s.ecs, object_of(s, 0)).value().node, 0xF3397EFC951FB619)
    var before = UInt32(s.ecs.entity_count())
    host[].drop = dir + "/gone.glb"
    asset_import_tick(s, f, _test_alloc_pages, _test_free_pages)
    assert_equal(UInt32(s.ecs.entity_count()), before)

    # The user gives the second object another mesh, and saves. The next session has other slots, and the
    # nodes of the file have another order.
    s.meshes.begin_pack()
    assert_true(s.meshes.bind(PRIM_SPHERE, 1, 3, -0.5))
    var replace = EditorCommand.make(CMD_REPLACE_MESH)
    replace.entity_id = object_of(s, 1)
    replace.arg0 = PRIM_SPHERE
    assert_true(editor_dispatch_command(s, f, replace, _test_alloc_pages, _test_free_pages).ok)
    var kept = object_of(s, 0)
    var replaced = object_of(s, 1)
    var path = dir + "/game/level.mscene\0"
    assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, path.as_bytes().unsafe_ptr().as_imm()), 0)
    editor_world_destroy(s, _test_free_pages)
    host[].file.first_mesh_id = 40
    host[].file.first_material_id = 50
    var items = Pointer[GlbInstance, MutUntrackedOrigin](unsafe_from_address=Int(host[].file.instances_ptr))
    var ramp = items[]
    items[] = items[unsafe_offset=1]
    items[unsafe_offset=1] = ramp
    s = EditorWorldState()
    _ = editor_world_init(s, _test_alloc_pages, _test_free_pages)
    assert_equal(scene_load_mscene_path(s, f, _test_alloc_pages, _test_free_pages, path.as_bytes().unsafe_ptr().as_imm()), 0)
    assert_equal(object_mesh(s.ecs, kept), 41)
    assert_equal(material_of(s, kept), 53)
    assert_equal(object_mesh(s.ecs, replaced), 1)

    # The Player finds them as well, and a restart shows them without the file.
    var w = World.empty()
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var cam = MsceneCamera.default()
    var flags = UInt32(0)
    var snap = UInt64(0)
    var cap = UInt64(0)
    var size = UInt64(0)
    var note = LogText(); var cubes = False
    assert_equal(sim_load_mscene(
        w, f.io_table_ptr, path.as_bytes().unsafe_ptr().as_imm(), _test_alloc_pages, _test_free_pages, cam, flags, snap, cap, size, note, cubes,
    ), 0)
    host[].file.instance_count = 0  # As a file that is gone
    assert_true(sim_restart_authored(w, physics, audio, snap, size, cam, _test_alloc_pages, _test_free_pages))
    assert_equal(object_mesh(w, kept), 41)
    physics_world_destroy(physics, _test_free_pages)
    sim_world_destroy(w, _test_free_pages)
    free_pages(_test_free_pages, snap, cap)
    assert_equal(scene_load_mscene_path(s, f, _test_alloc_pages, _test_free_pages, path.as_bytes().unsafe_ptr().as_imm()), 0)
    assert_equal(object_mesh(s.ecs, kept), 0)
    assert_true(StringSpan(unsafe_from_utf8=text_span(s.status_buf, Int(s.status_len))).startswith("Objects missing from assets/"))
    host[].file.instance_count = 2
    editor_world_destroy(s, _test_free_pages)
    disk_remove_dir(dir + "/game/assets/props", ["chair 1.glb"])
    disk_remove_dir(dir + "/game/assets", ["Old_Chair_v2.glb", "Old_Chair_v2-2.glb"])
    disk_remove_dir(dir + "/game", ["level.mscene"])
    disk_remove_dir(dir, ["Old Chair.v2.glb"])


def check_idle_wait() raises:
    """An idle host stays awake only while a changed file waits for its second check."""
    var s = EditorWorldState()
    _ = editor_world_init(s, _test_alloc_pages, _test_free_pages)
    use_project(s, "/nowhere")
    var io = disk_io()
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var prims = _test_alloc_pages(16384 * 64, 64).value()
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    s.live_files.woken = False
    s.live_files.next_s = 1e9  # No check is due, so `settling` stays as it is set here.
    for tick in range(8):
        f.frame_index = UInt64(tick)
        s.live_files.settling = tick == 6
        f.ui_primitive_count = step_workbench_world(
            s, f, caps, prims.unsafe_bitcast[UIPrimitive](), 16384, _test_alloc_pages, _test_free_pages, None, False
        )
        if tick > 4:
            assert_equal(Int(f.request_idle_wait), Int(tick != 6))
    _ = io.audio_table_ptr
    editor_world_destroy(s, _test_free_pages)
    _test_free_pages(prims, 16384 * 64)


def main() raises:
    for sample in [
        ("/a b/ramp.glb", "ramp"), ("C:\\x\\Casa 1.GLB", "Casa_1"), ("\u00e1rbol.glb", "_rbol"), ("/a.b/.glb", "mesh"),
        ("con.glb", "mesh"), ("/a/the-name-of-a-very-long-file.glb", "the-name-of-a-very-long"),
    ]:
        var stem = _portable_stem(sample[0].as_bytes())
        assert_equal(String(StringSpan(unsafe_from_utf8=stem.span())), String(sample[1]))
    var track = _trk_begin()
    var s = EditorWorldState()
    var f = _make_empty_frame()
    _ = editor_world_init(s, _test_alloc_pages, _test_free_pages)
    var before = UInt32(s.ecs.entity_count())
    s.import_path[0] = 47
    run(s, f, CMD_IMPORT_GLB, False, before)  # No renderer
    var item = GlbInstance(StaticTuple[Float32, 3](1, 2, 3), 4, StaticTuple[Float32, 4](fill=0.5), StaticTuple[Float32, 3](fill=0.25), 6, 0.375, 0.75, 0.125, 2, 1, 3, 0, 0)
    var items = _test_alloc_pages(ITEMS_BYTES, 64).value().unsafe_bitcast[GlbInstance]()
    for i in range(65536):
        items[unsafe_offset=i] = item
    var host = _test_alloc_pages(UInt64(size_of[Host]()), 64).value().unsafe_bitcast[Host]()
    host.unsafe_write(Host(GlbImport(UInt64(Int(items)), 0, 0, 2, 0, 7, 11, StaticTuple[UInt8, 96](fill=0))))
    var words = StaticTuple[UInt64, 8](fill=UInt64(Int(host)))  # Only the context and one callback are used
    var bridge = Pointer(to=words).unsafe_bitcast[AiBridgeTable]()[]
    bridge.take_drop = host_drop
    var render = Pointer(to=words).unsafe_bitcast[HostRenderTable]()[]
    render.import_glb = host_import
    var io = disk_io()
    io.render_table_ptr = UInt64(Int(Pointer(to=render)))
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    f.ai_bridge_ptr = UInt64(Int(Pointer(to=bridge)))
    assert_equal(drop(s, f, host, "/nowhere/ramp.glb"), "")  # Without a project the file stays where it is
    var eid = object_of(s, 1)
    assert_equal(object_mesh(s.ecs, eid), 8)
    assert_equal(ecs_get_mesh_asset(s.ecs, eid).value().object, 1)
    assert_equal(ecs_get_telemetry(s.ecs.raw(), eid).local_z, Float32(3))
    assert_equal(material_of(s, eid), 14)
    var cids = rhi_lookup_scene_comp_ids(s.ecs)
    var surface = PbrMaterial.default_dielectric()
    var coverage = MaterialCoverage.opaque()
    assert_true(ecs_get_typed[PbrMaterial](s.ecs.raw(), eid, cids.material_cid, surface))
    assert_true(ecs_get_typed[MaterialCoverage](s.ecs.raw(), eid, cids.coverage_cid, coverage))
    assert_true(surface.albedo_g == 0.5 and surface.roughness == 0.375 and surface.metallic == 0.75)
    assert_true(surface.emissive_g == 0.25 and surface.emissive_strength == 6)
    assert_true(coverage.alpha_mode == 2 and coverage.opacity == 0.5 and coverage.cutoff == 0.125)
    run(s, f, CMD_UNDO, True, before)
    run(s, f, CMD_REDO, True, before + 3)
    s.mode = EDITOR_MODE_PLAY
    run(s, f, CMD_IMPORT_GLB, False, before + 3)
    s.mode = EDITOR_MODE_EDIT
    host[].file.instance_count = 0
    run(s, f, CMD_IMPORT_GLB, False, before + 3)
    host[].file.instance_count = 65536  # More than the world holds: what did spawn is taken back
    run(s, f, CMD_IMPORT_GLB, False, before + 3)
    host[].file.instance_count = 2
    editor_world_destroy(s, _test_free_pages)
    var names = StaticString("RampTrough")
    host[].file.names_ptr = UInt64(Int(names.unsafe_ptr()))
    items[].name_length = 4
    items[unsafe_offset=1].name_offset = 4
    items[unsafe_offset=1].name_length = 6
    items[unsafe_offset=1].mesh = 2
    check_project(f, host)
    _ = (words[0], bridge.ctx, render.ctx, io.audio_table_ptr)  # The core reads them by address
    host.unsafe_deinit_pointee()
    _test_free_pages(host.unsafe_bitcast[NoneType](), UInt64(size_of[Host]()))
    _test_free_pages(items.unsafe_bitcast[NoneType](), ITEMS_BYTES)
    check_idle_wait()
    assert_true(track[] > 0 and track[] == track[unsafe_offset=1] and track[unsafe_offset=7] == 0)
    _trk_end(track)
    print("PASS Workbench .glb import")
