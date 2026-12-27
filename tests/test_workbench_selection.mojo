"""Real input, grouping and recovery for the Workbench multi-selection."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, KEY_DOWN, KEY_UP,
    MOD_CTRL, MOD_SHIFT, MOUSE_LEFT, MOUSE_RELEASE_BIT, VK_CAP_REBAR,
    FrameState, InputEvent, VkCaps,
)
from ecs import Entity
from ecs.archetype import INVALID_ENTITY
from ecs.world import ecs_get_telemetry, ecs_propagate_waves, ecs_set_local_pos
from scene.gpu_slots import scene_gpu_slot_owner
from scene.scene_components import PRIM_CUBE, PRIM_POINT_LIGHT, PRIM_SPHERE
from scene.scene_state import scene_root
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive, UI_KIND_GLYPH_MTSDF, UI_KIND_RECT_SDF
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_GROUP, CMD_UNGROUP, CMD_SPAWN_PRIMITIVE, CMD_TOGGLE_VELOCITY, CMD_PLAY_TOGGLE,
    CMD_PLAY_STOP, CMD_SET_COLOR, EditorCommand, editor_dispatch_command,
)
from workbench.play_session import pie_step_physics
from workbench.hierarchy_groups import can_group, can_ungroup
from workbench.hierarchy_move import tree_parent
from workbench.scene_color import COLOR_ALBEDO, COLOR_LIGHT
from workbench.state import EditorWorldState
from workbench.tree_selection import selection_at, selection_count


def _swatch(s: EditorWorldState, f: FrameState, rgba: UInt32) raises -> Tuple[Float32, Float32]:
    var cells = Pointer[UIPrimitive, ImmAnyOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    for i in range(Int(s.ui_ctx.prim_count)):
        var chip = cells[unsafe_offset=i]
        if chip.kind != UI_KIND_RECT_SDF or chip.x1 > s.left_w or chip.bg_rgba8 != rgba:
            continue
        if chip.x1 - chip.x0 != s.ui_ctx.theme.scaled(14):
            continue
        assert_true(chip.border_px > 0 and chip.border_rgba8 != rgba)
        var y = (chip.y0 + chip.y1) * 0.5
        for j in range(i + 1, Int(s.ui_ctx.prim_count)):
            var glyph = cells[unsafe_offset=j]
            if glyph.kind != UI_KIND_GLYPH_MTSDF or not (glyph.y0 <= y and y < glyph.y1):
                continue
            if glyph.glyph_or_tex_id == UInt32(35 - 32):  # ID prefix
                assert_true(glyph.clip_x0 > chip.x1)
                return ((chip.x0 + chip.x1) * 0.5, y)
            assert_true(glyph.clip_x1 < chip.x0)
    raise Error("Missing scene tree swatch or ID")


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var root = scene_root(state.ecs.raw())
    var first = state.selected_entity_id
    var data = _test_alloc_pages(16384 * 64, 64).value()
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

    def click(mut s: EditorWorldState, mut f: FrameState, y: Float32, mods: UInt32 = 0, x: Float32 = 95):
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT, x, y, mods)
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y, mods)

    def count(s: EditorWorldState) -> Int:
        return selection_count(s.tree_selection, s.ecs, s.selected_entity_id)

    def item(s: EditorWorldState, i: Int) -> UInt64:
        return selection_at(s.tree_selection, s.ecs, s.selected_entity_id, i)

    click(state, frame, 170)
    assert_equal(count(state), 1)
    assert_equal(item(state, 0), first)
    assert_equal(item(state, 1), INVALID_ENTITY)
    track[unsafe_offset=5] = 1
    click(state, frame, 198, MOD_CTRL)
    track[unsafe_offset=5] = 0
    assert_equal(item(state, 0), first)
    assert_equal(count(state), 1)
    click(state, frame, 198, MOD_CTRL)
    var second = state.selected_entity_id
    assert_true(second != first)
    assert_equal(count(state), 2)
    assert_equal(item(state, 1), first)
    click(state, frame, 226, MOD_CTRL)
    var third = state.selected_entity_id
    assert_equal(count(state), 3)
    click(state, frame, 198, MOD_CTRL)
    assert_equal(count(state), 2)
    assert_equal(item(state, 0), third)
    assert_equal(item(state, 1), first)
    click(state, frame, 226, MOD_CTRL)
    assert_equal(item(state, 0), first)
    assert_equal(count(state), 1)
    click(state, frame, 170, MOD_CTRL)
    assert_equal(count(state), 0)
    click(state, frame, 141)
    click(state, frame, 198, MOD_SHIFT)
    assert_true(not can_group(state))
    assert_true(not editor_dispatch_command(state, frame, EditorCommand.make(CMD_GROUP), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(count(state), 3)
    assert_equal(state.undo.cursor, Int32(0))

    click(state, frame, 170)
    click(state, frame, 226, MOD_SHIFT)
    assert_equal(count(state), 3)
    assert_equal(item(state, 0), third)
    assert_equal(item(state, 1), first)
    assert_equal(item(state, 2), second)
    send(state, frame, EVENT_KEY, KEY_UP, 0, 0, MOD_SHIFT)
    assert_equal(count(state), 2)
    assert_equal(item(state, 0), second)
    send(state, frame, EVENT_KEY, KEY_DOWN, 0, 0, MOD_SHIFT)
    assert_equal(count(state), 3)
    assert_true(can_group(state))
    var a = ecs_get_telemetry(state.ecs.raw(), first)
    var b = ecs_get_telemetry(state.ecs.raw(), second)
    var c = ecs_get_telemetry(state.ecs.raw(), third)
    var ptr = state.ecs.raw().entities_ptr
    track[unsafe_offset=5] = 1
    assert_true(not editor_dispatch_command(state, frame, EditorCommand.make(CMD_GROUP), _test_alloc_pages, _test_free_pages).ok)
    track[unsafe_offset=5] = 0
    assert_equal(count(state), 3)
    assert_equal(state.ecs.raw().entities_ptr, ptr)
    assert_equal(state.undo.cursor, Int32(0))
    click(state, frame, 672, 0, 196)
    var group = state.selected_entity_id
    assert_true(can_ungroup(state.ecs, group))
    assert_equal(count(state), 1)
    assert_equal(tree_parent(state.ecs, group), root)
    assert_equal(tree_parent(state.ecs, first), group)
    assert_equal(tree_parent(state.ecs, second), group)
    assert_equal(tree_parent(state.ecs, third), group)
    assert_equal(state.undo.cursor, Int32(1))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), first).world_y, a.world_y, atol=1e-5)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), second).world_x, b.world_x, atol=1e-5)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), third).world_z, c.world_z, atol=1e-5)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_true(not state.ecs.is_alive(Entity.from_raw(group)))
    assert_equal(tree_parent(state.ecs, second), root)
    send(state, frame, EVENT_KEY, 89, 0, 0, MOD_CTRL)
    assert_equal(tree_parent(state.ecs, second), group)
    assert_equal(state.selected_entity_id, group)
    click(state, frame, 672, 0, 196)
    assert_true(not state.ecs.is_alive(Entity.from_raw(group)))
    assert_equal(tree_parent(state.ecs, first), root)
    assert_equal(tree_parent(state.ecs, second), root)
    assert_equal(tree_parent(state.ecs, third), root)
    assert_equal(state.undo.cursor, Int32(2))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), first).world_y, a.world_y, atol=1e-5)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(tree_parent(state.ecs, second), group)
    send(state, frame, EVENT_KEY, 89, 0, 0, MOD_CTRL)
    assert_equal(tree_parent(state.ecs, second), root)
    assert_true(not editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNGROUP), _test_alloc_pages, _test_free_pages).ok)
    # Grouping sibling meshes preserves handles and GPU slots.
    var spawn = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    spawn.arg0 = PRIM_CUBE
    assert_true(editor_dispatch_command(state, frame, spawn, _test_alloc_pages, _test_free_pages).ok)
    var cube = state.selected_entity_id
    spawn.arg0 = PRIM_SPHERE
    assert_true(editor_dispatch_command(state, frame, spawn, _test_alloc_pages, _test_free_pages).ok)
    var sphere = state.selected_entity_id
    var cube_slot = scene_gpu_slot_owner(state.ecs.raw(), 4)
    click(state, frame, 254, MOD_CTRL)
    assert_equal(count(state), 2)
    assert_equal(state.selected_entity_id, cube)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_GROUP), _test_alloc_pages, _test_free_pages).ok)
    group = state.selected_entity_id
    assert_equal(tree_parent(state.ecs, cube), group)
    assert_equal(tree_parent(state.ecs, sphere), group)
    assert_equal(scene_gpu_slot_owner(state.ecs.raw(), 4), cube_slot)
    # Move the container just before Play, without first propagating an editor frame.
    ecs_set_local_pos(state.ecs.raw_mut(), group, 10, 4, -3)
    ecs_set_local_pos(state.ecs.raw_mut(), cube, 0, 3, 0)
    if ecs_get_telemetry(state.ecs.raw(), cube).has_velocity == 0:
        var velocity = EditorCommand.make(CMD_TOGGLE_VELOCITY)
        velocity.entity_id = cube
        assert_true(editor_dispatch_command(state, frame, velocity, _test_alloc_pages, _test_free_pages).ok)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_TOGGLE), _test_alloc_pages, _test_free_pages).ok)
    var ids = state.physics.u64_col(state.physics.off_entity)
    var px = state.physics.f32_col(state.physics.off_px)
    var py = state.physics.f32_col(state.physics.off_py)
    var pz = state.physics.f32_col(state.physics.off_pz)
    var found = 0
    for i in range(state.physics.high_water):
        var id = ids[unsafe_offset=i]
        assert_true(id != group)
        if id == cube or id == sphere:
            var pose = ecs_get_telemetry(state.ecs.raw(), id)
            assert_almost_equal(px[unsafe_offset=i], pose.world_x, atol=1e-5)
            assert_almost_equal(py[unsafe_offset=i], pose.world_y, atol=1e-5)
            assert_almost_equal(pz[unsafe_offset=i], pose.world_z, atol=1e-5)
            found += 1
    assert_equal(found, 2)
    pie_step_physics(state, 1.0 / 60.0)
    _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    var moved = ecs_get_telemetry(state.ecs.raw(), cube)
    assert_true(moved.local_y < 3)
    for i in range(state.physics.high_water):
        if ids[unsafe_offset=i] == cube:
            assert_almost_equal(moved.world_x, px[unsafe_offset=i], atol=1e-5)
            assert_almost_equal(moved.world_y, py[unsafe_offset=i], atol=1e-5)
            assert_almost_equal(moved.world_z, pz[unsafe_offset=i], atol=1e-5)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STOP), _test_alloc_pages, _test_free_pages).ok)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNGROUP), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(tree_parent(state.ecs, cube), root)
    assert_equal(tree_parent(state.ecs, sphere), root)

    # Locate swatches by their sRGB colors, including black and white on the default theme.
    spawn.arg0 = PRIM_POINT_LIGHT
    assert_true(editor_dispatch_command(state, frame, spawn, _test_alloc_pages, _test_free_pages).ok)
    var light = state.selected_entity_id
    for target in [cube, sphere, light]:
        var color = EditorCommand.make(CMD_SET_COLOR)
        color.entity_id = target
        color.arg0 = COLOR_LIGHT if target == light else COLOR_ALBEDO
        color.arg1 = UInt32(0xF9A250FF if target == cube else (0xFFFFFFFF if target == sphere else 0x000000FF))
        assert_true(editor_dispatch_command(state, frame, color, _test_alloc_pages, _test_free_pages).ok)
    var cursor = state.undo.cursor
    send(state, frame, EVENT_POINTER_MOV, 0)
    var orange = _swatch(state, frame, 0xF9A250FF)
    var white = _swatch(state, frame, 0xFFFFFFFF)
    var black = _swatch(state, frame, 0x000000FF)
    assert_almost_equal(orange[0], black[0], atol=1e-4)
    assert_almost_equal(white[0], black[0], atol=1e-4)
    click(state, frame, orange[1], 0, orange[0])
    assert_equal(state.selected_entity_id, cube)
    assert_equal(state.inspector_section, UInt32(1))
    click(state, frame, black[1], 0, black[0])
    assert_equal(state.selected_entity_id, light)
    assert_equal(state.inspector_section, UInt32(2))
    click(state, frame, white[1], MOD_CTRL, white[0])
    assert_equal(count(state), 2)
    assert_equal(state.selected_entity_id, sphere)
    assert_equal(state.inspector_section, UInt32(0))
    click(state, frame, orange[1], MOD_SHIFT, orange[0])
    assert_true(count(state) > 1)
    assert_equal(state.selected_entity_id, cube)
    assert_equal(state.inspector_section, UInt32(0))
    # Swatches inspect only. Dragging the name can still drop onto another row's swatch.
    for start_x in [orange[0], Float32(95)]:
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, start_x, orange[1])
        send(state, frame, EVENT_POINTER_MOV, 0, black[0], black[1])
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, black[0], black[1])
        if start_x == orange[0]:
            assert_equal(tree_parent(state.ecs, cube), root)
            assert_equal(state.undo.cursor, cursor)
    assert_equal(tree_parent(state.ecs, cube), light)
    assert_equal(state.undo.cursor, cursor + 1)
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(data, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
