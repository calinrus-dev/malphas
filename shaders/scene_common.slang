// Shared GPU Scene & Sirius RCPG Lookup Structures (Vulkan 1.3 Scalar-Layout BDA).
// Included by visibility.slang, visibility_resolve.slang, and sirius_guide.slang.

#ifndef MALPHAS_SCENE_COMMON_SLANG
#define MALPHAS_SCENE_COMMON_SLANG

static const float PI          = 3.14159265358979323846f;
static const float INV_FOUR_PI = 0.07957747154594766788f;
static const float QUARTER_PI  = 0.78539816339744830962f;

static const uint VIS_ENTITY_GPU_SWARM_BIT    = 0x80000000u;
static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;
static const uint VIS_ENTITY_ID_MASK          = 0x3FFFFFFFu;

static const uint SIRIUS_FLAG_GUIDING      = 1u;
static const uint SIRIUS_FLAG_OUTDOOR_SKY  = 2u;
static const uint SIRIUS_FLAG_SMALL_STUDIO = 4u;

static const uint MAX_MESH_ASSETS_GPU   = 2048u;
static const uint MAX_GPU_MATERIALS_GPU = 512u;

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

struct GpuVertexAttr32 {
    float3 normal;
    float2 uv;
    float3 tangent;
};

struct GpuMaterial32 {
    float3 albedo;
    float  roughness;
    float3 emissive;
    float  metallic;
};

struct GpuMeshBounds32 {
    float3 min_p;
    float  pad0;
    float3 max_p;
    float  pad1;
};

struct GpuMaterialTexInfo16 {
    uint  albedo_slot;
    uint  nrm_arm_slot;
    float uv_scale;
    uint  flags;
};

struct SiriusGlobalsGPU {
    uint64_t bda_dirty_aabbs;
    uint64_t bda_guide_readback;
    uint64_t bda_radiance_staging;
    uint64_t bda_materials;
    float    base_cell_size;
    float    inv_base_cell_size;
    float    ema_min_alpha;
    float    defensive_bsdf_prob;
    uint     dirty_aabb_count;
    uint     active_instance_count;
    uint     total_cell_count;
    uint     bucket_mask;
    uint     invalidation_sample_cap;
    uint     ema_warmup_samples;
    uint     min_guide_samples;
    uint     lru_evict_age;
    float3   origin;
    uint     cascade_count;
    uint     selected_entity_id;
    uint     frame_index;
    uint     flags;
    uint     staging_count;
    uint4    pad; // x=material_count, y=(vp_x | vp_y<<16), z=(vp_w | vp_h<<16), w=inst_cap
};

struct FramePushConstants128 {
    CameraData*       bda_camera;
    GpuInstanceXform* bda_instances;
    GpuInstanceMeta*  bda_inst_meta;
    uint64_t          bda_light_guides;
    GpuMeshAsset*     bda_mesh_assets;
    uint64_t          bda_sdf_clipmap;
    SiriusGlobalsGPU* bda_sirius_globals;
    uint*             bda_pick_readback;
    uint              fb_width;
    uint              fb_height;
    uint              frame_index;
    uint              ui_primitive_count;
    uint              light_guide_bucket_mask;
    uint              ray_tier;
    uint              sirius_guiding_enabled;
    uint              cursor_packed_xy;
    float3            sun_dir;
    float             sun_illuminance_lux;
    float             exposure_ev100;
    uint3             pad;
};

struct LightGuideCellVis {
    uint64_t key;
    uint     count_and_age;
    uint4    bins_packed_rows;
    uint     radiance_rgb9e5;
};

struct LightGuideBucketVis {
    LightGuideCellVis slots[4];
};

float3 unpack_rgb9e5_vis(uint p) {
    if (p == 0u) return float3(0.0f, 0.0f, 0.0f);
    int exp_s = int((p >> 27u) & 0x1Fu) - 15 - 9;
    float scale = exp2(float(exp_s));
    return float3(float(p & 0x1FFu), float((p >> 9u) & 0x1FFu), float((p >> 18u) & 0x1FFu)) * scale;
}

