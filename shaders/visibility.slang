// Single-pass Visibility Buffer shader (Barycentric PBR + Soft Shadows + Sirius RCPG GI + 0.00ms Picking).
// Output attachment: R32G32_UINT (x = entity_id, y = prim_id[21:0] | material_id[9:0] << 22) + D32_SFLOAT.
// Entity ID partition:
//   bit 31 (0x80000000): GPU_SWARM instance ID
//   bit 30 (0x40000000): EDITOR_GIZMO handle ID (unlit axis tint + always-on-top depth bias)
//   bits 0..29         : CPU_HOT entity ID

static const float PI = 3.14159265358979323846f;
static const uint VIS_ENTITY_GPU_SWARM_BIT    = 0x80000000u;
static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;
static const uint VIS_ENTITY_ID_MASK          = 0x3FFFFFFFu;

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
    uint4    pad; // x=material_count, y=(vp_x | vp_y<<16), z=(vp_w | vp_h<<16)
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

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

struct VSOut {
    float4 sv_pos : SV_Position;
    float2 uv : TEXCOORD0;
    nointerpolation uint entity_id : ENTITY_ID;
    nointerpolation uint material_id : MATERIAL_ID;
};

[shader("vertex")]
VSOut vs_main(
    uint vertex_id : SV_VertexID,
    uint instance_id : SV_InstanceID,
    uint base_instance : SV_StartInstanceLocation
) {
    uint inst_idx = instance_id + base_instance;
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
    uint mesh_id = (meta.mesh_asset_id < 2048u) ? meta.mesh_asset_id : 0u;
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

    if ((meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u && clip.w > 1e-5f) {
        float ndc_z = saturate(clip.z / clip.w);
        clip.z = ndc_z * 0.002f * clip.w;
    }

    VSOut o;
    o.sv_pos = clip;
    o.uv = local_uv;
    o.entity_id = meta.entity_id;
    o.material_id = meta.material_id;
    return o;
}

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

float4 sample_bindless_pbr(uint slot, float2 uv, float2 ddx_uv, float2 ddy_uv) {
    return g_bindless_textures[NonUniformResourceIndex(slot)]
        .SampleGrad(g_bindless_samplers[1], uv, ddx_uv, ddy_uv);
}

struct GpuMaterialTexInfo16 {
    uint  albedo_slot;
    uint  nrm_arm_slot;
    float uv_scale;
    uint  flags;
};

[shader("fragment")]
uint2 fs_main(VSOut input, uint prim_id : SV_PrimitiveID) : SV_Target0 {
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (input.material_id > 0u) ? ((input.material_id - 1u) % mcnt) : 0u;
        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(pc.bda_sirius_globals[0].bda_materials + 512ULL * 32ULL);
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

struct ResolveVSOut {
    float4 sv_pos : SV_Position;
};

[shader("vertex")]
ResolveVSOut vs_resolve(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    ResolveVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
    return o;
}

GpuMaterial32 load_pbr_material(uint material_id) {
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
        uint idx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        GpuMaterial32* mats = (GpuMaterial32*)pc.bda_sirius_globals[0].bda_materials;
        return mats[idx];
    }
    GpuMaterial32 fallback;
    uint idx = material_id % 6u;
    fallback.albedo = (idx == 1u) ? float3(0.42f, 0.62f, 0.92f)
        : (idx == 2u) ? float3(0.94f, 0.52f, 0.24f)
        : (idx == 3u) ? float3(0.18f, 0.80f, 0.58f)
        : (idx == 4u) ? float3(0.76f, 0.77f, 0.80f)
        : (idx == 5u) ? float3(0.88f, 0.14f, 0.11f)
        : float3(0.72f, 0.74f, 0.78f);
    fallback.roughness = (idx == 4u || idx == 5u) ? 0.78f : 0.28f;
    fallback.emissive  = float3(0.0f, 0.0f, 0.0f);
    fallback.metallic  = (idx == 1u) ? 0.75f : (idx == 2u ? 0.55f : 0.05f);
    return fallback;
}

float3 gizmo_axis_color(uint entity_id, uint material_id) {
    uint handle = entity_id & VIS_ENTITY_ID_MASK;
    uint axis = (material_id > 0u) ? (material_id & 3u) : (handle & 3u);
    if (axis == 1u) return float3(0.95f, 0.26f, 0.26f);
    if (axis == 2u) return float3(0.22f, 0.86f, 0.42f);
    if (axis == 3u) return float3(0.26f, 0.56f, 0.98f);
    return float3(0.98f, 0.82f, 0.22f);
}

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

uint64_t make_spatial_guide_key_vis(float3 pos, float3 normal, float cell_size, uint cascade) {
    float inv = 1.0f / max(cell_size, 1e-4f);
    uint64_t ux = uint64_t(uint(floor_i32_18b_vis(pos.x * inv)) & 0x3FFFFu);
    uint64_t uy = uint64_t(uint(floor_i32_18b_vis(pos.y * inv)) & 0x3FFFFu);
    uint64_t uz = uint64_t(uint(floor_i32_18b_vis(pos.z * inv)) & 0x3FFFFu);
    float2 nuv = clarberg_encode_vis(normal);
    uint nx = min(uint(nuv.x * 8.0f), 7u);
    uint ny = min(uint(nuv.y * 8.0f), 7u);
    uint64_t nb = uint64_t((nx & 7u) | ((ny & 7u) << 3u));
    return (ux << 46u) | (uy << 28u) | (uz << 10u) | (uint64_t(cascade & 7u) << 7u) | (nb << 1u) | 1ULL;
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

bool resolve_instance_full(
    uint entity_id,
    out uint out_inst_idx,
    out GpuInstanceXform out_xf,
    out GpuInstanceMeta out_meta
) {
    out_inst_idx = 0u;
    out_xf = (GpuInstanceXform)0;
    out_meta = (GpuInstanceMeta)0;
    if (pc.bda_instances == nullptr || pc.bda_inst_meta == nullptr) return false;
    uint raw_id = entity_id & VIS_ENTITY_ID_MASK;
    uint max_inst = 65536u;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].pad.w > max_inst) {
        max_inst = pc.bda_sirius_globals[0].pad.w;
    }
    uint guess = ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u)
        ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (guess < max_inst) {
        GpuInstanceMeta m = pc.bda_inst_meta[guess];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_inst_idx = guess; out_xf = pc.bda_instances[guess]; out_meta = m; return true;
        }
    }
    uint scan_max = 64u;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].active_instance_count > 0u) {
        scan_max = min(pc.bda_sirius_globals[0].active_instance_count, 64u);
    }
    for (uint i = 0u; i < scan_max; ++i) {
        GpuInstanceMeta m = pc.bda_inst_meta[i];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_inst_idx = i; out_xf = pc.bda_instances[i]; out_meta = m; return true;
        }
    }
    return false;
}

