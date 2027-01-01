from std.benchmark import keep
from std.memory import OpaquePointer
from std.ffi import external_call
from std.math import cos, sin, sqrt
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite
from std.utils import StaticTuple
from anim_runtime.skin_cues import AnimCue
from anim_runtime.skin_runtime import SkinRuntime
from input import InputActionMap
from abi.host import FileTable, FrameState, GlbImport, GlbInstance, GlbMesh, HostIoTable, HostRenderTable, StreamTable
from math.vec import PI, TILE_WIDTH, TileF32
from math.xform import (
    AabbTile,
    FrustumSIMD,
    Mat3x4,
    Mat3x4Tile,
    Quat,
    QuatTile,
    aabb_overlap_tile,
    aabb_sphere_overlap_tile,
    aabb_transform_tile,
    frustum_test_aabb_tile,
    mat3x4_mul_tile,
    quat_from_yaw_tile,
    quat_mul_tile,
    quat_nlerp_tile,
    quat_normalize_tile,
    quat_rotate_vec3_tile,
    quat_to_mat3x4_tile,
    sincos_tile_fast,
    verify_xform_layouts,
)
from spatial import (
    INVALID_SPATIAL_SLOT,
    SpatialGrid,
    spatial_destroy,
    spatial_init,
    spatial_insert_batch,
    spatial_insert_entity,
    spatial_lookup_slot,
    spatial_query_aabb_simd,
    spatial_query_sphere_simd,
    spatial_remove_entity,
    spatial_reset_stats,
    spatial_update_entity,
    spatial_update_slot,
    verify_spatial_layouts,
)
from rig_pool import (
    AnimClipAsset,
    AnimRigPool,
    SkeletonAsset,
    anim_advance_times_simd,
    anim_clip_destroy,
    anim_clip_init,
    anim_clip_set_keyframe,
    anim_cull_rigs_frustum_simd,
    anim_evaluate_visible_rigs_simd,
    anim_pool_destroy,
    anim_pool_init,
    anim_pool_palettes,
    anim_pool_set_rig,
    anim_rig_is_visible,
    anim_rig_palette_slot,
    skeleton_destroy,
    skeleton_init,
    skeleton_set_bone,
    verify_anim_layouts,
)
from animation import PoseBuffer, anim_clip_sample_pose, anim_compute_skin_palette
from animation.curves import (
    CURVE_CUBIC_HERMITE,
    CURVE_EASE_IN_OUT,
    CURVE_LINEAR,
    CURVE_STEP,
    WRAP_CLAMP,
    WRAP_LOOP,
    WRAP_PING_PONG,
    ScalarKeyframe,
    TransformKeyframe,
    eval_scalar_curve,
    eval_transform_curve,
    verify_curve_layouts,
)
from ecs import Entity, StateWriter, World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.planar_meta import resource_name_hash, schema_hash_of
from ecs.registry import FIELD_FLAG_UI_READONLY, MAX_RESOURCES, CompMask256
from ecs.slab import (
    COL_PACKED_META, COL_SCALE_X, COL_SCALE_Y, COL_VEL_X, COL_VEL_Y, COL_VEL_Z, COL_YAW, COMP_DISABLED, COMP_HIERARCHY, COMP_PREFAB,
    COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, slab_col_f32, slab_col_u32, unpack_material_id,
    unpack_mesh_asset_id,
)
from ecs.types import AllocPagesFn
from ecs.world import (
    WorldBasis,
    ecs_basis_component,
    ecs_despawn,
    ecs_frame,
    ecs_get_component_field_range,
    ecs_get_planar_fast,
    ecs_get_planar_leaf_ptr,
    ecs_get_resource,
    ecs_get_rotation,
    ecs_get_telemetry,
    ecs_has_component,
    ecs_instantiate_prefab,
    ecs_is_alive,
    ecs_place_entity,
    ecs_propagate_waves,
    ecs_set_local_pos,
    ecs_set_rotation,
    ecs_set_typed,
    ecs_spawn_archetype,
    ecs_transition_component,
    ecs_world_reset,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
)
from ecs.world_memory import _no_alloc
from ecs.world_storage import ecs_claim_resource, ecs_find_resource_by_hash
from scene.gpu_slots import _gpu_slots, scene_gpu_slot_count
from scene.scene_refs import (
    ROLE_MOVE, MeshAssetRef, ecs_bind_role, ecs_ensure_authored_mesh_cid, ecs_ensure_mesh_asset_cid, ecs_get_mesh_asset,
    ecs_ensure_role_bindings_cid, ecs_set_authored_mesh,
)
from scene.scene_runtime import scene_world_init
from scene.scene_components import (
    CAMERA_LIGHT_ARRAY_OFFSET,
    CAMERA_LIGHT_HEADER_OFFSET,
    CAMERA_SUN_AZIMUTH_OFFSET,
    CAMERA_SUN_ELEVATION_OFFSET,
    COLLIDER_BOX,
    COLLIDER_CAPSULE,
    COLLIDER_HULL,
    COLLIDER_NONE,
    COLLIDER_SPHERE,
    COLLIDER_TRIMESH,
    Collider,
    Joint,
    ENV_FLAG_AMBIENT,
    GpuLight64,
    GpuLightEnvHeader32,
    LIGHT_FLAG_ENABLED,
    LIGHT_KIND_DIRECTIONAL,
    LIGHT_KIND_POINT,
    LIGHT_KIND_SPOT,
    PRIM_CAMERA,
    PRIM_CAPSULE,
    PRIM_CUBE,
    PRIM_CYLINDER,
    PRIM_DIR_LIGHT,
    PRIM_EMPTY_GROUP,
    PRIM_PLANE,
    PRIM_POINT_LIGHT,
    PRIM_SPHERE,
    PRIM_SPOT_LIGHT,
    PRIM_TORUS,
    PbrMaterial,
    SceneCamera,
    SceneEnvironment,
    SceneLight,
    SKY_MODE_ATMOSPHERE,
    TONEMAP_AGX,
    ecs_spawn_primitive,
    rhi_lookup_scene_comp_ids,
    rhi_register_scene_components,
    rhi_sync_lights_and_env_counts,
    rhi_sync_world_lights_and_env,
    verify_scene_component_layouts,
)
from scene.scene_camera import CameraView, scene_active_camera, scene_follow_camera
from scene.scene_state import SceneState, scene_set_camera, scene_set_sim_running, scene_state_get, scene_state_set
from renderer.planner import (
    CameraDataGPU, DirtyXformPacket, SceneView, ScreenProj, _pack_dirty_xform_packets_impl,
    build_camera_from_component, build_orbit_camera_gpu, project_world_to_screen, rhi_view_camera,
)
from audio import AUDIO_MAT_GLASS, AUDIO_MAT_WOOD, MalphasAudioWorld, audio_world_destroy, audio_world_init
from audio.modal_voices import MODAL_VOICES_PER_MATERIAL
from scene.acoustic_material import AcousticMaterial
from math.vec import Vec3f
from physics import (
    BODY_FLAG_ALIVE, INVALID_BODY, SHAPE_BOX, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_MESH, SHAPE_SPHERE, PhysicsJointBank,
    PhysicsWorld, body_handle_index, body_handle_make, physics_get_angular_velocity, physics_get_velocity, physics_is_sleeping,
    physics_joint_bank_init, physics_raycast, physics_world_destroy,
)
from physics.world import body_quat, load_vec3
from sim_runtime import (
    HudBuffer,
    LogText,
    MOTION_CAPACITY,
    SessionTape,
    SimClock,
    SimHost,
    SystemsTick,
    find_role,
    get_position,
    glb_object_keys,
    mesh_asset_path_valid,
    rotate_y,
    set_position,
    set_scale,
    set_yaw,
    sim_apply_impulse,
    sim_bind_motion_resource,
    sim_body_of,
    sim_build_physics,
    sim_change_scene,
    sim_clips,
    sim_cues,
    sim_enter_scene,
    sim_joint_travel,
    sim_joints_destroy,
    sim_joints_refused,
    sim_level_colliders_destroy,
    sim_load_game,
    sim_load_mesh_assets,
    sim_load_mscene,
    sim_motions,
    sim_motions_overflowed,
    sim_play_music,
    sim_register_level_hull,
    sim_register_level_mesh,
    sim_restart_authored,
    sim_set_joint,
    sim_set_level_collider,
    sim_set_velocity,
    sim_state_refused,
    sim_step_frame,
    sim_step_physics_with_audio,
    sim_swap_snapshot,
    sim_sync_joints,
    sim_tick,
    sim_tick_project_systems,
    sim_world_destroy,
    translate,
)
from sim_runtime.crossed_cue_resource import (
    CROSSED_CUE_CAPACITY, CrossedCue, sim_bind_crossed_cues, sim_clear_crossed_cues, sim_crossed_cues,
    sim_crossed_cues_overflowed, sim_push_crossed_cue,
)
from sim_runtime.engine_state import sim_save_engine_state
from sim_runtime.level_colliders import LEVEL_REF_FROM_MESH, body_level_address, sim_level_shape
from sim_runtime.mesh_assets import sim_load_mesh_swap
from sim_runtime.project_manifest import ProjectIo, scene_name
from sim_runtime.project_runtime import sim_load_snapshot
from sim_runtime.scene_ids import SCENE_SCHEMA_BYTES, scene_schema_table
from vfs.archive import vfs_fnv1a_64_span
from vfs.scene_fmt import MSCENE_FLAG_STATE, MSCENE_STATE_MAGIC, MsceneCamera, MsceneSchemaEntry, mscene_save_io
from vfs.vfs import VFS_ERR_ALLOC


# --- Exact PAL allocation/free leak tracker (works across abi("C") callbacks) ---

def _tracker_key() -> List[UInt8]:
    # "MALPHAS_P1B_PAL_TRACK\0"
    var k = List[UInt8](capacity=22)
    k.append(77); k.append(65); k.append(76); k.append(80); k.append(72); k.append(65); k.append(83); k.append(95)
    k.append(80); k.append(49); k.append(66); k.append(95); k.append(80); k.append(65); k.append(76); k.append(95)
    k.append(84); k.append(82); k.append(65); k.append(67); k.append(75); k.append(0)
    return k^


def _tracker_get_addr() -> Int:
    var key = _tracker_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var val_addr = external_call["getenv", Int](kp)
    keep(key)
    if val_addr == 0:
        return 0
    var val = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=val_addr)
    var addr: UInt64 = 0
    var i = 0
    while True:
        var ch = val[unsafe_offset=i]
        if ch == 0:
            break
        addr = addr * 10 + UInt64(ch - 48)
        i += 1
    return Int(addr)


def _tracker_begin() -> Pointer[UInt64, MutUntrackedOrigin]:
    var blk_addr = external_call["aligned_alloc", Int](UInt64(64), UInt64(64))
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=blk_addr)
    for i in range(8):
        blk[unsafe_offset=i] = 0
    var addr = UInt64(Int(blk))
    var buf = List[UInt8](capacity=32)
    var rev = List[UInt8](capacity=32)
    for _ in range(32):
        buf.append(0)
        rev.append(0)
    var n = 0
    var tmp = addr
    if tmp == 0:
        rev[0] = 48
        n = 1
    else:
        while tmp > 0:
            rev[n] = UInt8(48 + (tmp % 10))
            tmp //= 10
            n += 1
    for i in range(n):
        buf[i] = rev[n - 1 - i]
    buf[n] = 0
    var key = _tracker_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    _ = external_call["setenv", Int32](kp, vp, Int32(1))
    keep(key)
    keep(buf)
    return blk


def _tracker_end(blk: Pointer[UInt64, MutUntrackedOrigin]):
    var key = _tracker_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    _ = external_call["unsetenv", Int32](kp)
    keep(key)
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(blk)))


def _tracked_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var align = max(UInt64(align_bytes), UInt64(64))
    var eff_size = (size_bytes + align - 1) & ~(align - 1)
    var p_addr = external_call["aligned_alloc", Int](align, eff_size)
    if p_addr == 0:
        return None
    var tr_addr = _tracker_get_addr()
    if tr_addr != 0:
        var tr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr_addr)
        tr[unsafe_offset=0] += 1            # allocs
        tr[unsafe_offset=2] += size_bytes   # live_bytes
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p_addr)


def _tracked_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    var tr_addr = _tracker_get_addr()
    if tr_addr != 0:
        var tr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr_addr)
        tr[unsafe_offset=1] += 1            # frees
        tr[unsafe_offset=2] -= size_bytes   # live_bytes
    external_call["free", NoneType](ptr)


def _tracked_world(max_entities: Int) raises -> World:
    try:
        return World.create(_tracked_alloc, _tracked_free, max_entities)
    except:
        raise Error("World.create failed")


# --- Deterministic LCG PRNG ---

@always_inline
def _lcg_next(mut state: UInt64) -> UInt32:
    state = state * UInt64(6364136223846793005) + UInt64(1442695040888963407)
    return UInt32(state >> 32)


@always_inline
def _lcg_f32(mut state: UInt64) -> Float32:
    return Float32(_lcg_next(state) & 0xFFFFFF) / Float32(16777216.0)


# --- Scalar reference helpers for exact parity checks ---

def _scalar_quat_to_mat3x4(
    qx: Float32, qy: Float32, qz: Float32, qw: Float32,
    px: Float32, py: Float32, pz: Float32,
    sx: Float32, sy: Float32, sz: Float32,
) -> Mat3x4:
    var x2 = qx + qx; var y2 = qy + qy; var z2 = qz + qz
    var xx = qx * x2; var yy = qy * y2; var zz = qz * z2
    var xy = qx * y2; var xz = qx * z2; var yz = qy * z2
    var wx = qw * x2; var wy = qw * y2; var wz = qw * z2
    return Mat3x4(
        (Float32(1.0) - (yy + zz)) * sx, (xy + wz) * sx, (xz - wy) * sx,
        (xy - wz) * sy, (Float32(1.0) - (xx + zz)) * sy, (yz + wx) * sy,
        (xz + wy) * sz, (yz - wx) * sz, (Float32(1.0) - (xx + yy)) * sz,
        px, py, pz,
    )


def _scalar_mat3x4_mul(a: Mat3x4, b: Mat3x4) -> Mat3x4:
    return Mat3x4(
        a.c0x * b.c0x + a.c1x * b.c0y + a.c2x * b.c0z,
        a.c0y * b.c0x + a.c1y * b.c0y + a.c2y * b.c0z,
        a.c0z * b.c0x + a.c1z * b.c0y + a.c2z * b.c0z,
        a.c0x * b.c1x + a.c1x * b.c1y + a.c2x * b.c1z,
        a.c0y * b.c1x + a.c1y * b.c1y + a.c2y * b.c1z,
        a.c0z * b.c1x + a.c1z * b.c1y + a.c2z * b.c1z,
        a.c0x * b.c2x + a.c1x * b.c2y + a.c2x * b.c2z,
        a.c0y * b.c2x + a.c1y * b.c2y + a.c2y * b.c2z,
        a.c0z * b.c2x + a.c1z * b.c2y + a.c2z * b.c2z,
        a.c0x * b.c3x + a.c1x * b.c3y + a.c2x * b.c3z + a.c3x,
        a.c0y * b.c3x + a.c1y * b.c3y + a.c2y * b.c3z + a.c3y,
        a.c0z * b.c3x + a.c1z * b.c3y + a.c2z * b.c3z + a.c3z,
    )


def _verify_query_hits(
    out_p: Pointer[UInt64, MutUntrackedOrigin],
    got_n: Int,
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    seen_p: Pointer[UInt32, MutUntrackedOrigin],
    n: Int,
    cur_check: UInt32,
) -> Tuple[Bool, UInt64, UInt64]:
    var gx: UInt64 = 0
    var gs: UInt64 = 0
    for i in range(got_n):
        var eid = out_p[unsafe_offset=i]
        var idx = Int(eid & 0xFFFFFFFF)
        if idx >= n or eids_p[unsafe_offset=idx] != eid or seen_p[unsafe_offset=idx] == cur_check:
            return (False, 0, 0)
        seen_p[unsafe_offset=idx] = cur_check
        gx ^= eid
        gs += eid
    return (True, gx, gs)


def _brute_aabb_ref(
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    mx0: Pointer[Float32, MutUntrackedOrigin], my0: Pointer[Float32, MutUntrackedOrigin], mz0: Pointer[Float32, MutUntrackedOrigin],
    mx1: Pointer[Float32, MutUntrackedOrigin], my1: Pointer[Float32, MutUntrackedOrigin], mz1: Pointer[Float32, MutUntrackedOrigin],
    n: Int,
    qx0: Float32, qy0: Float32, qz0: Float32, qx1: Float32, qy1: Float32, qz1: Float32,
) -> Tuple[Int, UInt64, UInt64]:
    var rn = 0
    var rx: UInt64 = 0
    var rs: UInt64 = 0
    for i in range(n):
        if (
            mx0[unsafe_offset=i] <= qx1 and mx1[unsafe_offset=i] >= qx0
            and my0[unsafe_offset=i] <= qy1 and my1[unsafe_offset=i] >= qy0
            and mz0[unsafe_offset=i] <= qz1 and mz1[unsafe_offset=i] >= qz0
        ):
            var e = eids_p[unsafe_offset=i]
            rn += 1
            rx ^= e
            rs += e
    return (rn, rx, rs)


def _brute_sphere_ref(
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    mx0: Pointer[Float32, MutUntrackedOrigin], my0: Pointer[Float32, MutUntrackedOrigin], mz0: Pointer[Float32, MutUntrackedOrigin],
    mx1: Pointer[Float32, MutUntrackedOrigin], my1: Pointer[Float32, MutUntrackedOrigin], mz1: Pointer[Float32, MutUntrackedOrigin],
    n: Int,
    cx: Float32, cy: Float32, cz: Float32, r2: Float32,
) -> Tuple[Int, UInt64, UInt64]:
    var rn = 0
    var rx: UInt64 = 0
    var rs: UInt64 = 0
    for i in range(n):
        var px = min(max(cx, mx0[unsafe_offset=i]), mx1[unsafe_offset=i])
        var py = min(max(cy, my0[unsafe_offset=i]), my1[unsafe_offset=i])
        var pz = min(max(cz, mz0[unsafe_offset=i]), mz1[unsafe_offset=i])
        var dx = cx - px; var dy = cy - py; var dz = cz - pz
        if dx * dx + dy * dy + dz * dz <= r2:
            var e = eids_p[unsafe_offset=i]
            rn += 1
            rx ^= e
            rs += e
    return (rn, rx, rs)


def _mat3x4_is_close(got: Mat3x4, exp: Mat3x4, tol: Float32) -> Bool:
    return (
        abs(got.c0x - exp.c0x) <= tol and abs(got.c0y - exp.c0y) <= tol and abs(got.c0z - exp.c0z) <= tol
        and abs(got.c1x - exp.c1x) <= tol and abs(got.c1y - exp.c1y) <= tol and abs(got.c1z - exp.c1z) <= tol
        and abs(got.c2x - exp.c2x) <= tol and abs(got.c2y - exp.c2y) <= tol and abs(got.c2z - exp.c2z) <= tol
        and abs(got.c3x - exp.c3x) <= tol and abs(got.c3y - exp.c3y) <= tol and abs(got.c3z - exp.c3z) <= tol
    )


def _assert_mat3x4_close(got: Mat3x4, exp: Mat3x4, tol: Float64 = 1e-5) raises:
    if not _mat3x4_is_close(got, exp, Float32(tol)):
        assert_almost_equal(got.c0x, exp.c0x, atol=tol)
        assert_almost_equal(got.c0y, exp.c0y, atol=tol)
        assert_almost_equal(got.c0z, exp.c0z, atol=tol)
        assert_almost_equal(got.c1x, exp.c1x, atol=tol)
        assert_almost_equal(got.c1y, exp.c1y, atol=tol)
        assert_almost_equal(got.c1z, exp.c1z, atol=tol)
        assert_almost_equal(got.c2x, exp.c2x, atol=tol)
        assert_almost_equal(got.c2y, exp.c2y, atol=tol)
        assert_almost_equal(got.c2z, exp.c2z, atol=tol)
        assert_almost_equal(got.c3x, exp.c3x, atol=tol)
        assert_almost_equal(got.c3y, exp.c3y, atol=tol)
        assert_almost_equal(got.c3z, exp.c3z, atol=tol)


# ==============================================================================
# Test 1: xform.mojo - sincos_tile_fast accuracy (< 2e-7)
# ==============================================================================
def test_xform_sincos_accuracy() raises:
    verify_xform_layouts()
    verify_spatial_layouts()
    verify_anim_layouts()

    var max_sin_err: Float64 = 0.0
    var max_cos_err: Float64 = 0.0
    # 2,000 points spanning [-100*pi, 100*pi]
    var n_tiles = 250
    for t in range(n_tiles):
        var vx = TileF32(0.0)
        for lane in range(TILE_WIDTH):
            var idx = t * TILE_WIDTH + lane
            var frac = Float64(idx) / Float64(n_tiles * TILE_WIDTH - 1)
            vx[lane] = Float32((frac * 2.0 - 1.0) * 100.0 * Float64(PI))
        var sc = sincos_tile_fast(vx)
        for lane in range(TILE_WIDTH):
            var x64 = Float64(vx[lane])
            var es = abs(Float64(sc[0][lane]) - sin(x64))
            var ec = abs(Float64(sc[1][lane]) - cos(x64))
            if es > max_sin_err:
                max_sin_err = es
            if ec > max_cos_err:
                max_cos_err = ec

    # Also test cardinal angles & large magnitudes
    var special = TileF32(0.0, PI * 0.5, -PI * 0.5, PI, -PI, 2.0 * PI, 500.0, -500.0)
    var sp_sc = sincos_tile_fast(special)
    for lane in range(TILE_WIDTH):
        var x64 = Float64(special[lane])
        var es = abs(Float64(sp_sc[0][lane]) - sin(x64))
        var ec = abs(Float64(sp_sc[1][lane]) - cos(x64))
        assert_true(es < 2e-7)
        assert_true(ec < 2e-7)

    assert_true(max_sin_err < 2e-7)
    assert_true(max_cos_err < 2e-7)


