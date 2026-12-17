"""Keep selection identity through search, pinning and recent prefab ordering."""

from std.testing import assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_TEXT_CHAR, MOUSE_LEFT, MOUSE_RELEASE_BIT,
    VK_CAP_REBAR, FrameState, InputEvent, VkCaps,
)
from ecs.world import PREFAB_EMERALD, ecs_get_telemetry
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.state import EditorWorldState
from workbench.asset_catalog import ASSET_FAVORITES, ASSET_RECENT


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    frame.ui_primitives_ptr = UInt64(Int(mem))

    def send(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, code: UInt32,
             x: Float32 = 0, y: Float32 = 0):
        var ev = InputEvent(kind, code, x, y)
        f.input_events_ptr = UInt64(Int(Pointer(to=ev)))
        f.input_count = 1
        f.time_seconds += 0.5
        var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
        var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
        _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
        _ = ev.code

    def click(mut s: EditorWorldState, mut f: FrameState, x: Float32, y: Float32):
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)

    send(state, frame, EVENT_KEY, 66)
    click(state, frame, 360, 569)
    assert_true(not state.asset_shelf.set_name(999, "Missing"))
    assert_true(not state.asset_shelf.set_name(PREFAB_EMERALD, ""))
    assert_true(state.asset_shelf.set_name(PREFAB_EMERALD, "Scene Torus"))
    var query = String("TORUS")
    for ch in query.as_bytes():
        send(state, frame, EVENT_TEXT_CHAR, UInt32(ch))
    var before = state.ecs.alive_entity_count
    click(state, frame, 228, 607)
    assert_true(state.asset_shelf.favorite(PREFAB_EMERALD))
    assert_equal(state.ecs.alive_entity_count, before)
    click(state, frame, 550, 569)
    click(state, frame, 575, 569)
    assert_equal(state.asset_filter, ASSET_FAVORITES)
    click(state, frame, 92, 616)
    assert_equal(ecs_get_telemetry(state.ecs, state.selected_entity_id).prefab_id, PREFAB_EMERALD)
    assert_equal(state.asset_shelf.recent[0], PREFAB_EMERALD)
    click(state, frame, 650, 569)
    assert_equal(state.asset_filter, ASSET_RECENT)
    click(state, frame, 92, 616)
    assert_equal(state.ecs.alive_entity_count, before + 2)
    assert_equal(state.asset_shelf.recent[1], UInt32(0))
    state.asset_shelf.spawned(1)
    assert_equal(state.asset_shelf.recent[1], PREFAB_EMERALD)
    state.asset_shelf.invalidate_names()
    assert_equal(state.asset_shelf.lengths[Int(PREFAB_EMERALD) - 1], UInt8(0))
    assert_true(state.asset_shelf.favorite(PREFAB_EMERALD))
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
