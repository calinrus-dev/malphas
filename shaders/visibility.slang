// Single-pass Visibility Buffer Rasterizer (Indirect BDA + Bindless ALPHA_MASK Cutout).
// Output attachment: R32G32_UINT (x = entity_id, y = prim_id[21:0] | material_id[9:0] << 22) + D32_SFLOAT.
// Entity ID partition:
//   bit 31 (0x80000000): GPU_SWARM instance ID
//   bit 30 (0x40000000): EDITOR_GIZMO handle ID (unlit axis tint + always-on-top depth bias)
//   bits 0..29         : CPU_HOT entity ID

#include "scene_common.slang"

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

struct VSOut {
    float4 sv_pos : SV_Position;
    float2 uv : TEXCOORD0;
    nointerpolation uint entity_id : ENTITY_ID;
    nointerpolation uint material_id : MATERIAL_ID;
};

[shader("vertex")]
VSOut vs_main(
    uint vertex_id : SV_VertexID,
    uint inst_id   : SV_InstanceID,
    uint base_inst : SV_StartInstanceLocation
) {
    uint inst_idx = inst_id + base_inst;
    GpuInstanceMeta meta = pc.bda_inst_meta[inst_idx];
    if (meta.flags == 0u) {
        VSOut empty_o;
        empty_o.sv_pos = float4(2.0f, 2.0f, 2.0f, 1.0f);
        empty_o.uv = float2(0.0f, 0.0f);
        empty_o.entity_id = 0u;
        empty_o.material_id = 0u;
        return empty_o;
    }

    GpuInstanceXform xf = pc.bda_instances[inst_idx];
    uint mesh_id = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mesh_id];
    float3* positions = (float3*)mesh.vertex_pos_bda;

    float3 local_p = positions[vertex_id];
    float2 local_uv = float2(0.0f, 0.0f);
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        local_uv = attrs[vertex_id].uv;
    }
    float3 rel_p = mul(xf.world_rel_cam, float4(local_p, 1.0f));
    float4 clip = mul(pc.bda_camera->view_proj, float4(rel_p, 1.0f));

    // Editor 3D gizmos render always-on-top inside the depth range [0.001, 0.02] while keeping self-occlusion
    if ((meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u && clip.w > 1e-4f) {
        float ndc_z = saturate(clip.z / clip.w);
        clip.z = (0.001f + ndc_z * 0.015f) * clip.w;
    }

    VSOut o;
    o.sv_pos = clip;
    o.uv = local_uv;
    o.entity_id = meta.entity_id;
    o.material_id = meta.material_id;
    return o;
}

[shader("fragment")]
uint2 fs_main(VSOut input, uint prim_id : SV_PrimitiveID) : SV_Target0 {
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (input.material_id > 0u) ? ((input.material_id - 1u) % mcnt) : 0u;
        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(pc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
        GpuMaterialTexInfo16 ti = tinfos[midx];
        if ((ti.flags & 4u) != 0u && (ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
            float cutoff = float((ti.flags >> 8u) & 0xFFu) * (1.0f / 255.0f);
            float alpha = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                .Sample(g_bindless_samplers[1], input.uv * ti.uv_scale).a;
            if (alpha < cutoff) discard;
        }
    }
    return uint2(input.entity_id, (prim_id & 0x003FFFFFu) | ((input.material_id & 0x3FFu) << 22u));
}
