// SiriusGI: Half-Res Guided ReSTIR GI Initial Sampling Pass + L1-Coherent Light Tile Emissive NEE.
// - Primary hit: perspective-correct Visibility Buffer barycentric P + cofactor smooth normal N.
// - Smooth-metal bypass: skips diffuse GI rays on untextured smooth metals (handled by SiriusSpecular).
// - Emissive DI: 8 contiguous Light Tile candidates per workgroup + power-heuristic MIS + 1 shadow ray.
// - Secondary bounce: 1 guided Clarberg 4x4 Defensive MIS (or cosine) ray with exact BRDF<->NEE MIS
//   (zero double counting) and unbiased 2-branch unified reservoir streaming (32B reservoir).
// - Temporal and spatial reuse execute in dedicated low-register dispatches (shaders/sirius_reuse.slang).

#include "scene_common.slang"

[[vk::constant_id(0)]] const uint SPEC_HW_RAY_QUERY   = 1u;
[[vk::constant_id(1)]] const uint SPEC_SIRIUS_GUIDING = 1u;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

#include "alpha_mask.slang"
#include "emission.slang"
#include "sirius_common.slang"
#include "sdf_surface.slang"
#include "voxel_grid.slang"

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

[[vk::push_constant]]
ConstantBuffer<SiriusRestirPush128> rpc;

float3 sample_guided_defensive_mis(LightGuideCellVis cell, float u_sel, float u1, float u2, out float out_pdf) {
    uint4 rs = uint4(sirius_row_sum4(cell.bins_packed_rows.x), sirius_row_sum4(cell.bins_packed_rows.y),
                     sirius_row_sum4(cell.bins_packed_rows.z), sirius_row_sum4(cell.bins_packed_rows.w));
    uint total = max(rs.x + rs.y + rs.z + rs.w, 16u);
    float3 d;
    uint row = 0u, col = 0u;
    if (u_sel < 0.25f) {
        d = clarberg_decode_vis(float2(u1, u2));
        float2 uv = clarberg_encode_vis(d);
        col = min(uint(uv.x * 4.0f), 3u);
        row = min(uint(uv.y * 4.0f), 3u);
    } else {
        float target_r = u1 * float(total);
        float acc_r = 0.0f;
        [unroll] for (uint r = 0u; r < 4u; ++r) {
            float nr = acc_r + float(rs[r]);
            if (target_r <= nr || r == 3u) { row = r; break; }
            acc_r = nr;
        }
        // The PDF jumps at a cell edge: stay 2^-22 inside so decode then encode keeps the cell.
        float v_loc = clamp((target_r - acc_r) / max(float(rs[row]), 1.0f), 2.384185791015625e-7f, 0.99999976f);
        float target_c = u2 * float(rs[row]);
        float acc_c = 0.0f;
        uint cw = 1u;
        [unroll] for (uint c = 0u; c < 4u; ++c) {
            cw = (cell.bins_packed_rows[row] >> (c * 8u)) & 0xFFu;
            float nc = acc_c + float(cw);
            if (target_c <= nc || c == 3u) { col = c; break; }
            acc_c = nc;
        }
        float u_loc = clamp((target_c - acc_c) / max(float(cw), 1.0f), 2.384185791015625e-7f, 0.99999976f);
        d = clarberg_decode_vis(float2((float(col) + u_loc) * 0.25f, (float(row) + v_loc) * 0.25f));
    }
    uint bw = max((cell.bins_packed_rows[row] >> (col * 8u)) & 0xFFu, 1u);
    float p_guide = (float(bw) / float(total)) * (16.0f * INV_FOUR_PI);
    out_pdf = 0.75f * p_guide + 0.25f * INV_FOUR_PI;
    return d;
}

