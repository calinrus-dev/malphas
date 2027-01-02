from std.benchmark import keep
from std.memory import OpaquePointer
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable, HostRenderTable
from anim_runtime.skin_runtime import skin_runtime_rewind
from audio import audio_reset_playback
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.query import sincos_tile
from ecs.registry import MAX_COMPONENTS, STORAGE_TAG_ZERO, CompMask256
from ecs.slab import (
    COMP_TRANSFORM, COMP_WORLD, COMP_HIERARCHY,
)
from ecs.world import ecs_mark_all_sim_dirty, ecs_propagate_waves, ecs_spawn_archetype, ecs_world_snapshot_save
from ecs.world_memory import free_pages
from ecs.world_migrate import ecs_copy_registrations
from ecs.world_storage import ecs_find_component_by_hash
from scene.scene_runtime import scene_world_init
from scene.scene_state import (
    scene_root, scene_set_camera, scene_set_root, scene_set_sim_running, scene_state_get,
)
from math.vec import TileF32
from physics import (
    BODY_FLAG_ALIVE,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_SLEEPING,
    BODY_FLAG_TRIGGER,
    physics_world_destroy,
)
from renderer.planner import project_world_to_screen
from sim_runtime import (
    LogText, SessionTape, TapeMode, component_note, make_third_person_input_map, scene_name, scene_note, sim_build_physics, sim_enter_scene, sim_load_mesh_assets,
    sim_release_voxels, sim_unbind_project_components, sim_world_destroy,
)
from sim_runtime.mesh_assets import MESHES_OUT_OF_MEMORY, MeshAssetLoad
from sim_runtime.project_runtime import SIM_MAX_SNAP_BYTES
from sim_runtime.replay import sim_state_hash
from sim_runtime.scene_ids import SCENE_SCHEMA_BYTES, migrate_scene, scene_schema_table, sim_next_note
from ui.ui import UiRect, rgba8, ui_line_2d
from vfs.vfs import (
    MSCENE_ENV_SKY_ENABLED,
    MSCENE_MAX_SCHEMAS,
    MSCENE_MAX_TABLE_BYTES, mscene_open_overrides_span,
    MSCENE_SIRIUS_GUIDING,
    MSCENE_SIRIUS_SHOW_LOBES,
    MsceneCamera,
    MsceneOverrideTable,
    MsceneSchemaEntry,
    MsceneView,
    VFS_ERR_ALLOC,
    VFS_ERR_CORRUPT,
    VFS_ERR_DUPLICATE,
    VFS_ERR_MAGIC,
    VFS_ERR_NULL,
    VFS_ERR_OVERFLOW,
    VFS_OK,
    mscene_load_io,
    mscene_load_overrides_span,
    mscene_required_size,
    mscene_save_io,
)
from workbench.command_types import CMD_LOAD_SCENE
from workbench.mesh_sources import rebind_scene_meshes
from workbench.project import ProjectSpec, launched_project_io, read_project
from workbench.state import (
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    EDITOR_MODE_PLAY,
    LOG_ERR,
    LOG_INFO,
    LOG_WARN,
    PIE_DEFAULT_SNAP_BYTES,
    WORKBENCH_MAX_OVERRIDE_BYTES,
    EditorWorldState, SceneDocument, SceneOverrideBuffer,
    editor_overrides_clear,
    editor_log,
    editor_overrides_span,
    editor_set_status,
)
from workbench.hierarchy_move import tree_parent
from workbench.undo import page_span, stage_snapshot, current_revision, undo_push, undo_seal_coalesce
from workbench.state_fmt import LabelText, text_ptr, text_span


def log_kept(mut state: EditorWorldState, at_load: Bool):
    while True:
        var warns = True; var note = sim_next_note(state.ecs, at_load, warns)
        if not note: return
        editor_log(state, LOG_WARN if warns else LOG_INFO, note.value().view())


def scene_file(state: EditorWorldState) -> LabelText[40]:
    """Name of the open scene in the folder of its project."""
    var file = LabelText[40]()
    if state.document.name_len == 0:
        file.text("scene")
    else:
        file.text(text_span(state.document.name, Int(state.document.name_len)))
    file.text(".mscene")
    return file^


def scene_path(state: EditorWorldState) -> Array[UInt8, 40]:
    return scene_file(state).bytes.copy()


def pie_destroy(mut state: EditorWorldState, free_fn: FreePagesFn):
    physics_world_destroy(state.physics, free_fn)
    free_pages(free_fn, state.pie_snapshot_ptr, state.pie_snapshot_cap)
    state.pie_snapshot_ptr = 0
    state.pie_snapshot_cap = 0
    state.hud_buffer.release(free_fn)
    state.tape.release(free_fn)
    state.pie_authored.destroy_in_place()