# ==============================================================================
# Test 2: xform.mojo - QuatTile + Mat3x4Tile exact parity & shortest-path NLERP
# ==============================================================================
def test_xform_quat_and_mat3x4_parity() raises:
    # Degenerate zero quaternion normalization -> identity (0, 0, 0, 1)
    var q_deg = quat_normalize_tile(QuatTile(
        TileF32(0.0, 2.0, 0.0, 0.0, 1.0, 3.0, -4.0, 0.0),
        TileF32(0.0, 0.0, 3.0, 0.0, 2.0, 4.0, 0.0, 0.0),
        TileF32(0.0, 0.0, 0.0, 4.0, 3.0, 0.0, 3.0, 0.0),
        TileF32(0.0, 0.0, 0.0, 0.0, 4.0, 0.0, 0.0, 0.0),
    ))
    assert_almost_equal(q_deg.w[0], Float32(1.0), atol=1e-6)
    assert_almost_equal(q_deg.w[7], Float32(1.0), atol=1e-6)
    assert_almost_equal(q_deg.x[1], Float32(1.0), atol=1e-6)
    assert_almost_equal(q_deg.y[2], Float32(1.0), atol=1e-6)
    assert_almost_equal(q_deg.z[3], Float32(1.0), atol=1e-6)

    # Shortest-path NLERP sign flip: nlerp(a, -b, t) must equal nlerp(a, b, t)
    var yaw_a = TileF32(0.0, 0.2, 0.5, 1.0, -0.4, 2.1, -1.7, 0.9)
    var yaw_b = yaw_a + TileF32(0.3, -0.25, 0.4, -0.5, 0.6, -0.35, 0.2, -0.15)
    var qa = quat_from_yaw_tile(yaw_a)
    var qb = quat_from_yaw_tile(yaw_b)
    var qb_neg = QuatTile(-qb.x, -qb.y, -qb.z, -qb.w)
    var t_vec = TileF32(0.0, 0.15, 0.35, 0.5, 0.65, 0.8, 0.95, 1.0)
    var n_pos = quat_nlerp_tile(qa, qb, t_vec)
    var n_neg = quat_nlerp_tile(qa, qb_neg, t_vec)
    for lane in range(TILE_WIDTH):
        # Shortest path guarantees positive dot and identical quaternion!
        var dot = (
            n_pos.x[lane] * n_neg.x[lane] + n_pos.y[lane] * n_neg.y[lane]
            + n_pos.z[lane] * n_neg.z[lane] + n_pos.w[lane] * n_neg.w[lane]
        )
        assert_almost_equal(abs(dot), Float32(1.0), atol=1e-5)
        assert_almost_equal(n_pos.x[lane], n_neg.x[lane], atol=1e-5)
        assert_almost_equal(n_pos.y[lane], n_neg.y[lane], atol=1e-5)
        assert_almost_equal(n_pos.z[lane], n_neg.z[lane], atol=1e-5)
        assert_almost_equal(n_pos.w[lane], n_neg.w[lane], atol=1e-5)

    # quat_mul_tile + quat_rotate_vec3_tile consistency with matrix rotation
    var rng: UInt64 = 0x123456789ABCDEF
    # Two axes of any length give the quaternion back, in each of its four quadrants. Parallel ones give the identity.
    for i in range(200):
        var q = Quat(_lcg_f32(rng) - 0.5, _lcg_f32(rng) - 0.5, _lcg_f32(rng) - 0.5, (_lcg_f32(rng) - 0.5) * Float32(0.0 if i % 4 == 0 else 1.0)).normalized()
        var x = q.rotate_vec3(Vec3f(1, 0, 0)); var y = q.rotate_vec3(Vec3f(0, 1, 0))
        assert_almost_equal(abs(Quat.from_axes(x * 4.0, y * 0.1 + x * 0.3).dot(q)), Float32(1.0), atol=1e-5)
        assert_equal(Quat.from_axes(x, x * -2.0).w, Float32(1.0))
        # Pitch, yaw and roll come back. Looking straight up or down, the rotation does.
        var a = Vec3f((_lcg_f32(rng) - 0.5) * 3.1, (_lcg_f32(rng) - 0.5) * 6.2, (_lcg_f32(rng) - 0.5) * 6.2)
        assert_true((Quat.from_angles(a.x, a.y, a.z).angles() - a).length() < 2e-3)
        var up = Quat.from_angles(PI * Float32(0.5 if i % 2 == 0 else -0.5), a.y, a.z)
        a = up.angles()
        assert_almost_equal(abs(Quat.from_angles(a.x, a.y, a.z).dot(up)), Float32(1.0), atol=1e-5)
    var p_q = QuatTile(TileF32(0.0), TileF32(0.0), TileF32(0.0), TileF32(1.0))
    var c_q = QuatTile(TileF32(0.0), TileF32(0.0), TileF32(0.0), TileF32(1.0))
    var p_px = TileF32(0.0); var p_py = TileF32(0.0); var p_pz = TileF32(0.0)
    var p_sx = TileF32(1.0); var p_sy = TileF32(1.0); var p_sz = TileF32(1.0)
    var c_px = TileF32(0.0); var c_py = TileF32(0.0); var c_pz = TileF32(0.0)
    var c_sx = TileF32(1.0); var c_sy = TileF32(1.0); var c_sz = TileF32(1.0)
    for lane in range(TILE_WIDTH):
        p_q.x[lane] = _lcg_f32(rng) * 2.0 - 1.0
        p_q.y[lane] = _lcg_f32(rng) * 2.0 - 1.0
        p_q.z[lane] = _lcg_f32(rng) * 2.0 - 1.0
        p_q.w[lane] = _lcg_f32(rng) * 2.0 - 1.0
        c_q.x[lane] = _lcg_f32(rng) * 2.0 - 1.0
        c_q.y[lane] = _lcg_f32(rng) * 2.0 - 1.0
        c_q.z[lane] = _lcg_f32(rng) * 2.0 - 1.0
        c_q.w[lane] = _lcg_f32(rng) * 2.0 - 1.0
        p_px[lane] = (_lcg_f32(rng) - 0.5) * 20.0
        p_py[lane] = (_lcg_f32(rng) - 0.5) * 20.0
        p_pz[lane] = (_lcg_f32(rng) - 0.5) * 20.0
        p_sx[lane] = 0.5 + _lcg_f32(rng) * 2.0
        p_sy[lane] = 0.5 + _lcg_f32(rng) * 2.0
        p_sz[lane] = 0.5 + _lcg_f32(rng) * 2.0
        c_px[lane] = (_lcg_f32(rng) - 0.5) * 10.0
        c_py[lane] = (_lcg_f32(rng) - 0.5) * 10.0
        c_pz[lane] = (_lcg_f32(rng) - 0.5) * 10.0
        c_sx[lane] = 0.5 + _lcg_f32(rng) * 1.5
        c_sy[lane] = 0.5 + _lcg_f32(rng) * 1.5
        c_sz[lane] = 0.5 + _lcg_f32(rng) * 1.5
    p_q = quat_normalize_tile(p_q)
    c_q = quat_normalize_tile(c_q)

    # Check R(p_q * c_q) * v == quat_rotate_vec3_tile(p_q * c_q, v)
    var q_prod = quat_mul_tile(p_q, c_q)
    var vx = TileF32(1.0, -2.0, 0.5, 3.0, -1.5, 0.25, 4.0, -0.75)
    var vy = TileF32(0.5, 1.0, -3.0, 0.2, 2.5, -1.2, 0.1, 3.3)
    var vz = TileF32(-1.0, 0.5, 2.0, -2.5, 0.8, 3.1, -1.7, 0.4)
    var rot_v = quat_rotate_vec3_tile(q_prod, vx, vy, vz)
    var m_rot = quat_to_mat3x4_tile(
        q_prod, TileF32(0.0), TileF32(0.0), TileF32(0.0), TileF32(1.0), TileF32(1.0), TileF32(1.0)
    )
    for lane in range(TILE_WIDTH):
        var ml = m_rot.extract_lane(lane)
        var mx = ml.c0x * vx[lane] + ml.c1x * vy[lane] + ml.c2x * vz[lane]
        var my = ml.c0y * vx[lane] + ml.c1y * vy[lane] + ml.c2y * vz[lane]
        var mz = ml.c0z * vx[lane] + ml.c1z * vy[lane] + ml.c2z * vz[lane]
        assert_almost_equal(rot_v[0][lane], mx, atol=1e-5)
        assert_almost_equal(rot_v[1][lane], my, atol=1e-5)
        assert_almost_equal(rot_v[2][lane], mz, atol=1e-5)

    # Check quat_to_mat3x4_tile + mat3x4_mul_tile vs scalar reference
    var mp = quat_to_mat3x4_tile(p_q, p_px, p_py, p_pz, p_sx, p_sy, p_sz)
    var mc = quat_to_mat3x4_tile(c_q, c_px, c_py, c_pz, c_sx, c_sy, c_sz)
    var mw = mat3x4_mul_tile(mp, mc)
    for lane in range(TILE_WIDTH):
        var sp = _scalar_quat_to_mat3x4(
            p_q.x[lane], p_q.y[lane], p_q.z[lane], p_q.w[lane],
            p_px[lane], p_py[lane], p_pz[lane], p_sx[lane], p_sy[lane], p_sz[lane],
        )
        var sc = _scalar_quat_to_mat3x4(
            c_q.x[lane], c_q.y[lane], c_q.z[lane], c_q.w[lane],
            c_px[lane], c_py[lane], c_pz[lane], c_sx[lane], c_sy[lane], c_sz[lane],
        )
        var sw = _scalar_mat3x4_mul(sp, sc)
        _assert_mat3x4_close(mw.extract_lane(lane), sw, 1e-4)


# ==============================================================================
# Test 3: xform.mojo - aabb_transform_tile (Arvo) & frustum_test_aabb_tile
# ==============================================================================
def test_xform_aabb_and_frustum() raises:
    # Arvo AABB transform: compare transformed AABB against brute-force 8 transformed corners
    var yaws = TileF32(0.0, PI * 0.25, PI * 0.5, PI * 0.75, -0.6, 1.3, 2.2, -1.9)
    var q = quat_from_yaw_tile(yaws)
    var m = quat_to_mat3x4_tile(
        q,
        TileF32(1.0, -3.0, 5.0, 0.0, 2.0, -4.0, 7.0, -1.0),
        TileF32(2.0, 1.0, -2.0, 4.0, -5.0, 3.0, 0.5, 6.0),
        TileF32(-1.0, 4.0, 0.0, -3.0, 1.5, 2.5, -6.0, 8.0),
        TileF32(1.0, 2.0, -1.5, 0.5, 3.0, -2.0, 1.2, 0.8),
        TileF32(1.0, 0.5, 2.0, -1.0, 1.5, 2.5, -0.7, 1.3),
        TileF32(1.0, 1.5, 0.7, 2.0, -1.2, 0.9, 1.8, -2.5),
    )
    var src = AabbTile(
        TileF32(-1.0, -2.0, 0.0, -1.5, -0.5, -3.0, 1.0, -2.0),
        TileF32(-1.0, -1.0, -2.0, 0.5, -1.0, -0.5, -2.0, -1.5),
        TileF32(-1.0, 0.0, -1.0, -2.0, 0.5, -1.5, -0.5, 1.0),
        TileF32(1.0, 3.0, 2.0, 1.5, 2.5, 1.0, 4.0, 0.5),
        TileF32(1.0, 2.0, 1.0, 3.5, 1.0, 2.5, 0.5, 2.0),
        TileF32(1.0, 2.0, 3.0, 1.0, 2.0, 0.5, 3.5, 4.0),
    )
    var dst = aabb_transform_tile(m, src)
    for lane in range(TILE_WIDTH):
        var ml = m.extract_lane(lane)
        var r_min_x: Float32 = 1e30; var r_min_y: Float32 = 1e30; var r_min_z: Float32 = 1e30
        var r_max_x: Float32 = -1e30; var r_max_y: Float32 = -1e30; var r_max_z: Float32 = -1e30
        for ci in range(8):
            var cx = src.max_x[lane] if (ci & 1) != 0 else src.min_x[lane]
            var cy = src.max_y[lane] if (ci & 2) != 0 else src.min_y[lane]
            var cz = src.max_z[lane] if (ci & 4) != 0 else src.min_z[lane]
            var tx = ml.c0x * cx + ml.c1x * cy + ml.c2x * cz + ml.c3x
            var ty = ml.c0y * cx + ml.c1y * cy + ml.c2y * cz + ml.c3y
            var tz = ml.c0z * cx + ml.c1z * cy + ml.c2z * cz + ml.c3z
            r_min_x = min(r_min_x, tx); r_max_x = max(r_max_x, tx)
            r_min_y = min(r_min_y, ty); r_max_y = max(r_max_y, ty)
            r_min_z = min(r_min_z, tz); r_max_z = max(r_max_z, tz)
        assert_almost_equal(dst.min_x[lane], r_min_x, atol=1e-4)
        assert_almost_equal(dst.min_y[lane], r_min_y, atol=1e-4)
        assert_almost_equal(dst.min_z[lane], r_min_z, atol=1e-4)
        assert_almost_equal(dst.max_x[lane], r_max_x, atol=1e-4)
        assert_almost_equal(dst.max_y[lane], r_max_y, atol=1e-4)
        assert_almost_equal(dst.max_z[lane], r_max_z, atol=1e-4)

    # Frustum culling: inside, outside each of 6 planes, straddling, giant enclosing
    var fr = FrustumSIMD.from_box(-10.0, -10.0, 1.0, 10.0, 10.0, 50.0)
    var test_boxes = AabbTile(
        # lanes: 0=inside, 1=out-left, 2=out-right, 3=out-bottom, 4=out-top, 5=out-near, 6=straddle-far, 7=giant-enclosing
        TileF32(-2.0, -15.0, 11.0, -1.0, -1.0, -1.0, -1.0, -100.0),
        TileF32(-2.0, -1.0, -1.0, -15.0, 11.0, -1.0, -1.0, -100.0),
        TileF32(5.0, 5.0, 5.0, 5.0, 5.0, -5.0, 49.0, -100.0),
        TileF32(2.0, -11.0, 15.0, 1.0, 1.0, 1.0, 1.0, 100.0),
        TileF32(2.0, 1.0, 1.0, -11.0, 15.0, 1.0, 1.0, 100.0),
        TileF32(10.0, 10.0, 10.0, 10.0, 10.0, 0.5, 55.0, 100.0),
    )
    var fmask = frustum_test_aabb_tile(fr, test_boxes)
    assert_true(fmask[0])       # inside
    assert_true(not fmask[1])   # outside left
    assert_true(not fmask[2])   # outside right
    assert_true(not fmask[3])   # outside bottom
    assert_true(not fmask[4])   # outside top
    assert_true(not fmask[5])   # outside near
    assert_true(fmask[6])       # straddling far plane
    assert_true(fmask[7])       # giant enclosing box

    # Also test Gribb-Hartmann from_view_proj (symmetric 90-deg Vulkan perspective looking down -Z, near=1, far=100)
    # Col-major: c0=(1,0,0,0), c1=(0,1,0,0), c2=(0,0,-100/99,-1), c3=(0,0,-100/99,0)
    var f_vp = FrustumSIMD.from_view_proj(
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, Float32(-100.0 / 99.0), -1.0,
        0.0, 0.0, Float32(-100.0 / 99.0), 0.0,
        True,
    )
    # At z = -10, frustum spans x,y in [-10, 10]. At z = +5, behind camera!
    var vp_boxes = AabbTile(
        TileF32(-1.0, 15.0, -1.0, -1.0, -1.0, -12.0, -1.0, -1.0),
        TileF32(-1.0, -1.0, 15.0, -1.0, -1.0, -1.0, -1.0, -1.0),
        TileF32(-11.0, -11.0, -11.0, 2.0, -120.0, -11.0, -50.0, -1.5),
        TileF32(1.0, 18.0, 1.0, 1.0, 1.0, -9.0, 1.0, 1.0),
        TileF32(1.0, 1.0, 18.0, 1.0, 1.0, 1.0, 1.0, 1.0),
        TileF32(-9.0, -9.0, -9.0, 5.0, -110.0, -9.0, -48.0, -0.5),
    )
    var vpm = frustum_test_aabb_tile(f_vp, vp_boxes)
    assert_true(vpm[0])         # centered at z=-10 -> inside
    assert_true(not vpm[1])     # x in [15,18] at z=-10 -> outside right
    assert_true(not vpm[2])     # y in [15,18] at z=-10 -> outside top
    assert_true(not vpm[3])     # z in [2,5] -> behind camera
    assert_true(not vpm[4])     # z in [-120,-110] -> beyond far=100
    assert_true(vpm[5])         # straddling left plane at z=-10
    assert_true(vpm[6])         # centered at z=-49 -> inside
    assert_true(vpm[7])         # straddling near plane z=-1 -> inside

    # AABB & sphere overlap primitives
    var a1 = AabbTile(TileF32(0.0), TileF32(0.0), TileF32(0.0), TileF32(2.0), TileF32(2.0), TileF32(2.0))
    var b1 = AabbTile(
        TileF32(1.0, 2.0, 2.01, -3.0, 0.0, 0.0, 0.0, 1.99),
        TileF32(1.0, 0.0, 0.0, 0.0, 2.01, 0.0, 0.0, 0.0),
        TileF32(1.0, 0.0, 0.0, 0.0, 0.0, 2.01, -2.5, 0.0),
        TileF32(3.0, 4.0, 4.0, -1.0, 2.0, 2.0, 2.0, 3.0),
        TileF32(3.0, 2.0, 2.0, 2.0, 4.0, 2.0, 2.0, 2.0),
        TileF32(3.0, 2.0, 2.0, 2.0, 2.0, 4.0, -0.1, 2.0),
    )
    var om = aabb_overlap_tile(a1, b1)
    assert_true(om[0] and om[1] and (not om[2]) and (not om[3]) and (not om[4]) and (not om[5]) and (not om[6]) and om[7])
    var sm = aabb_sphere_overlap_tile(
        b1, TileF32(0.0), TileF32(0.0), TileF32(0.0), TileF32(4.0)
    )
    assert_true(sm[0] and sm[1] and (not sm[2]) and sm[3] and (not sm[4]) and (not sm[5]) and sm[6] and sm[7])


# ==============================================================================
# Test 4: spatial.mojo - 50,000 entities, 5% moving, 100% brute-force parity + 0 leaks
# ==============================================================================
def test_spatial_50k_parity_and_leaks() raises:
    var tr = _tracker_begin()
    var grid = SpatialGrid.empty()
    comptime N: Int = 50000
    assert_true(spatial_init(grid, _tracked_alloc, N, Float32(4.0), Float32(0.15)))
    assert_true(tr[unsafe_offset=0] >= 1)

    var eids = List[UInt64](capacity=N)
    var min_x = List[Float32](capacity=N); var min_y = List[Float32](capacity=N); var min_z = List[Float32](capacity=N)
    var max_x = List[Float32](capacity=N); var max_y = List[Float32](capacity=N); var max_z = List[Float32](capacity=N)

    var rng: UInt64 = 0xCAFEBABE12345678
    for i in range(N):
        # Mix generational upper bits into entity_id to test arbitrary 64-bit ID hashing
        var eid = (UInt64((i % 17) + 1) << 32) | UInt64(i)
        var px = _lcg_f32(rng) * 200.0
        var py = _lcg_f32(rng) * 200.0
        var pz = _lcg_f32(rng) * 200.0
        var hx = 0.5 + _lcg_f32(rng) * 1.0
        var hy = 0.5 + _lcg_f32(rng) * 1.0
        var hz = 0.5 + _lcg_f32(rng) * 1.0
        eids.append(eid)
        min_x.append(px - hx); min_y.append(py - hy); min_z.append(pz - hz)
        max_x.append(px + hx); max_y.append(py + hy); max_z.append(pz + hz)

    # Make entity 0 a giant entity (>64 cells) to verify large-entity overflow list parity!
    min_x[0] = 10.0; min_y[0] = 10.0; min_z[0] = 10.0
    max_x[0] = 40.0; max_y[0] = 40.0; max_z[0] = 40.0

    var ins = spatial_insert_batch(
        grid,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(eids.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_x.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_y.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_z.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_x.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_y.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_z.unsafe_ptr())),
        N,
    )
    assert_equal(ins, UInt32(N))
    assert_equal(grid.active_count, UInt32(N))
    assert_equal(grid.large_count, UInt32(1))

    # Duplicate rejection & remove/re-insert churn (backward-shift hash map verification)
    assert_equal(spatial_insert_entity(grid, eids[42], 0.0, 0.0, 0.0, 1.0, 1.0, 1.0), INVALID_SPATIAL_SLOT)
    for k in range(100, 350):
        assert_true(spatial_remove_entity(grid, eids[k]))
        assert_equal(spatial_lookup_slot(grid, eids[k]), INVALID_SPATIAL_SLOT)
    assert_equal(grid.active_count, UInt32(N - 250))
    for k in range(100, 350):
        var slot = spatial_insert_entity(grid, eids[k], min_x[k], min_y[k], min_z[k], max_x[k], max_y[k], max_z[k])
        assert_true(slot != INVALID_SPATIAL_SLOT)
        assert_equal(spatial_lookup_slot(grid, eids[k]), slot)
    assert_equal(grid.active_count, UInt32(N))

    # 10 frames: 5% moving per frame (2,500 entities/frame) by small delta (0.05, -0.03, 0.04)
    spatial_reset_stats(grid)
    comptime MOVE_BATCH: Int = 2500
    for frame in range(10):
        var start_i = (frame * MOVE_BATCH) % N
        for k in range(MOVE_BATCH):
            var idx = (start_i + k) % N
            if idx == 0:
                continue
            min_x[idx] += 0.05; max_x[idx] += 0.05
            min_y[idx] -= 0.03; max_y[idx] -= 0.03
            min_z[idx] += 0.04; max_z[idx] += 0.04
            assert_true(spatial_update_entity(
                grid, eids[idx],
                min_x[idx], min_y[idx], min_z[idx],
                max_x[idx], max_y[idx], max_z[idx],
            ))

    # Fat-AABB avoidance ratio on small incremental moves must be > 95%
    assert_equal(grid.inplace_updates + grid.rebucket_updates, grid.total_updates)
    var avoid_ratio = Float64(grid.inplace_updates) / Float64(grid.total_updates)
    assert_true(avoid_ratio > 0.95)

    # Also force 500 large-displacement teleports so re-bucket path is thoroughly tested
    var pre_rebucket = grid.rebucket_updates
    for k in range(1, 501):
        var idx = k * 97
        min_x[idx] += 12.5; max_x[idx] += 12.5
        min_y[idx] -= 8.0; max_y[idx] -= 8.0
        min_z[idx] += 6.2; max_z[idx] += 6.2
        var slot = spatial_lookup_slot(grid, eids[idx])
        assert_true(spatial_update_slot(
            grid, slot,
            min_x[idx], min_y[idx], min_z[idx],
            max_x[idx], max_y[idx], max_z[idx],
        ))
    assert_true(grid.rebucket_updates >= pre_rebucket + 500)

    # Verify 100% exact parity against brute-force O(N) on 100 random AABB & 100 random sphere queries
    var out_buf = List[UInt64](capacity=N)
    var seen_stamp = List[UInt32](capacity=N)
    for _ in range(N):
        out_buf.append(0)
        seen_stamp.append(0)
    var out_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_buf.unsafe_ptr()))
    var seen_ptr = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(seen_stamp.unsafe_ptr()))
    var eids_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(eids.unsafe_ptr()))
    var mx0 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_x.unsafe_ptr()))
    var my0 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_y.unsafe_ptr()))
    var mz0 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_z.unsafe_ptr()))
    var mx1 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_x.unsafe_ptr()))
    var my1 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_y.unsafe_ptr()))
    var mz1 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_z.unsafe_ptr()))
    var cur_check: UInt32 = 0

    for q in range(100):
        var qx = _lcg_f32(rng) * 204.0 - 2.0
        var qy = _lcg_f32(rng) * 204.0 - 2.0
        var qz = _lcg_f32(rng) * 204.0 - 2.0
        var qhalf = Float32(2.0) if q < 80 else (Float32(8.0) if q < 99 else Float32(150.0))
        var qmin_x = qx - qhalf; var qmin_y = qy - qhalf; var qmin_z = qz - qhalf
        var qmax_x = qx + qhalf; var qmax_y = qy + qhalf; var qmax_z = qz + qhalf

        var got_n = Int(spatial_query_aabb_simd(
            grid, qmin_x, qmin_y, qmin_z, qmax_x, qmax_y, qmax_z, out_ptr, N
        ))
        cur_check += 1
        var gv = _verify_query_hits(out_ptr, got_n, eids_ptr, seen_ptr, N, cur_check)
        var rv = _brute_aabb_ref(eids_ptr, mx0, my0, mz0, mx1, my1, mz1, N, qmin_x, qmin_y, qmin_z, qmax_x, qmax_y, qmax_z)
        assert_true(gv[0])
        assert_equal(got_n, rv[0])
        assert_equal(gv[1], rv[1])
        assert_equal(gv[2], rv[2])

    for q in range(100):
        var cx = _lcg_f32(rng) * 204.0 - 2.0
        var cy = _lcg_f32(rng) * 204.0 - 2.0
        var cz = _lcg_f32(rng) * 204.0 - 2.0
        var rad: Float32 = 2.0 + _lcg_f32(rng) * 8.0
        if q == 99:
            rad = 140.0  # exercise linear SIMD sphere fallback
        var r2 = rad * rad

        var got_n = Int(spatial_query_sphere_simd(grid, cx, cy, cz, rad, out_ptr, N))
        cur_check += 1
        var gv = _verify_query_hits(out_ptr, got_n, eids_ptr, seen_ptr, N, cur_check)
        var rv = _brute_sphere_ref(eids_ptr, mx0, my0, mz0, mx1, my1, mz1, N, cx, cy, cz, r2)
        assert_true(gv[0])
        assert_equal(got_n, rv[0])
        assert_equal(gv[1], rv[1])
        assert_equal(gv[2], rv[2])
    keep(out_buf); keep(seen_stamp); keep(eids)
    keep(min_x); keep(min_y); keep(min_z); keep(max_x); keep(max_y); keep(max_z)

    spatial_destroy(grid, _tracked_free)
    assert_equal(tr[unsafe_offset=0], UInt64(1))            # 1 PAL allocation observed
    assert_equal(tr[unsafe_offset=0], tr[unsafe_offset=1])  # allocs == frees
    assert_equal(tr[unsafe_offset=2], UInt64(0))            # live_bytes == 0
    _tracker_end(tr)


def test_spatial_crowded_buckets() raises:
    # Hundreds of entities per cell, under moves, removals and reinserts, against the ids a full scan finds
    comptime N = 300
    var g = SpatialGrid.empty()
    assert_true(spatial_init(g, _tracked_alloc, N + 1, Float32(4.0)))
    var x = List[Float32](length=N, fill=0.0)
    var out = List[UInt64](length=N + 1, fill=0)
    var out_p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out.unsafe_ptr()))
    for i in range(N):
        x[i] = Float32(i % 60) * 0.1 - 3.0
        assert_true(spatial_insert_entity(g, UInt64(i), x[i], 0.0, 0.0, x[i] + 0.5, 1.0, 1.0) != INVALID_SPATIAL_SLOT)
    for step in range(1, 9):
        for i in range(step, N, step + 2):
            if i % 3 == 0:
                assert_true(spatial_remove_entity(g, UInt64(i)))
                assert_true(spatial_insert_entity(g, UInt64(i), x[i], 0.0, 0.0, x[i] + 0.5, 1.0, 1.0) != INVALID_SPATIAL_SLOT)
            else:
                x[i] = -x[i] if i % 2 == 0 else x[i] + 0.2
                assert_true(spatial_update_entity(g, UInt64(i), x[i], 0.0, 0.0, x[i] + 0.5, 1.0, 1.0))
        var lo = Float32(step) * 0.5 - 3.0
        var expected = 0
        for i in range(N):
            expected += Int(x[i] <= lo + 1.0 and x[i] + 0.5 >= lo)
        var n = Int(spatial_query_aabb_simd(g, lo, 0.0, 0.0, lo + 1.0, 1.0, 1.0, out_p, N))
        assert_equal(n, expected)
        var seen = List[Bool](length=N, fill=False)
        for k in range(n):
            var i = Int(out[k])
            assert_true(not seen[i] and x[i] <= lo + 1.0 and x[i] + 0.5 >= lo)
            seen[i] = True

    # The cells of this box do not fit in Int32
    var nodes = g.free_node_count
    assert_true(spatial_insert_entity(g, UInt64(N), -1e30, 0.0, 0.0, 1e30, 1.0, 1.0) != INVALID_SPATIAL_SLOT)
    assert_equal(g.large_count, 1)
    assert_equal(spatial_query_aabb_simd(g, 50.0, 0.0, 0.0, 51.0, 1.0, 1.0, out_p, N), 1)
    keep(out)
    assert_true(spatial_remove_entity(g, UInt64(N)))
    assert_equal(g.free_node_count, nodes)
    for i in range(N):
        assert_true(spatial_remove_entity(g, UInt64(i)))
    assert_equal(g.free_node_count, g.node_capacity)
    spatial_destroy(g, _tracked_free)


# ==============================================================================
# Test 5: anim.mojo - 2,000 rigs x 64 hierarchical bones (128k joints) + 0 leaks
# ==============================================================================
def _scalar_eval_rig_64(
    parents: List[Int16],
    k0_p: List[Float32], k0_q: List[Float32], k0_s: List[Float32],
    k1_p: List[Float32], k1_q: List[Float32], k1_s: List[Float32],
    time: Float32,
    duration: Float32,
    mut out_world: List[Mat3x4],
):
    var norm = time / duration
    var fl = Float32(Int32(norm) - Int32(1 if Float32(Int32(norm)) > norm else 0))
    var alpha = min(max(norm - fl, Float32(0.0)), Float32(1.0))
    var one_m_a = Float32(1.0) - alpha
    var n_bones = len(parents)
    for b in range(n_bones):
        var p3 = b * 3; var q4 = b * 4
        var q0x = k0_q[q4]; var q0y = k0_q[q4 + 1]; var q0z = k0_q[q4 + 2]; var q0w = k0_q[q4 + 3]
        var q1x = k1_q[q4]; var q1y = k1_q[q4 + 1]; var q1z = k1_q[q4 + 2]; var q1w = k1_q[q4 + 3]
        var dot = q0x * q1x + q0y * q1y + q0z * q1z + q0w * q1w
        if dot < 0.0:
            q1x = -q1x; q1y = -q1y; q1z = -q1z; q1w = -q1w
        var rx = q0x * one_m_a + q1x * alpha
        var ry = q0y * one_m_a + q1y * alpha
        var rz = q0z * one_m_a + q1z * alpha
        var rw = q0w * one_m_a + q1w * alpha
        var lsq = rx * rx + ry * ry + rz * rz + rw * rw
        if lsq > 1e-20:
            var inv = Float32(1.0) / sqrt(lsq)
            rx *= inv; ry *= inv; rz *= inv; rw *= inv
        else:
            rx = 0.0; ry = 0.0; rz = 0.0; rw = 1.0
        var px = k0_p[p3] * one_m_a + k1_p[p3] * alpha
        var py = k0_p[p3 + 1] * one_m_a + k1_p[p3 + 1] * alpha
        var pz = k0_p[p3 + 2] * one_m_a + k1_p[p3 + 2] * alpha
        var sx = k0_s[p3] * one_m_a + k1_s[p3] * alpha
        var sy = k0_s[p3 + 1] * one_m_a + k1_s[p3 + 1] * alpha
        var sz = k0_s[p3 + 2] * one_m_a + k1_s[p3 + 2] * alpha
        var loc = _scalar_quat_to_mat3x4(rx, ry, rz, rw, px, py, pz, sx, sy, sz)
        var pi = Int(parents[b])
        out_world[b] = loc if pi < 0 else _scalar_mat3x4_mul(out_world[pi], loc)