float3 transform_normal_cofactor(GpuInstanceXform xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2);
    float3 n1 = cross(c2, c0);
    float3 n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-12f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

// Perspective-correct Visibility Buffer barycentric surface reconstruction + analytic UV gradients
void reconstruct_barycentric_surface(
    GpuInstanceXform xf,
    GpuInstanceMeta  meta,
    uint             prim_id,
    float2           ndc_p,
    float2           inv_vp_size,
    out float3       out_world_p,
    out float3       out_world_n,
    out float3       out_world_t,
    out float2       out_uv,
    out float2       out_duv_dx,
    out float2       out_duv_dy
) {
    out_world_p = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_world_n = float3(0.0f, 1.0f, 0.0f);
    out_world_t = float3(1.0f, 0.0f, 0.0f);
    out_uv      = float2(0.0f, 0.0f);
    out_duv_dx  = float2(0.002f, 0.0f);
    out_duv_dy  = float2(0.0f, 0.002f);

    if (pc.bda_mesh_assets == nullptr || pc.bda_camera == nullptr) return;
    uint mesh_id = (meta.mesh_asset_id < 2048u) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mesh_id];
    uint tri_base = prim_id * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tri_base + 2u >= mesh.index_count) return;

    uint*   indices   = (uint*)mesh.index_bda;
    float3* positions = (float3*)mesh.vertex_pos_bda;
    uint i0 = indices[tri_base + 0u];
    uint i1 = indices[tri_base + 1u];
    uint i2 = indices[tri_base + 2u];

    float3 wp0 = mul(xf.world_rel_cam, float4(positions[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(positions[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(positions[i2], 1.0f));

    float4x4 vp = pc.bda_camera->view_proj;
    float4 c0 = mul(vp, float4(wp0, 1.0f));
    float4 c1 = mul(vp, float4(wp1, 1.0f));
    float4 c2 = mul(vp, float4(wp2, 1.0f));

    float inv_w0 = 1.0f / max(abs(c0.w), 1e-5f);
    float inv_w1 = 1.0f / max(abs(c1.w), 1e-5f);
    float inv_w2 = 1.0f / max(abs(c2.w), 1e-5f);
    float2 s0 = c0.xy * inv_w0;
    float2 s1 = c1.xy * inv_w1;
    float2 s2 = c2.xy * inv_w2;

    float2 e1 = s1 - s0;
    float2 e2 = s2 - s0;
    float2 ep = ndc_p - s0;
    float det = e1.x * e2.y - e1.y * e2.x;
    float3 b = float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
    float2 dl1 = float2(0.0f, 0.0f);
    float2 dl2 = float2(0.0f, 0.0f);
    if (abs(det) > 1e-12f) {
        float inv_det = 1.0f / det;
        float l1 = (ep.x * e2.y - ep.y * e2.x) * inv_det;
        float l2 = (e1.x * ep.y - e1.y * ep.x) * inv_det;
        float l0 = 1.0f - l1 - l2;
        l0 = clamp(l0, -0.25f, 1.25f);
        l1 = clamp(l1, -0.25f, 1.25f);
        l2 = clamp(l2, -0.25f, 1.25f);
        float pw0 = l0 * inv_w0;
        float pw1 = l1 * inv_w1;
        float pw2 = l2 * inv_w2;
        float psum = pw0 + pw1 + pw2;
        if (abs(psum) > 1e-8f) b = float3(pw0, pw1, pw2) * (1.0f / psum);
        float2 ndc_step = 2.0f * inv_vp_size;
        dl1 = float2( e2.y * inv_det * ndc_step.x, -e2.x * inv_det * ndc_step.y);
        dl2 = float2(-e1.y * inv_det * ndc_step.x,  e1.x * inv_det * ndc_step.y);
    }

    out_world_p = wp0 * b.x + wp1 * b.y + wp2 * b.z;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        GpuVertexAttr32 a0 = attrs[i0], a1 = attrs[i1], a2 = attrs[i2];
        float3 ln = a0.normal * b.x + a1.normal * b.y + a2.normal * b.z;
        out_world_n = transform_normal_cofactor(xf, ln);
        float3 lt = a0.tangent * b.x + a1.tangent * b.y + a2.tangent * b.z;
        float3 wt = float3(
            dot(xf.world_rel_cam[0].xyz, lt),
            dot(xf.world_rel_cam[1].xyz, lt),
            dot(xf.world_rel_cam[2].xyz, lt)
        );
        wt = wt - out_world_n * dot(wt, out_world_n);
        float tl2 = dot(wt, wt);
        if (tl2 > 1e-10f) {
            out_world_t = wt * rsqrt(tl2);
        } else {
            float3 up = (abs(out_world_n.y) < 0.9f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
            out_world_t = normalize(cross(up, out_world_n));
        }
        out_uv = a0.uv * b.x + a1.uv * b.y + a2.uv * b.z;
        float2 d1 = a1.uv - a0.uv;
        float2 d2 = a2.uv - a0.uv;
        out_duv_dx = clamp(d1 * dl1.x + d2 * dl2.x, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
        out_duv_dy = clamp(d1 * dl1.y + d2 * dl2.y, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float fl2 = dot(fn, fn);
        out_world_n = (fl2 > 1e-12f) ? (fn * rsqrt(fl2)) : float3(0.0f, 1.0f, 0.0f);
    }
}

// Shadow occlusion test: Tier 1 hardware VK_KHR_ray_query per-triangle BVH, Tier 0 analytic OBB/sphere fallback
bool test_shadow_ray(float3 ro, float3 rd, uint ignore_inst, uint inst_cap) {
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.012f;
    ray.TMax      = 64.0f;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE, 0x01u, ray);
    q.Proceed();
    return (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT);
#else
    for (uint j = 0u; j < inst_cap; ++j) {
        if (j == ignore_inst) continue;
        GpuInstanceMeta m = pc.bda_inst_meta[j];
        if (m.flags == 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;
        // Skip emissive skylight canopy from blocking sunlight onto the gallery floor
        if (m.mesh_asset_id == 5u) continue;

        GpuInstanceXform xf = pc.bda_instances[j];
        float3 oc = ro - xf.bound_sphere.xyz;
        float bs = dot(oc, rd);
        float rs = max(xf.bound_sphere.w, 0.05f) + 0.04f;
        float cs = dot(oc, oc) - rs * rs;
        if (cs > 0.0f && bs > 0.0f) continue;
        if (bs * bs - cs < 0.0f) continue;

        float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
        float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
        float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
        float3 tr = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
        float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
        float det = dot(c0, n0);
        if (abs(det) < 1e-9f) continue;
        float inv_det = 1.0f / det;
        float3 d_ro = ro - tr;
        float3 lo = float3(dot(n0, d_ro), dot(n1, d_ro), dot(n2, d_ro)) * inv_det;
        float3 ld = float3(dot(n0, rd),   dot(n1, rd),   dot(n2, rd))   * inv_det;

        if (m.mesh_asset_id == 1u) {
            float qa = dot(ld, ld);
            float qb = dot(lo, ld);
            float qc = dot(lo, lo) - 0.25f;
            float disc = qb * qb - qa * qc;
            if (disc >= 0.0f) {
                float t_far = (-qb + sqrt(disc)) / max(qa, 1e-8f);
                if (t_far > 0.005f) return true;
            }
        } else {
            float3 bmin = float3(-0.5f, -0.5f, -0.5f);
            float3 bmax = float3( 0.5f,  0.5f,  0.5f);
            uint mid = (m.mesh_asset_id < 2048u) ? m.mesh_asset_id : 0u;
            if (pc.bda_mesh_assets != nullptr && pc.bda_mesh_assets[mid].meshlet_bounds_bda != 0ULL) {
                GpuMeshBounds32* mb = (GpuMeshBounds32*)pc.bda_mesh_assets[mid].meshlet_bounds_bda;
                bmin = mb[0].min_p; bmax = mb[0].max_p;
            }
            float3 safe_ld = select(abs(ld) > float3(1e-7f, 1e-7f, 1e-7f), ld, float3(1e-7f, 1e-7f, 1e-7f));
            float3 inv_ld = float3(1.0f, 1.0f, 1.0f) / safe_ld;
            float3 t0 = (bmin - lo) * inv_ld;
            float3 t1 = (bmax - lo) * inv_ld;
            float3 tsm = min(t0, t1);
            float3 tbg = max(t0, t1);
            float tmin = max(max(tsm.x, tsm.y), tsm.z);
            float tmax = min(min(tbg.x, tbg.y), tbg.z);
            if (tmax >= max(tmin, 0.005f)) return true;
        }
    }
    return false;
#endif
}

float eval_soft_sun_shadow(float3 P, float3 N, float3 sun, uint self_inst, uint inst_cap, uint entity_id) {
    if ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u) return 1.0f;
    if (dot(N, sun) <= 0.0f) return 0.0f;
    float3 up = (abs(sun.y) > 0.9f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);
    float3 st = normalize(cross(up, sun));
    float3 sb = cross(sun, st);
    float3 ro = P + N * 0.028f;
    float lit = 0.0f;
    lit += test_shadow_ray(ro, sun, self_inst, inst_cap) ? 0.0f : 1.0f;
    lit += test_shadow_ray(ro, normalize(sun + st * 0.026f + sb * 0.015f), self_inst, inst_cap) ? 0.0f : 1.0f;
    lit += test_shadow_ray(ro, normalize(sun - st * 0.022f - sb * 0.018f), self_inst, inst_cap) ? 0.0f : 1.0f;
    return lit * (1.0f / 3.0f);
}

uint64_t pack_guide_key_raw_vis(int3 c, uint cascade, uint nx, uint ny) {
    uint64_t ux = uint64_t(uint(c.x) & 0x3FFFFu);
    uint64_t uy = uint64_t(uint(c.y) & 0x3FFFFu);
    uint64_t uz = uint64_t(uint(c.z) & 0x3FFFFu);
    uint64_t nb = uint64_t((nx & 7u) | ((ny & 7u) << 3u));
    return (ux << 46u) | (uy << 28u) | (uz << 10u) | (uint64_t(cascade & 7u) << 7u) | (nb << 1u) | 1ULL;
}

bool probe_sirius_corner(
    LightGuideBucketVis* table,
    uint bucket_mask,
    int3 cc,
    uint base_c,
    float3 N,
    float3 R,
    uint qx,
    uint qy,
    bool is_curved,
    int2 n0,
    int2 n1,
    float2 nw,
    out float3 out_rad,
    out float  out_sl,
    out float  out_nl
) {
    out_rad = float3(0.0f, 0.0f, 0.0f);
    out_sl  = 0.0f;
    out_nl  = 0.0f;
    if (!is_curved) {
        uint64_t key = pack_guide_key_raw_vis(cc, base_c, qx, qy);
        LightGuideCellVis cell;
        if (probe_bucket_pair_vis(table, bucket_mask, key, cell) && ((cell.count_and_age & 0xFFFFu) >= 1u)) {
            out_rad = unpack_rgb9e5_vis(cell.radiance_rgb9e5);
            out_sl  = eval_guide_lobe_norm(cell, R);
            out_nl  = eval_guide_lobe_norm(cell, N);
            return true;
        }
        return false;
    }
    float3 crad = float3(0.0f, 0.0f, 0.0f);
    float  csl  = 0.0f;
    float  cnl  = 0.0f;
    float  cw   = 0.0f;
    for (uint ni = 0u; ni < 4u; ++ni) {
        uint nxs = ni & 1u;
        uint nys = (ni >> 1u) & 1u;
        uint bqx = uint((nxs != 0u) ? n1.x : n0.x);
        uint bqy = uint((nys != 0u) ? n1.y : n0.y);
        float nwt = ((nxs != 0u) ? nw.x : (1.0f - nw.x))
                  * ((nys != 0u) ? nw.y : (1.0f - nw.y));
        if (nwt < 0.05f) continue;
        uint64_t key = pack_guide_key_raw_vis(cc, base_c, bqx, bqy);
        LightGuideCellVis cell;
        if (probe_bucket_pair_vis(table, bucket_mask, key, cell) && ((cell.count_and_age & 0xFFFFu) >= 1u)) {
            crad += unpack_rgb9e5_vis(cell.radiance_rgb9e5) * nwt;
            csl  += eval_guide_lobe_norm(cell, R) * nwt;
            cnl  += eval_guide_lobe_norm(cell, N) * nwt;
            cw   += nwt;
        }
    }
    if (cw <= 0.0f) return false;
    float icw = 1.0f / cw;
    out_rad = crad * icw;
    out_sl  = csl  * icw;
    out_nl  = cnl  * icw;
    return true;
}

// Continuous C1 trilinear spatial + adaptive bilinear normal Sirius GI lookup
bool sample_sirius_gi_smooth(
    LightGuideBucketVis* table,
    uint   bucket_mask,
    float3 P,
    float3 N,
    float3 R,
    float3 origin,
    float  base_cell,
    uint   cascade_cnt,
    float2 px_f,
    out float3 out_irrad,
    out float  out_spec_lobe,
    out float  out_norm_lobe
) {
    out_irrad = float3(0.0f, 0.0f, 0.0f);
    out_spec_lobe = 0.5f;
    out_norm_lobe = 0.5f;
    if (table == nullptr) return false;

    uint base_c = select_sirius_cascade_vis(P, origin, base_cell, cascade_cnt);
    float csz = base_cell * float(1u << base_c);
    float inv_c = 1.0f / max(csz, 1e-4f);

    float3 fp = P * inv_c - 0.5f;
    int3 p0 = int3(floor_i32_18b_vis(fp.x), floor_i32_18b_vis(fp.y), floor_i32_18b_vis(fp.z));
    float3 pw = saturate(fp - float3(p0));

    float2 ng = clarberg_encode_vis(N) * 8.0f;
    uint qx = min(uint(ng.x), 7u);
    uint qy = min(uint(ng.y), 7u);
    bool is_curved = max(abs(N.x), max(abs(N.y), abs(N.z))) < 0.96f;
    float2 ngb = ng - 0.5f;
    int2 n0 = clamp(int2(floor(ngb)), int2(0, 0), int2(7, 7));
    int2 n1 = min(n0 + int2(1, 1), int2(7, 7));
    float2 nw = saturate(ngb - float2(n0));

    float3 rad_sum = float3(0.0f, 0.0f, 0.0f);
    float  sl_sum = 0.0f;
    float  nl_sum = 0.0f;
    float  w_sum  = 0.0f;

    for (uint ci = 0u; ci < 8u; ++ci) {
        uint dx = ci & 1u;
        uint dy = (ci >> 1u) & 1u;
        uint dz = (ci >> 2u) & 1u;
        float sw = ((dx != 0u) ? pw.x : (1.0f - pw.x))
                 * ((dy != 0u) ? pw.y : (1.0f - pw.y))
                 * ((dz != 0u) ? pw.z : (1.0f - pw.z));
        if (sw < 0.02f) continue;

        int3 cc = p0 + int3(int(dx), int(dy), int(dz));
        float3 crad;
        float  csl, cnl;
        if (probe_sirius_corner(table, bucket_mask, cc, base_c, N, R, qx, qy, is_curved, n0, n1, nw, crad, csl, cnl)) {
            rad_sum += crad * sw;
            sl_sum  += csl  * sw;
            nl_sum  += cnl  * sw;
            w_sum   += sw;
        }
    }

    if (w_sum <= 1e-4f) {
        // Fallback to exact cell or coarse cascade
        uint64_t fkey = make_spatial_guide_key_vis(P, N, csz, base_c);
        LightGuideCellVis fcell;
        bool ok = probe_bucket_pair_vis(table, bucket_mask, fkey, fcell) && ((fcell.count_and_age & 0xFFFFu) >= 1u);
        if (!ok && base_c + 1u < cascade_cnt) {
            uint64_t ckey = make_spatial_guide_key_vis(P, N, csz * 2.0f, base_c + 1u);
            ok = probe_bucket_pair_vis(table, bucket_mask, ckey, fcell) && ((fcell.count_and_age & 0xFFFFu) >= 1u);
        }
        if (!ok) return false;
        out_irrad     = unpack_rgb9e5_vis(fcell.radiance_rgb9e5);
        out_spec_lobe = eval_guide_lobe_norm(fcell, R);
        out_norm_lobe = eval_guide_lobe_norm(fcell, N);
        return true;
    }

    float inv_w = 1.0f / w_sum;
    out_irrad     = rad_sum * inv_w;
    out_spec_lobe = sl_sum * inv_w;
    out_norm_lobe = nl_sum * inv_w;
    return true;
}

// Cook-Torrance GGX Metallic-Roughness direct lighting
float3 eval_ggx_direct(float3 N, float3 V, float3 L, float3 albedo, float roughness, float metallic, float3 light_rad) {
    float ndl = max(dot(N, L), 0.0f);
    if (ndl <= 0.0f) return float3(0.0f, 0.0f, 0.0f);
    float ndv = max(dot(N, V), 0.02f);
    float3 H  = normalize(V + L);
    float ndh = max(dot(N, H), 0.0f);
    float hdv = max(dot(H, V), 0.0f);

    float a  = max(roughness * roughness, 0.002f);
    float a2 = a * a;
    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float D = a2 / max(PI * d_den * d_den, 1e-6f);

    float k = (roughness + 1.0f);
    k = (k * k) * 0.125f;
    float gv = ndv / (ndv * (1.0f - k) + k);
    float gl = ndl / (ndl * (1.0f - k) + k);
    float G  = gv * gl;

    float3 F0 = lerp(float3(0.04f, 0.04f, 0.04f), albedo, metallic);
    float3 F  = F0 + (1.0f - F0) * pow(1.0f - hdv, 5.0f);

    float3 spec = (D * G * F) / max(4.0f * ndv * ndl, 1e-4f);
    float3 kD   = (float3(1.0f, 1.0f, 1.0f) - F) * (1.0f - metallic);
    return (kD * albedo * (1.0f / PI) + spec) * light_rad * ndl;
}

float3 aces_tonemap_srgb(float3 hdr) {
    float3 x = max(hdr, float3(0.0f, 0.0f, 0.0f));
    float3 mapped = saturate((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f));
    return pow(mapped, float3(1.0f / 2.2f, 1.0f / 2.2f, 1.0f / 2.2f));
}

bool is_selection_edge(int2 px, uint entity_id) {
    uint n_l = g_vis_buffer.Load(int3(max(px.x - 2, 0), px.y, 0)).x;
    uint n_r = g_vis_buffer.Load(int3(min(px.x + 2, int(pc.fb_width) - 1), px.y, 0)).x;
    uint n_u = g_vis_buffer.Load(int3(px.x, max(px.y - 2, 0), 0)).x;
    uint n_d = g_vis_buffer.Load(int3(px.x, min(px.y + 2, int(pc.fb_height) - 1), 0)).x;
    return (n_l != entity_id) || (n_r != entity_id) || (n_u != entity_id) || (n_d != entity_id);
}

bool try_shade_overlay_or_bg(
    int2 px, float2 frag_xy, float2 vp_uv, uint entity_id, uint material_id,
    uint selected_id, uint show_guides_overlay, uint vp_origin_x, uint vp_bottom_y, bool has_g,
    out float4 out_col
) {
    out_col = float4(0.0f, 0.0f, 0.0f, 1.0f);
    bool handled = false;
    if (show_guides_overlay != 0u && pc.bda_light_guides != 0ULL && vp_bottom_y > 120u) {
        int gx0 = int(vp_origin_x) + 14;
        int gy0 = int(vp_bottom_y) - 110;
        int gsize = 96;
        if (px.x >= gx0 && px.x < gx0 + gsize && px.y >= gy0 && px.y < gy0 + gsize) {
            uint rel_x = uint(px.x - gx0), rel_y = uint(px.y - gy0);
            uint cell_col = min((rel_x * 4u) / uint(gsize), 3u);
            uint cell_row = min((rel_y * 4u) / uint(gsize), 3u);
            float w_norm = 0.05f;
            if (has_g && pc.bda_sirius_globals[0].bda_guide_readback != 0ULL) {
                LightGuideCellVis* rb = (LightGuideCellVis*)pc.bda_sirius_globals[0].bda_guide_readback;
                LightGuideCellVis icell = rb[0];
                if ((icell.key & 1ULL) != 0ULL) {
                    w_norm = float(guide_bin_u8(icell, cell_row, cell_col)) * (1.0f / 255.0f);
                }
            }
            float3 hc = heatmap_sirius(w_norm);
            if (((rel_x * 4u) % uint(gsize)) < 4u || ((rel_y * 4u) % uint(gsize)) < 4u) hc = float3(0.08f, 0.10f, 0.14f);
            if (rel_x < 2u || rel_y < 2u || rel_x >= uint(gsize - 2) || rel_y >= uint(gsize - 2)) hc = float3(0.23f, 0.51f, 0.96f);
            out_col = float4(hc, 1.0f);
            handled = true;
        }
    }
    if (!handled && entity_id == 0u) {
        float3 top_col = float3(0.024f, 0.028f, 0.038f);
        float3 bot_col = float3(0.046f, 0.054f, 0.070f);
        float3 bg = lerp(top_col, bot_col, saturate(vp_uv.y));
        float2 g = abs(frac(frag_xy * (1.0f / 40.0f)) - 0.5f);
        float grid = (min(g.x, g.y) < 0.018f) ? 0.010f : 0.0f;
        if (has_g && ((pc.bda_sirius_globals[0].flags & 2u) != 0u)) discard;
        out_col = float4(bg + grid, 1.0f);
        handled = true;
    }
    if (!handled && (entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
        float3 gcol = gizmo_axis_color(entity_id, material_id);
        bool active_gizmo = (selected_id != 0u && entity_id == selected_id) || ((entity_id & 0x100u) != 0u);
        if (active_gizmo) {
            bool edge = is_selection_edge(px, entity_id);
            gcol = edge ? float3(1.0f, 0.96f, 0.72f) : lerp(gcol, float3(1.0f, 0.96f, 0.85f), 0.30f);
        }
        out_col = float4(saturate(gcol), 1.0f);
        handled = true;
    }
    return handled;
}

[shader("fragment")]
float4 fs_resolve(ResolveVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    int2 px = int2(frag_coord.xy);
    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    uint entity_id = vis.x;
    uint prim_id = vis.y & 0x003FFFFFu;
    uint material_id = (vis.y >> 22u) & 0x3FFu;
    if (material_id == 0u) material_id = entity_id & VIS_ENTITY_ID_MASK;

    uint2 cursor = uint2(pc.cursor_packed_xy & 0xFFFFu, pc.cursor_packed_xy >> 16u);
    if (uint(px.x) == cursor.x && uint(px.y) == cursor.y && pc.bda_pick_readback != nullptr) {
        pc.bda_pick_readback[0] = entity_id;
    }

    uint selected_id = pc.pad.x;
    uint show_guides_overlay = pc.pad.y;
    uint vp_origin_x = pc.pad.z & 0xFFFFu;
    uint vp_bottom_y = (pc.pad.z >> 16u) & 0xFFFFu;

    bool has_g = (pc.bda_sirius_globals != nullptr);
    float base_cell = (has_g && pc.bda_sirius_globals[0].base_cell_size > 1e-4f)
        ? pc.bda_sirius_globals[0].base_cell_size : 0.45f;
    float3 sirius_origin = has_g ? pc.bda_sirius_globals[0].origin : float3(0.0f, 0.0f, 0.0f);
    uint cascade_cnt = (has_g && pc.bda_sirius_globals[0].cascade_count > 0u)
        ? pc.bda_sirius_globals[0].cascade_count : 4u;
    uint active_inst = (has_g && pc.bda_sirius_globals[0].active_instance_count > 0u)
        ? min(pc.bda_sirius_globals[0].active_instance_count, 48u) : 4u;

    float vp_x = has_g ? float(pc.bda_sirius_globals[0].pad.y & 0xFFFFu) : 0.0f;
    float vp_y = has_g ? float((pc.bda_sirius_globals[0].pad.y >> 16u) & 0xFFFFu) : 0.0f;
    float vp_w = (has_g && (pc.bda_sirius_globals[0].pad.z & 0xFFFFu) > 0u)
        ? float(pc.bda_sirius_globals[0].pad.z & 0xFFFFu) : max(float(pc.fb_width), 1.0f);
    float vp_h = (has_g && ((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu) > 0u)
        ? float((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu) : max(float(pc.fb_height), 1.0f);

    float2 vp_uv = (frag_coord.xy - float2(vp_x, vp_y)) / float2(vp_w, vp_h);
    float4 final_col = float4(0.0f, 0.0f, 0.0f, 1.0f);
    if (!try_shade_overlay_or_bg(px, frag_coord.xy, vp_uv, entity_id, material_id,
                                 selected_id, show_guides_overlay, vp_origin_x, vp_bottom_y, has_g, final_col)) {

    uint inst_idx = 0u;
    GpuInstanceXform inst_xf;
    GpuInstanceMeta  inst_meta;
    float3 P = float3(0.0f, 0.5f, 0.0f);
    float3 N = float3(0.0f, 1.0f, 0.0f);
    float3 T = float3(1.0f, 0.0f, 0.0f);
    float2 surf_uv = float2(0.0f, 0.0f);
    float2 duv_dx  = float2(0.002f, 0.0f);
    float2 duv_dy  = float2(0.0f, 0.002f);

    if (resolve_instance_full(entity_id, inst_idx, inst_xf, inst_meta)) {
        float2 ndc_p = vp_uv * 2.0f - 1.0f;
        reconstruct_barycentric_surface(
            inst_xf, inst_meta, prim_id, ndc_p, float2(1.0f / vp_w, 1.0f / vp_h),
            P, N, T, surf_uv, duv_dx, duv_dy
        );
    }

    float3 N_geom = N;
    GpuMaterial32 mat = load_pbr_material(material_id);
    // Global Bindless Mipmapped PBR Texture Sampling (SampleGrad with analytic barycentric UV derivatives)
    if (has_g && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(pc.bda_sirius_globals[0].bda_materials + 512ULL * 32ULL);
        GpuMaterialTexInfo16 ti = tinfos[midx];
        float2 suv  = surf_uv * ti.uv_scale;
        float2 sdx  = duv_dx  * ti.uv_scale;
        float2 sdy  = duv_dy  * ti.uv_scale;
        if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
            float3 tex_alb = sample_bindless_pbr(ti.albedo_slot, suv, sdx, sdy).rgb;
            mat.albedo = ((pc.bda_sirius_globals[0].flags & 2u) != 0u) ? (mat.albedo * tex_alb) : lerp(mat.albedo, tex_alb, 0.85f);
        }
        if ((ti.flags & 2u) != 0u && ti.nrm_arm_slot < 4096u) {
            float4 na = sample_bindless_pbr(ti.nrm_arm_slot, suv, sdx, sdy);
            float2 nxy = na.rg * 2.0f - 1.0f;
            float  nz  = sqrt(max(1.0f - dot(nxy, nxy), 0.16f));
            float3 B   = cross(N_geom, T);
            N = normalize(T * (nxy.x * 0.45f) + B * (nxy.y * 0.45f) + N_geom * nz);
            mat.roughness = clamp(na.b, 0.06f, 0.98f);
            mat.metallic  = saturate(na.a);
        }
    }

    float4 gi_den_sample = float4(0.0f, 0.0f, 0.0f, 0.0f);
    if (has_g && pc.sirius_guiding_enabled != 0u && pc.bda_sirius_globals[0].staging_count < 4096u) {
        gi_den_sample = sample_bindless_pbr(
            pc.bda_sirius_globals[0].staging_count, saturate(vp_uv),
            float2(0.0f, 0.0f), float2(0.0f, 0.0f)
        );
    }

    float3 cam_pos = (pc.bda_camera != nullptr) ? pc.bda_camera->cam_local_m : float3(0.0f, 2.5f, 6.5f);
    float3 V = normalize(cam_pos - P);
    float3 R = reflect(-V, N);
    float3 sun = normalize(pc.sun_dir);

    float sun_vis = eval_soft_sun_shadow(P, N_geom, sun, inst_idx, active_inst, entity_id);
    // Warm golden-hour sculptural sunlight (~4800K) igniting brushed titanium chamfers & diagonal RT-1 shafts
    float3 sun_rad = float3(5.85f, 4.45f, 2.75f);
    float3 hdr = eval_ggx_direct(N, V, sun, mat.albedo, mat.roughness, mat.metallic, sun_rad * sun_vis);

    // Deep museum chiaroscuro baseline fill (preserves rich obsidian shadows)
    float3 F0 = lerp(float3(0.04f, 0.04f, 0.04f), mat.albedo, mat.metallic);
    float ndv = max(dot(N, V), 0.02f);
    float r_inv = 1.0f - mat.roughness;
    float3 F_env = F0 + (max(float3(r_inv, r_inv, r_inv), F0) - F0) * pow(1.0f - ndv, 5.0f);
    float3 kD_env = (float3(1.0f, 1.0f, 1.0f) - F_env) * (1.0f - mat.metallic);

    float3 base_sky = lerp(float3(0.022f, 0.026f, 0.036f), float3(0.055f, 0.072f, 0.105f), N.y * 0.5f + 0.5f);
    hdr += kD_env * mat.albedo * (base_sky * ((has_g && ((pc.bda_sirius_globals[0].flags & 2u) != 0u)) ? 2.5f : 0.38f));

    // Architectural studio environment reflection (obsidian floor + warm travertine rim + overhead skylight strip)
    float3 env_refl = lerp(float3(0.015f, 0.020f, 0.030f), float3(0.72f, 0.64f, 0.52f), saturate(R.y * 0.5f + 0.5f));
    hdr += F_env * env_refl * (1.22f - mat.roughness * 0.92f);

    float guide_heat = 0.0f;
    bool  has_heat   = false;
    // Real Surface-to-Surface Sirius RCPG Indirect GI (Diffuse Color Bleed + Glossy Bounce)
    if (pc.sirius_guiding_enabled != 0u && pc.bda_light_guides != 0ULL) {
        LightGuideBucketVis* table = (LightGuideBucketVis*)pc.bda_light_guides;
        float3 gi_irrad;
        float  spec_lobe, norm_lobe;
        if (sample_sirius_gi_smooth(
                table, pc.light_guide_bucket_mask, P, N_geom, R,
                sirius_origin, base_cell, cascade_cnt, frag_coord.xy,
                gi_irrad, spec_lobe, norm_lobe)) {
            if (gi_den_sample.a > 0.5f) {
                gi_irrad = lerp(gi_irrad, gi_den_sample.rgb, 0.30f);
            }
            hdr += kD_env * mat.albedo * gi_irrad * 1.15f;
            float gloss = (1.0f - mat.roughness) * (1.0f - mat.roughness);
            hdr += F_env * gi_irrad * (0.45f + 1.15f * spec_lobe) * gloss;
            if (show_guides_overlay != 0u) {
                guide_heat = norm_lobe;
                has_heat   = true;
            }
        }
    }

    hdr += mat.emissive;
    float3 col = aces_tonemap_srgb(hdr);
    if (has_heat) {
        col = lerp(col, heatmap_sirius(guide_heat), 0.45f);
    } else if (selected_id != 0u && entity_id == selected_id) {
        bool edge = is_selection_edge(px, entity_id);
        col = edge ? float3(0.10f, 0.78f, 0.56f) : lerp(col, float3(0.85f, 1.0f, 0.94f), 0.02f);
    }
    final_col = float4(saturate(col), 1.0f);
    }
    return final_col;
}