def _pie_populate_physics(
    mut state: EditorWorldState, mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, host: Optional[HostRenderTable],
) -> Bool:
    physics_world_destroy(state.physics, free_fn)
    if state.pie_physics_enabled == 0:
        return True
    return sim_build_physics(state.physics, world, alloc_fn, free_fn, host)


def pie_draw_physics_debug_wireframe(mut state: EditorWorldState, vp: UiRect):
    """Projects live SoA physics AABB colliders onto the 3D viewport during Play-in-Editor."""
    if state.mode == EDITOR_MODE_EDIT or state.physics.storage_ptr == 0 or vp.w <= 4.0 or vp.h <= 4.0:
        return
    var wfl = state.physics.u32_col(state.physics.off_flags)
    var min_x = state.physics.f32_col(state.physics.off_min_x)
    var min_y = state.physics.f32_col(state.physics.off_min_y)
    var min_z = state.physics.f32_col(state.physics.off_min_z)
    var max_x = state.physics.f32_col(state.physics.off_max_x)
    var max_y = state.physics.f32_col(state.physics.off_max_y)
    var max_z = state.physics.f32_col(state.physics.off_max_z)
    state.ui_ctx.clip.push(vp)
    var lim = min(state.physics.high_water, 96)
    for idx in range(lim):
        var flg = wfl[unsafe_offset=idx]
        if (flg & BODY_FLAG_ALIVE) == 0:
            continue
        var x0 = min_x[unsafe_offset=idx]; var y0 = min_y[unsafe_offset=idx]; var z0 = min_z[unsafe_offset=idx]
        var x1 = max_x[unsafe_offset=idx]; var y1 = max_y[unsafe_offset=idx]; var z1 = max_z[unsafe_offset=idx]
        if (x1 - x0) > Float32(100.0):
            continue
        var col = rgba8(16, 185, 129, 200)
        if (flg & BODY_FLAG_TRIGGER) != 0:
            col = rgba8(245, 158, 11, 210)
        elif (flg & BODY_FLAG_DYNAMIC) == 0:
            col = rgba8(56, 189, 248, 160)
        elif (flg & BODY_FLAG_SLEEPING) != 0:
            col = rgba8(148, 163, 184, 150)
        var b0 = project_world_to_screen(state.last_cam, x0, y0, z0, vp.x, vp.y, vp.w, vp.h)
        var b1 = project_world_to_screen(state.last_cam, x1, y0, z0, vp.x, vp.y, vp.w, vp.h)
        var b2 = project_world_to_screen(state.last_cam, x1, y0, z1, vp.x, vp.y, vp.w, vp.h)
        var b3 = project_world_to_screen(state.last_cam, x0, y0, z1, vp.x, vp.y, vp.w, vp.h)
        var t0 = project_world_to_screen(state.last_cam, x0, y1, z0, vp.x, vp.y, vp.w, vp.h)
        var t1 = project_world_to_screen(state.last_cam, x1, y1, z0, vp.x, vp.y, vp.w, vp.h)
        var t2 = project_world_to_screen(state.last_cam, x1, y1, z1, vp.x, vp.y, vp.w, vp.h)
        var t3 = project_world_to_screen(state.last_cam, x0, y1, z1, vp.x, vp.y, vp.w, vp.h)
        if b0.visible and b1.visible: ui_line_2d(state.ui_ctx, b0.sx, b0.sy, b1.sx, b1.sy, UInt8(1), col)
        if b1.visible and b2.visible: ui_line_2d(state.ui_ctx, b1.sx, b1.sy, b2.sx, b2.sy, UInt8(1), col)
        if b2.visible and b3.visible: ui_line_2d(state.ui_ctx, b2.sx, b2.sy, b3.sx, b3.sy, UInt8(1), col)
        if b3.visible and b0.visible: ui_line_2d(state.ui_ctx, b3.sx, b3.sy, b0.sx, b0.sy, UInt8(1), col)
        if t0.visible and t1.visible: ui_line_2d(state.ui_ctx, t0.sx, t0.sy, t1.sx, t1.sy, UInt8(1), col)
        if t1.visible and t2.visible: ui_line_2d(state.ui_ctx, t1.sx, t1.sy, t2.sx, t2.sy, UInt8(1), col)
        if t2.visible and t3.visible: ui_line_2d(state.ui_ctx, t2.sx, t2.sy, t3.sx, t3.sy, UInt8(1), col)
        if t3.visible and t0.visible: ui_line_2d(state.ui_ctx, t3.sx, t3.sy, t0.sx, t0.sy, UInt8(1), col)
        if b0.visible and t0.visible: ui_line_2d(state.ui_ctx, b0.sx, b0.sy, t0.sx, t0.sy, UInt8(1), col)
        if b1.visible and t1.visible: ui_line_2d(state.ui_ctx, b1.sx, b1.sy, t1.sx, t1.sy, UInt8(1), col)
        if b2.visible and t2.visible: ui_line_2d(state.ui_ctx, b2.sx, b2.sy, t2.sx, t2.sy, UInt8(1), col)
        if b3.visible and t3.visible: ui_line_2d(state.ui_ctx, b3.sx, b3.sy, t3.sx, t3.sy, UInt8(1), col)
    state.ui_ctx.clip.pop()