bool reconstruct_primary_bary(
    GpuInstanceXform xf, GpuInstanceMeta meta, uint prim, float2 ndc_p,
    out float3 out_p, out float3 out_n
) {
    out_p = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_n = float3(0.0f, 1.0f, 0.0f);
    if (rpc.bda_mesh_assets == 0ULL || rpc.bda_camera == 0ULL) return false;
    uint mid = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = ((GpuMeshAsset*)rpc.bda_mesh_assets)[mid];
    uint tb = prim * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tb + 2u >= mesh.index_count) return false;

    uint* idxs = (uint*)mesh.index_bda;
    float3* verts = (float3*)mesh.vertex_pos_bda;
    uint i0 = idxs[tb + 0u], i1 = idxs[tb + 1u], i2 = idxs[tb + 2u];
    float3 wp0 = mul(xf.world_rel_cam, float4(verts[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(verts[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(verts[i2], 1.0f));

    uint64_t ext_b = (rpc.bda_sirius_globals != nullptr) ? rpc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    float3 b = compute_vis_bary_safe(wp0, wp1, wp2, ((CameraData*)rpc.bda_camera)[0].view_proj, ext_b, ndc_p);

    out_p = wp0 * b.x + wp1 * b.y + wp2 * b.z;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        float3 ln = attrs[i0].normal * b.x + attrs[i1].normal * b.y + attrs[i2].normal * b.z;
        out_n = sirius_xform_normal(xf, ln);
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float l2 = dot(fn, fn);
        out_n = (l2 > 1e-30f) ? (fn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
    }
    return true;
}

#ifndef USE_HW_RAY_QUERY
// Whether the box of an instance is its exact shape. The triangles of a sphere lie inside it, so spheres do not count.
bool instance_is_box(SdfScene s, uint slot) {
    // Separate guards prevent llvmpipe SIMD from speculating on nullable BDA pointers.
    if (slot == SDF_NONE) return false;
    if (s.mesh_assets == 0ULL) return false;
    if (s.instances == nullptr) return false;
    if (s.metas == nullptr) return false;
    if (rpc.bda_sirius_globals == nullptr) return false;
    if (slot >= rpc.bda_sirius_globals[0].pad.w) return false;
    GpuInstanceMeta m = s.metas[slot];
    if (m.flags == 0u) return false;
    GpuMeshAsset mesh = ((GpuMeshAsset*)s.mesh_assets)[(m.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? m.mesh_asset_id : 0u];
    return (m.flags & MESH_SPHERE_PROXY) == 0u && mesh.volume_bda == 0ULL;
}

// Exact boxes do not end their own rays, so these start 2 cm above the surface instead of one and a half voxels.
float3 gi_origin(SdfScene s, float3 p, float3 n) {
    if (s.clipmap == 0ULL) return p;
    if (((SdfClipmapHeader64*)s.clipmap)[0].flags == 0u) return p;
    if (instance_is_box(s, sdf_instance(s.clipmap, p))) return p + n * 0.02f;
    return sdf_origin(s.clipmap, p, n);
}

// Closest surface up to solid_end, or any with any_hit. The distance field shows meshes up to field_end. Nearest-voxel
// sampling moves a face by up to 0.87 voxels, which widens a slit and closes the gap between a light and its ceiling. So
// where the field meets a box, the box decides, and the BVH tests every box and sphere of the scene pack along the ray.
// One flat loop avoids nesting sdf_trace inside a box-skip loop across inlined call sites.
bool gi_trace(
    SdfScene s, float3 ro, float3 rd, float solid_end, float field_end, bool any_hit,
    out float t, out uint slot, out float3 n
) {
    t = 0.0f;
    slot = BVH_NONE;
    n = -rd;
    bool met = false;
    if (s.clipmap != 0ULL) {
        SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)s.clipmap;
        if (hdr[0].flags != 0u && field_end > 0.0f) {
            SdfField f = sdf_field(s.clipmap);
            bool beside = true;
            bool exited = false;
            for (uint st = 0u; st < 72u && t < field_end; ++st) {
                float3 p = ro + rd * t;
                // sample_sdf by hand. The call makes this loop slower.
                float3 rel = abs(p - f.origin);
                float far = max(rel.x, max(rel.y, rel.z)), half0 = f.base_voxel * 61.0f;
                if (far >= half0 * 4.0f) { exited = true; break; }
                uint cas = (far < half0) ? 0u : ((far < half0 * 2.0f) ? 1u : 2u);
                float scale = float(1u << cas);
                float eps = 0.015f * scale;
                float voxel = f.base_voxel * scale;
                uint at = sdf_voxel_slot(int3(round(p / voxel + 63.5f)), cas);
                float d = float(int(f.distances[at >> 2u] << (24u - (at & 3u) * 8u)) >> 24) * (voxel * f.range_voxels * (1.0f / 127.0f));
                if (d <= eps) {
                    if (!beside || d < -0.6f * voxel || dot(sdf_gradient(s.clipmap, p), rd) <= 0.0f) {
                        uint near = sdf_instance(s.clipmap, p);
                        if (!instance_is_box(s, near)) {
                            met = true;
                            break;
                        }
                        float box_t;
                        float3 box_n;
                        if (instance_shape(s, near, ro, rd, box_t, box_n) == SHAPE_MET && box_t <= min(t + voxel, field_end)) {
                            t = box_t;
                            slot = near;
                            n = box_n;
                            met = true;
                            break;
                        }
                    }
                    t += 0.5f * voxel;
                } else {
                    beside = false;
                    t += sdf_step(d, voxel);
                }
            }
            if (!met && !exited && t < field_end) met = true;
        }
    }
    if (met && any_hit) return true;
    float to = met ? t : solid_end;
    float3 solid_n;
    uint solid = bvh_trace(s, ro, rd, 0.0f, to, any_hit, solid_n);
    if (solid != BVH_NONE) {
        slot = solid;
        n = solid_n;
        t = to;
        return true;
    }
    t = to;
    return met;
}
#endif

bool trace_visibility_ray(float3 ro, float3 rd, float t_max_ray) {
    if (voxels_occlude(rpc.bda_sirius_globals, ro, rd, t_max_ray)) return false;
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.015f;
    ray.TMax      = t_max_ray;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x01u, ray);
    commit_masked_hits(q, rpc.bda_inst_meta, rpc.bda_mesh_assets, rpc.bda_sirius_globals);
    return (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT);
#else
    if (rpc.bda_sdf_clipmap == 0ULL) return true;
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)rpc.bda_sdf_clipmap;
    if (hdr[0].flags == 0u) return true;
    SdfScene scene = sdf_scene(rpc.bda_sdf_clipmap, rpc.bda_instances, rpc.bda_inst_meta, rpc.bda_mesh_assets, rpc.bda_sirius_globals);
    // The field ends two voxels before a surface at the end of the ray, which would count.
    float field_end = t_max_ray - 2.0f * sdf_voxel_size(hdr, ro + rd * t_max_ray), t;
    uint slot;
    float3 n;
    return !gi_trace(scene, ro, rd, t_max_ray - 0.01f, field_end, true, t, slot, n);
#endif
}

bool trace_visibility_ray_opaque(float3 ro, float3 rd, float t_max_ray) {
#ifdef USE_HW_RAY_QUERY
    if (voxels_occlude(rpc.bda_sirius_globals, ro, rd, t_max_ray)) return false;
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.015f;
    ray.TMax      = t_max_ray;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE, 0x01u, ray);
    q.Proceed();
    return (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT);
#else
    return trace_visibility_ray(ro, rd, t_max_ray);
#endif
}

