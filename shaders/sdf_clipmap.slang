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

// A group covers 4 x 8 x 8 voxels. Its threads share the slots of a batch, which fit in 16 KiB with their order.
static const uint SDF_BATCH = 1856u;
static const uint SDF_SLOT_BITS = 11u;
static const uint SDF_CULLED = 0xFFFFFFFFu; // Sorts last. No slot of a batch has all its bits set.
static const float SDF_KEY_STEPS = 1048575.0f; // From zero to the range of the cascade.
groupshared uint near_slots[SDF_BATCH];
groupshared uint near_order[SDF_BATCH];
groupshared uint near_count;
groupshared uint near_limit; // Bits of a distance that no voxel of the group exceeds.

// World space to mesh space, and the box of an instance. In metres: along each axis, one unit of mesh space is the
// height of the instance's parallelepiped there. A volume measures along the edges instead.
struct ProxyFrame {
    float3x3 to_mesh;
    float3   translation;
    float3   scale;
    float3   metres;
    float3   center;
    float3   half_size;
    float    shift;  // The most that the clipmap takes off the distance of a volume.
    float    apron;  // A point farther than this from the box is outside the cells of the volume.
    float    inside; // No cell of the volume holds more than this.
    uint64_t volume;
    MeshVolumeHeader32 cells;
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
    f.scale = float3(length(c0), length(c1), length(c2));
    float3 bmin = float3(-0.5f), bmax = float3(0.5f);
    uint64_t box = 0ULL;
    if (spc.bda_mesh_assets != 0ULL) {
        SdfMeshAsset* asset = (SdfMeshAsset*)spc.bda_mesh_assets + ((mesh_id < 2048u) ? mesh_id : 0u);
        f.volume = asset->volume_bda;
        box = asset->meshlet_bounds_bda;
    }
    if (f.volume != 0ULL) {
        f.cells = ((MeshVolumeHeader32*)f.volume)[0];
        float cell = f.cells.cell, widest = cell * max(f.scale.x, max(f.scale.y, f.scale.z));
        bmin = f.cells.origin + MESH_VOLUME_MARGIN * cell;
        bmax = f.cells.origin + (float3(f.cells.dim - 1u) - MESH_VOLUME_MARGIN) * cell;
        f.metres = f.scale;
        f.shift  = 0.5f * max(vsize, widest);
        f.apron  = MESH_VOLUME_MARGIN * cell * length(f.scale);
        f.inside = (f.cells.cuts != 0u ? 32.0f : 8.0f) * widest;
    } else {
        if (box != 0ULL) {
            bmin = ((SdfMeshBounds32*)box)->min_p;
            bmax = ((SdfMeshBounds32*)box)->max_p;
        }
        f.metres = abs(det) / float3(length(n0), length(n1), length(n2));
    }
    f.center = 0.5f * (bmin + bmax);
    f.half_size = 0.5f * (bmax - bmin) * f.metres;
    if (f.volume == 0ULL) f.half_size = max(f.half_size, 0.5f * vsize);
    return true;
}

float box_distance(float3 q) {
    return length(max(q, 0.0f)) + min(max(q.x, max(q.y, q.z)), 0.0f);
}

// Bounds of the distances that the clipmap gets from an instance within `reach` of p, in world space. Outside its cells, a
// volume gives at least the distance to its box.
float2 distance_bounds(ProxyFrame f, float3 p, float3 reach) {
    float3 at = abs(mul(f.to_mesh, p - f.translation) - f.center) * f.metres - f.half_size;
    float3 span = mul(abs(f.to_mesh), reach) * f.metres;
    float low = box_distance(at - span);
    if (f.volume != 0ULL && low <= f.apron) low = 0.0f;
    return float2(low - f.shift, max(length(max(at + span, 0.0f)), f.inside));
}