def pie_enter(
    mut state: EditorWorldState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    host: Optional[HostRenderTable] = None,
) -> Bool:
    """Snapshots exact authored ECS world and enters Play-in-Editor sandbox. `host` has the triangles of imported meshes."""
    if state.mode != EDITOR_MODE_EDIT:
        return False
    var cap = state.pie_snapshot_cap if state.pie_snapshot_cap >= PIE_DEFAULT_SNAP_BYTES else PIE_DEFAULT_SNAP_BYTES
    var written: UInt64 = 0
    while cap <= SIM_MAX_SNAP_BYTES:
        if state.pie_snapshot_ptr == 0 or state.pie_snapshot_cap < cap:
            pie_destroy(state, free_fn)
            var mem = alloc_fn(cap, 64)
            if not mem:
                editor_set_status(state, "PIE: Snapshot OOM", LOG_ERR)
                return False
            state.pie_snapshot_ptr = UInt64(Int(mem.value()))
            state.pie_snapshot_cap = cap
        written = ecs_world_snapshot_save(state.ecs.raw(), state.pie_snapshot_ptr, state.pie_snapshot_cap, True)
        if written > 0:
            break
        cap *= 2
    if written == 0:
        editor_set_status(state, "PIE: Snapshot failed", LOG_ERR)
        return False

    # Stage a disposable world. Keep ownership of the original until Stop, even
    # if the simulation deletes entities or the host runs out of memory.
    var sandbox = World.empty()
    if stage_snapshot(state.ecs, sandbox, alloc_fn, free_fn, state.pie_snapshot_ptr, written, True) != VFS_OK:
        editor_set_status(state, "Play failed. Scene unchanged", LOG_ERR)
        return False
    # The restored world already has its hierarchy propagated. Leave the authored one untouched.
    if not _pie_populate_physics(state, sandbox, alloc_fn, free_fn, host):
        physics_world_destroy(state.physics, free_fn)
        editor_set_status(state, "Play failed. Scene unchanged", LOG_ERR)
        return False
    state.hud_buffer.reserve(alloc_fn)
    scene_set_root(sandbox, scene_root(state.ecs))
    state.pie_saved_selected = state.selected_entity_id
    state.pie_authored = state.ecs^
    state.ecs = sandbox^
    state.pie_left_scene = False
    state.pie_steps = 0
    state.pie_step_has_keys = False
    state.play_keys = make_third_person_input_map()  # As in a new Player: no map or buffered jump of the last session.
    state.mode = EDITOR_MODE_PLAY
    state.clock.restart()
    state.clock.scene = scene_name(text_span(state.document.name, Int(state.document.name_len)))
    skin_runtime_rewind(state.skin)
    scene_set_sim_running(state.ecs, 1)
    state.layout_dirty = 1
    editor_set_status(state, "Playing")
    return True


def drop_play_keys(mut state: EditorWorldState):
    """Forgets the input that no tick has read. A replay only forgets what its recording did."""
    if state.tape.mode == TapeMode.replaying: return
    state.tape.drop()
    state.clock.drop_input(state.play_keys)


