// SiriusCore: Full-Res Screen-Space Motion Vectors (R16G16_SFLOAT) + Half-Res Packed G-Buffer (R32_UINT BDA).
// Consumes Visibility Buffer + FrameExt320 (unjittered & sector-shifted previous VP) for exact temporal reprojection.

#include "scene_common.slang"

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

struct MotionVSOut {
    float4 sv_pos : SV_Position;
};

[shader("vertex")]
MotionVSOut vs_motion(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    MotionVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
    return o;
}

bool resolve_inst_motion(uint entity_id, out GpuInstanceXform out_xf, out GpuInstanceMeta out_meta) {
    out_xf = (GpuInstanceXform)0;
    out_meta = (GpuInstanceMeta)0;
    if (pc.bda_instances == nullptr || pc.bda_inst_meta == nullptr) return false;
    uint raw_id = entity_id & VIS_ENTITY_ID_MASK;
    uint max_inst = 65536u;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].pad.w > max_inst) {
        max_inst = pc.bda_sirius_globals[0].pad.w;
    }
    uint guess = ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u)
        ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (guess < max_inst) {
        GpuInstanceMeta m = pc.bda_inst_meta[guess];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_xf = pc.bda_instances[guess]; out_meta = m; return true;
        }
    }
    uint scan_max = 64u;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].active_instance_count > 0u) {
        scan_max = min(pc.bda_sirius_globals[0].active_instance_count, 64u);
    }
    for (uint i = 0u; i < scan_max; ++i) {
        GpuInstanceMeta m = pc.bda_inst_meta[i];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_xf = pc.bda_instances[i]; out_meta = m; return true;
        }
    }
    return false;
}

