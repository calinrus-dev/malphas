from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from audio import AUDIO_MAT_STONE, audio_trigger_modal_impact
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.query import sincos_tile
from ecs.registry import MAX_COMPONENTS
from ecs.slab import (
    COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z,
    COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_VEL_X, COL_VEL_Y, COL_VEL_Z,
    COMP_VELOCITY,
    slab_col_f32, slab_has_col, slab_header,
)
from ecs.world import ecs_is_alive, ecs_set_local_pos, ecs_world_snapshot_save
from math.vec import TileF32, Vec3f
from physics import (
    BODY_FLAG_ALIVE,
    BODY_FLAG_DIRTY_OUT,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_SLEEPING,
    BodyDesc,
    physics_spawn_body,
    physics_step,
    physics_world_destroy,
    physics_world_init,
)
from vfs.vfs import (
    MSCENE_ENV_SKY_ENABLED,
    MSCENE_MAX_SCHEMAS,
    MSCENE_SIRIUS_GUIDING,
    MSCENE_SIRIUS_SHOW_LOBES,
    MsceneCamera,
    MsceneSchemaEntry,
    MsceneView,
    VFS_ERR_ALLOC,
    VFS_ERR_CORRUPT,
    VFS_ERR_NULL,
    VFS_OK,
    mscene_load_io,
    mscene_save_io,
)
from editor.state import (
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    EDITOR_MODE_PLAY,
    LOG_ERR,
    LOG_INFO,
    LOG_WARN,
    PIE_DEFAULT_SNAP_BYTES,
    UNDO_MAX_SNAP_BYTES,
    EditorWorldState,
    editor_set_status,
)
from editor.undo import restore_world_exact_snapshot, undo_push


def _default_scene_path() -> Array[UInt8, 16]:
    # Null-terminated "scene.mscene\0" without heap/OS deps
    var a: Array[UInt8, 16] = [115, 99, 101, 110, 101, 46, 109, 115, 99, 101, 110, 101, 0, 0, 0, 0]
    return a^


def pie_destroy(mut state: EditorWorldState, free_fn: FreePagesFn):
    physics_world_destroy(state.physics, free_fn)
    if state.pie_snapshot_ptr != 0 and state.pie_snapshot_cap > 0:
        free_fn(
            OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(state.pie_snapshot_ptr)),
            state.pie_snapshot_cap,
        )
    state.pie_snapshot_ptr = 0
    state.pie_snapshot_cap = 0
    state.pie_snapshot_len = 0


def _pie_populate_physics(mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    physics_world_destroy(state.physics, free_fn)
    if state.pie_physics_enabled == 0:
        return
    if physics_world_init(state.physics, alloc_fn, max(Int(state.ecs.alive_entity_count) + 64, 256), 2.0) != 0:
        return
    _ = physics_spawn_body(state.physics, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.25, 0.7))
    var ents = state.ecs.entities()
    for idx in range(1, Int(state.ecs.next_entity_index)):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive() or rec.slab_ptr == 0:
            continue
        var eid = make_entity_id(UInt32(idx), rec.generation)
        var s = rec.slab_ptr
        var r = Int(rec.row_in_slab)
        var hdr = slab_header(s)[]
        if not slab_has_col(hdr, COL_LOCAL_X):
            continue
        var px = slab_col_f32(s, COL_LOCAL_X)[unsafe_offset=r]
        var py = slab_col_f32(s, COL_LOCAL_Y)[unsafe_offset=r]
        var pz = slab_col_f32(s, COL_LOCAL_Z)[unsafe_offset=r]
        var sx = max(abs(slab_col_f32(s, COL_SCALE_X)[unsafe_offset=r]) * 0.5, Float32(0.15)) if slab_has_col(hdr, COL_SCALE_X) else Float32(0.5)
        var sy = max(abs(slab_col_f32(s, COL_SCALE_Y)[unsafe_offset=r]) * 0.5, Float32(0.15)) if slab_has_col(hdr, COL_SCALE_Y) else Float32(0.5)
        var sz = max(abs(slab_col_f32(s, COL_SCALE_Z)[unsafe_offset=r]) * 0.5, Float32(0.15)) if slab_has_col(hdr, COL_SCALE_Z) else Float32(0.5)
        if (hdr.comp_mask & COMP_VELOCITY) != 0:
            var d = BodyDesc.dynamic_box(Vec3f(px, py, pz), Vec3f(sx, sy, sz), 1.0, 0.35, 0.55, eid)
            if slab_has_col(hdr, COL_VEL_X):
                d.vel = Vec3f(
                    slab_col_f32(s, COL_VEL_X)[unsafe_offset=r],
                    slab_col_f32(s, COL_VEL_Y)[unsafe_offset=r],
                    slab_col_f32(s, COL_VEL_Z)[unsafe_offset=r],
                )
            _ = physics_spawn_body(state.physics, d)
        elif py > -0.2:
            _ = physics_spawn_body(state.physics, BodyDesc.static_box(Vec3f(px, py, pz), Vec3f(sx, sy, sz), 0.2, 0.7, eid))


