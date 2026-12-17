"""The same linear tint reaches the per-frame upload from both command sources."""

from std.testing import assert_equal, assert_true
from abi.host import HostIoTable, HostRenderTable
from ecs.archetype import entity_index
from scene.scene_components import (
    PRIM_CUBE, PbrMaterial, SURFACE_BYTES, SURFACE_MASK_BYTES,
    rhi_lookup_scene_comp_ids,
)
from renderer.planner import rhi_sync_frame_inputs
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages,
    _test_free_pages, _trk_begin, _trk_end,
)
from test_skin_runtime import mock_slot_count, mock_describe, mock_set_palette, mock_set_morph_weights
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_SET_FIELD_F32, CMD_SPAWN_PRIMITIVE, CMD_SRC_HUMAN, CMD_SRC_AGENT, CMD_UNDO, CMD_REDO,
    EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var buffer = _test_alloc_pages(UInt64(SURFACE_BYTES), 64).value()
    var camera = _test_alloc_pages(128 + 1024 * 64, 64).value()
    var table = HostRenderTable(
        buffer, mock_slot_count, mock_describe, mock_set_palette, 0,
        mock_set_morph_weights, UInt64(Int(buffer)), UInt64(SURFACE_BYTES),
    )
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, UInt64(Int(Pointer(to=table))))
    frame.camera_gpu_ptr = UInt64(Int(camera))
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var mask = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buffer))
    var dst = Pointer[PbrMaterial, MutUntrackedOrigin](unsafe_from_address=Int(buffer) + SURFACE_MASK_BYTES)
    var create = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    create.arg0 = PRIM_CUBE
    assert_true(editor_dispatch_command(state, frame, create, _test_alloc_pages, _test_free_pages).ok)
    var first = state.selected_entity_id
    assert_true(editor_dispatch_command(state, frame, create, _test_alloc_pages, _test_free_pages).ok)
    var second = state.selected_entity_id
    var i = Int(entity_index(first))
    var j = Int(entity_index(second))
    for src in [CMD_SRC_HUMAN, CMD_SRC_AGENT]:
        var edit = EditorCommand.make(CMD_SET_FIELD_F32, src)
        edit.entity_id = first
        edit.arg0 = UInt32(rhi_lookup_scene_comp_ids(state.ecs).material_cid)
        edit.f0 = 0.125 if src == CMD_SRC_HUMAN else 0.625
        var prev: Float32 = 0.78 if src == CMD_SRC_HUMAN else 0.125
        for action in [CMD_SET_FIELD_F32, CMD_UNDO, CMD_REDO]:
            var cmd = edit if action == CMD_SET_FIELD_F32 else EditorCommand.make(action)
            assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
            mask[unsafe_offset=i // 32] = 0
            rhi_sync_frame_inputs(state.ecs, frame)
            for idx in [i, j]:
                assert_true((mask[unsafe_offset=idx // 32] & (UInt32(1) << UInt32(idx % 32))) != 0)
            assert_equal(dst[unsafe_offset=i].albedo_r, prev if action == CMD_UNDO else edit.f0)
            assert_equal(dst[unsafe_offset=j].albedo_r, Float32(0.78))
    table.surface_bytes -= 1
    mask[unsafe_offset=i // 32] = 0
    rhi_sync_frame_inputs(state.ecs, frame)
    assert_equal(mask[unsafe_offset=i // 32], UInt32(0))
    _ = table.surface_bytes
    _ = io.render_table_ptr
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(camera, 128 + 1024 * 64)
    _test_free_pages(buffer, UInt64(SURFACE_BYTES))
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
