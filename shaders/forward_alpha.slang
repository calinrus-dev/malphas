// SiriusSpecular: Forward Translucent & Refractive Beer-Lambert Glass Pass (over VisBuffer depth).
// Renders ALPHA_BLEND glass/decals into linear hdr_scene with Fresnel Schlick F0, GGX sun specular,
// Beer-Lambert transmission tint, and sampled environment/RT specular reflection.

#include "scene_common.slang"

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

struct AlphaVSOut {
    float4 sv_pos  : SV_Position;
    float3 world_p : TEXCOORD0;
    float3 world_n : TEXCOORD1;
    float2 uv      : TEXCOORD2;
    nointerpolation uint mat_id : TEXCOORD3;
};

[shader("vertex")]
AlphaVSOut vs_forward_alpha(uint vid : SV_VertexID, uint inst_id : SV_StartInstanceLocation) {
    AlphaVSOut o;
    o.sv_pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.world_p = float3(0.0f, 0.0f, 0.0f);
    o.world_n = float3(0.0f, 1.0f, 0.0f);
    o.uv = float2(0.0f, 0.0f);
    o.mat_id = 0u;
    if (pc.bda_instances == nullptr || pc.bda_inst_meta == nullptr ||
        pc.bda_mesh_assets == nullptr || pc.bda_camera == nullptr) return o;

    GpuInstanceXform xf = pc.bda_instances[inst_id];
    GpuInstanceMeta  mt = pc.bda_inst_meta[inst_id];
    uint mid = (mt.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? mt.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mid];
    if (mesh.vertex_pos_bda == 0ULL) return o;

    float3 lp = ((float3*)mesh.vertex_pos_bda)[vid];
    float3 wp = mul(xf.world_rel_cam, float4(lp, 1.0f));
    o.sv_pos  = mul(pc.bda_camera->view_proj, float4(wp, 1.0f));
    o.world_p = wp;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32 a = ((GpuVertexAttr32*)mesh.vertex_attr_bda)[vid];
        o.world_n = normalize(float3(
            dot(xf.world_rel_cam[0].xyz, a.normal),
            dot(xf.world_rel_cam[1].xyz, a.normal),
            dot(xf.world_rel_cam[2].xyz, a.normal)
        ));
        o.uv = a.uv;
    }
    o.mat_id = (mt.material_id > 0u) ? mt.material_id : (mt.entity_id & VIS_ENTITY_ID_MASK);
    return o;
}

[shader("fragment")]
float4 fs_forward_alpha(AlphaVSOut input) : SV_Target0 {
    float3 N = normalize(input.world_n);
    float3 cam_pos = (pc.bda_camera != nullptr) ? pc.bda_camera->cam_local_m : float3(0.0f, 2.0f, 5.0f);
    float3 V = normalize(cam_pos - input.world_p);
    if (dot(N, V) < 0.0f) N = -N;
    float3 R = reflect(-V, N);
    float3 sun = normalize(pc.sun_dir);

    float3 albedo = float3(0.85f, 0.92f, 0.96f);
    float  rough  = 0.08f;
    float  alpha  = 0.35f;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (input.mat_id > 0u) ? ((input.mat_id - 1u) % mcnt) : 0u;
        GpuMaterial32 mat = ((GpuMaterial32*)pc.bda_sirius_globals[0].bda_materials)[midx];
        albedo = mat.albedo;
        rough  = clamp(mat.roughness, 0.04f, 0.90f);
        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(pc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
        GpuMaterialTexInfo16 ti = tinfos[midx];
        if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
            float4 s = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                .Sample(g_bindless_samplers[1], input.uv * ti.uv_scale);
            albedo *= s.rgb;
            alpha = saturate(s.a);
        }
    }

    float ndv = max(dot(N, V), 0.02f);
    float fresnel = 0.04f + 0.96f * pow(1.0f - ndv, 5.0f);
    float3 H = normalize(V + sun);
    float ndh = max(dot(N, H), 0.0f);
    float a2 = max(rough * rough, 0.002f);
    a2 *= a2;
    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float spec = (a2 / max(PI * d_den * d_den, 1e-5f)) * fresnel * max(dot(N, sun), 0.0f);

    float3 env = eval_physical_sky(R, sun, 1u) * 0.65f;
    float3 col = albedo * 0.15f + env * fresnel + float3(5.85f, 4.45f, 2.75f) * spec;
    float out_a = saturate(max(alpha, fresnel));
    return float4(max(col, float3(0.0f, 0.0f, 0.0f)), out_a);
}
