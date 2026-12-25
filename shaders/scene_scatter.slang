// Compute Scatter Shader: applies sequential write-only DirtyXformPackets from UploadRing[fi]
// directly into DEVICE_LOCAL GpuInstanceXform + GpuInstanceMeta tables and emits prev + curr
// DirtyWorldAabbs using GpuMeshAsset bounds (fallback [-0.5, 0.5]^3) for Sirius GI invalidation.

#include "mesh_flags.slang"

#include "scene_common.slang"

struct DirtyXformPacket {
    float3x4 world_rel_cam; // 48 B
    float4   bound_sphere;  // 16 B
    uint     gpu_slot;      // 4 B
    uint     mesh_asset_id; // 4 B
    uint     material_id;   // 4 B
    uint     entity_id;     // 4 B
};

struct DirtyWorldAabb {
    float3 min_p;
    uint   gpu_slot;
    float3 max_p;
    uint   flags;
};

struct ScatterPushConstants {
    DirtyXformPacket* bda_upload_ring;
    GpuInstanceXform* bda_inst_xform;
    GpuInstanceMeta*  bda_inst_meta;
    DirtyWorldAabb*   bda_dirty_aabbs;
    GpuMeshAsset*     bda_mesh_assets;
    uint              packet_count;
    uint              max_instances;
    uint              max_mesh_assets;
    uint              max_dirty_aabbs;
    SiriusGlobalsGPU* bda_sirius_globals;
};

[[vk::push_constant]]
ConstantBuffer<ScatterPushConstants> spc;

uint load_mesh_local_bounds(uint mesh_id, out float3 local_min, out float3 local_max) {
    local_min = float3(-0.5f, -0.5f, -0.5f);
    local_max = float3(0.5f, 0.5f, 0.5f);
    if (spc.bda_mesh_assets == nullptr || mesh_id >= spc.max_mesh_assets) {
        return 0u;
    }
    GpuMeshAsset asset = spc.bda_mesh_assets[mesh_id];
    if (asset.meshlet_bounds_bda == 0ULL) {
        return 0u;
    }
    GpuMeshBounds32* b = (GpuMeshBounds32*)asset.meshlet_bounds_bda;
    float3 mn = b[0].min_p;
    float3 mx = b[0].max_p;
    float3 ext = mx - mn;
    if (all(mx >= mn) && any(ext > float3(0.0f, 0.0f, 0.0f))) {
        local_min = mn;
        local_max = mx;
    }
    return b[0].proxy_flags & (MESH_SPHERE_PROXY | MESH_SKYLIGHT);
}

