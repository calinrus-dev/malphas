"""Profiler history retention and isolated drawing without a native window."""

from std.testing import assert_equal, assert_true
from abi.host import GpuTelemetry, VkCaps
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive, UI_FLAG_CLIP_ACTIVE, UiRect, ui_begin_frame, ui_end_frame
from workbench.profiler_history import PROFILER_SAMPLES, ProfilerHistory
from workbench.profiler_overlay import draw_profiler_overlay
from workbench.state import EditorWorldState


def main() raises:
    var history = ProfilerHistory()
    history.record(0, 34000, True, 1100)
    history.record(0, 90000, True, 9000)
    assert_equal(history.count, 1)
    assert_equal(history.gpu_peak, Float32(34))
    assert_equal(history.ui_peak, UInt32(1100))
    for i in range(1, PROFILER_SAMPLES):
        history.record(UInt64(i), 2150, True, UInt32(i))
    history.record(UInt64(PROFILER_SAMPLES), 80000, False, 54)
    assert_equal(history.count, PROFILER_SAMPLES)
    assert_equal(history.gpu_peak, Float32(2.15))
    assert_equal(history.ui_peak, UInt32(PROFILER_SAMPLES - 1))
    assert_equal(history.ui_counts[history.slot(0)], UInt32(1))
    assert_equal(history.gpu_ms[history.slot(PROFILER_SAMPLES - 1)], Float32(-1))
    for i in range(PROFILER_SAMPLES):
        history.record(UInt64(i + PROFILER_SAMPLES + 1), -5, True, 0)
    assert_equal(history.gpu_peak, Float32(-1))
    assert_equal(history.ui_peak, UInt32(0))

    var track = _trk_begin()
    var state = EditorWorldState()
    var mem = _test_alloc_pages(4096 * 64, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(mem))
    var frame = _make_empty_frame()
    var caps = VkCaps(0, 0, 32, 0, 0, 0, 0, 0, 0, 0, 65536)
    var gt = GpuTelemetry.empty()
    gt.total_gpu_us = 5400
    gt.resolve_ui_us = 2500
    gt.telemetry_valid = 1
    frame.gpu_telemetry_ptr = UInt64(Int(Pointer(to=gt)))
    frame.ui_primitive_count = 981
    var full = UiRect(0, 472, 1280, 220)
    ui_begin_frame(state.ui_ctx, 1280, 720, 1, prims, 4096, None, 0, 0)
    draw_profiler_overlay(state, frame, caps, full)
    assert_equal(ui_end_frame(state.ui_ctx), UInt32(0))
    assert_equal(state.profiler_history.count, 0)

    state.profiler_open = 1
    for i in range(5):
        var scale = Float32(1.25) if i >= 2 else Float32(1)
        var rect = full if i == 0 else (UiRect(416, 472, 864, 220) if i == 1 else UiRect(704, 417, 576, 275))
        frame.frame_index = UInt64(i)
        ui_begin_frame(state.ui_ctx, 1280, 720, scale, prims, 4096, None, 0, Float32(i))
        if i >= 2:
            state.ui_ctx.input.mouse_pressed_mask = 2
            state.ui_ctx.input.mouse_x = rect.x + Float32(185 + (i - 2) * 117)
            state.ui_ctx.input.mouse_y = rect.y + 16
        draw_profiler_overlay(state, frame, caps, rect)
        var count = Int(ui_end_frame(state.ui_ctx))
        assert_true(count > 30 and count < 4096)
        assert_equal(state.ui_ctx.clip.depth, 1)
        if i >= 2:
            assert_equal(state.profiler_history.tab, i - 2)
        for k in range(count):
            var p = prims[unsafe_offset=k]
            assert_true((p.flags & UI_FLAG_CLIP_ACTIVE) != 0)
            assert_true(p.clip_x0 >= rect.x and p.clip_x1 <= rect.x1())
            assert_true(p.clip_y0 >= rect.y and p.clip_y1 <= rect.y1())
    assert_equal(state.profiler_history.gpu_peak, Float32(5.4))
    assert_equal(state.profiler_history.ui_peak, UInt32(981))
    frame.gpu_telemetry_ptr = 0
    frame.frame_index += 1
    ui_begin_frame(state.ui_ctx, 1280, 720, 1, prims, 4096, None, 0, 6)
    draw_profiler_overlay(state, frame, caps, full)
    assert_true(ui_end_frame(state.ui_ctx) > 30)
    assert_equal(state.profiler_history.gpu_ms[5], Float32(-1))
    _ = gt.total_gpu_us
    _test_free_pages(mem, 4096 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
