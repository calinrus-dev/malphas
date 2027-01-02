// SiriusSpecular: Half-Res Heitz (2018) GGX VNDF RT Reflections (Tier-1) / Exact Boxes and SDF (Tier-0)
// + Roughness <= 0.65 Gate + Motion-Reprojected Temporal EMA + Roughness-Adaptive 5x5 Bilateral Filter.

#include "scene_common.slang"
#include "tangent_frame.slang"

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

#include "alpha_mask.slang"
#include "emission.slang"
#include "sirius_common.slang"
#include "sdf_surface.slang"
#include "voxel_grid.slang"

[[vk::binding(4, 0)]]
[[vk::image_format("rgba16f")]]
RWTexture2D<float4> g_storage_images[];

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

struct SpecularPush128 {
    uint64_t          bda_camera;
    GpuInstanceXform* bda_instances;
    GpuInstanceMeta*  bda_inst_meta;
    uint64_t          bda_light_guides;
    uint64_t          bda_mesh_assets;
    uint64_t          bda_sdf_clipmap;
    SiriusGlobalsGPU* bda_sirius_globals;
    uint64_t          bda_aux0;
    uint64_t          bda_aux1;
    uint              vp_xy_packed;
    uint              vp_wh_packed;
    uint              half_wh_packed;
    uint              frame_index;
    uint              hiz_tex_slot;
    uint              history_tex_slot;
    uint              src_img_slot;
    uint              dst_img_slot;
    float             sun_x;
    float             sun_y;
    float             sun_z;
    uint              flags;
    uint              fb_width;
    uint              fb_height;
};

[[vk::push_constant]]
ConstantBuffer<SpecularPush128> spc;

