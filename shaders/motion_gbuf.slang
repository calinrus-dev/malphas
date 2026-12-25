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

struct VisSurface {
    float3x4 world_rel_cam;
    float3   pos;
    float3   bary;
    float3   flat_n;
    uint3    verts;
    uint64_t attrs;
};

// Homogeneous barycentrics relative to the pixel stay valid when a vertex lies behind the camera.
bool load_vis_surface(uint2 vis, float2 ndc_p, float4 clip_x, float4 clip_y, float4 clip_w, out VisSurface s) {
    s = (VisSurface)0;
    // Separate guards prevent llvmpipe SIMD from speculating on nullable BDA pointers.
    if (pc.bda_instances == nullptr) return false;
    if (pc.bda_mesh_assets == nullptr) return false;
    if (pc.bda_inst_meta == nullptr) return false;
    uint slot;
    if (!visibility_slot(pc.bda_sirius_globals, pc.bda_inst_meta, vis.x, slot)) return false;
    uint asset = pc.bda_inst_meta[slot].mesh_asset_id;
    s.world_rel_cam = pc.bda_instances[slot].world_rel_cam;
    GpuMeshAsset* mesh = pc.bda_mesh_assets + ((asset < MAX_MESH_ASSETS_GPU) ? asset : 0u);
    uint tb = (vis.y & 0x003FFFFFu) * 3u;
    if (tb + 2u >= mesh->index_count) return false;
    if (mesh->index_bda == 0ULL) return false;
    if (mesh->vertex_pos_bda == 0ULL) return false;

    s.verts = *(uint3*)(mesh->index_bda + uint64_t(tb) * 4ULL);
    s.attrs = mesh->vertex_attr_bda;
    float3* positions = (float3*)mesh->vertex_pos_bda;
    float3 p0 = positions[s.verts.x], p1 = positions[s.verts.y], p2 = positions[s.verts.z];

    float4 px = clip_x - ndc_p.x * clip_w, py = clip_y - ndc_p.y * clip_w;
    float4 lx = mul(px.xyz, s.world_rel_cam) + float4(0.0f, 0.0f, 0.0f, px.w);
    float4 ly = mul(py.xyz, s.world_rel_cam) + float4(0.0f, 0.0f, 0.0f, py.w);
    float2 e0 = float2(dot(lx.xyz, p0) + lx.w, dot(ly.xyz, p0) + ly.w);
    float2 e1 = float2(dot(lx.xyz, p1) + lx.w, dot(ly.xyz, p1) + ly.w);
    float2 e2 = float2(dot(lx.xyz, p2) + lx.w, dot(ly.xyz, p2) + ly.w);
    float3 b = float3(e1.x * e2.y - e1.y * e2.x, e2.x * e0.y - e2.y * e0.x, e0.x * e1.y - e0.y * e1.x);
    float sum = b.x + b.y + b.z;
    float3 bs = float3(1.0f / 3.0f);
    if (abs(sum) > 1e-20f) {
        float3 bn = max(b / sum, float3(0.0f));
        float bs_sum = bn.x + bn.y + bn.z;
        if (bs_sum > 1e-20f) {
            bs = bn / bs_sum;
        }
    }
    s.bary = bs;
    s.pos  = mul(s.world_rel_cam, float4(p0 + (p1 - p0) * bs.y + (p2 - p0) * bs.z, 1.0f));
    if (s.attrs == 0ULL) {
        float3 wp0 = mul(s.world_rel_cam, float4(p0, 1.0f));
        float3 wp1 = mul(s.world_rel_cam, float4(p1, 1.0f));
        float3 wp2 = mul(s.world_rel_cam, float4(p2, 1.0f));
        s.flat_n = cross(wp1 - wp0, wp2 - wp0);
    }
    return true;
}