def pie_step_physics(mut state: EditorWorldState, dt_sec: Float32):
    """Steps Play-in-Editor SoA physics, triggers modal impact audio on contacts, and syncs awake bodies."""
    if state.mode != EDITOR_MODE_PLAY or state.pie_physics_enabled == 0 or state.physics.storage_ptr == 0:
        return
    physics_step(state.physics, dt_sec)
    var wfl = state.physics.u32_col(state.physics.off_flags)
    var went = state.physics.u64_col(state.physics.off_entity)
    var wpx = state.physics.f32_col(state.physics.off_px)
    var wpy = state.physics.f32_col(state.physics.off_py)
    var wpz = state.physics.f32_col(state.physics.off_pz)
    var impact_triggered = False
    for idx in range(state.physics.high_water):
        var flg = wfl[unsafe_offset=idx]
        if (flg & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT):
            continue
        if (flg & BODY_FLAG_SLEEPING) != 0:
            continue
        var px = wpx[unsafe_offset=idx]
        var py = wpy[unsafe_offset=idx]
        var pz = wpz[unsafe_offset=idx]
        if not impact_triggered and state.physics.stats.contact_count > 0 and py <= Float32(0.65):
            _ = audio_trigger_modal_impact(state.audio, Int32(idx % 4), Vec3f(px, py, pz), Float32(0.72), Float32(1.0))
            impact_triggered = True
        var eid = went[unsafe_offset=idx]
        if eid != 0 and ecs_is_alive(state.ecs, eid):
            ecs_set_local_pos(state.ecs, eid, px, py, pz)
        wfl[unsafe_offset=idx] = flg & ~BODY_FLAG_DIRTY_OUT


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

    state.pie_snapshot_len = written
    state.pie_saved_selected = state.selected_entity_id
    state.pie_saved_yaw = state.ecs.cam_yaw
    state.pie_saved_pitch = state.ecs.cam_pitch
    state.pie_saved_dist = state.ecs.cam_dist
    state.pie_saved_tx = state.ecs.cam_target_x
    state.pie_saved_ty = state.ecs.cam_target_y
    state.pie_saved_tz = state.ecs.cam_target_z
    state.mode = EDITOR_MODE_PLAY
    state.ecs.sim_running = 1
    _pie_populate_physics(state, alloc_fn, free_fn)
    state.layout_dirty = 1
    editor_set_status(state, "PIE: Playing sandbox (SoA Physics)")
    return True


def pie_toggle_pause(mut state: EditorWorldState):
    if state.mode == EDITOR_MODE_PLAY:
        state.mode = EDITOR_MODE_PAUSED
        state.ecs.sim_running = 0
        state.layout_dirty = 1
        editor_set_status(state, "PIE: Paused")
    elif state.mode == EDITOR_MODE_PAUSED:
        state.mode = EDITOR_MODE_PLAY
        state.ecs.sim_running = 1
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
    state.ecs.sim_running = 0
    state.mode = EDITOR_MODE_EDIT
    physics_world_destroy(state.physics, free_fn)
    if state.pie_snapshot_ptr == 0 or state.pie_snapshot_len == 0:
        state.layout_dirty = 1
        return False
    var ok = restore_world_exact_snapshot(
        state.ecs, alloc_fn, free_fn, state.pie_snapshot_ptr, state.pie_snapshot_len
    )
    state.ecs.cam_yaw = state.pie_saved_yaw
    state.ecs.cam_pitch = state.pie_saved_pitch
    state.ecs.cam_dist = state.pie_saved_dist
    state.ecs.cam_target_x = state.pie_saved_tx
    state.ecs.cam_target_y = state.pie_saved_ty
    state.ecs.cam_target_z = state.pie_saved_tz
    if ecs_is_alive(state.ecs, state.pie_saved_selected):
        state.selected_entity_id = state.pie_saved_selected
    else:
        state.selected_entity_id = state.ecs.root_entity_id
    state.layout_dirty = 1
    editor_set_status(state, "PIE: Authored scene restored" if ok else "PIE: Restore failed", LOG_INFO if ok else LOG_ERR)
    return ok