def test_anim_2k_rigs_64_bones_parity_and_leaks() raises:
    var tr = _tracker_begin()
    comptime N_RIGS: Int = 2000
    comptime N_BONES: Int = 64

    var skel = SkeletonAsset.empty()
    var clip = AnimClipAsset.empty()
    var pool = AnimRigPool.empty()
    assert_true(skeleton_init(skel, _tracked_alloc, N_BONES))
    assert_true(anim_clip_init(clip, _tracked_alloc, N_BONES, 2, Float32(1.0), True))
    assert_true(anim_pool_init(pool, _tracked_alloc, N_RIGS, N_BONES))

    # Reject non-topological parent (parent >= bone)
    assert_true(not skeleton_set_bone(skel, 5, Int16(5), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(not skeleton_set_bone(skel, 5, Int16(9), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))

    # Build 64-bone branching hierarchy (depth 8..12, parent[b] < b)
    var parents = List[Int16](capacity=N_BONES)
    var k0_p = List[Float32](capacity=N_BONES * 3)
    var k0_q = List[Float32](capacity=N_BONES * 4)
    var k0_s = List[Float32](capacity=N_BONES * 3)
    var k1_p = List[Float32](capacity=N_BONES * 3)
    var k1_q = List[Float32](capacity=N_BONES * 4)
    var k1_s = List[Float32](capacity=N_BONES * 3)

    var rng: UInt64 = 0xDEADBEEF87654321
    for b in range(N_BONES):
        var p_idx: Int16
        if b == 0:
            p_idx = -1
        elif b < 12:
            p_idx = Int16(b - 1)             # 12-deep spine chain
        else:
            var branch = (b - 12) % 4
            var step = (b - 12) // 4
            p_idx = Int16(2 + branch * 2) if step == 0 else Int16(b - 4)
        parents.append(p_idx)
        assert_true(skeleton_set_bone(skel, b, p_idx, 0.0, 0.2, 0.0, 0.0, 0.0, 0.0, 1.0))

        # Generate normalized k0 and k1 quaternions (negate every 3rd bone k1 to stress shortest-path!)
        var a0x = _lcg_f32(rng) * 2.0 - 1.0; var a0y = _lcg_f32(rng) * 2.0 - 1.0
        var a0z = _lcg_f32(rng) * 2.0 - 1.0; var a0w = 1.0 + _lcg_f32(rng)
        var inv0 = Float32(1.0) / sqrt(a0x * a0x + a0y * a0y + a0z * a0z + a0w * a0w)
        a0x *= inv0; a0y *= inv0; a0z *= inv0; a0w *= inv0

        var a1x = a0x + (_lcg_f32(rng) - 0.5) * 0.4
        var a1y = a0y + (_lcg_f32(rng) - 0.5) * 0.4
        var a1z = a0z + (_lcg_f32(rng) - 0.5) * 0.4
        var a1w = a0w + (_lcg_f32(rng) - 0.5) * 0.4
        var inv1 = Float32(1.0) / sqrt(a1x * a1x + a1y * a1y + a1z * a1z + a1w * a1w)
        a1x *= inv1; a1y *= inv1; a1z *= inv1; a1w *= inv1
        if (b % 3) == 0:
            a1x = -a1x; a1y = -a1y; a1z = -a1z; a1w = -a1w  # force dot(q0, q1) < 0

        var p0x = (_lcg_f32(rng) - 0.5) * 0.5; var p0y = 0.1 + _lcg_f32(rng) * 0.3; var p0z = (_lcg_f32(rng) - 0.5) * 0.5
        var p1x = p0x + (_lcg_f32(rng) - 0.5) * 0.2; var p1y = p0y + (_lcg_f32(rng) - 0.5) * 0.2; var p1z = p0z + (_lcg_f32(rng) - 0.5) * 0.2
        var s0x = 0.9 + _lcg_f32(rng) * 0.2; var s0y = 0.9 + _lcg_f32(rng) * 0.2; var s0z = 0.9 + _lcg_f32(rng) * 0.2
        var s1x = 0.9 + _lcg_f32(rng) * 0.2; var s1y = 0.9 + _lcg_f32(rng) * 0.2; var s1z = 0.9 + _lcg_f32(rng) * 0.2

        k0_p.append(p0x); k0_p.append(p0y); k0_p.append(p0z)
        k0_q.append(a0x); k0_q.append(a0y); k0_q.append(a0z); k0_q.append(a0w)
        k0_s.append(s0x); k0_s.append(s0y); k0_s.append(s0z)
        k1_p.append(p1x); k1_p.append(p1y); k1_p.append(p1z)
        k1_q.append(a1x); k1_q.append(a1y); k1_q.append(a1z); k1_q.append(a1w)
        k1_s.append(s1x); k1_s.append(s1y); k1_s.append(s1z)

        assert_true(anim_clip_set_keyframe(clip, 0, b, p0x, p0y, p0z, a0x, a0y, a0z, a0w, s0x, s0y, s0z))
        assert_true(anim_clip_set_keyframe(clip, 1, b, p1x, p1y, p1z, a1x, a1y, a1z, a1w, s1x, s1y, s1z))

    # Populate 2,000 rigs: exactly 60% (1,200) inside frustum [-50, 50]^3, 40% (800) outside
    var frustum = FrustumSIMD.from_box(-50.0, -50.0, -50.0, 50.0, 50.0, 50.0)
    var rig_times = List[Float32](capacity=N_RIGS)
    for r in range(N_RIGS):
        var t0 = Float32(r) * Float32(0.0137)
        rig_times.append(t0)
        var inside = (r % 5) < 3  # exact 60% visible, 40% culled
        var cx: Float32 = (Float32(r % 90) - 45.0) if inside else (80.0 + Float32(r % 40))
        var cy: Float32 = (Float32((r // 5) % 90) - 45.0) if inside else 0.0
        var cz: Float32 = (Float32((r // 25) % 90) - 45.0) if inside else 0.0
        assert_true(anim_pool_set_rig(pool, r, t0, 0, cx - 1.0, cy - 1.0, cz - 1.0, cx + 1.0, cy + 1.0, cz + 1.0))

    # Advance times via SIMD and cull
    anim_advance_times_simd(pool, Float32(0.016))
    for r in range(N_RIGS):
        rig_times[r] += Float32(0.016)

    var vis = anim_cull_rigs_frustum_simd(pool, frustum)
    assert_equal(vis, UInt32(1200))
    for r in range(N_RIGS):
        var exp_vis = (r % 5) < 3
        assert_equal(anim_rig_is_visible(pool, r), exp_vis)
        if exp_vis:
            assert_true(anim_rig_palette_slot(pool, r) >= 0)
        else:
            assert_equal(anim_rig_palette_slot(pool, r), Int32(-1))

    var palettes = anim_pool_palettes(pool)
    var eval_cnt = anim_evaluate_visible_rigs_simd(pool, skel, clip, palettes)
    assert_equal(eval_cnt, UInt32(1200))

    # Exact Float32 matrix parity against scalar reference for root, mid-chain, and leaf bones
    var ref_world = List[Mat3x4](capacity=N_BONES)
    for _ in range(N_BONES):
        ref_world.append(Mat3x4.identity())

    var simd_chk: Float64 = 0.0
    var ref_chk: Float64 = 0.0
    for r in range(N_RIGS):
        var pslot = Int(anim_rig_palette_slot(pool, r))
        if pslot < 0:
            continue
        _scalar_eval_rig_64(parents, k0_p, k0_q, k0_s, k1_p, k1_q, k1_s, rig_times[r], Float32(1.0), ref_world)
        var base = pslot * N_BONES
        # Root (0), spine mid (6), branch mid (15, 31), branch leaves (60..63)
        _assert_mat3x4_close(palettes[unsafe_offset=base + 0], ref_world[0], 1e-4)
        _assert_mat3x4_close(palettes[unsafe_offset=base + 6], ref_world[6], 1e-4)
        _assert_mat3x4_close(palettes[unsafe_offset=base + 15], ref_world[15], 1e-4)
        _assert_mat3x4_close(palettes[unsafe_offset=base + 31], ref_world[31], 1e-4)
        for leaf in range(60, 64):
            var gm = palettes[unsafe_offset=base + leaf]
            var rm = ref_world[leaf]
            _assert_mat3x4_close(gm, rm, 1e-4)
            simd_chk += Float64(gm.c0x) + Float64(gm.c1y) + Float64(gm.c2z) + Float64(gm.c3x)
            ref_chk += Float64(rm.c0x) + Float64(rm.c1y) + Float64(rm.c2z) + Float64(rm.c3x)
    assert_true(abs(simd_chk - ref_chk) < 1e-2)

    # Multi-keyframe clip (4 keyframes, non-looping clamped endpoint) sanity check
    var clip4 = AnimClipAsset.empty()
    assert_true(anim_clip_init(clip4, _tracked_alloc, 2, 4, Float32(3.0), False))
    for k in range(4):
        assert_true(anim_clip_set_keyframe(clip4, k, 0, Float32(k * 10), 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
        assert_true(anim_clip_set_keyframe(clip4, k, 1, 0.0, Float32(k * 2), 0.0, 0.0, 0.0, 0.0, 1.0))
    var skel2 = SkeletonAsset.empty()
    assert_true(skeleton_init(skel2, _tracked_alloc, 2))
    assert_true(skeleton_set_bone(skel2, 0, Int16(-1), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel2, 1, Int16(0), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    var pool2 = AnimRigPool.empty()
    assert_true(anim_pool_init(pool2, _tracked_alloc, 11, 2))
    assert_true(anim_pool_set_rig(pool2, 0, Float32(0.0), 0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0))
    assert_true(anim_pool_set_rig(pool2, 1, Float32(1.5), 0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0))
    assert_true(anim_pool_set_rig(pool2, 2, Float32(3.0), 0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0))
    assert_true(anim_pool_set_rig(pool2, 3, Float32(5.0), 0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0))
    # Add 7 more visible rigs (total 11 -> tests non-multiple-of-8 tail batch v=8, batch_n=3!)
    for r in range(4, 11):
        assert_true(anim_pool_set_rig(pool2, r, Float32(1.5), 0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0))
    assert_equal(anim_cull_rigs_frustum_simd(pool2, frustum), UInt32(11))
    var pal2 = anim_pool_palettes(pool2)
    assert_equal(anim_evaluate_visible_rigs_simd(pool2, skel2, clip4, pal2), UInt32(11))
    assert_almost_equal(pal2[unsafe_offset=0 * 2 + 1].c3x, Float32(0.0), atol=1e-5)
    assert_almost_equal(pal2[unsafe_offset=1 * 2 + 1].c3x, Float32(15.0), atol=1e-5)
    assert_almost_equal(pal2[unsafe_offset=1 * 2 + 1].c3y, Float32(3.0), atol=1e-5)
    assert_almost_equal(pal2[unsafe_offset=2 * 2 + 1].c3x, Float32(30.0), atol=1e-5)
    assert_almost_equal(pal2[unsafe_offset=3 * 2 + 1].c3x, Float32(30.0), atol=1e-5)
    assert_almost_equal(pal2[unsafe_offset=10 * 2 + 1].c3x, Float32(15.0), atol=1e-5)
    assert_almost_equal(pal2[unsafe_offset=10 * 2 + 1].c3y, Float32(3.0), atol=1e-5)

    # A wrapped clock keeps time after six days: unbounded, a 1/60 s step would round to zero.
    assert_true(anim_pool_set_rig(pool2, 0, Float32(524288.25), 0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0))
    anim_advance_times_simd(pool2, Float32(0.0), Float32(1.0))
    for _ in range(30):
        anim_advance_times_simd(pool2, Float32(1.0 / 60.0), Float32(1.0))
    var times = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(pool2.rig_time_ptr))
    assert_almost_equal(times[unsafe_offset=0], Float32(0.75), atol=1e-5)

    anim_pool_destroy(pool2, _tracked_free)
    skeleton_destroy(skel2, _tracked_free)
    anim_clip_destroy(clip4, _tracked_free)
    anim_pool_destroy(pool, _tracked_free)
    anim_clip_destroy(clip, _tracked_free)
    skeleton_destroy(skel, _tracked_free)
    assert_equal(tr[unsafe_offset=0], UInt64(6))            # 6 PAL allocations observed
    assert_equal(tr[unsafe_offset=0], tr[unsafe_offset=1])  # allocs == frees
    assert_equal(tr[unsafe_offset=2], UInt64(0))            # live_bytes == 0
    _tracker_end(tr)


def _random(mut state: UInt64) -> Float32:
    state = state * 6364136223846793005 + 1442695040888963407
    return Float32(Int(state >> 40)) / Float32(1 << 24)


def _check_rig_pool(n_bones: Int, n_keys: Int, n_rigs: Int, looping: Bool) raises:
    """The batched pool against one `anim_clip_sample_pose` and FK pass per rig."""
    var rng: UInt64 = 7
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init(skel, _tracked_alloc, n_bones))
    var clip = AnimClipAsset.empty()
    assert_true(anim_clip_init(clip, _tracked_alloc, n_bones, n_keys, 1.5, looping))
    for b in range(n_bones):
        var parent = -1 if b % 9 == 0 else b - 1 - b % 2
        assert_true(skeleton_set_bone(skel, b, Int16(parent), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
        for k in range(n_keys):
            var q = Quat(_random(rng) - 0.5, _random(rng) - 0.5, _random(rng) - 0.5, _random(rng) - 0.5).normalized()
            assert_true(anim_clip_set_keyframe(
                clip, k, b, _random(rng), _random(rng), _random(rng), q.x, q.y, q.z, q.w,
                0.9 + _random(rng) * 0.2, 0.9 + _random(rng) * 0.2, 0.9 + _random(rng) * 0.2,
            ))
    var pool = AnimRigPool.empty()
    assert_true(anim_pool_init(pool, _tracked_alloc, n_rigs, n_bones))
    var times = List[Float32]()
    for r in range(n_rigs):
        times.append(_random(rng) * 4.0 - 1.0)
        var x = Float32(100.0 if r % 3 == 1 else 0.0)
        assert_true(anim_pool_set_rig(pool, r, times[r], 0, x - 1.0, -1.0, -1.0, x + 1.0, 1.0, 1.0))
    var box = FrustumSIMD.from_planes(
        1.0, 0.0, 0.0, 9.0, -1.0, 0.0, 0.0, 9.0, 0.0, 1.0, 0.0, 9.0,
        0.0, -1.0, 0.0, 9.0, 0.0, 0.0, 1.0, 9.0, 0.0, 0.0, -1.0, 9.0,
    )
    var visible = anim_cull_rigs_frustum_simd(pool, box)
    assert_equal(Int(visible), n_rigs - (n_rigs + 1) // 3)
    assert_equal(anim_evaluate_visible_rigs_simd(pool, skel, clip, anim_pool_palettes(pool)), visible)

    var pose = PoseBuffer(0)
    var model = List[Mat3x4](length=n_bones, fill=Mat3x4.identity())
    var skin = List[Mat3x4](length=n_bones, fill=Mat3x4.identity())
    var got = anim_pool_palettes(pool).unsafe_bitcast[Float32]()
    var next_slot = 0
    for r in range(n_rigs):
        if r % 3 == 1:
            assert_equal(anim_rig_palette_slot(pool, r), -1)
            continue
        assert_equal(anim_rig_palette_slot(pool, r), Int32(next_slot))
        anim_clip_sample_pose(clip, times[r], pose)
        anim_compute_skin_palette(skel, pose, Span(model), Span(skin))
        var want = model.unsafe_ptr().unsafe_bitcast[Float32]()
        for i in range(n_bones * 12):
            assert_almost_equal(got[unsafe_offset=next_slot * n_bones * 12 + i], want[unsafe_offset=i], atol=2e-5)
        next_slot += 1
    anim_pool_destroy(pool, _tracked_free)
    anim_clip_destroy(clip, _tracked_free)
    skeleton_destroy(skel, _tracked_free)


def test_rig_pool_matches_single_rig_path() raises:
    # Bone counts around the four-bone emission and 16-bone sampling blocks, rig counts with a partial last batch.
    for n_bones in [1, 3, 4, 17, 64]:
        _check_rig_pool(n_bones, 2, 50, True)
        _check_rig_pool(n_bones, 5, 29, False)


# ==============================================================================
# Test 6: Milestone 9 - SceneLight / PbrMaterial / SceneCamera / SceneEnvironment
#         11 Data-Oriented Primitives, Multi-Light BDA Sync, & Snapshot Round-Trip
# ==============================================================================
def test_milestone9_scene_components_lights_camera_primitives_and_roundtrip() raises:
    verify_scene_component_layouts()
    var tr = _tracker_begin()
    var w = _tracked_world(256)

    var cids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    assert_true(cids.light_cid >= 64)
    assert_true(cids.material_cid >= 64)
    assert_true(cids.camera_cid >= 64)
    assert_true(cids.env_cid >= 64)

    # Idempotent registration + read-only hash lookup parity
    var cids2 = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var look = rhi_lookup_scene_comp_ids(w)
    assert_equal(cids2.light_cid, cids.light_cid)
    assert_equal(cids2.material_cid, cids.material_cid)
    assert_equal(cids2.camera_cid, cids.camera_cid)
    assert_equal(cids2.env_cid, cids.env_cid)
    assert_equal(look.light_cid, cids.light_cid)
    assert_equal(look.env_cid, cids.env_cid)

    # The Inspector must not offer raw mesh ids and entity handles for editing.
    var mesh_cid = ecs_ensure_authored_mesh_cid(w, _tracked_alloc, _tracked_free)
    var role_cid = ecs_ensure_role_bindings_cid(w, _tracked_alloc, _tracked_free)
    for cid, read_only in [(mesh_cid, True), (role_cid, True), (cids.light_cid, False)]:
        var first = 0
        var count = 0
        assert_true(ecs_get_component_field_range(w.raw(), cid, first, count) and count > 0)
        for i in range(first, first + count):
            assert_equal((w.raw().field_descs()[unsafe_offset=i].flags & FIELD_FLAG_UI_READONLY) != 0, read_only)

    # Spawn all 11 data-oriented 1-click primitives (meshes, lights, camera, group)
    var e_cube = ecs_spawn_primitive(w, cids, PRIM_CUBE, 0.0, 1.0, 0.0, _tracked_alloc, _tracked_free)
    var e_sph = ecs_spawn_primitive(w, cids, PRIM_SPHERE, 2.0, 1.0, 0.0, _tracked_alloc, _tracked_free)
    var e_tor = ecs_spawn_primitive(w, cids, PRIM_TORUS, 4.0, 1.0, 0.0, _tracked_alloc, _tracked_free)
    var e_cap = ecs_spawn_primitive(w, cids, PRIM_CAPSULE, 6.0, 1.0, 0.0, _tracked_alloc, _tracked_free)
    var e_cyl = ecs_spawn_primitive(w, cids, PRIM_CYLINDER, 8.0, 1.0, 0.0, _tracked_alloc, _tracked_free)
    var e_pln = ecs_spawn_primitive(w, cids, PRIM_PLANE, 0.0, 0.0, 0.0, _tracked_alloc, _tracked_free)
    var e_pt = ecs_spawn_primitive(w, cids, PRIM_POINT_LIGHT, -2.5, 3.2, 1.5, _tracked_alloc, _tracked_free)
    var e_sp = ecs_spawn_primitive(w, cids, PRIM_SPOT_LIGHT, 2.5, 4.0, -1.0, _tracked_alloc, _tracked_free)
    var e_dir = ecs_spawn_primitive(w, cids, PRIM_DIR_LIGHT, 0.0, 10.0, 0.0, _tracked_alloc, _tracked_free)
    var e_cam = ecs_spawn_primitive(w, cids, PRIM_CAMERA, 0.0, 2.0, 6.0, _tracked_alloc, _tracked_free)
    var e_grp = ecs_spawn_primitive(w, cids, PRIM_EMPTY_GROUP, 0.0, 0.0, 0.0, _tracked_alloc, _tracked_free)
    assert_equal(w.entity_count(), 11)
    assert_true(ecs_is_alive(w.raw(), e_cube) and ecs_is_alive(w.raw(), e_sph) and ecs_is_alive(w.raw(), e_tor))
    assert_true(ecs_is_alive(w.raw(), e_cap) and ecs_is_alive(w.raw(), e_cyl) and ecs_is_alive(w.raw(), e_pln))
    assert_true(ecs_is_alive(w.raw(), e_pt) and ecs_is_alive(w.raw(), e_sp) and ecs_is_alive(w.raw(), e_dir))
    assert_true(ecs_is_alive(w.raw(), e_cam) and ecs_is_alive(w.raw(), e_grp))

    # Attach an atmosphere SceneEnvironment + custom metal PbrMaterial
    var env = SceneEnvironment.studio_default()
    env.sky_mode = SKY_MODE_ATMOSPHERE
    env.fog_density = 0.0012
    assert_true(ecs_set_typed[SceneEnvironment](w.raw_mut(), _tracked_alloc, _tracked_free, e_grp, cids.env_cid, env))
    assert_true(ecs_set_typed[PbrMaterial](w.raw_mut(), _tracked_alloc, _tracked_free, e_sph, cids.material_cid, PbrMaterial.metal()))

    # Verify Multi-Light BDA packing at +96 header / +128 light array
    var cam_mem = _tracked_alloc(20480, 64)
    assert_true(Bool(cam_mem))
    var cam_addr = UInt64(Int(cam_mem.value()))
    var packed_n = rhi_sync_world_lights_and_env(w, cam_addr)
    assert_equal(packed_n, UInt32(3))
    var hdr = Pointer[GpuLightEnvHeader32, ImmAnyOrigin](unsafe_from_address=Int(cam_addr) + CAMERA_LIGHT_HEADER_OFFSET)[]
    assert_equal(hdr.light_count, UInt32(3))
    assert_equal(hdr.sky_mode, SKY_MODE_ATMOSPHERE)
    assert_equal(hdr.tonemap_mode, TONEMAP_AGX)
    assert_almost_equal(hdr.fog_density, Float32(0.0012), atol=1e-5)

    var larr = Pointer[GpuLight64, ImmAnyOrigin](unsafe_from_address=Int(cam_addr) + CAMERA_LIGHT_ARRAY_OFFSET)
    assert_almost_equal(larr[unsafe_offset=0].pos_x, Float32(-2.5), atol=1e-5)
    assert_almost_equal(larr[unsafe_offset=0].pos_y, Float32(3.2), atol=1e-5)
    assert_almost_equal(larr[unsafe_offset=1].pos_x, Float32(2.5), atol=1e-5)
    var k0_f = larr[unsafe_offset=0].kind_bits
    var k1_f = larr[unsafe_offset=1].kind_bits
    var k2_f = larr[unsafe_offset=2].kind_bits
    assert_equal(Pointer(to=k0_f).unsafe_bitcast[UInt32]()[], LIGHT_KIND_POINT)
    assert_equal(Pointer(to=k1_f).unsafe_bitcast[UInt32]()[], LIGHT_KIND_SPOT)
    assert_equal(Pointer(to=k2_f).unsafe_bitcast[UInt32]()[], LIGHT_KIND_DIRECTIONAL)

    # Disabling a light excludes it cleanly on the next BDA sync
    var p_lflags = ecs_get_planar_leaf_ptr(w.raw(), e_sp, cids.light_cid, 11)
    assert_true(p_lflags != 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(p_lflags))[] = 0
    assert_equal(rhi_sync_world_lights_and_env(w, cam_addr), UInt32(2))
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(p_lflags))[] = LIGHT_FLAG_ENABLED
    assert_equal(rhi_sync_world_lights_and_env(w, cam_addr), UInt32(3))

    # Binary snapshot save/reset/load round-trip preserving SceneLight/PbrMaterial/SceneCamera/SceneEnvironment
    var snap_cap: UInt64 = 131072
    var snap_mem = _tracked_alloc(snap_cap, 64)
    assert_true(Bool(snap_mem))
    var snap_addr = UInt64(Int(snap_mem.value()))
    var snap_len = ecs_world_snapshot_save(w.raw(), snap_addr, snap_cap, False)
    assert_true(snap_len > 0)
    ecs_world_reset(w.raw_mut(), _tracked_free)
    assert_equal(w.entity_count(), 0)
    var restored = ecs_world_snapshot_load(w.raw_mut(), _tracked_alloc, _tracked_free, snap_addr, snap_len, 0)
    assert_equal(restored, Int32(11))
    assert_equal(rhi_sync_world_lights_and_env(w, cam_addr), UInt32(3))
    var hdr2 = Pointer[GpuLightEnvHeader32, ImmAnyOrigin](unsafe_from_address=Int(cam_addr) + CAMERA_LIGHT_HEADER_OFFSET)[]
    assert_equal(hdr2.sky_mode, SKY_MODE_ATMOSPHERE)
    assert_almost_equal(hdr2.fog_density, Float32(0.0012), atol=1e-5)

    _tracked_free(snap_mem.value(), snap_cap)
    _tracked_free(cam_mem.value(), 20480)
    w^.destroy()
    assert_equal(tr[unsafe_offset=0], tr[unsafe_offset=1])
    assert_equal(tr[unsafe_offset=2], UInt64(0))
    _tracker_end(tr)


def test_a_spot_light_aims_with_its_entity() raises:
    var w = _tracked_world(64)
    var cids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var arm = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 0, 2, 0
    )
    var lamp = ecs_spawn_primitive(w, cids, PRIM_SPOT_LIGHT, 1, 0, 0, _tracked_alloc, _tracked_free, arm)
    # It points down. Its arm turns a quarter about Z and carries it along.
    assert_true(ecs_place_entity(w.raw_mut(), _tracked_alloc, _tracked_free, arm, Vec3f(0, 2, 0), Quat.from_axis_angle(Vec3f(0, 0, 1), PI * 0.5)))
    _ = ecs_propagate_waves(w.raw_mut())
    comptime bytes = UInt64(CAMERA_LIGHT_ARRAY_OFFSET + 64)
    var mem = _tracked_alloc(bytes, 64).value()
    assert_equal(rhi_sync_world_lights_and_env(w, UInt64(Int(mem))), UInt32(1))
    var light = Pointer[GpuLight64, ImmAnyOrigin](unsafe_from_address=Int(mem) + CAMERA_LIGHT_ARRAY_OFFSET)[]
    assert_true((Vec3f(light.dir_x, light.dir_y, light.dir_z) - Vec3f(1, 0, 0)).length() < 1e-5)
    assert_true((Vec3f(light.pos_x, light.pos_y, light.pos_z) - Vec3f(0, 3, 0)).length() < 1e-5)
    assert_true(ecs_is_alive(w.raw(), lamp))
    _tracked_free(mem, bytes)
    w^.destroy()


def _seen(view: CameraDataGPU, x: Float32, y: Float32, z: Float32) -> ScreenProj:
    """Where a point lands in a view of 200 by 100 pixels."""
    return project_world_to_screen(view, x, y, z, 0.0, 0.0, 200.0, 100.0)


def _assert_same_view(a: CameraDataGPU, b: CameraDataGPU) raises:
    var x = a
    var y = b
    var p = Pointer(to=x).unsafe_bitcast[Float32]()
    var q = Pointer(to=y).unsafe_bitcast[Float32]()
    for i in range(24):
        assert_almost_equal(p[unsafe_offset=i], q[unsafe_offset=i], atol=1e-4)


def test_a_lens_shows_its_field_of_view_or_its_height() raises:
    # At 45 degrees it draws what the orbit with the same angles drew, so the starter scenes look as before.
    var st = SceneState.default()
    _assert_same_view(
        build_camera_from_component(CameraView.on_orbit(SceneCamera.perspective(45.0), st), 1.6),
        build_orbit_camera_gpu(1.6, st.cam_yaw, st.cam_pitch, st.cam_dist, st.cam_target_x, st.cam_target_y, st.cam_target_z),
    )
    # The distance to what it looks at, and half the height that it shows there.
    for lens, distance, half in [
        (SceneCamera.perspective(45.0), Float32(6), Float32(2.4852814)), (SceneCamera.perspective(90.0), Float32(6), Float32(6)),
        (SceneCamera.orthographic(5.0), Float32(6), Float32(2.5)), (SceneCamera.orthographic(5.0), Float32(60), Float32(2.5)),
    ]:
        var view = build_camera_from_component(CameraView(lens, Vec3f(1, 2, distance), Quat.identity()), 2.0)
        var top = _seen(view, 1, 2 + half, 0)
        var side = _seen(view, 1 + 2 * half, 2, 0)
        assert_true(top.visible and side.visible)
        assert_almost_equal(top.sx, Float32(100), atol=1e-3)
        assert_almost_equal(top.sy, Float32(0), atol=1e-3)
        assert_almost_equal(side.sx, Float32(200), atol=1e-3)
        assert_almost_equal(side.sy, Float32(50), atol=1e-3)
        assert_false(_seen(view, 1, 2, distance + 1).visible)
    # Straight down, north stays up on the screen.
    var plan = SceneCamera.orthographic(10.0)
    plan.pitch = PI * 0.5
    var view = build_camera_from_component(CameraView(plan, Vec3f(0, 20, 0), Quat.identity()), 2.0)
    var north = _seen(view, 0, 0, -5)
    var east = _seen(view, 10, 0, 0)
    assert_true(north.visible and abs(north.sx - 100) < 1e-3 and abs(north.sy) < 1e-3)
    assert_true(east.visible and abs(east.sx - 200) < 1e-3 and abs(east.sy - 50) < 1e-3)


def test_a_camera_looks_with_its_entity() raises:
    var w = _tracked_world(64)
    var cids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var arm = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 0, 2, 0
    )
    _ = ecs_spawn_primitive(w, cids, PRIM_CAMERA, 0, 0, 3, _tracked_alloc, _tracked_free, arm)
    # It looks back at its arm, which turns a quarter about Y and carries it along to +X.
    assert_true(ecs_place_entity(w.raw_mut(), _tracked_alloc, _tracked_free, arm, Vec3f(0, 2, 0), Quat.from_axis_angle(Vec3f(0, 1, 0), PI * 0.5)))
    var camera = scene_active_camera(w).value()
    assert_true((camera.eye - Vec3f(3, 2, 0)).length() < 1e-5)
    var ahead = _seen(build_camera_from_component(camera, 2.0), 0, 2, 0)
    assert_true(ahead.visible and abs(ahead.sx - 100) < 1e-3 and abs(ahead.sy - 50) < 1e-3)
    scene_follow_camera(w)
    var st = scene_state_get(w)
    assert_almost_equal(st.cam_yaw, PI * 0.5, atol=1e-5)
    assert_almost_equal(st.cam_target_x, 3 - camera.lens.dist, atol=1e-5)
    # Straight down, only the right side of the view tells the heading.
    assert_true(ecs_place_entity(w.raw_mut(), _tracked_alloc, _tracked_free, arm, Vec3f(0, 2, 0), Quat.from_axis_angle(Vec3f(1, 0, 0), PI * -0.5)))
    scene_follow_camera(w)
    st = scene_state_get(w)
    assert_almost_equal(st.cam_yaw, Float32(0), atol=1e-3)
    assert_almost_equal(st.cam_pitch, PI * 0.5, atol=1e-3)
    w^.destroy()


def test_the_game_looks_through_its_first_enabled_camera() raises:
    var w = _tracked_world(64)
    var cids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var orbit = rhi_view_camera(w, 2.0, SceneView.editor)
    assert_false(scene_active_camera(w))
    _assert_same_view(rhi_view_camera(w, 2.0, SceneView.game), orbit)
    var wide = ecs_spawn_primitive(w, cids, PRIM_CAMERA, 0, 1, 9, _tracked_alloc, _tracked_free)
    var flat = ecs_spawn_primitive(w, cids, PRIM_CAMERA, 0, 3, 9, _tracked_alloc, _tracked_free)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, wide, cids.camera_cid, SceneCamera.perspective(90.0)))
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, flat, cids.camera_cid, SceneCamera.orthographic(4.0)))

    # Edit keeps its orbit. The game stands at the camera, and the paused view starts there with the same lens.
    _assert_same_view(rhi_view_camera(w, 2.0, SceneView.editor), orbit)
    var game = rhi_view_camera(w, 2.0, SceneView.game)
    assert_equal((game.cam_local_x, game.cam_local_y, game.cam_local_z), (Float32(0), Float32(1), Float32(9)))
    scene_follow_camera(w)
    _assert_same_view(rhi_view_camera(w, 2.0, SceneView.paused), game)

    # A project that moves the orbit leads from then on, through the lens of the camera.
    scene_set_camera(w, 0.5, 0.2, 5.0, 1.0, 2.0, 3.0)
    scene_follow_camera(w)
    var led = scene_state_get(w)
    assert_equal((led.cam_yaw, led.cam_dist, led.cam_target_z), (Float32(0.5), Float32(5.0), Float32(3.0)))
    _assert_same_view(
        rhi_view_camera(w, 2.0, SceneView.game), build_camera_from_component(CameraView.on_orbit(SceneCamera.perspective(90.0), led), 2.0)
    )

    # Without the first camera, the next one draws. A disabled entity and a cleared flag both leave the game.
    led.orbit_leads = 0
    scene_state_set(w, led)
    assert_true(ecs_transition_component(w.raw_mut(), _tracked_alloc, _tracked_free, wide, COMP_DISABLED, 0))
    assert_equal(scene_active_camera(w).value().eye.y, Float32(3))
    assert_equal(rhi_view_camera(w, 2.0, SceneView.game).m15, Float32(1))  # Orthographic
    var off = SceneCamera.orthographic(4.0)
    off.flags = 0
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, flat, cids.camera_cid, off))
    assert_false(scene_active_camera(w))
    w^.destroy()


def test_scene_light_counts_and_gpu_capacity() raises:
    var tr = _tracker_begin()
    var w = _tracked_world(512)
    var cids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    # Disabled entities, prefabs and lights with the enabled flag cleared never consume a slot.
    var excluded: List[UInt64] = [COMP_DISABLED, COMP_PREFAB, 0]
    for mask in excluded:
        var eid = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, COMP_TRANSFORM | mask, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
        var light = SceneLight.point(1.0, 1.0, 1.0)
        if mask == 0:
            light.flags = 0
        assert_true(ecs_set_typed[SceneLight](w.raw_mut(), _tracked_alloc, _tracked_free, eid, cids.light_cid, light))

    # Include a guard record after the 256 slots. Poison both runs independently.
    comptime capacity = CAMERA_LIGHT_ARRAY_OFFSET + 257 * 64
    var mem = _tracked_alloc(UInt64(capacity), 64).value()
    var addr = UInt64(Int(mem))
    var words = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(mem))
    var hdr = Pointer[GpuLightEnvHeader32, ImmAnyOrigin](unsafe_from_address=Int(mem) + CAMERA_LIGHT_HEADER_OFFSET)
    var lights = Pointer[GpuLight64, ImmAnyOrigin](unsafe_from_address=Int(mem) + CAMERA_LIGHT_ARRAY_OFFSET)
    var cases: List[Int] = [0, 1, 16, 64, 256, 257]
    var spawned = 0
    for requested in cases:
        while spawned < requested:
            spawned += 1
            var eid = ecs_spawn_primitive(w, cids, PRIM_POINT_LIGHT, Float32(spawned), 0.0, 0.0, _tracked_alloc, _tracked_free)
            assert_true(ecs_is_alive(w.raw(), eid))
            if spawned == 257:
                # The light cap must not hide a later environment.
                var env = SceneEnvironment.studio_default()
                env.sky_mode = SKY_MODE_ATMOSPHERE
                env.sun_intensity = 0.0
                assert_true(ecs_set_typed[SceneEnvironment](w.raw_mut(), _tracked_alloc, _tracked_free, eid, cids.env_cid, env))
        var packed = min(requested, 256)
        for run in range(2):
            for i in range(capacity // 4):
                words[unsafe_offset=i] = 0xDEADBEEF
            if run == 0:
                assert_equal(rhi_sync_world_lights_and_env(w, addr), UInt32(packed))
            else:
                var counts = rhi_sync_lights_and_env_counts(w, cids, addr)
                assert_equal(counts.requested, UInt32(requested))
                assert_equal(counts.packed, UInt32(packed))
                assert_equal(counts.discarded, UInt32(requested - packed))
            assert_equal(hdr[].light_count, UInt32(packed))
            if requested == 257:
                assert_equal(hdr[].sky_mode, SKY_MODE_ATMOSPHERE)
                assert_true((hdr[].flags & ENV_FLAG_AMBIENT) != 0)
                assert_equal(hdr[].sun_intensity, Float32(0.0))
            else:
                assert_equal(hdr[].flags & ENV_FLAG_AMBIENT, UInt32(0))
                assert_equal(hdr[].sun_intensity, Float32(1.0))
            for i in range(packed):
                assert_equal(lights[unsafe_offset=i].pos_x, Float32(i + 1))
            for i in range(CAMERA_LIGHT_HEADER_OFFSET // 4):
                if i * 4 != CAMERA_SUN_AZIMUTH_OFFSET and i * 4 != CAMERA_SUN_ELEVATION_OFFSET:
                    assert_equal(words[unsafe_offset=i], UInt32(0xDEADBEEF))
            for i in range((CAMERA_LIGHT_ARRAY_OFFSET + packed * 64) // 4, capacity // 4):
                assert_equal(words[unsafe_offset=i], UInt32(0xDEADBEEF))

    _tracked_free(mem, UInt64(capacity))
    w^.destroy()
    assert_equal(tr[unsafe_offset=0], tr[unsafe_offset=1])
    assert_equal(tr[unsafe_offset=2], UInt64(0))
    _tracker_end(tr)


def test_planner_empties_the_gpu_slots_of_prefabs() raises:
    comptime MESH = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 64, _tracked_free), Int32(0))
    _ = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, MESH, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    var prefab = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, MESH | COMP_PREFAB, 0, INVALID_ENTITY, 2.0, 0.0, 0.0)
    assert_equal(ecs_instantiate_prefab(w.raw_mut(), _tracked_alloc, _tracked_free, prefab, 2), 2)
    _ = ecs_propagate_waves(w.raw_mut(), True)

    # A slot shows the last entity that had it until a packet replaces the instance, so a prefab needs one too.
    var left_behind = DirtyXformPacket(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0)
    var instances = List[DirtyXformPacket](length=4, fill=left_behind)
    var ring = List[DirtyXformPacket](length=4, fill=left_behind)
    var flushed: UInt32 = 0
    var sent = _pack_dirty_xform_packets_impl(w.raw().archetypes(), w.archetype_count(), Span(ring), 4, -1, flushed)
    for i in range(Int(sent)):
        instances[Int(ring[i].gpu_slot)] = ring[i]
    assert_equal(scene_gpu_slot_count(w), UInt32(4))
    for slot in range(4):
        var shown = _gpu_slots(w).value()[].owners()[slot] != prefab
        assert_equal(instances[slot].sphere_r > 0.0, shown)
        assert_equal(instances[slot].c0x, Float32(1.0) if shown else Float32(0.0))
    w^.destroy()


# ==============================================================================
# Test 7: Milestone 10 - Keyframe Property & Transform Curve Tracks + ECS Sync
# ==============================================================================
def test_milestone10_keyframe_scalar_and_transform_curves() raises:
    verify_curve_layouts()
    var sk = List[ScalarKeyframe](capacity=3)
    sk.append(ScalarKeyframe(0.0, 0.0, 0.0, 2.0))
    sk.append(ScalarKeyframe(1.0, 10.0, 2.0, 0.0))
    sk.append(ScalarKeyframe(2.0, 2.0, 0.0, 0.0))
    var sp = Pointer[ScalarKeyframe, ImmAnyOrigin](unsafe_from_address=Int(sk.unsafe_ptr()))
    assert_almost_equal(eval_scalar_curve(sp, 3, 0.5, CURVE_STEP, WRAP_CLAMP), Float32(0.0), atol=1e-5)
    assert_almost_equal(eval_scalar_curve(sp, 3, 0.5, CURVE_LINEAR, WRAP_CLAMP), Float32(5.0), atol=1e-5)
    assert_almost_equal(eval_scalar_curve(sp, 3, 0.5, CURVE_EASE_IN_OUT, WRAP_CLAMP), Float32(5.0), atol=1e-5)
    assert_almost_equal(eval_scalar_curve(sp, 3, 0.25, CURVE_EASE_IN_OUT, WRAP_CLAMP), Float32(1.5625), atol=1e-4)
    # Cubic Hermite tangent influence at midpoint (0.5 -> 5.0 + (2-2)/8 = 5.0; at 0.25 > linear 2.5 due to out_tangent=2)
    var h25 = eval_scalar_curve(sp, 3, 0.25, CURVE_CUBIC_HERMITE, WRAP_CLAMP)
    assert_true(h25 > Float32(1.0) and h25 < Float32(4.5))
    # Loop & Ping-Pong wrap modes
    assert_almost_equal(eval_scalar_curve(sp, 3, 2.5, CURVE_LINEAR, WRAP_LOOP), Float32(5.0), atol=1e-4)
    assert_almost_equal(eval_scalar_curve(sp, 3, 2.5, CURVE_LINEAR, WRAP_PING_PONG), Float32(6.0), atol=1e-4)
    keep(sk)


def test_scene_physics_follows_yaw_and_keeps_the_resting_pose() raises:
    comptime STATIC = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    var w = _tracked_world(64)
    # A 4 m wall turned by 45 degrees, with a box above its far end
    _ = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, STATIC, 0, INVALID_ENTITY, 0, 1, 0, sx=4, sy=2, sz=0.4, yaw=0.7853982
    )
    var box = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, STATIC | COMP_VELOCITY, 0, INVALID_ENTITY, 1.2, 2.55, -1.2
    )
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    for _ in range(180):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, Float32(1.0 / 60.0))
    assert_equal(physics.stats.sleeping_count, UInt32(1))
    var pose = ecs_get_telemetry(w.raw(), box)
    assert_almost_equal(pose.world_y, Float32(2.5), atol=5e-3)
    assert_equal(pose.world_y, physics.f32_col(physics.off_py)[unsafe_offset=2])
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def test_scene_physics_keeps_real_time_at_any_frame_rate() raises:
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    var keys = InputActionMap.empty()
    var skin = SkinRuntime.empty()
    var frame = FrameState(
        0, 0.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
    for fps in [144, 60, 10, 4]:
        var w = _tracked_world(64)
        var box = ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_VELOCITY, 0, INVALID_ENTITY, 0, 20, 0
        )
        var physics = PhysicsWorld.empty()
        assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
        scene_set_sim_running(w, 1)
        var clock = SimClock()
        assert_true(clock.blend.reserve(_tracked_alloc))
        var host = SimHost(None, None, sp, 64, HudBuffer(), 0, 0, 0, 0, True, False, True, False, None)
        var ticks = 0
        var tape = SessionTape()
        for _ in range(fps):
            ticks += sim_step_frame(w, physics, audio, skin, keys, clock, tape, frame, host, Float32(1.0) / Float32(fps))
        assert_equal(ticks, 60)
        clock.blend.release(_tracked_free)
        assert_almost_equal(ecs_get_telemetry(w.raw(), box).world_y, Float32(15.176), atol=5e-3)
        physics_world_destroy(physics, _tracked_free)
        w^.destroy()
    keep(scratch)


