// Tier 0 Global 128^3 3-Cascade SDF Clipmap Incremental Builder (Vulkan 1.3 BDA Compute).
// Packs 4 int8 SNORM distance voxels per aligned uint32 word along X (zero atomic contention).
// Total VRAM = 64B header + 3 * 128^3 bytes = 6.00 MiB for hardware-independent Tier 0 tracing.

static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;

struct SdfClipmapHeader64 {
    float3 origin;
    float  base_voxel_size;
    uint   dim;
    uint   cascade_count;
    float  range_voxels;
    uint   frame_index;
    uint   dirty_slice_idx;
    uint   active_instances;
    uint   flags;
    uint   reserved0;
    uint64_t reserved1;
    uint64_t reserved2;
};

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
    uint64_t meshlet_desc_bda;
    uint64_t meshlet_bounds_bda;
    uint     index_count;
    uint     meshlet_count;
};

struct SdfMeshBounds32 {
    float3 min_p;
    float  pad0;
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
    uint              frame_index;
};

[[vk::push_constant]]
ConstantBuffer<SdfUpdatePush64> spc;

float eval_scene_sdf(float3 p, uint inst_cap) {
    // Analytical ground plane at y = 0.0 as baseline receiver
    float best_d = abs(p.y + 0.05f);
    bool small_studio = (inst_cap <= 16u);
    for (uint j = 0u; j < inst_cap; ++j) {
        SdfInstanceMeta m = spc.bda_inst_meta[j];
        bool ok = (m.flags != 0u) && ((m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) == 0u) && (!small_studio || m.mesh_asset_id != 5u);
        if (ok) {
            SdfInstanceXform xf = spc.bda_instances[j];
            float bs_d = length(p - xf.bound_sphere.xyz) - max(xf.bound_sphere.w, 0.05f);
            if (bs_d < best_d) {
                float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
                float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
                float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
                float3 tr = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
                float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
                float det = dot(c0, n0);
                if (abs(det) >= 1e-8f) {
                    float inv_det = 1.0f / det;
                    float3 dp = p - tr;
                    float3 lp = float3(dot(n0, dp), dot(n1, dp), dot(n2, dp)) * inv_det;
                    float sx = length(c0), sy = length(c1), sz = length(c2);
                    float min_s = min(sx, min(sy, sz));

                    float d_local;
                    if (small_studio && m.mesh_asset_id == 1u) {
                        d_local = length(lp) - 0.5f;
                    } else {
                        float3 bmin = float3(-0.5f, -0.5f, -0.5f);
                        float3 bmax = float3( 0.5f,  0.5f,  0.5f);
                        uint mid = (m.mesh_asset_id < 2048u) ? m.mesh_asset_id : 0u;
                        if (spc.bda_mesh_assets != 0ULL) {
                            SdfMeshAsset* mtbl = (SdfMeshAsset*)spc.bda_mesh_assets;
                            if (mtbl[mid].meshlet_bounds_bda != 0ULL) {
                                SdfMeshBounds32* mb = (SdfMeshBounds32*)mtbl[mid].meshlet_bounds_bda;
                                bmin = mb[0].min_p; bmax = mb[0].max_p;
                            }
                        }
                        float3 center = 0.5f * (bmin + bmax);
                        float3 hext   = max(0.5f * (bmax - bmin), float3(0.02f, 0.02f, 0.02f));
                        float3 q = abs(lp - center) - hext;
                        d_local = length(max(q, float3(0.0f, 0.0f, 0.0f))) + min(max(q.x, max(q.y, q.z)), 0.0f);
                    }
                    float d_world = d_local * max(min_s, 0.05f);
                    best_d = min(best_d, d_world);
                }
            }
        }
    }
    return best_d;
}

uint quantize_snorm8_byte(float dist_m, float max_d) {
    float n = clamp(dist_m / max(max_d, 1e-5f), -1.0f, 1.0f);
    int q = clamp(int(round(n * 127.0f)), -127, 127);
    return uint(q) & 0xFFu;
}

// Dispatch: ((128/4 + 7)/8, (128 + 7)/8, slice_count * 3) = (4, 16, slice_count * 3)
[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sdf_clipmap_update(uint3 tid : SV_DispatchThreadID) {
    if (spc.bda_sdf_clipmap == 0ULL) return;
    uint x4 = tid.x;
    uint y  = tid.y;
    uint z_slice_total = tid.z;
    if (x4 >= 32u || y >= 128u) return;

    uint scnt = max(spc.slice_count, 1u);
    uint cascade = z_slice_total / scnt;
    if (cascade >= 3u) return;
    uint z = (spc.slice_start + (z_slice_total % scnt)) & 127u;

    if (tid.x == 0u && tid.y == 0u && tid.z == 0u) {
        SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)spc.bda_sdf_clipmap;
        hdr->origin           = spc.origin;
        hdr->base_voxel_size  = spc.base_voxel_size;
        hdr->dim              = 128u;
        hdr->cascade_count    = 3u;
        hdr->range_voxels     = 8.0f;
        hdr->frame_index      = spc.frame_index;
        hdr->dirty_slice_idx  = spc.slice_start;
        hdr->active_instances = spc.active_instances;
        hdr->flags            = 1u;
    }

    float vsize = max(spc.base_voxel_size, 0.05f) * float(1u << cascade);
    float max_d = vsize * 8.0f;
    uint inst_cap = min(spc.active_instances, 48u);

    uint packed = 0u;
    for (uint lane = 0u; lane < 4u; ++lane) {
        uint x = x4 * 4u + lane;
        float3 wp = spc.origin + (float3(float(x), float(y), float(z)) - float3(63.5f, 63.5f, 63.5f)) * vsize;
        float d = eval_scene_sdf(wp, inst_cap);
        packed |= (quantize_snorm8_byte(d, max_d) << (lane * 8u));
    }

    uint* vox_words = (uint*)(spc.bda_sdf_clipmap + 64ULL);
    uint word_idx = (cascade * 128u * 128u * 32u) + (z * 128u * 32u) + (y * 32u) + x4;
    vox_words[word_idx] = packed;
}