def start_tape(
    mut state: EditorWorldState, mut frame: FrameState, replay: Bool, check: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> StaticString:
    """Starts Play in the open scene with the recording `tape_file`. Returns why it did not."""
    var io = frame.io_table()
    if not io or state.document.project.length == 0: return "Open a project to record or replay Play"
    var tape = SessionTape(); var problem = StaticString("")
    if replay:
        var path = state.document.project.path(state.tape_file.ptr(), state.tape_file.length)
        problem = tape.load(io.value(), path.unsafe_ptr().as_imm(), check, alloc_fn, free_fn)
        keep(path)
    elif tape.make_room(alloc_fn, free_fn): tape.mode = TapeMode.recording
    else: problem = "Out of memory for the recording"
    if not problem and not pie_enter(state, alloc_fn, free_fn, frame.render_table()): problem = "Play did not start"
    if not problem and not tape.begin(state.ecs):
        _ = pie_stop(state, frame, alloc_fn, free_fn)
        problem = "The recording started from another scene"
    if problem:
        tape.release(free_fn)
    else:
        state.tape = tape^
        editor_set_status(state, "Replaying a recording" if replay else "Recording. Stop saves it")
    return problem


def end_tape(mut state: EditorWorldState, frame: FrameState, stopping: Bool = False):
    """Saves a recording, or pauses the game after a replay. Call it while the world is that of the last tick."""
    var recorded = state.tape.mode == TapeMode.recording
    state.tape.finish(sim_state_hash(state.ecs, state.physics, state.skin, state.clock.ticks))
    if not recorded and not stopping and state.mode == EDITOR_MODE_PLAY: pie_toggle_pause(state)
    var note = LabelText[95](); var failed = state.tape.mode == TapeMode.diverged
    if recorded:
        var path = state.document.project.path(state.tape_file.ptr(), state.tape_file.length)
        failed = not state.tape.save(frame.io_table().value(), path.unsafe_ptr().as_imm(), state.ecs._alloc, state.ecs._free)
        keep(path)
        if failed: state.tape.mode = TapeMode.idle
        note.text("Cannot write " if failed else ("Recorded " if stopping else "Recording is full. Saved "))
    elif failed:
        note.text("Differs at tick "); note.u64(UInt64(state.tape.mismatch)); note.text(" from ")
    else:
        note.text("Replayed " if state.tape.mode == TapeMode.replayed else "Stopped the replay of ")
    note.text(state.tape_file.span())
    state.tape.release(state.ecs._free)
    editor_set_status(state, StringSpan(unsafe_from_utf8=note.span()), LOG_ERR if failed else LOG_INFO)


def pie_toggle_pause(mut state: EditorWorldState):
    state.pie_steps = 0
    drop_play_keys(state)
    if state.mode == EDITOR_MODE_PLAY:
        state.mode = EDITOR_MODE_PAUSED
        scene_set_sim_running(state.ecs, 0)
        state.layout_dirty = 1
        editor_set_status(state, "PIE: Paused")
    elif state.mode == EDITOR_MODE_PAUSED:
        state.mode = EDITOR_MODE_PLAY
        scene_set_sim_running(state.ecs, 1)
        state.layout_dirty = 1
        editor_set_status(state, "PIE: Resumed")


def _keep_registrations(mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    """+ Components offers what the project registered during Play. Without memory for it, the scene is as it was."""
    if not state.pie_left_scene:  # The ids of another scene are not those of the open one.
        _ = ecs_copy_registrations(state.ecs.raw(), state.pie_authored.raw_mut(), alloc_fn, free_fn) and migrate_scene(state.pie_authored, alloc_fn, free_fn)


def pie_enter_scene(
    mut state: EditorWorldState, mut frame: FrameState, root: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Goes on playing in the scene that the project asked for. The open scene waits for Stop as before."""
    _keep_registrations(state, alloc_fn, free_fn)
    var note = LogText(); var save_note = LogText()
    var entered = sim_enter_scene(
        state.ecs, state.physics, state.audio, state.skin, state.play_keys, state.clock, frame, root, alloc_fn, free_fn, note, save_note,
    )
    if note.view():
        editor_set_status(state, note.view(), LOG_WARN if entered else LOG_ERR)
    if not entered:
        return
    if save_note.view(): editor_set_status(state, save_note.view(), LOG_WARN)
    if entered.value().world_lacks_meshes: editor_set_status(state, MESHES_OUT_OF_MEMORY, LOG_WARN)
    free_pages(free_fn, entered.value().ptr, entered.value().cap)  # Stop goes back to the open scene.
    state.pie_left_scene = True
    scene_set_sim_running(state.ecs, UInt32(Int(state.mode == EDITOR_MODE_PLAY)))
    state.cam_anim_active = 0
    state.pending_pick_click = 0
    state.tree_selection.clear()
    state.selected_entity_id = scene_root(state.ecs)
    state.hovered_entity_id = INVALID_ENTITY
    state.editor_ids.reconcile(state.ecs)
    state.layout_dirty = 1


def pie_stop(
    mut state: EditorWorldState,
    mut frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Stops Play-in-Editor and restores exact authored world handles and camera."""
    if state.mode == EDITOR_MODE_EDIT:
        return False
    if state.pie_authored.raw().entities_ptr == 0:
        state.mode = EDITOR_MODE_PAUSED
        scene_set_sim_running(state.ecs, 0)
        editor_set_status(state, "Stop failed. Original scene unavailable", LOG_ERR)
        return False
    if state.tape.active(): end_tape(state, frame, stopping=True)
    physics_world_destroy(state.physics, free_fn)
    audio_reset_playback(state.audio)
    _keep_registrations(state, alloc_fn, free_fn)
    sim_release_voxels(state.ecs)
    sim_world_destroy(state.ecs, free_fn)
    frame.sirius_guiding_enabled = state.document.guiding
    state.ecs = state.pie_authored^
    state.pie_authored = World.empty()
    skin_runtime_rewind(state.skin)
    state.pie_steps = 0
    state.clock.restart()
    state.mode = EDITOR_MODE_EDIT
    scene_set_sim_running(state.ecs, 0)
    state.cam_anim_active = 0
    ecs_mark_all_sim_dirty(state.ecs.raw_mut())
    if state.pie_left_scene:  # Its ids are those of other objects here.
        state.tree_selection.clear()
    var saved = state.pie_saved_selected
    state.selected_entity_id = saved if state.ecs.is_alive(Entity.from_raw(saved)) else scene_root(state.ecs)
    state.layout_dirty = 1
    editor_set_status(state, "Editing original scene")
    return True


def build_mscene_camera(state: EditorWorldState) -> MsceneCamera:
    var st = scene_state_get(state.ecs)
    var sc = sincos_tile(TileF32(st.cam_pitch, st.cam_yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var sp = sc[0][0]
    var cp = sc[1][0]
    var sy = sc[0][1]
    var cy = sc[1][1]
    var d = max(st.cam_dist, Float32(0.2))
    var ex = st.cam_target_x + d * cp * sy
    var ey = st.cam_target_y + d * sp
    var ez = st.cam_target_z + d * cp * cy
    return MsceneCamera(
        ex, ey, ez,
        st.cam_target_x, st.cam_target_y, st.cam_target_z,
        st.cam_yaw, st.cam_pitch, d, Float32(45.0),
    )


def restore_scene_camera(mut state: EditorWorldState, cam: MsceneCamera):
    state.cam_anim_active = 0
    state.pending_pick_click = 0
    state.has_previous_orbit = False
    scene_set_camera(state.ecs, cam.yaw, cam.pitch, cam.dist, cam.target_x, cam.target_y, cam.target_z)


def camera_changed(state: EditorWorldState, cam: MsceneCamera) -> Bool:
    var st = scene_state_get(state.ecs)
    return (
        st.cam_yaw != cam.yaw or st.cam_pitch != cam.pitch or st.cam_dist != cam.dist
        or st.cam_target_x != cam.target_x or st.cam_target_y != cam.target_y
        or st.cam_target_z != cam.target_z
    )


def document_dirty(state: EditorWorldState) -> Bool:
    return (
        current_revision(state.undo) != state.document.saved or state.document.flags() != state.document.saved_flags
        or camera_changed(state, state.document.saved_camera)
    )


def content_dirty(state: EditorWorldState) -> Bool:
    """Unsaved work worth a recovery copy. A camera move alone is not."""
    return current_revision(state.undo) != state.document.saved or state.document.flags() != state.document.saved_flags


def read_file_hash(
    io_addr: UInt64, path_cstr: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> UInt64:
    """FNV-1a of a scene-sized file. Zero when it is missing, empty or unreadable."""
    var io = HostIoTable.at(io_addr)
    if not io:
        return 0
    var length = io.value().file_size(path_cstr)
    if length == 0 or length > mscene_required_size(MSCENE_MAX_SCHEMAS, SIM_MAX_SNAP_BYTES) + MSCENE_MAX_TABLE_BYTES:
        return 0
    var cap = (length + 4095) & ~UInt64(4095)
    var mem = alloc_fn(cap, 64)
    if not mem:
        return 0
    var bytes = mem.value().unsafe_bitcast[UInt8]()
    var size: UInt64 = 0
    var rc = io.value().read_file(path_cstr, Span(unsafe_ptr=bytes, length=Int(cap)), size)
    var hash: UInt64 = 0
    if rc == 0 and size > 0 and size <= cap:
        hash = 0xCBF29CE484222325
        for i in range(Int(size)):
            hash = (hash ^ UInt64(bytes[unsafe_offset=i])) * 0x100000001B3
    free_fn(mem.value(), cap)
    return hash


def _mark_saved(mut state: EditorWorldState, epoch: UInt32):
    state.document.saved_epoch = epoch
    state.document.saved = current_revision(state.undo)
    state.document.saved_flags = state.document.flags()
    state.document.saved_camera = build_mscene_camera(state)


def scene_create_empty(
    mut state: EditorWorldState, mut frame: FrameState, action: UInt16,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    # Prepare the logical root and its history entry before replacing any live data.
    var incoming = World.empty()
    if scene_world_init(incoming, alloc_fn, 0, Int(state.ecs.raw().max_entities), free_fn) != 0:
        return False
    if not ecs_copy_registrations(state.ecs.raw(), incoming.raw_mut(), alloc_fn, free_fn):
        return False
    var root = ecs_spawn_archetype(
        incoming.raw_mut(), alloc_fn, free_fn, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 0, 0, 0,
    )
    if root == INVALID_ENTITY or incoming.raw().wave_slot_of(Int(entity_index(root))) == 0:
        return False
    scene_set_root(incoming, root)
    # A previous allocation failure can leave a saved world without a history entry.
    if state.undo.cursor < 0 or state.undo.failed:
        if not undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
            return False
        state.document.saved = current_revision(state.undo)
    if not undo_push(state.undo, incoming, root, alloc_fn, free_fn, 0, action):
        return False
    var i = Int(state.undo.cursor)
    state.undo.entries[i].other_document = state.document
    state.undo.entries[i].other_camera = build_mscene_camera(state)
    state.ecs = incoming^
    state.document = SceneDocument.empty()
    state.document.project = state.undo.entries[i].other_document.project
    state.document.untitled = True
    state.document.identity = state.undo.serial
    frame.sirius_guiding_enabled = state.document.guiding
    state.cam_anim_active = 0
    state.pending_pick_click = 0
    state.has_previous_orbit = False
    state.tree_selection.clear()
    state.selected_entity_id = root
    state.hovered_entity_id = INVALID_ENTITY
    editor_overrides_clear(state)
    _mark_saved(state, 0)
    state.layout_dirty = 1
    editor_set_status(state, "New scene")
    return True


def scene_save_mscene_path(
    mut state: EditorWorldState,
    frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    path_cstr: Pointer[UInt8, ImmAnyOrigin],
    recovery: Bool = False,
    create_only: Bool = False,
) -> Int32:
    """Saves binary .mscene (MSCENE01 + camera + schema table + binary snapshot) via HostIoTable."""
    var io = frame.io_table()
    if not io:
        editor_set_status(state, "Save failed: no HostIoTable", LOG_ERR)
        return VFS_ERR_NULL

    # A Save command may run before the next frame propagates a parent's transform.
    _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    # Idle ticks advance the live change clock. Keep the saved ECS revision's epoch
    # stable across repeated saves without rewinding that clock.
    var live_epoch = state.ecs.epoch()
    var epoch = live_epoch
    if state.document.saved_epoch != 0 and current_revision(state.undo) == state.document.saved:
        epoch = state.document.saved_epoch

    # Capture ECS binary snapshot payload into temporary PAL buffer
    var snap_cap: UInt64 = PIE_DEFAULT_SNAP_BYTES
    var snap: Optional[OpaquePointer[MutUntrackedOrigin]] = None
    var snap_len: UInt64 = 0
    while snap_cap <= SIM_MAX_SNAP_BYTES:
        snap = alloc_fn(snap_cap, 64)
        if not snap:
            editor_set_status(state, "Save failed: OOM", LOG_ERR)
            return VFS_ERR_ALLOC
        state.ecs.raw_mut().change_epoch = epoch
        snap_len = ecs_world_snapshot_save(state.ecs.raw(), UInt64(Int(snap.value())), snap_cap, True)
        state.ecs.raw_mut().change_epoch = live_epoch
        if snap_len > 0:
            break
        free_fn(snap.value(), snap_cap)
        snap_cap *= 2
    if snap_len == 0:
        editor_set_status(state, "Save failed: snapshot overflow", LOG_ERR)
        return VFS_ERR_CORRUPT

    var schema_mem = alloc_fn(SCENE_SCHEMA_BYTES, 64)
    if not schema_mem:
        free_fn(snap.value(), snap_cap)
        editor_set_status(state, "Save failed: schema OOM", LOG_ERR)
        return VFS_ERR_ALLOC
    var s_arr = schema_mem.value().unsafe_bitcast[MsceneSchemaEntry]()
    var overrides = MsceneOverrideTable(editor_overrides_span(state), 0); _ = mscene_open_overrides_span(editor_overrides_span(state), overrides)
    var named = CompMask256.zero()
    for i in range(overrides.count): named = named.with_bit(max(ecs_find_component_by_hash(state.ecs.raw(), overrides.at(i).value().schema_hash), 0))
    var table = scene_schema_table(state.ecs, named, s_arr)
    for cid in range(0 if recovery else 8, 0 if recovery else MAX_COMPONENTS):
        if table[2].has(cid):
            var tag = state.ecs.raw().comp_descs()[unsafe_offset=cid].storage_kind == STORAGE_TAG_ZERO
            editor_log(state, LOG_INFO if tag else LOG_WARN, component_note(state.ecs, cid, "saved without field names").view())

    state.document.guiding = frame.sirius_guiding_enabled
    var sirius_flags = state.document.flags()

    var p_opt = Optional[Pointer[UInt8, ImmAnyOrigin]](snap.value().unsafe_bitcast[UInt8]().as_imm())
    var rc = mscene_save_io(
        io.value().write_file_fn, alloc_fn, free_fn, path_cstr,
        build_mscene_camera(state), sirius_flags, MSCENE_ENV_SKY_ENABLED,
        s_arr.as_imm().unsafe_origin_cast[ImmAnyOrigin](), table[0], p_opt, snap_len, create_only,
        overrides=editor_overrides_span(state),
        fields=table[1],
    )
    free_fn(schema_mem.value(), SCENE_SCHEMA_BYTES)
    free_fn(snap.value(), snap_cap)
    # A recovery copy saves nothing for the user: keep the open Undo step and the caller's status.
    if not recovery:
        if rc == VFS_OK:
            undo_seal_coalesce(state.undo)
            _mark_saved(state, epoch)
        editor_set_status(state, "Scene saved" if rc == VFS_OK else "Save failed", LOG_INFO if rc == VFS_OK else LOG_ERR)
    return rc


def scene_load_mscene_path(
    mut state: EditorWorldState,
    mut frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    path_cstr: Pointer[UInt8, ImmAnyOrigin],
    recovery: Bool = False,
) -> Int32:
    """Loads binary .mscene via HostIoTable, restoring exact ECS handles, camera, and Sirius flags."""
    var io = frame.io_table()
    if not io:
        editor_set_status(state, "Load failed: no HostIoTable", LOG_ERR)
        return VFS_ERR_NULL

    var view = MsceneView.empty()
    var alloc_ptr: UInt64 = 0
    var alloc_bytes: UInt64 = 0
    var rc = mscene_load_io(
        io.value().read_file_fn, alloc_fn, free_fn, path_cstr,
        mscene_required_size(MSCENE_MAX_SCHEMAS, SIM_MAX_SNAP_BYTES, WORKBENCH_MAX_OVERRIDE_BYTES) + MSCENE_MAX_TABLE_BYTES,
        view, alloc_ptr, alloc_bytes,
    )
    if rc != VFS_OK:
        editor_set_status(state, scene_note(rc, view, path_cstr).view(), LOG_ERR)
        return rc
    if view.state_size != 0:  # A saved game. A save from here would drop its state.
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        editor_set_status(state, scene_note(VFS_ERR_MAGIC, view, path_cstr).view(), LOG_ERR)
        return VFS_ERR_MAGIC
    # The scene container also holds the camera, component schemas, and optional prefab overrides.
    if view.payload_size > SIM_MAX_SNAP_BYTES:
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        editor_set_status(state, scene_note(VFS_ERR_OVERFLOW, view, path_cstr).view(), LOG_ERR)
        return VFS_ERR_OVERFLOW
    var file_span = page_span(alloc_ptr, view.header.payload_offset)
    var ovr_table = MsceneOverrideTable(file_span, 0)
    if not mscene_load_overrides_span(file_span, view, ovr_table).is_ok():
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        editor_set_status(state, scene_note(VFS_ERR_CORRUPT, view, path_cstr).view(), LOG_ERR)
        return VFS_ERR_CORRUPT
    if UInt64(len(ovr_table.section)) > WORKBENCH_MAX_OVERRIDE_BYTES:
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        editor_set_status(state, scene_note(VFS_ERR_OVERFLOW, view, path_cstr).view(), LOG_ERR)
        return VFS_ERR_OVERFLOW

    if state.mode != EDITOR_MODE_EDIT and not pie_stop(state, frame, alloc_fn, free_fn):
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        return VFS_ERR_CORRUPT

    # Do not destroy the live scene until the incoming world, undo entry,
    # and validated prefab override buffer are all ready.
    var staged_overrides = SceneOverrideBuffer()
    var ok = staged_overrides.set(alloc_fn, free_fn, ovr_table.section)
    var incoming = World.empty()
    if ok:
        rc = stage_snapshot(state.ecs, incoming, alloc_fn, free_fn, view.payload_ptr, view.payload_size, file=view); ok = rc == VFS_OK
    var meshes = MeshAssetLoad(0, None, False)
    if ok:
        _ = rebind_scene_meshes(incoming, state.meshes)
        meshes = sim_load_mesh_assets(incoming, frame.render_table(), path_cstr, alloc_fn, free_fn)
        ok = undo_push(state.undo, incoming, scene_root(incoming), alloc_fn, free_fn, 0, CMD_LOAD_SCENE)
    if ok:
        state.prefab_overrides.release(free_fn)
        state.prefab_overrides = staged_overrides^
        state.ecs = incoming^
        var i = Int(state.undo.cursor)
        state.undo.entries[i].other_document = state.document
        state.undo.entries[i].other_camera = build_mscene_camera(state)
        var cam = view.header.camera
        cam.dist = min(max(cam.dist, Float32(0.5)), Float32(250.0))
        restore_scene_camera(state, cam)
        frame.sirius_guiding_enabled = 1 if (view.header.sirius_flags & MSCENE_SIRIUS_GUIDING) != 0 else 0
        state.document.animate_demo = False
        state.document.guiding = frame.sirius_guiding_enabled
        state.document.lobes = 1 if (view.header.sirius_flags & MSCENE_SIRIUS_SHOW_LOBES) != 0 else 0
        state.tree_selection.clear()
        state.selected_entity_id = scene_root(state.ecs)
        if not recovery:
            state.document.identity = state.undo.serial
            state.document.disk = read_file_hash(frame.io_table_ptr, path_cstr, alloc_fn, free_fn)
            _mark_saved(state, state.ecs.epoch())
        state.layout_dirty = 1; state.live_files.woken = True
        editor_set_status(state, "Scene opened")
        var note = scene_note(VFS_OK, view, path_cstr)
        if note.view(): editor_log(state, LOG_WARN, note.view())
        log_kept(state, True)
        if meshes.lost:
            var text = LabelText[120]()
            text.text("Objects missing from ")
            text.text(meshes.lost.value().file())
            text.text(" show as cubes")
            editor_set_status(state, StringSpan(unsafe_from_utf8=text.span()), LOG_ERR)
        if meshes.lacks_memory: editor_set_status(state, MESHES_OUT_OF_MEMORY, LOG_ERR)
    else:
        staged_overrides.release(free_fn)
        if rc == VFS_OK: rc = VFS_ERR_ALLOC  # The overrides or the undo entry found no memory.
        editor_set_status(state, scene_note(rc, view, path_cstr).view(), LOG_ERR)

    free_pages(free_fn, alloc_ptr, alloc_bytes)
    return rc


def scene_save_default(
    mut state: EditorWorldState, frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    create_only: Bool = False, replace: Bool = False,
) -> Int32:
    """Without `replace`, never overwrite a file this document has not read or written."""
    if state.document.untitled:
        editor_set_status(state, "Choose a scene name first", LOG_WARN)
        return VFS_ERR_NULL
    var file = document_path(state)
    var path = file.unsafe_ptr().as_imm()
    var exclusive = create_only
    if not create_only and not replace:
        var disk = read_file_hash(frame.io_table_ptr, path, alloc_fn, free_fn)
        if disk != 0 and disk != state.document.disk:
            editor_set_status(
                state, "A scene file already exists. Use Save as to replace it" if state.document.disk == 0
                else "Scene changed on disk. Use Save as to replace it", LOG_WARN,
            )
            return VFS_ERR_DUPLICATE
        var io = frame.io_table()
        exclusive = disk == 0 and Bool(io) and io.value().can_create_only()
    var rc = scene_save_mscene_path(state, frame, alloc_fn, free_fn, path, create_only=exclusive)
    if rc == VFS_OK:
        state.document.disk = read_file_hash(frame.io_table_ptr, path, alloc_fn, free_fn)
    return rc


def scene_load_default(
    mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Int32:
    if state.document.untitled:
        editor_set_status(state, "Choose a scene name first", LOG_WARN)
        return VFS_ERR_NULL
    var file = document_path(state)
    return scene_load_mscene_path(state, frame, alloc_fn, free_fn, file.unsafe_ptr().as_imm())


def document_path(state: EditorWorldState) -> Array[UInt8, 304]:
    var file = scene_file(state)
    return state.document.project.path(file.ptr(), file.length)


def open_project(
    mut state: EditorWorldState, mut frame: FrameState, length: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var project = ProjectSpec.empty()
    if not read_project(project, frame.io_table_ptr, text_ptr(state.project_request), length):
        editor_set_status(state, "Cannot read malphas.project or unsupported schema", LOG_WARN)
        return False
    # The host loads the scene pack of the project it starts with. Another folder would get the wrong meshes.
    var own_pack = project.has_pack and Bool(launched_project_io(project, frame))
    if frame.gpu_telemetry_ptr != 0 and not state.meshes.builtin_pool and not own_pack:
        editor_set_status(
            state, "Launch the project editor with this project to load its pack" if project.has_pack
            else "Requires built-in meshes. Launch the project editor", LOG_WARN)
        return False
    var previous = state.document
    state.document = SceneDocument.empty()
    state.document.project = project
    for i in range(31):
        if project.scenes[i] == 0 or project.scenes[i] == 44: break
        state.document.name[i] = project.scenes[i]
        state.document.name_len += 1
    var flags = Array[UInt8, MAX_COMPONENTS](fill=0)
    for cid in range(MAX_COMPONENTS): flags[cid] = state.ecs.raw().comp_descs()[unsafe_offset=cid].flags
    if text_span(previous.project.root) != text_span(project.root):
        sim_unbind_project_components(state.ecs, closed=True)  # Two projects can give one name to different types.
    if scene_load_default(state, frame, alloc_fn, free_fn) != VFS_OK:
        state.document = previous
        for cid in range(MAX_COMPONENTS): state.ecs.raw_mut().comp_descs()[unsafe_offset=cid].flags = flags[cid]
        return False
    state.undo.entries[Int(state.undo.cursor)].other_document = previous
    if state.recent_projects.sync(frame.io_table_ptr, project):
        editor_set_status(state, "Project opened")
    else:
        editor_set_status(state, "Project opened. Recent list is session only", LOG_WARN)
    return True