def test_scene_resize_keeps_the_motion_of_a_falling_box() raises:
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    var w = _tracked_world(64)
    var box = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_VELOCITY, 0, INVALID_ENTITY, 0, 20, 0
    )
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    for i in range(60):
        if i == 30:
            var rec = w.raw().entities()[unsafe_offset=Int(entity_index(box))]
            slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=Int(rec.row_in_slab)] = 2.0
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, Float32(1.0 / 60.0))
    assert_almost_equal(ecs_get_telemetry(w.raw(), box).world_y, Float32(15.176), atol=5e-3)  # one second of fall
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def test_scene_boxes_fall_asleep_on_turned_walls() raises:
    comptime STATIC = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    var w = _tracked_world(64)
    var walls = List[UInt64]()
    for i in range(16):
        var x = Float32(i * 8)
        walls.append(ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, STATIC, 0, INVALID_ENTITY, x, 1, 0, sx=4, sy=2, sz=4))
        _ = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, STATIC | COMP_VELOCITY, 0, INVALID_ENTITY, x, 2.55, 0)
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    # Turn the walls after the build, so the colliders follow the new yaws.
    for i in range(16):
        var rec = w.raw().entities()[unsafe_offset=Int(entity_index(walls[i]))]
        slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)] = Float32(i + 1) * 0.37
    for _ in range(180):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, Float32(1.0 / 60.0))
    assert_equal(physics.stats.sleeping_count, UInt32(16))
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def test_scene_colliders_follow_what_the_project_changes() raises:
    comptime STATIC = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    comptime DT = Float32(1.0 / 60.0)
    var w = _tracked_world(64)
    var ids = List[UInt64]()
    for x in [0, 10, 20]:
        ids.append(ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, STATIC | (COMP_VELOCITY if x == 20 else UInt64(0)), 0, INVALID_ENTITY, Float32(x), 0.5, 0
        ))
    # A part of the dynamic box, which must not carry it away
    _ = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, STATIC | COMP_HIERARCHY, 0, ids[2], 0, 0.5, 0)
    _ = ecs_propagate_waves(w.raw_mut())
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    for _ in range(120):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        _ = ecs_propagate_waves(w.raw_mut())
    assert_equal(physics.stats.sleeping_count, UInt32(1))

    ecs_set_local_pos(w.raw_mut(), ids[0], 5, 0.5, 0)
    ecs_set_local_pos(w.raw_mut(), ids[2], 30, 0.5, 0)
    _ = ecs_despawn(w.raw_mut(), ids[1])
    _ = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, STATIC, 0, INVALID_ENTITY, 40, 0.5, 0)
    _ = ecs_propagate_waves(w.raw_mut())
    for _ in range(3):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        _ = ecs_propagate_waves(w.raw_mut())
    assert_equal(physics.body_count, 4)  # The ground and one box each at 5, 30 and 40
    for x in [0, 5, 10, 20, 30, 40]:
        var hit = physics_raycast(physics, Vec3f(Float32(x), 5, 0), Vec3f(0, -1, 0), 4.5)
        assert_equal(hit.hit != 0, x == 5 or x == 30 or x == 40)
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def test_scene_gives_a_body_to_every_spawn() raises:
    """The physics world starts with room for 256 bodies, and the project fills the 1023 entity slots."""
    comptime BOX = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_VELOCITY
    var tr = _tracker_begin()
    var w = _tracked_world(1024)
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 128](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    assert_equal(physics.capacity, 256)
    var boxes = List[UInt64]()
    for _ in range(120):
        for _ in range(min(1023 - len(boxes), 32)):
            var n = len(boxes)
            boxes.append(ecs_spawn_archetype(
                w.raw_mut(), _tracked_alloc, _tracked_free, BOX, 0, INVALID_ENTITY, Float32(n % 32) * 2, 1, Float32(n // 32) * 2
            ))
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 128, Float32(1.0 / 60.0))
    assert_equal(physics.body_count, 1024)  # With the ground
    for box in boxes:
        assert_almost_equal(ecs_get_telemetry(w.raw(), box).world_y, Float32(0.5), atol=5e-3)
        assert_equal(sim_body_of(physics, box), _scan_for_body(physics, box))
    keep(scratch)
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))  # As a restart does
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()
    assert_equal(tr[unsafe_offset=0], tr[unsafe_offset=1])
    assert_equal(tr[unsafe_offset=2], UInt64(0))
    _tracker_end(tr)


