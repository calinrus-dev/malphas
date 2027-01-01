"""Track the last saved revision independently of Sanctum's authored values."""

from std.benchmark import keep
from std.pathlib import Path
from std.sys import size_of
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import GlbImport, GlbInstance, HostIoTable
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import pack_render_meta
from ecs.world import ecs_set_typed
from sim_runtime import MeshSwap
from sim_runtime.mesh_assets import _packed_slots
from sim_runtime.replay import ecs_world_state_hash_fnv64
from scene.scene_components import rhi_lookup_scene_comp_ids
from scene.scene_refs import MeshAssetRef, ecs_ensure_mesh_asset_cid
from scene.scene_runtime import scene_step_simulation
from test_core import (
    MOCK_FILE_CAP, _make_empty_frame, _mock_read_file, _mock_write_file,
    _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end,
)
from test_workbench_documents import agent_command, command, expect_document
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_CHECKPOINT_RESTORE, CMD_DELETE, CMD_ERR_WRITES_LOCKED, CMD_FLAG_HAS_X,
    CMD_LOAD_SCENE, CMD_REDO, CMD_SAVE_SCENE, CMD_SET_TRANSFORM,
    CMD_SPAWN, CMD_SRC_AGENT, CMD_SRC_HUMAN, CMD_UNDO,
    EditorCommand, editor_dispatch_command,
)
from workbench.documents import document_dirty
from workbench.editor_ids import EDITOR_ID_INVALID
from workbench.inspector import inspector_read_field_f32
from workbench.live_reload import _swap_history
from workbench.scene_color import COLOR_ALBEDO, scene_color
from workbench.state import EditorWorldState
from workbench.undo import current_revision, record_edit, undo_can_redo, undo_is_top_agent


def test_origin_aware_agent_undo_protects_human_edits() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()

    # 1. Human spawn -> Agent transform -> Agent undo succeeds without touching human spawn
    var h_spawn = EditorCommand.make(CMD_SPAWN, CMD_SRC_HUMAN)
    var sr = editor_dispatch_command(state, frame, h_spawn, _test_alloc_pages, _test_free_pages)
    assert_true(sr.ok)
    var eid = sr.entity_id
    var alive_after_human = state.ecs.entity_count()
    var a_move = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_AGENT)
    a_move.entity_id = eid; a_move.flags = CMD_FLAG_HAS_X; a_move.f0 = Float32(4.0)
    assert_true(editor_dispatch_command(state, frame, a_move, _test_alloc_pages, _test_free_pages).ok)
    assert_true(undo_is_top_agent(state.undo))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_AGENT), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), alive_after_human)

    # 2. Agent spawn -> Human transform -> Agent undo blocked & pre-agent restore blocked
    var a_spawn = EditorCommand.make(CMD_SPAWN, CMD_SRC_AGENT)
    var ar = editor_dispatch_command(state, frame, a_spawn, _test_alloc_pages, _test_free_pages)
    assert_true(ar.ok)
    var h_move = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
    h_move.entity_id = ar.entity_id; h_move.flags = CMD_FLAG_HAS_X; h_move.f0 = Float32(9.0); h_move.merge_key = 42
    assert_true(editor_dispatch_command(state, frame, h_move, _test_alloc_pages, _test_free_pages).ok)
    assert_true(not undo_is_top_agent(state.undo))
    var a_undo_blk = editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_AGENT), _test_alloc_pages, _test_free_pages)
    assert_true(not a_undo_blk.ok and a_undo_blk.err_code == CMD_ERR_WRITES_LOCKED)
    var a_cp_blk = EditorCommand.make(CMD_CHECKPOINT_RESTORE, CMD_SRC_AGENT); a_cp_blk.arg0 = 0
    var cp_res = editor_dispatch_command(state, frame, a_cp_blk, _test_alloc_pages, _test_free_pages)
    assert_true(not cp_res.ok and cp_res.err_code == CMD_ERR_WRITES_LOCKED)

    # 3. Cross-origin merge_key must NOT coalesce human + agent entries
    var count_before_agent_merge = state.undo.count
    var a_move2 = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_AGENT)
    a_move2.entity_id = ar.entity_id; a_move2.flags = CMD_FLAG_HAS_X; a_move2.f0 = Float32(12.0); a_move2.merge_key = 42
    assert_true(editor_dispatch_command(state, frame, a_move2, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.undo.count, count_before_agent_merge + 1)

    # 4. Human undo still navigates cleanly across origins
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)


