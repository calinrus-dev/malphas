// Fullscreen Visibility Buffer Resolve (Barycentric GGX PBR + Hardware RT ALPHA_MASK Shadows + Sirius RCPG GI + 0.00ms Picking).

#include "scene_common.slang"
#include "tangent_frame.slang"

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

#include "alpha_mask.slang"
#include "emission.slang"
#include "half_res_lighting.slang"
#ifdef VOXEL_SHADOWS // a variant of its own, because more code in the others makes the driver spill
#include "voxel_grid.slang"
#endif

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

float4 sample_bindless_pbr(uint slot, float2 uv, float2 ddx_uv, float2 ddy_uv) {
    return g_bindless_textures[NonUniformResourceIndex(slot)]
        .SampleGrad(g_bindless_samplers[1], uv, ddx_uv, ddy_uv);
}

// Frame constants. The vertex shader reads them once instead of every pixel.
struct ResolveVSOut {
    float4 sv_pos : SV_Position;
    nointerpolation float4 clip_x : FRAME0;  // rows of the view projection
    nointerpolation float4 clip_y : FRAME1;
    nointerpolation float4 clip_w : FRAME2;
    nointerpolation float4 grid   : FRAME3;  // Sirius origin, base cell
    nointerpolation float4 view   : FRAME4;  // viewport origin, size
    nointerpolation float4 eye    : FRAME5;  // camera, ambient scale
    nointerpolation float4 sun    : FRAME6;  // unit direction, intensity
    nointerpolation uint4  mats   : FRAME7;  // address, count, HDR output
    nointerpolation uint4  slots  : FRAME8;  // GI, reflections, environment, its mips
    nointerpolation uint4  sky    : FRAME9;  // mode, Sirius flags, cascades, fog density
    nointerpolation uint   lights : FRAME10; // count
};

[shader("vertex")]
ResolveVSOut vs_resolve(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    ResolveVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);

    o.clip_x = o.clip_y = o.clip_w = float4(0.0f);
    o.eye = float4(0.0f, 2.5f, 6.5f, 1.0f);
    if (pc.bda_camera != nullptr) {
        float4x4 vp = pc.bda_camera->view_proj;
        o.clip_x = vp[0]; o.clip_y = vp[1]; o.clip_w = vp[3];
        o.eye.xyz = pc.bda_camera->cam_local_m;
    }
    GpuLightEnvHeader32 lh = load_light_environment(uint64_t(pc.bda_camera));
    if ((lh.flags & ENV_FLAG_AMBIENT) != 0u && lh.ambient_intensity >= 0.0f) o.eye.w = lh.ambient_intensity;
    o.sun   = float4(normalize(pc.sun_dir), lh.sun_intensity);
    o.sky   = uint4(lh.sky_mode, 0u, 4u, asuint(lh.fog_density));
    o.grid  = float4(0.0f, 0.0f, 0.0f, 0.45f);
    o.view  = float4(0.0f, 0.0f, max(float(pc.fb_width), 1.0f), max(float(pc.fb_height), 1.0f));
    o.mats  = uint4(0u, 0u, 1u, 0u);
    o.slots = uint4(0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0u);
    o.lights = lh.light_count;
    if (pc.bda_sirius_globals != nullptr) {
        SiriusGlobalsGPU g = pc.bda_sirius_globals[0];
        o.grid.xyz = g.origin;
        if (g.base_cell_size > 1e-4f) o.grid.w = g.base_cell_size;
        o.sky.y = g.flags;
        if (g.cascade_count > 0u) o.sky.z = g.cascade_count;
        o.view.xy = float2(uint2(g.pad.y, g.pad.y >> 16u) & 0xFFFFu);
        uint2 size = uint2(g.pad.z, g.pad.z >> 16u) & 0xFFFFu;
        if (size.x > 0u) o.view.z = float(size.x);
        if (size.y > 0u) o.view.w = float(size.y);
        o.mats.xyz = uint3(uint(g.bda_materials), uint(g.bda_materials >> 32u), max(g.pad.x, 1u));
        if (pc.sirius_guiding_enabled != 0u) o.slots.x = g.staging_count;
        if (g.bda_radiance_staging != 0ULL) {
            FrameExt320* ext = (FrameExt320*)g.bda_radiance_staging;
            o.mats.w = ext[0].hdr_tex_slot < 4096u ? 1u : 0u;
            o.slots.y = ext[0].spec_tex_slot;
            if (ext[0].pad.x < 4096u && ext[0].pad.y > 0u) o.slots.zw = ext[0].pad;
        }
    }
    return o;
}

GpuMaterial32 load_pbr_material(uint64_t materials, uint material_index, uint material_id) {
    if (materials != 0ULL) return loadAligned<16>((GpuMaterial32*)materials + material_index);
    GpuMaterial32 fallback;
    uint idx = material_id % 6u;
    fallback.albedo = (idx == 1u) ? float3(0.42f, 0.62f, 0.92f)
        : (idx == 2u) ? float3(0.94f, 0.52f, 0.24f)
        : (idx == 3u) ? float3(0.18f, 0.80f, 0.58f)
        : (idx == 4u) ? float3(0.76f, 0.77f, 0.80f)
        : (idx == 5u) ? float3(0.88f, 0.14f, 0.11f)
        : float3(0.72f, 0.74f, 0.78f);
    fallback.roughness = (idx == 4u || idx == 5u) ? 0.78f : 0.28f;
    fallback.emissive  = float3(0.0f, 0.0f, 0.0f);
    fallback.metallic  = (idx == 1u) ? 0.75f : (idx == 2u ? 0.55f : 0.05f);
    return fallback;
}

