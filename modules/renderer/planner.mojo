from std.math import sqrt
from std.memory import pack_bits
from std.sys import size_of
from abi.host import (
    FrameState,
    FRAME_FLAG_CAMERA_WRITTEN,
    FRAME_FLAG_SIM_RUNNING, FRAME_FLAG_SCENE_WRITTEN,
)
from renderer.pose_blend import MAX_POSED_MESHES, DirtyXformPacket, PoseBlend
from scene.gpu_slots import scene_gpu_slot_count
from scene.scene_camera import CameraView, scene_active_camera, scene_game_view
from scene.scene_components import Projection, rhi_sync_world_lights_and_env
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import Quat
from ecs import World
from ecs.slab import (
    COMP_WORLD,
    COMP_RENDER,
    COMP_DISABLED,
    COMP_PREFAB,
    COL_WORLD_X,
    COL_WORLD_Y,
    COL_WORLD_Z,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_YAW,
    COL_PACKED_META,
    COL_GPU_SLOT,
    slab_header,
    slab_col_entity_ids,
    slab_col_f32,
    slab_col_u32,
    pop_next_dirty_tile,
)
from ecs.archetype import INVALID_ENTITY, Archetype, entity_index, make_entity_id
from ecs.query import sincos_tile
from ecs.world_basis import BasisCols, ecs_basis_component
from ecs.world_core import EcsWorld, ecs_is_alive
from scene.scene_runtime import arch_slab_ptrs, scene_step_simulation
from scene.scene_state import scene_sim_running, scene_state_get


@fieldwise_init
struct FramePushConstants128(TrivialRegisterPassable):
    """
    128-byte Vulkan Push Constant block passed to Visibility, Sirius, and Resolve passes.
    Eliminates per-draw descriptor set bindings via 64-bit Buffer Device Addresses.
    """
    var bda_camera: UInt64              # offset 0:  CameraDataGPU*
    var bda_instances: UInt64           # offset 8:  GpuInstanceXform* (64 B, DEVICE_LOCAL)
    var bda_inst_meta: UInt64           # offset 16: GpuInstanceMeta*  (16 B, DEVICE_LOCAL)
    var bda_light_guides: UInt64        # offset 24: LightGuideCell*   (32 B, DEVICE_LOCAL)
    var bda_mesh_assets: UInt64         # offset 32: GpuMeshAsset*     (48 B, DEVICE_LOCAL)
    var bda_sdf_clipmap: UInt64         # offset 40: SDF clipmap BDA
    var bda_sirius_globals: UInt64      # offset 48: SiriusGlobalsGPU* (128 B)
    var bda_pick_readback: UInt64       # offset 56: uint32_t* pick readback
    var fb_width: UInt32                # offset 64
    var fb_height: UInt32               # offset 68
    var frame_index: UInt32             # offset 72
    var ui_primitive_count: UInt32      # offset 76
    var light_guide_bucket_mask: UInt32 # offset 80
    var ray_tier: UInt32                # offset 84
    var sirius_guiding_enabled: UInt32  # offset 88
    var cursor_packed_xy: UInt32        # offset 92
    var sun_dir_x: Float32              # offset 96
    var sun_dir_y: Float32              # offset 100
    var sun_dir_z: Float32              # offset 104
    var sun_illuminance_lux: Float32    # offset 108
    var exposure_ev100: Float32         # offset 112
    var pad0: UInt32                    # offset 116
    var pad1: UInt32                    # offset 120
    var pad2: UInt32                    # offset 124


@fieldwise_init
struct CameraDataGPU(TrivialRegisterPassable):
    """96-byte BDA camera block matching shaders/visibility.slang (col-major 4x4)."""
    var m0: Float32
    var m1: Float32
    var m2: Float32
    var m3: Float32
    var m4: Float32
    var m5: Float32
    var m6: Float32
    var m7: Float32
    var m8: Float32
    var m9: Float32
    var m10: Float32
    var m11: Float32
    var m12: Float32
    var m13: Float32
    var m14: Float32
    var m15: Float32
    var cam_sector_x: Int32
    var cam_sector_y: Int32
    var cam_sector_z: Int32
    var sun_azimuth_deg: Float32
    var cam_local_x: Float32
    var cam_local_y: Float32
    var cam_local_z: Float32
    var sun_elevation_deg: Float32

    @staticmethod
    @always_inline
    def identity() -> Self:
        return Self(
            1.0, 0.0, 0.0, 0.0,
            0.0, 1.0, 0.0, 0.0,
            0.0, 0.0, 1.0, 0.0,
            0.0, 0.0, 0.0, 1.0,
            0, 0, 0, 0,
            0.0, 0.0, 0.0, 0.0,
        )