def test_scene_bodies_fall_over_with_their_parts() raises:
    comptime DRAWN = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var w = _tracked_world(64)
    # A post pushed at its foot, with a lamp on top. Nothing in the scene has a basis yet.
    var post = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN | COMP_VELOCITY, 0, INVALID_ENTITY, 0, 1.5, 0, 6, 0, 1.5, 0.4, 3, 0.4, 0.5
    )
    var lamp = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, post, 0.1, 1.6, 0, 0, 0, 0, 0.3, 0.2, 0.3, 0.9)
    # A body that hangs from another one is drawn at its own pose, also asleep while the other moves, and only turns by its yaw.
    var rider = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN | COMP_VELOCITY, 0, post, 20, -1, 0)
    _ = ecs_propagate_waves(w.raw_mut())
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    var start = body_quat(physics, 1)
    var away = start.conjugate().rotate_vec3(Vec3f(0.1, 1.6, 0))
    var leaning = Quat.from_axis_angle(Vec3f(1, 0, 0), -0.3)
    for i in range(361):
        # The project stands it up again. Then it falls the other way.
        if i == 180:
            assert_true(ecs_set_rotation(w.raw_mut(), _tracked_alloc, _tracked_free, post, leaning))
            ecs_set_local_pos(w.raw_mut(), post, 0, 1.6, 0)
        _ = ecs_propagate_waves(w.raw_mut())
        var basis = ecs_basis_component(w.raw())
        if i > 0 and i != 180:
            var q = body_quat(physics, 1)
            var pos = load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, 1)
            for part in range(2):
                var b = ecs_get_planar_fast[WorldBasis](w.raw(), lamp if part else post, basis).value()
                var at = ecs_get_telemetry(w.raw(), lamp if part else post)
                var turn = q.mul(start.conjugate()).mul(Quat.from_yaw(0.9)) if part else q
                var size = Vec3f(0.3, 0.2, 0.3) if part else Vec3f(0.4, 3, 0.4)
                assert_true((Vec3f(b.xx, b.xy, b.xz) - turn.rotate_vec3(Vec3f(size.x, 0, 0))).length() < 1e-4)
                assert_true((Vec3f(b.yx, b.yy, b.yz) - turn.rotate_vec3(Vec3f(0, size.y, 0))).length() < 1e-4)
                assert_true((Vec3f(b.zx, b.zy, b.zz) - turn.rotate_vec3(Vec3f(0, 0, size.z))).length() < 1e-4)
                assert_true((Vec3f(at.world_x, at.world_y, at.world_z) - pos - (q.rotate_vec3(away) if part else Vec3f(0, 0, 0))).length() < 1e-4)
        if i == 179 or i == 360:
            # It lies on the floor, and it is drawn there.
            assert_almost_equal(ecs_get_telemetry(w.raw(), post).world_y, Float32(0.2), atol=0.01)
            assert_true(abs(ecs_get_planar_fast[WorldBasis](w.raw(), post, basis).value().yy) < 0.1)
            var own = load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, 2)
            var drawn = ecs_get_telemetry(w.raw(), rider)
            assert_true((Vec3f(drawn.world_x, drawn.world_y, drawn.world_z) - own).length() < 1e-4)
            assert_false(Bool(ecs_get_planar_fast[WorldBasis](w.raw(), rider, basis)))
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, Float32(1.0 / 60.0))
        if i == 180:
            assert_true(abs(body_quat(physics, 1).dot(leaning)) > 0.999)

    # A static ramp in a turned group: its collider has the rotation that it shows, also after the project turns it.
    var group = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN & ~COMP_RENDER, 0, INVALID_ENTITY, 10, 4, 0)
    var ramp = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, group, 1, 0, 0, 0, 0, 0, 4, 0.5, 1)
    var base = Quat.from_yaw(0.6)
    assert_true(ecs_set_rotation(w.raw_mut(), _tracked_alloc, _tracked_free, group, base))
    for k in range(2):
        var own = Quat.from_axis_angle(Vec3f(1, 0, 0) if k == 0 else Vec3f(0, 0, 1), 0.9)
        assert_true(ecs_set_rotation(w.raw_mut(), _tracked_alloc, _tracked_free, ramp, own))
        _ = ecs_propagate_waves(w.raw_mut())
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, Float32(1.0 / 60.0))
        assert_almost_equal(abs(body_quat(physics, 3).dot(base.mul(own))), Float32(1), atol=1e-5)
        var at = load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, 3)
        assert_true((at - Vec3f(10, 4, 0) - base.rotate_vec3(Vec3f(1, 0, 0))).length() < 1e-4)
        assert_true((load_vec3(physics, physics.off_hx, physics.off_hy, physics.off_hz, 3) - Vec3f(2, 0.25, 0.5)).length() < 1e-4)

    # A body in the turned group moves in the world, and its local values are in the axes of the group.
    var parcel = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN | COMP_VELOCITY, 0, group, 0, 3, 6, 0, 0, 0, 1, 2, 1)
    _ = ecs_propagate_waves(w.raw_mut())
    for _ in range(90):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, Float32(1.0 / 60.0))
        _ = ecs_propagate_waves(w.raw_mut())
        var at = ecs_get_telemetry(w.raw(), parcel)
        assert_true((Vec3f(at.world_x, at.world_y, at.world_z) - load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, 4)).length() < 1e-4)
        assert_true((ecs_frame(w.raw(), parcel).y - body_quat(physics, 4).rotate_vec3(Vec3f(0, 2, 0))).length() < 1e-4)
    assert_true(ecs_has_component(w.raw(), parcel, ecs_basis_component(w.raw())))
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def test_scene_colliders_take_the_shape_of_the_mesh() raises:
    comptime DRAWN = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    comptime DT = Float32(1.0 / 60.0)
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 1024, _tracked_free), Int32(0))
    var ids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)

    def spawn(mut w: World, mask: UInt64, mesh: UInt32, x: Float32, y: Float32, size: Vec3f) raises -> UInt64:
        var eid = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, mask, 0, INVALID_ENTITY, x, y, 0, 0, 0, 0, size.x, size.y, size.z)
        if mesh != 0:
            assert_true(ecs_set_authored_mesh(w, _tracked_alloc, _tracked_free, eid, mesh))
        return eid

    # The kind of each mesh, its size, and the shape and half extents of its body.
    var ball = spawn(w, DRAWN | COMP_VELOCITY, PRIM_SPHERE, 0, 5, Vec3f(1, 1, 1))
    _ = spawn(w, DRAWN, PRIM_CAPSULE, 10, 5, Vec3f(0.7, 1.7, 0.7))
    _ = spawn(w, DRAWN, PRIM_SPHERE, 20, 5, Vec3f(2, 0.5, 2))
    _ = spawn(w, DRAWN, PRIM_CUBE, 30, 5, Vec3f(1, 2, 0.1))
    var wall = spawn(w, DRAWN & ~COMP_RENDER, 0, 40, -3, Vec3f(1, 1, 1))
    var ghost = spawn(w, DRAWN, PRIM_CUBE, 50, 5, Vec3f(1, 1, 1))
    _ = spawn(w, DRAWN & ~COMP_RENDER, 0, 60, 5, Vec3f(1, 1, 1))  # A group without a collider
    var ramp = spawn(w, DRAWN, PRIM_CUBE, 0, 4, Vec3f(20, 0.4, 4))
    assert_true(ecs_set_rotation(w.raw_mut(), _tracked_alloc, _tracked_free, ramp, Quat.from_axis_angle(Vec3f(0, 0, 1), -0.3)))
    var look = Collider(COLLIDER_BOX, 6, 4, 0.1, 0.9, 0.0, 1.0)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, wall, ids.collider_cid, look))
    look.shape = COLLIDER_NONE
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, ghost, ids.collider_cid, look))
    _ = ecs_propagate_waves(w.raw_mut())
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    assert_equal(physics.body_count, 7)  # With the ground
    var kinds = [SHAPE_SPHERE, SHAPE_CAPSULE, SHAPE_BOX, SHAPE_BOX, SHAPE_BOX]
    var halves = [Vec3f(0.5, 0.5, 0.5), Vec3f(0.35, 0.5, 0.35), Vec3f(1, 0.25, 1), Vec3f(0.5, 1, 0.15), Vec3f(3, 2, 0.05)]
    for i in range(5):
        assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=i + 1], kinds[i])
        assert_true((load_vec3(physics, physics.off_hx, physics.off_hy, physics.off_hz, i + 1) - halves[i]).length() < 1e-5)

    # The ball rolls down the ramp without slipping: it turns as fast as it advances.
    for _ in range(100):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        _ = ecs_propagate_waves(w.raw_mut())
    var vel = load_vec3(physics, physics.off_vx, physics.off_vy, physics.off_vz, 1)
    var spin = load_vec3(physics, physics.off_wx, physics.off_wy, physics.off_wz, 1)
    assert_true(vel.x > 1.0)
    assert_almost_equal(-spin.z * 0.5, vel.length(), atol=0.05)

    # An edit while it runs takes effect at the next step, and the body keeps its motion.
    var heavy = Collider(COLLIDER_CAPSULE, 1, 2, 1, 0.3, 0.4, 5.0)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, ball, ids.collider_cid, heavy))
    for _ in range(3):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    var hit = -1
    for b in range(physics.high_water):
        if physics.u64_col(physics.off_entity)[unsafe_offset=b] == ball and (physics.u32_col(physics.off_flags)[unsafe_offset=b] & 1) != 0:
            hit = b
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=hit], SHAPE_CAPSULE)
    assert_almost_equal(physics.f32_col(physics.off_inv_mass)[unsafe_offset=hit], Float32(0.2), atol=1e-6)
    assert_almost_equal(physics.f32_col(physics.off_friction)[unsafe_offset=hit], Float32(0.3), atol=1e-6)
    assert_true(load_vec3(physics, physics.off_vx, physics.off_vy, physics.off_vz, hit).length() > 0.7 * vel.length())
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def test_level_hull_and_trimesh_colliders() raises:
    comptime DRAWN = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    comptime DT = Float32(1.0 / 60.0)
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 1024, _tracked_free), Int32(0))
    var ids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)

    var ramp_verts: Array[Vec3f, 4] = [
        Vec3f(-4.0, 3.4, -4.0),
        Vec3f(-4.0, 3.4, 4.0),
        Vec3f(4.0, 0.6, 4.0),
        Vec3f(4.0, 0.6, -4.0),
    ]
    var ramp_idx: Array[UInt32, 6] = [0, 1, 2, 0, 2, 3]
    var mesh_id = sim_register_level_mesh(w, ramp_verts.unsafe_ptr().as_imm(), 4, ramp_idx.unsafe_ptr().as_imm(), 2)
    assert_true(mesh_id > 0)
    _ = ramp_verts[0]
    _ = ramp_idx[0]

    # Truncated pyramid with non-zero center of mass offset in Y.
    var hull_verts: Array[Vec3f, 8] = [
        Vec3f(-0.45, 0.0, -0.45), Vec3f(0.45, 0.0, -0.45),
        Vec3f(0.45, 0.0, 0.45), Vec3f(-0.45, 0.0, 0.45),
        Vec3f(-0.25, 0.6, -0.25), Vec3f(0.25, 0.6, -0.25),
        Vec3f(0.25, 0.6, 0.25), Vec3f(-0.25, 0.6, 0.25),
    ]
    var hull_id = sim_register_level_hull(w, hull_verts.unsafe_ptr().as_imm(), 8)
    assert_true(hull_id > 0)
    _ = hull_verts[0]

    var ramp = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, INVALID_ENTITY, 0, 0, 0)
    assert_true(sim_set_level_collider(w, ramp, COLLIDER_TRIMESH, mesh_id, 0.15, 0.0, 0.0))
    var slider = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN | COMP_VELOCITY, 0, INVALID_ENTITY, 0, 2.35, 0)
    assert_true(sim_set_level_collider(w, slider, COLLIDER_HULL, hull_id, 0.12, 0.0, 2.0))
    var morph = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN | COMP_VELOCITY, 0, INVALID_ENTITY, 10, 6.0, 0)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, morph, ids.collider_cid, Collider(COLLIDER_BOX, 1, 1, 1, 0.5, 0.0, 1.0)))
    _ = ecs_propagate_waves(w.raw_mut())

    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))

    var ramp_b = -1
    var slider_b = -1
    for b in range(physics.high_water):
        if (physics.u32_col(physics.off_flags)[unsafe_offset=b] & 1) == 0:
            continue
        var eid = physics.u64_col(physics.off_entity)[unsafe_offset=b]
        if eid == ramp:
            ramp_b = b
        elif eid == slider:
            slider_b = b
    assert_true(ramp_b >= 0 and slider_b >= 0)
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=ramp_b], SHAPE_MESH)
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=slider_b], SHAPE_HULL)
    assert_almost_equal(physics.f32_col(physics.off_inv_mass)[unsafe_offset=slider_b], Float32(0.5), atol=1e-6)

    for _ in range(90):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        _ = ecs_propagate_waves(w.raw_mut())

    var end_pos = ecs_get_telemetry(w.raw(), slider)
    var ramp_y_at_x = Float32(2.0) - Float32(0.35) * end_pos.world_x
    assert_true(end_pos.world_x > Float32(0.4))
    assert_true(end_pos.world_y >= ramp_y_at_x - Float32(0.25))

    # Hot-swap a moving box into a convex hull during Play and keep its falling velocity.
    var morph_before_vy = Float32(0.0)
    for b in range(physics.high_water):
        if physics.u64_col(physics.off_entity)[unsafe_offset=b] == morph and (physics.u32_col(physics.off_flags)[unsafe_offset=b] & 1) != 0:
            morph_before_vy = physics.f32_col(physics.off_vy)[unsafe_offset=b]
    assert_true(sim_set_level_collider(w, morph, COLLIDER_HULL, hull_id, 0.25, 0.1, 4.0))
    for _ in range(3):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    var morph_b = -1
    for b in range(physics.high_water):
        if physics.u64_col(physics.off_entity)[unsafe_offset=b] == morph and (physics.u32_col(physics.off_flags)[unsafe_offset=b] & 1) != 0:
            morph_b = b
    assert_true(morph_b >= 0)
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=morph_b], SHAPE_HULL)
    assert_almost_equal(physics.f32_col(physics.off_inv_mass)[unsafe_offset=morph_b], Float32(0.25), atol=1e-6)
    assert_true(abs(physics.f32_col(physics.off_vy)[unsafe_offset=morph_b] - morph_before_vy) < Float32(2.0))

    keep(scratch)
    sim_level_colliders_destroy(w, _tracked_free)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def _corners(half: Vec3f, top: Float32) -> List[Vec3f]:
    """A box around the origin whose upper face is `top` times as wide as the lower one."""
    var points = List[Vec3f]()
    for i in range(8):
        var wide = top if (i & 2) != 0 else Float32(1.0)
        points.append(Vec3f(
            half.x * wide if (i & 1) != 0 else -half.x * wide, half.y if (i & 2) != 0 else -half.y,
            half.z * wide if (i & 4) != 0 else -half.z * wide,
        ))
    return points^


def _box_triangles() -> List[UInt32]:
    """Of `_corners`, counterclockwise seen from outside."""
    return [0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5]


def _body_of(physics: PhysicsWorld, entity: UInt64) raises -> Int:
    var body = sim_body_of(physics, entity)
    assert_true(body != INVALID_BODY)
    return body_handle_index(body)


def _settle(mut w: World, mut physics: PhysicsWorld, ticks: Int = 150):
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=0)
    for _ in range(ticks):
        _ = sim_step_physics_with_audio(w, physics, audio, UInt64(Int(scratch.unsafe_ptr())), 64, Float32(1.0 / 60.0))
        _ = ecs_propagate_waves(w.raw_mut())
    keep(scratch)


def test_level_collider_scale() raises:
    comptime BALL = _FIXED_BOX | COMP_VELOCITY
    var track = _tracker_begin()
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 1024, _tracked_free), Int32(0))
    var ids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var points = _corners(Vec3f(0.5, 0.1, 0.5), 1.0)
    var triangles = _box_triangles()
    var slab = sim_register_level_mesh(w, points.unsafe_ptr().as_imm(), 8, triangles.unsafe_ptr().as_imm(), 12)
    var post = sim_register_level_hull(w, points.unsafe_ptr().as_imm(), 8, Vec3f(2.0, 2.0, 2.0))
    assert_true(slab == 1 and post == 2)
    points.clear()  # The world has its own copies.
    triangles.clear()

    # A slab of 4 x 1 x 2 m, another of the same size, and one with a hull instead of triangles.
    var floor = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 1, 0, 0, 0, 0, 4, 5, 2)
    var twin = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 20, 1, 0, 0, 0, 0, 4, 5, 2)
    var hull = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 40, 1, 0, 0, 0, 0, 4, 5, 2)
    assert_true(sim_set_level_collider(w, floor, COLLIDER_TRIMESH, slab) and sim_set_level_collider(w, twin, COLLIDER_TRIMESH, slab))
    assert_true(sim_set_level_collider(w, hull, COLLIDER_HULL, post))
    var balls = List[UInt64]()
    for i in range(3):
        balls.append(ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, BALL, 0, INVALID_ENTITY, Float32(20 * i) + 1.5, 2.5, 0.5))
        var ball = Collider(COLLIDER_SPHERE, 1, 1, 1, 0.8, 0.0, 1.0)
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, balls[i], ids.collider_cid, ball))
    _ = ecs_propagate_waves(w.raw_mut())
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    _settle(w, physics)
    for ball in balls:
        assert_almost_equal(ecs_get_telemetry(w.raw(), ball).world_y, Float32(2.0), atol=0.02)
    assert_equal(body_level_address(physics, _body_of(physics, floor)), body_level_address(physics, _body_of(physics, twin)))
    var other = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 60, 1, 0, 0, 0, 0, 3, 3, 3)
    assert_true(sim_set_level_collider(w, other, COLLIDER_TRIMESH, slab))
    _settle(w, physics, 3)
    assert_true(body_level_address(physics, _body_of(physics, other)) != body_level_address(physics, _body_of(physics, twin)))
    # 2 m deep: 0.9 m from the middle there is slab, and 1.1 m from it only the ground.
    assert_almost_equal(physics_raycast(physics, Vec3f(-1.5, 5.0, 0.9), Vec3f(0.0, -1.0, 0.0), 10.0).distance, Float32(3.5), atol=1e-3)
    assert_almost_equal(physics_raycast(physics, Vec3f(-1.5, 5.0, 1.1), Vec3f(0.0, -1.0, 0.0), 10.0).distance, Float32(5.0), atol=1e-3)

    # A scale that changes while the game runs moves the surface, for its entity alone, and leaves no old shape behind.
    set_scale(w, Entity.from_raw(floor), Vec3f(4.0, 2.0, 2.0))
    _settle(w, physics)
    assert_almost_equal(ecs_get_telemetry(w.raw(), balls[0]).world_y, Float32(1.7), atol=0.02)
    assert_almost_equal(ecs_get_telemetry(w.raw(), balls[1]).world_y, Float32(2.0), atol=0.02)
    var live = track[] - track[unsafe_offset=1]
    for i in range(20):
        set_scale(w, Entity.from_raw(floor), Vec3f(4.0, 2.0 - Float32(i) * 0.05, 2.0))
        _settle(w, physics, 2)
    assert_equal(track[] - track[unsafe_offset=1], live)
    for bad in [Float32(0.0) / Float32(0.0), Float32(1.0) / Float32(0.0)]:  # No body, and nothing built in vain
        set_scale(w, Entity.from_raw(floor), Vec3f(4.0, bad, 2.0))
        _settle(w, physics, 5)
        assert_equal(sim_body_of(physics, floor), INVALID_BODY)
        assert_true(track[] - track[unsafe_offset=1] < live)
    set_scale(w, Entity.from_raw(floor), Vec3f(4.0, 5.0, 2.0))
    assert_true(sim_level_shape(w, slab, SHAPE_MESH, Vec3f(4.0, -1.0, 2.0)) is None)
    assert_true(sim_level_shape(w, slab, SHAPE_MESH, Vec3f(4.0, 0.0, 2.0)) is None)
    _settle(w, physics, 1)
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=_body_of(physics, floor)], SHAPE_MESH)

    physics_world_destroy(physics, _tracked_free)
    sim_world_destroy(w, _tracked_free)
    assert_equal(track[], track[unsafe_offset=1])
    _tracker_end(track)


struct _MeshHost:
    """A renderer whose imported files hold the same meshes from `first_mesh_id` on: a slab, a plinth and a flat card."""
    var file: GlbImport
    var missing: Bool  # No file can be read
    var stages: Int
    var loads: Int
    var queries: Int
    var path: Array[UInt8, 64]
    var points: List[Vec3f]
    var triangles: List[UInt32]
    var meshes: List[GlbMesh]
    var objects: List[GlbInstance]

    def __init__(out self):
        self.file = GlbImport.empty()
        self.missing = False
        self.stages = 0
        self.loads = 0
        self.queries = 0
        self.path = Array[UInt8, 64](fill=0)
        self.points = _corners(Vec3f(0.5, 0.1, 0.5), 1.0)
        self.points.extend(_corners(Vec3f(0.3, 0.5, 0.3), 0.5))
        self.points.extend(_corners(Vec3f(0.5, 0.0, 0.25), 1.0))
        self.triangles = _box_triangles()
        self.meshes = List[GlbMesh]()
        self.objects = List[GlbInstance]()

    def publish(mut self):
        var corners = self.points.unsafe_ptr().unsafe_bitcast[Float32]().as_imm().unsafe_origin_cast[ImmUntrackedOrigin]()
        var indices = self.triangles.unsafe_ptr().as_imm().unsafe_origin_cast[ImmUntrackedOrigin]()
        for i in range(3):
            self.meshes.append(GlbMesh(corners.unsafe_offset(24 * i), indices, 8, 36))
            self.objects.append(GlbInstance(
                StaticTuple[Float32, 3](fill=0), 1, StaticTuple[Float32, 4](fill=1), StaticTuple[Float32, 3](fill=0), 1, 1, 0, 0, 0,
                UInt32(i), UInt32(i), 0, 0,
            ))
        self.file.meshes_ptr = UInt64(Int(self.meshes.unsafe_ptr()))
        self.file.mesh_count = 3
        self.file.instances_ptr = UInt64(Int(self.objects.unsafe_ptr()))
        self.file.instance_count = 3
        self.file.first_mesh_id = 5
        self.file.first_material_id = 11


def _import_glb(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    result: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[_MeshHost]()[]
    var file = host.file
    if path:
        for i in range(64):
            host.path[i] = path.value()[unsafe_offset=i]
            if host.path[i] == 0:
                break
        host.stages += Int(mesh != 0)
        host.loads += Int(mesh == 0)
        if host.missing:
            return -1
    else:
        host.queries += 1
        if mesh - file.first_mesh_id >= 3:
            return -1
    result.unsafe_bitcast[GlbImport]()[] = file
    return 0


def _table_of(host: Pointer[_MeshHost, MutUntrackedOrigin]) -> HostRenderTable:
    """Only `ctx` and `import_glb` may be called."""
    var words = Array[UInt64, 8](fill=UInt64(Int(host)))
    var table = Pointer(to=words).unsafe_bitcast[HostRenderTable]()[]
    table.import_glb = _import_glb
    return table


def test_imported_meshes_collide_as_they_look() raises:
    comptime MOVING = _FIXED_BOX | COMP_VELOCITY
    var track = _tracker_begin()
    var host = _MeshHost()
    host.publish()
    var table = _table_of(Pointer(to=host).unsafe_origin_cast[MutUntrackedOrigin]())
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 1024, _tracked_free), Int32(0))
    var ids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var asset_cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
    var own = sim_register_level_hull(w, host.points.unsafe_ptr().as_imm(), 8)

    # Mesh slot, height, size, and whether it moves. The first slab lies in the ground but for its upper half meter.
    var slots: List[UInt32] = [5, 6, 7, 5, 0, 5, 5]
    var heights: List[Float32] = [-0.5, 3.0, 2.0, 1.0, 1.0, 1.0, 1.0]
    var sizes: List[Vec3f] = [
        Vec3f(4, 10, 4), Vec3f(2, 2, 2), Vec3f(2, 2, 2), Vec3f(2, 2, 2), Vec3f(0.1, 0.1, 0.1), Vec3f(1, 1, 1), Vec3f(3, 3, 3),
    ]
    var kinds = [SHAPE_MESH, SHAPE_HULL, SHAPE_BOX, SHAPE_BOX, SHAPE_BOX, SHAPE_HULL, SHAPE_MESH]
    var objects = List[UInt64]()
    for i in range(7):
        var size = sizes[i]
        var eid = ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, MOVING if i == 1 or i == 2 else _FIXED_BOX, 0, INVALID_ENTITY,
            Float32(10 * i), heights[i], 0, 0, 0, 0, size.x, size.y, size.z, 0, 11, 0, slots[i],
        )
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, eid, asset_cid, MeshAssetRef.empty()))
        objects.append(eid)
    # The fourth has a simple shape of the user, and the sixth a hull of the project. The last comes from a checkpoint of
    # another Play, whose ids mean nothing here.
    var box = Collider(COLLIDER_BOX, 1, 1, 1, 0.5, 0.0, 1.0)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, objects[3], ids.collider_cid, box))
    assert_true(sim_set_level_collider(w, objects[5], COLLIDER_HULL, own))
    assert_true(sim_set_level_collider(w, objects[6], COLLIDER_TRIMESH, 77, flags=LEVEL_REF_FROM_MESH))
    var ball = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, MOVING, 0, INVALID_ENTITY, 1.5, 3, 1.5)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, ball, ids.collider_cid, Collider(COLLIDER_SPHERE, 1, 1, 1, 0.8, 0.0, 1.0)))
    var template = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX | COMP_PREFAB, 0, INVALID_ENTITY, 0, 9, 9, 0, 0, 0, 1, 1, 1, 0, 11, 0, 6,
    )
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, template, asset_cid, MeshAssetRef.empty()))
    _ = ecs_propagate_waves(w.raw_mut())

    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free, table))
    for i in range(7):
        assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=_body_of(physics, objects[i])], kinds[i], String(i))
    # A flat card that moves is as thin as it looks, and without a mesh a small object keeps its size.
    for at in [(2, Vec3f(1.0, 0.01, 0.5)), (4, Vec3f(0.05, 0.05, 0.05))]:
        var b = _body_of(physics, objects[at[0]])
        assert_true((load_vec3(physics, physics.off_hx, physics.off_hy, physics.off_hz, b) - at[1]).length() < 1e-5)
    _settle(w, physics, 240)
    assert_almost_equal(ecs_get_telemetry(w.raw(), ball).world_y, Float32(1.0), atol=0.02)
    assert_almost_equal(ecs_get_telemetry(w.raw(), objects[1]).world_y, Float32(1.0), atol=0.02)
    assert_equal(host.loads, 0)

    # So does a copy that the project makes while the game runs, and an object that gets a collider without a shape.
    var copies: Array[Entity, 1] = [Entity.from_raw(0)]
    assert_equal(w.instantiate_prefab(Entity.from_raw(template), 1, Span(copies)), 1)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, objects[1], ids.collider_cid, Collider.of_mesh()))
    _settle(w, physics, 2)
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=_body_of(physics, copies[0].raw())], SHAPE_MESH)
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=_body_of(physics, objects[1])], SHAPE_HULL)
    assert_true(ecs_transition_component(w.raw_mut(), _tracked_alloc, _tracked_free, objects[1], COMP_VELOCITY, 1))
    _settle(w, physics, 1)
    assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=_body_of(physics, objects[1])], SHAPE_MESH)

    physics_world_destroy(physics, _tracked_free)
    sim_world_destroy(w, _tracked_free)
    assert_equal(track[], track[unsafe_offset=1])
    _tracker_end(track)
    keep(host.loads)


def _asset(path: StaticString, object: UInt32, material: UInt32, node: UInt64 = 0) -> MeshAssetRef:
    var asset = MeshAssetRef.empty()
    for i in range(path.byte_length()):
        asset.path[i] = path.as_bytes()[i]
    asset.object = object
    asset.material = material
    asset.node = node
    return asset


def test_scene_finds_its_mesh_files() raises:
    var good: List[StaticString] = ["assets/ramp.glb", "a/b c/Casa (1).GLB", "assets/..ramp.glb", "assets/silla-2.glb"]
    var bad: List[StaticString] = [
        "", ".glb", "assets/.glb", "ramp.gltf", "/assets/ramp.glb", "../ramp.glb", "assets/../../ramp.glb", "assets/.. /ramp.glb",
        "assets/./ramp.glb", "assets//ramp.glb", "assets\\ramp.glb", "C:/ramp.glb", "assets/a\nb.glb", "assets/a?.glb",
        "assets/a-name-that-does-not-fit-after-the-folder-of-a-project.glb",
    ]
    for path in good:
        assert_true(mesh_asset_path_valid(path.as_bytes()), String(path))
    for path in bad:
        assert_false(mesh_asset_path_valid(path.as_bytes()), String(path))

    var host = _MeshHost()
    host.publish()
    var table = _table_of(Pointer(to=host).unsafe_origin_cast[MutUntrackedOrigin]())
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
    # As another session saved them, with mesh 30 and material 40: an object, one whose material the user changed, one
    # whose mesh the user changed, one that the file no longer has, one that leaves the project and one without a file.
    var assets = [
        _asset("assets/ramp.glb", 1, 40), _asset("assets/ramp.glb", 2, 39), _asset("assets/ramp.glb", 0, 40),
        _asset("assets/ramp.glb", 3, 40), _asset("../ramp.glb", 0, 40), _asset("", 0, 40),
    ]
    var want = [(6, 12), (7, 40), (30, 40), (0, 1), (0, 1), (30, 40)]
    var objects = List[UInt64]()
    for asset in assets:
        objects.append(ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 40, 0, 30,
        ))
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, objects[len(objects) - 1], cid, asset))
    assert_true(ecs_set_authored_mesh(w, _tracked_alloc, _tracked_free, objects[2], PRIM_CUBE))
    for again in range(2):  # The second time with other slots, as after a restart of the host
        var result = sim_load_mesh_assets(w, table, StaticString("/home/me/game/level.mscene\0").unsafe_ptr(), _tracked_alloc, _tracked_free)
        assert_equal(result.shown, 4)
        assert_equal(result.lost.value().object, 3)
        assert_equal(host.stages, again + 1)
        assert_equal(host.queries, 2 * (again + 1))
        assert_equal(host.loads, 0)
        assert_true(bytes_equal(Span(host.path), "/home/me/game/assets/ramp.glb\0"))
        for i in range(6):
            var rec = w.raw().entities()[unsafe_offset=Int(entity_index(objects[i]))]
            var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
            var moved = 100 * again if i < 2 else 0
            assert_equal(Int(unpack_mesh_asset_id(meta)), want[i][0] + moved, String(i))
            assert_equal(Int(unpack_material_id(meta)), want[i][1] + (moved if i == 0 else 0), String(i))
        host.file.first_mesh_id += 100
        host.file.first_material_id += 100
    w^.destroy()