float3 gizmo_axis_color(uint entity_id, uint material_id) {
    uint handle = entity_id & VIS_ENTITY_ID_MASK;
    uint axis = (material_id > 0u) ? (material_id & 3u) : (handle & 3u);
    if (axis == 1u) return float3(0.95f, 0.26f, 0.26f);
    if (axis == 2u) return float3(0.22f, 0.86f, 0.42f);
    if (axis == 3u) return float3(0.26f, 0.56f, 0.98f);
    return float3(0.98f, 0.82f, 0.22f);
}

bool resolve_instance_full(
    uint entity_id,
    out uint out_inst_idx,
    out GpuInstanceXform out_xf,
    out GpuInstanceMeta out_meta
) {
    out_inst_idx = 0u;
    out_xf = (GpuInstanceXform)0;
    out_meta = (GpuInstanceMeta)0;
    if (pc.bda_instances == nullptr ||
        !visibility_slot(pc.bda_sirius_globals, pc.bda_inst_meta, entity_id, out_inst_idx)) return false;
    out_xf = loadAligned<16>(pc.bda_instances + out_inst_idx);
    out_meta = loadAligned<16>(pc.bda_inst_meta + out_inst_idx);
    return true;
}

// Perspective-correct Visibility Buffer barycentric surface reconstruction + analytic UV gradients
void reconstruct_barycentric_surface(
    GpuInstanceXform xf,
    GpuInstanceMeta  meta,
    uint             prim_id,
    float2           ndc_p,
    float2           inv_vp_size,
    float4           clip_x,
    float4           clip_y,
    float4           clip_w,
    out float3       out_world_p,
    out float3       out_world_n,
    out float3       out_world_t,
    out float        out_bitan_sign,
    out float2       out_uv,
    out float2       out_duv_dx,
    out float2       out_duv_dy
) {
    out_world_p    = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_world_n    = float3(0.0f, 1.0f, 0.0f);
    out_world_t    = float3(1.0f, 0.0f, 0.0f);
    out_bitan_sign = 1.0f;
    out_uv         = float2(0.0f, 0.0f);
    out_duv_dx     = float2(0.002f, 0.0f);
    out_duv_dy     = float2(0.0f, 0.002f);

    if (pc.bda_mesh_assets == nullptr || pc.bda_camera == nullptr) return;
    uint mesh_id = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mesh_id];
    uint tri_base = prim_id * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tri_base + 2u >= mesh.index_count) return;

    uint*   indices   = (uint*)mesh.index_bda;
    float3* positions = (float3*)mesh.vertex_pos_bda;
    uint3 tri = *(uint3*)(indices + tri_base);

    float3 wp0 = mul(xf.world_rel_cam, float4(positions[tri.x], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(positions[tri.y], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(positions[tri.z], 1.0f));

    float3x4 clip = float3x4(clip_x, clip_y, clip_w);
    float3 c0 = mul(clip, float4(wp0, 1.0f));  // x, y, w
    float3 c1 = mul(clip, float4(wp1, 1.0f));
    float3 c2 = mul(clip, float4(wp2, 1.0f));

    float3 b = float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
    float2 dl1 = float2(0.0f, 0.0f);
    float2 dl2 = float2(0.0f, 0.0f);
    float inv_w0 = 1.0f, inv_w1 = 1.0f, inv_w2 = 1.0f;
    float inv_psum = 0.0f;
    if (c0.z > 0.01f && c1.z > 0.01f && c2.z > 0.01f) {
        inv_w0 = 1.0f / c0.z; inv_w1 = 1.0f / c1.z; inv_w2 = 1.0f / c2.z;
        float2 s0 = c0.xy * inv_w0, s1 = c1.xy * inv_w1, s2 = c2.xy * inv_w2;
        float2 e1 = s1 - s0, e2 = s2 - s0, ep = ndc_p - s0;
        float det = e1.x * e2.y - e1.y * e2.x;
        if (abs(det) > 1e-12f) {
            float inv_det = 1.0f / det;
            float l1 = (ep.x * e2.y - ep.y * e2.x) * inv_det;
            float l2 = (e1.x * ep.y - e1.y * ep.x) * inv_det;
            float l0 = clamp(1.0f - l1 - l2, -0.25f, 1.25f);
            l1 = clamp(l1, -0.25f, 1.25f);
            l2 = clamp(l2, -0.25f, 1.25f);
            float pw0 = l0 * inv_w0, pw1 = l1 * inv_w1, pw2 = l2 * inv_w2;
            float psum = pw0 + pw1 + pw2;
            if (abs(psum) > 1e-8f) {
                inv_psum = 1.0f / psum;
                b = float3(pw0, pw1, pw2) * inv_psum;
            }
            float2 ndc_step = 2.0f * inv_vp_size;
            dl1 = float2( e2.y * inv_det * ndc_step.x, -e2.x * inv_det * ndc_step.y);
            dl2 = float2(-e1.y * inv_det * ndc_step.x,  e1.x * inv_det * ndc_step.y);
        }
    } else {
        uint64_t ext_b = (pc.bda_sirius_globals != nullptr) ? pc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
        b = compute_vis_bary_safe(wp0, wp1, wp2, pc.bda_camera->view_proj, ext_b, ndc_p);
    }

    out_world_p = wp0 * b.x + wp1 * b.y + wp2 * b.z;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        GpuVertexAttr32 a0 = loadAligned<16>(attrs + tri.x);
        GpuVertexAttr32 a1 = loadAligned<16>(attrs + tri.y);
        GpuVertexAttr32 a2 = loadAligned<16>(attrs + tri.z);
        interpolate_frame(xf.world_rel_cam, a0, a1, a2, b, out_world_n, out_world_t, out_bitan_sign);
        out_uv = a0.uv * b.x + a1.uv * b.y + a2.uv * b.z;
        if (inv_psum > 0.0f) {
            float2 q0 = (a0.uv - out_uv) * inv_w0;
            float2 q1 = (a1.uv - out_uv) * inv_w1 - q0;
            float2 q2 = (a2.uv - out_uv) * inv_w2 - q0;
            out_duv_dx = clamp((q1 * dl1.x + q2 * dl2.x) * inv_psum, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
            out_duv_dy = clamp((q1 * dl1.y + q2 * dl2.y) * inv_psum, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
        } else {
            float2 d1 = a1.uv - a0.uv;
            float2 d2 = a2.uv - a0.uv;
            out_duv_dx = clamp(d1 * dl1.x + d2 * dl2.x, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
            out_duv_dy = clamp(d1 * dl1.y + d2 * dl2.y, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
        }
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float fl2 = dot(fn, fn);
        out_world_n = (fl2 > 1e-30f) ? (fn * rsqrt(fl2)) : float3(0.0f, 1.0f, 0.0f);
    }
}

// Shadow occlusion test: Tier 1 hardware VK_KHR_ray_query with leaf-accurate ALPHA_MASK cutout. Without ray query only
// voxels stop a local light.
bool test_shadow_ray(float3 ro, float3 rd, float t_max_ray, uint ignore_inst, uint inst_cap) {
#ifdef VOXEL_SHADOWS
    if (voxels_occlude(pc.bda_sirius_globals, ro, rd, t_max_ray)) return true;
#endif
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.012f;
    ray.TMax      = t_max_ray;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x01u, ray);
    commit_masked_hits(q, pc.bda_inst_meta, uint64_t(pc.bda_mesh_assets), pc.bda_sirius_globals);
    return (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT);
#else
    (void)ro; (void)rd; (void)t_max_ray; (void)ignore_inst; (void)inst_cap;
    return false;
#endif
}

// Finds the cell of a key that holds samples. cell counts cells from the start of the table.
// Reads the four keys of a bucket together, because a chain of early exits waits for each load.
bool find_guide_cell(
    LightGuideBucketVis* table, uint bucket_mask, uint64_t key, out uint radiance, out uint cell
) {
    radiance = 0u; cell = 0u;
    uint2 bp = sirius_hash_bucket_pair_vis(key, bucket_mask);
    [unroll] for (uint i = 0u; i < 2u; ++i) {
        uint b = bp[i];
        bool4 hit = bool4(table[b].slots[0].key == key, table[b].slots[1].key == key,
                          table[b].slots[2].key == key, table[b].slots[3].key == key);
        if (any(hit)) {
            uint slot = hit.x ? 0u : hit.y ? 1u : hit.z ? 2u : 3u;
            uint count = table[b].slots[slot].count_and_age & 0xFFFFu;
            radiance = table[b].slots[slot].radiance_rgb9e5;
            cell = b * 4u + slot;
            return count != 0u;
        }
    }
    return false;
}

// Continuous C1 trilinear spatial + adaptive bilinear normal Sirius GI lookup
// The overlay alone wants the lobe. Its code would slow the probe loop of every other pixel.
bool sample_sirius_gi_smooth<let want_lobe : bool>(
    LightGuideBucketVis* table, uint bucket_mask, float3 P, float3 N,
    float3 origin, float base_cell, uint cascade_cnt,
    out float3 out_irrad, out float out_norm_lobe
) {
    out_irrad = float3(0.0f, 0.0f, 0.0f); out_norm_lobe = 0.5f;

    uint base_c = select_sirius_cascade_vis(P, origin, base_cell, cascade_cnt);
    float csz = base_cell * float(1u << base_c);
    float inv_c = 1.0f / max(csz, 1e-4f);

    float3 fp = P * inv_c - 0.5f;
    int3 p0 = int3(floor_i32_18b_vis(fp.x), floor_i32_18b_vis(fp.y), floor_i32_18b_vis(fp.z));
    float3 pw = saturate(fp - float3(p0));

    // A normal near an axis takes one bin at full weight. Others blend four.
    int2 n0;
    float2 nw = float2(0.0f, 0.0f);
    if (max(abs(N.x), max(abs(N.y), abs(N.z))) < 0.96f) {
        float2 ngb = clarberg_encode_vis(N) * 8.0f - 0.5f;
        n0 = clamp(int2(floor(ngb)), int2(0, 0), int2(7, 7));
        nw = saturate(ngb - float2(n0));
    } else {
        n0 = int2(guide_normal_bins_vis(N));
    }
    int2 n1 = min(n0 + int2(1, 1), int2(7, 7));

    // Bit 4 * corner + bin marks a probe with enough weight. One flat loop over the bits keeps the pixels of a wave
    // together, whatever corners and bins each one skips.
    uint bins = 0u, pending = 0u;
    [unroll] for (uint ni = 0u; ni < 4u; ++ni) {
        float nwt = (((ni & 1u) != 0u) ? nw.x : (1.0f - nw.x)) * (((ni & 2u) != 0u) ? nw.y : (1.0f - nw.y));
        if (nwt >= 0.05f) bins |= 1u << ni;
    }
    [unroll] for (uint ci = 0u; ci < 8u; ++ci) {
        float sw = (((ci & 1u) != 0u) ? pw.x : (1.0f - pw.x))
                 * (((ci & 2u) != 0u) ? pw.y : (1.0f - pw.y))
                 * (((ci & 4u) != 0u) ? pw.z : (1.0f - pw.z));
        if (sw >= 0.02f) pending |= bins << (ci * 4u);
    }

    float3 rad_sum = float3(0.0f, 0.0f, 0.0f), crad = float3(0.0f, 0.0f, 0.0f);
    float nl_sum = 0.0f, w_sum = 0.0f, cnl = 0.0f, cw = 0.0f;
    uint radiance, cell;
    while (pending != 0u) {
        uint bit = firstbitlow(pending);
        pending &= pending - 1u;
        bool2 nd = (uint2(bit) & uint2(1u, 2u)) != 0u;
        bool3 cd = (uint3(bit) & uint3(4u, 8u, 16u)) != 0u;
        uint2 bin = uint2(select(nd, n1, n0));
        uint64_t key = pack_guide_key_raw_vis(p0 + int3(cd), base_c, bin.x, bin.y);
        if (find_guide_cell(table, bucket_mask, key, radiance, cell)) {
            float2 bw = select(nd, nw, 1.0f - nw);
            float nwt = bw.x * bw.y;
            crad += unpack_rgb9e5_vis(radiance) * nwt;
            if (want_lobe) cnl += eval_guide_lobe_norm(table[cell >> 2u].slots[cell & 3u], N) * nwt;
            cw += nwt;
        }
        // Close the corner after its last bin.
        if ((pending & (0xFu << (bit & ~3u))) == 0u) {
            if (cw > 0.0f) {
                float3 aw = select(cd, pw, 1.0f - pw);
                float sw = aw.x * aw.y * aw.z;
                float icw = 1.0f / cw;
                rad_sum += crad * icw * sw; nl_sum += cnl * icw * sw; w_sum += sw;
            }
            crad = float3(0.0f, 0.0f, 0.0f); cnl = 0.0f; cw = 0.0f;
        }
    }

    if (w_sum <= 1e-4f) {
        bool ok = find_guide_cell(table, bucket_mask, make_spatial_guide_key_vis(P, N, csz, base_c), radiance, cell);
        if (!ok && base_c + 1u < cascade_cnt) {
            uint64_t ckey = make_spatial_guide_key_vis(P, N, csz * 2.0f, base_c + 1u);
            ok = find_guide_cell(table, bucket_mask, ckey, radiance, cell);
        }
        if (!ok) return false;
        out_irrad = unpack_rgb9e5_vis(radiance);
        if (want_lobe) out_norm_lobe = eval_guide_lobe_norm(table[cell >> 2u].slots[cell & 3u], N);
        return true;
    }

    float inv_w = 1.0f / w_sum;
    out_irrad = rad_sum * inv_w; out_norm_lobe = nl_sum * inv_w;
    return true;
}

// Cook-Torrance GGX Metallic-Roughness direct lighting
float3 eval_ggx_direct(float3 N, float3 V, float3 L, float3 albedo, float roughness, float metallic, float3 light_rad) {
    float ndl = max(dot(N, L), 0.0f);
    if (ndl <= 0.0f) return float3(0.0f, 0.0f, 0.0f);
    float ndv = max(dot(N, V), 0.02f);
    float3 H  = normalize(V + L);
    float ndh = max(dot(N, H), 0.0f);
    float hdv = max(dot(H, V), 0.0f);

    float a  = max(roughness * roughness, 0.002f);
    float a2 = a * a;
    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float D = a2 / max(PI * d_den * d_den, 1e-6f);

    float k = (roughness + 1.0f);
    k = (k * k) * 0.125f;
    float gv = ndv / (ndv * (1.0f - k) + k);
    float gl = ndl / (ndl * (1.0f - k) + k);
    float G  = gv * gl;

    float3 F0 = lerp(float3(0.04f, 0.04f, 0.04f), albedo, metallic);
    float3 F  = F0 + (1.0f - F0) * pow(1.0f - hdv, 5.0f);

    float3 spec = ((D * G * F) / max(4.0f * ndv * ndl, 1e-4f)) * eval_ggx_ms_compensation(ndv, roughness, F0);
    float3 kD   = (float3(1.0f, 1.0f, 1.0f) - F) * (1.0f - metallic);
    return (kD * albedo * (1.0f / PI) + spec) * light_rad * ndl;
}

float3 eval_multi_lights_bda(
    GpuLightEnvHeader32 lh, uint64_t bda_lights,
    float3 P, float3 N, float3 N_geom, float3 V,
    float3 albedo, float roughness, float metallic,
    uint inst_idx, uint active_inst, uint entity_id
) {
    if (lh.light_count == 0u || bda_lights == 0ULL) return float3(0.0f, 0.0f, 0.0f);
    GpuLight64* lights = (GpuLight64*)bda_lights;
    uint n = min(lh.light_count, MAX_GPU_LIGHTS_GPU);
    bool allow_rt = (lh.flags & ENV_FLAG_LOCAL_RT_SHADOWS) != 0u;
#ifndef VOXEL_SHADOWS
    allow_rt = allow_rt && (entity_id & VIS_ENTITY_GPU_SWARM_BIT) == 0u;
#endif
    uint shadow_rays_used = 0u;
    float3 acc = float3(0.0f, 0.0f, 0.0f);

    for (uint i = 0u; i < n; ++i) {
        GpuLight64 lt = lights[i];
        uint lflags = asuint(lt.outer_kind_flags.z);
        if ((lflags & LIGHT_FLAG_ENABLED) == 0u) continue;
        uint lkind = asuint(lt.outer_kind_flags.y);
        float3 lcol = lt.color_intensity.rgb * lt.color_intensity.w;
        float3 L = float3(0.0f, 1.0f, 0.0f);
        float atten = 1.0f;
        float ray_dist = 64.0f;

        if (lkind == LIGHT_KIND_DIRECTIONAL) {
            L = normalize(-lt.dir_inner.xyz);
        } else {
            float3 to_l = lt.pos_range.xyz - P;
            float dist = length(to_l);
            if (dist >= lt.pos_range.w || dist < 1e-4f) continue;
            L = to_l / dist;
            atten = eval_punctual_attenuation(dist, lt.pos_range.w);
            ray_dist = max(dist - 0.04f, 0.02f);
            if (lkind == LIGHT_KIND_SPOT) {
                float spot_cos = dot(-L, normalize(lt.dir_inner.xyz));
                float cone = saturate((spot_cos - lt.outer_kind_flags.x) / max(lt.dir_inner.w - lt.outer_kind_flags.x, 1e-4f));
                atten *= cone * cone;
                if (atten <= 1e-5f) continue;
            }
        }
        if (dot(N, L) <= 0.0f) continue;
        float vis = 1.0f;
        if (allow_rt && ((lflags & LIGHT_FLAG_SHADOWS) != 0u) && shadow_rays_used < 6u) {
            shadow_rays_used++;
            vis = test_shadow_ray(P + N_geom * 0.028f, L, ray_dist, inst_idx, active_inst) ? 0.0f : 1.0f;
        }
        if (vis > 0.0f) {
            acc += eval_ggx_direct(N, V, L, albedo, roughness, metallic, lcol * (atten * vis));
        }
    }
    return acc;
}

bool is_selection_edge(int2 px, uint entity_id) {
    uint n_l = g_vis_buffer.Load(int3(max(px.x - 2, 0), px.y, 0)).x;
    uint n_r = g_vis_buffer.Load(int3(min(px.x + 2, int(pc.fb_width) - 1), px.y, 0)).x;
    uint n_u = g_vis_buffer.Load(int3(px.x, max(px.y - 2, 0), 0)).x;
    uint n_d = g_vis_buffer.Load(int3(px.x, min(px.y + 2, int(pc.fb_height) - 1), 0)).x;
    return (n_l != entity_id) || (n_r != entity_id) || (n_u != entity_id) || (n_d != entity_id);
}

bool try_shade_overlay_or_bg(
    int2 px, float2 frag_xy, float2 vp_uv, uint entity_id, uint material_id,
    uint selected_id, bool has_g, FrameExt320* ext, bool hdr_mode, out float4 out_col
) {
    out_col = float4(0.0f, 0.0f, 0.0f, 1.0f);
    if (entity_id == 0u) {
        GpuLightEnvHeader32 lh = load_light_environment(uint64_t(pc.bda_camera));
        bool has_ibl = (ext != nullptr && ext[0].pad.x < 4096u && ext[0].pad.y > 0u);
        bool want_sky = has_ibl || (has_g && ((pc.bda_sirius_globals[0].flags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u)) || (lh.sky_mode != 0u);
        if (want_sky) {
            float3 ray_d = (ext != nullptr) ? unproject_camera_ray(ext[0].inv_unjit_view_proj, vp_uv)
                : normalize(float3((vp_uv.x * 2.0f - 1.0f) * 1.15f, (1.0f - vp_uv.y * 2.0f) * 0.72f + 0.18f, -1.0f));
            float3 sky_hdr = has_ibl
                ? g_bindless_textures[NonUniformResourceIndex(ext[0].pad.x)]
                      .SampleLevel(g_bindless_samplers[1], equirect_uv_from_dir(ray_d), 0.0f).rgb
                : eval_physical_sky(ray_d, pc.sun_dir, lh.sky_mode, lh.sun_intensity, true);
            if (hdr_mode) out_col = float4(max(sky_hdr, float3(0.0f, 0.0f, 0.0f)), 1.0f);
            else out_col = float4(apply_tonemap_srgb(sky_hdr * (((lh.flags & ENV_FLAG_EXPOSURE) != 0u) ? exp2(-lh.exposure_ev100) : 1.0f), lh.tonemap_mode), 1.0f);
        } else {
            float3 bg = lerp(float3(0.024f, 0.028f, 0.038f), float3(0.046f, 0.054f, 0.070f), saturate(vp_uv.y));
            float2 g = abs(frac(frag_xy * (1.0f / 40.0f)) - 0.5f);
            out_col = float4(bg + ((min(g.x, g.y) < 0.018f) ? 0.010f : 0.0f), 1.0f);
        }
        return true;
    }
    if ((entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
        if (!hdr_mode) {
            float3 gcol = gizmo_axis_color(entity_id, material_id);
            if ((selected_id != 0u && entity_id == selected_id) || ((entity_id & 0x100u) != 0u)) {
                gcol = is_selection_edge(px, entity_id) ? float3(1.0f, 0.96f, 0.72f) : lerp(gcol, float3(1.0f, 0.96f, 0.85f), 0.30f);
            }
            out_col = float4(saturate(gcol), 1.0f);
        }
        return true;
    }
    return false;
}

[shader("fragment")]
float4 fs_resolve(ResolveVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    int2 px = int2(frag_coord.xy);
    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    uint entity_id = vis.x;
    uint prim_id = vis.y & 0x003FFFFFu;
    uint material_id = (vis.y >> 22u) & 0x3FFu;
    if (material_id == 0u) material_id = entity_id & VIS_ENTITY_ID_MASK;

    uint2 cursor = uint2(pc.cursor_packed_xy & 0xFFFFu, pc.cursor_packed_xy >> 16u);
    if (uint(px.x) == cursor.x && uint(px.y) == cursor.y && pc.bda_pick_readback != nullptr) {
        pc.bda_pick_readback[0] = entity_id;
    }

    uint selected_id = pc.pad.x;
    uint show_guides_overlay = pc.pad.y;
    uint vp_origin_x = pc.pad.z & 0xFFFFu;
    uint vp_bottom_y = (pc.pad.z >> 16u) & 0xFFFFu;

    bool has_g = (pc.bda_sirius_globals != nullptr);
    uint active_inst = (has_g && pc.bda_sirius_globals[0].active_instance_count > 0u)
        ? min(pc.bda_sirius_globals[0].active_instance_count, 48u) : 4u;
    uint sky_mode = input.sky.x;
    bool outdoor = (input.sky.y & SIRIUS_FLAG_OUTDOOR_SKY) != 0u;
    float vp_x = input.view.x, vp_y = input.view.y, vp_w = input.view.z, vp_h = input.view.w;
    uint64_t ext_bda = 0ULL;
    if (has_g) ext_bda = pc.bda_sirius_globals[0].bda_radiance_staging;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool hdr_mode = input.mats.w != 0u;

    float2 vp_uv = (frag_coord.xy - float2(vp_x, vp_y)) / float2(vp_w, vp_h);
    float4 final_col = float4(0.0f, 0.0f, 0.0f, 1.0f);
    if (!try_shade_overlay_or_bg(px, frag_coord.xy, vp_uv, entity_id, material_id,
                                 selected_id, has_g, ext, hdr_mode, final_col)) {
        uint inst_idx = 0u;
        GpuInstanceXform inst_xf;
        GpuInstanceMeta  inst_meta;
        float3 P = float3(0.0f, 0.5f, 0.0f);
        float3 N = float3(0.0f, 1.0f, 0.0f);
        float3 T = float3(1.0f, 0.0f, 0.0f);
        float  bitan_sign = 1.0f;
        float2 surf_uv = float2(0.0f, 0.0f);
        float2 duv_dx  = float2(0.002f, 0.0f);
        float2 duv_dy  = float2(0.0f, 0.002f);

        bool has_inst = resolve_instance_full(entity_id, inst_idx, inst_xf, inst_meta);
        if (has_inst) {
            float2 ndc_p = vp_uv * 2.0f - 1.0f;
            reconstruct_barycentric_surface(
                inst_xf, inst_meta, prim_id, ndc_p, float2(1.0f / vp_w, 1.0f / vp_h),
                input.clip_x, input.clip_y, input.clip_w,
                P, N, T, bitan_sign, surf_uv, duv_dx, duv_dy
            );
        }

        float3 N_geom = N;
        SurfaceOverride surface = (SurfaceOverride)0;
        if ((input.sky.y & 4u) != 0u) surface = load_surface(pc.bda_sirius_globals, entity_id);
        float uv_scale = surface_uv_scale(surface);
        surf_uv *= uv_scale;
        duv_dx *= uv_scale;
        duv_dy *= uv_scale;
        bool is_voxel = has_inst && ((inst_meta.flags & INSTANCE_VOXEL_ARGB) != 0u);
        GpuMaterial32 mat;
        if (is_voxel) {
            mat = eval_voxel_material(inst_meta.material_id, inst_meta.flags, surf_uv);
        } else {
            uint64_t materials = (uint64_t(input.mats.y) << 32u) | uint64_t(input.mats.x);
            uint midx = (material_id > 0u) ? ((material_id - 1u) % input.mats.z) : 0u;
            mat = load_pbr_material(materials, midx, material_id);
            if (materials != 0ULL) {
                GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
                GpuMaterialTexInfo16 ti = loadAligned<16>(tinfos + midx);
                uint slot = emission_slot(materials, midx);
                if ((slot & ~TEX_SLOT_RAW) < 4096u) {
                    float3 map = sample_bindless_pbr(slot & ~TEX_SLOT_RAW, surf_uv, duv_dx, duv_dy).rgb;
                    mat.emissive *= map;
                    if ((slot & TEX_SLOT_RAW) != 0u) surface.data.emissive *= map;
                }
                float2 suv = surf_uv * ti.uv_scale;
                float2 sdx = duv_dx  * ti.uv_scale;
                float2 sdy = duv_dy  * ti.uv_scale;
                if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
                    float3 tex_alb = sample_bindless_pbr(ti.albedo_slot, suv, sdx, sdy).rgb;
                    mat.albedo = resolve_albedo(mat.albedo, tex_alb, ti.flags);
                }
                if ((ti.flags & 2u) != 0u && (ti.nrm_arm_slot & ~TEX_SLOT_RAW) < 4096u) {
                    float4 na = sample_bindless_pbr(ti.nrm_arm_slot & ~TEX_SLOT_RAW, suv, sdx, sdy);
                    float2 nxy = na.rg * 2.0f - 1.0f;
                    float  nz  = sqrt(max(1.0f - dot(nxy, nxy), 0.01f));
                    float3 B   = cross(N_geom, T) * bitan_sign;
                    N = normalize(T * nxy.x + B * nxy.y + N_geom * nz);
                    mat.roughness = clamp(na.b, 0.04f, 0.98f);
                    mat.metallic  = saturate(na.a);
                    scale_surface(ti.nrm_arm_slot, na.ba, surface);
                }
            }
        }

        float3 cam_pos = input.eye.xyz;
        apply_surface(surface, mat);
        float  cam_z = max(length(P - cam_pos), 0.01f);
        uint gi_slot   = input.slots.x;
        uint spec_slot = (mat.roughness <= 0.65f) ? input.slots.y : 0xFFFFFFFFu;
        float4 gi_den_sample, spec_rt_sample;
        float2 sao_sample;
        float  sao_valid;
        sample_bilateral_half_bundle(
            gi_slot, spec_slot, ext, frag_coord.xy - float2(vp_x, vp_y), N_geom, cam_z,
            gi_den_sample, sao_sample, sao_valid, spec_rt_sample
        );
        // Probe the cache before the shading terms exist. Values that live across its loop cost registers in every pixel.
        float3 cache_irrad = float3(0.0f, 0.0f, 0.0f);
        float  norm_lobe = 0.5f;
        bool   has_cache = false;
        if (pc.sirius_guiding_enabled != 0u && pc.bda_light_guides != 0ULL
            && (gi_den_sample.a < 0.75f || show_guides_overlay != 0u)) {
            LightGuideBucketVis* table = (LightGuideBucketVis*)pc.bda_light_guides;
            uint mask = pc.light_guide_bucket_mask;
            float3 origin = input.grid.xyz;
            float base_cell = input.grid.w;
            uint cascades = input.sky.z;
            if (show_guides_overlay != 0u) {
                has_cache = sample_sirius_gi_smooth<true>(table, mask, P, N_geom, origin, base_cell, cascades, cache_irrad, norm_lobe);
            } else {
                has_cache = sample_sirius_gi_smooth<false>(table, mask, P, N_geom, origin, base_cell, cascades, cache_irrad, norm_lobe);
            }
        }
        float3 V = normalize(cam_pos - P);
        float3 R = reflect(-V, N);
        float3 sun = input.sun.xyz;

        // Only local lights and the LDR output need the rest of the header.
        GpuLightEnvHeader32 lh = (GpuLightEnvHeader32)0;
        if (!hdr_mode || input.lights != 0u) lh = load_light_environment(uint64_t(pc.bda_camera));
        uint64_t bda_lights = (pc.bda_camera != nullptr) ? uint64_t(pc.bda_camera) + 128ULL : 0ULL;
        float sun_intensity = input.sun.w, amb_scale = input.eye.w, fog_density = asfloat(input.sky.w);
        float exp_mul   = ((lh.flags & ENV_FLAG_EXPOSURE) != 0u) ? exp2(-lh.exposure_ev100) : 1.0f;

        float sun_vis = (sao_valid > 0.5f) ? sao_sample.x : ((dot(N_geom, sun) > 0.0f) ? 1.0f : 0.0f);
        float ao = (sao_valid > 0.5f) ? sao_sample.y : 1.0f;
        if (surface.active) ao = lerp(1.0f, ao, saturate(surface.data.ao_strength));
        float ao_diff = lerp(0.28f, 1.0f, ao);
        float3 sun_rad = SUN_RADIANCE * sun_intensity;
        // Computed after the sun, these make the driver spill.
        float3 F0 = lerp(float3(0.04f, 0.04f, 0.04f), mat.albedo, mat.metallic);
        float ndv = max(dot(N, V), 0.02f);
        float3 ms_comp = eval_ggx_ms_compensation(ndv, mat.roughness, F0);
        float3 hdr = eval_ggx_direct(N, V, sun, mat.albedo, mat.roughness, mat.metallic, sun_rad * sun_vis);
        hdr += eval_multi_lights_bda(
            lh, bda_lights, P, N, N_geom, V, mat.albedo, mat.roughness, mat.metallic,
            inst_idx, active_inst, entity_id
        );

        float r_inv = 1.0f - mat.roughness;
        float3 F_env = F0 + (max(float3(r_inv, r_inv, r_inv), F0) - F0) * pow(1.0f - ndv, 5.0f);
        float3 kD_env = (float3(1.0f, 1.0f, 1.0f) - F_env) * (1.0f - mat.metallic);

        // The sky and the reflected environment below know nothing of occlusion. Use them only without other data.
        float unlit_w = (has_cache || gi_den_sample.a > 0.0f) ? 0.0f : 1.0f;

        uint ibl_slot = input.slots.z;
        bool has_ibl = ibl_slot < 4096u;
        float ibl_max_mip = has_ibl ? float(input.slots.w - 1u) : 0.0f;
        float3 base_sky = has_ibl
            ? g_bindless_textures[NonUniformResourceIndex(ibl_slot)]
                  .SampleLevel(g_bindless_samplers[1], equirect_uv_from_dir(N), ibl_max_mip).rgb * 0.65f
            : ((outdoor || sky_mode != 0u)
                ? lerp(float3(0.14f, 0.12f, 0.10f), float3(0.24f, 0.38f, 0.66f), N.y * 0.5f + 0.5f)
                : lerp(float3(0.022f, 0.026f, 0.036f), float3(0.055f, 0.072f, 0.105f), N.y * 0.5f + 0.5f) * 0.38f);
        hdr += kD_env * mat.albedo * base_sky * (amb_scale * unlit_w * ao_diff);

        float3 env_refl = float3(0.0f, 0.0f, 0.0f);
        if (unlit_w > 0.0f || (surface.active && surface.data.clearcoat > 0.0f)) {
            env_refl = has_ibl
                ? g_bindless_textures[NonUniformResourceIndex(ibl_slot)]
                      .SampleLevel(g_bindless_samplers[1], equirect_uv_from_dir(R), mat.roughness * ibl_max_mip).rgb
                : ((outdoor || sky_mode != 0u)
                    ? eval_physical_sky(R, sun, sky_mode, sun_intensity, false)
                    : lerp(float3(0.015f, 0.020f, 0.030f), float3(0.72f, 0.64f, 0.52f), saturate(R.y * 0.5f + 0.5f)));
        }
        float env_spec_w = (1.0f - mat.roughness) * (1.0f - mat.roughness);
        float spec_rt_blend = (spec_rt_sample.a > 0.01f) ? (spec_rt_sample.a * smoothstep(0.65f, 0.48f, mat.roughness)) : 0.0f;
        float3 final_spec_env = lerp(env_refl * (0.12f + 0.88f * env_spec_w) * amb_scale * unlit_w, spec_rt_sample.rgb, spec_rt_blend);
        float spec_ao = (spec_rt_blend > 0.5f) ? 1.0f : lerp(0.35f, 1.0f, ao);
        hdr += F_env * ms_comp * final_spec_env * spec_ao;

        float guide_heat = 0.0f;
        bool  has_heat   = false;
        if (pc.sirius_guiding_enabled != 0u) {
            float3 gi_irrad = has_cache ? lerp(cache_irrad, gi_den_sample.rgb, gi_den_sample.a * 0.85f) : gi_den_sample.rgb;
            if (has_cache || gi_den_sample.a > 0.0f) {
                // Raytraced ReSTIR GI already captures geometric occlusion; keep RTAO contact darkening only on World-Cache fallback.
                float gi_ao = lerp(ao_diff, 1.0f, gi_den_sample.a);
                hdr += kD_env * mat.albedo * gi_irrad * gi_ao;
                // Rough specular / rough metallic surfaces (where SpecularRT fades out): gi_irrad is already a
                // full hemispherical integral (unit furnace = 1.0), so modulate by F_env without single-scatter ms_comp.
                float rough_spec_w = 1.0f - spec_rt_blend;
                hdr += F_env * gi_irrad * rough_spec_w * gi_ao;
                if (has_cache && show_guides_overlay != 0u) { guide_heat = norm_lobe; has_heat = true; }
            }
        }

        if (surface.active && surface.data.clearcoat > 0.0f) {
            // Fixed smooth dielectric layer. Attenuate the base by its Fresnel reflectance.
            float weight = saturate(surface.data.clearcoat);
            float fresnel = 0.04f + 0.96f * pow(1.0f - ndv, 5.0f);
            float3 coat = eval_ggx_direct(N, V, sun, float3(0.0f), 0.12f, 0.0f, sun_rad * sun_vis);
            hdr = hdr * (1.0f - weight * fresnel) + weight * (coat + env_refl * fresnel * amb_scale);
        }
        hdr += mat.emissive;
        if (fog_density > 1e-5f) {
            float cam_d = length(P - cam_pos);
            float fog_f = 1.0f - exp(-cam_d * fog_density);
            float3 fog_c = eval_physical_sky(normalize(P - cam_pos), sun, sky_mode, sun_intensity, false);
            hdr = lerp(hdr, fog_c, saturate(fog_f));
        }
        if (hdr_mode) {
            if (has_heat) {
                hdr = lerp(hdr, srgb_to_linear(heatmap_sirius(guide_heat)) * 1.4f, 0.45f);
            }
            final_col = float4(max(hdr, float3(0.0f, 0.0f, 0.0f)), 1.0f);
        } else {
            float3 col = apply_tonemap_srgb(hdr * exp_mul, lh.tonemap_mode);
            if (has_heat) {
                col = lerp(col, heatmap_sirius(guide_heat), 0.45f);
            } else if (selected_id != 0u && entity_id == selected_id) {
                bool edge = is_selection_edge(px, entity_id);
                col = edge ? float3(0.10f, 0.78f, 0.56f) : lerp(col, float3(0.85f, 1.0f, 0.94f), 0.02f);
            }
            final_col = float4(saturate(col), 1.0f);
        }
    }
    return final_col;
}