@fieldwise_init
struct ScreenProj(TrivialRegisterPassable):
    """Projected 2D viewport pixel coordinates and Vulkan NDC depth for 3D overlays/gizmos."""
    var sx: Float32
    var sy: Float32
    var ndc_z: Float32
    var visible: Bool


@fieldwise_init
struct GpuInstanceXform(TrivialRegisterPassable):
    """64-byte DEVICE_LOCAL instance transform (col-major 3x4) + bounding sphere."""
    var c0x: Float32
    var c0y: Float32
    var c0z: Float32
    var c1x: Float32
    var c1y: Float32
    var c1z: Float32
    var c2x: Float32
    var c2y: Float32
    var c2z: Float32
    var c3x: Float32
    var c3y: Float32
    var c3z: Float32
    var sphere_x: Float32
    var sphere_y: Float32
    var sphere_z: Float32
    var sphere_r: Float32


@fieldwise_init
struct GpuInstanceMeta(TrivialRegisterPassable):
    """16-byte DEVICE_LOCAL per-instance mesh, material, entity, and flag metadata."""
    var mesh_asset_id: UInt32
    var material_id: UInt32
    var entity_id: UInt32
    var flags: UInt32


@fieldwise_init
struct GpuMeshAsset(TrivialRegisterPassable):
    """48-byte DEVICE_LOCAL mesh asset BDA descriptor table entry."""
    var vertex_pos_bda: UInt64
    var vertex_attr_bda: UInt64
    var index_bda: UInt64
    var volume_bda: UInt64
    var meshlet_bounds_bda: UInt64
    var index_count: UInt32
    var meshlet_count: UInt32


@fieldwise_init
struct DirtyWorldAabb(TrivialRegisterPassable):
    """32-byte DEVICE_LOCAL dirty world AABB emitted by cs_apply_dirty_instances for Sirius."""
    var min_x: Float32
    var min_y: Float32
    var min_z: Float32
    var gpu_slot: UInt32
    var max_x: Float32
    var max_y: Float32
    var max_z: Float32
    var flags: UInt32


