// Shared GPU Scene & Sirius RCPG Lookup Structures (Vulkan 1.3 Scalar-Layout BDA).
// Included by visibility.slang, visibility_resolve.slang, and sirius_guide.slang.

#ifndef MALPHAS_SCENE_COMMON_SLANG
#define MALPHAS_SCENE_COMMON_SLANG

static const float PI          = 3.14159265358979323846f;
static const float INV_FOUR_PI = 0.07957747154594766788f;

static const uint VIS_ENTITY_GPU_SWARM_BIT    = 0x80000000u;
static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;
static const uint VIS_ENTITY_ID_MASK          = 0x3FFFFFFFu;

// Instance metadata flags for GPU Swarm external voxel ARGB + grayscale damage shading.
static const uint INSTANCE_VOXEL_ARGB         = 64u;
static const uint INSTANCE_VOXEL_EMISSIVE     = 128u;

static const uint SIRIUS_FLAG_GUIDING      = 1u;
static const uint SIRIUS_FLAG_OUTDOOR_SKY  = 2u;

static const uint MAX_MESH_ASSETS_GPU   = 2048u;
static const uint MAX_GPU_MATERIALS_GPU = 512u;
static const uint MAX_GPU_LIGHTS_GPU    = 1024u;
static const uint SURFACE_CAPACITY_GPU  = 65536u;

static const uint LIGHT_KIND_DIRECTIONAL = 0u;
static const uint LIGHT_KIND_POINT       = 1u;
static const uint LIGHT_KIND_SPOT        = 2u;
static const uint LIGHT_KIND_AREA        = 3u;
static const uint LIGHT_FLAG_ENABLED     = 1u;
static const uint LIGHT_FLAG_SHADOWS     = 2u;

static const uint TONEMAP_AGX     = 0u;
static const uint TONEMAP_ACES    = 1u;
static const uint TONEMAP_NEUTRAL = 2u;

static const uint ENV_FLAG_EXPOSURE         = 1u;
static const uint ENV_FLAG_AMBIENT          = 2u;
static const uint ENV_FLAG_LOCAL_RT_SHADOWS = 4u;

struct CameraData {
    float4x4 view_proj;
    int3     cam_sector_km;
    float    sun_azimuth_deg;
    float3   cam_local_m;
    float    sun_elevation_deg;
};

struct GpuLightEnvHeader32 {
    uint  light_count;
    uint  sky_mode;
    uint  tonemap_mode;
    uint  flags;
    float exposure_ev100;
    float ambient_intensity;
    float sun_intensity;
    float fog_density;
};

GpuLightEnvHeader32 load_light_environment(uint64_t camera) {
    GpuLightEnvHeader32 env = (GpuLightEnvHeader32)0;
    if (camera != 0ULL) env = ((GpuLightEnvHeader32*)(camera + 96ULL))[0];
    // Scene sync writes both intensities with ENV_FLAG_AMBIENT. Exposure alone can be overridden.
    bool explicit_zero = (env.flags & ENV_FLAG_AMBIENT) != 0u && env.sun_intensity == 0.0f;
    if (!(env.sun_intensity > 0.0f || explicit_zero)) env.sun_intensity = 1.0f;
    return env;
}

static const float3 SUN_RADIANCE = float3(5.85f, 4.45f, 2.75f);

struct GpuLight64 {
    float4 pos_range;        // xyz = world pos, w = range
    float4 color_intensity;  // rgb = linear color, w = intensity
    float4 dir_inner;        // xyz = normalized direction, w = inner cos
    float4 outer_kind_flags; // x = outer cos, y = asfloat(kind), z = asfloat(flags), w = area radius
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
    uint64_t volume_bda;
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
    uint   proxy_flags;
    float3 max_p;
    uint   open_faces; // bits -x +x -y +y -z +z, or MESH_HULL
};

struct GpuMaterialTexInfo16 {
    uint  albedo_slot;
    uint  nrm_arm_slot;
    float uv_scale;
    uint  flags;
};

// Match MALPHAS_MAT_FLAG_RAW_ALBEDO. Native MTEX colors already include the material factor.
static const uint MAT_FLAG_RAW_ALBEDO = 32u;