def test_undo_keeps_the_edited_object_selected() raises:
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var ids = Array[UInt64, 2](fill=INVALID_ENTITY)
    for i in range(2):
        ids[i] = editor_dispatch_command(state, frame, EditorCommand.make(CMD_SPAWN), _test_alloc_pages, _test_free_pages).entity_id
    for i in range(2):
        var move = EditorCommand.make(CMD_SET_TRANSFORM)
        move.entity_id = ids[i]; move.flags = CMD_FLAG_HAS_X; move.f0 = Float32(3.0)
        state.selected_entity_id = ids[i]
        assert_true(editor_dispatch_command(state, frame, move, _test_alloc_pages, _test_free_pages).ok)
    assert_true(command(state, frame, CMD_UNDO))
    assert_equal(state.selected_entity_id, ids[1])
    assert_true(command(state, frame, CMD_DELETE) and command(state, frame, CMD_UNDO))
    assert_equal(state.selected_entity_id, ids[0])
    editor_world_destroy(state, _test_free_pages)


def test_monotonic_editor_id_never_recycled_and_excluded_from_state_hash() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()

    var sp_a = editor_dispatch_command(
        state, frame, EditorCommand.make(CMD_SPAWN, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages
    )
    assert_true(sp_a.ok)
    var eid_a = sp_a.entity_id
    var ed_a = state.editor_ids.get(state.ecs, eid_a)
    assert_true(ed_a >= 1)

    var h_before = ecs_world_state_hash_fnv64(state.ecs)
    state.editor_ids.reconcile(state.ecs)
    assert_equal(ecs_world_state_hash_fnv64(state.ecs), h_before)
    assert_equal(state.editor_ids.get(state.ecs, eid_a), ed_a)

    var del_a = EditorCommand.make(CMD_DELETE, CMD_SRC_HUMAN)
    del_a.entity_id = eid_a
    assert_true(editor_dispatch_command(state, frame, del_a, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.editor_ids.get(state.ecs, eid_a), EDITOR_ID_INVALID)

    var sp_b = editor_dispatch_command(
        state, frame, EditorCommand.make(CMD_SPAWN, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages
    )
    assert_true(sp_b.ok)
    var eid_b = sp_b.entity_id
    var ed_b = state.editor_ids.get(state.ecs, eid_b)
    assert_true(ed_b > ed_a)
    assert_equal(entity_index(eid_b), entity_index(eid_a))
    assert_equal(state.editor_ids.get(state.ecs, eid_a), EDITOR_ID_INVALID)

    var next_before_undo = state.editor_ids.next_id
    var h_before_undo = ecs_world_state_hash_fnv64(state.ecs)
    assert_equal(state.editor_ids.get(state.ecs, eid_b), ed_b)
    assert_equal(ecs_world_state_hash_fnv64(state.ecs), h_before_undo)

    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)
    assert_true(state.editor_ids.next_id >= next_before_undo)
    assert_true(state.editor_ids.get(state.ecs, eid_a) >= 1)

    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)


def test_a_resized_glb_marks_every_scene_that_shares_it_as_unsaved() raises:
    var track = _trk_begin()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    var asset = MeshAssetRef.empty()
    var path = StaticString("assets/a.glb").as_bytes()
    for i in range(len(path)): asset.path[i] = path[i]
    asset.material = 11
    var objects = List[GlbInstance]()
    for size in [Float32(1), Float32(1), Float32(3)]:  # The last version, one of the same size and a larger one
        objects.append(GlbInstance(
            StaticTuple[Float32, 3](fill=0), size, StaticTuple[Float32, 4](fill=1), StaticTuple[Float32, 3](fill=0), 1, 1, 0, 0, 0,
            0, 0, 0, 0,
        ))
    var old = GlbImport.empty()
    old.instances_ptr = UInt64(Int(objects.unsafe_ptr()))
    old.instance_count = 1; old.mesh_count = 1; old.first_mesh_id = 5; old.first_material_id = 11
    var keys: List[UInt64] = [7]
    var key = keys.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for from_a in [False, True]:  # The file changes with B open and A behind it, or with A open and B on the Redo side.
        var state = EditorWorldState()
        assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
        var frame = _make_empty_frame()
        frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
        track[unsafe_offset=4] = 0  # No scene on disk yet

        # Scene C has no object of the file. Scene A adds one that shows its mesh 5, and scene B opens with the same object.
        assert_true(command(state, frame, CMD_SAVE_SCENE) and command(state, frame, CMD_LOAD_SCENE))
        var eid = editor_dispatch_command(state, frame, EditorCommand.make(CMD_SPAWN), _test_alloc_pages, _test_free_pages).entity_id
        var slots = _packed_slots(state.ecs, Int(entity_index(eid)))
        assert_true(Bool(slots))
        slots.value()[] = pack_render_meta(11, 5)
        var cid = ecs_ensure_mesh_asset_cid(state.ecs, _test_alloc_pages, _test_free_pages)
        assert_true(ecs_set_typed(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, eid, cid, asset))
        assert_true(record_edit(state, eid, _test_alloc_pages, _test_free_pages))
        assert_true(command(state, frame, CMD_SAVE_SCENE) and command(state, frame, CMD_LOAD_SCENE))
        if from_a: assert_true(command(state, frame, CMD_UNDO))

        for version in range(1, 3):
            var resized = version == 2
            var file = old
            file.instances_ptr += UInt64(version * size_of[GlbInstance]())
            var swap = MeshSwap(
                asset, old, file, Span(unsafe_ptr=key, length=1), Span[UInt64, MutUntrackedOrigin](), key.unsafe_bitcast[NoneType](), 8,
                True, False, False,
            )
            assert_true(_swap_history(
                state.undo, state.checkpoints, state.document, state.ecs, swap, _test_alloc_pages, _test_free_pages))
            assert_equal(document_dirty(state), resized)
            assert_true(command(state, frame, CMD_REDO if from_a else CMD_UNDO))
            assert_equal(document_dirty(state), resized)
            assert_true(command(state, frame, CMD_UNDO if from_a else CMD_REDO))
        if not from_a: assert_true(command(state, frame, CMD_UNDO))
        for _ in range(3): assert_true(command(state, frame, CMD_UNDO))  # The object, its spawn and Open lead back to C.
        assert_true(not document_dirty(state))
        for _ in range(3): assert_true(command(state, frame, CMD_REDO))
        assert_true(document_dirty(state))
        assert_true(command(state, frame, CMD_SAVE_SCENE) and not document_dirty(state))
        assert_true(command(state, frame, CMD_REDO) and document_dirty(state))  # B has not been saved.
        editor_world_destroy(state, _test_free_pages)

    keep(len(objects) + len(keys)); keep(io)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var saved = Path("examples/scenes/sanctum.mscene").read_bytes()
    var data = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(track) + 64)
    assert_true(UInt64(len(saved)) <= MOCK_FILE_CAP)
    track[unsafe_offset=4] = UInt64(len(saved))
    for j in range(len(saved)):
        data[unsafe_offset=j] = saved[j]
    assert_true(command(state, frame, CMD_LOAD_SCENE))
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    var sphere = make_entity_id(21, state.ecs.raw().generation_of(21))
    var light = make_entity_id(22, state.ecs.raw().generation_of(22))
    var revisions = Array[UInt64, 3](fill=0)
    var reopened = EditorWorldState()
    var steps = [0, 1, 2, 1, 0, 1, 2]
    for i in range(len(steps)):
        var step = steps[i]
        if i == 1:
            assert_true(agent_command(state, frame, '{"tool":"set_color","entity_id":21,"target":"albedo","hex":"#800AFF"}'))
        elif i == 2:
            assert_true(agent_command(state, frame, '{"tool":"set_light","entity_id":22,"field":"intensity","value":35.5}'))
        elif i > 2:
            assert_true(command(state, frame, CMD_UNDO if i <= 4 else CMD_REDO))
        var intensity: Float32 = 0
        assert_true(inspector_read_field_f32(state.ecs, light, ids.light_cid, 4, intensity))
        assert_equal(intensity, Float32(35.5) if step == 2 else Float32(15))
        assert_equal(scene_color(state.ecs, sphere, ids, COLOR_ALBEDO), UInt32(0xF7CE76FF) if step == 0 else UInt32(0x800AFFFF))
        if i < 3:
            revisions[step] = current_revision(state.undo)
        assert_equal(current_revision(state.undo), revisions[step])
        assert_equal(document_dirty(state), i > 0)
        if i > 0:
            expect_document(state, frame, "scene.mscene*")
        _ = scene_step_simulation(state.ecs, 0, 1, None, False)
        var epoch = state.ecs.epoch() if i > 0 else state.document.saved_epoch
        assert_true(command(state, frame, CMD_SAVE_SCENE))
        assert_true(not document_dirty(state))
        assert_equal(state.document.saved, revisions[step])
        assert_equal(state.document.saved_epoch, epoch)
        if i == 0:  # The example has no field table yet.
            saved.resize(Int(track[unsafe_offset=4]), 0)
        assert_equal(track[unsafe_offset=4], UInt64(len(saved)))
        for j in range(len(saved)):
            saved[j] = data[unsafe_offset=j]
        assert_equal(editor_world_init(reopened, _test_alloc_pages, _test_free_pages), Int32(0))
        assert_true(command(reopened, frame, CMD_LOAD_SCENE) and not document_dirty(reopened))
        assert_true(command(reopened, frame, CMD_SAVE_SCENE))
        assert_equal(track[unsafe_offset=4], UInt64(len(saved)))
        for j in range(len(saved)):
            assert_equal(data[unsafe_offset=j], saved[j])
        editor_world_destroy(reopened, _test_free_pages)

    # Returning to the latest save must restore its exact bytes after idle ticks.
    assert_true(command(state, frame, CMD_UNDO) and document_dirty(state))
    assert_true(command(state, frame, CMD_REDO) and not document_dirty(state))
    for _ in range(2):
        _ = scene_step_simulation(state.ecs, 0, 1, None, False)
    assert_true(command(state, frame, CMD_SAVE_SCENE))
    assert_equal(track[unsafe_offset=4], UInt64(len(saved)))
    for j in range(len(saved)):
        assert_equal(data[unsafe_offset=j], saved[j])
    assert_true(command(state, frame, CMD_UNDO) and undo_can_redo(state.undo))
    assert_true(agent_command(state, frame, '{"tool":"set_light","entity_id":22,"field":"intensity","value":32}'))
    assert_true(document_dirty(state) and not undo_can_redo(state.undo))
    assert_true(not command(state, frame, CMD_REDO))
    editor_world_destroy(state, _test_free_pages)
    assert_equal(track[], track[unsafe_offset=1])
    _ = io.audio_table_ptr
    _trk_end(track)
    test_origin_aware_agent_undo_protects_human_edits()
    test_undo_keeps_the_edited_object_selected()
    test_monotonic_editor_id_never_recycled_and_excluded_from_state_hash()
    test_a_resized_glb_marks_every_scene_that_shares_it_as_unsaved()
