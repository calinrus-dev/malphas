// Two-Phase GPU Frustum + Conservative Hi-Z Indirect Occlusion Culling in Slang.
// Reads split BDA instance/mesh tables and emits VkDrawIndexedIndirectCommand
// packets consumed by vkCmdDrawIndexedIndirectCount (<= 2 CPU draws per frame).

static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;

[[vk::binding(2, 0)]]
Texture2D<float> g_bindless_textures[];

struct CameraData {
    float4x4 view_proj;
    int3     cam_sector_km;
    uint     pad0;
    float3   cam_local_m;
    float    pad1;
};

struct GpuInstanceXform {
    float3x4 world_rel_cam;
    float4   bound_sphere;
};

struct GpuInstanceMeta {
    uint mesh_asset_id;
    uint material_id;
    uint entity_id;
    uint flags;
};

struct GpuMeshAsset {
    uint64_t vertex_pos_bda;
    uint64_t vertex_attr_bda;
    uint64_t index_bda;
    uint64_t meshlet_desc_bda;
    uint64_t meshlet_bounds_bda;
    uint     index_count;
    uint     meshlet_count;
};

struct DrawIndexedIndirectCmd {
    uint index_count;
    uint instance_count;
    uint first_index;
    int  vertex_offset;
    uint first_instance;
};

struct CullHizPush {
    CameraData*             bda_camera;
    GpuInstanceXform*       bda_instances;
    GpuInstanceMeta*        bda_inst_meta;
    GpuMeshAsset*           bda_mesh_assets;
    DrawIndexedIndirectCmd* bda_indirect_cmds;
    uint*                   bda_draw_counts;
    uint*                   bda_vis_flags;
    uint                    instance_count;
    uint                    max_draws;
    uint                    hiz_tex_slot;
    uint                    hiz_width;
    uint                    hiz_height;
    uint                    hiz_mip_count;
    uint                    hiz_valid;
    uint                    phase;
    uint                    vp_x;
    uint                    vp_y;
    uint                    vp_w;
    uint                    vp_h;
    uint                    fb_width;
    uint                    fb_height;
};

[[vk::push_constant]]
ConstantBuffer<CullHizPush> pc;

