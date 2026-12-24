// Tier 0 Global 128^3 3-Cascade SDF Clipmap Incremental Builder (Vulkan 1.3 BDA Compute).
// Packs 4 int8 SNORM distance voxels per aligned uint32 word along X (zero atomic contention).
// Total VRAM = 64B header + 3 * 128^3 voxels of 3 bytes (a distance and the slot of the closest instance) = 18.0 MiB.

#include "mesh_flags.slang"
#include "sdf_sample.slang"
#include "mesh_volume.slang"

static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;

struct SdfInstanceXform {
    float3x4 world_rel_cam;
    float4   bound_sphere;
};

struct SdfInstanceMeta {
    uint mesh_asset_id;
    uint material_id;
    uint entity_id;
    uint flags;
};

struct SdfMeshAsset {
    uint64_t vertex_pos_bda;
    uint64_t vertex_attr_bda;
    uint64_t index_bda;
    uint64_t volume_bda;
    uint64_t meshlet_bounds_bda;
    uint     index_count;
    uint     meshlet_count;
};

struct SdfMeshBounds32 {
    float3 min_p;
    uint   proxy_flags;
    float3 max_p;
    float  pad1;
};

struct SdfUpdatePush64 {
    uint64_t          bda_sdf_clipmap;
    SdfInstanceXform* bda_instances;
    SdfInstanceMeta*  bda_inst_meta;
    uint64_t          bda_mesh_assets;
    float3            origin;
    float             base_voxel_size;
    uint              active_instances;
    uint              slice_start;
    uint              slice_count;
    uint              slice_axis;
};

[[vk::push_constant]]
ConstantBuffer<SdfUpdatePush64> spc;

// A group covers 4 x 8 x 8 voxels. Reuse this storage until every slot has been visited.
static const uint SDF_BATCH = 256u;
groupshared uint candidate_flags[SDF_BATCH];
groupshared uint candidates[SDF_BATCH];
groupshared uint candidate_count;

// Distance to an instance, or `max_d` if it has no shape.
float proxy_distance(float3 p, SdfInstanceXform xf, uint mesh_id, uint flags, float vsize, float max_d) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 tr = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float det = dot(c0, n0);
    if (det * det > 1e-12f * dot(c0, c0) * dot(c1, c1) * dot(c2, c2)) {
        float inv_det = 1.0f / det;
        float3 dp = p - tr;
        float3 lp = float3(dot(n0, dp), dot(n1, dp), dot(n2, dp)) * inv_det;
        float sx = length(c0), sy = length(c1), sz = length(c2);
        float min_s = max(min(sx, min(sy, sz)), 0.05f);

        float d;
        if ((flags & MESH_SPHERE_PROXY) != 0u) {
            d = (length(lp) - 0.5f) * min_s;
        } else {
            float3 bmin = float3(-0.5f, -0.5f, -0.5f);
            float3 bmax = float3( 0.5f,  0.5f,  0.5f);
            uint64_t volume = 0ULL;
            uint mid = (mesh_id < 2048u) ? mesh_id : 0u;
            if (spc.bda_mesh_assets != 0ULL) {
                SdfMeshAsset* mtbl = (SdfMeshAsset*)spc.bda_mesh_assets;
                uint64_t mb_bda = mtbl[mid].meshlet_bounds_bda;
                SdfMeshBounds32 mb0 = ((SdfMeshBounds32*)((mb_bda != 0ULL) ? mb_bda : spc.bda_sdf_clipmap))[0];
                if (mb_bda != 0ULL) {
                    bmin = mb0.min_p; bmax = mb0.max_p;
                }
                volume = mtbl[mid].volume_bda;
            }
            // In metres: along each axis, one unit of mesh space is the height of the instance's parallelepiped there.
            float3 height = abs(det) / float3(length(n0), length(n1), length(n2));
            float3 q = abs(lp - 0.5f * (bmin + bmax)) * height - max(0.5f * (bmax - bmin) * height, 0.5f * vsize);
            d = length(max(q, float3(0.0f, 0.0f, 0.0f))) + min(max(q.x, max(q.y, q.z)), 0.0f);
            // The surface is no closer than the box, so the volume matters only where the box beats the rest.
            if (volume != 0ULL && d < max_d && mesh_volume_fits(float3(sx, sy, sz))) {
                float cell;
                d = mesh_volume_distance(volume, lp, cell);
                d = d * cell * min_s - 0.5f * max(vsize, cell * min_s);
            }
        }
        return d;
    }
    return max_d;
}

uint quantize_snorm8_byte(float dist_m, float max_d) {
    float n = clamp(dist_m / max(max_d, 1e-5f), -1.0f, 1.0f);
    int q = clamp(int(round(n * 127.0f)), -127, 127);
    return uint(q) & 0xFFu;
}

