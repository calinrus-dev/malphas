from std.memory import OpaquePointer
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from audio import audio_reset_playback, audio_trigger_modal_impact
from ecs.archetype import ENTITY_FLAG_POSITION_SYNCED, INVALID_ENTITY, entity_index, make_entity_id
from ecs.query import sincos_tile
from ecs.registry import MAX_COMPONENTS
from ecs.slab import (
    COL_LOCAL_X, COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z,
    COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_VEL_X, COL_VEL_Y, COL_VEL_Z,
    COMP_RENDER, COMP_VELOCITY, COMP_DISABLED, COMP_PREFAB, COMP_TRANSFORM, COMP_WORLD, COMP_HIERARCHY,
    COL_PACKED_META, slab_col_f32, slab_col_u32, slab_has_col, slab_header, unpack_material_id,
)
from ecs.world import (
    EcsWorld, ecs_get_telemetry, ecs_is_alive, ecs_mark_all_sim_dirty, ecs_propagate_waves,
    ecs_set_local_pos, ecs_spawn_archetype, ecs_world_init, ecs_world_destroy, ecs_world_snapshot_save,
)
from math.vec import TileF32, Vec3f
from physics import (
    BODY_FLAG_ALIVE,
    BODY_FLAG_DIRTY_OUT,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_SLEEPING,
    BODY_FLAG_TRIGGER,
    BodyDesc,
    physics_spawn_body,
    physics_step,
    physics_world_destroy,
    physics_world_init,
)
from renderer.planner import project_world_to_screen
from ui.ui import UiRect, rgba8, ui_line_2d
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
    VFS_ERR_OVERFLOW,
    VFS_OK,
    mscene_load_io,
    mscene_required_size,
    mscene_save_io,
)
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
    EditorWorldState, SceneDocument,
    editor_set_status,
)
from workbench.hierarchy_move import tree_parent
from workbench.undo import copy_scene_types, stage_snapshot, current_revision, undo_push, undo_seal_coalesce
from workbench.state_fmt import fmt_str, fmt_bytes


comptime OPEN_SCENE_ACTION: UInt16 = 23


def scene_path(state: EditorWorldState) -> Array[UInt8, 40]:
    var path = Array[UInt8, 40](fill=0)
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(path.unsafe_ptr()))
    var n = 0
    if state.document.name_len == 0:
        fmt_str(ptr, n, 31, "scene")
    else:
        fmt_bytes(ptr, n, 31, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.document.name))), Int(state.document.name_len))
    fmt_str(ptr, n, 39, ".mscene")
    return path^


def pie_destroy(mut state: EditorWorldState, free_fn: FreePagesFn):
    physics_world_destroy(state.physics, free_fn)
    if state.pie_snapshot_ptr != 0 and state.pie_snapshot_cap > 0:
        free_fn(
            OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(state.pie_snapshot_ptr)),
            state.pie_snapshot_cap,
        )
    state.pie_snapshot_ptr = 0
    state.pie_snapshot_cap = 0
    if state.pie_authored.entities_ptr != 0:
        ecs_world_destroy(state.pie_authored, free_fn)
        state.pie_authored = EcsWorld.empty()


