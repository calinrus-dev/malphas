from std.memory import OpaquePointer
from abi.host import AllocPagesFn, DispatchJobsFn, FrameState, FreePagesFn, HostIoTable
from audio import audio_reset_playback
from ecs import World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.query import sincos_tile
from ecs.registry import STORAGE_SPARSE_SET, MAX_COMPONENTS
from ecs.slab import (
    COMP_TRANSFORM, COMP_WORLD, COMP_HIERARCHY,
)
from ecs.world import (
    EcsWorld, ecs_is_alive, ecs_mark_all_sim_dirty, ecs_propagate_waves,
    ecs_spawn_archetype, ecs_world_destroy, ecs_world_snapshot_save,
)
from ecs.world_memory import free_pages
from scene.scene_components import rhi_lookup_scene_comp_ids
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
from sim_runtime import match_scene_components, sim_build_physics, sim_mark_synced_positions, sim_step_physics_with_audio
from ui.ui import UiRect, rgba8, ui_line_2d
from vfs.vfs import (
    MSCENE_ENV_SKY_ENABLED,
    MSCENE_MAX_SCHEMAS,
    MSCENE_SIRIUS_GUIDING,
    MSCENE_SIRIUS_SHOW_LOBES,
    MsceneCamera,
    MsceneOverrideTable,
    MsceneSchemaEntry,
    MsceneView,
    VFS_ERR_ALLOC,
    VFS_ERR_CORRUPT,
    VFS_ERR_DUPLICATE,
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
from workbench.project import ProjectSpec, read_project
from workbench.state import (
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    EDITOR_MODE_PLAY,
    LOG_ERR,
    LOG_INFO,
    LOG_WARN,
    PIE_DEFAULT_SNAP_BYTES,
    UNDO_MAX_SNAP_BYTES,
    WORKBENCH_MAX_OVERRIDE_BYTES,
    EditorWorldState, SceneDocument, SceneOverrideBuffer,
    editor_overrides_clear,
    editor_overrides_span,
    editor_set_status,
)
from workbench.hierarchy_move import tree_parent
from workbench.play_scrub import PlayScrubTimeline, ScrubStatus
from workbench.undo import copy_scene_types, stage_snapshot, current_revision, undo_push, undo_seal_coalesce
from workbench.state_fmt import LabelText, text_ptr, text_span


def _in_use(world: EcsWorld, cid: Int) -> Bool:
    if world.comp_descs()[unsafe_offset=cid].storage_kind == STORAGE_SPARSE_SET:
        return True  # The archetypes do not know these.
    for i in range(Int(world.archetype_count)):
        var arch = world.archetypes()[unsafe_offset=i]
        if arch.entity_count != 0 and arch.mask256().has(cid):
            return True
    return False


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


comptime PIE_SCRUB_MAX_BYTES: Int = 512 * 1024
comptime PIE_SCRUB_MAX_FRAMES: Int = 128


def _pie_scrub_record(mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    if not state.pie_scrub or state.ecs.entities_ptr == 0:
        return
    var raw = EcsWorld.empty()
    swap(raw, state.ecs)
    var w = World(raw^, alloc_fn, free_fn)
    _ = state.pie_scrub.value().record_world(w, state.pie_tick, state.pie_sim_time_s)
    w._alive = False
    swap(state.ecs, w._raw)


def pie_scrub_seek(
    mut state: EditorWorldState,
    index: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Seeks the paused Play sandbox to recorded frame `index` and rebuilds physics."""
    if state.mode != EDITOR_MODE_PAUSED or not state.pie_scrub or state.ecs.entities_ptr == 0:
        return False
    var raw = EcsWorld.empty()
    swap(raw, state.ecs)
    var w = World(raw^, alloc_fn, free_fn)
    var st = state.pie_scrub.value().seek_index(index, w)
    w._alive = False
    swap(state.ecs, w._raw)
    if st != ScrubStatus.ok:
        return False
    var f = state.pie_scrub.value().frame(state.pie_scrub.value().cursor())
    if f:
        state.pie_tick = f.value().tick
        state.pie_sim_time_s = f.value().sim_time_s
    if state.pie_physics_enabled != 0:
        _ = sim_build_physics(state.physics, state.ecs, alloc_fn, free_fn)
    else:
        physics_world_destroy(state.physics, free_fn)
    ecs_mark_all_sim_dirty(state.ecs)
    state.layout_dirty = 1
    return True


def pie_scrub_step(
    mut state: EditorWorldState,
    delta: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Steps the paused Play sandbox cursor by `delta` frames (-1 = step back, +1 = step forward)."""
    if state.mode != EDITOR_MODE_PAUSED or not state.pie_scrub:
        return False
    return pie_scrub_seek(state, state.pie_scrub.value().cursor() + delta, alloc_fn, free_fn)


def pie_destroy(mut state: EditorWorldState, free_fn: FreePagesFn):
    state.pie_scrub = None
    physics_world_destroy(state.physics, free_fn)
    free_pages(free_fn, state.pie_snapshot_ptr, state.pie_snapshot_cap)
    state.pie_snapshot_ptr = 0
    state.pie_snapshot_cap = 0
    state.hud_buffer.release(free_fn)
    if state.pie_authored.entities_ptr != 0:
        ecs_world_destroy(state.pie_authored, free_fn)
        state.pie_authored = EcsWorld.empty()


def _pie_populate_physics(mut state: EditorWorldState, mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    physics_world_destroy(state.physics, free_fn)
    if state.pie_physics_enabled == 0:
        return True
    return sim_build_physics(state.physics, world, alloc_fn, free_fn)


def pie_step_physics(mut state: EditorWorldState, dt_sec: Float32, dispatch_jobs: Optional[DispatchJobsFn] = None):
    """Steps Play-in-Editor SoA physics, triggers modal impact audio on contacts, and syncs awake bodies."""
    if state.mode != EDITOR_MODE_PLAY or state.pie_physics_enabled == 0 or state.physics.storage_ptr == 0:
        return
    _ = sim_step_physics_with_audio(
        state.ecs, state.physics, state.audio, state.pie_snapshot_ptr, state.pie_snapshot_cap,
        dt_sec, state.materials.published, state.meshes.builtin_pool, dispatch_jobs,
    )
    state.pie_tick += 1
    state.pie_sim_time_s += Float64(dt_sec)
    if state.pie_scrub and state.ecs.alloc_fn_addr != 0 and state.ecs.free_fn_addr != 0:
        var aa = state.ecs.alloc_fn_addr
        var fa = state.ecs.free_fn_addr
        _pie_scrub_record(
            state,
            Pointer(to=aa).unsafe_bitcast[AllocPagesFn]()[],
            Pointer(to=fa).unsafe_bitcast[FreePagesFn]()[],
        )


def pie_mark_synced_positions(mut state: EditorWorldState):
    """Mark current rows after the project tick, which may have moved an entity."""
    if state.mode != EDITOR_MODE_PLAY or state.pie_physics_enabled == 0 or state.physics.storage_ptr == 0:
        return
    sim_mark_synced_positions(state.ecs, state.physics)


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
) -> Bool:
    """Snapshots exact authored ECS world and enters Play-in-Editor sandbox."""
    if state.mode != EDITOR_MODE_EDIT:
        return False
    var cap = state.pie_snapshot_cap if state.pie_snapshot_cap >= PIE_DEFAULT_SNAP_BYTES else PIE_DEFAULT_SNAP_BYTES
    var written: UInt64 = 0
    while cap <= UNDO_MAX_SNAP_BYTES:
        if state.pie_snapshot_ptr == 0 or state.pie_snapshot_cap < cap:
            pie_destroy(state, free_fn)
            var mem = alloc_fn(cap, 64)
            if not mem:
                editor_set_status(state, "PIE: Snapshot OOM", LOG_ERR)
                return False
            state.pie_snapshot_ptr = UInt64(Int(mem.value()))
            state.pie_snapshot_cap = cap
        written = ecs_world_snapshot_save(state.ecs, state.pie_snapshot_ptr, state.pie_snapshot_cap, True)
        if written > 0:
            break
        cap *= 2
    if written == 0:
        editor_set_status(state, "PIE: Snapshot failed", LOG_ERR)
        return False

    # Stage a disposable world. Keep ownership of the original until Stop, even
    # if the simulation deletes entities or the host runs out of memory.
    var sandbox = EcsWorld.empty()
    if not stage_snapshot(state.ecs, sandbox, alloc_fn, free_fn, state.pie_snapshot_ptr, written, True):
        editor_set_status(state, "Play failed. Scene unchanged", LOG_ERR)
        return False
    # The restored world already has its hierarchy propagated. Leave the authored one untouched.
    if not _pie_populate_physics(state, sandbox, alloc_fn, free_fn):
        physics_world_destroy(state.physics, free_fn)
        ecs_world_destroy(sandbox, free_fn)
        editor_set_status(state, "Play failed. Scene unchanged", LOG_ERR)
        return False
    state.hud_buffer.reserve(alloc_fn)
    scene_set_root(sandbox, scene_root(state.ecs))
    state.pie_saved_selected = state.selected_entity_id
    state.pie_authored = state.ecs^
    state.ecs = sandbox^
    state.pie_step_once = False
    state.systems_refused = False
    state.mode = EDITOR_MODE_PLAY
    state.pie_tick = 0
    state.pie_sim_time_s = 0.0
    state.pie_scrub = PlayScrubTimeline.create(alloc_fn, free_fn, PIE_SCRUB_MAX_BYTES, PIE_SCRUB_MAX_FRAMES)
    _pie_scrub_record(state, alloc_fn, free_fn)
    scene_set_sim_running(state.ecs, 1)
    state.layout_dirty = 1
    editor_set_status(state, "Playing")
    return True


def pie_toggle_pause(mut state: EditorWorldState):
    if state.mode == EDITOR_MODE_PLAY:
        state.mode = EDITOR_MODE_PAUSED
        if state.pie_scrub:
            state.pie_scrub.value().pause()
        scene_set_sim_running(state.ecs, 0)
        state.layout_dirty = 1
        editor_set_status(state, "PIE: Paused")
    elif state.mode == EDITOR_MODE_PAUSED:
        state.mode = EDITOR_MODE_PLAY
        if state.pie_scrub:
            state.pie_scrub.value().resume_from_cursor()
        scene_set_sim_running(state.ecs, 1)
        state.layout_dirty = 1
        editor_set_status(state, "PIE: Resumed")


def pie_stop(
    mut state: EditorWorldState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Stops Play-in-Editor and restores exact authored world handles and camera."""
    if state.mode == EDITOR_MODE_EDIT:
        return False
    if state.pie_authored.entities_ptr == 0:
        state.mode = EDITOR_MODE_PAUSED
        scene_set_sim_running(state.ecs, 0)
        editor_set_status(state, "Stop failed. Original scene unavailable", LOG_ERR)
        return False
    state.pie_scrub = None
    physics_world_destroy(state.physics, free_fn)
    audio_reset_playback(state.audio)
    ecs_world_destroy(state.ecs, free_fn)
    state.ecs = state.pie_authored^
    state.pie_authored = EcsWorld.empty()
    state.pie_step_once = False
    state.mode = EDITOR_MODE_EDIT
    scene_set_sim_running(state.ecs, 0)
    state.cam_anim_active = 0
    ecs_mark_all_sim_dirty(state.ecs)
    state.selected_entity_id = state.pie_saved_selected if ecs_is_alive(state.ecs, state.pie_saved_selected) else scene_root(state.ecs)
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
    var cap = (mscene_required_size(MSCENE_MAX_SCHEMAS, UNDO_MAX_SNAP_BYTES) + 4095) & ~UInt64(4095)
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
    var incoming = EcsWorld.empty()
    if scene_world_init(incoming, alloc_fn, 0, Int(state.ecs.max_entities), free_fn) != 0:
        return False
    if not copy_scene_types(state.ecs, incoming, alloc_fn, free_fn):
        ecs_world_destroy(incoming, free_fn)
        return False
    var root = ecs_spawn_archetype(
        incoming, alloc_fn, free_fn, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 0, 0, 0,
    )
    if root == INVALID_ENTITY or incoming.wave_slot_of(Int(entity_index(root))) == 0:
        ecs_world_destroy(incoming, free_fn)
        return False
    scene_set_root(incoming, root)
    # A previous allocation failure can leave a saved world without a history entry.
    if state.undo.cursor < 0 or state.undo.failed:
        if not undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
            ecs_world_destroy(incoming, free_fn)
            return False
        state.document.saved = current_revision(state.undo)
    if not undo_push(state.undo, incoming, root, alloc_fn, free_fn, 0, action):
        ecs_world_destroy(incoming, free_fn)
        return False
    var i = Int(state.undo.cursor)
    state.undo.entries[i].other_document = state.document
    state.undo.entries[i].other_camera = build_mscene_camera(state)
    ecs_world_destroy(state.ecs, free_fn)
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
    _ = ecs_propagate_waves(state.ecs, True)
    # Idle ticks advance the live change clock. Keep the saved ECS revision's epoch
    # stable across repeated saves without rewinding that clock.
    var live_epoch = state.ecs.change_epoch
    var epoch = live_epoch
    if state.document.saved_epoch != 0 and current_revision(state.undo) == state.document.saved:
        epoch = state.document.saved_epoch

    # Capture ECS binary snapshot payload into temporary PAL buffer
    var snap_cap: UInt64 = PIE_DEFAULT_SNAP_BYTES
    var snap: Optional[OpaquePointer[MutUntrackedOrigin]] = None
    var snap_len: UInt64 = 0
    while snap_cap <= UNDO_MAX_SNAP_BYTES:
        snap = alloc_fn(snap_cap, 64)
        if not snap:
            editor_set_status(state, "Save failed: OOM", LOG_ERR)
            return VFS_ERR_ALLOC
        state.ecs.change_epoch = epoch
        snap_len = ecs_world_snapshot_save(state.ecs, UInt64(Int(snap.value())), snap_cap, True)
        state.ecs.change_epoch = live_epoch
        if snap_len > 0:
            break
        free_fn(snap.value(), snap_cap)
        snap_cap *= 2
    if snap_len == 0:
        editor_set_status(state, "Save failed: snapshot overflow", LOG_ERR)
        return VFS_ERR_CORRUPT

    # Build MsceneSchemaEntry table from registered ECS schemas & CompNameEntry
    var schema_bytes: UInt64 = 16384  # 256 * 48 = 12288 <= 16384 (4 pages)
    var schema_mem = alloc_fn(schema_bytes, 64)
    if not schema_mem:
        free_fn(snap.value(), snap_cap)
        editor_set_status(state, "Save failed: schema OOM", LOG_ERR)
        return VFS_ERR_ALLOC
    var s_arr = schema_mem.value().unsafe_bitcast[MsceneSchemaEntry]()
    var descs = state.ecs.comp_descs()
    var names = state.ecs.comp_names()
    var s_cnt: UInt32 = 0
    var lim = min(Int(state.ecs.comp_count), min(MAX_COMPONENTS, Int(MSCENE_MAX_SCHEMAS)))
    var first = rhi_lookup_scene_comp_ids(state.ecs).light_cid
    for cid in range(lim):
        var cd = descs[unsafe_offset=cid]
        # Beyond the core and the first scene components, a scene only lists what it uses.
        if cid >= 8 and (cid < first or cid >= first + 8) and not _in_use(state.ecs, cid):
            continue
        if cd.name_hash != 0:
            var ne = names[unsafe_offset=cid]
            s_arr[unsafe_offset=Int(s_cnt)] = MsceneSchemaEntry(
                UInt16(cid), cd.size_bytes, UInt32(cd.storage_kind), cd.name_hash,
                ne.w0, ne.w1, ne.w2, ne.w3 & 0x00FFFFFFFFFFFFFF,
            )
            s_cnt += 1

    state.document.guiding = frame.sirius_guiding_enabled
    var sirius_flags = state.document.flags()

    var s_opt = Optional[Pointer[MsceneSchemaEntry, ImmAnyOrigin]](s_arr.as_imm()) if s_cnt > 0 else None
    var p_opt = Optional[Pointer[UInt8, ImmAnyOrigin]](snap.value().unsafe_bitcast[UInt8]().as_imm())
    var rc = mscene_save_io(
        io.value().write_file_fn, alloc_fn, free_fn, path_cstr,
        build_mscene_camera(state), sirius_flags, MSCENE_ENV_SKY_ENABLED,
        s_opt, s_cnt, p_opt, snap_len, create_only,
        overrides=editor_overrides_span(state),
    )
    free_fn(schema_mem.value(), schema_bytes)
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
        mscene_required_size(MSCENE_MAX_SCHEMAS, UNDO_MAX_SNAP_BYTES, WORKBENCH_MAX_OVERRIDE_BYTES),
        view, alloc_ptr, alloc_bytes,
    )
    if rc != VFS_OK:
        editor_set_status(state, "Load failed (missing/corrupt)", LOG_WARN)
        return rc
    # The scene container also holds the camera, component schemas, and optional prefab overrides.
    if view.payload_size > UNDO_MAX_SNAP_BYTES:
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        editor_set_status(state, "Load failed: snapshot overflow", LOG_ERR)
        return VFS_ERR_OVERFLOW
    var file_span = Span[UInt8, ImmAnyOrigin](
        unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(alloc_ptr)),
        length=Int(view.header.payload_offset),
    )
    var ovr_table = MsceneOverrideTable(file_span, 0)
    if not mscene_load_overrides_span(file_span, view, ovr_table).is_ok():
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        editor_set_status(state, "Load failed: invalid prefab overrides", LOG_ERR)
        return VFS_ERR_CORRUPT
    if UInt64(len(ovr_table.section)) > WORKBENCH_MAX_OVERRIDE_BYTES:
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        editor_set_status(state, "Load failed: prefab overrides overflow", LOG_ERR)
        return VFS_ERR_OVERFLOW

    if state.mode != EDITOR_MODE_EDIT and not pie_stop(state, alloc_fn, free_fn):
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        return VFS_ERR_CORRUPT

    # Do not destroy the live scene until the incoming world, undo entry,
    # and validated prefab override buffer are all ready.
    var staged_overrides = SceneOverrideBuffer()
    var ok = staged_overrides.set(alloc_fn, free_fn, ovr_table.section)
    var incoming = EcsWorld.empty()
    if ok:
        ok = match_scene_components(state.ecs, view) and stage_snapshot(
            state.ecs, incoming, alloc_fn, free_fn, view.payload_ptr, view.payload_size
        )
    if ok:
        _ = rebind_scene_meshes(incoming, state.meshes)
        ok = undo_push(state.undo, incoming, scene_root(incoming), alloc_fn, free_fn, 0, CMD_LOAD_SCENE)
        if not ok:
            ecs_world_destroy(incoming, free_fn)
    if ok:
        state.prefab_overrides.release(free_fn)
        state.prefab_overrides = staged_overrides^
        ecs_world_destroy(state.ecs, free_fn)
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
            _mark_saved(state, state.ecs.change_epoch)
        state.layout_dirty = 1
        editor_set_status(state, "Scene opened")
    else:
        staged_overrides.release(free_fn)
        editor_set_status(state, "Load failed: invalid snapshot", LOG_ERR)

    free_pages(free_fn, alloc_ptr, alloc_bytes)
    return VFS_OK if ok else VFS_ERR_CORRUPT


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
    if frame.gpu_telemetry_ptr != 0 and not state.meshes.builtin_pool:
        editor_set_status(state, "Requires built-in meshes. Launch the project editor", LOG_WARN)
        return False
    var previous = state.document
    state.document = SceneDocument.empty()
    state.document.project = project
    for i in range(31):
        if project.scenes[i] == 0 or project.scenes[i] == 44: break
        state.document.name[i] = project.scenes[i]
        state.document.name_len += 1
    if scene_load_default(state, frame, alloc_fn, free_fn) != VFS_OK:
        state.document = previous
        return False
    state.undo.entries[Int(state.undo.cursor)].other_document = previous
    if state.recent_projects.sync(frame.io_table_ptr, project):
        editor_set_status(state, "Project opened")
    else:
        editor_set_status(state, "Project opened. Recent list is session only", LOG_WARN)
    return True