float2 clarberg_encode_vis(float3 dir) {
    float3 d = normalize(dir);
    float ax = abs(d.x), ay = abs(d.y), az = abs(d.z);
    float r = sqrt(max(0.0f, 1.0f - az));
    float phi = atan2(min(ax, ay), max(max(ax, ay), 1e-20f));
    float v = r * phi * (2.0f / PI);
    float u = r - v;
    if (d.z < 0.0f) { float t = u; u = 1.0f - v; v = 1.0f - t; }
    if (ax < ay) { float s = u; u = v; v = s; }
    return saturate(float2((d.x >= 0.0f) ? u : -u, (d.y >= 0.0f) ? v : -v) * 0.5f + 0.5f);
}

int floor_i32_18b_vis(float x) {
    return clamp(int(floor(clamp(x, -131072.0f, 131071.0f))), -131072, 131071);
}

uint64_t pack_guide_key_raw_vis(int3 c, uint cascade, uint nx, uint ny) {
    uint64_t ux = uint64_t(uint(c.x) & 0x3FFFFu);
    uint64_t uy = uint64_t(uint(c.y) & 0x3FFFFu);
    uint64_t uz = uint64_t(uint(c.z) & 0x3FFFFu);
    uint64_t nb = uint64_t((nx & 7u) | ((ny & 7u) << 3u));
    return (ux << 46u) | (uy << 28u) | (uz << 10u) | (uint64_t(cascade & 7u) << 7u) | (nb << 1u) | 1ULL;
}

uint64_t make_spatial_guide_key_vis(float3 pos, float3 normal, float cell_size, uint cascade) {
    float inv = 1.0f / max(cell_size, 1e-4f);
    int3 cc = int3(floor_i32_18b_vis(pos.x * inv), floor_i32_18b_vis(pos.y * inv), floor_i32_18b_vis(pos.z * inv));
    float2 nuv = clarberg_encode_vis(normal);
    uint nx = min(uint(nuv.x * 8.0f), 7u);
    uint ny = min(uint(nuv.y * 8.0f), 7u);
    return pack_guide_key_raw_vis(cc, cascade, nx, ny);
}

uint2 sirius_hash_bucket_pair_vis(uint64_t key, uint bucket_mask) {
    uint64_t h = key;
    h ^= h >> 33u; h *= 0xFF51AFD7ED558CCDULL;
    h ^= h >> 33u; h *= 0xC4CEB9FE1A85EC53ULL;
    h ^= h >> 33u;
    uint b0 = uint(h & 0xFFFFFFFFULL) & bucket_mask;
    uint b1 = uint(h >> 32u) & bucket_mask;
    if (b1 == b0 && bucket_mask != 0u) b1 = (b0 + 1u) & bucket_mask;
    return uint2(b0, b1);
}

uint select_sirius_cascade_vis(float3 pos, float3 origin, float base_cell_size, uint cascade_count) {
    float d = length(pos - origin);
    float r = max(base_cell_size, 0.1f) * 32.0f;
    uint c = 0u, max_c = min(max(cascade_count, 1u), 8u) - 1u;
    [unroll] for (uint k = 0u; k < 7u; ++k) { if (c < max_c && d > r) { c += 1u; r *= 2.0f; } }
    return c;
}

bool probe_bucket_pair_vis(
    LightGuideBucketVis* table, uint bucket_mask, uint64_t key, out LightGuideCellVis out_cell
) {
    out_cell = (LightGuideCellVis)0;
    if ((key & 1ULL) == 0ULL) return false;
    uint2 bp = sirius_hash_bucket_pair_vis(key, bucket_mask);
    LightGuideBucketVis b0 = table[bp.x];
    [unroll] for (uint i = 0u; i < 4u; ++i) {
        if (b0.slots[i].key == key) { out_cell = b0.slots[i]; return true; }
    }
    if (bp.y != bp.x) {
        LightGuideBucketVis b1 = table[bp.y];
        [unroll] for (uint i = 0u; i < 4u; ++i) {
            if (b1.slots[i].key == key) { out_cell = b1.slots[i]; return true; }
        }
    }
    return false;
}