def _pie_populate_physics(mut state: EditorWorldState, world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    physics_world_destroy(state.physics, free_fn)
    if state.pie_physics_enabled == 0:
        return True
    if physics_world_init(state.physics, alloc_fn, max(Int(world.alive_entity_count) + 64, 256), 2.0) != 0:
        return False
    _ = physics_spawn_body(state.physics, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.25, 0.7))
    var ents = world.entities()
    for idx in range(1, Int(world.next_entity_index)):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive() or rec.slab_ptr == 0:
            continue
        var eid = make_entity_id(UInt32(idx), rec.generation)
        var s = rec.slab_ptr
        var r = Int(rec.row_in_slab)
        var hdr = slab_header(s)[]
        # Transform-only groups, cameras and lights do not own collision shapes.
        if (hdr.comp_mask & (COMP_RENDER | COMP_VELOCITY)) == 0 or (hdr.comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0:
            continue
        if not slab_has_col(hdr, COL_LOCAL_X):
            continue
        var pose = ecs_get_telemetry(world, eid)
        var px = pose.world_x
        var py = pose.world_y
        var pz = pose.world_z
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
    return True


def _impact_material(state: EditorWorldState, a: UInt64, b: UInt64) -> Int32:
    from audio import AUDIO_MAT_METAL, AUDIO_MAT_STONE

    # Prefer the struck surface. The implicit ground plane has no entity.
    for side in range(2):
        var eid = b if side == 0 else a
        if eid == 0 or not ecs_is_alive(state.ecs, eid):
            continue
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_PACKED_META):
            continue
        var slot = unpack_material_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)])
        # Titanium, brass and native bronze. Published pack handles are opaque.
        if not state.materials.published and (slot == 1 or slot == 2 or (slot == 9 and state.meshes.builtin_pool)):
            return AUDIO_MAT_METAL
        return AUDIO_MAT_STONE
    return AUDIO_MAT_STONE


def _step_impacts(mut state: EditorWorldState, dt_sec: Float32):
    # After staging, Stop owns the original world. Reuse snapshot scratch to
    # index the previous tick's contact partners before physics overwrites them.
    var n = state.physics.high_water
    var prev = Int(state.physics.stats.contact_count)
    var contacts = state.physics.contacts_ptr()
    if n <= 0 or state.pie_snapshot_ptr == 0 or UInt64((n + 2 * prev) * 4) > state.pie_snapshot_cap:
        prev = 0
    if prev > 0:
        var pairs = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(state.pie_snapshot_ptr))
        for i in range(n):
            pairs[unsafe_offset=i] = 0
        for i in range(prev):
            var c = contacts[unsafe_offset=i]
            # Sum modulo n and the smaller index uniquely identify an unordered pair.
            var bucket = (Int(c.body_a) + Int(c.body_b)) % n
            var edge = n + 2 * i
            pairs[unsafe_offset=edge] = min(c.body_a, c.body_b)
            pairs[unsafe_offset=edge + 1] = pairs[unsafe_offset=bucket]
            pairs[unsafe_offset=bucket] = UInt32(edge)

    physics_step(state.physics, dt_sec)
    var flags = state.physics.u32_col(state.physics.off_flags)
    var entities = state.physics.u64_col(state.physics.off_entity)
    for i in range(Int(state.physics.stats.contact_count)):
        var c = contacts[unsafe_offset=i]
        var a = Int(c.body_a)
        var b = Int(c.body_b)
        if c.normal_impulse <= 0 or ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_TRIGGER) != 0:
            continue
        if prev > 0:
            var pairs = Pointer[UInt32, ImmUntrackedOrigin](unsafe_from_address=Int(state.pie_snapshot_ptr))
            var edge = Int(pairs[unsafe_offset=(a + b) % n])
            while edge != 0 and pairs[unsafe_offset=edge] != UInt32(min(a, b)):
                edge = Int(pairs[unsafe_offset=edge + 1])
            if edge != 0:
                continue
        var mat = _impact_material(state, entities[unsafe_offset=a], entities[unsafe_offset=b])
        _ = audio_trigger_modal_impact(state.audio, mat, Vec3f(c.px, c.py, c.pz), c.normal_impulse)