def build_orbit_camera_gpu(
    aspect: Float32,
    yaw: Float32,
    pitch: Float32,
    distance: Float32,
    target_x: Float32 = 0.0,
    target_y: Float32 = 0.72,
    target_z: Float32 = 0.0,
) -> CameraDataGPU:
    """Builds column-major Vulkan [0,1] Y-flipped perspective * lookAt around (target_x, target_y, target_z)."""
    var sc = sincos_tile(TileF32(pitch, yaw, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var sp = sc[0][0]
    var cp = sc[1][0]
    var sy = sc[0][1]
    var cy = sc[1][1]
    var dist = max(distance, Float32(0.2))
    var eye_x = target_x + dist * cp * sy
    var eye_y = target_y + dist * sp
    var eye_z = target_z + dist * cp * cy

    var fx = target_x - eye_x
    var fy = target_y - eye_y
    var fz = target_z - eye_z
    var fl = sqrt(max(fx * fx + fy * fy + fz * fz, Float32(1e-12)))
    fx /= fl
    fy /= fl
    fz /= fl

    # s = normalize(cross(f, up=(0,1,0))) = (-fz, 0, fx)
    var sx = -fz
    var sy_v: Float32 = 0.0
    var sz = fx
    var sl = sqrt(max(sx * sx + sz * sz, Float32(1e-12)))
    sx /= sl
    sz /= sl

    # u = cross(s, f)
    var ux = sy_v * fz - sz * fy
    var uy = sz * fx - sx * fz
    var uz = sx * fy - sy_v * fx

    var v0 = sx
    var v4 = sy_v
    var v8 = sz
    var v12 = -(sx * eye_x + sy_v * eye_y + sz * eye_z)
    var v1 = ux
    var v5 = uy
    var v9 = uz
    var v13 = -(ux * eye_x + uy * eye_y + uz * eye_z)
    var v2 = -fx
    var v6 = -fy
    var v10 = -fz
    var v14 = fx * eye_x + fy * eye_y + fz * eye_z

    # tan(45 deg / 2) = 0.41421356
    comptime TAN_HALF_FOV: Float32 = 0.41421356237
    comptime ZN: Float32 = 0.1
    comptime ZF: Float32 = 1000.0
    var p0 = Float32(1.0) / (max(aspect, Float32(0.1)) * TAN_HALF_FOV)
    var p5 = Float32(-1.0) / TAN_HALF_FOV
    var p10 = ZF / (ZN - ZF)
    var p14 = (ZF * ZN) / (ZN - ZF)

    return CameraDataGPU(
        p0 * v0, p5 * v1, p10 * v2, -v2,
        p0 * v4, p5 * v5, p10 * v6, -v6,
        p0 * v8, p5 * v9, p10 * v10, -v10,
        p0 * v12, p5 * v13, p10 * v14 + p14, -v14,
        0, 0, 0, 0,
        eye_x, eye_y, eye_z, 0.0,
    )


def build_ortho_2d_camera_gpu(
    aspect: Float32,
    zoom: Float32,
    pan_x: Float32 = 0.0,
    pan_y: Float32 = 0.72,
) -> CameraDataGPU:
    """Builds column-major Vulkan [0,1] Y-flipped orthographic projection on the XY plane (2D/UI mode)."""
    var half_h = max(zoom, Float32(0.25))
    var half_w = half_h * max(aspect, Float32(0.1))
    comptime EYE_Z: Float32 = 20.0
    comptime ZN: Float32 = 0.1
    comptime ZF: Float32 = 64.0
    var inv_w = Float32(1.0) / half_w
    var inv_h = Float32(1.0) / half_h
    var inv_dz = Float32(1.0) / (ZF - ZN)
    return CameraDataGPU(
        inv_w, 0.0, 0.0, 0.0,
        0.0, -inv_h, 0.0, 0.0,
        0.0, 0.0, -inv_dz, 0.0,
        -pan_x * inv_w, pan_y * inv_h, (EYE_Z - ZN) * inv_dz, 1.0,
        0, 0, 0, 0,
        pan_x, pan_y, EYE_Z, 0.0,
    )


def write_ortho_2d_camera_gpu(
    cam_ptr: Pointer[CameraDataGPU, MutUntrackedOrigin],
    aspect: Float32,
    zoom: Float32,
    pan_x: Float32 = 0.0,
    pan_y: Float32 = 0.72,
):
    """Writes column-major Vulkan [0,1] Y-flipped orthographic 2D camera directly to GPU BDA."""
    cam_ptr[] = build_ortho_2d_camera_gpu(aspect, zoom, pan_x, pan_y)


@always_inline
def project_world_to_screen(
    cam: CameraDataGPU,
    wx: Float32,
    wy: Float32,
    wz: Float32,
    vp_x: Float32,
    vp_y: Float32,
    vp_w: Float32,
    vp_h: Float32,
) -> ScreenProj:
    """Projects a 3D world point through CameraDataGPU into Vulkan screen-space pixel coordinates."""
    var cx = cam.m0 * wx + cam.m4 * wy + cam.m8 * wz + cam.m12
    var cy = cam.m1 * wx + cam.m5 * wy + cam.m9 * wz + cam.m13
    var cz = cam.m2 * wx + cam.m6 * wy + cam.m10 * wz + cam.m14
    var cw = cam.m3 * wx + cam.m7 * wy + cam.m11 * wz + cam.m15
    if cw <= Float32(1e-4):
        return ScreenProj(0.0, 0.0, 1.0, False)
    var inv_w = Float32(1.0) / cw
    var ndc_x = cx * inv_w
    var ndc_y = cy * inv_w
    var ndc_z = cz * inv_w
    var sx = vp_x + (ndc_x * Float32(0.5) + Float32(0.5)) * vp_w
    var sy = vp_y + (ndc_y * Float32(0.5) + Float32(0.5)) * vp_h
    var vis = ndc_z >= Float32(0.0) and ndc_z <= Float32(1.0)
    return ScreenProj(sx, sy, ndc_z, vis)


@always_inline
def _quads_of_rows[dt: DType](
    a: SIMD[dt, TILE_WIDTH], b: SIMD[dt, TILE_WIDTH], c: SIMD[dt, TILE_WIDTH], d: SIMD[dt, TILE_WIDTH]
) -> Array[SIMD[dt, TILE_WIDTH], 4]:
    """Transpose four columns. Element k holds (a, b, c, d) of row k in its low half and of row k + 4 in its high half."""
    var ab_lo = a.shuffle[0, 8, 1, 9, 4, 12, 5, 13](b)
    var ab_hi = a.shuffle[2, 10, 3, 11, 6, 14, 7, 15](b)
    var cd_lo = c.shuffle[0, 8, 1, 9, 4, 12, 5, 13](d)
    var cd_hi = c.shuffle[2, 10, 3, 11, 6, 14, 7, 15](d)
    return [
        ab_lo.shuffle[0, 1, 8, 9, 4, 5, 12, 13](cd_lo),
        ab_lo.shuffle[2, 3, 10, 11, 6, 7, 14, 15](cd_lo),
        ab_hi.shuffle[0, 1, 8, 9, 4, 5, 12, 13](cd_hi),
        ab_hi.shuffle[2, 3, 10, 11, 6, 7, 14, 15](cd_hi),
    ]


@always_inline
def _pack_slab_dirty_tiles[turned: Bool, ring_origin: MutOrigin](
    s_addr: UInt64,
    ring: Span[DirtyXformPacket, ring_origin],
    max_gpu_slots: UInt32,
    hidden: Bool,
    turn: BasisCols,
    mut emitted: UInt32,
    mut flushed_tiles: UInt32,
) -> Bool:
    """Write one packet per dirty row. A hidden row gets zero size, which empties its instance.

    `turned` takes the axes from the basis columns of the slab.
    """
    var hdr = slab_header(s_addr)
    var mask = hdr[].dirty_pos.changed_sim_mask | hdr[].dirty_ch2_render
    var n_ent = Int(hdr[].entity_count)
    var eids = slab_col_entity_ids(s_addr)
    var wx = slab_col_f32(s_addr, COL_WORLD_X)
    var wy = slab_col_f32(s_addr, COL_WORLD_Y)
    var wz = slab_col_f32(s_addr, COL_WORLD_Z)
    var sx = slab_col_f32(s_addr, COL_SCALE_X)
    var sy = slab_col_f32(s_addr, COL_SCALE_Y)
    var sz = slab_col_f32(s_addr, COL_SCALE_Z)
    var yw = slab_col_f32(s_addr, COL_YAW)
    var mt = slab_col_u32(s_addr, COL_PACKED_META)
    var gs = slab_col_u32(s_addr, COL_GPU_SLOT)

    var cleared_bits: UInt64 = 0
    var ring_full = False
    while mask != 0:
        var tile = pop_next_dirty_tile(mask)
        var bit = UInt64(1) << UInt64(tile)
        var o = tile * TILE_WIDTH
        if o >= n_ent:
            cleared_bits |= bit
            continue
        var count_in_tile = min(TILE_WIDTH, n_ent - o)
        if Int(emitted) + count_in_tile > len(ring):
            ring_full = True
            break

        var v_wx = wx.unsafe_load[width=TILE_WIDTH](o)
        var v_wy = wy.unsafe_load[width=TILE_WIDTH](o)
        var v_wz = wz.unsafe_load[width=TILE_WIDTH](o)
        var v_sx = sx.unsafe_load[width=TILE_WIDTH](o)
        var v_sy = sy.unsafe_load[width=TILE_WIDTH](o)
        var v_sz = sz.unsafe_load[width=TILE_WIDTH](o)
        var v_yw = yw.unsafe_load[width=TILE_WIDTH](o)
        if hidden:
            v_sx = 0.0
            v_sy = 0.0
            v_sz = 0.0

        var v_c0x: TileF32; var v_c0z: TileF32
        var v_c1y = v_sy
        var v_c2x: TileF32; var v_c2z: TileF32
        var v_c0y = TileF32(0.0); var v_c1x = TileF32(0.0); var v_c1z = TileF32(0.0); var v_c2y = TileF32(0.0)
        var v_len2: TileF32
        comptime if turned:
            v_c0x = turn.tile(turn.basis, 0, o); v_c0y = turn.tile(turn.basis, 1, o); v_c0z = turn.tile(turn.basis, 2, o)
            v_c1x = turn.tile(turn.basis, 3, o); v_c1y = turn.tile(turn.basis, 4, o); v_c1z = turn.tile(turn.basis, 5, o)
            v_c2x = turn.tile(turn.basis, 6, o); v_c2y = turn.tile(turn.basis, 7, o); v_c2z = turn.tile(turn.basis, 8, o)
            # The farthest corner of the box. The dot products are zero unless a stretched parent shears it.
            var d01 = abs(v_c0x * v_c1x + v_c0y * v_c1y + v_c0z * v_c1z)
            var d02 = abs(v_c0x * v_c2x + v_c0y * v_c2y + v_c0z * v_c2z)
            var d12 = abs(v_c1x * v_c2x + v_c1y * v_c2y + v_c1z * v_c2z)
            v_len2 = v_c0x * v_c0x + v_c0y * v_c0y + v_c0z * v_c0z + v_c1x * v_c1x + v_c1y * v_c1y + v_c1z * v_c1z
            v_len2 += v_c2x * v_c2x + v_c2y * v_c2y + v_c2z * v_c2z + TileF32(2.0) * (d01 + d02 + d12)
        else:
            var sc = sincos_tile(v_yw)
            var v_s = sc[0]
            var v_c = sc[1]
            v_c0x = v_c * v_sx
            v_c0z = -(v_s * v_sx)
            v_c2x = v_s * v_sz
            v_c2z = v_c * v_sz
            v_len2 = v_sx * v_sx + v_sy * v_sy + v_sz * v_sz
        var v_rad = sqrt(v_len2) * TileF32(0.5)

        # INVALID_GPU_SLOT is the largest UInt32, so the bound rejects it too.
        var v_gs = gs.unsafe_load[width=TILE_WIDTH](o)
        var writes = UInt32(pack_bits(v_gs.lt(max_gpu_slots))) & ((UInt32(1) << UInt32(count_in_tile)) - 1)
        var v_mt = mt.unsafe_load[width=TILE_WIDTH](o)
        var v_eid = eids.unsafe_load[width=TILE_WIDTH](o).cast[DType.uint32]()
        var q0 = _quads_of_rows(v_c0x, v_c0y, v_c0z, v_c1x)
        var q1 = _quads_of_rows(v_c1y, v_c1z, v_c2x, v_c2y)
        var q2 = _quads_of_rows(v_c2z, v_wx, v_wy, v_wz)
        var q3 = _quads_of_rows(v_wx, v_wy, v_wz, v_rad)
        var q4 = _quads_of_rows(v_gs, (v_mt >> 16) & 0xFFF, v_mt & 0xFFFF, v_eid)
        comptime for lane in range(TILE_WIDTH):
            if (writes >> UInt32(lane)) & 1 != 0:
                comptime k = lane & 3
                comptime half = lane & 4
                var row = Pointer(to=ring[Int(emitted)]).unsafe_bitcast[Float32]()
                comptime if half == 0:
                    row.unsafe_store(0, q0[k].shuffle[0, 1, 2, 3, 8, 9, 10, 11](q1[k]))
                    row.unsafe_store(8, q2[k].shuffle[0, 1, 2, 3, 8, 9, 10, 11](q3[k]))
                else:
                    row.unsafe_store(0, q0[k].shuffle[4, 5, 6, 7, 12, 13, 14, 15](q1[k]))
                    row.unsafe_store(8, q2[k].shuffle[4, 5, 6, 7, 12, 13, 14, 15](q3[k]))
                row.unsafe_bitcast[UInt32]().unsafe_store(16, q4[k].slice[4, offset=half]())
                emitted += 1
        cleared_bits |= bit
        flushed_tiles += 1

    if cleared_bits != 0:
        hdr[].dirty_pos.changed_sim_mask &= ~cleared_bits
        hdr[].dirty_ch2_render &= ~cleared_bits
    return ring_full


@always_inline
def _pack_dirty_xform_packets_impl[ring_origin: MutOrigin](
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    ring: Span[DirtyXformPacket, ring_origin],
    max_gpu_slots: UInt32,
    basis_cid: Int,
    mut out_flushed_tiles: UInt32,
) -> UInt32:
    """
    Zero-Extract SIMD Write-Only GPU Scene Mirror Packer:
    - Hardware CTZ over DIRTY_CH_XFORM | DIRTY_CH_RENDER per 8-entity tile.
    - Pure 8-wide SIMD Cody-Waite sincos_tile + vectorized bounding sphere radius.
    - Strictly sequential write-only 80B DirtyXformPacket stores.
    - Preserves remaining dirty tile bits if the ring fills, for the next call.
    """
    var emitted: UInt32 = 0
    var flushed_tiles: UInt32 = 0
    var req_mask = COMP_WORLD | COMP_RENDER
    if len(ring) == 0:
        out_flushed_tiles = 0
        return 0

    for a in range(arch_count):
        ref arch = archetypes[unsafe_offset=a]
        var renderable = (arch.comp_mask & req_mask) == req_mask
        var hidden = (arch.comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0
        var use_arr = arch.slab_ptrs_ptr != 0
        var n_s = Int(arch.slab_count)
        var cur = arch.head_slab_ptr
        var s_i = 0
        if not renderable:
            # Non-rendering parents (root/Group/Light/Camera) already propagated in ecs_propagate_waves;
            # clear their sim dirty bits so children are not re-dirtied on every idle frame.
            while (s_i < n_s) if use_arr else (cur != 0):
                var s_addr = arch_slab_ptrs(arch)[s_i] if use_arr else cur
                var hdr = slab_header(s_addr)
                hdr[].dirty_pos.changed_sim_mask = 0
                hdr[].dirty_ch2_render = 0
                if use_arr:
                    s_i += 1
                else:
                    cur = hdr[].next_slab_ptr
            continue
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = arch_slab_ptrs(arch)[s_i] if use_arr else cur
            var hdr = slab_header(s_addr)
            if (hdr[].dirty_pos.changed_sim_mask | hdr[].dirty_ch2_render) != 0:
                var turn = BasisCols.of(archetypes.unsafe_offset(a), s_addr, basis_cid, -1)
                var full: Bool
                if turn.basis != 0 and not hidden:
                    full = _pack_slab_dirty_tiles[True](s_addr, ring, max_gpu_slots, hidden, turn, emitted, flushed_tiles)
                else:
                    full = _pack_slab_dirty_tiles[False](s_addr, ring, max_gpu_slots, hidden, turn, emitted, flushed_tiles)
                if full:
                    out_flushed_tiles = flushed_tiles
                    return emitted
            if use_arr:
                s_i += 1
            else:
                cur = hdr[].next_slab_ptr

    out_flushed_tiles = flushed_tiles
    return emitted


def _repack(raw: EcsWorld, entity: UInt64):
    """Sends an entity again. Its columns did not change, so no epoch moves and `Changed` does not see it."""
    if ecs_is_alive(raw, entity):
        var rec = raw.entities()[unsafe_offset=Int(entity_index(entity))]
        slab_header(rec.slab_ptr)[].dirty_ch2_render |= UInt64(1) << UInt64(rec.row_in_slab >> 3)


def rhi_keep_poses(mut world: World, mut blend: PoseBlend):
    """Takes the poses of the rows that changed since the last call, and the game camera, as those of a new tick."""
    blend.tick += 1
    var seen = scene_game_view(world)
    if seen:
        blend.keep(_camera_pose(seen.value()), seen.value().entity)
    else:
        blend.entries.value()[].entity = 0
    ref raw = world.raw_mut()
    for i in range(MAX_POSED_MESHES):
        if blend.posed[i] != blend.kept[i] or blend.posed_first != blend.kept_first:
            _repack(raw, blend.kept[i])
            _repack(raw, blend.posed[i])
    blend.kept = blend.posed.copy(); blend.kept_first = blend.posed_first
    var batch = Array[DirtyXformPacket, 256](uninitialized=True)
    raw.last_flushed_tiles = 0
    while True:
        var tiles: UInt32 = 0
        var count = _pack_dirty_xform_packets_impl(
            raw.archetypes(), Int(raw.archetype_count), Span(batch), raw.max_entities, ecs_basis_component(raw), tiles
        )
        raw.last_flushed_tiles += tiles
        if count == 0: break
        for i in range(Int(count)):
            var id = batch[i].entity_id
            blend.keep(batch[i], make_entity_id(id, raw.generation_of(Int(id))))
    for i in range(MAX_POSED_MESHES):
        if blend.posed[i] != INVALID_ENTITY: blend.pose(blend.posed[i], blend.posed_first + UInt32(i))


def system_flush_dirty_tiles_to_gpu_bda(
    world: EcsWorld, mut blend: PoseBlend, alpha: Float32, mut frame: FrameState, camera: CameraDataGPU, sim_running: UInt32,
):
    """Writes the poses of `blend` at `alpha` to the upload ring of the frame, then its camera and flags."""
    frame.dirty_packet_count = 0
    if frame.upload_ring_ptr != 0:
        var ring_ptr = Pointer[DirtyXformPacket, origin_of(frame)](unsafe_from_address=Int(frame.upload_ring_ptr))
        frame.dirty_packet_count = blend.show(world, Span(unsafe_ptr=ring_ptr, length=Int(frame.upload_ring_capacity)), alpha)

    if frame.camera_gpu_ptr != 0:
        var cam_ptr = Pointer[CameraDataGPU, origin_of(frame)](unsafe_from_address=Int(frame.camera_gpu_ptr))
        cam_ptr[] = camera
        frame.frame_flags |= FRAME_FLAG_CAMERA_WRITTEN
    if sim_running != 0:
        frame.frame_flags |= FRAME_FLAG_SIM_RUNNING
    else:
        frame.frame_flags &= ~FRAME_FLAG_SIM_RUNNING


def rhi_sync_frame_inputs(world: World, frame: FrameState):
    """Only the renderer interprets optional host services. Scene code receives bounded storage."""
    var host = frame.render_table()
    _ = rhi_sync_world_lights_and_env(world, frame.camera_gpu_ptr, host.value().surface_ptr if host else UInt64(0))


enum SceneView(TrivialRegisterPassable, Equatable):
    """Whose eyes the 3D view is drawn from."""

    case editor  # The orbit, at 45 degrees
    case paused  # The orbit, through the lens of the active `SceneCamera`
    case game  # The active `SceneCamera`, or the orbit through its lens once the project leads with it


def rhi_view_camera(world: World, aspect: Float32, view: SceneView) -> CameraDataGPU:
    """The camera of `view`. Without an active `SceneCamera` it is always the orbit at 45 degrees."""
    var st = scene_state_get(world)
    var found = scene_active_camera(world) if view != SceneView.editor else Optional[CameraView]()
    if not found:
        return build_orbit_camera_gpu(
            aspect, st.cam_yaw, st.cam_pitch, st.cam_dist, st.cam_target_x, st.cam_target_y, st.cam_target_z
        )
    var camera = found.value()
    if view == SceneView.paused or st.orbit_leads != 0:
        camera = CameraView.on_orbit(camera.lens, st)
    return build_camera_from_component(camera, aspect)


def rhi_shown_camera(world: World, aspect: Float32, view: SceneView, blend: PoseBlend, alpha: Float32) -> CameraDataGPU:
    """The camera of `view` in a frame at `alpha` of the last tick. Only that of a game moves between two ticks."""
    var seen = scene_game_view(world) if view == SceneView.game and alpha < 1.0 else Optional[CameraView]()
    if not seen:
        return rhi_view_camera(world, aspect, view)
    var shown = seen.value()
    var pose = blend.camera(_camera_pose(shown), alpha)
    shown.lens.yaw = 0.0; shown.lens.pitch = 0.0
    shown.turn = Quat.from_axes(Vec3f(pose.c0x, pose.c0y, pose.c0z), Vec3f(pose.c1x, pose.c1y, pose.c1z))
    shown.eye = Vec3f(pose.c3x, pose.c3y, pose.c3z)
    return build_camera_from_component(shown, aspect)


def _camera_pose(view: CameraView) -> DirtyXformPacket:
    """The axes and the eye of a camera, as the pose of index 0."""
    var right, back = view.axes()
    var up = back.cross(right); var eye = view.eye
    return DirtyXformPacket(
        right.x, right.y, right.z, up.x, up.y, up.z, back.x, back.y, back.z, eye.x, eye.y, eye.z,
        eye.x, eye.y, eye.z, 0.0, 0, 0, 0, 0,
    )


def rhi_sync_scene(
    mut world: World, mut frame: FrameState, vp_w: Float32, vp_h: Float32, mut blend: PoseBlend, alpha: Float32 = 1.0,
    view: SceneView = SceneView.editor,
):
    """Flushes the scene at `alpha` of the last tick to the GPU UploadRing. Moves nothing in the world.

    Without a running game, or before the first tick of one, it propagates edits and takes the poses itself. In frame 0
    it then marks the whole world as changed, except for a game, whose host does it before the tick.
    """
    var running = scene_sim_running(world)
    if running == 0 or blend.tick == 0:
        _ = scene_step_simulation(world, 0.0, UInt64(1) if view == SceneView.game else frame.frame_index, None, False)
        rhi_keep_poses(world, blend)
    var camera = rhi_shown_camera(world, vp_w / max(vp_h, Float32(1.0)), view, blend, alpha)
    system_flush_dirty_tiles_to_gpu_bda(world.raw(), blend, alpha, frame, camera, running)
    frame.active_entity_count = scene_gpu_slot_count(world)
    frame.frame_flags |= FRAME_FLAG_SCENE_WRITTEN


def verify_rhi_layouts():
    comptime assert size_of[FramePushConstants128]() == 128, "Vulkan push constants must fit 128 bytes"
    comptime assert size_of[CameraDataGPU]() == 96, "CameraDataGPU must be 96 bytes"
    comptime assert size_of[GpuInstanceXform]() == 64, "GpuInstanceXform must be 64 bytes"
    comptime assert size_of[GpuInstanceMeta]() == 16, "GpuInstanceMeta must be 16 bytes"
    comptime assert size_of[GpuMeshAsset]() == 48, "GpuMeshAsset must be 48 bytes"
    comptime assert size_of[DirtyWorldAabb]() == 32, "DirtyWorldAabb must be 32 bytes"


def build_camera_from_component(view: CameraView, aspect: Float32) -> CameraDataGPU:
    """Builds the column-major Vulkan [0,1] Y-flipped projection and view of a `SceneCamera`. The limits of the lens are
    those of the Inspector."""
    var right, back = view.axes()
    var up = back.cross(right)
    var eye = view.eye
    var near = max(view.lens.near_z, Float32(0.001))
    var far = max(view.lens.far_z, near + Float32(1.0))
    var ortho = Projection.from_u32(view.lens.proj_kind) == Projection.orthographic
    # Half the height of the view, in the whole scene or at one unit from the eye.
    var half = max(view.lens.ortho_height, Float32(0.001)) * 0.5
    if not ortho:
        var half_fov = min(max(view.lens.fov_deg, Float32(1.0)), Float32(179.0)) * Float32(0.00872664626)
        var s, c = sincos_tile(TileF32(half_fov))
        half = s[0] / c[0]
    var sx = Float32(1.0) / (half * max(aspect, Float32(0.1)))
    var sy = Float32(-1.0) / half
    var sz = (Float32(1.0) if ortho else far) / (near - far)
    var sw = Float32(0.0) if ortho else Float32(-1.0)
    return CameraDataGPU(
        sx * right.x, sy * up.x, sz * back.x, sw * back.x,
        sx * right.y, sy * up.y, sz * back.y, sw * back.y,
        sx * right.z, sy * up.z, sz * back.z, sw * back.z,
        -sx * right.dot(eye), -sy * up.dot(eye), sz * (near - back.dot(eye)), Float32(1.0) if ortho else back.dot(eye),
        0, 0, 0, 0,
        eye.x, eye.y, eye.z, 0.0,
    )
