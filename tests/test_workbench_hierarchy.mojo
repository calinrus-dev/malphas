"""Exercise wide branches, filtering, selection reveal and keyboard navigation."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    GlbImport, GlbInstance, HostRenderTable,
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, EVENT_TEXT_CHAR, KEY_DOWN, KEY_END, KEY_ESC, KEY_HOME,
    KEY_LEFT, KEY_RIGHT, KEY_UP, MOD_CTRL, MOD_SHIFT, MOUSE_LEFT, MOUSE_RIGHT, MOUSE_RELEASE_BIT, VK_CAP_REBAR,
    FrameState, InputEvent, VkCaps,
)
from ecs.archetype import entity_index
from ecs.world import ecs_get_telemetry
from scene.scene_components import (
    LIGHT_KIND_AREA, PRIM_CAMERA, PRIM_CUBE, PRIM_DIR_LIGHT, PRIM_EMPTY_GROUP,
    PRIM_POINT_LIGHT, PRIM_SPHERE, PRIM_SPOT_LIGHT, rhi_lookup_scene_comp_ids,
)
from scene.scene_prefabs import PREFAB_AMBER, PREFAB_EMERALD, scene_spawn_from_prefab
from scene.scene_state import scene_root
from scene_fixtures import disk_io
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_workbench_glb_import import Host, host_import, object_of
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_DUPLICATE, CMD_IMPORT_GLB, CMD_NEW_SCENE, CMD_REDO, CMD_REPLACE_MESH, CMD_SET_SCENE_CHOICE, CMD_SPAWN_PRIMITIVE,
    CMD_SRC_HUMAN, CMD_UNDO, EditorCommand, editor_dispatch_command,
)
from workbench.scene_icons import TREE_AREA, TREE_MESH, TREE_ROOT, scene_symbol
from workbench.hierarchy import editor_entity_icon_and_name, ensure_tree_rows
from workbench.hierarchy_move import can_reparent, scene_reparent, tree_parent
from workbench.scene_tree import TreeRow, build_scene_tree_dfs
from workbench.state import EditorWorldState, editor_is_expanded, editor_set_expanded
from workbench.undo import undo_capture_baseline


def _check_symbols() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var ids = rhi_lookup_scene_comp_ids(state.ecs)

    def send(mut s: EditorWorldState, mut f: FrameState, kind: UInt16, arg: UInt32 = 0, choice: UInt8 = 0) raises:
        var command = EditorCommand.make(kind)
        command.arg0 = arg
        command.flags = choice
        assert_true(editor_dispatch_command(s, f, command, _test_alloc_pages, _test_free_pages).ok)

    def symbol(s: EditorWorldState) -> UInt32:
        return scene_symbol(s.ecs, rhi_lookup_scene_comp_ids(s.ecs), s.selected_entity_id, s.meshes)

    def matches(s: EditorWorldState, query: StaticString, host: Optional[HostRenderTable] = None) -> Bool:
        var bytes = query.as_bytes()
        var needle = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr()))
        var rows = Array[TreeRow, 32](fill=TreeRow.empty())
        var ptr = Pointer[TreeRow, MutUntrackedOrigin](unsafe_from_address=Int(rows.unsafe_ptr()))
        var n = build_scene_tree_dfs(s.ecs, s.collapsed_bits, needle, len(bytes), ptr, 32, meshes=s.meshes, host=host)
        for i in range(n):
            if rows[i].entity_id == s.selected_entity_id:
                return True
        return False

    send(state, frame, CMD_NEW_SCENE)
    assert_equal(symbol(state), TREE_ROOT)
    assert_true(matches(state, "scene root"))
    send(state, frame, CMD_SPAWN_PRIMITIVE, PRIM_CUBE)
    assert_equal(symbol(state), TREE_MESH)
    assert_true(matches(state, "Primitive"))
    state.meshes.begin_pack()
    for i in range(1, 7):
        assert_true(state.meshes.bind(UInt32(i), UInt32(11 - i), 12, 0))
        send(state, frame, CMD_SPAWN_PRIMITIVE, UInt32(i))
        assert_equal(symbol(state), UInt32(i))
    assert_true(matches(state, "plane"))
    send(state, frame, CMD_REPLACE_MESH, PRIM_SPHERE)
    assert_equal(symbol(state), PRIM_SPHERE)
    assert_true(matches(state, "SPHERE"))
    assert_true(not matches(state, "plane"))
    send(state, frame, CMD_UNDO)
    assert_true(matches(state, "Plane"))
    for kind in [PRIM_CAMERA, PRIM_EMPTY_GROUP, PRIM_POINT_LIGHT, PRIM_DIR_LIGHT, PRIM_SPOT_LIGHT]:
        send(state, frame, CMD_SPAWN_PRIMITIVE, kind)
        assert_equal(symbol(state), kind)
    assert_true(matches(state, "Spot Light"))
    send(state, frame, CMD_SET_SCENE_CHOICE, UInt32(ids.light_cid), UInt8(LIGHT_KIND_AREA))
    assert_equal(symbol(state), TREE_AREA)
    assert_true(matches(state, "area light"))
    assert_true(not matches(state, "Spot"))
    send(state, frame, CMD_UNDO)
    assert_equal(symbol(state), PRIM_SPOT_LIGHT)
    send(state, frame, CMD_REDO)
    assert_equal(symbol(state), TREE_AREA)

    # The objects of a .glb have the names of their nodes, until the user chooses another mesh.
    var item = GlbInstance(
        StaticTuple[Float32, 3](fill=0), 1, StaticTuple[Float32, 4](fill=1), StaticTuple[Float32, 3](fill=0), 1, 1, 0, 0, 0, 0, 0, 0, 4,
    )
    var items: Array[GlbInstance, 2] = [item, item]
    items[1].name_offset = 4
    items[1].name_length = 6
    var names = StaticString("RampTrough")
    var file = GlbImport(
        UInt64(Int(items.unsafe_ptr())), 0, UInt64(Int(names.unsafe_ptr())), 2, 0, 20, 1, StaticTuple[UInt8, 96](fill=0))
    var host = Host(file)
    var words = StaticTuple[UInt64, 8](fill=UInt64(Int(Pointer(to=host))))  # Only the context and one callback are used
    var render = Pointer(to=words).unsafe_bitcast[HostRenderTable]()[]
    render.import_glb = host_import
    var io = disk_io()
    io.render_table_ptr = UInt64(Int(Pointer(to=render)))
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    state.import_path[0] = 47
    send(state, frame, CMD_IMPORT_GLB)
    var objects = [object_of(state, 0), object_of(state, 1)]
    for i in range(2):
        state.selected_entity_id = objects[i]
        assert_equal(matches(state, "ramp", render), i == 0)
        assert_equal(matches(state, "TROUGH", render), i == 1)
    for name in [StaticString("Trough"), StaticString("Sphere")]:
        assert_equal(String(editor_entity_icon_and_name(state.ecs, ids, objects[1], 0, state.meshes, render)[1]), String(name))
        if name == "Trough":
            send(state, frame, CMD_REPLACE_MESH, PRIM_SPHERE)
    assert_true(not matches(state, "trough", render))
    _ = (items[0].size, host.file.instance_count, words[0], render.ctx, io.render_table_ptr)  # The core reads them by address
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)


def _check_duplicate() raises:
    """A copy has the children of its source, in their order, and a child selected along with its parent is not copied twice."""
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var root = scene_root(state.ecs)
    var parent = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, root, 0, 0, 0)
    var first = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_EMERALD, parent, 1, 0, 0)
    _ = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, parent, 2, 0, 0)
    _ = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, first, 3, 0, 0)
    assert_true(undo_capture_baseline(state.undo, state.ecs, parent, _test_alloc_pages, _test_free_pages))
    var before = state.ecs.entity_count()
    var command =EditorCommand.make(CMD_DUPLICATE, CMD_SRC_HUMAN)
    for both in [False, True]:
        state.selected_entity_id = parent
        if both:
            assert_true(state.tree_selection.reserve(2, _test_alloc_pages, _test_free_pages))
            state.tree_selection.ids()[] = first
            state.tree_selection.ids()[unsafe_offset=1] = parent
            state.tree_selection.count = 2
            state.tree_selection.primary = parent
            state.tree_selection.primary_slot = 1
        assert_true(editor_dispatch_command(state, frame, command, _test_alloc_pages, _test_free_pages).ok)
        var copy = state.selected_entity_id
        assert_true(copy != parent and tree_parent(state.ecs, copy) == root)
        assert_equal(state.ecs.entity_count(), before + 4)
        assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), copy).local_x, Float32(0.65), atol=1e-5)
        if not both:  # After the Undo, reused entity slots can list siblings in another order.
            var rows = Array[TreeRow, 32](fill=TreeRow.empty())
            var ptr = Pointer[TreeRow, MutUntrackedOrigin](unsafe_from_address=Int(rows.unsafe_ptr()))
            var no_text = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(rows.unsafe_ptr()))
            var n = build_scene_tree_dfs(state.ecs, state.collapsed_bits, no_text, 0, ptr, 32)
            assert_equal(rows[n - 4].entity_id, copy)  # The newest branch is the last one.
            var expected: List[Float32] = [1, 3, 2]  # Each child with what lies below it
            for i in range(3):
                assert_equal(ecs_get_telemetry(state.ecs.raw(), rows[n - 3 + i].entity_id).local_x, expected[i])
        assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO), _test_alloc_pages, _test_free_pages).ok)
        assert_equal(state.ecs.entity_count(), before)
    # A refused copy leaves no row twice in the selection.
    state.selected_entity_id = parent
    state.tree_selection.ids()[] = first
    state.tree_selection.ids()[unsafe_offset=1] = parent
    state.tree_selection.count = 2
    state.tree_selection.primary = parent
    state.tree_selection.primary_slot = 1
    state.ecs.raw_mut().readers = 1  # As inside a query loop, where nothing can be copied
    assert_true(not editor_dispatch_command(state, frame, command, _test_alloc_pages, _test_free_pages).ok)
    state.ecs.raw_mut().readers = 0
    assert_equal(state.tree_selection.count, 0)
    state.selected_entity_id = root
    assert_true(not editor_dispatch_command(state, frame, command, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), before)
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)


def main() raises:
    _check_symbols()
    _check_duplicate()
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var root = scene_root(state.ecs)
    var child = state.selected_entity_id
    var data = _test_alloc_pages(16384 * 64, 64).value()
    var rows = Pointer[TreeRow, MutUntrackedOrigin](unsafe_from_address=Int(data))
    var query = StaticString("#515").as_bytes()
    var search = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(query.unsafe_ptr()))
    var last = child
    for i in range(510):
        last = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, root, 0, 0, 0)
        # Initial root has three children, one more here makes 129 siblings.
        if i == 125 or i == 508:
            var count = 130 if i == 125 else 513
            assert_equal(build_scene_tree_dfs(state.ecs, state.collapsed_bits, search, 0, rows, 1024), count)
            assert_equal(rows[unsafe_offset=count - 1].entity_id, last)
    var leaf = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_EMERALD, last, 0, 0, 0)
    assert_equal(entity_index(leaf), UInt32(515))
    assert_equal(build_scene_tree_dfs(state.ecs, state.collapsed_bits, search, 0, rows, 1024), 515)
    for i in range(515):
        assert_equal(entity_index(rows[unsafe_offset=i].entity_id), UInt32(i + 1))
    assert_equal(rows[unsafe_offset=514].depth, UInt16(2))
    # Queries that start in the id, cross into the name, or miss by one digit.
    var queries: List[StaticString] = ["#515 jade", "15 J", "#514 jade", "jade toroid"]
    var matched: List[Int] = [1, 1, 0, 2]
    for i in range(len(queries)):
        var text = queries[i].as_bytes()
        var needle = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(text.unsafe_ptr()))
        assert_equal(build_scene_tree_dfs(state.ecs, state.collapsed_bits, needle, len(text), rows, 1024), matched[i])
    editor_set_expanded(state, last, False)
    assert_equal(build_scene_tree_dfs(state.ecs, state.collapsed_bits, search, 0, rows, 1024), 514)
    assert_equal(build_scene_tree_dfs(state.ecs, state.collapsed_bits, search, 4, rows, 1), 1)
    assert_equal(rows[].entity_id, leaf)
    _ = query[0]
    var frame = _make_empty_frame()
    frame.ui_primitives_ptr = UInt64(Int(data))

    def send(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, code: UInt32,
             x: Float32 = 0, y: Float32 = 0, mods: UInt32 = 0):
        var ev = InputEvent(kind, code, x, y)
        f.input_events_ptr = UInt64(Int(Pointer(to=ev)))
        f.input_count = 1
        f.key_modifiers = mods
        f.time_seconds += 0.5
        var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
        var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
        _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
        _ = ev.code

    def click(mut s: EditorWorldState, mut f: FrameState, x: Float32, y: Float32):
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)

    state.selected_entity_id = leaf
    send(state, frame, EVENT_POINTER_MOV, 0)
    assert_true(editor_is_expanded(state, last))
    assert_true(state.tree_scroll.scroll_y > 10000)
    var cached = state.tree_rows_ptr
    assert_true(cached != 0)
    state.tree_scroll.scroll_y = 0
    send(state, frame, EVENT_POINTER_MOV, 0)
    assert_equal(state.tree_scroll.scroll_y, Float32(0))
    click(state, frame, 95, 141)
    assert_equal(state.selected_entity_id, root)
    send(state, frame, EVENT_KEY, KEY_RIGHT)
    assert_equal(state.selected_entity_id, child)
    send(state, frame, EVENT_KEY, KEY_END)
    assert_equal(state.selected_entity_id, leaf)
    assert_true(state.tree_scroll.scroll_y > 10000)
    send(state, frame, EVENT_KEY, KEY_LEFT)
    assert_equal(state.selected_entity_id, last)
    send(state, frame, EVENT_KEY, KEY_LEFT)
    assert_true(not editor_is_expanded(state, last))
    send(state, frame, EVENT_KEY, KEY_RIGHT)
    assert_true(editor_is_expanded(state, last))
    send(state, frame, EVENT_KEY, KEY_RIGHT)
    assert_equal(state.selected_entity_id, leaf)
    send(state, frame, EVENT_KEY, KEY_HOME)
    assert_equal(state.selected_entity_id, root)
    send(state, frame, EVENT_KEY, KEY_DOWN)
    assert_equal(state.selected_entity_id, child)
    send(state, frame, EVENT_KEY, KEY_UP)
    assert_equal(state.selected_entity_id, root)
    click(state, frame, 56, 90)
    send(state, frame, EVENT_KEY, KEY_END)
    assert_true(state.ui_ctx.input.text_edit.active)
    assert_equal(state.selected_entity_id, root)
    assert_equal(state.tree_rows_ptr, cached)
    send(state, frame, EVENT_TEXT_CHAR, 35)
    send(state, frame, EVENT_TEXT_CHAR, 53)
    assert_equal(state.tree_search_len, Int32(2))
    assert_true(state.tree_scroll.content_height > 500)
    click(state, frame, 80, 672)
    assert_equal(state.tree_search_len, Int32(0))
    assert_equal(state.selected_entity_id, root)

    # Simulate growth failure and check that the reusable buffer survives.
    track[unsafe_offset=5] = 1
    assert_true(not ensure_tree_rows(state, 3072, _test_alloc_pages, _test_free_pages))
    assert_equal(state.tree_rows_ptr, cached)
    track[unsafe_offset=5] = 0
    for _ in range(3072 - 515):
        last = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, root, 0, 0, 0)
    assert_equal(entity_index(last), UInt32(3072))
    state.selected_entity_id = last
    send(state, frame, EVENT_POINTER_MOV, 0)
    assert_true(state.tree_rows_ptr != cached)
    assert_true(state.tree_scroll.scroll_y > 80000)
    var large = Pointer[TreeRow, MutUntrackedOrigin](unsafe_from_address=Int(state.tree_rows_ptr))
    assert_equal(large[unsafe_offset=3071].entity_id, last)
    while entity_index(last) <= 4096:
        last = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, root, 0, 0, 0)
    _ = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_EMERALD, last, 0, 0, 0)
    assert_equal(build_scene_tree_dfs(state.ecs, state.collapsed_bits, search, 0, rows, 16384), 4098)
    editor_set_expanded(state, last, False)
    assert_true(not editor_is_expanded(state, last))
    assert_equal(build_scene_tree_dfs(state.ecs, state.collapsed_bits, search, 0, rows, 16384), 4097)
    editor_world_destroy(state, _test_free_pages)
    # Move a real row by drag. The command carries both halves of a generation handle.
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    root = scene_root(state.ecs)
    child = state.selected_entity_id
    click(state, frame, 95, 198)
    var parent = state.selected_entity_id
    assert_true(child != parent)
    var before = ecs_get_telemetry(state.ecs.raw(), child)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 95, 170)
    send(state, frame, EVENT_POINTER_MOV, 0, 95, 198)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 95, 198)
    assert_equal(tree_parent(state.ecs, child), parent)
    assert_equal(state.undo.cursor, Int32(1))
    assert_equal(state.selected_entity_id, child)
    var after = ecs_get_telemetry(state.ecs.raw(), child)
    assert_almost_equal(after.world_x, before.world_x, atol=1e-5)
    assert_almost_equal(after.world_y, before.world_y, atol=1e-5)
    assert_almost_equal(after.world_z, before.world_z, atol=1e-5)
    assert_true(not can_reparent(state, parent, child))
    assert_true(not can_reparent(state, root, child))
    assert_true(not can_reparent(state, child, child))
    assert_true(not scene_reparent(state, parent, child, True, _test_alloc_pages, _test_free_pages))
    assert_equal(state.undo.cursor, Int32(1))
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(tree_parent(state.ecs, child), root)
    send(state, frame, EVENT_KEY, 89, 0, 0, MOD_CTRL)
    assert_equal(tree_parent(state.ecs, child), parent)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(tree_parent(state.ecs, child), root)
    var serial = state.undo.serial
    track[unsafe_offset=5] = 1
    assert_true(not scene_reparent(state, child, parent, True, _test_alloc_pages, _test_free_pages))
    track[unsafe_offset=5] = 0
    assert_equal(tree_parent(state.ecs, child), root)
    assert_equal(state.undo.cursor, Int32(0))
    assert_equal(state.undo.serial, serial)
    assert_true(not state.undo.failed)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 95, 170)
    send(state, frame, EVENT_POINTER_MOV, 0, 95, 198, MOD_SHIFT)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 95, 198, MOD_SHIFT)
    assert_equal(tree_parent(state.ecs, child), parent)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), child).local_x, before.local_x)
    click(state, frame, 95, 226)
    var target = state.selected_entity_id
    before = ecs_get_telemetry(state.ecs.raw(), child)
    assert_true(scene_reparent(state, parent, target, True, _test_alloc_pages, _test_free_pages))
    assert_equal(tree_parent(state.ecs, parent), target)
    assert_equal(tree_parent(state.ecs, child), parent)
    after = ecs_get_telemetry(state.ecs.raw(), child)
    assert_almost_equal(after.world_x, before.world_x, atol=1e-5)
    assert_almost_equal(after.world_y, before.world_y, atol=1e-5)
    assert_almost_equal(after.world_z, before.world_z, atol=1e-5)
    assert_true(not can_reparent(state, target, child))
    send(state, frame, EVENT_POINTER_BTN, MOUSE_RIGHT, 95, 226)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_RIGHT | MOUSE_RELEASE_BIT, 95, 226)
    assert_equal(state.ctx_menu_eid, child)
    click(state, frame, 150, 338)
    assert_equal(tree_parent(state.ecs, child), target)
    assert_equal(state.selected_entity_id, child)
    # A quick tap arrives as down and up in the same frame. Only a later outside click dismisses.
    def tap(mut s: EditorWorldState, mut f: FrameState, x: Float32, y: Float32):
        var events: Array[InputEvent, 2] = [
            InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT, x, y),
            InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y),
        ]
        f.input_events_ptr = UInt64(Int(events.unsafe_ptr()))
        f.input_count = 2
        f.time_seconds += 0.5
        var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
        var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
        _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
        _ = events.unsafe_ptr()

    var count_before = state.ecs.entity_count()
    # File > Create is a chooser. N is the separate immediate prefab command.
    tap(state, frame, 32, 20)
    assert_equal(state.app_menu_open, UInt32(1))
    tap(state, frame, 76, 214)
    assert_equal(state.create_menu_open, UInt32(1))
    assert_equal(state.ecs.entity_count(), count_before)
    send(state, frame, EVENT_KEY, KEY_ESC)
    assert_equal(state.create_menu_open, UInt32(0))
    send(state, frame, EVENT_KEY, 78)
    assert_equal(state.ecs.entity_count(), count_before + 1)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), count_before)

    tap(state, frame, 125, 55)
    assert_equal(state.create_menu_open, UInt32(1))
    tap(state, frame, 220, 90)
    assert_equal(state.create_menu_open, UInt32(0))
    assert_equal(state.ecs.entity_count(), count_before)
    tap(state, frame, 125, 55)
    tap(state, frame, 95, 186)
    assert_equal(state.create_menu_open, UInt32(0))
    assert_equal(state.ecs.entity_count(), count_before + 1)
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    assert_equal(scene_symbol(state.ecs, ids, state.selected_entity_id, state.meshes), PRIM_SPOT_LIGHT)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), count_before)
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(data, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
