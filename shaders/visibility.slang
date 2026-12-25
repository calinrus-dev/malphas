// Single-pass Visibility Buffer Rasterizer (Indirect BDA + Bindless ALPHA_MASK Cutout).
// Output attachment: R32G32_UINT (x = entity_id, y = prim_id[21:0] | material_id[9:0] << 22) + D32_SFLOAT.
// Entity ID partition:
//   bit 31 (0x80000000): GPU_SWARM instance ID
//   bit 30 (0x40000000): EDITOR_GIZMO handle ID (unlit axis tint + always-on-top depth bias)
//   bits 0..29         : CPU_HOT entity ID

#include "scene_common.slang"

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

#include "alpha_mask.slang"

struct VSOut {
    float4 sv_pos : SV_Position;
    float2 uv : TEXCOORD0;
    nointerpolation uint entity_id : ENTITY_ID;
    nointerpolation uint material_id : MATERIAL_ID;
};

[shader("vertex")]
VSOut vs_main(uint vertex_id : SV_VulkanVertexID, uint inst_idx : SV_VulkanInstanceID) {
    // Culling emits one instance per draw at vertex_offset 0 and drops slots with flags == 0.
    GpuInstanceMeta meta = pc.bda_inst_meta[inst_idx];
    float3x4 world_rel_cam = pc.bda_instances[inst_idx].world_rel_cam;
    float4x4 view_proj = pc.bda_camera->view_proj;
    uint mesh_id = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset* mesh = pc.bda_mesh_assets + mesh_id;
    uint64_t pos_bda = mesh->vertex_pos_bda;
    uint64_t attr_bda = mesh->vertex_attr_bda;
    float3 local_p = ((float3*)pos_bda)[vertex_id];
    float2 local_uv = float2(0.0f, 0.0f);
    // Keep this branch: an unconditional fetch makes the Bistro raster 13 % slower on NVIDIA 580.82.
    if (attr_bda != 0ULL) local_uv = ((GpuVertexAttr32*)attr_bda)[vertex_id].uv;
    float3 rel_p = mul(world_rel_cam, float4(local_p, 1.0f));
    float4 clip = mul(view_proj, float4(rel_p, 1.0f));

    // Editor 3D gizmos render always-on-top inside the depth range [0.001, 0.02] while keeping self-occlusion
    if ((meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u && clip.w > 1e-4f) {
        float ndc_z = saturate(clip.z / clip.w);
        clip.z = (0.001f + ndc_z * 0.015f) * clip.w;
    }

    VSOut o;
    o.sv_pos = clip;
    o.uv = local_uv;
    o.entity_id = meta.entity_id;
    // Voxel instances carry 32-bit ARGB in meta.material_id; bit 31 tells fs_main to skip alpha-mask table lookup.
    o.material_id = ((meta.flags & INSTANCE_VOXEL_ARGB) != 0u) ? 0x80000000u : meta.material_id;
    return o;
}

[shader("fragment")]
uint2 fs_main(VSOut input, uint prim_id : SV_PrimitiveID) : SV_Target0 {
    if ((input.material_id & 0x80000000u) == 0u) {
        SiriusGlobalsGPU* scene = pc.bda_sirius_globals;
        GpuMaterialTexInfo16 info = (GpuMaterialTexInfo16)0;
        if (scene != nullptr) {
            // Scene flag 4 marks a frame with per-entity surfaces. Without it the material alone sets the coverage.
            if ((scene[0].flags & 4u) != 0u) info = surface_coverage(scene, input.material_id, input.entity_id);
            else info = mask_material(scene, input.material_id);
        }
        if (!mask_solid(info, input.uv)) discard;
    }
    return uint2(input.entity_id, (prim_id & 0x003FFFFFu) | ((input.material_id & 0x3FFu) << 22u));
}