// L1/L2-coherent Light Tile Emissive NEE (M=8 contiguous reads per workgroup + 1 visibility ray -> E/PI).
// Applies exact power-heuristic MIS weight w_NEE so bounce rays hitting emissives add (1 - w_NEE) with zero double counting.
float3 eval_light_tile_emissive_di(
    SiriusLightSample32* tiles, uint tile_count, uint tile_size, uint2 wg_id,
    float3 P, float3 N, float3 ro, float cell_lum, inout uint rng,
    out float3 out_dir, out float out_dist, out float3 out_hit_n
) {
    out_dir = N;
    out_dist = 1e4f;
    out_hit_n = -N;
    if (tiles == nullptr || tile_count == 0u || tile_size == 0u) return float3(0.0f, 0.0f, 0.0f);

    uint wg_seed = (wg_id.x * 1973u) ^ (wg_id.y * 9277u) ^ (rpc.frame_index * 26699u);
    uint wg_hash = sirius_pcg_u32(wg_seed);
    uint tile_idx = wg_hash % tile_count;
    uint tile_base = tile_idx * tile_size;
    uint size_mask = tile_size - 1u;
    uint start_off = sirius_pcg_u32(rng) & size_mask;

    float w_sum = 0.0f;
    float win_tp = 0.0f;
    float3 win_rad = float3(0.0f, 0.0f, 0.0f);
    float3 win_L = N;
    float3 win_ne = -N;
    float win_dist = 1e4f;

    for (uint s = 0u; s < 8u; ++s) {
        SiriusLightSample32 ls = sirius_load_light_sample(tiles + (tile_base + ((start_off + s) & size_mask)));
        if ((ls.flags & 1u) == 0u) continue;

        float3 to_e = ls.pos - P;
        float d2 = dot(to_e, to_e);
        if (d2 < 1e-4f) continue;
        float dist = sqrt(d2);
        float3 L = to_e / dist;
        float cos_s = max(dot(N, L), 0.0f);
        if (cos_s <= 0.005f) continue;

        float3 ne = sirius_unpack_oct_u16x2(ls.normal_oct);
        float raw_cos_e = dot(ne, -L);
        float cos_e = ((ls.flags & 2u) != 0u) ? abs(raw_cos_e) : raw_cos_e;
        if (cos_e <= 0.005f) continue;
        float safe_d2 = max(d2, 0.04f);
        float G = (cos_s * cos_e) / safe_d2;

#ifdef USE_HW_RAY_QUERY
        float pdf_nee_w = ls.pdf_area * (safe_d2 / cos_e);
        float pdf_cos_w = cos_s * (1.0f / PI);
        float w_mis_nee = sirius_mis_power2(pdf_nee_w, pdf_cos_w);
#else
        float w_mis_nee = 1.0f; // SDF hits return no emission, so no bounce carries the complementary weight
#endif

        float3 em = unpack_rgb9e5_vis(ls.rad_rgb9e5);
        float3 contrib = em * (G * (1.0f / PI) * w_mis_nee);
        float tp = dot(contrib, float3(0.2126f, 0.7152f, 0.0722f));
        float w = tp * ls.inv_pdf_area;
        if (w > 0.0f && w < 1e12f) {
            w_sum += w;
            if (sirius_rand01(rng) * w_sum <= w) {
                win_tp = tp; win_rad = contrib; win_L = L; win_ne = ne; win_dist = dist;
            }
        }
    }

    if (w_sum <= 0.0f || win_tp <= 1e-6f) return float3(0.0f, 0.0f, 0.0f);
    float W = w_sum / (8.0f * win_tp);
    // Russian roulette on samples under 1/4 of the light in the World Cache cell. A survivor adds cell_lum / 4 at most.
    float survival = 4.0f * win_tp * W;
    if (survival < cell_lum) {
        survival /= cell_lum;
        if (sirius_rand01(rng) >= survival) return float3(0.0f, 0.0f, 0.0f);
        W /= survival;
    }
    float t_max;
    float3 shadow_d = sirius_shadow_dir(ro, P, win_L, win_dist, t_max);
    if (!trace_visibility_ray(ro, shadow_d, t_max)) return float3(0.0f, 0.0f, 0.0f);
    out_dir   = win_L;
    out_dist  = win_dist;
    out_hit_n = win_ne;
    return min(win_rad * W, float3(48.0f, 48.0f, 48.0f));
}