bool lookup_light_guide_cell(
    LightGuideBucketVis* table, uint bucket_mask, uint64_t key, out LightGuideCellVis out_cell
) {
    out_cell = (LightGuideCellVis)0;
    if (table == nullptr || (key & 1ULL) == 0ULL) return false;
    bool done = false, matched = false;
    uint key_lo = uint(key & 0xFFFFFFFFULL), key_hi = uint(key >> 32u);

    [unroll]
    for (uint iter = 0u; iter < 4u; ++iter) {
        if (!done) {
            uint lead_lo = WaveReadLaneFirst(key_lo);
            uint lead_hi = WaveReadLaneFirst(key_hi);
            uint64_t leader_key = (uint64_t(lead_hi) << 32u) | uint64_t(lead_lo);
            bool is_match = (key == leader_key);
            uint4 ballot = WaveActiveBallot(is_match);
            if (any(ballot != uint4(0u, 0u, 0u, 0u))) {
                LightGuideCellVis lcell = (LightGuideCellVis)0;
                uint lhit = 0u;
                if (WaveIsFirstLane()) {
                    lhit = probe_bucket_pair_vis(table, bucket_mask, leader_key, lcell) ? 1u : 0u;
                }
                LightGuideCellVis bcast;
                uint c_lo = WaveReadLaneFirst(uint(lcell.key & 0xFFFFFFFFULL));
                uint c_hi = WaveReadLaneFirst(uint(lcell.key >> 32u));
                bcast.key                = (uint64_t(c_hi) << 32u) | uint64_t(c_lo);
                bcast.count_and_age      = WaveReadLaneFirst(lcell.count_and_age);
                bcast.bins_packed_rows.x = WaveReadLaneFirst(lcell.bins_packed_rows.x);
                bcast.bins_packed_rows.y = WaveReadLaneFirst(lcell.bins_packed_rows.y);
                bcast.bins_packed_rows.z = WaveReadLaneFirst(lcell.bins_packed_rows.z);
                bcast.bins_packed_rows.w = WaveReadLaneFirst(lcell.bins_packed_rows.w);
                bcast.radiance_rgb9e5    = WaveReadLaneFirst(lcell.radiance_rgb9e5);
                bool bhit                = (WaveReadLaneFirst(lhit) != 0u);
                if (is_match) { out_cell = bcast; matched = bhit; done = true; }
            }
        }
    }
    if (!done) matched = probe_bucket_pair_vis(table, bucket_mask, key, out_cell);
    return matched && ((out_cell.count_and_age & 0xFFFFu) >= 8u);
}

uint guide_bin_u8(LightGuideCellVis cell, uint row, uint col) {
    return bitfieldExtract(cell.bins_packed_rows[row], int(col * 8u), 8);
}

float eval_guide_lobe_norm(LightGuideCellVis cell, float3 dir) {
    float2 g = clarberg_encode_vis(dir) * 4.0f - 0.5f;
    int2 b0 = clamp(int2(floor(g)), int2(0, 0), int2(3, 3));
    int2 b1 = min(b0 + int2(1, 1), int2(3, 3));
    float2 f = saturate(g - float2(b0));
    float v00 = float(guide_bin_u8(cell, uint(b0.y), uint(b0.x)));
    float v10 = float(guide_bin_u8(cell, uint(b0.y), uint(b1.x)));
    float v01 = float(guide_bin_u8(cell, uint(b1.y), uint(b0.x)));
    float v11 = float(guide_bin_u8(cell, uint(b1.y), uint(b1.x)));
    return lerp(lerp(v00, v10, f.x), lerp(v01, v11, f.x), f.y) * (1.0f / 255.0f);
}

float3 heatmap_sirius(float t) {
    float3 a = float3(0.08f, 0.14f, 0.38f);
    float3 b = float3(0.10f, 0.72f, 0.76f);
    float3 c = float3(0.98f, 0.82f, 0.18f);
    return (t < 0.5f) ? lerp(a, b, t * 2.0f) : lerp(b, c, (t - 0.5f) * 2.0f);
}

#endif // MALPHAS_SCENE_COMMON_SLANG
