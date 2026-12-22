"""Unit tests for SubsystemMemoryStats and Workbench Profiler HUD memory breakdown."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import GpuTelemetry, VkCaps
from ecs.archetype import INVALID_ENTITY
from ecs.world import ecs_world_destroy
from physics import physics_world_destroy, physics_world_init
from scene.scene_prefabs import PREFAB_AMBER, PREFAB_MONOLITH, scene_spawn_from_prefab
from scene.scene_runtime import scene_world_init
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive, UI_FLAG_CLIP_ACTIVE, UiRect, ui_begin_frame, ui_end_frame
from workbench.profiler_history import SubsystemMemoryStats
from workbench.profiler_overlay import capture_subsystem_memory, draw_profiler_overlay
from workbench.state import EditorWorldState
from workbench.undo import undo_capture_baseline, undo_destroy


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    var frame = _make_empty_frame()
    var caps = VkCaps(0, 0, 32, 0, 0, 0, 0, 0, 0, 0, 65536)

    # 1. Headless / null telemetry + empty EditorWorldState -> safe zero fallback
    var empty_mem = capture_subsystem_memory(state, frame)
    assert_equal(empty_mem.vram_telemetry_valid, False)
    assert_equal(empty_mem.vram_used_bytes, UInt64(0))
    assert_equal(empty_mem.vram_reserved_bytes, UInt64(0))
    assert_equal(empty_mem.vram_active_blocks, UInt32(0))
    assert_equal(empty_mem.vram_active_allocs, UInt32(0))
    assert_almost_equal(empty_mem.vram_used_mib(), Float32(0.0), atol=1e-5)
    assert_almost_equal(empty_mem.vram_reserved_mib(), Float32(0.0), atol=1e-5)
    assert_equal(empty_mem.ecs_entity_count, UInt32(0))
    assert_equal(empty_mem.ecs_archetype_count, UInt32(0))
    assert_equal(empty_mem.ecs_active_slabs, UInt32(0))
    assert_equal(empty_mem.ecs_slab_bytes, UInt64(0))
    assert_equal(empty_mem.ecs_total_bytes, UInt64(0))
    assert_equal(empty_mem.undo_slot_count, UInt32(0))
    assert_equal(empty_mem.undo_reserved_bytes, UInt64(0))
    assert_equal(empty_mem.physics_bytes, UInt64(0))
    assert_equal(empty_mem.audio_bytes, UInt64(0))
    assert_equal(empty_mem.ui_atlas_bytes, UInt64(0))
    assert_equal(empty_mem.total_cpu_bytes, UInt64(0))

    # 2. Live ECS world, Undo snapshot ring, Physics arena, Audio/Skin/UI budgets + mock GpuTelemetry
    assert_equal(scene_world_init(state.ecs, _test_alloc_pages, 0, 1024, _test_free_pages), Int32(0))
    var e0 = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_MONOLITH, INVALID_ENTITY, 0.0, 1.0, 0.0)
    var e1 = scene_spawn_from_prefab(state.ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, INVALID_ENTITY, 2.0, 1.0, 0.0)
    assert_true(e0 != INVALID_ENTITY and e1 != INVALID_ENTITY)
    assert_true(undo_capture_baseline(state.undo, state.ecs, e0, _test_alloc_pages, _test_free_pages))
    assert_equal(physics_world_init(state.physics, _test_alloc_pages, 256), Int32(0))
    state.physics.body_count = 3
    state.audio.arena_base = UInt64(0x1000)
    state.audio.arena_bytes = UInt64(196608)
    state.skin.block_ptr = UInt64(0x2000)
    state.skin.block_bytes = UInt64(32768)
    state.ui_atlas_bytes = UInt64(524288)

    var gt = GpuTelemetry.empty()
    gt.total_gpu_us = 4200.0
    gt.resolve_ui_us = 1800.0
    gt.telemetry_valid = 1
    gt.vram_used_bytes = UInt64(48) * UInt64(1048576)
    gt.vram_reserved_bytes = UInt64(128) * UInt64(1048576)
    gt.vram_active_blocks = 3
    gt.vram_active_allocs = 42
    frame.gpu_telemetry_ptr = UInt64(Int(Pointer(to=gt)))
    frame.ui_primitive_count = 640

    var live_mem = capture_subsystem_memory(state, frame)
    assert_equal(live_mem.vram_telemetry_valid, True)
    assert_equal(live_mem.vram_used_bytes, UInt64(48) * UInt64(1048576))
    assert_equal(live_mem.vram_reserved_bytes, UInt64(128) * UInt64(1048576))
    assert_equal(live_mem.vram_active_blocks, UInt32(3))
    assert_equal(live_mem.vram_active_allocs, UInt32(42))
    assert_almost_equal(live_mem.vram_used_mib(), Float32(48.0), atol=1e-4)
    assert_almost_equal(live_mem.vram_reserved_mib(), Float32(128.0), atol=1e-4)

    assert_equal(live_mem.ecs_entity_count, UInt32(2))
    assert_true(live_mem.ecs_archetype_count >= UInt32(2))
    assert_true(live_mem.ecs_active_slabs >= UInt32(2))
    assert_true(live_mem.ecs_slab_bytes > UInt64(0))
    assert_true(live_mem.ecs_core_bytes > UInt64(0))
    assert_true(live_mem.ecs_total_bytes >= live_mem.ecs_core_bytes + live_mem.ecs_slab_bytes)

    assert_equal(live_mem.undo_slot_count, UInt32(1))
    assert_true(live_mem.undo_used_bytes > UInt64(0))
    assert_true(live_mem.undo_reserved_bytes >= live_mem.undo_used_bytes)

    assert_true(live_mem.physics_bytes > UInt64(0))
    assert_equal(live_mem.physics_bodies, UInt32(3))
    assert_equal(live_mem.audio_bytes, UInt64(196608))
    assert_equal(live_mem.skin_bytes, UInt64(32768))
    assert_equal(live_mem.ui_atlas_bytes, UInt64(524288))

    var expected_cpu = (
        live_mem.ecs_total_bytes
        + live_mem.undo_reserved_bytes
        + live_mem.checkpoint_bytes
        + live_mem.pie_snapshot_bytes
        + live_mem.physics_bytes
        + live_mem.audio_bytes
        + live_mem.skin_bytes
        + live_mem.ui_atlas_bytes
        + live_mem.ui_tree_bytes
    )
    assert_equal(live_mem.total_cpu_bytes, expected_cpu)
    assert_true(live_mem.total_cpu_mib() > Float32(1.0))

    # 3. Render Profiler overlay with populated telemetry & headless null telemetry
    var mem = _test_alloc_pages(4096 * 64, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(mem))
    var rect = UiRect(0, 440, 1280, 260)
    state.profiler_open = 1

    frame.frame_index = 1
    ui_begin_frame(state.ui_ctx, 1280, 720, 1.0, prims, 4096, None, 0, 1.0)
    draw_profiler_overlay(state, frame, caps, rect)
    var count_live = Int(ui_end_frame(state.ui_ctx))
    assert_true(count_live > 40 and count_live < 4096)
    assert_equal(state.profiler_history.vram_peak_bytes, UInt64(48) * UInt64(1048576))
    assert_equal(state.profiler_history.cpu_peak_bytes, expected_cpu)
    assert_equal(state.profiler_history.last_memory.vram_active_allocs, UInt32(42))
    for k in range(count_live):
        var p = prims[unsafe_offset=k]
        assert_true((p.flags & UI_FLAG_CLIP_ACTIVE) != 0)
        assert_true(p.clip_x0 >= rect.x and p.clip_x1 <= rect.x1())
        assert_true(p.clip_y0 >= rect.y and p.clip_y1 <= rect.y1())

    # Switch to null telemetry (headless) and verify safe zero fallback while peak is preserved
    frame.gpu_telemetry_ptr = 0
    frame.frame_index = 2
    ui_begin_frame(state.ui_ctx, 1280, 720, 1.0, prims, 4096, None, 0, 2.0)
    draw_profiler_overlay(state, frame, caps, rect)
    var count_headless = Int(ui_end_frame(state.ui_ctx))
    assert_true(count_headless > 30 and count_headless < 4096)
    assert_equal(state.profiler_history.last_memory.vram_telemetry_valid, False)
    assert_equal(state.profiler_history.last_memory.vram_used_bytes, UInt64(0))
    assert_equal(state.profiler_history.vram_peak_bytes, UInt64(48) * UInt64(1048576))

    _ = gt.total_gpu_us
    state.audio.arena_base = 0
    state.audio.arena_bytes = 0
    state.skin.block_ptr = 0
    state.skin.block_bytes = 0
    physics_world_destroy(state.physics, _test_free_pages)
    undo_destroy(state.undo, _test_free_pages)
    ecs_world_destroy(state.ecs, _test_free_pages)
    _test_free_pages(mem, 4096 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