uint pcg_spec(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float3 sanitize_spec(float3 c) {
    return sirius_sanitize_hdr(c, 64.0f);
}

// Heitz (2018) "Sampling the GGX Distribution of Visible Normals"
float3 sample_ggx_vndf(float3 V_w, float3 N_w, float alpha, float u1, float u2) {
    float3 up = (abs(N_w.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 T = normalize(cross(up, N_w));
    float3 B = cross(N_w, T);
    float3 Ve = float3(dot(V_w, T), dot(V_w, B), max(dot(V_w, N_w), 0.05f));

    float3 Vh = normalize(float3(alpha * Ve.x, alpha * Ve.y, Ve.z));
    float lensq = Vh.x * Vh.x + Vh.y * Vh.y;
    float3 T1 = (lensq > 1e-7f) ? (float3(-Vh.y, Vh.x, 0.0f) * rsqrt(lensq)) : float3(1.0f, 0.0f, 0.0f);
    float3 T2 = cross(Vh, T1);

    float r = sqrt(saturate(u1));
    float phi = 6.2831853f * u2;
    float t1 = r * cos(phi);
    float t2 = r * sin(phi);
    float s = 0.5f * (1.0f + Vh.z);
    t2 = (1.0f - s) * sqrt(max(0.0f, 1.0f - t1 * t1)) + s * t2;

    float3 Nh = t1 * T1 + t2 * T2 + sqrt(max(0.0f, 1.0f - t1 * t1 - t2 * t2)) * Vh;
    float3 Ne = normalize(float3(alpha * Nh.x, alpha * Nh.y, max(0.0f, Nh.z)));
    return normalize(T * Ne.x + B * Ne.y + N_w * Ne.z);
}

// The visible triangle of a pixel. The normals wait until the pixel is known to reflect.
struct SpecTriangle {
    GpuVertexAttr32* attrs; // null for a mesh without normals
    uint3  idx;
    float3 bary;
    float3 p, face; // face: cross product of the edges
};

bool load_spec_triangle(GpuInstanceXform xf, uint mesh_id, uint prim, float2 ndc_p, out SpecTriangle tri, out float2 uv) {
    tri = (SpecTriangle)0;
    uv = float2(0.0f, 0.0f);
    if (spc.bda_mesh_assets == 0ULL || spc.bda_camera == 0ULL) return false;
    GpuMeshAsset mesh = ((GpuMeshAsset*)spc.bda_mesh_assets)[(mesh_id < MAX_MESH_ASSETS_GPU) ? mesh_id : 0u];
    uint tb = prim * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tb + 2u >= mesh.index_count) return false;

    uint* idxs = (uint*)mesh.index_bda;
    float3* verts = (float3*)mesh.vertex_pos_bda;
    tri.idx = uint3(idxs[tb], idxs[tb + 1u], idxs[tb + 2u]);
    float3 wp0 = mul(xf.world_rel_cam, float4(verts[tri.idx.x], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(verts[tri.idx.y], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(verts[tri.idx.z], 1.0f));

    uint64_t ext_b = (spc.bda_sirius_globals != nullptr) ? spc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    tri.bary = compute_vis_bary_safe(wp0, wp1, wp2, ((CameraData*)spc.bda_camera)[0].view_proj, ext_b, ndc_p);
    tri.p = wp0 * tri.bary.x + wp1 * tri.bary.y + wp2 * tri.bary.z;
    tri.face = cross(wp1 - wp0, wp2 - wp0);
    if (mesh.vertex_attr_bda != 0ULL) {
        tri.attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        uv = tri.attrs[tri.idx.x].uv * tri.bary.x + tri.attrs[tri.idx.y].uv * tri.bary.y + tri.attrs[tri.idx.z].uv * tri.bary.z;
    }
    return true;
}

// Bounced light that the World Cache holds for a surface. False while it has no settled cell there.
bool spec_cached_light(float3 p, float3 n, out float3 light) {
    light = float3(0.0f, 0.0f, 0.0f);
    if (spc.bda_light_guides == 0ULL || spc.bda_sirius_globals == nullptr) return false;
    float bcell = max(spc.bda_sirius_globals[0].base_cell_size, 0.1f);
    uint cas = select_sirius_cascade_vis(p, spc.bda_sirius_globals[0].origin, bcell, max(spc.bda_sirius_globals[0].cascade_count, 1u));
    uint64_t key = make_spatial_guide_key_vis(p, n, bcell * float(1u << cas), cas);
    LightGuideCellVis cell;
    if (!probe_bucket_pair_vis((LightGuideBucketVis*)spc.bda_light_guides, spc.bda_sirius_globals[0].bucket_mask, key, cell)
        || (cell.count_and_age & 0xFFFFu) < 4u) return false;
    light = unpack_rgb9e5_vis(cell.radiance_rgb9e5);
    return true;
}

#ifdef USE_HW_RAY_QUERY
bool spec_sun_visible(float3 ro, float3 sun) {
    if (voxels_occlude(spc.bda_sirius_globals, ro, sun, 128.0f)) return false;
    RayDesc ray;
    ray.Origin = ro; ray.Direction = sun; ray.TMin = 0.02f; ray.TMax = 128.0f;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x01u, ray);
    commit_masked_run(q, spc.bda_inst_meta, spc.bda_mesh_assets, spc.bda_sirius_globals);
    return (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT);
}

float3 spec_emissive_nee(SiriusLightSample32* tiles, uint tile_idx, float3 P, float3 N, inout uint rng) {
    float3 rad_w, win_L;
    float win_dist;
    if (!sirius_pick_light_tile_nee4(tiles, tile_idx, P, N, false, rng, rad_w, win_L, win_dist)) {
        return float3(0.0f, 0.0f, 0.0f);
    }
    RayDesc ray;
    ray.Origin    = P + N * 0.03f;
    ray.Direction = sirius_shadow_dir(ray.Origin, P, win_L, win_dist, ray.TMax);
    ray.TMin      = 0.015f;
    if (voxels_occlude(spc.bda_sirius_globals, ray.Origin, ray.Direction, ray.TMax)) return float3(0.0f, 0.0f, 0.0f);
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE, 0x01u, ray);
    q.Proceed();
    return (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) ? float3(0.0f, 0.0f, 0.0f) : sirius_sanitize_hdr(rad_w, 48.0f);
}

float3 trace_specular_ray_rt(float3 ro, float3 rd, float3 sun, float sun_scale, bool outdoor, uint sky_mode, uint tile_idx, inout uint rng) {
    // The ray through the meshes ends at the closest voxel.
    float far_t = 64.0f;
    float3 voxel_n;
    uint voxel = voxel_grid_trace(voxel_grid_address(spc.bda_sirius_globals), ro, rd, false, far_t, voxel_n);
    RayDesc ray;
    ray.Origin = ro; ray.Direction = rd; ray.TMin = 0.02f; ray.TMax = max(far_t, 0.021f);
    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_NONE, 0x01u, ray);
    commit_masked_run(q, spc.bda_inst_meta, spc.bda_mesh_assets, spc.bda_sirius_globals);
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        float3 hp = ro + rd * q.CommittedRayT();
        uint hi = q.CommittedInstanceID();
        uint pid = q.CommittedPrimitiveIndex();
        float2 b = q.CommittedTriangleBarycentrics();
        GpuInstanceMeta hm = spc.bda_inst_meta[hi];
        GpuInstanceXform hxf = spc.bda_instances[hi];
        uint mat_id = (hm.material_id != 0u) ? hm.material_id : (hi + 1u);

        float3 hn = -rd;
        float2 huv = float2(0.0f, 0.0f);
        if (spc.bda_mesh_assets != 0ULL) {
            uint mid = (hm.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? hm.mesh_asset_id : 0u;
            GpuMeshAsset mesh = ((GpuMeshAsset*)spc.bda_mesh_assets)[mid];
            uint tb = pid * 3u;
            if (mesh.index_bda != 0ULL && mesh.vertex_attr_bda != 0ULL && tb + 2u < mesh.index_count) {
                uint* idxs = (uint*)mesh.index_bda;
                GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
                float b0 = 1.0f - b.x - b.y;
                float hand;
                float3 ln = attrs[idxs[tb]].normal * b0 + attrs[idxs[tb + 1u]].normal * b.x + attrs[idxs[tb + 2u]].normal * b.y;
                ln = sirius_front_normal(ln, (float3*)mesh.vertex_pos_bda, idxs[tb], idxs[tb + 1u], idxs[tb + 2u]);
                hn = frame_normal(hxf.world_rel_cam, ln, hand);
                huv = attrs[idxs[tb]].uv * b0 + attrs[idxs[tb + 1u]].uv * b.x + attrs[idxs[tb + 2u]].uv * b.y;
            }
        }
        SiriusSurfaceHit hit_s = sirius_load_secondary_surface(
            spc.bda_sirius_globals, hm.entity_id, mat_id, huv, 1.0f, 0.0f
        );
        float3 resolved_n;
        if (!sirius_resolve_hit_normal(hn, rd, hit_s.mat_flags, resolved_n)) {
            return float3(0.0f, 0.0f, 0.0f);
        }
        hn = resolved_n;
        float nds = max(dot(hn, sun), 0.0f);
        float svis = (nds > 0.02f) ? (spec_sun_visible(hp + hn * 0.03f, sun) ? 1.0f : 0.0f) : 0.0f;
        float3 cache_rad;
        bool has_cache = spec_cached_light(hp, hn, cache_rad);
        // Only run noisy per-ray Light Tile NEE on uncached hits; converged World Cache cells already carry emissive irradiance.
        float3 em_nee = float3(0.0f, 0.0f, 0.0f);
        if (!has_cache && spc.bda_aux0 != 0ULL) {
            em_nee = spec_emissive_nee((SiriusLightSample32*)spc.bda_aux0, tile_idx, hp, hn, rng);
        }
        float3 safe_alb = min(hit_s.albedo, float3(0.95f, 0.95f, 0.95f));
        return hit_s.emissive + safe_alb * (SUN_RADIANCE * sun_scale * (nds * svis * (1.0f / PI)) + em_nee + cache_rad);
    }
    if (voxel != VOXEL_NONE) {
        if (dot(voxel_n, rd) > 0.0f) return float3(0.0f, 0.0f, 0.0f); // the back of a cube that holds the origin
        float3 p = ro + rd * far_t, light;
        GpuMaterial32 mat = voxel_instance_material(spc.bda_inst_meta[voxel]);
        if (!spec_cached_light(p, voxel_n, light) && spc.bda_aux0 != 0ULL) {
            light = spec_emissive_nee((SiriusLightSample32*)spc.bda_aux0, tile_idx, p, voxel_n, rng);
        }
        float nds = dot(voxel_n, sun);
        if (nds > 0.02f && spec_sun_visible(p + voxel_n * 0.03f, sun)) light += SUN_RADIANCE * sun_scale * (nds * (1.0f / PI));
        return mat.emissive + mat.albedo * light;
    }
    return sirius_eval_miss_radiance(rd, sun, sun_scale, outdoor, sky_mode, spc.bda_sirius_globals, true);
}
#else
// Light of a surface that the camera also sees, from the last frame.
bool spec_on_screen(float3 p, float3 n, FrameExt320* ext, float vp_x, float vp_y, float vp_w, float vp_h, out float3 light) {
    light = float3(0.0f, 0.0f, 0.0f);
    // Separate guards keep Lavapipe SIMD lanes from loading ext[0] when history is off.
    if ((spc.flags & 4u) == 0u) return false;
    if (ext == nullptr) return false;
    // Read every field here: Lavapipe also runs a later read when each lane has returned, and ext is then null.
    uint64_t gbuf_curr = ext[0].bda_half_gbuf_curr, gbuf_prev = ext[0].bda_half_gbuf_prev;
    uint hdr_slot = spc.history_tex_slot, motion_slot = ext[0].motion_tex_slot;
    if (hdr_slot >= 4096u || gbuf_curr == 0ULL || gbuf_prev == 0ULL) return false;
    CameraData* cam = (CameraData*)spc.bda_camera;
    float4 clip = mul(cam[0].view_proj, float4(p, 1.0f));
    if (clip.w <= 1e-4f || clip.z < 0.0f || clip.z > clip.w || any(abs(clip.xy) >= clip.w)) return false;
    float2 uv = clip.xy / clip.w * 0.5f + 0.5f;
    uint hw = spc.half_wh_packed & 0xFFFFu, hh = spc.half_wh_packed >> 16u;
    uint2 at = min(uint2(uv * float2(vp_w, vp_h) * 0.5f), uint2(hw, hh) - 1u);
    float3 seen_n;
    float seen_z, z = length(p - cam[0].cam_local_m);
    if (!unpack_half_gbuf_u32(((uint*)gbuf_curr)[at.y * hw + at.x], seen_n, seen_z)) return false;
    if (dot(seen_n, n) < 0.9f || abs(seen_z - z) > 0.03f * z) return false;
    float2 fb_inv = 1.0f / float2(max(float(spc.fb_width), 1.0f), max(float(spc.fb_height), 1.0f));
    float2 prev_uv = uv;
    if (motion_slot < 4096u) {
        float2 fb_uv = (float2(vp_x, vp_y) + uv * float2(vp_w, vp_h)) * fb_inv;
        float2 vel = g_bindless_textures[NonUniformResourceIndex(motion_slot)]
            .SampleLevel(g_bindless_samplers[2], saturate(fb_uv), 0.0f).rg;
        prev_uv = uv - vel;
        if (!(prev_uv.x >= 0.0f && prev_uv.x < 1.0f && prev_uv.y >= 0.0f && prev_uv.y < 1.0f)) return false;
    }
    uint2 prev_at = min(uint2(prev_uv * float2(vp_w, vp_h) * 0.5f), uint2(hw, hh) - 1u);
    float3 prev_n;
    float prev_z;
    if (!unpack_half_gbuf_u32(((uint*)gbuf_prev)[prev_at.y * hw + prev_at.x], prev_n, prev_z)) return false;
    if (dot(prev_n, n) < 0.9f || abs(prev_z - z) > 0.10f * max(z, 0.1f)) return false;
    float2 suv = (float2(vp_x, vp_y) + prev_uv * float2(vp_w, vp_h)) * fb_inv;
    light = g_bindless_textures[NonUniformResourceIndex(hdr_slot)].SampleLevel(g_bindless_samplers[0], suv, 0.0f).rgb;
    return true;
}

float3 trace_specular_sdf(
    uint inst, float3 P, float3 N, float3 rd, float3 sun, float sun_scale, bool outdoor, uint sky_mode, FrameExt320* ext, float vp_x, float vp_y, float vp_w, float vp_h
) {
    // Light of the surface that the ray meets: as the camera sees it or, off the screen, as the World Cache holds it.
    SdfScene scene = sdf_scene(spc.bda_sdf_clipmap, spc.bda_instances, spc.bda_inst_meta, spc.bda_mesh_assets, spc.bda_sirius_globals);
    float3 ro = P;
    if (spc.bda_sdf_clipmap != 0ULL) ro = scene_origin(scene, inst, P, N);
    // The ray through the meshes ends at the closest voxel.
    float far_t = 64.0f, t = 0.0f;
    float3 voxel_n, raw_n = -rd;
    uint voxel = voxel_grid_trace(voxel_grid_address(spc.bda_sirius_globals), ro, rd, false, far_t, voxel_n), slot = BVH_NONE;
    bool met = false;
    if (spc.bda_sdf_clipmap != 0ULL) {
        if (((SdfClipmapHeader64*)spc.bda_sdf_clipmap)[0].flags != 0u) met = scene_trace(scene, ro, rd, far_t, t, slot, raw_n);
    }
    if (met || voxel != VOXEL_NONE) {
        float3 p, n, up, albedo, emissive, light;
        if (met) {
            SiriusSurfaceHit surface = sdf_surface(scene, ro, rd, t, slot, spc.bda_sirius_globals, p, raw_n);
            if (!sirius_resolve_hit_normal(raw_n, rd, surface.mat_flags, n)) return float3(0.0f, 0.0f, 0.0f);
            albedo = surface.albedo;
            emissive = surface.emissive;
            up = scene_origin(scene, slot, p, n);
        } else {
            n = voxel_n;
            if (dot(n, rd) > 0.0f) return float3(0.0f, 0.0f, 0.0f); // the back of a cube that holds the origin
            // llvmpipe may run this load in lanes without a voxel, so they read row 0.
            GpuMaterial32 mat = voxel_instance_material(spc.bda_inst_meta[(voxel != VOXEL_NONE) ? voxel : 0u]);
            albedo = mat.albedo;
            emissive = mat.emissive;
            p = ro + rd * far_t;
            up = p + n * 0.02f;
        }
        if ((spc.flags & 4u) != 0u && ext != nullptr) {
            if (ext[0].bda_half_gbuf_curr != 0ULL && ext[0].bda_half_gbuf_prev != 0ULL) {
                float3 seen;
                if (spec_on_screen(p, n, ext, vp_x, vp_y, vp_w, vp_h, seen)) return seen;
            }
        }
        spec_cached_light(p, n, light);
        float nds = max(dot(n, sun), 0.0f);
        if (nds > 0.02f && !voxels_occlude(spc.bda_sirius_globals, up, sun, 64.0f) && scene_visible(scene, up, sun, 64.0f)) {
            light += SUN_RADIANCE * sun_scale * (nds * (1.0f / PI));
        }
        return emissive + albedo * light;
    }
    return sirius_eval_miss_radiance(rd, sun, sun_scale, outdoor, sky_mode, spc.bda_sirius_globals, true);
}
#endif

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_specular_trace(uint3 tid : SV_DispatchThreadID) {
    uint hw = spc.half_wh_packed & 0xFFFFu;
    uint hh = spc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || spc.dst_img_slot >= 64u) return;

    uint vp_x = spc.vp_xy_packed & 0xFFFFu;
    uint vp_y = spc.vp_xy_packed >> 16u;
    uint vp_w = max(spc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(spc.vp_wh_packed >> 16u, 1u);
    int2 fpx = int2(int(vp_x + min(tid.x * 2u, vp_w - 1u)), int(vp_y + min(tid.y * 2u, vp_h - 1u)));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));

    if (vis.x == 0u || (vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
        spc.bda_instances == nullptr || spc.bda_inst_meta == nullptr || spc.bda_camera == 0ULL) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    uint inst_idx;
    if (!visibility_slot(spc.bda_sirius_globals, spc.bda_inst_meta, vis.x, inst_idx)) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
    SpecTriangle tri;
    float2 suv;
    GpuInstanceXform xf = spc.bda_instances[inst_idx];
    GpuInstanceMeta meta = spc.bda_inst_meta[inst_idx];
    if (!load_spec_triangle(xf, meta.mesh_asset_id,
                            vis.y & 0x003FFFFFu, vp_uv * 2.0f - 1.0f, tri, suv)) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    SurfaceOverride surface = load_surface(spc.bda_sirius_globals, vis.x);
    suv *= surface_uv_scale(surface);
    // Load material roughness & normal map to enforce roughness <= 0.65 gate
    uint material_id = (vis.y >> 22u) & 0x3FFu;
    if (material_id == 0u) material_id = vis.x & VIS_ENTITY_ID_MASK;
    float roughness = 0.5f;
    bool mapped = false;
    float2 nxy = float2(0.0f, 0.0f);
    bool has_g = (spc.bda_sirius_globals != nullptr);
    if ((meta.flags & INSTANCE_VOXEL_ARGB) != 0u) {
        roughness = voxel_instance_material(meta).roughness; // the visibility buffer holds no material for a voxel
    } else if (has_g && spc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(spc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        GpuMaterial32 mat = ((GpuMaterial32*)spc.bda_sirius_globals[0].bda_materials)[midx];
        roughness = clamp(mat.roughness, 0.04f, 0.98f);
        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(spc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
        GpuMaterialTexInfo16 ti = tinfos[midx];
        if ((ti.flags & 2u) != 0u && (ti.nrm_arm_slot & ~TEX_SLOT_RAW) < 4096u) {
            float4 na = g_bindless_textures[NonUniformResourceIndex(ti.nrm_arm_slot & ~TEX_SLOT_RAW)]
                .SampleLevel(g_bindless_samplers[1], suv * ti.uv_scale, 0.5f);
            nxy = na.rg * 2.0f - 1.0f;
            mapped = true;
            roughness = clamp(na.b, 0.04f, 0.98f);
            scale_surface(ti.nrm_arm_slot, na.ba, surface);
        }
    }

    roughness = surface_roughness(surface, roughness);
    if (roughness > 0.65f) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    float3 P = tri.p, N_geom, T;
    float bsign;
    if (tri.attrs != nullptr) {
        interpolate_frame(xf.world_rel_cam, tri.attrs[tri.idx.x], tri.attrs[tri.idx.y], tri.attrs[tri.idx.z], tri.bary, N_geom, T, bsign);
    } else {
        float l2 = dot(tri.face, tri.face);
        N_geom = (l2 > 1e-30f) ? tri.face * rsqrt(l2) : float3(0.0f, 1.0f, 0.0f);
        T = float3(1.0f, 0.0f, 0.0f);
        bsign = 1.0f;
    }
    float3 N = N_geom;
    if (mapped) {
        N = normalize(T * nxy.x + cross(N_geom, T) * bsign * nxy.y + N_geom * sqrt(max(1.0f - dot(nxy, nxy), 0.01f)));
    }

    float3 cam_pos = ((CameraData*)spc.bda_camera)[0].cam_local_m;
    float  curr_z  = max(length(P - cam_pos), 0.01f);
    float3 V = normalize(cam_pos - P);
    N = sirius_bend_grazing_normal(N, V);
    uint h = pcg_spec((tid.y * hw + tid.x) ^ (spc.frame_index * 747796405u + 53u));
    float u1 = float(h & 0x00FFFFFFu) * (1.0f / 16777216.0f);
    float u2 = float(pcg_spec(h) & 0x00FFFFFFu) * (1.0f / 16777216.0f);

    float alpha = clamp(roughness * roughness, 0.002f, 0.36f);
    float3 H = sample_ggx_vndf(V, N, alpha, u1 * 0.85f, u2);
    float3 R = reflect(-V, H);
    if (dot(R, N_geom) <= 0.01f) R = reflect(-V, N_geom);

    uint sflags = has_g ? spc.bda_sirius_globals[0].flags : 0u;
    bool outdoor = (sflags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u;
    GpuLightEnvHeader32 lh = load_light_environment(spc.bda_camera);
    float3 sun = normalize(float3(spc.sun_x, spc.sun_y, spc.sun_z));

    uint64_t ext_bda = has_g ? spc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    float3 ro = P + N_geom * (0.025f + 0.001f * curr_z);

#ifdef USE_HW_RAY_QUERY
    uint spec_rng = pcg_spec(h ^ 0x9E3779B9u);
    uint spec_tile = (tid.x >> 3u) * 1973u ^ (tid.y >> 3u) * 9277u ^ (spc.frame_index * 26699u);
    float3 refl = sanitize_spec(trace_specular_ray_rt(ro, R, sun, lh.sun_intensity, outdoor, lh.sky_mode, spec_tile, spec_rng));
#else
    float3 refl = sanitize_spec(trace_specular_sdf(inst_idx, ro, N_geom, R, sun, lh.sun_intensity, outdoor, lh.sky_mode, ext, float(vp_x), float(vp_y), float(vp_w), float(vp_h)));
#endif

    // Temporal EMA reprojection against spec_img[0] (prior frame denoised output)
    if ((spc.flags & 4u) != 0u && spc.src_img_slot < 64u && ext_bda != 0ULL) {
        int2 prev_hp = int2(int(tid.x), int(tid.y));
        bool valid_prev = true;
        if (ext[0].motion_tex_slot < 4096u) {
            float2 fb_uv = (float2(fpx) + 0.5f) / float2(max(float(spc.fb_width), 1.0f), max(float(spc.fb_height), 1.0f));
            float2 vel = g_bindless_textures[NonUniformResourceIndex(ext[0].motion_tex_slot)]
                .SampleLevel(g_bindless_samplers[2], saturate(fb_uv), 0.0f).rg;
            float2 prev_uv = vp_uv - vel;
            if (prev_uv.x < 0.0f || prev_uv.x >= 1.0f || prev_uv.y < 0.0f || prev_uv.y >= 1.0f) valid_prev = false;
            else prev_hp = clamp(int2(int(prev_uv.x * float(vp_w) * 0.5f), int(prev_uv.y * float(vp_h) * 0.5f)),
                                 int2(0, 0), int2(int(hw) - 1, int(hh) - 1));
        }
        if (valid_prev && ext[0].bda_half_gbuf_prev != 0ULL) {
            float3 pn; float pz;
            uint* prev_gb = (uint*)ext[0].bda_half_gbuf_prev;
            if (!unpack_half_gbuf_u32(prev_gb[uint(prev_hp.y) * hw + uint(prev_hp.x)], pn, pz) ||
                dot(pn, N_geom) < 0.88f || abs(pz - curr_z) / max(curr_z, 0.1f) > 0.10f) {
                valid_prev = false;
            }
        }
        if (valid_prev) {
            float4 prev_s = g_storage_images[NonUniformResourceIndex(spc.src_img_slot)][prev_hp];
            if (prev_s.a > 0.01f) {
                float blend = lerp(0.24f, 0.09f, saturate(roughness / 0.65f));
                refl = lerp(sanitize_spec(prev_s.rgb), refl, blend);
            }
        }
    }

    // Store (1.0 - roughness) in alpha > 0 so bilateral denoiser adapts kernel width to roughness!
    g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(refl, max(1.0f - roughness, 0.05f));
}

// The group's 8x8 pixels and a border of two, decoded once instead of once per neighbour.
groupshared float4 tile_spec[144]; // zero alpha for none
groupshared float4 tile_gbuf[144]; // normal and depth, zero depth for none
groupshared uint   tile_live;

// Roughness-adaptive 5x5 bilateral reflection denoiser (sharp mirrors, smooth glossy lobes)
[shader("compute")]
[numthreads(8, 8, 1)]
void cs_specular_denoise(uint3 tid : SV_DispatchThreadID, uint3 lane : SV_GroupThreadID, uint3 group : SV_GroupID, uint gi : SV_GroupIndex) {
    uint hw = spc.half_wh_packed & 0xFFFFu;
    uint hh = spc.half_wh_packed >> 16u;
    if (hw == 0u || hh == 0u || spc.src_img_slot >= 64u || spc.dst_img_slot >= 64u) return;

    // Most of the screen reflects nothing. A group without a reflection reads only its own pixels.
    if (gi == 0u) tile_live = 0u;
    GroupMemoryBarrierWithGroupSync();
    bool inside = tid.x < hw && tid.y < hh;
    if (inside) {
        if (g_storage_images[NonUniformResourceIndex(spc.src_img_slot)][int2(tid.xy)].a > 0.01f) InterlockedOr(tile_live, 1u);
    }
    GroupMemoryBarrierWithGroupSync();
    if (tile_live == 0u) {
        if (inside) g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    uint64_t gb_bda = 0ULL;
    if (spc.bda_sirius_globals != nullptr) {
        FrameExt320* ext = (FrameExt320*)spc.bda_sirius_globals[0].bda_radiance_staging;
        if (ext != nullptr) gb_bda = ext[0].bda_half_gbuf_curr;
    }
    int2 first = int2(group.xy * 8u) - 2;
    for (uint k = gi; k < 144u; k += 64u) {
        int2 px = clamp(first + int2(int(k % 12u), int(k / 12u)), int2(0, 0), int2(int(hw) - 1, int(hh) - 1));
        float4 c = g_storage_images[NonUniformResourceIndex(spc.src_img_slot)][px];
        float3 n = float3(0.0f, 1.0f, 0.0f);
        float  z = 0.0f;
        if (c.a > 0.01f) {
            c.rgb = sanitize_spec(c.rgb);
            if (gb_bda != 0ULL) {
                if (!unpack_half_gbuf_u32(((uint*)gb_bda)[uint(px.y) * hw + uint(px.x)], n, z)) z = 0.0f;
            }
        } else {
            c = float4(0.0f, 0.0f, 0.0f, 0.0f);
        }
        tile_spec[k] = c;
        tile_gbuf[k] = float4(n, z);
    }
    GroupMemoryBarrierWithGroupSync();
    if (!inside) return;

    uint at = (lane.y + 2u) * 12u + lane.x + 2u;
    float4 cv = tile_spec[at];
    float rough = saturate(1.0f - cv.a);
    // Pure mirrors (roughness < 0.07) bypass spatial blur to preserve razor-sharp mirror reflections
    if (cv.a <= 0.01f || rough < 0.07f) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = cv;
        return;
    }

    float4 cg = tile_gbuf[at];
    int rad = (rough > 0.28f) ? 2 : 1;
    float  c_lum = dot(cv.rgb, float3(0.2126f, 0.7152f, 0.0722f));
    float  inv_z = 1.0f / (0.08f * cg.w + 0.04f);
    float  inv_l = 1.0f / (max(c_lum * 0.8f, 0.15f) + rough * 1.5f);
    float  inv_k = 1.0f / (0.8f + rough * 6.0f);
    float3 sum_rgb = cv.rgb;
    float  sum_w   = 1.0f;

    for (int dy = -rad; dy <= rad; ++dy) {
        for (int dx = -rad; dx <= rad; ++dx) {
            if (dx == 0 && dy == 0) continue;
            uint n = uint(int(at) + dy * 12 + dx);
            float4 tv = tile_spec[n];
            if (tv.a <= 0.01f) continue;
            float e = 0.0f; // the weight is exp2(-e); 1.4427 is log2 of e
            if (cg.w > 0.0f) {
                float4 tg = tile_gbuf[n];
                if (tg.w <= 0.0f) continue;
                e = min(abs(cg.w - tg.w) * inv_z, 16.0f) * 1.44269504f - 48.0f * log2(max(dot(cg.xyz, tg.xyz), 1e-6f));
            }
            float t_lum = dot(tv.rgb, float3(0.2126f, 0.7152f, 0.0722f));
            float w = exp2(-(e + 1.44269504f * (min(abs(c_lum - t_lum) * inv_l, 16.0f) + abs(cv.a - tv.a) * 8.0f + float(dx * dx + dy * dy) * inv_k)));
            sum_rgb += tv.rgb * w;
            sum_w   += w;
        }
    }

    g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(sum_rgb / sum_w, cv.a);
}