def test_scene_follows_the_names_of_its_nodes() raises:
    comptime FIRST = UInt64(0xB2B32E2631780660)  # The first and the second `Cube` of a file
    comptime SECOND = UInt64(0x52ADDA2E87ADC2F1)
    var track = _tracker_begin()
    var host = _MeshHost()
    host.publish()
    host.file.names_ptr = UInt64(Int(StaticString("Cube").unsafe_ptr()))
    host.objects[0].name_length = 4
    host.objects[2].name_length = 4  # Object 1 has no name.
    var table = _table_of(Pointer(to=host).unsafe_origin_cast[MutUntrackedOrigin]())
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
    # The saved object and key, then those after loading and the mesh. The last key is not in the file.
    var cases = [
        (0, UInt64(0), 0, FIRST, 5), (1, UInt64(0), 1, UInt64(0), 6), (1, SECOND, 2, SECOND, 7), (9, FIRST, 0, FIRST, 5),
        (0, UInt64(77), 0, UInt64(77), 0),
    ]
    var objects = List[UInt64]()
    for sample in cases:
        objects.append(ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 40, 0, 30,
        ))
        var asset = _asset("assets/ramp.glb", UInt32(sample[0]), 40, sample[1])
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, objects[len(objects) - 1], cid, asset))
    var result = sim_load_mesh_assets(w, table, StaticString("/home/me/game/level.mscene\0").unsafe_ptr(), _tracked_alloc, _tracked_free)
    assert_equal(result.shown, 5)
    assert_equal(result.lost.value().node, 77)
    for i in range(len(cases)):
        var asset = ecs_get_mesh_asset(w, objects[i]).value()
        var rec = w.raw().entities()[unsafe_offset=Int(entity_index(objects[i]))]
        var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
        assert_equal(Int(asset.object), cases[i][2], String(i))
        assert_equal(asset.node, cases[i][3], String(i))
        assert_equal(Int(unpack_mesh_asset_id(meta)), cases[i][4], String(i))
    sim_world_destroy(w, _tracked_free)
    assert_equal(track[], track[unsafe_offset=1])
    _tracker_end(track)
    keep(host.loads)


struct _ImportPool:
    """The import list of pal/vk_mesh_import.c, numbered like `number_imports`. Each file has three meshes and materials."""
    var own: Tuple[Int, Int]  # Meshes and materials of the pack at the next rebuild
    var room: Tuple[Int, Int]
    var most: Int  # A rebuild with more files fails
    var ends: Tuple[Int, Int]  # `mesh_count` and `material_count` of the renderer
    var live: Int  # Files in the pool. Those after them are staged.
    var names: List[UInt64]
    var files: List[GlbImport]
    var objects: List[GlbInstance]
    var stages: Int
    var loads: Int

    def __init__(out self):
        self.own = (5, 10)
        self.room = (100, 100)
        self.most = 9
        self.ends = (5, 10)
        self.live = 0
        self.names = List[UInt64]()
        self.files = List[GlbImport]()
        self.objects = List[GlbInstance]()
        for i in range(12):  # Four files, each with its own address
            self.objects.append(GlbInstance(
                StaticTuple[Float32, 3](fill=0), 1, StaticTuple[Float32, 4](fill=1), StaticTuple[Float32, 3](fill=0), 1, 1, 0, 0, 0,
                UInt32(i % 3), UInt32(i % 3), 0, 0,
            ))
        self.stages = 0
        self.loads = 0

    def stage(mut self, name: UInt64) -> Bool:
        var meshes = self.ends[0] + 3 * (len(self.files) - self.live)
        var mats = self.ends[1] + 3 * (len(self.files) - self.live)
        if meshes + 3 > self.room[0] or mats + 3 > self.room[1]:
            return False
        var file = GlbImport.empty()
        file.instances_ptr = UInt64(Int(self.objects.unsafe_ptr().unsafe_offset(3 * len(self.files))))
        file.instance_count = 3
        file.meshes_ptr = file.instances_ptr  # Readable. Nothing here follows the triangles.
        file.mesh_count = 3
        file.first_mesh_id = UInt32(meshes)
        file.first_material_id = UInt32(mats + 1)
        self.files.append(file)
        self.names.append(name)
        return True

    def commit(mut self) -> Bool:
        if len(self.files) == self.live:
            return True
        if len(self.files) > self.most:
            while len(self.files) > self.live:
                _ = self.files.pop()
                _ = self.names.pop()
            return False
        self.live = len(self.files)
        var meshes = self.own[0]
        var mats = self.own[1]
        var meshes_fit = True
        var mats_fit = True
        for i in range(self.live):  # The first one that does not fit leaves out those after it as well.
            meshes_fit = meshes_fit and meshes + 3 <= self.room[0]
            mats_fit = mats_fit and mats + 3 <= self.room[1]
            self.files[i].first_mesh_id = UInt32(meshes) if meshes_fit else 2048
            self.files[i].first_material_id = UInt32(mats + 1) if mats_fit else 0
            meshes += 3 * Int(meshes_fit)
            mats += 3 * Int(mats_fit)
        self.ends = (meshes, mats)
        return True