def _build_mscene_camera(state: EditorWorldState) -> MsceneCamera:
    var sc = sincos_tile(TileF32(state.ecs.cam_pitch, state.ecs.cam_yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var sp = sc[0][0]
    var cp = sc[1][0]
    var sy = sc[0][1]
    var cy = sc[1][1]
    var d = max(state.ecs.cam_dist, Float32(0.2))
    var ex = state.ecs.cam_target_x + d * cp * sy
    var ey = state.ecs.cam_target_y + d * sp
    var ez = state.ecs.cam_target_z + d * cp * cy
    return MsceneCamera(
        ex, ey, ez,
        state.ecs.cam_target_x, state.ecs.cam_target_y, state.ecs.cam_target_z,
        state.ecs.cam_yaw, state.ecs.cam_pitch, d, Float32(45.0),
    )


def scene_save_mscene_path(
    mut state: EditorWorldState,
    frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    path_cstr: Pointer[UInt8, ImmutAnyOrigin],
) -> Int32:
    """Saves binary .mscene (MSCENE01 + camera + schema table + binary snapshot) via HostIoTable."""
    if frame.io_table_ptr == 0:
        editor_set_status(state, "Save failed: no HostIoTable", LOG_ERR)
        return VFS_ERR_NULL
    var io_tbl = Pointer[HostIoTable, ImmutAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]

    # Capture ECS binary snapshot payload into temporary PAL buffer
    var snap_cap: UInt64 = PIE_DEFAULT_SNAP_BYTES
    var snap_ptr: UInt64 = 0
    var snap_len: UInt64 = 0
    while snap_cap <= UNDO_MAX_SNAP_BYTES:
        var mem = alloc_fn(snap_cap, 64)
        if not mem:
            editor_set_status(state, "Save failed: OOM", LOG_ERR)
            return VFS_ERR_ALLOC
        snap_ptr = UInt64(Int(mem.value()))
        snap_len = ecs_world_snapshot_save(state.ecs, snap_ptr, snap_cap, True)
        if snap_len > 0:
            break
        free_fn(mem.value(), snap_cap)
        snap_ptr = 0
        snap_cap *= 2
    if snap_ptr == 0 or snap_len == 0:
        editor_set_status(state, "Save failed: snapshot overflow", LOG_ERR)
        return VFS_ERR_CORRUPT

    # Build MsceneSchemaEntry table from registered ECS schemas & CompNameEntry
    var schema_bytes: UInt64 = 16384  # 256 * 48 = 12288 <= 16384 (4 pages)
    var schema_mem = alloc_fn(schema_bytes, 64)
    if not schema_mem:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap_ptr)), snap_cap)
        editor_set_status(state, "Save failed: schema OOM", LOG_ERR)
        return VFS_ERR_ALLOC
    var s_arr = Pointer[MsceneSchemaEntry, MutUntrackedOrigin](unsafe_from_address=Int(schema_mem.value()))
    var descs = state.ecs.comp_descs()
    var names = state.ecs.comp_names()
    var s_cnt: UInt32 = 0
    var lim = min(Int(state.ecs.comp_count), min(MAX_COMPONENTS, Int(MSCENE_MAX_SCHEMAS)))
    for cid in range(lim):
        var cd = descs[unsafe_offset=cid]
        if cd.name_hash != 0:
            var ne = names[unsafe_offset=cid]
            s_arr[unsafe_offset=Int(s_cnt)] = MsceneSchemaEntry(
                UInt16(cid), cd.size_bytes, UInt32(cd.storage_kind), cd.name_hash,
                ne.w0, ne.w1, ne.w2, ne.w3 & 0x00FFFFFFFFFFFFFF,
            )
            s_cnt += 1

    var sirius_flags: UInt32 = 0
    if frame.sirius_guiding_enabled != 0:
        sirius_flags |= MSCENE_SIRIUS_GUIDING
    if state.show_light_guide_lobes != 0:
        sirius_flags |= MSCENE_SIRIUS_SHOW_LOBES

    var s_opt = Optional[Pointer[MsceneSchemaEntry, ImmutAnyOrigin]](
        Pointer[MsceneSchemaEntry, ImmutAnyOrigin](unsafe_from_address=Int(schema_mem.value()))
    ) if s_cnt > 0 else None
    var p_opt = Optional[Pointer[UInt8, ImmutAnyOrigin]](
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(snap_ptr))
    )
    var rc = mscene_save_io(
        io_tbl.write_file_fn, alloc_fn, free_fn, path_cstr,
        _build_mscene_camera(state), sirius_flags, MSCENE_ENV_SKY_ENABLED,
        s_opt, s_cnt, p_opt, snap_len,
    )
    free_fn(schema_mem.value(), schema_bytes)
    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap_ptr)), snap_cap)
    editor_set_status(state, "Saved scene.mscene" if rc == VFS_OK else "Save failed", LOG_INFO if rc == VFS_OK else LOG_ERR)
    return rc


