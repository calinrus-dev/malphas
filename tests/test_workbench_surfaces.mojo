"""Validate independent surface and coverage edits through the command bus."""

from std.memory import OpaquePointer
from std.testing import assert_equal, assert_true
from abi.host import FrameState, HostIoTable, HostRenderTable
from workbench.play_session import scene_load_default
from workbench.ai_bridge import ai_execute_tool_json
from anim_runtime.skin_runtime import skin_runtime_release, skin_runtime_sync
from ecs.archetype import entity_index
from ecs.world import ecs_set_typed
from scene.scene_components import (
    MaterialCoverage, SurfaceDraw, SURFACE_DRAW_OFFSET, PRIM_CUBE, PbrMaterial, SURFACE_BYTES, SURFACE_MASK_BYTES,
    PRIM_POINT_LIGHT, PRIM_SPHERE, SceneAnimator, rhi_lookup_scene_comp_ids,
)
from scene.scene_runtime import scene_step_simulation
from sim_runtime import sim_sync_skins
from renderer.planner import rhi_keep_poses, rhi_sync_frame_inputs
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages,
    _test_free_pages, _trk_begin, _trk_end,
)
from test_skin_runtime import (
    OFF_TAKES, STATE_BYTES, _make_frame, _make_mock_state, _test_free, _u32p, mock_describe, mock_import_glb, mock_set_instances,
    mock_set_morph_weights, mock_set_palette,
)
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_ATTACH_SCENE_COMP, CMD_SET_MATERIAL_PREVIEW, CMD_SET_SCENE_CHOICE, CMD_SAVE_SCENE, CMD_LOAD_SCENE,
    CMD_NEW_SCENE, CMD_DELETE, CMD_SPAWN,
    CMD_SET_FIELD_F32, CMD_RESET_PROPERTIES, CMD_SPAWN_PRIMITIVE, CMD_SRC_HUMAN, CMD_SRC_AGENT, CMD_UNDO, CMD_REDO,
    EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState


def check_draw_slots(mut frame: FrameState, draws: Pointer[SurfaceDraw, ImmAnyOrigin]) raises:
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    def run(mut state: EditorWorldState, mut f: FrameState, cmd: EditorCommand) raises:
        assert_true(editor_dispatch_command(state, f, cmd, _test_alloc_pages, _test_free_pages).ok)

    run(s, frame, EditorCommand.make(CMD_NEW_SCENE))
    var spawn = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    spawn.arg0 = PRIM_CUBE
    run(s, frame, spawn)
    var remove = EditorCommand.make(CMD_DELETE)
    remove.entity_id = s.selected_entity_id
    spawn.arg0 = PRIM_POINT_LIGHT
    run(s, frame, spawn)
    # Prefabs without a material override need the same lookup as authored primitives.
    for _ in range(64):
        run(s, frame, EditorCommand.make(CMD_SPAWN))
    spawn.arg0 = PRIM_SPHERE
    run(s, frame, spawn)
    assert_equal(Int(entity_index(s.selected_entity_id)), 68)
    rhi_sync_frame_inputs(s.ecs, frame)
    assert_equal(draws[].slot, UInt32(66))
    for idx in range(4, 69):
        assert_equal(draws[unsafe_offset=idx].slot, UInt32(idx - 3))
    run(s, frame, remove)
    rhi_sync_frame_inputs(s.ecs, frame)
    assert_equal(draws[].slot, UInt32(65))
    assert_equal(draws[unsafe_offset=68].slot, UInt32(0))
    run(s, frame, EditorCommand.make(CMD_UNDO))
    rhi_sync_frame_inputs(s.ecs, frame)
    assert_equal(draws[unsafe_offset=68].slot, UInt32(65))
    editor_world_destroy(s, _test_free_pages)