// A point on an emissive voxel, the best of 8 by its light before shadows, and one ray to it. Returns L * cos(N, dir) with
// the MIS weight against a cosine bounce, and in `W` the inverse PDF over PI. Both techniques start at ro, so the weights
// of a pair of points add up to one.
float3 sample_voxel_lamp(float3 ro, float3 N, inout uint rng, out float W, out float3 dir, out float dist, out float3 hit_n) {
    W = 0.0f;
    dir = N;
    dist = 1e4f;
    hit_n = -N;
    uint64_t grid, xforms;
    uint lamps = voxel_lamp_count(rpc.bda_sirius_globals, grid, xforms);
    float3 rad = float3(0.0f);
    float w_sum = 0.0f, win_tp = 0.0f;
    // Keep every load of the grid inside `grid != 0ULL` (Lavapipe evaluates loads past failed loop guards).
    if (grid != 0ULL) {
        uint* ids = (uint*)(grid + VOXEL_GRID_LAMPS);
        for (uint s = 0u; s < ((lamps != 0u) ? 8u : 0u); ++s) {
            uint id = ids[min(uint(sirius_rand01(rng) * float(lamps)), lamps - 1u)];
            float4 cube = voxel_cube(xforms, id);
            float3 rel = ro - cube.yzw;
            bool3 apart = abs(rel) > 0.5f * cube.x;
            uint faces = uint(apart.x) + uint(apart.y) + uint(apart.z);
            uint pick = uint(sirius_rand01(rng) * float(faces));
            float2 uv = float2(sirius_rand01(rng), sirius_rand01(rng)) - 0.5f;
            if (faces == 0u) continue;
            uint axis = (apart.x && pick == 0u) ? 0u : ((apart.y && pick == uint(apart.x)) ? 1u : 2u);
            float3 ne = float3(0.0f), at = float3(0.0f);
            ne[axis] = (rel[axis] > 0.0f) ? 1.0f : -1.0f;
            at[axis] = 0.5f * ne[axis];
            at[(axis + 1u) % 3u] = uv.x;
            at[(axis + 2u) % 3u] = uv.y;
            float3 to_e = at * cube.x - rel;
            float d2 = max(dot(to_e, to_e), 1e-8f), d = sqrt(d2);
            float3 L = to_e / d;
            float cos_s = dot(N, L), cos_e = -dot(ne, L);
            if (cos_s <= 0.0f || cos_e <= 1e-4f) continue;
            float pdf = voxel_lamp_pdf(lamps, cube, ro, d2, cos_e);
            float3 em = voxel_instance_material(rpc.bda_inst_meta[SURFACE_CAPACITY_GPU + id]).emissive;
            float3 f = em * (cos_s * sirius_mis_power2(pdf, cos_s * (1.0f / PI)));
            float tp = dot(f, float3(0.2126f, 0.7152f, 0.0722f)), w = tp / pdf;
            if (!(w > 0.0f)) continue;
            w_sum += w;
            if (sirius_rand01(rng) * w_sum <= w) {
                win_tp = tp; rad = f; dir = L; dist = d; hit_n = ne;
            }
        }
    }
    if (win_tp <= 0.0f || !trace_visibility_ray(ro, dir, max(dist * 0.999f, 0.016f))) return float3(0.0f);
    W = w_sum / (8.0f * win_tp * PI);
    return rad;
}