def scene_load_mscene_path(
    mut state: EditorWorldState,
    mut frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    path_cstr: Pointer[UInt8, ImmutAnyOrigin],
) -> Int32:
    """Loads binary .mscene via HostIoTable, restoring exact ECS handles, camera, and Sirius flags."""
    if frame.io_table_ptr == 0:
        editor_set_status(state, "Load failed: no HostIoTable", LOG_ERR)
        return VFS_ERR_NULL
    var io_tbl = Pointer[HostIoTable, ImmutAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]

    var view = MsceneView.empty()
    var alloc_ptr: UInt64 = 0
    var alloc_bytes: UInt64 = 0
    var rc = mscene_load_io(
        io_tbl.read_file_fn, alloc_fn, free_fn, path_cstr, UNDO_MAX_SNAP_BYTES,
        view, alloc_ptr, alloc_bytes,
    )
    if rc != VFS_OK:
        editor_set_status(state, "Load failed (missing/corrupt)", LOG_WARN)
        return rc

    if state.mode != EDITOR_MODE_EDIT:
        state.mode = EDITOR_MODE_EDIT
        state.ecs.sim_running = 0

    var ok = restore_world_exact_snapshot(
        state.ecs, alloc_fn, free_fn, view.payload_ptr, view.payload_size
    )
    if ok:
        var cam = view.header.camera
        state.ecs.cam_yaw = cam.yaw
        state.ecs.cam_pitch = cam.pitch
        state.ecs.cam_dist = min(max(cam.dist, Float32(1.5)), Float32(45.0))
        state.ecs.cam_target_x = cam.target_x
        state.ecs.cam_target_y = cam.target_y
        state.ecs.cam_target_z = cam.target_z
        frame.sirius_guiding_enabled = 1 if (view.header.sirius_flags & MSCENE_SIRIUS_GUIDING) != 0 else 0
        state.show_light_guide_lobes = 1 if (view.header.sirius_flags & MSCENE_SIRIUS_SHOW_LOBES) != 0 else 0
        state.selected_entity_id = state.ecs.root_entity_id
        _ = undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn, 0)
        state.layout_dirty = 1
        editor_set_status(state, "Loaded scene.mscene")
    else:
        editor_set_status(state, "Load failed: invalid snapshot", LOG_ERR)

    if alloc_ptr != 0 and alloc_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
    return VFS_OK if ok else VFS_ERR_CORRUPT


def scene_save_default(
    mut state: EditorWorldState, frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Int32:
    var p = _default_scene_path()
    var rc = scene_save_mscene_path(
        state, frame, alloc_fn, free_fn,
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p.unsafe_ptr())),
    )
    _ = p.unsafe_ptr()
    return rc


def scene_load_default(
    mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Int32:
    var p = _default_scene_path()
    var rc = scene_load_mscene_path(
        state, frame, alloc_fn, free_fn,
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p.unsafe_ptr())),
    )
    _ = p.unsafe_ptr()
    return rc