def check_posed_instance(mut frame: FrameState, draws: Pointer[SurfaceDraw, ImmAnyOrigin]) raises:
    """The surface of an entity with its own pose names the mesh of the slot, whose indices the translucent pass needs."""
    var mock = _make_mock_state()
    _u32p(mock, OFF_TAKES)[] = 1
    var tbl = 0
    var io = 0
    var skin_frame = _make_frame(mock, tbl, io)
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(skin_runtime_sync(s.skin, skin_frame, _test_alloc_pages, _test_free_pages), 1)
    assert_true(editor_dispatch_command(s, frame, EditorCommand.make(CMD_NEW_SCENE), _test_alloc_pages, _test_free_pages).ok)
    var glass = MaterialCoverage(2, 1.0, 0.5, 0.0)
    var bars = List[UInt64]()
    for _ in range(2):
        var spawn = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
        spawn.arg0 = PRIM_CUBE
        assert_true(editor_dispatch_command(s, frame, spawn, _test_alloc_pages, _test_free_pages).ok)
        bars.append(s.selected_entity_id)
        var cids = rhi_lookup_scene_comp_ids(s.ecs)
        assert_true(ecs_set_typed(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, bars[len(bars) - 1], cids.animator_cid, SceneAnimator.default(0)))
        assert_true(ecs_set_typed(
            s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, bars[len(bars) - 1], cids.coverage_cid, glass))
    sim_sync_skins(s.ecs, s.skin, s.clock.blend, take_triggers=False)
    _ = scene_step_simulation(s.ecs, 0.0, 1, None, False)
    rhi_keep_poses(s.ecs, s.clock.blend)
    rhi_sync_frame_inputs(s.ecs, frame)
    for i in range(2):
        var index = Int(entity_index(bars[i]))
        assert_equal(s.clock.blend.entries.value()[unsafe_offset=index].after.mesh_asset_id, UInt32(1984) if i == 0 else UInt32(0))
        assert_equal((draws[unsafe_offset=index].mesh, draws[unsafe_offset=index].flags), (UInt32(0), glass.packed()))
    skin_runtime_release(s.skin, skin_frame, _test_free_pages)
    editor_world_destroy(s, _test_free_pages)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io), 48)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var buffer = _test_alloc_pages(UInt64(SURFACE_BYTES), 64).value()
    var camera = _test_alloc_pages(128 + 1024 * 64, 64).value()
    var table = HostRenderTable(
        buffer, mock_set_instances, mock_describe, mock_set_palette, 0,
        mock_set_morph_weights, UInt64(Int(buffer)), mock_import_glb,
    )
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, UInt64(Int(Pointer(to=table))), 0)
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
    var cid = UInt32(rhi_lookup_scene_comp_ids(state.ecs).material_cid)
    var fields = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(dst) + i * 48)
    var edit_field = EditorCommand.make(CMD_SET_FIELD_F32, CMD_SRC_AGENT)
    edit_field.entity_id = first
    edit_field.arg0 = cid
    for field in range(12):
        var old = fields[unsafe_offset=field]
        edit_field.arg1 = UInt32(field)
        var cursor = state.undo.cursor
        for rejected in [Float32(-0.25), Float32(100001) if field == 9 or field == 11 else Float32(1.1)]:
            edit_field.f0 = rejected
            assert_true(not editor_dispatch_command(state, frame, edit_field, _test_alloc_pages, _test_free_pages).ok)
            assert_equal(state.undo.cursor, cursor)
        edit_field.f0 = Float32(5) if field == 9 or field == 11 else Float32(0.375)
        for action in [CMD_SET_FIELD_F32, CMD_UNDO, CMD_REDO]:
            var cmd = edit_field if action == CMD_SET_FIELD_F32 else EditorCommand.make(action)
            assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
            rhi_sync_frame_inputs(state.ecs, frame)
            assert_equal(fields[unsafe_offset=field], old if action == CMD_UNDO else edit_field.f0)
    var reset = EditorCommand.make(CMD_RESET_PROPERTIES)
    reset.entity_id = first
    reset.arg0 = cid
    assert_true(editor_dispatch_command(state, frame, reset, _test_alloc_pages, _test_free_pages).ok)
    rhi_sync_frame_inputs(state.ecs, frame)
    var defaults = PbrMaterial.default_dielectric()
    for field in range(12):
        assert_equal(fields[unsafe_offset=field], Pointer(to=defaults).unsafe_bitcast[Float32]()[unsafe_offset=field])
    var draws = Pointer[SurfaceDraw, ImmAnyOrigin](unsafe_from_address=Int(buffer) + SURFACE_DRAW_OFFSET)
    var attach = EditorCommand.make(CMD_ATTACH_SCENE_COMP)
    attach.entity_id = first
    attach.arg0 = 6
    assert_true(editor_dispatch_command(state, frame, attach, _test_alloc_pages, _test_free_pages).ok)
    assert_true(not editor_dispatch_command(state, frame, attach, _test_alloc_pages, _test_free_pages).ok)
    var coverage = UInt32(rhi_lookup_scene_comp_ids(state.ecs).coverage_cid)
    var choice = EditorCommand.make(CMD_SET_SCENE_CHOICE, CMD_SRC_AGENT)
    choice.entity_id = first
    choice.arg0 = coverage
    choice.flags = 3
    assert_true(not editor_dispatch_command(state, frame, choice, _test_alloc_pages, _test_free_pages).ok)
    edit_field.arg0 = coverage
    for field in range(1, 4):
        edit_field.arg1 = UInt32(field)
        edit_field.f0 = 1.01
        assert_true(not editor_dispatch_command(state, frame, edit_field, _test_alloc_pages, _test_free_pages).ok)
        edit_field.f0 = Float32(field) * 0.125
        assert_true(editor_dispatch_command(state, frame, edit_field, _test_alloc_pages, _test_free_pages).ok)
    var expected = MaterialCoverage(0, 0.125, 0.25, 0.375)
    for mode in [1, 2, 0]:
        var previous = expected.packed()
        expected.alpha_mode = UInt32(mode)
        choice.flags = UInt8(mode)
        for action in [CMD_SET_SCENE_CHOICE, CMD_UNDO, CMD_REDO]:
            var cmd = choice if action == CMD_SET_SCENE_CHOICE else EditorCommand.make(action)
            assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
            rhi_sync_frame_inputs(state.ecs, frame)
            assert_equal(draws[unsafe_offset=i].flags, previous if action == CMD_UNDO else expected.packed())
            assert_equal(draws[unsafe_offset=j].flags, UInt32(0))
    reset.arg0 = coverage
    for action in [CMD_SAVE_SCENE, CMD_RESET_PROPERTIES, CMD_LOAD_SCENE]:
        var cmd = reset if action == CMD_RESET_PROPERTIES else EditorCommand.make(action)
        if action == CMD_LOAD_SCENE:
            # The command keeps the unsaved reset. Exercise the restore itself.
            assert_true(not editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
            assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
        else:
            assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)
        rhi_sync_frame_inputs(state.ecs, frame)
        assert_equal(draws[unsafe_offset=i].flags, MaterialCoverage.opaque().packed() if action == CMD_RESET_PROPERTIES else UInt32(0x60204041))
        assert_equal(draws[unsafe_offset=j].flags, UInt32(0))
    def tool(mut s: EditorWorldState, mut f: FrameState, text: String) -> Bool:
        var bytes = text.as_bytes()
        var result = Array[UInt8, 256](fill=0)
        var ok = ai_execute_tool_json(s, f, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())),
            len(bytes), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(result.unsafe_ptr())), 255,
            _test_alloc_pages, _test_free_pages)
        _ = result.unsafe_ptr()
        return ok == 1

    state.selected_entity_id = second
    assert_true(tool(state, frame, String('{"tool":"add_coverage"}')))
    assert_true(not tool(state, frame, String('{"tool":"set_coverage","field":"mode","value":"blur"}')))
    assert_true(tool(state, frame, String('{"tool":"set_coverage","field":"mode","value":"blend"}')))
    assert_true(tool(state, frame, String('{"tool":"set_coverage","field":"transmission","value":0.5}')))
    rhi_sync_frame_inputs(state.ecs, frame)
    assert_equal(draws[unsafe_offset=i].flags, UInt32(0x60204041))
    assert_equal(draws[unsafe_offset=j].flags, UInt32(0x80FF8051))
    var serial = state.undo.serial
    for mode in range(4):
        var preview = EditorCommand.make(CMD_SET_MATERIAL_PREVIEW)
        preview.arg0 = UInt32(mode)
        assert_true(editor_dispatch_command(state, frame, preview, _test_alloc_pages, _test_free_pages).ok)
        assert_equal(state.material_preview, UInt32(mode))
    assert_true(not tool(state, frame, String('{"tool":"set_material_preview","mode":4}')))
    assert_equal(state.material_preview, UInt32(3))
    assert_true(tool(state, frame, String('{"tool":"set_material_preview","mode":0}')))
    assert_equal(state.material_preview, UInt32(0))
    assert_equal(state.undo.serial, serial)
    check_draw_slots(frame, draws)
    check_posed_instance(frame, draws)
    table.surface_ptr = 0
    mask[unsafe_offset=i // 32] = 0
    rhi_sync_frame_inputs(state.ecs, frame)
    assert_equal(mask[unsafe_offset=i // 32], UInt32(0))
    _ = table.surface_ptr
    _ = io.render_table_ptr
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(camera, 128 + 1024 * 64)
    _test_free_pages(buffer, UInt64(SURFACE_BYTES))
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