def pie_step_physics(mut state: EditorWorldState, dt_sec: Float32):
    """Steps Play-in-Editor SoA physics, triggers modal impact audio on contacts, and syncs awake bodies."""
    if state.mode != EDITOR_MODE_PLAY or state.pie_physics_enabled == 0 or state.physics.storage_ptr == 0:
        return
    _step_impacts(state, dt_sec)
    var wfl = state.physics.u32_col(state.physics.off_flags)
    var went = state.physics.u64_col(state.physics.off_entity)
    var wpx = state.physics.f32_col(state.physics.off_px)
    var wpy = state.physics.f32_col(state.physics.off_py)
    var wpz = state.physics.f32_col(state.physics.off_pz)
    # Publish simulated parent positions first, independent of body allocation order.
    for idx in range(state.physics.high_water):
        var flags = wfl[unsafe_offset=idx]
        if (flags & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
            continue
        var id = went[unsafe_offset=idx]
        if id == 0 or not ecs_is_alive(state.ecs, id):
            continue
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(id))]
        if rec.slab_ptr != 0 and slab_has_col(slab_header(rec.slab_ptr)[], COL_WORLD_X):
            var row = Int(rec.row_in_slab)
            slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=row] = wpx[unsafe_offset=idx]
            slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=row] = wpy[unsafe_offset=idx]
            slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=row] = wpz[unsafe_offset=idx]

    for idx in range(state.physics.high_water):
        var flg = wfl[unsafe_offset=idx]
        if (flg & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT):
            continue
        if (flg & BODY_FLAG_SLEEPING) != 0:
            continue
        var px = wpx[unsafe_offset=idx]
        var py = wpy[unsafe_offset=idx]
        var pz = wpz[unsafe_offset=idx]
        var eid = went[unsafe_offset=idx]
        if eid != 0 and ecs_is_alive(state.ecs, eid):
            var parent = tree_parent(state.ecs, eid)
            if parent != INVALID_ENTITY:
                var origin = ecs_get_telemetry(state.ecs, parent)
                px -= origin.world_x
                py -= origin.world_y
                pz -= origin.world_z
            ecs_set_local_pos(state.ecs, eid, px, py, pz)
        wfl[unsafe_offset=idx] = flg & ~BODY_FLAG_DIRTY_OUT


