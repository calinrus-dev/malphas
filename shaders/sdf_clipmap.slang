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

// A group covers 4 x 8 x 8 voxels. Each thread culls up to 32 slots into one word.
static const uint SDF_BATCH = 2048u;
groupshared uint near_slots[64];

// World space to mesh space, and the box of an instance. In metres: along each axis, one unit of mesh space is the
// height of the instance's parallelepiped there.
struct ProxyFrame {
    float3x3 to_mesh;
    float3   translation;
    float3   scale;
    float3   height;
    float3   center;
    float3   half_size;
    uint64_t volume;
};

bool proxy_frame(uint j, uint mesh_id, float vsize, out ProxyFrame f) {
    f = (ProxyFrame)0;
    // Four packed columns. Scalar layout alone would promise the driver only 4-byte alignment.
    float4* at = (float4*)(spc.bda_instances + j);
    float4 a = loadAligned<16>(at), b = loadAligned<16>(at + 1), c = loadAligned<16>(at + 2);
    float3 c0 = a.xyz, c1 = float3(a.w, b.xy), c2 = float3(b.zw, c.x);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float det = dot(c0, n0);
    if (det * det <= 1e-12f * dot(c0, c0) * dot(c1, c1) * dot(c2, c2)) return false;
    f.to_mesh = float3x3(n0, n1, n2) * (1.0f / det);
    f.translation = c.yzw;
    f.height = abs(det) / float3(length(n0), length(n1), length(n2));
    f.scale = float3(length(c0), length(c1), length(c2));
    float3 bmin = float3(-0.5f), bmax = float3(0.5f);
    if (spc.bda_mesh_assets != 0ULL) {
        SdfMeshAsset* asset = (SdfMeshAsset*)spc.bda_mesh_assets + ((mesh_id < 2048u) ? mesh_id : 0u);
        uint64_t box = asset->meshlet_bounds_bda;
        if (box != 0ULL) {
            bmin = ((SdfMeshBounds32*)box)->min_p;
            bmax = ((SdfMeshBounds32*)box)->max_p;
        }
        f.volume = asset->volume_bda;
    }
    f.center = 0.5f * (bmin + bmax);
    f.half_size = max(0.5f * (bmax - bmin) * f.height, 0.5f * vsize);
    return true;
}

float box_distance(float3 q) {
    return length(max(q, 0.0f)) + min(max(q.x, max(q.y, q.z)), 0.0f);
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
        uint share = min((spc.active_instances - base + 63u) >> 6u, 32u); // slots of each thread
        uint first = base + gid * share, found = 0u;
        for (uint j = first; j < min(first + share, spc.active_instances); ++j) {
            float4 sphere = loadAligned<16>(&spc.bda_instances[j].bound_sphere);
            float3 delta = max(abs(sphere.xyz - tile_center) - half_tile, 0.0f);
            float radius = max(sphere.w, 0.05f) + max_d;
            if (dot(delta, delta) > radius * radius) continue;
            SdfInstanceMeta m = spc.bda_inst_meta[j];
            if (m.flags == 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
                (m.flags & (MESH_SKYLIGHT | INSTANCE_EMPTY_COVERAGE)) != 0u) continue;
            if ((m.flags & MESH_SPHERE_PROXY) == 0u) {
                ProxyFrame f;
                if (!proxy_frame(j, m.mesh_asset_id, vsize, f)) continue;
                if (f.volume == 0ULL) {
                    float3 at = abs(mul(f.to_mesh, tile_center - f.translation) - f.center) * f.height;
                    float3 reach = mul(abs(f.to_mesh), half_tile) * f.height;
                    // No voxel of the tile is closer to the box than this.
                    if (box_distance(at - reach - f.half_size) > max_d * 1.001f) continue;
                }
            }
            found |= 1u << (j - first);
        }
        near_slots[gid] = found;
        GroupMemoryBarrierWithGroupSync();
        for (uint w = 0u; w < 64u; ++w) {
            for (uint bits = near_slots[w]; bits != 0u; bits &= bits - 1u) {
                uint j = base + w * share + firstbitlow(bits);
                float4 sphere = loadAligned<16>(&spc.bda_instances[j].bound_sphere);
                SdfInstanceMeta meta = spc.bda_inst_meta[j];
                ProxyFrame f;
                if (!proxy_frame(j, meta.mesh_asset_id, vsize, f)) continue;
                if ((meta.flags & MESH_SPHERE_PROXY) == 0u) {
                    if (f.volume == 0ULL) {
                        // The same for the four voxels of this thread and the farthest distance they still hold.
                        float3 half_row = float3(half_tile.x, 0.0f, 0.0f);
                        float3 row = abs(mul(f.to_mesh, wp + half_row - f.translation) - f.center) * f.height;
                        float3 span = abs(mul(f.to_mesh, half_row)) * f.height;
                        float far = max(max(best.x, best.y), max(best.z, best.w));
                        if (box_distance(row - span - f.half_size) > far + 0.001f * max_d) continue;
                    }
                }
                float radius = max(sphere.w, 0.05f) + max_d;
                for (uint lane = 0u; lane < 4u; ++lane) {
                    float3 p = wp + float3(float(lane) * vsize, 0.0f, 0.0f);
                    float3 delta = p - sphere.xyz;
                    if (dot(delta, delta) > radius * radius) continue;
                    float3 lp = mul(f.to_mesh, p - f.translation);
                    float d;
                    if ((meta.flags & MESH_SPHERE_PROXY) != 0u) {
                        d = (length(lp) - 0.5f) * max(min(f.scale.x, min(f.scale.y, f.scale.z)), 0.05f);
                    } else {
                        if (f.volume != 0ULL) {
                            float cell;
                            d = mesh_volume_metres(f.volume, lp, f.scale, cell);
                            d -= 0.5f * max(vsize, cell);
                        } else {
                            d = box_distance(abs(lp - f.center) * f.height - f.half_size);
                        }
                    }
                    if (d < best[lane]) {
                        best[lane] = d;
                        closest[lane] = min(j, SDF_NONE);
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