// mesh_volume_metres without cuts, for the four voxels from p on. No branch parts them, so that their reads wait together.
float4 volume_row(ProxyFrame f, float3 p, float vsize) {
    uint* cells = (uint*)(f.volume + 32ULL);
    float3 last = float3(f.cells.dim - 1u), metres = f.scale * f.cells.cell;
    uint row = f.cells.dim.x, slice = f.cells.dim.x * f.cells.dim.y;
    float cell = min(metres.x, min(metres.y, metres.z));
    float4 d;
    [unroll]
    for (uint lane = 0u; lane < 4u; ++lane) {
        float3 lp = mul(f.to_mesh, p + float3(float(lane) * vsize, 0.0f, 0.0f) - f.translation);
        float3 g = (lp - f.cells.origin) / f.cells.cell, q = clamp(g, 0.0f, last - 1e-3f), away = abs(g - q) * metres;
        uint3 i = uint3(q);
        float stored = mesh_volume_plain(cells, i.z * slice + i.y * row + i.x, row, slice, q - float3(i)) * cell;
        float box = length(max(max(MESH_VOLUME_MARGIN - g, g - (last - MESH_VOLUME_MARGIN)), 0.0f) * metres);
        d[lane] = all(away == 0.0f) ? stored : max(box, stored - length(away));
    }
    return d - 0.5f * max(vsize, cell);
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
    float slack = 0.001f * max_d;

    for (uint base = 0u; base < spc.active_instances; base += SDF_BATCH) {
        if (gid == 0u) {
            near_count = 0u;
            if (base == 0u) near_limit = asuint(max_d);
        }
        GroupMemoryBarrierWithGroupSync();
        uint end = min(base + SDF_BATCH, spc.active_instances);
        for (uint first = base + gid; first < end; first += 256u) {
            // Four reads in flight at once, so no branch between them.
            bool4 near;
            [unroll]
            for (uint k = 0u; k < 4u; ++k) {
                uint j = first + k * 64u;
                float4 sphere = loadAligned<16>(&spc.bda_instances[min(j, end - 1u)].bound_sphere);
                float3 delta = max(abs(sphere.xyz - tile_center) - half_tile, 0.0f);
                float radius = max(sphere.w, 0.05f) + max_d;
                near[k] = (j < end) & (dot(delta, delta) <= radius * radius);
            }
            for (uint k = 0u; k < 4u; ++k) {
                if (!near[k]) continue;
                uint at;
                InterlockedAdd(near_count, 1u, at);
                near_slots[at] = first + k * 64u;
            }
        }
        GroupMemoryBarrierWithGroupSync();
        uint count = near_count;
        for (uint i = gid; i < count; i += 64u) {
            uint j = near_slots[i];
            near_slots[i] = SDF_CULLED;
            near_order[i] = SDF_CULLED;
            SdfInstanceMeta m = spc.bda_inst_meta[j];
            if (m.flags == 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
                (m.flags & (MESH_SKYLIGHT | INSTANCE_EMPTY_COVERAGE)) != 0u) continue;
            uint key = 0u;
            if ((m.flags & MESH_SPHERE_PROXY) == 0u) {
                ProxyFrame f;
                if (!proxy_frame(j, m.mesh_asset_id, vsize, f)) continue;
                float2 bounds = distance_bounds(f, tile_center, half_tile);
                if (bounds.x > max_d + slack) continue;
                key = uint(clamp(bounds.x / max_d + 1.0f, 0.0f, 2.0f) * SDF_KEY_STEPS);
                // Voxels out of the bounding sphere and its range skip the instance.
                float4 sphere = loadAligned<16>(&spc.bda_instances[j].bound_sphere);
                float radius = max(sphere.w, 0.05f) + max_d;
                if (length(abs(sphere.xyz - tile_center) + half_tile) < radius) InterlockedMin(near_limit, asuint(bounds.y));
            }
            near_slots[i] = (key << SDF_SLOT_BITS) | (j - base);
        }
        GroupMemoryBarrierWithGroupSync();
        // Closest first, so that the rest is soon out of reach.
        // Culled slots keep their pre-filled SDF_CULLED sentinel to avoid concurrent writes to near_order.
        for (uint i = gid; i < count; i += 64u) {
            uint entry = near_slots[i];
            if (entry == SDF_CULLED) continue;
            uint rank = 0u;
            for (uint k = 0u; k < count; ++k) rank += (near_slots[k] < entry) ? 1u : 0u;
            near_order[rank] = entry;
        }
        float limit = asfloat(near_limit);
        GroupMemoryBarrierWithGroupSync();
        for (uint i = 0u; i < count; ++i) {
            uint entry = near_order[i], key = entry >> SDF_SLOT_BITS, j = base + (entry & ((1u << SDF_SLOT_BITS) - 1u));
            if (entry == SDF_CULLED) break;
            float far = min(max(max(best.x, best.y), max(best.z, best.w)), limit) + slack;
            if (key != 0u && (float(key) / SDF_KEY_STEPS - 1.0f) * max_d > far) break;
            float4 sphere = loadAligned<16>(&spc.bda_instances[j].bound_sphere);
            SdfInstanceMeta meta = spc.bda_inst_meta[j];
            ProxyFrame f;
            if (!proxy_frame(j, meta.mesh_asset_id, vsize, f)) continue;
            bool ball = (meta.flags & MESH_SPHERE_PROXY) != 0u;
            float3 half_row = float3(half_tile.x, 0.0f, 0.0f);
            if (!ball && distance_bounds(f, wp + half_row, half_row).x > far) continue;
            float4 d;
            bool fast_volume = false;
            if (!ball) {
                if (f.volume != 0ULL) {
                    if (f.cells.cuts == 0u) fast_volume = true;
                }
            }
            if (fast_volume) {
                d = volume_row(f, wp, vsize);
            } else {
                [unroll]
                for (uint lane = 0u; lane < 4u; ++lane) {
                    float3 lp = mul(f.to_mesh, wp + float3(float(lane) * vsize, 0.0f, 0.0f) - f.translation);
                    if (ball) {
                        d[lane] = (length(lp) - 0.5f) * max(min(f.scale.x, min(f.scale.y, f.scale.z)), 0.05f);
                    } else if (f.volume != 0ULL) {
                        float cell;
                        d[lane] = mesh_volume_metres(f.volume, lp, f.scale, cell);
                        d[lane] -= 0.5f * max(vsize, cell);
                    } else {
                        d[lane] = box_distance(abs(lp - f.center) * f.metres - f.half_size);
                    }
                }
            }
            float3 to = wp - sphere.xyz;
            float4 along = to.x + float4(0.0f, 1.0f, 2.0f, 3.0f) * vsize;
            float radius = max(sphere.w, 0.05f) + max_d;
            // On a tie the lower slot wins, in whatever order they come.
            bool4 won = (along * along + dot(to.yz, to.yz) <= radius * radius) & (d < max_d) &
                        ((d < best) | ((d == best) & (j < closest)));
            best = select(won, d, best);
            closest = select(won, uint4(min(j, SDF_NONE)), closest);
        }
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