def _import_to_pool(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    result: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    ref pool = ctx.unsafe_bitcast[_ImportPool]()[]
    var place = 0
    if path:
        pool.stages += Int(mesh != 0)
        pool.loads += Int(mesh == 0)
        var length = 0
        while path.value()[unsafe_offset=length] != 0:
            length += 1
        var name = vfs_fnv1a_64_span(Span(unsafe_ptr=path.value(), length=length))
        while place < len(pool.names) and pool.names[place] != name:
            place += 1
        if place == len(pool.names) and not pool.stage(name):
            return -1
        if mesh == 0 and not pool.commit():
            return -1
    else:
        if not pool.commit():
            return -1
        while place < pool.live and mesh - pool.files[place].first_mesh_id >= 3:
            place += 1
        if place == pool.live:
            return -1
    if pool.files[place].first_mesh_id == 2048 or pool.files[place].first_material_id == 0:
        return -1
    result.unsafe_bitcast[GlbImport]()[] = pool.files[place]
    return 0


@fieldwise_init
struct _PoolCase(Copyable, Movable):
    var label: StaticString
    var pooled: List[StaticString]  # In the pool before the scene loads
    var own: Tuple[Int, Int]  # Of the pack at the next rebuild. It was (5, 10).
    var room: Tuple[Int, Int]
    var most: Int
    var loads: Int
    var meshes: List[Int]
    var materials: List[Int]  # The user chose the last one.


def _alloc_keys_only(bytes: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Has no room for the table of the files, only for the keys of three objects."""
    return _tracked_alloc(bytes, align) if bytes <= 24 else None


def _alloc_no_keys(bytes: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    return _tracked_alloc(bytes, align) if bytes > 24 else None


def test_scene_loads_its_mesh_files_together() raises:
    comptime A = StaticString("/home/me/game/assets/a.glb\0")
    comptime C = StaticString("/home/me/game/assets/c.glb\0")
    comptime X = StaticString("/home/me/game/assets/x.glb\0")  # No object shows it.
    var cases = [
        _PoolCase("all fit", [], (5, 10), (100, 100), 9, 0, [5, 9, 13], [11, 15, 40]),
        _PoolCase("two are pooled", [A, C], (5, 10), (100, 100), 9, 0, [5, 12, 10], [11, 18, 40]),
        _PoolCase("the rebuild fails", [], (5, 10), (100, 100), 2, 3, [5, 9, 0], [11, 15, 40]),
        _PoolCase("no valid path", [], (5, 10), (100, 100), 9, 0, [0, 0, 0], [1, 1, 40]),
        # Each provisional mesh then belongs to the file before.
        _PoolCase("meshes move", [X], (8, 10), (100, 100), 9, 3, [11, 15, 19], [14, 18, 40]),
        _PoolCase("meshes move and c is left out", [X], (8, 10), (17, 100), 9, 3, [11, 15, 0], [14, 18, 40]),
        _PoolCase("materials move", [], (5, 13), (100, 100), 9, 3, [5, 9, 13], [14, 18, 40]),
        _PoolCase("the chosen slot is the provisional one", [], (5, 13), (100, 100), 9, 3, [5, 9, 13], [14, 18, 19]),
        _PoolCase("materials move and b is left out", [A, C], (5, 11), (100, 19), 9, 3, [5, 0, 10], [12, 1, 40]),
        # A failed reload of the pack left no pool, so the staged files count from 0.
        _PoolCase("the pool was lost", [A], (5, 10), (100, 100), 9, 3, [5, 9, 13], [11, 15, 40]),
        # Loading b moves a, which was loaded before it.
        _PoolCase("the rebuild fails and a moves later", [A], (8, 10), (100, 100), 2, 5, [8, 12, 0], [11, 15, 40]),
        _PoolCase("no memory for the table", [A], (8, 10), (100, 100), 9, 0, [0, 0, 0], [1, 1, 40]),
        _PoolCase("no memory for the keys", [], (5, 10), (100, 100), 9, 0, [0, 0, 0], [1, 1, 40]),
    ]
    for run in cases:
        var label = String(run.label)
        var pool = _ImportPool()
        var words = Array[UInt64, 8](fill=UInt64(Int(Pointer(to=pool))))
        var table = Pointer(to=words).unsafe_bitcast[HostRenderTable]()[]
        table.import_glb = _import_to_pool
        for path in run.pooled:
            assert_equal(table.load_glb(path.unsafe_ptr())[0], 0, label)
        pool.loads = 0
        pool.own = run.own
        pool.room = run.room
        pool.most = run.most
        if run.label == "the pool was lost":
            pool.ends = (0, 0)
        var outside = run.label == "no valid path"
        var w = World.empty()
        assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
        _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
        var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
        var assets = [_asset("assets/a.glb", 0, 40), _asset("assets/b.glb", 1, 40), _asset("assets/c.glb", 2, 39)]
        if outside:
            assets = [_asset("../a.glb", 0, 40), _asset("../b.glb", 1, 40), _asset("../c.glb", 2, 39)]
        var objects = List[UInt64]()
        for i in range(3):
            objects.append(ecs_spawn_archetype(
                w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0,
                UInt32(run.materials[2]) if i == 2 else 40, 0, 30,
            ))
            assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, objects[len(objects) - 1], cid, assets[i]))
        var full = run.label == "no memory for the table"
        var alloc_fn: AllocPagesFn = _tracked_alloc
        if full:
            alloc_fn = _alloc_keys_only
        elif run.label == "no memory for the keys":
            alloc_fn = _alloc_no_keys
        var starved = full or run.label == "no memory for the keys"
        var result = sim_load_mesh_assets(w, table, StaticString("/home/me/game/level.mscene\0").unsafe_ptr(), alloc_fn, _tracked_free)
        keep(pool.live)
        for i in range(3):
            var rec = w.raw().entities()[unsafe_offset=Int(entity_index(objects[i]))]
            var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
            assert_equal(Int(unpack_mesh_asset_id(meta)), run.meshes[i], label)
            assert_equal(Int(unpack_material_id(meta)), run.materials[i], label)
        assert_equal(result.shown, 3, label)
        assert_equal(pool.stages, 0 if outside or full else 3, label)
        assert_equal(pool.loads, run.loads, label)
        var lost = -1
        for i in reversed(range(3)):
            if run.meshes[i] == 0 and not starved:  # Without memory, no file is to blame.
                lost = i
        assert_equal(Int(result.lost.value().object) if result.lost else -1, lost, label)
        assert_equal(result.lacks_memory, starved, label)
        w^.destroy()


struct _SwapHost:
    """A pool with two files: `assets/a.glb`, which the next stage replaces, and `assets/b.glb` after it."""
    var live: List[GlbImport]
    var staged: Optional[GlbImport]
    var next: GlbImport  # What `assets/a.glb` holds on disk
    var fails: Bool  # The next rebuild

    def __init__(out self):
        self.live = List[GlbImport]()
        self.staged = None
        self.next = GlbImport.empty()
        self.fails = False


def _import_swap(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    result: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[_SwapHost]()[]
    ref answer = result.unsafe_bitcast[GlbImport]()[]
    if path:
        if host.next.instance_count == 0:
            answer.message[0] = 78  # "N"
            return -1
        answer = host.next
        if host.next.instances_ptr != host.live[0].instances_ptr:
            answer.first_mesh_id = host.live[0].first_mesh_id
            answer.first_material_id = host.live[0].first_material_id
            host.staged = answer
        return 0
    if host.staged:
        var file = host.staged.value()
        host.staged = None
        if host.fails:
            return -1
        host.live[0] = file
        host.live[1].first_mesh_id = file.first_mesh_id + file.mesh_count
        host.live[1].first_material_id = file.first_material_id + file.mesh_count
    for file in host.live:
        if mesh - file.first_mesh_id < file.mesh_count:
            answer = file
            return 0
    return -1


def _swap_object(mesh: UInt32, size: Float32, x: Float32, name: UInt32) -> GlbInstance:
    """`name` is its place in "walltile". Each mesh has its own material."""
    return GlbInstance(
        StaticTuple[Float32, 3](x, 0, 0), size, StaticTuple[Float32, 4](fill=1), StaticTuple[Float32, 3](fill=0), 1, 1, 0, 0, 0,
        mesh, mesh, name, 4,
    )


def _check_swapped(world: World, ids: List[UInt64], grown: Bool, label: String) raises:
    """The slots, the place and the size that the objects have with a version of three meshes, or of one."""
    assert_equal(_shown_mesh(world, ids[0]), 7 if grown else 5, label)
    assert_equal(_shown_mesh(world, ids[1]), 5 if grown else 0, label)
    assert_equal(_shown_mesh(world, ids[2]), 8 if grown else 6, label)
    # The wall was scaled by 2 and faces the other way, so the meter that its node moved is 2 m to the left.
    assert_true(get_position(world, Entity.from_raw(ids[0])).value().distance(Vec3f(8, 0, 0)) < 1e-4, label)
    for sample in [(0, Float32(12)), (1, Float32(1)), (2, Float32(2))]:
        var rec = world.raw().entities()[unsafe_offset=Int(entity_index(ids[sample[0]]))]
        var scale = slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=Int(rec.row_in_slab)]
        assert_almost_equal(scale, sample[1], atol=1e-4)


def _swap_file(objects: List[GlbInstance], meshes: List[GlbMesh], names: StaticString) -> GlbImport:
    var file = GlbImport.empty()
    file.instances_ptr = UInt64(Int(objects.unsafe_ptr()))
    file.instance_count = UInt32(len(objects))
    file.meshes_ptr = UInt64(Int(meshes.unsafe_ptr()))
    file.mesh_count = UInt32(len(objects))
    file.names_ptr = UInt64(Int(names.unsafe_ptr()))
    return file


def test_a_new_version_of_a_mesh_file_keeps_what_the_user_did() raises:
    var track = _tracker_begin()
    var host = _SwapHost()
    var points = _corners(Vec3f(0.5, 0.1, 0.5), 1.0)
    points.extend(_corners(Vec3f(0.5, 0.5, 0.5), 1.0))
    var triangles = _box_triangles()
    var corners = points.unsafe_ptr().unsafe_bitcast[Float32]().as_imm().unsafe_origin_cast[ImmUntrackedOrigin]()
    var indices = triangles.unsafe_ptr().as_imm().unsafe_origin_cast[ImmUntrackedOrigin]()
    # Version 1 has slabs and version 2 cubes. Version 3 has the addresses of version 1 again, as after a free.
    var slabs = List[GlbMesh]()
    var cubes = List[GlbMesh]()
    for _ in range(3):
        slabs.append(GlbMesh(corners, indices, 8, 36))
        cubes.append(GlbMesh(corners.unsafe_offset(24), indices, 8, 36))
    var names = StaticString("walltilenew_")
    var v1: List[GlbInstance] = [_swap_object(0, 4, 0, 0), _swap_object(1, 1, 3, 4)]
    var v2: List[GlbInstance] = [_swap_object(0, 1, 3, 4), _swap_object(1, 2, 9, 8), _swap_object(2, 6, 1, 0)]  # Another order
    var v3: List[GlbInstance] = [_swap_object(0, 6, 1, 0)]  # The tile is gone.
    var alone: List[GlbInstance] = [_swap_object(0, 2, 0, 0)]
    host.live.append(_swap_file(v1, slabs, names))
    host.live[0].first_mesh_id = 5; host.live[0].first_material_id = 11
    host.live.append(_swap_file(alone, cubes, names))
    host.live[1].first_mesh_id = 7; host.live[1].first_material_id = 13
    var words = Array[UInt64, 8](fill=UInt64(Int(Pointer(to=host))))
    var table = Pointer(to=words).unsafe_bitcast[HostRenderTable]()[]
    table.import_glb = _import_swap

    var w = World.empty(); var none = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
    # The user made the wall twice as big, moved it to x = 10 and turned it, and gave the tile another material.
    var spawns = [(Float32(10), Float32(8), 5, 11), (Float32(3), Float32(1), 6, 14), (Float32(30), Float32(2), 7, 13)]
    var keys = glb_object_keys(host.live[0], _tracked_alloc, _tracked_free).value()
    var assets = [
        _asset("assets/a.glb", 0, 11, keys[0]), _asset("assets/a.glb", 1, 12, keys[1]), _asset("assets/b.glb", 0, 13),
    ]
    _tracked_free(keys.unsafe_ptr().unsafe_bitcast[NoneType](), 16)
    var ids = List[UInt64]()
    for i in range(3):
        var at = spawns[i]
        ids.append(ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, at[0], 0, 0, 0, 0, 0, at[1], at[1], at[1], 0,
            UInt32(at[3]), 0, UInt32(at[2]),
        ))
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, ids[i], cid, assets[i]))
    assert_true(ecs_set_rotation(
        w.raw_mut(), _tracked_alloc, _tracked_free, ids[0], Quat.from_axis_angle(Vec3f(0, 1, 0), Float32(3.14159265))))
    var path = StaticString("/game/assets/a.glb\0").unsafe_ptr()
    var asset = _asset("assets/a.glb", 0, 0)

    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free, table))
    _settle(w, physics, 1)
    var cap = UInt64(65536)
    var snap = UInt64(Int(_tracked_alloc(cap, 64).value()))
    var size = ecs_world_snapshot_save(w.raw(), snap, cap, True)

    # The same bytes, a damaged file, a rebuild that fails and a lack of memory leave every slot as it was.
    var reasons: List[StaticString] = ["", "N", "The mesh pool could not be rebuilt", "Out of memory"]
    for step in range(4):
        host.next = host.live[0]
        if step == 1: host.next = GlbImport.empty()
        if step >= 2: host.next = _swap_file(v2, cubes, names)
        host.fails = step == 2
        track[unsafe_offset=5] = UInt64(step != 3)
        var problem = LogText()
        assert_true(not sim_load_mesh_swap(w, none, table, path, asset, _alloc_only_the_file, _tracked_free, problem))
        assert_equal(problem.view(), reasons[step])
        _settle(w, physics, 1)
        for i in range(3):
            assert_equal(_shown_mesh(w, ids[i]), 5 + i)
            assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=_body_of(physics, ids[i])], SHAPE_MESH)
    host.fails = False

    var bank = 0
    var bytes = UInt64(0)
    for version in range(2, 7):  # Version 3 has the addresses of version 1 again.
        var grown = version % 2 == 0
        host.next = _swap_file(v2, cubes, names) if grown else _swap_file(v3, slabs, names)
        var problem = LogText()
        track[unsafe_offset=5] = 1  # Once the pool has changed, no allocation can fail.
        var found = sim_load_mesh_swap(w, none, table, path, asset, _alloc_only_the_file, _tracked_free, problem)
        assert_true(Bool(found))
        assert_equal(len(found.value().keys), 3 if grown else 1)
        var swap = found.value().copy()
        swap.apply(w, _tracked_alloc, _tracked_free)
        assert_true(sim_swap_snapshot(swap, w, snap, cap, size, _tracked_alloc, _tracked_free))
        assert_equal(swap.changed, version == 2)
        assert_equal(swap.lost, not grown)
        swap.release(_tracked_free)

        var copy = World.empty()
        assert_true(sim_load_snapshot(w, copy, snap, size, _tracked_alloc, _tracked_free))
        _check_swapped(w, ids, grown, String("version ", version))
        _check_swapped(copy, ids, grown, String("version ", version, " in the snapshot"))
        copy^.destroy()

        _settle(w, physics, 2)
        var wall = _body_of(physics, ids[0])
        assert_equal(physics.u32_col(physics.off_shape)[unsafe_offset=wall], SHAPE_MESH)
        # Half a cube of 12 m, or half a slab a fifth as thick
        var top = physics.f32_col(physics.off_max_y)[unsafe_offset=wall]
        assert_almost_equal(top, Float32(6.0) if grown else Float32(1.2), atol=0.1)
        if version == 4:
            bank = Int(track[] - track[unsafe_offset=1]); bytes = size
        elif version == 6:  # The pages in use do not grow from one version to the next.
            assert_equal(Int(track[] - track[unsafe_offset=1]), bank)
            assert_equal(size, bytes)

    # A restart finds the slots of the live pool in the snapshot.
    var audio = MalphasAudioWorld.empty()
    assert_true(sim_restart_authored(w, physics, audio, snap, size, MsceneCamera.default(), _tracked_alloc, _tracked_free, table))
    assert_equal(_shown_mesh(w, ids[0]), 7)
    assert_equal(_shown_mesh(w, ids[2]), 8)
    _tracked_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap)), cap)
    physics_world_destroy(physics, _tracked_free)
    sim_world_destroy(w, _tracked_free)
    assert_equal(track[], track[unsafe_offset=1])
    _tracker_end(track)
    keep(host.fails); keep(words); keep(len(points) + len(triangles))
    keep(len(v1) + len(v2) + len(v3) + len(alone) + len(slabs) + len(cubes))


def test_a_large_mesh_file_in_another_order_keeps_every_object() raises:
    comptime COUNT = 4096
    var points = _corners(Vec3f(0.5, 0.5, 0.5), 1.0)
    var triangles = _box_triangles()
    var mesh = GlbMesh(
        points.unsafe_ptr().unsafe_bitcast[Float32]().as_imm().unsafe_origin_cast[ImmUntrackedOrigin](),
        triangles.unsafe_ptr().as_imm().unsafe_origin_cast[ImmUntrackedOrigin](), 8, 36,
    )
    var meshes = List[GlbMesh](length=16, fill=mesh)
    var names = List[UInt8]()
    for i in range(COUNT + 1):  # Four letters each. The last name is of no object in the scene.
        for digit in range(4): names.append(UInt8(97 + ((i >> (4 * digit)) & 15)))
    var first = List[GlbInstance]()
    var turned = List[GlbInstance]()
    for i in range(COUNT):
        first.append(_swap_object(UInt32(i % 16), 1, 0, UInt32(4 * i)))
        turned.append(_swap_object(UInt32(i % 16), 1, 0, UInt32(4 * (COUNT - 1 - i))))
    var other: List[GlbInstance] = [_swap_object(0, 1, 0, UInt32(4 * COUNT))]
    var versions: List[GlbImport] = [_swap_file(first, meshes, ""), _swap_file(turned, meshes, ""), _swap_file(other, meshes, "")]
    for i in range(3):
        versions[i].names_ptr = UInt64(Int(names.unsafe_ptr()))
        versions[i].mesh_count = min(versions[i].mesh_count, 16)
    var host = _SwapHost()
    host.live.append(versions[0]); host.live.append(GlbImport.empty())
    host.live[0].first_mesh_id = 5; host.live[0].first_material_id = 11
    var words = Array[UInt64, 8](fill=UInt64(Int(Pointer(to=host))))
    var table = Pointer(to=words).unsafe_bitcast[HostRenderTable]()[]
    table.import_glb = _import_swap

    var w = World.empty(); var none = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 2 * COUNT, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
    var keys = glb_object_keys(host.live[0], _tracked_alloc, _tracked_free).value()
    var ids = List[UInt64]()
    for i in range(COUNT):
        var slot = UInt32(i % 16)
        ids.append(ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 11 + slot, 0, 5 + slot,
        ))
        var asset = _asset("assets/a.glb", UInt32(i), 11 + slot, keys[i])
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, ids[i], cid, asset))
    _tracked_free(keys.unsafe_ptr().unsafe_bitcast[NoneType](), COUNT * 8)

    # The nodes come in reverse, then all of them are gone, and the next version brings them back.
    for step in range(3):
        var gone = step == 1
        host.next = versions[2 if gone else 1]
        var problem = LogText()
        var path = StaticString("/game/assets/a.glb\0").unsafe_ptr()
        var found = sim_load_mesh_swap(w, none, table, path, _asset("assets/a.glb", 0, 0), _tracked_alloc, _tracked_free, problem)
        assert_true(Bool(found), String(problem.view()))
        var swap = found.value().copy()
        swap.apply(w, _tracked_alloc, _tracked_free)
        assert_equal(swap.lost, gone)
        swap.release(_tracked_free)
        for i in range(COUNT):
            var place = COUNT - 1 - i
            assert_equal(_shown_mesh(w, ids[i]), 0 if gone else 5 + place % 16)
            assert_equal(Int(ecs_get_mesh_asset(w, ids[i]).value().object), place)
    w^.destroy()
    keep(host.fails); keep(words); keep(len(points) + len(triangles) + len(meshes) + len(names))
    keep(len(first) + len(turned) + len(other))


def _alloc_some_keys(bytes: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Fails for the keys of three objects if word 3 of the tracker, shifted by one at each of them, is odd."""
    var fails = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_tracker_get_addr() + 24)
    if bytes == 24:
        fails[] >>= 1
        if (fails[] & 1) != 0: return None
    return _tracked_alloc(bytes, align)


def _alloc_only_the_file(bytes: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Fails once word 5 of the tracker, the allocations left, is 0. The first one of a scene is for its file."""
    var left = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_tracker_get_addr() + 40)
    if left[] == 0: return None
    left[] -= 1
    return _tracked_alloc(bytes, align)


def test_scene_tells_lost_objects_from_lost_memory() raises:
    var track = _tracker_begin()
    var host = _MeshHost()
    host.publish()
    var table = _table_of(Pointer(to=host).unsafe_origin_cast[MutUntrackedOrigin]())
    var paths: List[StaticString] = ["assets/a.glb", "assets/b.glb"]
    # The file without memory for its keys, and the one that lacks the object, or -1.
    for run in [(0, 1), (1, 0), (0, -1)]:
        var label = String(run[0], " ", run[1])
        var w = World.empty()
        assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
        _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
        var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
        var objects = List[UInt64]()
        for i in range(2):
            objects.append(ecs_spawn_archetype(
                w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 40, 0, 30,
            ))
            var asset = _asset(paths[i], UInt32(9 if i == run[1] else 1), 40)
            assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, objects[i], cid, asset))
        track[unsafe_offset=3] = UInt64(2 << run[0])
        var result = sim_load_mesh_assets(w, table, StaticString("/home/me/game/level.mscene\0").unsafe_ptr(), _alloc_some_keys, _tracked_free)
        assert_true(result.lacks_memory, label)
        assert_equal(Bool(result.lost), run[1] >= 0, label)
        if result.lost: assert_true(bytes_equal(result.lost.value().file(), paths[run[1]]), label)
        for i in range(2):
            var rec = w.raw().entities()[unsafe_offset=Int(entity_index(objects[i]))]
            var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
            assert_equal(Int(unpack_mesh_asset_id(meta)), 0 if i == run[0] or i == run[1] else 6, label)
        w^.destroy()
    assert_equal(track[], track[unsafe_offset=1])
    _tracker_end(track)
    keep(host.loads)


struct _Disk:
    """A project with the scene `alpha` and the saved game `slot`, at word 4 of the tracker."""
    var files: List[List[UInt8]]  # The manifest, the scene and the save

    def __init__(out self):
        var manifest = List[UInt8]()
        manifest.extend(StaticString("schema=1\nscenes=alpha\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n").as_bytes())
        self.files = [manifest^, List[UInt8](), List[UInt8]()]


def _disk_file(path: Pointer[UInt8, ImmAnyOrigin]) -> Pointer[List[UInt8], MutUntrackedOrigin]:
    var n = 0
    while path[unsafe_offset=n] != 0: n += 1
    var place = 0 if path[unsafe_offset=n - 1] == 116 else 1 if path[unsafe_offset=n - 4] == 99 else 2  # .project, .mscene or .msave
    var word = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_tracker_get_addr() + 32)
    ref disk = Pointer[_Disk, MutUntrackedOrigin](unsafe_from_address=Int(word[]))[]
    return Pointer(to=disk.files[place]).unsafe_origin_cast[MutUntrackedOrigin]()


def _disk_read(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    ref file = _disk_file(path)[]
    size[] = UInt64(len(file))
    if size[] > cap: return -2
    for i in range(len(file)): dst.unsafe_bitcast[UInt8]()[unsafe_offset=i] = file[i]
    return 0


def _disk_write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    ref file = _disk_file(path)[]
    file.clear()
    file.extend(Span(unsafe_ptr=data.unsafe_bitcast[UInt8](), length=Int(size)))
    return 0


def _write_scene(w: World, physics: PhysicsWorld, path: StaticString, flags: UInt32, damaged: Bool) raises:
    """Writes a scene, or a saved game with `MSCENE_FLAG_STATE`. If it is damaged, no record of the engine fits."""
    comptime BYTES = SCENE_SCHEMA_BYTES + 1048576
    var pages = _tracked_alloc(BYTES, 64).value()
    var entries = pages.unsafe_bitcast[MsceneSchemaEntry]()
    var payload = pages.unsafe_bitcast[UInt8]().unsafe_offset(Int(SCENE_SCHEMA_BYTES))
    var state = StateWriter(payload, 524288, 0)
    if (flags & MSCENE_FLAG_STATE) != 0:
        state.write(MSCENE_STATE_MAGIC); state.write(UInt64(0)); state.write(scene_name(StaticString("alpha").as_bytes()))
        var count = sim_save_engine_state(w, physics, SkinRuntime.empty(), SimClock(), state)
        state.pad(16)
        payload.unsafe_bitcast[UInt32]()[unsafe_offset=2] = UInt32(state.size)
        payload.unsafe_bitcast[UInt32]()[unsafe_offset=3] = count
        for i in range(48, state.size if damaged else 0, 8):
            if bytes_equal(Span(unsafe_ptr=payload.unsafe_offset(i), length=8), "malphas."): payload[unsafe_offset=i + 40] = 9  # Its layout
    var snapshot = ecs_world_snapshot_save(w.raw(), UInt64(Int(payload) + state.size), 524288, True)
    assert_true(snapshot != 0)
    var table = scene_schema_table(w, CompMask256.zero(), entries)
    assert_equal(mscene_save_io(
        _disk_write, _tracked_alloc, _tracked_free, path.unsafe_ptr(), MsceneCamera.default(), 0, 0,
        entries.as_imm().unsafe_origin_cast[ImmAnyOrigin](), table[0], payload.as_imm().unsafe_origin_cast[ImmAnyOrigin](),
        UInt64(state.size) + snapshot, fields=table[1], flags=flags,
    ), Int32(0))
    _tracked_free(pages, BYTES)


@fieldwise_init
struct _EnterCase(Copyable, Movable):
    var load: Bool  # The saved game, not the scene
    var fails: UInt64  # 2 for the keys of the scene, and 4 for those of the save
    var optional: UInt32  # Flags of the scene
    var save_optional: UInt32
    var damaged: Bool
    var note: StaticString
    var save_note: StaticString
    var cubes: Bool  # In the world entered
    var restart_cubes: Bool


def _shown_mesh(w: World, eid: UInt64) -> Int:
    var rec = w.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    return Int(unpack_mesh_asset_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]))


def test_entered_scene_notes_the_memory_of_its_own_meshes() raises:
    var cases = [
        _EnterCase(False, 2, 0, 65536, False, "", "", True, True),
        _EnterCase(True, 2, 0, 0, False, "", "", False, True),
        _EnterCase(True, 4, 0, 0, False, "", "", True, False),
        _EnterCase(True, 6, 0, 0, False, "", "", True, True),
        _EnterCase(True, 0, 0, 65536, False, "slot.msave has optional data 0x00010000 that a save drops", "", False, False),
        # One `LogText` could not hold both notes. The optional data of the scene hides that of the save.
        _EnterCase(
            True, 4, 65536, 131072, True, "alpha.mscene has optional data 0x00010000 that a save drops",
            "slot.msave has records that do not fit and start anew: entities physics clock", True, False,
        ),
    ]
    var track = _tracker_begin()
    var disk = _Disk()
    track[unsafe_offset=4] = UInt64(Int(Pointer(to=disk)))
    var host = _MeshHost()
    host.publish()
    var table = _table_of(Pointer(to=host).unsafe_origin_cast[MutUntrackedOrigin]())
    var root = StaticString("/game\0").unsafe_ptr()
    var words = Array[UInt64, 4](fill=UInt64(Int(root)))  # Only `save_root` may be used.
    var io = HostIoTable(_disk_read, _disk_write, 0, UInt64(Int(Pointer(to=table))), 0, UInt64(Int(Pointer(to=words))))
    var frame = FrameState(
        0, 0.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var skin = SkinRuntime.empty()
    skin.attached = 1  # The table describes no skins.
    skin.generation = table.skin_generation
    for run in cases:
        var w = World.empty()
        var spare = _start_with_hook(w)
        var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
        var eid = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0)
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, eid, cid, _asset("a.glb", 1, 40)))
        assert_true(w.despawn(Entity.from_raw(spare)))  # Gives the save a record of the free entities.
        var physics = PhysicsWorld.empty()
        assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
        _write_scene(w, physics, "/game/alpha.mscene\0", run.optional, False)
        _write_scene(w, physics, "/game/slot.msave\0", MSCENE_FLAG_STATE | run.save_optional, run.damaged)
        var audio = MalphasAudioWorld.empty(); var keys = InputActionMap.empty(); var clock = SimClock()
        assert_true(clock.blend.reserve(_tracked_alloc))
        # First the other file, without memory for its world. This world could not ask for the same one twice.
        assert_true(sim_change_scene(w, "alpha") if run.load else sim_load_game(w, "slot"))
        var failure = LogText(); var no_records = LogText()
        track[unsafe_offset=5] = 1
        assert_false(Bool(sim_enter_scene(
            w, physics, audio, skin, keys, clock, frame, root, _alloc_only_the_file, _tracked_free, failure, no_records,
        )))
        assert_equal(failure.view(), "Out of memory for alpha" if run.load else "Out of memory for the saved game")
        assert_true(sim_load_game(w, "slot") if run.load else sim_change_scene(w, "alpha"))
        var note = LogText(); var save_note = LogText()
        track[unsafe_offset=3] = run.fails
        var entered = sim_enter_scene(
            w, physics, audio, skin, keys, clock, frame, root, _alloc_some_keys, _tracked_free, note, save_note=save_note,
        )
        assert_equal(note.view(), run.note)
        assert_equal(save_note.view(), run.save_note)
        assert_true(Bool(entered))
        var authored = entered.value()
        assert_equal(authored.world_lacks_meshes, run.cubes)
        assert_equal(_shown_mesh(w, eid), 0 if run.cubes else 6)
        assert_equal(authored.lacks_meshes, run.restart_cubes)
        assert_true(sim_restart_authored(
            w, physics, audio, authored.ptr, authored.len, authored.cam, _tracked_alloc, _tracked_free, frame.render_table(),
        ))
        assert_equal(_shown_mesh(w, eid), 0 if run.restart_cubes else 6)
        _tracked_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(authored.ptr)), authored.cap)
        clock.blend.release(_tracked_free)
        physics_world_destroy(physics, _tracked_free)
        sim_world_destroy(w, _tracked_free)

    # The scene of the last case has optional data.
    var unread = World.empty(); var cam = MsceneCamera.default(); var sirius_flags = UInt32(0)
    var snap = UInt64(0); var cap = UInt64(0); var size = UInt64(0); var reason = LogText(); var cubes = True
    track[unsafe_offset=5] = 1
    assert_equal(sim_load_mscene(
        unread, frame.io_table_ptr, StaticString("/game/alpha.mscene\0").unsafe_ptr(), _alloc_only_the_file, _tracked_free,
        cam, sirius_flags, snap, cap, size, reason, cubes,
    ), VFS_ERR_ALLOC)
    assert_false(cubes)
    assert_equal(reason.view(), "")
    assert_equal(track[], track[unsafe_offset=1])
    _tracker_end(track)
    keep(disk.files); keep(host.loads); keep(table); keep(words); keep(io)


def test_scene_keeps_a_chosen_material_while_its_object_is_missing() raises:
    var host = _MeshHost()
    host.publish()
    var table = _table_of(Pointer(to=host).unsafe_origin_cast[MutUntrackedOrigin]())
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
    # Objects 1 and 2 of the file, each with slot 1 or 7 chosen by the user, or with the material of the file.
    var chosen: List[UInt32] = [1, 7, 40]
    var objects = List[UInt64]()
    for i in range(6):
        objects.append(ecs_spawn_archetype(
            w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, chosen[i % 3], 0, 30,
        ))
        var asset = _asset("assets/ramp.glb", UInt32(1 + i // 3), 40)
        assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, objects[i], cid, asset))
    for session in range(4):  # The file is missing in the first two. In the third it has no object 2.
        host.missing = session < 2
        host.file.instance_count = 2 if session == 2 else 3
        var result = sim_load_mesh_assets(w, table, StaticString("/home/me/game/level.mscene\0").unsafe_ptr(), _tracked_alloc, _tracked_free)
        assert_equal(Bool(result.lost), session < 3)
        assert_false(result.lacks_memory)
        for i in range(6):
            var label = String(session, " ", i)
            var object = 1 + i // 3
            var found = session == 3 or (session == 2 and object == 1)
            var user = i % 3 < 2
            var rec = w.raw().entities()[unsafe_offset=Int(entity_index(objects[i]))]
            var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
            var slot = 11 + object if found else 1
            assert_equal(Int(unpack_mesh_asset_id(meta)), 5 + object if found else 0, label)
            assert_equal(Int(unpack_material_id(meta)), Int(chosen[i % 3]) if user else slot, label)
            assert_equal(Int(ecs_get_mesh_asset(w, objects[i]).value().material), 0 if user and not found else slot, label)
    w^.destroy()


def test_scene_keeps_cubes_on_a_host_without_glb_import() raises:
    var words = Array[UInt64, 8](fill=0)
    words[0] = UInt64(Int(Pointer(to=words)))  # `ctx` is never null. The host leaves `import_glb` at zero.
    var table = Pointer(to=words).unsafe_bitcast[HostRenderTable]()[]
    var path = StaticString("/home/me/game/assets/ramp.glb\0").unsafe_ptr()
    assert_equal(table.load_glb(path)[0], -1)
    assert_equal(table.stage_glb(path)[0], -1)
    assert_true(table.glb_of(5) is None)

    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var cid = ecs_ensure_mesh_asset_cid(w, _tracked_alloc, _tracked_free)
    var eid = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 40, 0, 30,
    )
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, eid, cid, _asset("assets/ramp.glb", 1, 40)))
    var result = sim_load_mesh_assets(w, table, StaticString("/home/me/game/level.mscene\0").unsafe_ptr(), _tracked_alloc, _tracked_free)
    assert_equal(result.shown, 1)
    assert_equal(result.lost.value().object, 1)
    var rec = w.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
    assert_equal(Int(unpack_mesh_asset_id(meta)), 0)
    w^.destroy()


def bytes_equal(a: Span[UInt8, _], b: StaticString) -> Bool:
    for i in range(b.byte_length()):
        if a[i] != b.as_bytes()[i]:
            return False
    return True


def test_scene_joint_component_hinge_and_distance() raises:
    comptime DRAWN = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    comptime DT = Float32(1.0 / 60.0)
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 1024, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)

    # Distance pendulum: static anchor at (0, 6, 0), dynamic bob at (2, 6, 0) suspended at length 2.0.
    var pivot = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, INVALID_ENTITY, 0.0, 6.0, 0.0)
    var bob = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN | COMP_VELOCITY, 0, INVALID_ENTITY, 2.0, 6.0, 0.0)
    assert_true(sim_set_joint(w, bob, Joint.distance(pivot, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0), 2.0)))

    # Motorized hinge with limits: static post at (8, 4, 0), dynamic arm at (8, 4, 0) rotating around +Y.
    var post = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, INVALID_ENTITY, 8.0, 4.0, 0.0)
    var arm = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN | COMP_VELOCITY, 0, INVALID_ENTITY, 8.0, 4.0, 0.0)
    assert_true(sim_set_joint(w, arm, Joint.hinge(post, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), -0.6, 0.6, 3.0, 25.0)))
    _ = ecs_propagate_waves(w.raw_mut())

    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))

    for _ in range(90):
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        _ = ecs_propagate_waves(w.raw_mut())

    var bp = ecs_get_telemetry(w.raw(), bob)
    var dist = (Vec3f(bp.world_x, bp.world_y, bp.world_z) - Vec3f(0.0, 6.0, 0.0)).length()
    assert_almost_equal(dist, Float32(2.0), atol=0.08)
    assert_true(bp.world_y > Float32(3.8))  # Held aloft by the joint instead of falling to the ground.

    var travel = sim_joint_travel(w, arm)
    assert_true(travel > Float32(0.35))
    assert_true(travel <= Float32(0.70))

    keep(scratch)
    sim_joints_destroy(w, _tracked_free)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


comptime _FIXED_BOX = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY


def _start_with_hook(mut w: World) raises -> UInt64:
    """Starts a world with a fixed box 6 m up."""
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 1024, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    return ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0.0, 6.0, 0.0)


def _hang(mut w: World, hook: UInt64, x: Float32, stiffness: Float32 = 1.0, damping: Float32 = 0.25) raises -> UInt64:
    """Adds a box of 1 kg at rest, 2 m below the point of the hook that is `x` m beside its middle."""
    var box = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX | COMP_VELOCITY, 0, INVALID_ENTITY, x, 4.0, 0.0
    )
    var to = Joint.distance(hook, Vec3f(x, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0), 2.0, stiffness, damping)
    assert_true(sim_set_joint(w, box, to))
    return box


def _motor_hinge(mut w: World, z: Float32, low: Float32, high: Float32) raises -> Tuple[UInt64, UInt64]:
    """Adds a fixed box and one in the same place, which a motor turns about +Y at 3 rad/s."""
    var post = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX, 0, INVALID_ENTITY, 0.0, 4.0, z)
    var arm = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, _FIXED_BOX | COMP_VELOCITY, 0, INVALID_ENTITY, 0.0, 4.0, z
    )
    var center = Vec3f(0.0, 0.0, 0.0)
    assert_true(sim_set_joint(w, arm, Joint.hinge(post, center, center, Vec3f(0.0, 1.0, 0.0), low, high, 3.0, 25.0)))
    return post, arm


def _top_speed(
    mut w: World, mut physics: PhysicsWorld, mut audio: MalphasAudioWorld, scratch: UInt64, entity: UInt64, ticks: Int
) -> Float32:
    """Plays some ticks at 60 Hz and returns the highest speed of an entity after one."""
    var most = Float32(0.0)
    for _ in range(ticks):
        _ = sim_step_physics_with_audio(w, physics, audio, scratch, 64, Float32(1.0 / 60.0))
        _ = ecs_propagate_waves(w.raw_mut())
        most = max(most, _velocity(w, entity).length())
    return most


def _turned(physics: PhysicsWorld, entity: UInt64) -> Float32:
    """The sine of half the angle that a body has turned about +Y."""
    return abs(body_quat(physics, body_handle_index(sim_body_of(physics, entity))).y)


def test_scene_joint_edits_act_while_it_runs() raises:
    """An edit wakes the bodies and changes how they move, and a joint without a change lets them sleep."""
    var w = World.empty()
    var hook = _start_with_hook(w)
    var rigid = _hang(w, hook, 0.0)
    var loose = _hang(w, hook, 4.0, 0.1, 0.0)
    var post, spinner = _motor_hinge(w, 10.0, 1.0, -1.0)
    var frame, door = _motor_hinge(w, 20.0, -0.6, 0.6)
    _ = ecs_propagate_waves(w.raw_mut())
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))

    _ = _top_speed(w, physics, audio, sp, loose, 90)
    assert_true(physics_is_sleeping(physics, sim_body_of(physics, rigid)))
    assert_true(_top_speed(w, physics, audio, sp, loose, 20) > 0.1)  # A spring of 3.33 Hz without damping
    assert_true((physics_get_angular_velocity(physics, sim_body_of(physics, spinner)) - Vec3f(0.0, 3.0, 0.0)).length() < 0.05)
    assert_almost_equal(_turned(physics, door), sin(Float32(0.3)), atol=0.01)

    # The rigid joint becomes a spring, the spring gets its damping and the first hinge another axis. New damping
    # does not move the second one, whose limits count from where it was at the start.
    var center = Vec3f(0.0, 0.0, 0.0)
    assert_true(sim_set_joint(w, rigid, Joint.distance(hook, center, center, 2.0, 0.1, 1.0)))
    assert_true(sim_set_joint(w, loose, Joint.distance(hook, Vec3f(4.0, 0.0, 0.0), center, 2.0, 0.1, 1.0)))
    assert_true(sim_set_joint(w, spinner, Joint.hinge(post, center, center, Vec3f(0.0, 0.0, 2.0), 1.0, -1.0, 3.0, 25.0)))
    var damped = Joint.hinge(frame, center, center, Vec3f(0.0, 1.0, 0.0), -0.6, 0.6, 3.0, 25.0)
    damped.damping = 1.0
    assert_true(sim_set_joint(w, door, damped))
    _ = _top_speed(w, physics, audio, sp, loose, 60)
    assert_almost_equal(sim_joint_travel(w, spinner), Float32(3.0), atol=0.1)  # One second from the new axis on
    assert_true((physics_get_angular_velocity(physics, sim_body_of(physics, spinner)) - Vec3f(0.0, 0.0, 3.0)).length() < 0.05)
    assert_almost_equal(_turned(physics, door), sin(Float32(0.3)), atol=0.01)
    for box in [rigid, loose]:  # Both hang g / (2 pi 3.33 Hz)^2 lower than the rigid joint
        assert_almost_equal(ecs_get_telemetry(w.raw(), box).world_y, Float32(4.0 - 0.02236), atol=2e-3)
    assert_true(_top_speed(w, physics, audio, sp, loose, 20) < 0.01)
    var bank = sim_sync_joints(w, physics).value()
    assert_equal(bank[].joint_count, 4)
    assert_equal(bank[].joints()[unsafe_offset=0].stiffness, Float32(0.1))
    assert_equal(bank[].joints()[unsafe_offset=1].damping, Float32(1.0))
    assert_equal(bank[].joints()[unsafe_offset=2].axis_z, Float32(1.0))
    assert_equal(bank[].joints()[unsafe_offset=3].damping, Float32(1.0))

    # A box that sleeps on its joint falls without it. Without any joint the step gets no bank.
    _ = _top_speed(w, physics, audio, sp, rigid, 60)
    assert_true(physics_is_sleeping(physics, sim_body_of(physics, rigid)))
    assert_true(w.remove[Joint](Entity.from_raw(rigid)))
    assert_true(_top_speed(w, physics, audio, sp, rigid, 30) > 3.0)
    for entity in [loose, spinner, door]:
        assert_true(w.remove[Joint](Entity.from_raw(entity)))
    _ = _top_speed(w, physics, audio, sp, rigid, 1)
    assert_false(Bool(sim_sync_joints(w, physics)))

    # The host hears of a joint that does not act as it says: this hinge would turn freely, without its motor.
    assert_false(sim_joints_refused(w))
    assert_true(sim_set_joint(w, spinner, Joint.hinge(post, center, center, Vec3f(0.0, 0.0, 1.0), 1.0, -1.0, 3.0, -25.0)))
    _ = _top_speed(w, physics, audio, sp, spinner, 1)
    assert_true(sim_joints_refused(w))
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    sim_world_destroy(w, _tracked_free)


def _small_only(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Has memory for the ECS, whose blocks take 64 KiB at most, but not for the joints of a bank."""
    if size_bytes > 65536:
        return None
    return _tracked_alloc(size_bytes, align_bytes)


def _large_only(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """Has memory for the joints of a bank, but not for its events, which take 8 KiB."""
    if size_bytes <= 65536:
        return None
    return _tracked_alloc(size_bytes, align_bytes)


def test_scene_joints_outgrow_their_first_bank() raises:
    """The bank starts with room for 64 joints. Without memory for more it keeps those it has, and the host hears of the rest."""
    var tr = _tracker_begin()
    var w = World.empty()
    var hook = _start_with_hook(w)
    var _, door = _motor_hinge(w, 10.0, -0.6, 0.6)
    var boxes = List[UInt64]()
    for i in range(63):
        boxes.append(_hang(w, hook, Float32(2 * i)))
    _ = ecs_propagate_waves(w.raw_mut())
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    _ = _top_speed(w, physics, audio, sp, door, 20)
    assert_equal(sim_sync_joints(w, physics).value()[].joint_count, 64)

    var granted = w.raw().alloc_fn_addr
    var refuse: AllocPagesFn = _small_only
    w.raw_mut().alloc_fn_addr = Pointer(to=refuse).unsafe_bitcast[UInt64]()[]
    boxes.append(_hang(w, hook, 126.0))
    assert_false(sim_joints_refused(w))
    _ = _top_speed(w, physics, audio, sp, door, 2)
    assert_true(sim_joints_refused(w))
    assert_false(sim_joints_refused(w))
    assert_equal(sim_sync_joints(w, physics).value()[].joint_count, 64)

    w.raw_mut().alloc_fn_addr = granted
    for i in range(64, 69):
        boxes.append(_hang(w, hook, Float32(2 * i)))
    _ = _top_speed(w, physics, audio, sp, door, 20)
    assert_equal(sim_sync_joints(w, physics).value()[].joint_count, 70)
    for box in boxes:
        assert_almost_equal(ecs_get_telemetry(w.raw(), box).world_y, Float32(4.0), atol=0.01)
    assert_almost_equal(sim_joint_travel(w, door), Float32(0.6), atol=0.02)
    assert_almost_equal(_turned(physics, door), sin(Float32(0.3)), atol=0.01)
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    sim_world_destroy(w, _tracked_free)
    assert_equal(tr[unsafe_offset=0], tr[unsafe_offset=1])
    assert_equal(tr[unsafe_offset=2], UInt64(0))

    # A bank gives back the memory of its joints if there is none for its events.
    var bank = PhysicsJointBank.empty()
    var before = tr[]
    assert_equal(physics_joint_bank_init(bank, _large_only, 64, 128, _tracked_free), Int32(-2))
    assert_equal(tr[], before + 1)
    assert_equal(tr[unsafe_offset=2], UInt64(0))
    _tracker_end(tr)


def test_scene_without_joints_asks_only_its_archetypes() raises:
    var tr = _tracker_begin()
    var w = World.empty()
    var box = _box_on_ice(w, 1.0)
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    var before = tr[]
    assert_false(Bool(sim_sync_joints(w, physics)))
    assert_equal(tr[], before)

    # An archetype that says it is empty hides a joint, which any look at the entities would find.
    var center = Vec3f(0.0, 0.0, 0.0)
    assert_true(sim_set_joint(w, box, Joint.distance(0, center, center, 1.0)))
    var at = w.raw().entities()[unsafe_offset=Int(entity_index(box))].archetype_idx
    ref archetype = w.raw().archetypes()[unsafe_offset=Int(at)]
    var rows = archetype.entity_count
    archetype.entity_count = 0
    assert_false(Bool(sim_sync_joints(w, physics)))
    archetype.entity_count = rows
    assert_equal(sim_sync_joints(w, physics).value()[].joint_count, 1)
    physics_world_destroy(physics, _tracked_free)
    sim_world_destroy(w, _tracked_free)
    assert_equal(tr[unsafe_offset=2], UInt64(0))
    _tracker_end(tr)


def _scan_for_body(physics: PhysicsWorld, entity: UInt64) -> UInt64:
    """What `sim_body_of` has to find, by a look at every body."""
    for b in range(physics.high_water):
        var alive = (physics.u32_col(physics.off_flags)[unsafe_offset=b] & BODY_FLAG_ALIVE) != 0
        if alive and physics.u64_col(physics.off_entity)[unsafe_offset=b] == entity:
            return body_handle_make(UInt32(b), physics.u32_col(physics.off_gen)[unsafe_offset=b])
    return INVALID_BODY


def test_an_entity_finds_its_body_and_no_other() raises:
    comptime BOX = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    comptime DT = Float32(1.0 / 60.0)
    var w = _tracked_world(1024)
    var boxes = List[UInt64]()
    for i in range(40):
        boxes.append(ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, BOX, 0, INVALID_ENTITY, Float32(2 * i), 1, 0))
    var group = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, BOX & ~COMP_RENDER, 0, INVALID_ENTITY, 0, 1, 9)
    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    for box in boxes:
        assert_true(sim_body_of(physics, box) != INVALID_BODY)
        assert_equal(sim_body_of(physics, box), _scan_for_body(physics, box))
        assert_equal(sim_body_of(physics, box + (UInt64(1) << 32)), INVALID_BODY)  # A later entity in its slot
    # No entity, one without a body and an index that nothing has used. The ground belongs to no entity.
    for entity in [INVALID_ENTITY, group, UInt64(1000)]:
        assert_equal(sim_body_of(physics, entity), INVALID_BODY)

    # One box leaves its slot to another, and a second one gets a new body for its new size.
    var gone = boxes[3]
    var resized = sim_body_of(physics, boxes[5])
    assert_true(ecs_despawn(w.raw_mut(), gone))
    boxes[3] = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, BOX, 0, INVALID_ENTITY, 0, 1, 20)
    assert_equal(entity_index(boxes[3]), entity_index(gone))
    var rec = w.raw().entities()[unsafe_offset=Int(entity_index(boxes[5]))]
    slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=Int(rec.row_in_slab)] = 2.0
    _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    assert_equal(sim_body_of(physics, gone), INVALID_BODY)
    assert_true(sim_body_of(physics, boxes[5]) != resized)
    for box in boxes:
        assert_true(sim_body_of(physics, box) != INVALID_BODY)
        assert_equal(sim_body_of(physics, box), _scan_for_body(physics, box))
    keep(scratch)
    physics_world_destroy(physics, _tracked_free)
    assert_equal(sim_body_of(physics, boxes[0]), INVALID_BODY)
    w^.destroy()