float3 resolve_albedo(float3 factor, float3 texel, uint flags) {
    return (flags & MAT_FLAG_RAW_ALBEDO) != 0u ? factor * texel : texel;
}

static const uint MAT_FLAG_ALPHA_MASK = 4u;
static const uint MAT_FLAG_DOUBLE_SIDED = 8u;
static const uint MAT_FLAG_ALPHA_BLEND = 16u;
static const uint MAT_FLAG_TRANSMISSION = 64u;

float forward_coverage(uint flags, float texel_alpha) {
    if ((flags & MAT_FLAG_ALPHA_BLEND) == 0u) return 1.0f;
    return float((flags >> 16u) & 255u) * (1.0f / 255.0f) * texel_alpha;
}

float forward_transmission(uint flags) {
    if ((flags & MAT_FLAG_TRANSMISSION) == 0u) return 0.0f;
    return float(flags >> 24u) * (1.0f / 255.0f);
}

static const uint MAT_FLAG_EMPTY_ALPHA = 128u;

bool coverage_has_texture(GpuMaterialTexInfo16 ti) {
    return (ti.flags & (MAT_FLAG_ALPHA_MASK | MAT_FLAG_ALPHA_BLEND)) != 0u && (ti.flags & 1u) != 0u && ti.albedo_slot < 4096u;
}

bool mask_passes(uint flags, float texel_alpha) {
    // Both factors in materials_flags.bin are UNORM8. Compare in byte units to preserve equality.
    float base = float((flags >> 16u) & 255u);
    float cutoff = float((flags >> 8u) & 255u);
    return (flags & MAT_FLAG_ALPHA_MASK) == 0u || base * texel_alpha >= cutoff;
}

// Binary occlusion. Partial BLEND coverage stays conservative until a transmittance path exists.
bool coverage_solid(uint flags, float texel_alpha) {
    return mask_passes(flags, texel_alpha) && forward_coverage(flags, texel_alpha) > 0.0f;
}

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

// Optional per-frame Planar ECS overrides after the fixed 128-byte globals.
struct InstanceSurface {
    float3 albedo;
    float roughness;
    float metallic;
    float ao_strength;
    float3 emissive;
    float emissive_strength;
    float clearcoat;
    float uv_scale;
};

struct SurfaceOverride {
    InstanceSurface data;
    bool active;
};

// Load optional per-entity surface by value with non-null fallback so software Vulkan
// (Lavapipe) SIMD if-conversion can never speculatively dereference 0x0.
SurfaceOverride load_surface(SiriusGlobalsGPU* scene, uint entity_id) {
    SurfaceOverride out_s;
    out_s.data = (InstanceSurface)0;
    out_s.active = false;
    if (scene == nullptr) return out_s;
    uint64_t base = uint64_t(scene);
    bool in_range = (entity_id < SURFACE_CAPACITY_GPU) && ((scene[0].flags & 4u) != 0u);
    uint64_t mask_addr = in_range ? (base + 128ULL + uint64_t(entity_id >> 5u) * 4ULL) : base;
    uint mask_word = ((uint*)mask_addr)[0];
    bool ok = in_range && ((mask_word & (1u << (entity_id & 31u))) != 0u);
    uint64_t surf_addr = ok ? (base + 128ULL + uint64_t(SURFACE_CAPACITY_GPU / 8u) + uint64_t(entity_id) * 48ULL) : base;
    out_s.data = ((InstanceSurface*)surf_addr)[0];
    out_s.active = ok;
    return out_s;
}

float surface_uv_scale(SurfaceOverride surface) {
    return surface.active ? max(0.0f, surface.data.uv_scale) : 1.0f;
}

void apply_surface_color(SurfaceOverride surface, inout float3 albedo, inout float3 emission) {
    if (!surface.active) return;
    albedo *= saturate(surface.data.albedo);
    emission += saturate(surface.data.emissive) * max(surface.data.emissive_strength, 0.0f);
}

float surface_roughness(SurfaceOverride surface, float base) {
    return surface.active ? clamp(surface.data.roughness, 0.04f, 0.98f) : base;
}