def pie_mark_synced_positions(mut state: EditorWorldState):
    """Mark current rows after the project tick, which may have moved an entity."""
    if state.mode != EDITOR_MODE_PLAY or state.pie_physics_enabled == 0 or state.physics.storage_ptr == 0:
        return
    var wfl = state.physics.u32_col(state.physics.off_flags)
    var went = state.physics.u64_col(state.physics.off_entity)
    for idx in range(state.physics.high_water):
        var flags = wfl[unsafe_offset=idx]
        if (flags & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
            continue
        var id = went[unsafe_offset=idx]
        if id == 0 or not ecs_is_alive(state.ecs, id):
            continue
        var idx_entity = Int(entity_index(id))
        var rec = state.ecs.entities()[unsafe_offset=idx_entity]
        if rec.slab_ptr != 0 and (slab_header(rec.slab_ptr)[].comp_mask & COMP_VELOCITY) != 0:
            # Even sleeping bodies own their positions until the next physics step.
            state.ecs.entities()[unsafe_offset=idx_entity].depth_and_alive |= ENTITY_FLAG_POSITION_SYNCED
            slab_header(rec.slab_ptr)[].synced_entities_ptr = state.ecs.entities_ptr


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
    sandbox.root_entity_id = state.ecs.root_entity_id
    state.pie_saved_selected = state.selected_entity_id
    state.pie_authored = state.ecs.copy()
    state.ecs = sandbox^
    state.pie_step_once = False
    state.mode = EDITOR_MODE_PLAY
    state.ecs.sim_running = 1
    state.layout_dirty = 1
    editor_set_status(state, "Playing")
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
    if state.pie_authored.entities_ptr == 0:
        state.mode = EDITOR_MODE_PAUSED
        state.ecs.sim_running = 0
        editor_set_status(state, "Stop failed. Original scene unavailable", LOG_ERR)
        return False
    physics_world_destroy(state.physics, free_fn)
    audio_reset_playback(state.audio)
    ecs_world_destroy(state.ecs, free_fn)
    state.ecs = state.pie_authored.copy()
    state.pie_authored = EcsWorld.empty()
    state.pie_step_once = False
    state.mode = EDITOR_MODE_EDIT
    state.ecs.sim_running = 0
    state.cam_anim_active = 0
    ecs_mark_all_sim_dirty(state.ecs)
    state.selected_entity_id = state.pie_saved_selected if ecs_is_alive(state.ecs, state.pie_saved_selected) else state.ecs.root_entity_id
    state.layout_dirty = 1
    editor_set_status(state, "Editing original scene")
    return True


def build_mscene_camera(state: EditorWorldState) -> MsceneCamera:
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


def restore_scene_camera(mut state: EditorWorldState, cam: MsceneCamera):
    state.cam_anim_active = 0
    state.pending_pick_click = 0
    state.has_previous_orbit = False
    state.ecs.cam_yaw = cam.yaw
    state.ecs.cam_pitch = cam.pitch
    state.ecs.cam_dist = cam.dist
    state.ecs.cam_target_x = cam.target_x
    state.ecs.cam_target_y = cam.target_y
    state.ecs.cam_target_z = cam.target_z


def camera_changed(state: EditorWorldState, cam: MsceneCamera) -> Bool:
    return (
        state.ecs.cam_yaw != cam.yaw or state.ecs.cam_pitch != cam.pitch or state.ecs.cam_dist != cam.dist
        or state.ecs.cam_target_x != cam.target_x or state.ecs.cam_target_y != cam.target_y
        or state.ecs.cam_target_z != cam.target_z
    )


def document_dirty(state: EditorWorldState) -> Bool:
    return (
        current_revision(state.undo) != state.document.saved or state.document.flags() != state.document.saved_flags
        or camera_changed(state, state.document.saved_camera)
    )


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
    if ecs_world_init(incoming, alloc_fn, 0, Int(state.ecs.max_entities), free_fn) != 0:
        return False
    if not copy_scene_types(state.ecs, incoming, alloc_fn, free_fn):
        ecs_world_destroy(incoming, free_fn)
        return False
    var root = ecs_spawn_archetype(
        incoming, alloc_fn, free_fn, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 0, 0, 0,
    )
    if root == INVALID_ENTITY or incoming.wave_slots()[unsafe_offset=Int(entity_index(root))] == 0:
        ecs_world_destroy(incoming, free_fn)
        return False
    incoming.root_entity_id = root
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
    frame.sirius_guiding_enabled = state.document.guiding
    state.cam_anim_active = 0
    state.pending_pick_click = 0
    state.has_previous_orbit = False
    state.tree_selection.clear()
    state.selected_entity_id = root
    state.hovered_entity_id = INVALID_ENTITY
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
    if frame.io_table_ptr == 0:
        editor_set_status(state, "Save failed: no HostIoTable", LOG_ERR)
        return VFS_ERR_NULL
    var io_tbl = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]

    # A Save command may run before the next frame propagates a parent's transform.
    _ = ecs_propagate_waves(state.ecs, True)
    # Idle ticks advance the live change clock. Keep the saved ECS revision's epoch
    # stable across repeated saves without rewinding that clock.
    var header = state.ecs.copy()
    if state.document.saved_epoch != 0 and current_revision(state.undo) == state.document.saved:
        header.change_epoch = state.document.saved_epoch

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
        snap_len = ecs_world_snapshot_save(header, snap_ptr, snap_cap, True)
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

    state.document.guiding = frame.sirius_guiding_enabled
    var sirius_flags = state.document.flags()

    var s_opt = Optional[Pointer[MsceneSchemaEntry, ImmAnyOrigin]](
        Pointer[MsceneSchemaEntry, ImmAnyOrigin](unsafe_from_address=Int(schema_mem.value()))
    ) if s_cnt > 0 else None
    var p_opt = Optional[Pointer[UInt8, ImmAnyOrigin]](
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(snap_ptr))
    )
    var rc = mscene_save_io(
        io_tbl.write_file_fn, alloc_fn, free_fn, path_cstr,
        build_mscene_camera(state), sirius_flags, MSCENE_ENV_SKY_ENABLED,
        s_opt, s_cnt, p_opt, snap_len, create_only,
    )
    free_fn(schema_mem.value(), schema_bytes)
    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap_ptr)), snap_cap)
    if rc == VFS_OK:
        undo_seal_coalesce(state.undo)
        if not recovery:
            _mark_saved(state, header.change_epoch)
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
    if frame.io_table_ptr == 0:
        editor_set_status(state, "Load failed: no HostIoTable", LOG_ERR)
        return VFS_ERR_NULL
    var io_tbl = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]

    var view = MsceneView.empty()
    var alloc_ptr: UInt64 = 0
    var alloc_bytes: UInt64 = 0
    var rc = mscene_load_io(
        io_tbl.read_file_fn, alloc_fn, free_fn, path_cstr,
        mscene_required_size(MSCENE_MAX_SCHEMAS, UNDO_MAX_SNAP_BYTES), view, alloc_ptr, alloc_bytes,
    )
    if rc != VFS_OK:
        editor_set_status(state, "Load failed (missing/corrupt)", LOG_WARN)
        return rc
    # The scene container also holds the camera and component schemas.
    if view.payload_size > UNDO_MAX_SNAP_BYTES:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
        editor_set_status(state, "Load failed: snapshot overflow", LOG_ERR)
        return VFS_ERR_OVERFLOW

    if state.mode != EDITOR_MODE_EDIT and not pie_stop(state, alloc_fn, free_fn):
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
        return VFS_ERR_CORRUPT

    # Do not destroy the live scene until the entire incoming world and
    # the undo entry for reopening it are ready.
    var incoming = EcsWorld.empty()
    var ok = stage_snapshot(state.ecs, incoming, alloc_fn, free_fn, view.payload_ptr, view.payload_size)
    if ok:
        ok = undo_push(state.undo, incoming, incoming.root_entity_id, alloc_fn, free_fn, 0, OPEN_SCENE_ACTION)
        if not ok:
            ecs_world_destroy(incoming, free_fn)
    if ok:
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
        state.selected_entity_id = state.ecs.root_entity_id
        if not recovery:
            _mark_saved(state, state.ecs.change_epoch)
        state.layout_dirty = 1
        editor_set_status(state, "Scene opened")
    else:
        editor_set_status(state, "Load failed: invalid snapshot", LOG_ERR)

    if alloc_ptr != 0 and alloc_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
    return VFS_OK if ok else VFS_ERR_CORRUPT