// Exact Arvo transformed world AABB for arbitrary local bounds [local_min, local_max]
void arvo_world_aabb(
    float3x4 m,
    float3 local_min,
    float3 local_max,
    out float3 out_min,
    out float3 out_max
) {
    float3 c0 = float3(m[0][0], m[1][0], m[2][0]);
    float3 c1 = float3(m[0][1], m[1][1], m[2][1]);
    float3 c2 = float3(m[0][2], m[1][2], m[2][2]);
    float3 t  = float3(m[0][3], m[1][3], m[2][3]);

    float3 lcenter = 0.5f * (local_min + local_max);
    float3 lhalf   = 0.5f * (local_max - local_min);
    float3 wcenter = t + c0 * lcenter.x + c1 * lcenter.y + c2 * lcenter.z;
    float3 whalf   = abs(c0) * lhalf.x + abs(c1) * lhalf.y + abs(c2) * lhalf.z;
    out_min = wcenter - whalf;
    out_max = wcenter + whalf;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_apply_dirty_instances(uint3 tid : SV_DispatchThreadID) {
    uint idx = tid.x;
    if (idx >= spc.packet_count) {
        return;
    }

    DirtyXformPacket pkt = loadAligned<16>(spc.bda_upload_ring + idx);
    uint slot = pkt.gpu_slot;
    if (slot >= spc.max_instances) {
        return;
    }

    // Snapshot previous transform/meta before overwriting so Sirius invalidates vacated volume too
    GpuInstanceXform prev_xf   = loadAligned<16>(spc.bda_inst_xform + slot);
    GpuInstanceMeta  prev_meta = loadAligned<16>(spc.bda_inst_meta + slot);

    uint curr_mesh_id = (pkt.mesh_asset_id < spc.max_mesh_assets) ? pkt.mesh_asset_id : 0u;
    GpuInstanceMeta meta;
    meta.mesh_asset_id = curr_mesh_id;
    meta.material_id   = pkt.material_id & 0x7FFFFFFFu;
    meta.entity_id     = pkt.entity_id;
    meta.flags         = 1u | (((pkt.material_id & 0x80000000u) != 0u) ? 2u : 0u);
    float3 curr_lmin, curr_lmax, curr_wmin, curr_wmax;
    meta.flags |= load_mesh_local_bounds(curr_mesh_id, curr_lmin, curr_lmax);
    uint flags = surface_coverage(spc.bda_sirius_globals, meta.material_id, meta.entity_id).flags;
    uint authored = surface_draw_flags(spc.bda_sirius_globals, meta.entity_id);
    if ((authored & (MAT_FLAG_ALPHA_BLEND | MAT_FLAG_TRANSMISSION)) != 0u) meta.flags |= 2u;
    if ((flags & (MAT_FLAG_ALPHA_MASK | MAT_FLAG_ALPHA_BLEND)) != 0u) {
        meta.flags |= INSTANCE_ALPHA_TEST;
        float max_alpha = (flags & MAT_FLAG_EMPTY_ALPHA) != 0u ? 0.0f : 1.0f;
        if (!coverage_solid(flags, max_alpha)) meta.flags |= INSTANCE_EMPTY_COVERAGE;
    }
    if (pkt.bound_sphere.w == 0.0f) meta.flags = 0u;  // Hidden or without size
    storeAligned<16>(spc.bda_inst_meta + slot, meta);
    arvo_world_aabb(pkt.world_rel_cam, curr_lmin, curr_lmax, curr_wmin, curr_wmax);

    // The packet only knows the position and scale. Culling needs the sphere around the mesh.
    GpuInstanceXform xf;
    xf.world_rel_cam = pkt.world_rel_cam;
    xf.bound_sphere  = float4(0.5f * (curr_wmin + curr_wmax), 0.5f * length(curr_wmax - curr_wmin));
    storeAligned<16>(spc.bda_inst_xform + slot, xf);

    DirtyWorldAabb curr_aabb;
    curr_aabb.min_p    = curr_wmin;
    curr_aabb.gpu_slot = slot;
    curr_aabb.max_p    = curr_wmax;
    curr_aabb.flags    = min(meta.flags, 1u);

    DirtyWorldAabb prev_aabb;
    prev_aabb.min_p    = curr_wmin;
    prev_aabb.gpu_slot = slot;
    prev_aabb.max_p    = curr_wmax;
    prev_aabb.flags    = 0u;

    if (prev_meta.flags != 0u) {
        uint prev_mesh_id = (prev_meta.mesh_asset_id < spc.max_mesh_assets) ? prev_meta.mesh_asset_id : 0u;
        float3 prev_lmin, prev_lmax, prev_wmin, prev_wmax;
        load_mesh_local_bounds(prev_mesh_id, prev_lmin, prev_lmax);
        arvo_world_aabb(prev_xf.world_rel_cam, prev_lmin, prev_lmax, prev_wmin, prev_wmax);
        prev_aabb.min_p = prev_wmin;
        prev_aabb.max_p = prev_wmax;
        prev_aabb.flags = 1u;
    }

    uint out_cap = (spc.max_dirty_aabbs > 0u) ? spc.max_dirty_aabbs : (spc.packet_count * 2u);
    uint base_out = idx * 2u;
    if (base_out + 1u < out_cap) {
        storeAligned<16>(spc.bda_dirty_aabbs + base_out, prev_aabb);
        storeAligned<16>(spc.bda_dirty_aabbs + base_out + 1u, curr_aabb);
    } else if (idx < out_cap) {
        DirtyWorldAabb merged = curr_aabb;
        if (prev_aabb.flags != 0u) {
            merged.min_p = min(prev_aabb.min_p, curr_aabb.min_p);
            merged.max_p = max(prev_aabb.max_p, curr_aabb.max_p);
            merged.flags = 1u;
        }
        storeAligned<16>(spc.bda_dirty_aabbs + idx, merged);
    }
}