// Rebuilds slice_count voxels of every cascade across slice_axis, from slice_start inside the window.
// The cascades are stacked along Z in the dispatch.
[shader("compute")]
[numthreads(1, 8, 8)]
void cs_sdf_clipmap_update(uint3 tid : SV_DispatchThreadID, uint3 lane_id : SV_GroupThreadID, uint gid : SV_GroupIndex) {
    if (spc.bda_sdf_clipmap == 0ULL) return;
    uint depth = (spc.slice_axis == 2u) ? spc.slice_count : 128u;
    uint cascade = tid.z / depth;
    int3 local = int3(tid.x * 4u, tid.y, tid.z % depth);
    local[spc.slice_axis] += int(spc.slice_start);

    if (all(tid == 0u)) {
        SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)spc.bda_sdf_clipmap;
        hdr->origin           = spc.origin;
        hdr->base_voxel_size  = spc.base_voxel_size;
        hdr->dim              = 128u;
        hdr->cascade_count    = 3u;
        hdr->range_voxels     = 8.0f;
        hdr->dirty_slice_idx  = spc.slice_start;
        hdr->active_instances = spc.active_instances;
        hdr->flags            = 1u;
    }

    float vsize = max(spc.base_voxel_size, 0.05f) * float(1u << cascade);
    float max_d = vsize * 8.0f;
    float3 wp = spc.origin + (float3(local) - 63.5f) * vsize;
    float3 half_tile = float3(1.5f, 3.5f, 3.5f) * vsize;
    float3 tile_center = wp - float3(lane_id) * vsize + half_tile;
    float4 best = max_d;
    uint4 closest = SDF_NONE;

    for (uint base = 0u; base < spc.active_instances; base += SDF_BATCH) {
        uint end = min(base + SDF_BATCH, spc.active_instances);
        uint batch_len = end - base;
        // Uniform 4-slot pass per thread avoids divergent workgroup atomics that fault on Lavapipe LLVMpipe.
        for (uint s = gid; s < SDF_BATCH; s += 64u) {
            uint hit = 0u;
            if (s < batch_len) {
                uint j = base + s;
                SdfInstanceMeta m = spc.bda_inst_meta[j];
                if (m.flags != 0u && (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) == 0u &&
                    (m.flags & (MESH_SKYLIGHT | INSTANCE_EMPTY_COVERAGE)) == 0u) {
                    float4 sphere = spc.bda_instances[j].bound_sphere;
                    float3 delta = max(abs(sphere.xyz - tile_center) - half_tile, 0.0f);
                    float radius = max(sphere.w, 0.05f) + max_d;
                    if (dot(delta, delta) <= radius * radius) {
                        hit = 1u;
                    }
                }
            }
            candidate_flags[s] = hit;
            candidates[s] = base;
        }
        GroupMemoryBarrierWithGroupSync();
        if (gid == 0u) {
            uint cnt = 0u;
            for (uint s = 0u; s < batch_len; ++s) {
                if (candidate_flags[s] != 0u) {
                    candidates[cnt] = base + s;
                    cnt += 1u;
                }
            }
            candidate_count = cnt;
        }
        GroupMemoryBarrierWithGroupSync();
        uint count = min(candidate_count, batch_len);
        for (uint k = 0u; k < count; ++k) {
            uint j = candidates[k];
            if (j >= spc.active_instances) continue;
            uint safe_j = (j < spc.active_instances) ? j : 0u;
            SdfInstanceXform xf = spc.bda_instances[safe_j];
            SdfInstanceMeta meta = spc.bda_inst_meta[safe_j];
            float radius = max(xf.bound_sphere.w, 0.05f) + max_d;
            for (uint lane = 0u; lane < 4u; ++lane) {
                float3 p = wp + float3(float(lane) * vsize, 0.0f, 0.0f);
                float3 delta = p - xf.bound_sphere.xyz;
                if (dot(delta, delta) <= radius * radius) {
                    float d = proxy_distance(p, xf, meta.mesh_asset_id, meta.flags, vsize, best[lane]);
                    if (d < best[lane]) {
                        best[lane] = d;
                        closest[lane] = min(safe_j, SDF_NONE);
                    }
                }
            }
        }
        GroupMemoryBarrierWithGroupSync();
    }

    uint packed = 0u;
    for (uint lane = 0u; lane < 4u; ++lane) {
        packed |= quantize_snorm8_byte(best[lane], max_d) << (lane * 8u);
    }

    int3 origin_voxel = int3(round(spc.origin / vsize));
    uint at = sdf_voxel_slot(local + origin_voxel, cascade);
    ((uint*)(spc.bda_sdf_clipmap + 64ULL))[at >> 2u] = packed;
    uint* instances = sdf_instances(spc.bda_sdf_clipmap) + (at >> 1u);
    instances[0] = closest.x | (closest.y << 16u);
    instances[1] = closest.z | (closest.w << 16u);
}