def scene_save_default(
    mut state: EditorWorldState, frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    create_only: Bool = False,
) -> Int32:
    if state.document.untitled:
        editor_set_status(state, "Choose a scene name first", LOG_WARN)
        return VFS_ERR_NULL
    var p = document_path(state)
    var rc = scene_save_mscene_path(
        state, frame, alloc_fn, free_fn,
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p.unsafe_ptr())), create_only=create_only,
    )
    _ = p.unsafe_ptr()
    return rc


def scene_load_default(
    mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Int32:
    if state.document.untitled:
        editor_set_status(state, "Choose a scene name first", LOG_WARN)
        return VFS_ERR_NULL
    var p = document_path(state)
    var rc = scene_load_mscene_path(
        state, frame, alloc_fn, free_fn,
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p.unsafe_ptr())),
    )
    _ = p.unsafe_ptr()
    return rc

def document_path(state: EditorWorldState) -> Array[UInt8, 304]:
    var file = scene_path(state)
    var leaf = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(file.unsafe_ptr()))
    var n = 0
    while n < 39 and leaf[unsafe_offset=n] != 0: n += 1
    var path = state.document.project.path(leaf, n)
    _ = file.unsafe_ptr()
    return path^


def open_project(
    mut state: EditorWorldState, mut frame: FrameState, length: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var project = ProjectSpec.empty()
    var request = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.project_request)))
    if not read_project(project, frame.io_table_ptr, request, length):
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