// Light that leaves a voxel toward a bounce ray from ro. sample_voxel_lamp may find the same lamp, so its emission has the
// MIS weight of the bounce. A surface without a cell in the World Cache yet gives its emission and the sun only.
float3 voxel_bounce_radiance(uint voxel, float3 ro, float t, float3 primary_N, float3 n, float3 rd, float3 sun, float sun_scale) {
    if (dot(n, rd) > 0.0f) return float3(0.0f); // the back of a cube that holds the origin
    float3 p = ro + rd * t;
    GpuMaterial32 mat = voxel_instance_material(rpc.bda_inst_meta[voxel]);
    uint64_t grid, xforms;
    uint lamps = voxel_lamp_count(rpc.bda_sirius_globals, grid, xforms);
    if (lamps != 0u && any(mat.emissive > 0.0f)) {
        float pdf_lamp = voxel_lamp_pdf(lamps, voxel_cube(xforms, voxel - SURFACE_CAPACITY_GPU), ro, t * t, -dot(n, rd));
        mat.emissive *= sirius_mis_power2(max(dot(primary_N, rd), 0.0f) * (1.0f / PI), pdf_lamp);
    }
    float3 lit = float3(0.0f);
    if (rpc.bda_light_guides != 0ULL) {
        float cell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
        uint cas = select_sirius_cascade_vis(p, rpc.bda_sirius_globals[0].origin, cell, max(rpc.bda_sirius_globals[0].cascade_count, 1u));
        uint64_t key = make_spatial_guide_key_vis(p, n, cell * float(1u << cas), cas);
        sirius_cell_radiance((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, key, lit);
    }
    float nds = dot(n, sun);
    if (sun_scale > 0.0f && nds > 0.02f && trace_visibility_ray(p + n * 0.02f, sun, 96.0f)) {
        lit += SUN_RADIANCE * sun_scale * (nds * (1.0f / PI));
    }
    return mat.emissive + mat.albedo * lit;
}

bool trace_secondary_bounce(
    float3 ro, float3 rd, float3 primary_N, float3 sun, float sun_scale, bool outdoor, uint sky_mode,
    float inv_em_total_power, uint64_t tiles_bda, uint tile_count, uint wg_tile_seed, inout uint rng,
    out float3 out_rad, out float out_dist, out float3 out_hit_n
) {
    out_rad = float3(0.0f, 0.0f, 0.0f);
    out_dist = 1e4f;
    out_hit_n = -rd;
    // The ray through the meshes ends at the closest voxel.
    float far_t = 64.0f;
    float3 voxel_n;
    uint voxel = voxel_grid_trace(voxel_grid_address(rpc.bda_sirius_globals), ro, rd, false, far_t, voxel_n);
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.015f;
    ray.TMax      = max(far_t, 0.016f);
    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_NONE, 0x01u, ray);
    commit_masked_hits(q, rpc.bda_inst_meta, rpc.bda_mesh_assets, rpc.bda_sirius_globals);
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        out_dist = q.CommittedRayT();
        float3 hp = ro + rd * out_dist;
        uint hi = q.CommittedInstanceID();
        uint pid = q.CommittedPrimitiveIndex();
        float2 b = q.CommittedTriangleBarycentrics();
        GpuInstanceMeta hm = rpc.bda_inst_meta[hi];
        GpuInstanceXform hxf = rpc.bda_instances[hi];
        uint mat_id = (hm.material_id != 0u) ? hm.material_id : (hi + 1u);

        float3 hn = -rd;
        float2 huv = float2(0.0f, 0.0f);
        if (rpc.bda_mesh_assets != 0ULL) {
            uint mid = (hm.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? hm.mesh_asset_id : 0u;
            GpuMeshAsset mesh = ((GpuMeshAsset*)rpc.bda_mesh_assets)[mid];
            uint tb = pid * 3u;
            if (mesh.index_bda != 0ULL && mesh.vertex_attr_bda != 0ULL && tb + 2u < mesh.index_count) {
                uint* idxs = (uint*)mesh.index_bda;
                GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
                float b0 = 1.0f - b.x - b.y;
                float3 ln = attrs[idxs[tb]].normal * b0 + attrs[idxs[tb + 1u]].normal * b.x + attrs[idxs[tb + 2u]].normal * b.y;
                ln = sirius_front_normal(ln, (float3*)mesh.vertex_pos_bda, idxs[tb], idxs[tb + 1u], idxs[tb + 2u]);
                hn = sirius_xform_normal(hxf, ln);
                huv = attrs[idxs[tb]].uv * b0 + attrs[idxs[tb + 1u]].uv * b.x + attrs[idxs[tb + 2u]].uv * b.y;
            }
        }

        SiriusSurfaceHit hit_s = sirius_load_secondary_surface(
            rpc.bda_sirius_globals, hm.entity_id, mat_id, huv, 2.0f, 0.0f
        );
        float3 resolved_n;
        if (!sirius_resolve_hit_normal(hn, rd, hit_s.mat_flags, resolved_n)) {
            out_rad = float3(0.0f, 0.0f, 0.0f);
            out_hit_n = -rd;
            return true;
        }
        hn = resolved_n;
        out_hit_n = hn;

        // Exact BRDF<->NEE power-heuristic MIS on emissive triangle hits (eliminates double counting).
        float3 em_term = hit_s.emissive;
        if (inv_em_total_power > 0.0f && hit_s.em_factor_lum > 0.02f) {
            float pdf_area = hit_s.em_factor_lum * inv_em_total_power;
            float cos_e = max(abs(dot(hn, -rd)), 0.05f);
            float safe_d2 = max(out_dist * out_dist, 0.04f);
            float pdf_nee_w = pdf_area * (safe_d2 / cos_e);
            float pdf_cos_w = max(dot(primary_N, rd), 0.005f) * (1.0f / PI);
            float w_mis_brdf = sirius_mis_power2(pdf_cos_w, pdf_nee_w);
            em_term *= w_mis_brdf;
        }

        float nds = max(dot(hn, sun), 0.0f);
        float sun_vis = (nds > 0.02f) ? (trace_visibility_ray(hp + hn * 0.03f, sun, 96.0f) ? 1.0f : 0.0f) : 0.0f;
        float3 direct_irrad = SUN_RADIANCE * sun_scale * (nds * sun_vis * (1.0f / PI));

        // Infinite multi-bounce via Sirius World Cache lookup at secondary hit (+ off-screen NEE on miss)
        float3 cache_rad = float3(0.0f, 0.0f, 0.0f);
        bool got_cache = false;
        if (rpc.bda_light_guides != 0ULL && rpc.bda_sirius_globals != nullptr) {
            float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
            uint ccnt = max(rpc.bda_sirius_globals[0].cascade_count, 1u);
            uint cas = select_sirius_cascade_vis(hp, rpc.bda_sirius_globals[0].origin, bcell, ccnt);
            uint64_t hkey = make_spatial_guide_key_vis(hp, hn, bcell * float(1u << cas), cas);
            got_cache = sirius_cell_radiance((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, hkey, cache_rad);
        }
        if (!got_cache && tiles_bda != 0ULL && tile_count > 0u && inv_em_total_power > 0.0f) {
            float3 nee_rad, nee_L;
            float nee_dist;
            if (sirius_pick_light_tile_nee4((SiriusLightSample32*)tiles_bda, wg_tile_seed % tile_count, hp, hn, false, rng, nee_rad, nee_L, nee_dist)) {
                float t_max;
                float3 shadow_d = sirius_shadow_dir(hp + hn * 0.03f, hp, nee_L, nee_dist, t_max);
                if (trace_visibility_ray_opaque(hp + hn * 0.03f, shadow_d, t_max)) {
                    cache_rad = sirius_sanitize_hdr(nee_rad, 32.0f);
                }
            }
        }
        float3 safe_alb = min(hit_s.albedo, float3(0.95f, 0.95f, 0.95f));
        out_rad = em_term + safe_alb * (direct_irrad + cache_rad);
        return true;
    }
#else
    if (rpc.bda_sdf_clipmap != 0ULL) {
        SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)rpc.bda_sdf_clipmap;
        float t = 0.0f;
        SdfScene scene = sdf_scene(rpc.bda_sdf_clipmap, rpc.bda_instances, rpc.bda_inst_meta, rpc.bda_mesh_assets, rpc.bda_sirius_globals);
        uint slot;
        float3 raw_n;
        bool hit_sdf = false;
        if (hdr[0].flags != 0u) {
            hit_sdf = gi_trace(scene, ro, rd, far_t, far_t, false, t, slot, raw_n);
        }
        if (hit_sdf) {
            float3 p, hn;
            SiriusSurfaceHit surface = sdf_surface(scene, ro, rd, t, slot, rpc.bda_sirius_globals, p, raw_n);
            out_dist = t;
            if (!sirius_resolve_hit_normal(raw_n, rd, surface.mat_flags, hn)) return true;
            out_hit_n = hn;
            float3 hit_irrad = float3(0.0f, 0.0f, 0.0f);
            bool got_cache = false;
            if (rpc.bda_light_guides != 0ULL) {
              if (rpc.bda_sirius_globals != nullptr) {
                float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
                uint ccnt = max(rpc.bda_sirius_globals[0].cascade_count, 1u);
                uint gcas = select_sirius_cascade_vis(p, rpc.bda_sirius_globals[0].origin, bcell, ccnt);
                uint64_t hkey = make_spatial_guide_key_vis(p, hn, bcell * float(1u << gcas), gcas);
                got_cache = sirius_cell_radiance((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, hkey, hit_irrad);
              }
            }
            if (!got_cache && tiles_bda != 0ULL && tile_count > 0u && inv_em_total_power > 0.0f) {
                float3 nee_rad, nee_L;
                float nee_dist;
                if (sirius_pick_light_tile_nee4((SiriusLightSample32*)tiles_bda, wg_tile_seed % tile_count, p, hn, false, rng, nee_rad, nee_L, nee_dist)) {
                    float t_max;
                    float3 up = gi_origin(scene, p, hn), shadow_d = sirius_shadow_dir(up, p, nee_L, nee_dist, t_max);
                    if (trace_visibility_ray(up, shadow_d, t_max)) hit_irrad = sirius_sanitize_hdr(nee_rad, 32.0f);
                }
            }
            float nds = max(dot(hn, sun), 0.0f);
            if (sun_scale > 0.0f && nds > 0.02f && trace_visibility_ray(gi_origin(scene, p, hn), sun, 64.0f)) {
                hit_irrad += SUN_RADIANCE * sun_scale * (nds * (1.0f / PI));
            }
            out_rad = hit_irrad * surface.albedo;
            return true;
        }
    }
#endif
    if (voxel != VOXEL_NONE) {
        out_dist = far_t;
        out_hit_n = voxel_n;
        out_rad = voxel_bounce_radiance(voxel, ro, far_t, primary_N, voxel_n, rd, sun, sun_scale);
        return true;
    }
    out_rad = sirius_eval_miss_radiance(rd, sun, sun_scale, outdoor, sky_mode, rpc.bda_sirius_globals, false);
    return false;
}

void reservoir_stream(
    inout SiriusReservoir32 res,
    float3 dir, float3 rad, float tp, float inv_pdf, float dist, float3 n, float u, uint flg
) {
    uint m = (res.m_and_flags & 0xFFFFu) + 1u;
    float w = max(tp, 0.0f) * max(inv_pdf, 0.0f);
    if (!(w >= 0.0f && w < 1e20f)) w = 0.0f;
    res.w_sum += w;
    res.m_and_flags = min(m, 65535u) | (((res.m_and_flags >> 16u) | flg) << 16u);
    if (res.w_sum > 0.0f && u * res.w_sum <= w) {
        res.dir_oct_packed    = sirius_pack_oct_u16x2(dir);
        res.radiance_rgb9e5   = sirius_pack_rgb9e5(rad);
        res.target_p          = max(tp, 0.0f);
        res.hit_dist          = dist;
        res.normal_oct_packed = sirius_pack_oct_u16x2(n);
    }
}

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_restir(uint3 tid : SV_DispatchThreadID, uint3 wg_id : SV_GroupID) {
    uint hw = rpc.half_wh_packed & 0xFFFFu;
    uint hh = rpc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || rpc.bda_res_curr == nullptr) return;
    uint idx = tid.y * hw + tid.x;

    uint vp_x = rpc.vp_xy_packed & 0xFFFFu;
    uint vp_y = rpc.vp_xy_packed >> 16u;
    uint vp_w = max(rpc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(rpc.vp_wh_packed >> 16u, 1u);
    int2 fpx = int2(int(vp_x + min(tid.x * 2u, vp_w - 1u)), int(vp_y + min(tid.y * 2u, vp_h - 1u)));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));

    SiriusReservoir32 res = (SiriusReservoir32)0;
    if (vis.x == 0u || (vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
        rpc.bda_instances == nullptr || rpc.bda_inst_meta == nullptr || rpc.bda_camera == 0ULL) {
        sirius_store_reservoir(rpc.bda_res_curr + idx, res);
        return;
    }

    uint inst_idx;
    if (!visibility_slot(rpc.bda_sirius_globals, rpc.bda_inst_meta, vis.x, inst_idx)) { sirius_store_reservoir(rpc.bda_res_curr + idx, res); return; }

    bool has_g = (rpc.bda_sirius_globals != nullptr);
    GpuInstanceMeta prim_meta = rpc.bda_inst_meta[inst_idx];

    // Smooth-metal diffuse GI bypass: diffuse reflectance (1 - metallic) is ~0; SiriusSpecular shades reflections.
    uint64_t mats_bda = 0ULL;
    if (has_g) {
        mats_bda = rpc.bda_sirius_globals[0].bda_materials;
    }
    if (mats_bda != 0ULL && (prim_meta.flags & INSTANCE_VOXEL_ARGB) == 0u) {
        uint material_id = (vis.y >> 22u) & 0x3FFu;
        if (material_id == 0u) material_id = vis.x & VIS_ENTITY_ID_MASK;
        uint mcnt = max(rpc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(rpc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
        if ((tinfos[midx].flags & 2u) == 0u) {
            GpuMaterial32 pm = ((GpuMaterial32*)rpc.bda_sirius_globals[0].bda_materials)[midx];
            SurfaceOverride pov = load_surface(rpc.bda_sirius_globals, vis.x);
            apply_surface(pov, pm);
            if (pm.metallic >= 0.95f && pm.roughness <= 0.30f) {
                sirius_store_reservoir(rpc.bda_res_curr + idx, res);
                return;
            }
        }
    }

    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
    float3 P, N;
    if (!reconstruct_primary_bary(rpc.bda_instances[inst_idx], prim_meta,
                                  vis.y & 0x003FFFFFu, vp_uv * 2.0f - 1.0f, P, N)) {
        sirius_store_reservoir(rpc.bda_res_curr + idx, res);
        return;
    }

    float3 cam_pos = ((CameraData*)rpc.bda_camera)[0].cam_local_m;
    float3 V_cam = normalize(cam_pos - P);
    N = sirius_bend_grazing_normal(N, V_cam);

    uint sflags = has_g ? rpc.bda_sirius_globals[0].flags : 0u;
    bool outdoor = (sflags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u;
    GpuLightEnvHeader32 lh = load_light_environment(rpc.bda_camera);

    uint rng_seed = idx ^ (rpc.frame_index * 747796405u + 17u);
    uint rng = sirius_pcg_u32(rng_seed);
    float3 sun = normalize(float3(rpc.sun_x, rpc.sun_y, rpc.sun_z));
#ifdef USE_HW_RAY_QUERY
    float3 ro = P + N * 0.03f;
#else
    float3 ro = P + N * 0.02f; // the distance field holds no voxels, and an offset of its size could cross one
    if ((prim_meta.flags & INSTANCE_VOXEL_ARGB) == 0u) {
        ro = gi_origin(sdf_scene(rpc.bda_sdf_clipmap, rpc.bda_instances, rpc.bda_inst_meta, rpc.bda_mesh_assets, rpc.bda_sirius_globals), P, N);
    }
#endif

    uint64_t ext_bda = has_g ? rpc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool has_ext = (ext_bda != 0ULL);

    uint64_t tiles_bda = uint64_t(rpc.light_tiles_lo) | (uint64_t(rpc.light_tiles_hi) << 32u);
    uint tile_count = rpc.light_tile_cfg & 0xFFFFu;
    uint tile_size  = rpc.light_tile_cfg >> 16u;
    float inv_em_total_power = 0.0f;

    // Scope wave-coalesced guide lookup tightly so the 32B cell dies BEFORE RayQuery traversal.
    float3 rd;
    float inv_pdf = 1.0f;
    bool guided = false;
    float cell_lum = 0.0f;
    {
        float2 uv_stbn = lut_stbn_vec2(ext_bda, tid.xy, rpc.frame_index, float2(sirius_rand01(rng), sirius_rand01(rng)));
        float u1 = uv_stbn.x;
        float u2 = uv_stbn.y;
        float us = lut_stbn_scalar(ext_bda, tid.xy, rpc.frame_index, 0u, sirius_rand01(rng));
        LightGuideCellVis cell = (LightGuideCellVis)0;
        bool has_cell = false;
        if (SPEC_SIRIUS_GUIDING != 0u && rpc.bda_light_guides != 0ULL && has_g) {
            float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
            uint cas = select_sirius_cascade_vis(P, rpc.bda_sirius_globals[0].origin, bcell, max(rpc.bda_sirius_globals[0].cascade_count, 1u));
            uint64_t gkey = make_spatial_guide_key_vis(P, N, bcell * float(1u << cas), cas);
#ifdef USE_HW_RAY_QUERY
            uint at, samples;
            if (sirius_find_cell((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, gkey, at, samples) && samples >= 16u) {
                cell = ((LightGuideCellVis*)rpc.bda_light_guides)[at];
                has_cell = true;
            }
#else // reading whole buckets takes the SDF kernel from 80 registers to 96
            has_cell = lookup_light_guide_cell((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, gkey, cell)
                       && ((cell.count_and_age & 0xFFFFu) >= 16u);
#endif
        }
        if (SPEC_SIRIUS_GUIDING != 0u && has_cell) {
            float pdf = INV_FOUR_PI;
            rd = sample_guided_defensive_mis(cell, us, u1, u2, pdf);
            inv_pdf = (1.0f / PI) / max(pdf, 1e-6f);
            guided = true;
            cell_lum = dot(unpack_rgb9e5_vis(cell.radiance_rgb9e5), float3(0.2126f, 0.7152f, 0.0722f));
        } else {
            rd = sample_cosine_hemisphere(N, u1, u2);
            inv_pdf = 1.0f;
        }
    }

    // L1-coherent Light Tile Emissive NEE (M=8 contiguous candidates + 1 visibility ray + power MIS)
    float3 em_di = float3(0.0f, 0.0f, 0.0f);
    float3 em_dir = N;
    float3 em_hit_n = -N;
    float em_dist = 1e4f;
    // The host publishes tiles only with a nonempty emissive table. Testing the table's count and pointer here
    // as well makes llvmpipe load bda_emissive_tris through a null ext and crash.
    if (has_ext && tiles_bda != 0ULL && tile_count > 0u) {
        EmissiveTri32* etris = (EmissiveTri32*)ext[0].bda_emissive_tris;
        inv_em_total_power = etris[0].inv_total_power;
        em_di = eval_light_tile_emissive_di(
            (SiriusLightSample32*)tiles_bda, tile_count, tile_size, wg_id.xy,
            P, N, ro, cell_lum, rng, em_dir, em_dist, em_hit_n
        );
    }

    float3 rad_raw = float3(0.0f, 0.0f, 0.0f);
    float3 hit_n = -rd;
    float dist = 1e4f;
    float cos_w = max(dot(rd, N), 0.0f);
    if (cos_w > 0.0f) {
        uint wg_tseed = (wg_id.x * 1973u) ^ (wg_id.y * 9277u) ^ (rpc.frame_index * 26699u);
        trace_secondary_bounce(
            ro, rd, N, sun, lh.sun_intensity, outdoor, lh.sky_mode, inv_em_total_power,
            tiles_bda, tile_count, sirius_pcg_u32(wg_tseed), rng, rad_raw, dist, hit_n
        );
    }

    // Store uniform L * cos(N, rd) for BOTH guided and cosine branches so spatial/temporal Jacobian shifts are exact.
    float3 rad_cos = rad_raw * cos_w;
    float inv_pdf_cos = guided ? inv_pdf : (1.0f / max(cos_w, 1e-4f));
    float3 gi_est = rad_cos * inv_pdf_cos;
    float w_di = max(dot(em_di,  float3(0.2126f, 0.7152f, 0.0722f)), 0.0f);
    float w_gi = max(dot(gi_est, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f);
    if (!(w_di >= 0.0f && w_di < 1e20f)) w_di = 0.0f;
    if (!(w_gi >= 0.0f && w_gi < 1e20f)) w_gi = 0.0f;
    // A sampled lamp is in the terms of the bounce. One of the two stands for both, in proportion to their light.
    float lamp_W, lamp_dist;
    float3 lamp_dir, lamp_n;
    float3 lamp_rad = sample_voxel_lamp(ro, N, rng, lamp_W, lamp_dir, lamp_dist, lamp_n);
    float w_lamp = dot(lamp_rad, float3(0.2126f, 0.7152f, 0.0722f)) * lamp_W;
    if (w_lamp > 0.0f) {
        w_gi += w_lamp;
        if (sirius_rand01(rng) * w_gi <= w_lamp) {
            rad_cos = lamp_rad;
            rd = lamp_dir;
            dist = lamp_dist;
            hit_n = lamp_n;
        }
    }
    float w_tot = w_di + w_gi;

    res.w_sum = w_tot;
    if (w_tot > 1e-12f && sirius_rand01(rng) * w_tot <= w_di) {
        float tp_di = max(dot(em_di, float3(0.2126f, 0.7152f, 0.0722f)), 1e-6f);
        res.dir_oct_packed    = sirius_pack_oct_u16x2(em_dir);
        res.radiance_rgb9e5   = sirius_pack_rgb9e5(em_di);
        res.target_p          = tp_di;
        res.hit_dist          = em_dist;
        res.normal_oct_packed = sirius_pack_oct_u16x2(N);
        res.m_and_flags       = 1u | (sirius_pack_oct_u8x2(em_hit_n) << 16u);
        res.weight_W          = clamp(w_tot / tp_di, 0.0f, 64.0f);
    } else {
        float tp_gi = max(dot(rad_cos, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f);
        res.dir_oct_packed    = sirius_pack_oct_u16x2(rd);
        res.radiance_rgb9e5   = sirius_pack_rgb9e5(rad_cos);
        res.target_p          = tp_gi;
        res.hit_dist          = dist;
        res.normal_oct_packed = sirius_pack_oct_u16x2(N);
        res.m_and_flags       = 1u | (sirius_pack_oct_u8x2(hit_n) << 16u);
        res.weight_W          = (tp_gi > 1e-12f) ? clamp(w_tot / tp_gi, 0.0f, 64.0f) : 0.0f;
    }
    if (!(res.weight_W >= 0.0f && res.weight_W < 1e20f)) res.weight_W = 0.0f;
    sirius_store_reservoir(rpc.bda_res_curr + idx, res);
}