void apply_surface(SurfaceOverride surface, inout GpuMaterial32 material) {
    if (!surface.active) return;
    apply_surface_color(surface, material.albedo, material.emissive);
    material.roughness = surface_roughness(surface, material.roughness);
    material.metallic = saturate(surface.data.metallic);
}

GpuMaterialTexInfo16 mask_material(SiriusGlobalsGPU* scene, uint material_id) {
    if (scene == nullptr || scene[0].bda_materials == 0ULL) return (GpuMaterialTexInfo16)0;
    uint count = max(scene[0].pad.x, 1u);
    uint index = material_id > 0u ? (material_id - 1u) % count : 0u;
    return ((GpuMaterialTexInfo16*)(scene[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL))[index];
}

uint* surface_draw_words(SiriusGlobalsGPU* scene) {
    return (uint*)(uint64_t(scene) + 128ULL + uint64_t(SURFACE_CAPACITY_GPU / 8u + SURFACE_CAPACITY_GPU * 48u));
}

uint surface_draw_flags(SiriusGlobalsGPU* scene, uint entity_id) {
    if (scene == nullptr) return 0u;
    SurfaceOverride surface = load_surface(scene, entity_id);
    uint64_t draws = uint64_t(surface_draw_words(scene));
    uint64_t flag_addr = surface.active ? (draws + uint64_t(entity_id) * 24ULL) : uint64_t(scene);
    uint word = ((uint*)flag_addr)[0];
    return surface.active ? word : 0u;
}

// The visibility buffer carries the public selection ID. Only a dense MINST or startup
// stream guarantees id == slot + 1. ECS slot ownership can change on every structural edit.
bool visibility_slot(SiriusGlobalsGPU* scene, GpuInstanceMeta* metas, uint entity_id, out uint slot) {
    slot = 0u;
    if (metas == nullptr || entity_id == 0u || (entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) return false;
    uint limit = 65536u;
    if (scene != nullptr) limit = min(scene[0].active_instance_count, scene[0].pad.w);
    if ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u) {
        slot = entity_id & VIS_ENTITY_ID_MASK;
    } else if (scene != nullptr && (scene[0].flags & 8u) != 0u) {
        if (entity_id >= SURFACE_CAPACITY_GPU) return false;
        uint* draws = surface_draw_words(scene);
        limit = min(limit, draws[1]); // SurfaceDraw[0].slot holds the ECS count, excluding swarm.
        slot = draws[entity_id * 6u + 1u];
    } else {
        slot = entity_id - 1u;
    }
    if (slot >= limit) return false;
    return metas[slot].flags != 0u && metas[slot].entity_id == entity_id;
}

GpuMaterialTexInfo16 surface_coverage(SiriusGlobalsGPU* scene, uint material_id, uint entity_id) {
    GpuMaterialTexInfo16 info = mask_material(scene, material_id);
    SurfaceOverride surface = load_surface(scene, entity_id);
    if (surface.active) {
        info.uv_scale *= surface_uv_scale(surface);
        uint flags = surface_draw_flags(scene, entity_id);
        if ((flags & 1u) != 0u) {
            // Preserve texture presence, sidedness, raw albedo and proven-empty mip zero.
            info.flags = (info.flags & 0xABu) | (flags & ~1u);
        }
    }
    return info;
}

struct EmissiveTri32 {
    uint  inst_idx;
    uint  prim_id;
    uint  mat_idx;
    uint  alias_idx;
    float prob;
    float area;
    float power;
    float inv_total_power;
};

struct FrameExt320 {
    float4x4 unjit_view_proj;
    float4x4 inv_unjit_view_proj;
    float4x4 prev_vp_from_curr_cam;
    float2   jitter_ndc;
    float2   prev_jitter_ndc;
    uint     swap_is_srgb;
    uint     emissive_tri_count;
    uint     hdr_tex_slot;
    uint     motion_tex_slot;
    uint     spec_tex_slot;
    uint     vol_tex_slot;
    uint     bloom_tex_slot;
    uint     flags;
    uint64_t bda_half_gbuf_curr;
    uint64_t bda_half_gbuf_prev;
    uint64_t bda_shadow_ao_hist;
    uint64_t bda_shadow_ao_scratch;
    uint64_t bda_solid_nodes;
    uint64_t bda_emissive_tris;
    uint64_t bda_auto_exposure;
    uint64_t bda_prev_inst_xform;
    uint     half_w;
    uint     half_h;
    uint2    pad;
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
    float scale = asfloat(((p >> 27u) + 103u) << 23u);  // 2^(e - 24), built exactly
    return float3(float(p & 0x1FFu), float((p >> 9u) & 0x1FFu), float((p >> 18u) & 0x1FFu)) * scale;
}

float2 clarberg_encode_vis(float3 dir) {
    float3 d = normalize(dir);
    float ax = abs(d.x), ay = abs(d.y), az = abs(d.z);
    // r = sqrt(1 - az) written without the cancellation near the poles.
    float q = ax * ax + ay * ay;
    float len = sqrt(q + az * az);
    float r = min(sqrt(q / max(len * (len + az), 1e-30f)), 1.0f);
    // t + t (1 - t^2) Q(t^2) approximates (4 / pi) atan(t) on [0, 1].
    float t = min(ax, ay) / max(max(ax, ay), 1e-30f);
    float s = t * t;
    float poly = 0.05656052f + s * (-0.0352493f + s * (0.0150439f + s * -0.00307272f));
    poly = 0.27323939f + s * (-0.15116404f + s * (0.10329859f + s * (-0.07696706f + s * poly)));
    float v = 0.5f * r * (t + t * (1.0f - s) * poly);
    // Sum and difference instead of two swaps, which NVIDIA 580.82 miscompiles after spirv-opt.
    float sum = (d.z < 0.0f) ? 2.0f - r : r, skew = (ax < ay) ? 2.0f * v - r : r - 2.0f * v;
    float2 uv = 0.5f * float2(sum + skew, sum - skew);
    return saturate(float2((d.x >= 0.0f) ? uv.x : -uv.x, (d.y >= 0.0f) ? uv.y : -uv.y) * 0.5f + 0.5f);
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

// Normal bins of a key. The 8 x 8 grid has its borders on the axes, so noise would split a flat floor between two cells
// and a wall that faces -Z between four. Within 11 degrees of an axis, a normal counts as the axis.
uint2 guide_normal_bins_vis(float3 normal) {
    float3 a = abs(normal);
    float  m = max(a.x, max(a.y, a.z));
    if (m * m > 0.96f * dot(normal, normal)) normal = select(a == m, sign(normal), float3(0.0f, 0.0f, 0.0f));
    return min(uint2(clarberg_encode_vis(normal) * 8.0f), uint2(7u, 7u));
}

uint64_t make_spatial_guide_key_vis(float3 pos, float3 normal, float cell_size, uint cascade) {
    float inv = 1.0f / max(cell_size, 1e-4f);
    int3 cc = int3(floor_i32_18b_vis(pos.x * inv), floor_i32_18b_vis(pos.y * inv), floor_i32_18b_vis(pos.z * inv));
    uint2 bins = guide_normal_bins_vis(normal);
    return pack_guide_key_raw_vis(cc, cascade, bins.x, bins.y);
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
    [unroll] for (uint i = 0u; i < 4u; ++i) {
        if (table[bp.x].slots[i].key == key) { out_cell = table[bp.x].slots[i]; return true; }
    }
    if (bp.y != bp.x) {
        [unroll] for (uint i = 0u; i < 4u; ++i) {
            if (table[bp.y].slots[i].key == key) { out_cell = table[bp.y].slots[i]; return true; }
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

// Filmic Tone Mapping (AgX Punchy Default, ACES Filmic, Khronos Neutral)
float3 linear_to_srgb(float3 c) {
    float3 x = saturate(c);
    float3 lo = x * 12.92f;
    float3 hi = 1.055f * pow(max(x, float3(1e-6f, 1e-6f, 1e-6f)), float3(1.0f / 2.4f, 1.0f / 2.4f, 1.0f / 2.4f)) - 0.055f;
    return select(x <= float3(0.0031308f, 0.0031308f, 0.0031308f), lo, hi);
}

float3 srgb_to_linear(float3 c) {
    float3 x = saturate(c);
    float3 lo = x * (1.0f / 12.92f);
    float3 hi = pow((x + 0.055f) * (1.0f / 1.055f), float3(2.4f, 2.4f, 2.4f));
    return select(x <= float3(0.04045f, 0.04045f, 0.04045f), lo, hi);
}

// Unpacks 0xAARRGGBB sRGB color into linear RGB albedo.
float3 unpack_argb_srgb_to_linear(uint color_argb) {
    float3 srgb = float3(
        float((color_argb >> 16u) & 0xFFu),
        float((color_argb >> 8u)  & 0xFFu),
        float( color_argb         & 0xFFu)
    ) * (1.0f / 255.0f);
    return srgb_to_linear(srgb);
}

// Evaluates progressive grayscale hardness/damage whitening + procedural fracture cracks.
// damage_u8: 0 = pure black / hardest intact (base albedo), 255 = pure white / fractured shatter.
float3 eval_voxel_damage_albedo(float3 base_albedo, uint damage_u8, float2 uv) {
    uint d_clamped = min(damage_u8, 255u);
    if (d_clamped == 0u) return base_albedo;
    if (d_clamped >= 255u) return float3(1.0f, 1.0f, 1.0f);

    float d = float(d_clamped) * (1.0f / 255.0f);
    float whiten = saturate(d * d * 0.65f + d * 0.35f);
    float3 lit = lerp(base_albedo, float3(1.0f, 1.0f, 1.0f), whiten);

    float2 fp = frac(uv) - 0.5f;
    float c0 = abs(fp.x * 0.866f + fp.y * 0.5f + 0.08f * sin(fp.y * 12.56637f));
    float c1 = abs(fp.x * 0.5f - fp.y * 0.866f + 0.08f * cos(fp.x * 12.56637f));
    float vein = min(c0, c1);
    float width = d * 0.18f;
    float crack = 1.0f - smoothstep(width * 0.35f, max(width, 1e-4f), vein);
    return lerp(lit, float3(1.0f, 1.0f, 1.0f), saturate(crack * d));
}

// Resolves a full PBR GpuMaterial32 from packed voxel ARGB + damage flags (zero texture/BDA reads).
GpuMaterial32 eval_voxel_material(uint color_argb, uint inst_flags, float2 uv) {
    GpuMaterial32 mat;
    float3 base_lin = unpack_argb_srgb_to_linear(color_argb);
    uint damage_u8  = (inst_flags >> 8u) & 0xFFu;
    uint mat_a      = (color_argb >> 24u) & 0xFFu;
    float d         = float(damage_u8) * (1.0f / 255.0f);

    float roughness = 0.82f;
    float metallic  = 0.0f;
    if (mat_a > 0u && mat_a < 255u) {
        roughness = 0.15f + (float(mat_a & 0x0Fu) * (1.0f / 15.0f)) * 0.80f;
        metallic  = float((mat_a >> 4u) & 0x0Fu) * (1.0f / 15.0f);
    }

    mat.albedo    = eval_voxel_damage_albedo(base_lin, damage_u8, uv);
    mat.roughness = clamp(lerp(roughness, 0.94f, d * 0.5f), 0.04f, 0.98f);
    mat.metallic  = saturate(metallic * (1.0f - d * 0.65f));
    mat.emissive  = ((inst_flags & INSTANCE_VOXEL_EMISSIVE) != 0u) ? (base_lin * 2.2f) : float3(0.0f, 0.0f, 0.0f);
    return mat;
}

// Unprojects viewport UV [0,1]^2 through inv_unjit_view_proj (Vulkan Z in [0,1], Y-down clip).
float3 unproject_camera_ray(float4x4 inv_vp, float2 vp_uv) {
    float2 ndc = vp_uv * 2.0f - 1.0f;
    float4 p_near = mul(inv_vp, float4(ndc, 0.0f, 1.0f));
    float4 p_far  = mul(inv_vp, float4(ndc, 1.0f, 1.0f));
    float3 wn = p_near.xyz / (abs(p_near.w) > 1e-6f ? p_near.w : 1.0f);
    float3 wf = p_far.xyz  / (abs(p_far.w)  > 1e-6f ? p_far.w  : 1.0f);
    float3 d  = wf - wn;
    float l2  = dot(d, d);
    return (l2 > 1e-12f) ? (d * rsqrt(l2)) : float3(0.0f, 0.0f, -1.0f);
}

// Perspective-correct Visibility Buffer barycentrics with exact 3D Moller-Trumbore fallback
// when any triangle vertex lies behind the camera near plane (c.w <= 0.01).
float3 compute_vis_bary_safe(
    float3 wp0, float3 wp1, float3 wp2,
    float4x4 vp, uint64_t ext_bda, float2 ndc_p
) {
    float4 c0 = mul(vp, float4(wp0, 1.0f));
    float4 c1 = mul(vp, float4(wp1, 1.0f));
    float4 c2 = mul(vp, float4(wp2, 1.0f));
    if (c0.w > 0.01f && c1.w > 0.01f && c2.w > 0.01f) {
        float iw0 = 1.0f / c0.w, iw1 = 1.0f / c1.w, iw2 = 1.0f / c2.w;
        float2 s0 = c0.xy * iw0, s1 = c1.xy * iw1, s2 = c2.xy * iw2;
        float2 e1 = s1 - s0, e2 = s2 - s0, ep = ndc_p - s0;
        float det = e1.x * e2.y - e1.y * e2.x;
        if (abs(det) > 1e-12f) {
            float inv_det = 1.0f / det;
            float l1 = clamp((ep.x * e2.y - ep.y * e2.x) * inv_det, -0.25f, 1.25f);
            float l2 = clamp((e1.x * ep.y - e1.y * ep.x) * inv_det, -0.25f, 1.25f);
            float l0 = clamp(1.0f - l1 - l2, -0.25f, 1.25f);
            float pw0 = l0 * iw0, pw1 = l1 * iw1, pw2 = l2 * iw2;
            float psum = pw0 + pw1 + pw2;
            if (abs(psum) > 1e-8f) return float3(pw0, pw1, pw2) * (1.0f / psum);
        }
        return float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
    }
    if (ext_bda != 0ULL) {
        FrameExt320* ext = (FrameExt320*)ext_bda;
        float2 unjit_ndc = ndc_p - ext[0].jitter_ndc;
        float4 p_near = mul(ext[0].inv_unjit_view_proj, float4(unjit_ndc, 0.0f, 1.0f));
        float4 p_far  = mul(ext[0].inv_unjit_view_proj, float4(unjit_ndc, 1.0f, 1.0f));
        float3 ro = p_near.xyz / (abs(p_near.w) > 1e-6f ? p_near.w : 1.0f);
        float3 wf = p_far.xyz  / (abs(p_far.w)  > 1e-6f ? p_far.w  : 1.0f);
        float3 d  = wf - ro;
        float  l2 = dot(d, d);
        float3 rd = (l2 > 1e-12f) ? (d * rsqrt(l2)) : float3(0.0f, 0.0f, -1.0f);
        float3 e1 = wp1 - wp0;
        float3 e2 = wp2 - wp0;
        float3 h  = cross(rd, e2);
        float  a  = dot(e1, h);
        if (abs(a) > 1e-9f) {
            float  inv_a = 1.0f / a;
            float3 s     = ro - wp0;
            float  u     = inv_a * dot(s, h);
            float3 q     = cross(s, e1);
            float  v     = inv_a * dot(rd, q);
            u = clamp(u, 0.0f, 1.0f);
            v = clamp(v, 0.0f, 1.0f - u);
            return float3(1.0f - u - v, u, v);
        }
    }
    return float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
}

// Kulla-Conty / Turquin (2019) GGX multi-scattering energy compensation fitted to our
// 2,097,152-spp/texel CUDA Monte Carlo LUT (assets/luts/ggx_kulla_conty_128.bin, RMSE=0.00397).
float3 eval_ggx_ms_compensation(float ndv, float roughness, float3 F0) {
    float r = saturate(roughness);
    float m = saturate(ndv);
    float r2 = r * r;
    float u = m / (m + r2 + 1e-5f);
    float c1 = ((-0.733511f + u * (10.099284f + u * (-17.179784f + u * 7.751186f))));
    float c2 = (( 2.959055f + u * (-38.865600f + u * ( 67.981744f + u * -31.086055f))));
    float c3 = ((-3.781970f + u * (49.616883f + u * (-76.272081f + u * 24.106518f))));
    float c4 = (( 1.591453f + u * (-18.244634f + u * ( 20.887814f + u *  3.307181f))));
    float loss = r * (c1 + r * (c2 + r * (c3 + r * c4)));
    float E_ggx = clamp(1.0f - loss, 0.12f, 1.0f);
    return float3(1.0f, 1.0f, 1.0f) + F0 * ((1.0f - E_ggx) / E_ggx);
}

uint pack_half_gbuf_u32(float3 normal_w, float linear_depth) {
    float2 nuv = clarberg_encode_vis(normal_w);
    uint nx = min(uint(nuv.x * 255.0f + 0.5f), 255u);
    uint ny = min(uint(nuv.y * 255.0f + 0.5f), 255u);
    uint dh = f32tof16(clamp(linear_depth, 0.0f, 65000.0f)) & 0xFFFFu;
    return nx | (ny << 8u) | (dh << 16u);
}

float3 clarberg_decode_vis(float2 uv) {
    float2 s = uv * 2.0f - 1.0f;
    // A GPU that fuses 255 * (1 / 255) * 2 - 1 gets just over 1, and r below would be negative at the -Z pole.
    float2 a = min(abs(s), 1.0f);
    // The fold at the diagonal keeps a.x - a.y. NVIDIA 580.82 miscompiles a swap of the two after spirv-opt.
    float sum = a.x + a.y, skew = a.x - a.y;
    bool lower = sum > 1.0f;
    float r = lower ? 2.0f - sum : sum;
    // phi = t pi / 2 with t in [0, 1/2], mirrored about the diagonal.
    float t = saturate(0.5f * (r - abs(skew)) / max(r, 1e-30f)), t2 = t * t;
    float sin_phi = t * (1.57079631f + t2 * (-0.64596294f + t2 * (0.0796759f + t2 * -0.00459229f)));
    float cos_phi = 1.0f - t2 * (1.23370054f + t2 * (-0.253669244f + t2 * (0.0208602885f + t2 * -9.04021671e-4f)));
    float2 xy = (skew >= 0.0f ? float2(cos_phi, sin_phi) : float2(sin_phi, cos_phi)) * (r * sqrt(max(0.0f, 2.0f - r * r)));
    return normalize(float3((s.x < 0.0f) ? -xy.x : xy.x, (s.y < 0.0f) ? -xy.y : xy.y, lower ? r * r - 1.0f : 1.0f - r * r));
}

bool unpack_half_gbuf_u32(uint packed, out float3 out_n, out float out_depth) {
    out_n = float3(0.0f, 1.0f, 0.0f);
    out_depth = 0.0f;
    if (packed == 0u) return false;
    float2 nuv = float2(float(packed & 0xFFu), float((packed >> 8u) & 0xFFu)) * (1.0f / 255.0f);
    out_n = clarberg_decode_vis(nuv);
    out_depth = f16tof32((packed >> 16u) & 0xFFFFu);
    return out_depth > 1e-4f;
}

float3 agx_default_contrast_approx(float3 x) {
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    return + 15.5f     * x4 * x2
           - 40.14f    * x4 * x
           + 31.96f    * x4
           -  6.868f   * x2 * x
           +  0.4298f  * x2
           +  0.1191f  * x
           -  0.00232f;
}

float3 agx_tonemap_srgb(float3 hdr) {
    float3 v = max(hdr, float3(1e-6f, 1e-6f, 1e-6f));
    const float3x3 agx_in = float3x3(
        0.842479062253094f,  0.0784335999999992f, 0.0792237451477643f,
        0.0423282422610123f, 0.878468636469772f,  0.0791661274605434f,
        0.0423756549057051f, 0.0784336f,          0.879142973793104f
    );
    const float3x3 agx_out = float3x3(
         1.19687900512017f,  -0.0980208811401368f, -0.0990297440797205f,
        -0.0528968517574562f, 1.15190312990417f,   -0.0989611768448433f,
        -0.0529716355144438f, -0.0980434501171241f, 1.15107367264116f
    );
    v = mul(agx_in, v);
    v = clamp(log2(max(v, float3(1e-6f, 1e-6f, 1e-6f))), -12.47393f, 4.026069f);
    v = (v + 12.47393f) / (4.026069f + 12.47393f);
    v = agx_default_contrast_approx(v);
    v = mul(agx_out, v);
    // Note: AgX contrast + outset output is already display-encoded (sRGB ~2.2).
    // Apply Blender/Godot Punchy AgX look directly in display space (no double linear_to_srgb!).
    v = saturate(v);
    float luma = dot(v, float3(0.2126f, 0.7152f, 0.0722f));
    v = pow(v, float3(1.22f, 1.22f, 1.22f));
    v = lerp(float3(luma, luma, luma), v, 1.14f);
    return saturate(v);
}

float3 aces_tonemap_srgb(float3 hdr) {
    float3 x = max(hdr, float3(0.0f, 0.0f, 0.0f));
    float3 mapped = saturate((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f));
    return pow(mapped, float3(1.0f / 2.2f, 1.0f / 2.2f, 1.0f / 2.2f));
}

float3 apply_tonemap_srgb(float3 hdr, uint mode) {
    if (mode == TONEMAP_ACES) return aces_tonemap_srgb(hdr);
    if (mode == TONEMAP_NEUTRAL) {
        float3 x = max(hdr, float3(0.0f, 0.0f, 0.0f));
        return linear_to_srgb(x / (1.0f + x));
    }
    return agx_tonemap_srgb(hdr);
}

// Physical Rayleigh + Mie Atmospheric Sky & Sun Disc
float3 eval_physical_sky(float3 ray_dir, float3 sun_dir, uint sky_mode, float sun_scale, bool sun_disc) {
    float3 d = normalize(ray_dir);
    float3 s = normalize(sun_dir);
    float h = saturate(d.y);
    float3 zenith  = (sky_mode == 2u) ? float3(0.025f, 0.045f, 0.11f) : float3(0.17f, 0.41f, 0.84f);
    float3 horizon = (sky_mode == 2u) ? float3(0.42f, 0.22f, 0.14f)   : float3(0.74f, 0.85f, 0.96f);
    float3 ground  = (sky_mode == 2u) ? float3(0.02f, 0.02f, 0.03f)   : float3(0.16f, 0.15f, 0.14f);
    float3 sky = (d.y >= 0.0f)
        ? lerp(horizon, zenith, pow(h, 0.52f))
        : lerp(horizon * 0.55f, ground, saturate(-d.y * 3.0f));

    float cos_t = max(dot(d, s), 0.0f);
    float glow = pow(cos_t, 8.0f) * 0.14f + pow(cos_t, 64.0f) * 0.325f;
    if (sun_disc) glow += smoothstep(0.99935f, 0.99975f, cos_t) * 7.0f;
    float3 sun_tint = (sky_mode == 2u) ? float3(1.0f, 0.45f, 0.20f) : float3(1.0f, 0.92f, 0.78f);
    return sky * ((sky_mode == 2u) ? 0.6f : 0.65f) + sun_tint * glow * sun_scale;
}

// Equirectangular UV projection for HDRI IBL sampling
float2 equirect_uv_from_dir(float3 d) {
    float3 n = normalize(d);
    float u = atan2(n.z, n.x) * (1.0f / (2.0f * PI)) + 0.5f;
    float v = acos(clamp(n.y, -1.0f, 1.0f)) * (1.0f / PI);
    return float2(u, v);
}

// Physically-based glTF KHR_lights_punctual windowed inverse-square + spot cone falloff
float eval_punctual_attenuation(float dist, float range_m) {
    float inv_d2 = 1.0f / max(dist * dist, 0.04f);
    float ratio = dist / max(range_m, 0.1f);
    float r4 = ratio * ratio * ratio * ratio;
    float win = saturate(1.0f - r4);
    return inv_d2 * win * win;
}

#endif // MALPHAS_SCENE_COMMON_SLANG