float3 xform_normal_cof(GpuInstanceXform xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-12f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

bool reconstruct_pos_normal(
    GpuInstanceXform xf, GpuInstanceMeta meta, uint prim_id, float2 ndc_p,
    out float3 out_world_p, out float3 out_world_n
) {
    out_world_p = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_world_n = float3(0.0f, 1.0f, 0.0f);
    if (pc.bda_mesh_assets == nullptr || pc.bda_camera == nullptr) return false;
    uint mesh_id = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mesh_id];
    uint tb = prim_id * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tb + 2u >= mesh.index_count) return false;

    uint* idxs = (uint*)mesh.index_bda;
    float3* positions = (float3*)mesh.vertex_pos_bda;
    uint i0 = idxs[tb + 0u], i1 = idxs[tb + 1u], i2 = idxs[tb + 2u];
    float3 wp0 = mul(xf.world_rel_cam, float4(positions[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(positions[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(positions[i2], 1.0f));

    float4x4 vp = pc.bda_camera->view_proj;
    float4 c0 = mul(vp, float4(wp0, 1.0f));
    float4 c1 = mul(vp, float4(wp1, 1.0f));
    float4 c2 = mul(vp, float4(wp2, 1.0f));
    float iw0 = 1.0f / max(abs(c0.w), 1e-5f);
    float iw1 = 1.0f / max(abs(c1.w), 1e-5f);
    float iw2 = 1.0f / max(abs(c2.w), 1e-5f);
    float2 s0 = c0.xy * iw0, s1 = c1.xy * iw1, s2 = c2.xy * iw2;
    float2 e1 = s1 - s0, e2 = s2 - s0, ep = ndc_p - s0;
    float det = e1.x * e2.y - e1.y * e2.x;
    float3 b = float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
    if (abs(det) > 1e-12f) {
        float inv_det = 1.0f / det;
        float l1 = clamp((ep.x * e2.y - ep.y * e2.x) * inv_det, -0.25f, 1.25f);
        float l2 = clamp((e1.x * ep.y - e1.y * ep.x) * inv_det, -0.25f, 1.25f);
        float l0 = clamp(1.0f - l1 - l2, -0.25f, 1.25f);
        float pw0 = l0 * iw0, pw1 = l1 * iw1, pw2 = l2 * iw2;
        float psum = pw0 + pw1 + pw2;
        if (abs(psum) > 1e-8f) b = float3(pw0, pw1, pw2) * (1.0f / psum);
    }

    out_world_p = wp0 * b.x + wp1 * b.y + wp2 * b.z;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        float3 ln = attrs[i0].normal * b.x + attrs[i1].normal * b.y + attrs[i2].normal * b.z;
        out_world_n = xform_normal_cof(xf, ln);
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float l2 = dot(fn, fn);
        out_world_n = (l2 > 1e-12f) ? (fn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
    }
    return true;
}

[shader("fragment")]
float2 fs_motion(MotionVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    if (pc.bda_sirius_globals == nullptr || pc.bda_sirius_globals[0].bda_radiance_staging == 0ULL) {
        return float2(0.0f, 0.0f);
    }
    FrameExt320* ext = (FrameExt320*)pc.bda_sirius_globals[0].bda_radiance_staging;
    float vp_x = float(pc.bda_sirius_globals[0].pad.y & 0xFFFFu);
    float vp_y = float((pc.bda_sirius_globals[0].pad.y >> 16u) & 0xFFFFu);
    float vp_w = max(float(pc.bda_sirius_globals[0].pad.z & 0xFFFFu), 1.0f);
    float vp_h = max(float((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu), 1.0f);
    float2 vp_uv = (frag_coord.xy - float2(vp_x, vp_y)) / float2(vp_w, vp_h);
    float2 ndc_p = vp_uv * 2.0f - 1.0f;

    int2 px = int2(frag_coord.xy);
    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    uint entity_id = vis.x;
    if ((entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) return float2(0.0f, 0.0f);

    float3 P;
    if (entity_id == 0u) {
        float3 cam_pos = (pc.bda_camera != nullptr) ? pc.bda_camera->cam_local_m : float3(0.0f, 0.0f, 0.0f);
        P = cam_pos + unproject_camera_ray(ext[0].inv_unjit_view_proj, vp_uv) * 500.0f;
    } else {
        GpuInstanceXform xf;
        GpuInstanceMeta  meta;
        float3 N;
        if (!resolve_inst_motion(entity_id, xf, meta)) return float2(0.0f, 0.0f);
        if (!reconstruct_pos_normal(xf, meta, vis.y & 0x003FFFFFu, ndc_p, P, N)) return float2(0.0f, 0.0f);
    }

    float4 curr_clip = mul(ext[0].unjit_view_proj, float4(P, 1.0f));
    float4 prev_clip = mul(ext[0].prev_vp_from_curr_cam, float4(P, 1.0f));
    if (abs(curr_clip.w) < 1e-5f || abs(prev_clip.w) < 1e-5f) return float2(0.0f, 0.0f);
    float2 curr_uv = (curr_clip.xy / curr_clip.w) * 0.5f + 0.5f;
    float2 prev_uv = (prev_clip.xy / prev_clip.w) * 0.5f + 0.5f;
    float2 vel = curr_uv - prev_uv;
    if (isnan(vel.x) || isnan(vel.y) || isinf(vel.x) || isinf(vel.y)) return float2(0.0f, 0.0f);
    return clamp(vel, float2(-2.0f, -2.0f), float2(2.0f, 2.0f));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_build_half_gbuf(uint3 tid : SV_DispatchThreadID) {
    if (pc.bda_sirius_globals == nullptr || pc.bda_sirius_globals[0].bda_radiance_staging == 0ULL) return;
    FrameExt320* ext = (FrameExt320*)pc.bda_sirius_globals[0].bda_radiance_staging;
    if (tid.x >= ext[0].half_w || tid.y >= ext[0].half_h || ext[0].bda_half_gbuf_curr == 0ULL) return;

    uint vp_x = pc.bda_sirius_globals[0].pad.y & 0xFFFFu;
    uint vp_y = (pc.bda_sirius_globals[0].pad.y >> 16u) & 0xFFFFu;
    uint vp_w = max(pc.bda_sirius_globals[0].pad.z & 0xFFFFu, 1u);
    uint vp_h = max((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu, 1u);

    uint idx = tid.y * ext[0].half_w + tid.x;
    uint* dst = (uint*)ext[0].bda_half_gbuf_curr;
    if (tid.x * 2u >= vp_w || tid.y * 2u >= vp_h) { dst[idx] = 0u; return; }

    int2 fpx = int2(int(vp_x + tid.x * 2u), int(vp_y + tid.y * 2u));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));
    uint entity_id = vis.x;
    if (entity_id == 0u || (entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) { dst[idx] = 0u; return; }

    GpuInstanceXform xf;
    GpuInstanceMeta  meta;
    if (!resolve_inst_motion(entity_id, xf, meta)) { dst[idx] = 0u; return; }

    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
    float3 P, N;
    if (!reconstruct_pos_normal(xf, meta, vis.y & 0x003FFFFFu, vp_uv * 2.0f - 1.0f, P, N)) { dst[idx] = 0u; return; }

    float3 cam_pos = (pc.bda_camera != nullptr) ? pc.bda_camera->cam_local_m : float3(0.0f, 0.0f, 0.0f);
    float linear_depth = max(length(P - cam_pos), 0.01f);
    dst[idx] = pack_half_gbuf_u32(N, linear_depth);
}
