"""Import a .glb through a stand-in host table, take it back, and leave the scene alone when it fails."""

from std.memory import OpaquePointer
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import FrameState, GlbImport, GlbInstance, ImportGlbFn
from ecs.archetype import entity_index, make_entity_id
from ecs.world import ecs_get_telemetry
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from workbench.asset_browser import asset_import_tick
from workbench.commands import CMD_IMPORT_GLB, CMD_REDO, CMD_UNDO, EditorCommand, editor_dispatch_command
from workbench.mesh_sources import object_mesh
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EditorWorldState


def host_import(ctx: OpaquePointer[MutUntrackedOrigin], op: UInt32, into: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    """The context is the result to hand out. Its reserved word counts the dropped files."""
    var res = Pointer[GlbImport, MutUntrackedOrigin](unsafe_from_address=Int(ctx))
    if op == 0:
        return Int32(res[].reserved0)
    res[].reserved0 = 0
    Pointer[GlbImport, MutUntrackedOrigin](unsafe_from_address=Int(into))[] = res[]
    return 0 if res[].instance_count != 0 else -1


def run(mut s: EditorWorldState, mut f: FrameState, kind: UInt16, ok: Bool, alive: UInt32) raises:
    assert_equal(editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok, ok)
    assert_equal(UInt32(s.ecs.entity_count()), alive)


def main() raises:
    var track = _trk_begin()
    var s = EditorWorldState()
    var f = _make_empty_frame()
    _ = editor_world_init(s, _test_alloc_pages, _test_free_pages)
    var before = UInt32(s.ecs.entity_count())
    run(s, f, CMD_IMPORT_GLB, False, before)  # No host table
    var item = GlbInstance(StaticTuple[Float32, 3](1, 2, 3), 4, StaticTuple[Float32, 4](fill=0.5), StaticTuple[Float32, 3](fill=0), 1, 0.5, 0, 0.5, 2, 1)
    var items = Pointer[GlbInstance, MutUntrackedOrigin](unsafe_from_address=Int(_test_alloc_pages(68 * 5000, 64).value()))
    for i in range(5000):
        items[unsafe_offset=i] = item
    var res = GlbImport(UInt64(Int(items)), 2, 7, 1, 1, StaticTuple[UInt8, 104](fill=0))
    var bridge = StaticTuple[UInt64, 8](fill=UInt64(Int(Pointer(to=res))))  # An AiBridgeTable of which only ctx and import_glb are used
    var callback: ImportGlbFn = host_import
    bridge[7] = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=callback)))[]
    f.ai_bridge_ptr = UInt64(Int(Pointer(to=bridge)))
    asset_import_tick(s, f, _test_alloc_pages, _test_free_pages)
    var last = Int(entity_index(s.selected_entity_id)) + 2  # The group, then its two objects
    var eid = make_entity_id(UInt32(last), s.ecs.raw().generation_of(last))
    assert_equal(object_mesh(s.ecs, eid), 8)
    assert_equal(ecs_get_telemetry(s.ecs.raw(), eid).local_z, Float32(3))
    run(s, f, CMD_UNDO, True, before)
    run(s, f, CMD_REDO, True, before + 3)
    s.mode = EDITOR_MODE_PLAY
    run(s, f, CMD_IMPORT_GLB, False, before + 3)
    s.mode = EDITOR_MODE_EDIT
    res.instance_count = 0
    run(s, f, CMD_IMPORT_GLB, False, before + 3)
    res.instance_count = 5000  # More than the world holds: what did spawn is taken back
    run(s, f, CMD_IMPORT_GLB, False, before + 3)
    _ = (res.instance_count, bridge[0])  # The host reads them by address
    _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(items)), 68 * 5000)
    editor_world_destroy(s, _test_free_pages)
    assert_true(track[] > 0 and track[] == track[unsafe_offset=1] and track[unsafe_offset=7] == 0)
    _trk_end(track)
    print("PASS Workbench .glb import")
