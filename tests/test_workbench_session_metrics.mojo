"""Repeatable CPU-side Workbench session with mocked PAL page accounting."""

from std.sys import size_of
from std.testing import assert_equal, assert_true
from std.time import monotonic
from std.utils import StaticTuple
from abi.host import (
    EVENT_KEY, EVENT_NONE, EVENT_POINTER_BTN, EVENT_POINTER_MOV, EVENT_POINTER_SCROLL,
    EVENT_RESIZE, EVENT_TEXT_CHAR, KEY_BACKSPACE, MOUSE_LEFT, MOUSE_RELEASE_BIT,
    VK_CAP_REBAR, FrameState, InputEvent, VkCaps,
)
from ecs.world import ecs_get_telemetry
from renderer.planner import DirtyXformPacket
from scene.scene_components import CAMERA_LIGHT_ARRAY_OFFSET, MAX_GPU_LIGHTS, GpuLight64
from scene.scene_prefabs import PREFAB_AMBER, scene_spawn_from_prefab
from scene.scene_state import scene_root
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EditorWorldState


comptime SAMPLES = 40
comptime RELEASE = MOUSE_LEFT | MOUSE_RELEASE_BIT


struct Series(Movable):
    var elapsed: StaticTuple[Int, SAMPLES]
    var count: Int
    var idle: Int
    var fewest: UInt32
    var most: UInt32
    var allocs: UInt64
    var frees: UInt64
    var requested: UInt64

    def __init__(out self, enabled: Bool = True):
        self.elapsed = StaticTuple[Int, SAMPLES](fill=0)
        self.count = 0 if enabled else -1
        self.idle = 0
        self.fewest = 16384
        self.most = 0
        self.allocs = 0
        self.frees = 0
        self.requested = 0

    def report(self, label: StaticString) raises:
        assert_equal(self.count, SAMPLES)
        assert_true(self.fewest > 0 and self.most < 16384)
        # Nearest rank over the sorted durations. Idle returns a cached count.
        print(label, self.count, self.elapsed[(SAMPLES + 1) // 2 - 1],
              self.elapsed[(95 * SAMPLES + 99) // 100 - 1], self.fewest, self.most,
              self.idle, self.allocs, self.frees, self.requested)


def _step(
    mut state: EditorWorldState, mut f: FrameState, mut samples: Series,
    track: Pointer[UInt64, MutUntrackedOrigin], kind: UInt32 = EVENT_NONE,
    code: UInt32 = 0, x: Float32 = 0, y: Float32 = 0,
):
    var ev = InputEvent(kind, code, x, y)
    f.input_count = 0 if kind == EVENT_NONE else 1
    f.input_events_ptr = UInt64(Int(Pointer(to=ev))) if kind != EVENT_NONE else UInt64(0)
    f.time_seconds += f.dt_seconds
    f.request_idle_wait = 0
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var a = track[]
    var b = track[unsafe_offset=1]
    var c = track[unsafe_offset=2]
    var start = monotonic()
    var total = step_workbench_world(
        state, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False,
    )
    var elapsed = monotonic() - start
    _ = ev.code
    f.input_events_ptr = 0
    f.ui_primitive_count = total
    f.frame_index += 1
    if samples.count < 0:
        return
    var i = samples.count
    while i > 0 and samples.elapsed[i - 1] > elapsed:
        samples.elapsed[i] = samples.elapsed[i - 1]
        i -= 1
    samples.elapsed[i] = elapsed
    samples.count += 1
    samples.idle += Int(f.request_idle_wait)
    samples.fewest = min(samples.fewest, total)
    samples.most = max(samples.most, total)
    samples.allocs += track[] - a
    samples.frees += track[unsafe_offset=1] - b
    samples.requested += track[unsafe_offset=2] - c


def main() raises:
    var track = _trk_begin()
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var root = scene_root(s.ecs.raw())
    for i in range(124):
        _ = scene_spawn_from_prefab(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, PREFAB_AMBER, root,
            Float32(i % 16 - 8) * 2, 1, Float32(i // 16 + 2) * 2,
        )
    assert_equal(s.ecs.entity_count(), 128)
    var eid = s.selected_entity_id
    var f = _make_empty_frame()
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(mem))
    # CPU backing buffers include render packet generation and camera/light packing.
    comptime RING_BYTES = 512 * size_of[DirtyXformPacket]()
    comptime CAMERA_BYTES = CAMERA_LIGHT_ARRAY_OFFSET + MAX_GPU_LIGHTS * size_of[GpuLight64]()
    var ring = _test_alloc_pages(UInt64(RING_BYTES), 64).value()
    var camera = _test_alloc_pages(UInt64(CAMERA_BYTES), 64).value()
    f.upload_ring_ptr = UInt64(Int(ring))
    f.upload_ring_capacity = 512
    f.camera_gpu_ptr = UInt64(Int(camera))
    var setup = Series(False)
    for _ in range(8):
        _step(s, f, setup, track, EVENT_POINTER_MOV, 0, 95, 200)
    print("phase frames p50_ns p95_ns prim_min prim_max cached pal_alloc pal_free requested_B")
    var idle = Series()
    for _ in range(SAMPLES):
        _step(s, f, idle, track)
    assert_equal(idle.idle, SAMPLES)
    idle.report("idle")

    var hover = Series()
    for i in range(SAMPLES):
        _step(s, f, hover, track, EVENT_POINTER_MOV, 0, Float32(80 + i), 200)
    assert_equal(hover.idle, 0)
    hover.report("hover")

    var search = Series()
    _step(s, f, setup, track, EVENT_POINTER_BTN, MOUSE_LEFT, 56, 90)
    _step(s, f, setup, track, EVENT_POINTER_BTN, RELEASE, 56, 90)
    assert_true(s.ui_ctx.input.text_edit.active)
    _step(s, f, setup, track, EVENT_TEXT_CHAR, 35)
    for _ in range(SAMPLES // 2):
        _step(s, f, search, track, EVENT_TEXT_CHAR, 49)
        assert_equal(s.tree_search_len, Int32(2))
        _step(s, f, search, track, EVENT_KEY, KEY_BACKSPACE)
        assert_equal(s.tree_search_len, Int32(1))
    search.report("search")
    _step(s, f, setup, track, EVENT_KEY, KEY_BACKSPACE)
    assert_equal(s.tree_search_len, Int32(0))

    var scroll = Series()
    _step(s, f, setup, track, EVENT_POINTER_MOV, 0, 95, 200)
    for i in range(SAMPLES):
        var before = s.tree_scroll.scroll_y
        _step(s, f, scroll, track, EVENT_POINTER_SCROLL, 0, 0, Float32(-1) if i < SAMPLES // 2 else Float32(1))
        assert_true(s.tree_scroll.scroll_y != before)
    scroll.report("scroll")

    var drag = Series()
    var start_x = ecs_get_telemetry(s.ecs.raw(), eid).local_x
    var cursor = s.undo.cursor
    _step(s, f, setup, track, EVENT_POINTER_BTN, MOUSE_LEFT, 1020, 135)
    for i in range(SAMPLES):
        _step(s, f, drag, track, EVENT_POINTER_MOV, 0, Float32(1022 + i * 2), 135)
    assert_true(ecs_get_telemetry(s.ecs.raw(), eid).local_x > start_x)
    assert_equal(s.undo.cursor, cursor)
    drag.report("drag")
    _step(s, f, setup, track, EVENT_POINTER_BTN, RELEASE, 1100, 135)
    assert_equal(s.undo.cursor, cursor + 1)

    var resize = Series()
    for i in range(SAMPLES):
        f.fb_width = 800 if i % 2 == 0 else 1280
        f.fb_height = 600 if i % 2 == 0 else 720
        _step(s, f, resize, track, EVENT_RESIZE, 0, Float32(f.fb_width), Float32(f.fb_height))
        assert_equal(f.vp_w, UInt32(290) if i % 2 == 0 else UInt32(714))
    resize.report("resize")

    var enter = Series()
    var play = Series()
    var stop = Series()
    var edited_x = ecs_get_telemetry(s.ecs.raw(), eid).local_x
    for i in range(SAMPLES + 1):
        _step(s, f, setup, track, EVENT_POINTER_BTN, MOUSE_LEFT, 604, 20)
        if i == 0:
            _step(s, f, setup, track, EVENT_POINTER_BTN, RELEASE, 604, 20)
        else:
            _step(s, f, enter, track, EVENT_POINTER_BTN, RELEASE, 604, 20)
        assert_equal(s.mode, EDITOR_MODE_PLAY)
        if i == 1:
            for _ in range(SAMPLES):
                _step(s, f, play, track)
        _step(s, f, setup, track, EVENT_POINTER_BTN, MOUSE_LEFT, 686, 20)
        if i == 0:
            _step(s, f, setup, track, EVENT_POINTER_BTN, RELEASE, 686, 20)
        else:
            _step(s, f, stop, track, EVENT_POINTER_BTN, RELEASE, 686, 20)
        assert_equal(s.mode, EDITOR_MODE_EDIT)
        assert_equal(ecs_get_telemetry(s.ecs.raw(), eid).local_x, edited_x)
    assert_equal(play.idle, 0)
    enter.report("enter_play")
    play.report("play")
    stop.report("stop")

    editor_world_destroy(s, _test_free_pages)
    _test_free_pages(ring, UInt64(RING_BYTES))
    _test_free_pages(camera, UInt64(CAMERA_BYTES))
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    assert_equal(track[unsafe_offset=2], track[unsafe_offset=3])
    print("session pal_alloc pal_free requested_B freed_B", track[], track[unsafe_offset=1],
          track[unsafe_offset=2], track[unsafe_offset=3])
    _trk_end(track)