// Returns: 0 = frustum culled, 1 = visible, 2 = occluded by Hi-Z
uint evaluate_instance_visibility(GpuInstanceXform xf, GpuInstanceMeta meta) {
    // Translucent ALPHA_BLEND instances render in the sorted ForwardAlpha pass, not opaque VisBuffer
    if ((meta.flags & 2u) != 0u) {
        return 0u;
    }
    // Editor gizmos always render (bypass frustum/Hi-Z occlusion for guaranteed handle picking)
    if ((meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
        return 1u;
    }

    float3 center = xf.bound_sphere.xyz;
    float  radius = max(xf.bound_sphere.w, 0.05f);
    float4x4 vp   = pc.bda_camera->view_proj;

    uint out_left   = 0u;
    uint out_right  = 0u;
    uint out_bottom = 0u;
    uint out_top    = 0u;
    uint out_near   = 0u;
    uint out_far    = 0u;

    float min_ndc_x =  1e9f;
    float max_ndc_x = -1e9f;
    float min_ndc_y =  1e9f;
    float max_ndc_y = -1e9f;
    float min_ndc_z =  1.0f;
    bool  crosses_near = false;

    [unroll]
    for (uint c = 0u; c < 8u; ++c) {
        float3 ofs = float3(
            ((c & 1u) != 0u) ? radius : -radius,
            ((c & 2u) != 0u) ? radius : -radius,
            ((c & 4u) != 0u) ? radius : -radius
        );
        float4 clip = mul(vp, float4(center + ofs, 1.0f));
        if (clip.x < -clip.w) out_left   += 1u;
        if (clip.x >  clip.w) out_right  += 1u;
        if (clip.y < -clip.w) out_bottom += 1u;
        if (clip.y >  clip.w) out_top    += 1u;
        if (clip.z <  0.0f)   out_near   += 1u;
        if (clip.z >  clip.w) out_far    += 1u;

        if (clip.w <= 1e-4f || clip.z <= 0.0f) {
            crosses_near = true;
        } else {
            float inv_w = 1.0f / clip.w;
            float3 ndc  = clip.xyz * inv_w;
            min_ndc_x = min(min_ndc_x, ndc.x);
            max_ndc_x = max(max_ndc_x, ndc.x);
            min_ndc_y = min(min_ndc_y, ndc.y);
            max_ndc_y = max(max_ndc_y, ndc.y);
            min_ndc_z = min(min_ndc_z, ndc.z);
        }
    }

    if (out_left == 8u || out_right == 8u || out_bottom == 8u ||
        out_top == 8u || out_near == 8u || out_far == 8u) {
        return 0u;
    }

    if (crosses_near || pc.hiz_valid == 0u || pc.hiz_mip_count == 0u ||
        pc.fb_width == 0u || pc.fb_height == 0u || pc.vp_w == 0u || pc.vp_h == 0u) {
        return 1u;
    }

    // Map clamped NDC rect into full-framebuffer UV space respecting 3D viewport sub-rect
    float u0 = saturate((float(pc.vp_x) + saturate(min_ndc_x * 0.5f + 0.5f) * float(pc.vp_w)) / float(pc.fb_width));
    float u1 = saturate((float(pc.vp_x) + saturate(max_ndc_x * 0.5f + 0.5f) * float(pc.vp_w)) / float(pc.fb_width));
    float v0 = saturate((float(pc.vp_y) + saturate(min_ndc_y * 0.5f + 0.5f) * float(pc.vp_h)) / float(pc.fb_height));
    float v1 = saturate((float(pc.vp_y) + saturate(max_ndc_y * 0.5f + 0.5f) * float(pc.vp_h)) / float(pc.fb_height));

    float span_x = max((u1 - u0) * float(pc.hiz_width),  1.0f);
    float span_y = max((v1 - v0) * float(pc.hiz_height), 1.0f);
    uint  mip    = min(uint(ceil(log2(max(span_x, span_y)))), pc.hiz_mip_count - 1u);

    uint mip_w = max(pc.hiz_width  >> mip, 1u);
    uint mip_h = max(pc.hiz_height >> mip, 1u);
    int  tx0   = clamp(int(floor(u0 * float(mip_w))), 0, int(mip_w - 1u));
    int  tx1   = clamp(int(floor(u1 * float(mip_w))), 0, int(mip_w - 1u));
    int  ty0   = clamp(int(floor(v0 * float(mip_h))), 0, int(mip_h - 1u));
    int  ty1   = clamp(int(floor(v1 * float(mip_h))), 0, int(mip_h - 1u));

    Texture2D<float> hiz = g_bindless_textures[NonUniformResourceIndex(pc.hiz_tex_slot)];
    float z00 = hiz.Load(int3(tx0, ty0, int(mip)));
    float z10 = hiz.Load(int3(tx1, ty0, int(mip)));
    float z01 = hiz.Load(int3(tx0, ty1, int(mip)));
    float z11 = hiz.Load(int3(tx1, ty1, int(mip)));
    float hiz_max_z = max(max(z00, z10), max(z01, z11));

    if (min_ndc_z > hiz_max_z + 1e-4f) {
        return 2u;
    }
    return 1u;
}

void emit_indirect_draw(uint inst_idx, GpuInstanceMeta meta, uint count_slot) {
    uint mesh_id = (meta.mesh_asset_id < 2048u) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh  = pc.bda_mesh_assets[mesh_id];
    GpuMeshAsset mesh0 = pc.bda_mesh_assets[0];
    uint idx_cnt = mesh.index_count;
    if (idx_cnt == 0u) return;

    uint first_idx = (mesh.index_bda >= mesh0.index_bda)
        ? uint((mesh.index_bda - mesh0.index_bda) >> 2u) : 0u;

    uint draw_slot = 0u;
    InterlockedAdd(pc.bda_draw_counts[count_slot], 1u, draw_slot);
    if (draw_slot < pc.max_draws) {
        DrawIndexedIndirectCmd cmd;
        cmd.index_count    = idx_cnt;
        cmd.instance_count = 1u;
        cmd.first_index    = first_idx;
        cmd.vertex_offset  = 0;
        cmd.first_instance = inst_idx;
        pc.bda_indirect_cmds[draw_slot] = cmd;
    }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_cull_phase1(uint3 gid : SV_DispatchThreadID) {
    uint id = gid.x;
    if (id >= pc.instance_count) return;

    GpuInstanceMeta meta = pc.bda_inst_meta[id];
    if (meta.flags == 0u) {
        pc.bda_vis_flags[id] = 0u;
        return;
    }

    uint vis = evaluate_instance_visibility(pc.bda_instances[id], meta);
    pc.bda_vis_flags[id] = vis;

    if (vis == 1u) {
        emit_indirect_draw(id, meta, 0u);
    } else if (vis == 0u) {
        uint prev = 0u;
        InterlockedAdd(pc.bda_draw_counts[2], 1u, prev);
    } else {
        uint prev = 0u;
        InterlockedAdd(pc.bda_draw_counts[3], 1u, prev);
    }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_cull_phase2(uint3 gid : SV_DispatchThreadID) {
    uint id = gid.x;
    if (id >= pc.instance_count) return;
    if (pc.bda_vis_flags[id] != 2u) return;

    GpuInstanceMeta meta = pc.bda_inst_meta[id];
    if (meta.flags == 0u) return;

    uint vis = evaluate_instance_visibility(pc.bda_instances[id], meta);
    if (vis == 1u) {
        pc.bda_vis_flags[id] = 1u;
        emit_indirect_draw(id, meta, 1u);
    }
}