float3 xform_normal_cof(float3x4 xf, float3 ln) {
    float3 c0 = float3(xf[0][0], xf[1][0], xf[2][0]);
    float3 c1 = float3(xf[0][1], xf[1][1], xf[2][1]);
    float3 c2 = float3(xf[0][2], xf[1][2], xf[2][2]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-30f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

[shader("fragment")]
float2 fs_motion(MotionVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    if (pc.bda_sirius_globals == nullptr) return float2(0.0f, 0.0f);
    if (pc.bda_sirius_globals[0].bda_radiance_staging == 0ULL) return float2(0.0f, 0.0f);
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
        float3 cam_pos = float3(0.0f, 0.0f, 0.0f);
        if (pc.bda_camera != nullptr) {
            cam_pos = pc.bda_camera->cam_local_m;
        }
        P = cam_pos + unproject_camera_ray(ext[0].inv_unjit_view_proj, vp_uv) * 500.0f;
    } else {
        if (pc.bda_camera == nullptr) return float2(0.0f, 0.0f);
        if (pc.bda_instances == nullptr) return float2(0.0f, 0.0f);
        if (pc.bda_mesh_assets == nullptr) return float2(0.0f, 0.0f);
        float4x4 vp = pc.bda_camera->view_proj;
        VisSurface s;
        if (!load_vis_surface(vis, ndc_p, vp[0], vp[1], vp[3], s)) return float2(0.0f, 0.0f);
        P = s.pos;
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
    if (pc.bda_sirius_globals == nullptr) return;
    if (pc.bda_sirius_globals[0].bda_radiance_staging == 0ULL) return;
    FrameExt320* ext = (FrameExt320*)pc.bda_sirius_globals[0].bda_radiance_staging;
    if (tid.x >= ext[0].half_w) return;
    if (tid.y >= ext[0].half_h) return;
    if (ext[0].bda_half_gbuf_curr == 0ULL) return;

    uint vp_x = pc.bda_sirius_globals[0].pad.y & 0xFFFFu;
    uint vp_y = (pc.bda_sirius_globals[0].pad.y >> 16u) & 0xFFFFu;
    uint vp_w = max(pc.bda_sirius_globals[0].pad.z & 0xFFFFu, 1u);
    uint vp_h = max((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu, 1u);

    uint idx = tid.y * ext[0].half_w + tid.x;
    uint* dst = (uint*)ext[0].bda_half_gbuf_curr;
    if (tid.x * 2u >= vp_w || tid.y * 2u >= vp_h) { dst[idx] = 0u; return; }
    if (pc.bda_camera == nullptr) { dst[idx] = 0u; return; }
    if (pc.bda_instances == nullptr) { dst[idx] = 0u; return; }
    if (pc.bda_mesh_assets == nullptr) { dst[idx] = 0u; return; }

    float4x4 vp = pc.bda_camera->view_proj;
    int2 fpx = int2(int(vp_x + tid.x * 2u), int(vp_y + tid.y * 2u));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));
    uint entity_id = vis.x;
    if (entity_id == 0u || (entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) { dst[idx] = 0u; return; }

    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
    VisSurface s;
    if (!load_vis_surface(vis, vp_uv * 2.0f - 1.0f, vp[0], vp[1], vp[3], s)) { dst[idx] = 0u; return; }

    float3 N;
    if (s.attrs != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)s.attrs;
        float3 ln = attrs[s.verts.x].normal * s.bary.x + attrs[s.verts.y].normal * s.bary.y + attrs[s.verts.z].normal * s.bary.z;
        N = xform_normal_cof(s.world_rel_cam, ln);
    } else {
        float l2 = dot(s.flat_n, s.flat_n);
        N = (l2 > 1e-30f) ? (s.flat_n * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
    }

    float3 cam_pos = pc.bda_camera->cam_local_m;
    float linear_depth = max(length(s.pos - cam_pos), 0.01f);
    dst[idx] = pack_half_gbuf_u32(N, linear_depth);
}