def test_per_entity_acoustic_material_strikes_wood_and_glass() raises:
    comptime DRAWN = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY | COMP_VELOCITY
    comptime DT = Float32(1.0 / 60.0)
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 0, 256, _tracked_free), Int32(0))
    _ = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)

    var wood_box = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, INVALID_ENTITY, -4.0, 0.56, 0.0, material_id=4)
    assert_true(w.insert(Entity.from_raw(wood_box), AcousticMaterial.wood(1.2, 1.1)))
    var glass_box = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, INVALID_ENTITY, 4.0, 0.56, 0.0, material_id=4)
    assert_true(w.insert(Entity.from_raw(glass_box), AcousticMaterial.glass(1.0, 0.95)))
    _ = ecs_propagate_waves(w.raw_mut())

    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    var audio = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(audio, _tracked_alloc, _tracked_free), Int32(0))
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))

    var strikes = UInt32(0)
    for _ in range(30):
        strikes += sim_step_physics_with_audio(w, physics, audio, sp, 64, DT, materials_published=True)
        if strikes >= 2:
            break
    assert_true(strikes >= 2)
    ref voices = audio.modal.value()[]
    assert_true(voices.frames_left[Int(AUDIO_MAT_WOOD) * MODAL_VOICES_PER_MATERIAL] > 0)
    assert_true(voices.frames_left[Int(AUDIO_MAT_GLASS) * MODAL_VOICES_PER_MATERIAL] > 0)

    keep(scratch)
    audio_world_destroy(audio, _tracked_free)
    physics_world_destroy(physics, _tracked_free)
    w^.destroy()


def test_project_api_finds_roles_and_moves_objects() raises:
    comptime DRAWN = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 1, 64, _tracked_free), Int32(0))
    var root = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN & ~COMP_RENDER, 0, INVALID_ENTITY, 0, 0, 0)
    var cube = Entity.from_raw(ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, root, 1, 2, 3))
    var ball = Entity.from_raw(
        ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, root, 4, 0, 0, mesh_asset_id=PRIM_SPHERE - 1)
    )

    # Without a binding the starter object stands in, if it shows the mesh. A binding wins, also once its object is gone.
    assert_false(Bool(find_role(w, "move")))
    assert_true(find_role(w, "move", 2).value() == cube)
    assert_true(find_role(w, "move", 2, PRIM_CUBE).value() == cube)
    assert_false(Bool(find_role(w, "move", 2, PRIM_SPHERE)))
    assert_true(ecs_bind_role(w, _tracked_alloc, _tracked_free, ROLE_MOVE, ball.raw()))
    assert_true(find_role(w, "move", 2, PRIM_CUBE).value() == ball)
    assert_true(w.despawn(ball))
    assert_false(Bool(find_role(w, "move", 2, PRIM_CUBE)))

    translate(w, cube, Vec3f(0.5, 0.0, -1.0))
    assert_equal(get_position(w, cube).value().distance(Vec3f(1.5, 2.0, 2.0)), Float32(0.0))
    set_scale(w, cube, Vec3f(2.0, 3.0, 4.0))
    rotate_y(w, cube, -0.5)
    var frame = ecs_frame(w.raw(), cube.raw())
    assert_true((Vec3f(frame.x.length(), frame.y.length(), frame.z.length()) - Vec3f(2.0, 3.0, 4.0)).length() < 1e-5)
    assert_true(abs(frame.turn.dot(Quat.from_yaw(-0.5))) > 0.99999)
    # A tilted object has a quaternion, which replaces the yaw.
    var tilt = Quat.from_axis_angle(Vec3f(1.0, 0.0, 0.0), 0.4)
    assert_true(ecs_set_rotation(w.raw_mut(), _tracked_alloc, _tracked_free, cube.raw(), tilt))
    rotate_y(w, cube, 0.7)
    assert_true(abs(ecs_get_rotation(w.raw(), cube.raw()).value().dot(Quat.from_yaw(0.7).mul(tilt))) > 0.99999)
    set_yaw(w, cube, 0.3)
    assert_true(abs(ecs_frame(w.raw(), cube.raw()).turn.dot(Quat.from_yaw(0.3))) > 0.99999)

    # The next object in the slot of a dead one stays where it is.
    var next = Entity.from_raw(ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, DRAWN, 0, root, 7, 0, 0))
    assert_equal(next.index(), ball.index())
    assert_false(Bool(get_position(w, ball)))
    set_position(w, ball, Vec3f(1.0, 1.0, 1.0))
    translate(w, ball, Vec3f(1.0, 1.0, 1.0))
    set_scale(w, ball, Vec3f(9.0, 9.0, 9.0))
    rotate_y(w, ball, 1.0)
    set_yaw(w, ball, 1.0)
    frame = ecs_frame(w.raw(), next.raw())
    assert_true(frame.at.distance(Vec3f(7.0, 0.0, 0.0)) == 0.0 and frame.x.distance(Vec3f(1.0, 0.0, 0.0)) == 0.0)
    w^.destroy()


def _box_on_ice(mut w: World, mass: Float32) raises -> UInt64:
    """Starts a world with a box at rest on the ground, without friction that would take some of its speed."""
    assert_equal(scene_world_init(w, _tracked_alloc, 1, 64, _tracked_free), Int32(0))
    var ids = rhi_register_scene_components(w, _tracked_alloc, _tracked_free)
    var box = ecs_spawn_archetype(
        w.raw_mut(), _tracked_alloc, _tracked_free, COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_VELOCITY, 0, INVALID_ENTITY, 0, 0.5, 0
    )
    var ice = Collider(COLLIDER_BOX, 1, 1, 1, 0.0, 0.0, mass)
    assert_true(ecs_set_typed(w.raw_mut(), _tracked_alloc, _tracked_free, box, ids.collider_cid, ice))
    return box


def _velocity(w: World, entity: UInt64) -> Vec3f:
    """The Velocity component, where a project reads it."""
    var rec = w.raw().entities()[unsafe_offset=Int(entity_index(entity))]
    var row = Int(rec.row_in_slab)
    return Vec3f(
        slab_col_f32(rec.slab_ptr, COL_VEL_X)[unsafe_offset=row],
        slab_col_f32(rec.slab_ptr, COL_VEL_Y)[unsafe_offset=row],
        slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=row],
    )


def test_project_motions_wake_a_body_and_show_in_velocity() raises:
    comptime DT = Float32(1.0 / 60.0)
    comptime BOX = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_VELOCITY
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    for mass in [Float32(1.0), Float32(4.0)]:
        var w = World.empty()
        var box = _box_on_ice(w, mass)
        var physics = PhysicsWorld.empty()
        assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
        sim_bind_motion_resource(w)
        for _ in range(120):
            _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        var body = sim_body_of(physics, box)
        assert_true(physics_is_sleeping(physics, body))
        assert_equal(_velocity(w, box).length(), Float32(0.0))

        # 2 N s give 2 m/s to 1 kg, and the damping of a step takes less than 0.1 %.
        assert_true(sim_apply_impulse(w, box, Vec3f(2.0, 0.0, 0.0)))
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        var speed = Float32(2.0) / mass
        assert_false(physics_is_sleeping(physics, body))
        assert_true(abs(_velocity(w, box).x - speed) < 0.01 * speed)
        assert_almost_equal(ecs_get_telemetry(w.raw(), box).world_x, speed * DT, atol=1e-3)

        # A velocity replaces all of the old one, and gravity acts on it during the step.
        assert_true(sim_set_velocity(w, box, Vec3f(0.0, 3.0, -1.0)))
        # An entity can get its body and its impulse in the same step.
        var thrown = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, BOX, 0, INVALID_ENTITY, 10, 5, 0)
        assert_true(sim_apply_impulse(w, thrown, Vec3f(0.0, 0.0, 2.0)))
        _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
        assert_true((_velocity(w, box) - Vec3f(0.0, 3.0 - 9.81 * DT, -1.0)).length() < 0.03)
        assert_true((_velocity(w, thrown) - Vec3f(0.0, -9.81 * DT, 2.0)).length() < 0.02)
        assert_equal((_velocity(w, box) - physics_get_velocity(physics, body)).length(), Float32(0.0))
        physics_world_destroy(physics, _tracked_free)
        w^.destroy()
    keep(scratch)


def test_motion_queue_refuses_what_does_not_fit_and_forgets_old_bodies() raises:
    comptime DT = Float32(1.0 / 60.0)
    comptime FIXED = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    var push = Vec3f(1.0, 0.0, 0.0)
    var hard = Vec3f(50.0, 0.0, 0.0)
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=255)
    var sp = UInt64(Int(scratch.unsafe_ptr()))
    var w = World.empty()
    var box = _box_on_ice(w, 1.0)
    var wall = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, FIXED, 0, INVALID_ENTITY, 0, 0.5, 20)
    var pages = _tracked_alloc(65536, 64).value()
    var authored = pages.unsafe_bitcast[UInt8]()
    var size = UInt64(w.save_snapshot(Span(unsafe_ptr=authored, length=65536), exact_handles=True))
    assert_true(size > 0)
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))

    assert_false(sim_apply_impulse(w, box, push))  # No project has ticked yet.
    sim_bind_motion_resource(w)
    var nan = Float32(0.0) / Float32(0.0)
    assert_false(sim_apply_impulse(w, wall, push))
    assert_false(sim_set_velocity(w, INVALID_ENTITY, push))
    assert_false(sim_apply_impulse(w, box, Vec3f(nan, 0.0, 0.0)))
    assert_false(sim_set_velocity(w, box, Vec3f(0.0, Float32(1.0) / Float32(0.0), 0.0)))
    assert_equal(sim_motions(w).value()[].count, 0)

    # They apply in order: a velocity replaces what came before it, and an impulse adds to it.
    assert_true(sim_apply_impulse(w, box, hard))
    assert_true(sim_set_velocity(w, box, push))
    assert_true(sim_apply_impulse(w, box, push))
    _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    assert_almost_equal(_velocity(w, box).x, Float32(2.0), atol=0.02)
    assert_equal(sim_motions(w).value()[].count, 0)

    # A full queue refuses the rest and counts it. The host logs that once.
    assert_false(sim_motions_overflowed(w))
    for i in range(MOTION_CAPACITY + 3):
        assert_equal(sim_apply_impulse(w, box, Vec3f(0.0, 0.0, 0.01)), i < MOTION_CAPACITY)
    assert_equal(sim_motions(w).value()[].dropped, 3)
    assert_true(sim_motions_overflowed(w))
    assert_false(sim_motions_overflowed(w))
    _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    assert_almost_equal(_velocity(w, box).z, Float32(MOTION_CAPACITY) * 0.01, atol=0.02)

    # An impulse dies with its entity.
    var gone = ecs_spawn_archetype(w.raw_mut(), _tracked_alloc, _tracked_free, FIXED | COMP_VELOCITY, 0, INVALID_ENTITY, 0, 5, 10)
    assert_true(sim_apply_impulse(w, gone, hard))
    assert_true(ecs_despawn(w.raw_mut(), gone))
    _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    assert_equal(sim_motions(w).value()[].count, 0)

    # New bodies start with the speed of the old ones, and without the impulses that waited for them.
    assert_true(sim_apply_impulse(w, box, hard))
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    assert_almost_equal(_velocity(w, box).x, Float32(2.0), atol=0.03)

    # A restart also goes back to the authored speed.
    assert_true(sim_apply_impulse(w, box, hard))
    assert_true(sim_restart_authored(
        w, physics, audio, UInt64(Int(pages)), size, MsceneCamera.default(), _tracked_alloc, _tracked_free,
    ))
    sim_bind_motion_resource(w)
    _ = sim_step_physics_with_audio(w, physics, audio, sp, 64, DT)
    assert_almost_equal(_velocity(w, box).x, Float32(0.0), atol=1e-6)
    assert_almost_equal(ecs_get_telemetry(w.raw(), box).world_x, Float32(0.0), atol=1e-6)

    keep(scratch)
    _tracked_free(pages, 65536)
    physics_world_destroy(physics, _tracked_free)
    sim_world_destroy(w, _tracked_free)


def _cross(mut w: World, entity: UInt32, tag: Int):
    sim_push_crossed_cue(w, CrossedCue(Entity.from_parts(entity, 0), AnimCue(UInt64(tag), 0.0, 3, 0, 0.0)))


def test_crossed_cues_keep_the_order_of_their_entities() raises:
    var w = World.empty()
    assert_equal(scene_world_init(w, _tracked_alloc, 1, 64, _tracked_free), Int32(0))
    _cross(w, 1, 1)  # No project has ticked yet.
    assert_equal(len(sim_crossed_cues(w)), 0)
    sim_bind_crossed_cues(w)
    assert_equal(len(sim_crossed_cues(w)), 0)
    for crossed in [(9, 1), (4, 2), (9, 3), (4, 4), (6, 5)]: _cross(w, UInt32(crossed[0]), crossed[1])
    var order = String()
    for crossed in sim_crossed_cues(w): order += String(crossed.entity.index(), ":", crossed.cue.tag_hash, " ")
    assert_equal(order, "4:2 4:4 6:5 9:1 9:3 ")
    sim_bind_crossed_cues(w)
    assert_equal(len(sim_crossed_cues(w)), 5)

    # Past the capacity the last cue of the highest entity goes, also when that is the new one. The host logs it once.
    sim_clear_crossed_cues(w)
    for i in range(CROSSED_CUE_CAPACITY): _cross(w, 9, i)
    assert_false(sim_crossed_cues_overflowed(w))
    _cross(w, 9, 1000)
    _cross(w, 4, 2000)
    var cues = sim_crossed_cues(w)
    assert_equal(len(cues), CROSSED_CUE_CAPACITY)
    assert_equal((cues[0].cue.tag_hash, cues[1].cue.tag_hash), (UInt64(2000), UInt64(0)))
    assert_equal(cues[CROSSED_CUE_CAPACITY - 1].cue.tag_hash, UInt64(CROSSED_CUE_CAPACITY - 2))
    assert_true(sim_crossed_cues_overflowed(w))
    _cross(w, 9, 1000)
    assert_false(sim_crossed_cues_overflowed(w))
    w^.destroy()


struct Words[count: Int](Movable):
    """Plain state of `count` words. The last one is not 0."""

    var data: Array[UInt64, Self.count]

    def __init__(out self, last: UInt64):
        self.data = Array[UInt64, Self.count](fill=0)
        self.data[Self.count - 1] = last


struct Ledger[count: Int](Movable):
    """State that owns a page and counts in `ended` how often one is destroyed."""

    var page: OpaquePointer[MutUntrackedOrigin]
    var ended: Pointer[UInt64, MutUntrackedOrigin]
    var data: Array[UInt64, Self.count]

    def __init__(out self, ended: Pointer[UInt64, MutUntrackedOrigin]):
        self.page = _tracked_alloc(4096, 64).value()
        self.ended = ended
        self.data = Array[UInt64, Self.count](fill=0)

    def __deinit__(deinit self):
        _tracked_free(self.page, 4096)
        self.ended[] += 1


def _block_of[T: AnyType](w: World) -> UInt64:
    return ecs_get_resource(w.raw(), ecs_find_resource_by_hash(w.raw(), schema_hash_of[T]()))


def _refuse_memory(mut w: World):
    var nothing: AllocPagesFn = _no_alloc
    w.raw_mut().alloc_fn_addr = Pointer(to=nothing).unsafe_bitcast[UInt64]()[]


def _idle(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    return 0


comptime LONG_TRACK: StaticString = "assets/music of the first level/the same song as in the main menu/recorded again with a larger group of players/\u4e16\u754c/second version.wav"


def _play_next_track(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """A project that asks for another track in each of its first three ticks."""
    ref w = Pointer[World, MutUntrackedOrigin](unsafe_from_address=Int(world))[]
    var played = sim_clips(w).value()[].plays
    if played == 0: _ = sim_play_music(w, "a.wav")
    elif played == 1: _ = sim_play_music(w, LONG_TRACK)
    elif played == 2: _ = sim_play_music(w, "c.wav")
    return 0


def _read_size_only(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    size[] = 100
    return -2


def _write_nothing(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return -1


def _submit_fails(ctx: OpaquePointer[MutUntrackedOrigin], desc: OpaquePointer[ImmAnyOrigin]) abi("C") -> Int32:
    return -3


def _no_reads(ctx: OpaquePointer[MutUntrackedOrigin], into: OpaquePointer[MutUntrackedOrigin], capacity: UInt32) abi("C") -> UInt32:
    return 0


def test_the_log_names_each_failed_track_after_later_ticks() raises:
    var w = _tracked_world(64)
    var audio = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(audio, _tracked_alloc, _tracked_free), Int32(0))
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    var skin = SkinRuntime.empty()
    var clock = SimClock()
    assert_true(clock.blend.reserve(_tracked_alloc))
    var scratch = Array[UInt8, 64](fill=255)
    var folder = StaticString("/game\0").unsafe_ptr().as_imm().unsafe_origin_cast[ImmUntrackedOrigin]()
    var stream = StreamTable(
        Pointer(to=scratch).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[NoneType](), _submit_fails, _no_reads, _no_reads, 16, 1,
    )
    var systems: SystemsTick = _play_next_track
    var service = ProjectIo(
        HostIoTable(_read_size_only, _write_nothing, 0, 0, UInt64(Int(Pointer(to=stream)))), UInt64(Int(folder)),
        Pointer(to=systems).unsafe_bitcast[UInt64]()[], 1, 0, StaticTuple[UInt8, 80](fill=0),
    )
    var host = SimHost(service, folder, UInt64(Int(scratch.unsafe_ptr())), 64, HudBuffer(), 0, 0, 0, 0, True, False, True, False, None)
    for tick in range(4):  # `c.wav` takes the deck of `a.wav` in the third one, and the host logs after all of them.
        sim_tick(w, physics, audio, skin, InputActionMap.empty(), clock, 0, host)
        if tick != 1: audio.clips.value()[].pump_music()
    assert_equal(clock.failed_clip_count, 3)
    assert_equal(clock.failed_clips[0].view(), "a.wav")
    assert_equal(clock.failed_clips[1].view(), "c.wav")
    assert_equal(clock.failed_clips[2].view(), LONG_TRACK)
    keep(stream); keep(scratch)
    clock.blend.release(_tracked_free)
    physics_world_destroy(physics, _tracked_free)
    audio_world_destroy(audio, _tracked_free)
    sim_world_destroy(w, _tracked_free)


def test_project_state_has_no_shared_cap() raises:
    var w = _tracked_world(64)
    var audio = MalphasAudioWorld.empty()
    var idle: SystemsTick = _idle
    var tick = Pointer(to=idle).unsafe_bitcast[UInt64]()[]
    assert_equal(sim_tick_project_systems(w, audio, InputActionMap.empty(), 1.0 / 60.0, tick), Int32(0))  # Binds three queues
    assert_true(w.insert_resource(Words[2500](7)))  # 20,000 bytes
    assert_true(w.insert_resource(Words[131072](9)))  # 1 MiB
    var small = _block_of[Words[2500]](w)
    var large = _block_of[Words[131072]](w)
    assert_equal((small % 64, large % 64), (UInt64(0), UInt64(0)))
    comptime for i in range(20):
        assert_true(w.insert_resource(Words[i + 1](1)))
    var kept = w.take_resource[Words[2500]]()
    assert_false(Bool(w.resource[Words[2500]]()))
    assert_true(w.insert_resource(kept.take()))
    assert_equal((_block_of[Words[2500]](w), _block_of[Words[131072]](w)), (small, large))
    assert_equal(w.resource[Words[2500]]().value().get().data[2499], UInt64(7))
    assert_equal(w.resource[Words[131072]]().value().get().data[131071], UInt64(9))
    w^.destroy()


def test_fifty_layouts_of_a_state_share_one_slot() raises:
    """Each edit of the fields gives the type another hash and size. The name stays."""
    var tr = _tracker_begin()
    var w = _tracked_world(64)
    assert_equal(ecs_claim_resource(w.raw_mut(), 1, 1000, 3576), 0)
    var blocks = tr[] - tr[unsafe_offset=1]
    var bytes = tr[unsafe_offset=2]
    for i in range(1, 50):
        assert_equal(ecs_claim_resource(w.raw_mut(), 1, UInt64(1000 + i), 3576 + 8 * i), 0)
        assert_equal(w.raw().resource_count, UInt32(1))
        assert_equal((tr[] - tr[unsafe_offset=1], tr[unsafe_offset=2]), (blocks, bytes + UInt64(8 * i)))
    w^.destroy()
    assert_equal((tr[] - tr[unsafe_offset=1], tr[unsafe_offset=2]), (UInt64(0), UInt64(0)))
    _tracker_end(tr)


def test_resource_block_follows_the_alignment_of_its_type() raises:
    var tr = _tracker_begin()
    var w = _tracked_world(64)
    for align in [64, 128, 4096]:
        assert_equal(ecs_claim_resource(w.raw_mut(), 1, UInt64(align), 4096, align), 0)
        assert_equal(w.raw().resources()[unsafe_offset=0].address % UInt64(align), UInt64(0))
    assert_equal(ecs_claim_resource(w.raw_mut(), 2, 1, 130, 128), 1)
    assert_equal(w.raw().resources()[unsafe_offset=1].size_bytes, UInt32(256))
    w^.destroy()
    assert_equal((tr[] - tr[unsafe_offset=1], tr[unsafe_offset=2]), (UInt64(0), UInt64(0)))
    _tracker_end(tr)


def test_state_that_owns_memory_is_destroyed_once() raises:
    var tr = _tracker_begin()
    var ended = tr.unsafe_offset(3)
    var w = World.empty()
    _ = _box_on_ice(w, 1.0)
    var pages = _tracked_alloc(65536, 64).value()
    var authored = UInt64(Int(pages))
    var size = UInt64(w.save_snapshot(Span(unsafe_ptr=pages.unsafe_bitcast[UInt8](), length=65536), exact_handles=True))
    assert_true(size > 0)

    assert_true(w.insert_resource(Ledger[1](ended)))
    assert_equal(ended[], UInt64(0))
    assert_true(w.insert_resource(Ledger[1](ended)))
    assert_equal(ended[], UInt64(1), "replaced")
    assert_true(ecs_world_snapshot_load(w.raw_mut(), _tracked_alloc, _tracked_free, authored, size, replace_existing=True) > 0)
    var kept = w.take_resource[Ledger[1]]()
    assert_true(w.insert_resource(kept.take()))
    assert_equal(ended[], UInt64(1), "kept by a snapshot, taken and put back")
    _ = w.take_resource[Ledger[1]]()
    assert_equal(ended[], UInt64(2), "taken and dropped")
    assert_true(w.insert_resource(Ledger[1](ended)))
    assert_true(ecs_claim_resource(w.raw_mut(), resource_name_hash[Ledger[1]](), 1, 8) >= 0)
    assert_equal(ended[], UInt64(3), "replaced by another layout")

    assert_true(w.insert_resource(Ledger[1](ended)))
    var granted = w.raw().alloc_fn_addr
    _refuse_memory(w)
    assert_false(w.insert_resource(Ledger[2](ended)))
    assert_equal(ended[], UInt64(4), "refused")
    w.raw_mut().alloc_fn_addr = granted
    assert_true(Bool(w.resource[Ledger[1]]()))

    var physics = PhysicsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    assert_true(sim_build_physics(physics, w, _tracked_alloc, _tracked_free))
    assert_true(sim_restart_authored(
        w, physics, audio, authored, size, MsceneCamera.default(), _tracked_alloc, _tracked_free,
    ))
    assert_equal(ended[], UInt64(5), "restart")
    assert_true(w.insert_resource(Ledger[1](ended)))
    sim_world_destroy(w, _tracked_free)
    assert_equal(ended[], UInt64(6), "end of the world")
    physics_world_destroy(physics, _tracked_free)
    _tracked_free(pages, 65536)
    assert_equal((tr[] - tr[unsafe_offset=1], tr[unsafe_offset=2]), (UInt64(0), UInt64(0)))
    _tracker_end(tr)


def test_a_full_world_refuses_a_resource_and_says_so_once() raises:
    var w = _tracked_world(64)
    comptime for i in range(MAX_RESOURCES):
        assert_true(w.insert_resource(Words[i + 1](UInt64(i + 1))))
    assert_false(sim_state_refused(w))
    assert_false(w.insert_resource(Words[MAX_RESOURCES + 1](1)))
    assert_true(sim_state_refused(w))
    assert_false(w.insert_resource(Words[MAX_RESOURCES + 1](1)))
    assert_false(sim_state_refused(w))
    comptime for i in range(MAX_RESOURCES):
        assert_equal(w.resource[Words[i + 1]]().value().get().data[i], UInt64(i + 1))
    w^.destroy()

    # A host out of memory plays on without the queues.
    var poor = _tracked_world(64)
    _refuse_memory(poor)
    var audio = MalphasAudioWorld.empty()
    var idle: SystemsTick = _idle
    var tick = Pointer(to=idle).unsafe_bitcast[UInt64]()[]
    for _ in range(3):
        assert_equal(sim_tick_project_systems(poor, audio, InputActionMap.empty(), 1.0 / 60.0, tick), Int32(0))
    assert_false(Bool(sim_cues(poor)))
    assert_true(sim_state_refused(poor))
    assert_false(sim_state_refused(poor))
    poor^.destroy()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
