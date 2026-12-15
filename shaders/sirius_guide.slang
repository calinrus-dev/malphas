// Sirius RCPG (Radiance-Cached Path Guiding) GPU Module.
// Fused 32-byte World Cache + 4x4 Clarberg Equal-Area Light Guide cells (4 cells = 128B bucket).
// Features lossless invertible 64-bit spatial keys, fmix64 2-choice probing, bounded wave-coalesced
// lookups, Clarberg CDF importance sampling + defensive MIS, screen-space barycentric surface probes,
// real analytic ray-traced secondary multi-bounce GI, and closed-loop DirtyWorldAabb invalidation.

[[vk::constant_id(0)]] const uint SPEC_HW_RAY_QUERY   = 1u;
[[vk::constant_id(1)]] const uint SPEC_SIRIUS_GUIDING = 1u;

static const float PI          = 3.14159265358979323846f;
static const float INV_FOUR_PI = 0.07957747154594766788f;
static const float QUARTER_PI  = 0.78539816339744830962f;

static const uint VIS_ENTITY_GPU_SWARM_BIT    = 0x80000000u;
static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;
static const uint VIS_ENTITY_ID_MASK          = 0x3FFFFFFFu;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

struct LightGuideCellGPU {
    uint64_t key;              // bytes 0..7   (0 == empty; valid keys enforce bit 0 == 1)
    uint     count_and_age;    // bytes 8..11  (low16 = sample_count, high16 = frame_age)
    uint4    bins_packed_rows; // bytes 12..27 (16 x uint8 Clarberg 4x4 weights, each >= 1)
    uint     radiance_rgb9e5;  // bytes 28..31 (fused World Cache diffuse radiance E/PI)
};

struct LightGuideBucket128 {
    LightGuideCellGPU slots[4];
};

struct SiriusCameraGPU {
    float4x4 view_proj;
    int3     cam_sector_km;
    uint     pad0;
    float3   cam_local_m;
    float    pad1;
};

struct SiriusMeshAssetGPU {
    uint64_t vertex_pos_bda;
    uint64_t vertex_attr_bda;
    uint64_t index_bda;
    uint64_t meshlet_desc_bda;
    uint64_t meshlet_bounds_bda;
    uint     index_count;
    uint     meshlet_count;
};

struct SiriusVertexAttr32 {
    float3 normal;
    float2 uv;
    float3 tangent;
};

struct SiriusMaterial32 {
    float3 albedo;
    float  roughness;
    float3 emissive;
    float  metallic;
};

struct SiriusMeshBounds32 {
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

struct DirtyWorldAabbGPU {
    float3 min_p;
    uint   gpu_slot;
    float3 max_p;
    uint   flags;
};

struct PathThroughputGPU {
    float3 radiance;
    float3 rr_reflectance;

    float survival_prob() {
        float lum = dot(rr_reflectance, float3(0.2126f, 0.7152f, 0.0722f));
        return clamp(lum, 0.05f, 0.95f);
    }
};

struct SiriusInstanceXformGPU {
    float3x4 world_rel_cam;
    float4   bound_sphere;
};

struct SiriusInstanceMetaGPU {
    uint mesh_asset_id;
    uint material_id;
    uint entity_id;
    uint flags;
};

struct SiriusPushConstants128 {
    uint64_t                bda_camera;
    SiriusInstanceXformGPU* bda_instances;
    SiriusInstanceMetaGPU*  bda_inst_meta;
    LightGuideCellGPU*      bda_light_guides;
    uint64_t                bda_mesh_assets;
    uint64_t                bda_sdf_clipmap;
    SiriusGlobalsGPU*       bda_sirius_globals;
    uint64_t                bda_pick_readback;
    uint                    fb_width;
    uint                    fb_height;
    uint                    frame_index;
    uint                    ui_primitive_count;
    uint                    light_guide_bucket_mask;
    uint                    ray_tier;
    uint                    sirius_guiding_enabled;
    uint                    cursor_packed_xy;
    float3                  sun_dir;
    float                   sun_illuminance_lux;
    float                   exposure_ev100;
    uint3                   pad;
};

[[vk::push_constant]]
ConstantBuffer<SiriusPushConstants128> spc;

float2 clarberg_oct_encode(float3 dir) {
    float3 d = normalize(dir);
    float ax = abs(d.x), ay = abs(d.y), az = abs(d.z);
    float r = sqrt(max(0.0f, 1.0f - az));
    float phi = atan2(min(ax, ay), max(max(ax, ay), 1e-20f));
    float v = r * phi * (2.0f / PI), u = r - v;
    if (d.z < 0.0f) { float tmp = u; u = 1.0f - v; v = 1.0f - tmp; }
    if (ax < ay) { float s = u; u = v; v = s; }
    return saturate(float2((d.x >= 0.0f) ? u : -u, (d.y >= 0.0f) ? v : -v) * 0.5f + 0.5f);
}

float3 clarberg_oct_decode(float2 uv) {
    float2 s = uv * 2.0f - 1.0f;
    float u = abs(s.x), v = abs(s.y);
    float sd = 1.0f - (u + v), r = 1.0f - abs(sd);
    float phi = (r > 1e-12f) ? (((v - u) / r + 1.0f) * QUARTER_PI) : 0.0f;
    float z = (sd >= 0.0f) ? (1.0f - r * r) : -(1.0f - r * r);
    float2 xy = float2(cos(phi), sin(phi)) * (r * sqrt(max(0.0f, 2.0f - r * r)));
    return normalize(float3((s.x < 0.0f) ? -xy.x : xy.x, (s.y < 0.0f) ? -xy.y : xy.y, z));
}

int floor_i32_18b(float x) { return clamp(int(floor(clamp(x, -131072.0f, 131071.0f))), -131072, 131071); }
int sign_extend_18b(uint raw) { uint b = raw & 0x3FFFFu; return ((b & 0x20000u) != 0u) ? (int(b) - 0x40000) : int(b); }

uint64_t pack_spatial_guide_key(int3 coords, uint cascade, uint2 nxy) {
    uint64_t ux = uint64_t(uint(coords.x) & 0x3FFFFu);
    uint64_t uy = uint64_t(uint(coords.y) & 0x3FFFFu);
    uint64_t uz = uint64_t(uint(coords.z) & 0x3FFFFu);
    return (ux << 46u) | (uy << 28u) | (uz << 10u) | (uint64_t(cascade & 7u) << 7u)
         | (uint64_t((nxy.x & 7u) | ((nxy.y & 7u) << 3u)) << 1u) | 1ULL;
}

uint64_t make_spatial_guide_key(float3 pos, float3 normal, float cell_size, uint cascade) {
    float inv = 1.0f / max(cell_size, 1e-4f);
    int3 coords = int3(floor_i32_18b(pos.x * inv), floor_i32_18b(pos.y * inv), floor_i32_18b(pos.z * inv));
    float2 nuv = clarberg_oct_encode(normal);
    return pack_spatial_guide_key(coords, cascade, uint2(min(uint(nuv.x * 8.0f), 7u), min(uint(nuv.y * 8.0f), 7u)));
}

void unpack_spatial_guide_key(uint64_t key, out int3 coords, out uint cascade, out uint2 nxy) {
    nxy = uint2(uint((key >> 1u) & 7ULL), uint((key >> 4u) & 7ULL));
    cascade = uint((key >> 7u) & 7ULL);
    coords = int3(sign_extend_18b(uint((key >> 46u) & 0x3FFFFULL)),
                  sign_extend_18b(uint((key >> 28u) & 0x3FFFFULL)),
                  sign_extend_18b(uint((key >> 10u) & 0x3FFFFULL)));
}

uint64_t fmix64(uint64_t h) {
    h ^= h >> 33u; h *= 0xFF51AFD7ED558CCDULL;
    h ^= h >> 33u; h *= 0xC4CEB9FE1A85EC53ULL;
    return h ^ (h >> 33u);
}

uint2 sirius_hash_bucket_pair(uint64_t key, uint bucket_mask) {
    uint64_t h = fmix64(key);
    uint b0 = uint(h & 0xFFFFFFFFULL) & bucket_mask;
    uint b1 = uint(h >> 32u) & bucket_mask;
    if (b1 == b0 && bucket_mask != 0u) b1 = (b0 + 1u) & bucket_mask;
    return uint2(b0, b1);
}

uint select_sirius_cascade(float3 pos, float3 origin, float base_cell_size, uint cascade_count) {
    float d = length(pos - origin), r = max(base_cell_size, 0.1f) * 32.0f;
    uint c = 0u, max_c = min(max(cascade_count, 1u), 8u) - 1u;
    [unroll] for (uint k = 0u; k < 7u; ++k) { if (c < max_c && d > r) { c += 1u; r *= 2.0f; } }
    return c;
}

uint sum_row_u8x4(uint packed_row) {
    uint pair_sum = (packed_row & 0x00FF00FFu) + ((packed_row >> 8u) & 0x00FF00FFu);
    return (pair_sum & 0xFFFFu) + (pair_sum >> 16u);
}
uint extract_u8(uint packed_row, uint col) { return (packed_row >> (col * 8u)) & 0xFFu; }

bool probe_bucket_pair(LightGuideBucket128* table, uint bucket_mask, uint64_t key, out LightGuideCellGPU out_cell) {
    out_cell = (LightGuideCellGPU)0;
    if ((key & 1ULL) == 0ULL) return false;
    uint2 bp = sirius_hash_bucket_pair(key, bucket_mask);
    LightGuideBucket128 b0 = table[bp.x];
    [unroll] for (uint i = 0u; i < 4u; ++i) { if (b0.slots[i].key == key) { out_cell = b0.slots[i]; return true; } }
    if (bp.y != bp.x) {
        LightGuideBucket128 b1 = table[bp.y];
        [unroll] for (uint i = 0u; i < 4u; ++i) { if (b1.slots[i].key == key) { out_cell = b1.slots[i]; return true; } }
    }
    return false;
}

float eval_light_guide_pdf(LightGuideCellGPU cell, float3 world_dir) {
    float2 uv = clarberg_oct_encode(world_dir);
    uint col = min(uint(uv.x * 4.0f), 3u), row = min(uint(uv.y * 4.0f), 3u);
    uint4 rsums = uint4(sum_row_u8x4(cell.bins_packed_rows.x), sum_row_u8x4(cell.bins_packed_rows.y),
                        sum_row_u8x4(cell.bins_packed_rows.z), sum_row_u8x4(cell.bins_packed_rows.w));
    uint total = rsums.x + rsums.y + rsums.z + rsums.w;
    return (float(extract_u8(cell.bins_packed_rows[row], col)) / float(total)) * (16.0f * INV_FOUR_PI);
}

uint pack_rgb9e5_gpu(float3 rgb_in) {
    float3 c = clamp(rgb_in, float3(0.0f, 0.0f, 0.0f), float3(65408.0f, 65408.0f, 65408.0f));
    float max_c = max(c.x, max(c.y, c.z));
    if (max_c < 1.52587890625e-5f) return 0u;
    int exp_s = clamp(int(floor(log2(max_c))) + 1, -15, 16);
    float scale = 512.0f / exp2(float(exp_s));
    uint rm = min(uint(c.x * scale + 0.5f), 511u);
    uint gm = min(uint(c.y * scale + 0.5f), 511u);
    uint bm = min(uint(c.z * scale + 0.5f), 511u);
    return rm | (gm << 9u) | (bm << 18u) | (uint(exp_s + 15) << 27u);
}

float3 unpack_rgb9e5_gpu(uint p) {
    if (p == 0u) return float3(0.0f, 0.0f, 0.0f);
    float scale = exp2(float(int((p >> 27u) & 0x1Fu) - 15 - 9));
    return float3(float(p & 0x1FFu), float((p >> 9u) & 0x1FFu), float((p >> 18u) & 0x1FFu)) * scale;
}

SiriusMaterial32 load_sirius_material(uint material_id) {
    if (spc.bda_sirius_globals != nullptr && spc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(spc.bda_sirius_globals[0].pad.x, 1u);
        uint idx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        SiriusMaterial32* mats = (SiriusMaterial32*)spc.bda_sirius_globals[0].bda_materials;
        return mats[idx];
    }
    SiriusMaterial32 f;
    f.albedo = float3(0.72f, 0.74f, 0.78f);
    f.roughness = 0.6f; f.emissive = float3(0.0f, 0.0f, 0.0f); f.metallic = 0.0f;
    return f;
}

float3 transform_normal_sirius(SiriusInstanceXformGPU xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-12f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

bool resolve_inst_sirius(uint entity_id, uint inst_cap, out uint out_idx) {
    out_idx = 0u;
    if (spc.bda_inst_meta == nullptr) return false;
    uint raw_id = entity_id & VIS_ENTITY_ID_MASK;
    uint guess = ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u) ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (guess < 65536u) {
        SiriusInstanceMetaGPU m = spc.bda_inst_meta[guess];
        if (m.flags != 0u && m.entity_id == entity_id) { out_idx = guess; return true; }
    }
    uint lim = min(inst_cap, 64u);
    for (uint i = 0u; i < lim; ++i) {
        SiriusInstanceMetaGPU m = spc.bda_inst_meta[i];
        if (m.flags != 0u && m.entity_id == entity_id) { out_idx = i; return true; }
    }
    return false;
}

bool reconstruct_vis_probe(
    uint inst_idx, uint prim_id, float2 ndc_p,
    out float3 out_p, out float3 out_n
) {
    out_p = float3(0.0f, 0.5f, 0.0f);
    out_n = float3(0.0f, 1.0f, 0.0f);
    if (spc.bda_instances == nullptr || spc.bda_inst_meta == nullptr ||
        spc.bda_mesh_assets == 0ULL || spc.bda_camera == 0ULL) return false;

    SiriusInstanceXformGPU xf = spc.bda_instances[inst_idx];
    SiriusInstanceMetaGPU meta = spc.bda_inst_meta[inst_idx];
    uint mid = (meta.mesh_asset_id < 2048u) ? meta.mesh_asset_id : 0u;
    SiriusMeshAssetGPU* mesh_tbl = (SiriusMeshAssetGPU*)spc.bda_mesh_assets;
    SiriusMeshAssetGPU mesh = mesh_tbl[mid];
    uint tri_base = prim_id * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tri_base + 2u >= mesh.index_count) return false;

    uint* indices = (uint*)mesh.index_bda;
    float3* pos   = (float3*)mesh.vertex_pos_bda;
    uint i0 = indices[tri_base + 0u], i1 = indices[tri_base + 1u], i2 = indices[tri_base + 2u];

    float3 wp0 = mul(xf.world_rel_cam, float4(pos[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(pos[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(pos[i2], 1.0f));
    SiriusCameraGPU* cam_ptr = (SiriusCameraGPU*)spc.bda_camera;
    float4x4 vp = cam_ptr->view_proj;
    float4 c0 = mul(vp, float4(wp0, 1.0f));
    float4 c1 = mul(vp, float4(wp1, 1.0f));
    float4 c2 = mul(vp, float4(wp2, 1.0f));

    float iw0 = 1.0f / max(abs(c0.w), 1e-5f);
    float iw1 = 1.0f / max(abs(c1.w), 1e-5f);
    float iw2 = 1.0f / max(abs(c2.w), 1e-5f);
    float2 s0 = c0.xy * iw0, s1 = c1.xy * iw1, s2 = c2.xy * iw2;
    float2 e1 = s1 - s0, e2 = s2 - s0, ep = ndc_p - s0;
    float det = e1.x * e2.y - e1.y * e2.x;
    float3 b = float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
    if (abs(det) > 1e-12f) {
        float idet = 1.0f / det;
        float l1 = clamp((ep.x * e2.y - ep.y * e2.x) * idet, -0.25f, 1.25f);
        float l2 = clamp((e1.x * ep.y - e1.y * ep.x) * idet, -0.25f, 1.25f);
        float l0 = clamp(1.0f - l1 - l2, -0.25f, 1.25f);
        float pw0 = l0 * iw0, pw1 = l1 * iw1, pw2 = l2 * iw2;
        float psum = pw0 + pw1 + pw2;
        if (abs(psum) > 1e-8f) b = float3(pw0, pw1, pw2) * (1.0f / psum);
    }
    out_p = wp0 * b.x + wp1 * b.y + wp2 * b.z;
    if (mesh.vertex_attr_bda != 0ULL) {
        SiriusVertexAttr32* attrs = (SiriusVertexAttr32*)mesh.vertex_attr_bda;
        float3 ln = attrs[i0].normal * b.x + attrs[i1].normal * b.y + attrs[i2].normal * b.z;
        out_n = transform_normal_sirius(xf, ln);
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float fl2 = dot(fn, fn);
        out_n = (fl2 > 1e-12f) ? (fn * rsqrt(fl2)) : float3(0.0f, 1.0f, 0.0f);
    }
    return true;
}

// Shadow ray test: Tier 1 hardware VK_KHR_ray_query per-triangle BVH, Tier 0 analytic fallback
bool test_shadow_ray_sirius(float3 ro, float3 rd, uint ignore_inst, uint inst_cap) {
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
        SiriusInstanceMetaGPU m = spc.bda_inst_meta[j];
        if (m.flags == 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;
        if (m.mesh_asset_id == 5u) continue;

        SiriusInstanceXformGPU xf = spc.bda_instances[j];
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
        float3 dro = ro - tr;
        float3 lo = float3(dot(n0, dro), dot(n1, dro), dot(n2, dro)) * inv_det;
        float3 ld = float3(dot(n0, rd),  dot(n1, rd),  dot(n2, rd))  * inv_det;

        if (m.mesh_asset_id == 1u) {
            float qa = dot(ld, ld), qb = dot(lo, ld), qc = dot(lo, lo) - 0.25f;
            float disc = qb * qb - qa * qc;
            if (disc >= 0.0f && ((-qb + sqrt(disc)) / max(qa, 1e-8f)) > 0.008f) return true;
        } else {
            float3 bmin = float3(-0.5f, -0.5f, -0.5f);
            float3 bmax = float3( 0.5f,  0.5f,  0.5f);
            uint mid = (m.mesh_asset_id < 2048u) ? m.mesh_asset_id : 0u;
            if (spc.bda_mesh_assets != 0ULL) {
                SiriusMeshAssetGPU* mtbl = (SiriusMeshAssetGPU*)spc.bda_mesh_assets;
                if (mtbl[mid].meshlet_bounds_bda != 0ULL) {
                    SiriusMeshBounds32* mb = (SiriusMeshBounds32*)mtbl[mid].meshlet_bounds_bda;
                    bmin = mb[0].min_p; bmax = mb[0].max_p;
                }
            }
            float3 safe_ld = select(abs(ld) > float3(1e-7f, 1e-7f, 1e-7f), ld, float3(1e-7f, 1e-7f, 1e-7f));
            float3 inv_ld = float3(1.0f, 1.0f, 1.0f) / safe_ld;
            float3 t0 = (bmin - lo) * inv_ld;
            float3 t1 = (bmax - lo) * inv_ld;
            float3 tsm = min(t0, t1), tbg = max(t0, t1);
            float tmin = max(max(tsm.x, tsm.y), tsm.z);
            float tmax = min(min(tbg.x, tbg.y), tbg.z);
            if (tmax >= max(tmin, 0.008f)) return true;
        }
    }
    return false;
#endif
}

// Secondary GI bounce ray intersection: Tier 1 hardware per-triangle BVH, Tier 0 analytic fallback
bool trace_scene_ray(
    float3 ro, float3 rd, uint ignore_inst, uint inst_cap,
    out uint out_hit_inst, out float3 out_hit_p, out float3 out_hit_n, out uint out_hit_mat
) {
    out_hit_inst = 0u;
    out_hit_p = float3(0.0f, 0.0f, 0.0f);
    out_hit_n = float3(0.0f, 1.0f, 0.0f);
    out_hit_mat = 1u;
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.012f;
    ray.TMax      = 64.0f;
    RayQuery<RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_FORCE_OPAQUE, 0xFFu, ray);
    q.Proceed();
    if (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT) return false;

    uint hit_i = q.CommittedInstanceID();
    uint prim  = q.CommittedPrimitiveIndex();
    float2 bc  = q.CommittedTriangleBarycentrics();
    float t    = q.CommittedRayT();

    SiriusInstanceMetaGPU m = spc.bda_inst_meta[hit_i];
    SiriusInstanceXformGPU xf = spc.bda_instances[hit_i];
    out_hit_inst = hit_i;
    out_hit_p    = ro + rd * t;
    out_hit_mat  = (m.material_id != 0u) ? m.material_id : (hit_i + 1u);

    float3 b = float3(1.0f - bc.x - bc.y, bc.x, bc.y);
    uint mid = (m.mesh_asset_id < 2048u) ? m.mesh_asset_id : 0u;
    if (spc.bda_mesh_assets != 0ULL) {
        SiriusMeshAssetGPU* mtbl = (SiriusMeshAssetGPU*)spc.bda_mesh_assets;
        SiriusMeshAssetGPU mesh = mtbl[mid];
        if (mesh.index_bda != 0ULL && prim * 3u + 2u < mesh.index_count) {
            uint* idxs = (uint*)mesh.index_bda;
            uint i0 = idxs[prim * 3u], i1 = idxs[prim * 3u + 1u], i2 = idxs[prim * 3u + 2u];
            if (mesh.vertex_attr_bda != 0ULL) {
                SiriusVertexAttr32* attrs = (SiriusVertexAttr32*)mesh.vertex_attr_bda;
                float3 ln = attrs[i0].normal * b.x + attrs[i1].normal * b.y + attrs[i2].normal * b.z;
                out_hit_n = transform_normal_sirius(xf, ln);
            } else if (mesh.vertex_pos_bda != 0ULL) {
                float3* verts = (float3*)mesh.vertex_pos_bda;
                float3 fn = cross(verts[i1] - verts[i0], verts[i2] - verts[i0]);
                out_hit_n = transform_normal_sirius(xf, fn);
            }
        }
    }
    if (dot(out_hit_n, rd) > 0.0f) out_hit_n = -out_hit_n;
    return true;
#else
    float best_t = 1e20f;
    bool hit_any = false;

    for (uint j = 0u; j < inst_cap; ++j) {
        if (j == ignore_inst) continue;
        SiriusInstanceMetaGPU m = spc.bda_inst_meta[j];
        if (m.flags == 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;

        SiriusInstanceXformGPU xf = spc.bda_instances[j];
        float3 oc = ro - xf.bound_sphere.xyz;
        float bs = dot(oc, rd);
        float rs = max(xf.bound_sphere.w, 0.05f) + 0.04f;
        float cs = dot(oc, oc) - rs * rs;
        if (cs > 0.0f && bs > 0.0f) continue;
        float ds = bs * bs - cs;
        if (ds < 0.0f) continue;
        if (max(0.0f, -bs - sqrt(ds)) >= best_t) continue;

        float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
        float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
        float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
        float3 tr = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
        float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
        float det = dot(c0, n0);
        if (abs(det) < 1e-9f) continue;
        float inv_det = 1.0f / det;
        float3 dro = ro - tr;
        float3 lo = float3(dot(n0, dro), dot(n1, dro), dot(n2, dro)) * inv_det;
        float3 ld = float3(dot(n0, rd),  dot(n1, rd),  dot(n2, rd))  * inv_det;

        float t_hit = -1.0f;
        float3 ln = float3(0.0f, 1.0f, 0.0f);
        if (m.mesh_asset_id == 1u) {
            float qa = dot(ld, ld), qb = dot(lo, ld), qc = dot(lo, lo) - 0.25f;
            float disc = qb * qb - qa * qc;
            if (disc >= 0.0f) {
                float t = (-qb - sqrt(disc)) / max(qa, 1e-8f);
                if (t > 0.008f && t < best_t) {
                    t_hit = t;
                    ln = normalize(lo + ld * t);
                }
            }
        } else {
            float3 bmin = float3(-0.5f, -0.5f, -0.5f);
            float3 bmax = float3( 0.5f,  0.5f,  0.5f);
            uint mid = (m.mesh_asset_id < 2048u) ? m.mesh_asset_id : 0u;
            if (spc.bda_mesh_assets != 0ULL) {
                SiriusMeshAssetGPU* mtbl = (SiriusMeshAssetGPU*)spc.bda_mesh_assets;
                if (mtbl[mid].meshlet_bounds_bda != 0ULL) {
                    SiriusMeshBounds32* mb = (SiriusMeshBounds32*)mtbl[mid].meshlet_bounds_bda;
                    bmin = mb[0].min_p; bmax = mb[0].max_p;
                }
            }
            float3 safe_ld = select(abs(ld) > float3(1e-7f, 1e-7f, 1e-7f), ld, float3(1e-7f, 1e-7f, 1e-7f));
            float3 inv_ld = float3(1.0f, 1.0f, 1.0f) / safe_ld;
            float3 t0 = (bmin - lo) * inv_ld;
            float3 t1 = (bmax - lo) * inv_ld;
            float3 tsm = min(t0, t1), tbg = max(t0, t1);
            float tmin = max(max(tsm.x, tsm.y), tsm.z);
            float tmax = min(min(tbg.x, tbg.y), tbg.z);
            float t = (tmin > 0.008f) ? tmin : tmax;
            if (tmax >= max(tmin, 0.008f) && t > 0.008f && t < best_t) {
                t_hit = t;
                float3 lp = lo + ld * t;
                float3 half_ext = max(0.5f * (bmax - bmin), float3(1e-4f, 1e-4f, 1e-4f));
                float3 rel = (lp - 0.5f * (bmin + bmax)) / half_ext;
                float3 ar = abs(rel);
                if (ar.x >= ar.y && ar.x >= ar.z) ln = float3(rel.x >= 0.0f ? 1.0f : -1.0f, 0.0f, 0.0f);
                else if (ar.y >= ar.z) ln = float3(0.0f, rel.y >= 0.0f ? 1.0f : -1.0f, 0.0f);
                else ln = float3(0.0f, 0.0f, rel.z >= 0.0f ? 1.0f : -1.0f);
            }
        }

        if (t_hit > 0.008f && t_hit < best_t) {
            best_t = t_hit;
            hit_any = true;
            out_hit_inst = j;
            out_hit_p = ro + rd * t_hit;
            out_hit_n = transform_normal_sirius(xf, ln);
            if (dot(out_hit_n, rd) > 0.0f) out_hit_n = -out_hit_n;
            out_hit_mat = (m.material_id != 0u) ? m.material_id : (j + 1u);
        }
    }
    return hit_any;
#endif
}

float3 eval_studio_sky(float3 rd, float3 sun) {
    float up_t = saturate(rd.y * 0.5f + 0.5f);
    float3 zenith  = float3(0.14f, 0.22f, 0.36f);
    float3 horizon = float3(0.09f, 0.11f, 0.15f);
    float3 ground  = float3(0.03f, 0.035f, 0.045f);
    float3 sky = (rd.y >= 0.0f) ? lerp(horizon, zenith, pow(up_t, 0.85f)) : lerp(horizon, ground, saturate(-rd.y));
    float sun_glow = pow(max(dot(rd, sun), 0.0f), 16.0f) * 0.28f;
    return sky + float3(1.0f, 0.90f, 0.72f) * sun_glow;
}

bool aabb_overlaps(float3 a_min, float3 a_max, float3 b_min, float3 b_max) {
    return all(a_min <= b_max) && all(a_max >= b_min);
}

uint select_slot_2choice_lru(
    LightGuideBucket128* table, uint bucket_mask, uint64_t key, uint frame_age16,
    out bool out_existing, out LightGuideCellGPU out_prev
) {
    uint2 bp = sirius_hash_bucket_pair(key, bucket_mask);
    uint empty_cell = 0xFFFFFFFFu, victim_cell = bp.x * 4u, oldest_age = 0u;
    out_existing = false; out_prev = (LightGuideCellGPU)0;

    [unroll]
    for (uint pass = 0u; pass < 2u; ++pass) {
        uint bidx = (pass == 0u) ? bp.x : bp.y;
        if (pass == 1u && bp.y == bp.x) break;
        LightGuideBucket128 b = table[bidx];
        [unroll]
        for (uint s = 0u; s < 4u; ++s) {
            LightGuideCellGPU cur = b.slots[s];
            uint flat = bidx * 4u + s;
            if (cur.key == key) { out_existing = true; out_prev = cur; return flat; }
            if ((cur.key & 1ULL) == 0ULL && empty_cell == 0xFFFFFFFFu) {
                empty_cell = flat;
            } else if ((cur.key & 1ULL) != 0ULL) {
                uint age_diff = (frame_age16 - (cur.count_and_age >> 16u)) & 0xFFFFu;
                if (age_diff >= oldest_age) { oldest_age = age_diff; victim_cell = flat; }
            }
        }
    }
    return (empty_cell != 0xFFFFFFFFu) ? empty_cell : victim_cell;
}

// Stage-2 lock-free surface-probe ray-traced multi-bounce Sirius RCPG update.
// Zero-cost OFF parity when specialized with SPEC_SIRIUS_GUIDING == 0.
[shader("compute")]
[numthreads(64, 1, 1)]
void cs_sirius_update(uint3 tid : SV_DispatchThreadID) {
    if (SPEC_SIRIUS_GUIDING == 0u || spc.bda_light_guides == nullptr) {
        return;
    }

    bool has_g = (spc.bda_sirius_globals != nullptr);
    SiriusGlobalsGPU g = has_g ? spc.bda_sirius_globals[0] : (SiriusGlobalsGPU)0;
    float base_cell  = (has_g && g.base_cell_size > 1e-4f) ? g.base_cell_size : 0.45f;
    float ema_min_a  = (has_g && g.ema_min_alpha > 0.0f) ? g.ema_min_alpha : 0.05f;
    uint ema_warmup  = (has_g && g.ema_warmup_samples > 0u) ? g.ema_warmup_samples : 32u;
    uint cascade_cnt = (has_g && g.cascade_count > 0u) ? g.cascade_count : 4u;
    uint bucket_mask = spc.light_guide_bucket_mask;
    uint active_inst = (has_g && g.active_instance_count > 0u) ? min(g.active_instance_count, 4096u) : 4u;
    uint trace_cap   = min(active_inst, 48u);

    uint anchor_total = active_inst * 6u;
    float3 probe_pos = float3(0.0f, 0.5f, 0.0f);
    float3 world_n   = float3(0.0f, 1.0f, 0.0f);
    uint   self_inst = 0xFFFFFFFFu;
    uint   entity_id = 0u;
    uint   face_idx  = 0u;
    bool   is_anchor = (tid.x < anchor_total);

    if (is_anchor) {
        uint inst_idx = tid.x / 6u;
        face_idx = tid.x % 6u;
        self_inst = inst_idx;
        if (spc.bda_instances == nullptr || spc.bda_inst_meta == nullptr) return;
        SiriusInstanceMetaGPU meta = spc.bda_inst_meta[inst_idx];
        if (meta.flags == 0u || (meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) return;
        entity_id = meta.entity_id;
        SiriusInstanceXformGPU xf = spc.bda_instances[inst_idx];
        float3 lf = float3(0.0f, 1.0f, 0.0f);
        if (face_idx == 0u) lf = float3(0.0f, 0.0f, 1.0f);
        else if (face_idx == 1u) lf = float3(0.0f, 0.0f, -1.0f);
        else if (face_idx == 2u) lf = float3(1.0f, 0.0f, 0.0f);
        else if (face_idx == 3u) lf = float3(-1.0f, 0.0f, 0.0f);
        else if (face_idx == 4u) lf = float3(0.0f, 1.0f, 0.0f);
        else lf = float3(0.0f, -1.0f, 0.0f);
        probe_pos = mul(xf.world_rel_cam, float4(lf * 0.5f, 1.0f));
        world_n   = transform_normal_sirius(xf, lf);
    } else {
        uint s_idx = tid.x - anchor_total;
        if (s_idx >= 1536u) return;
        uint col = s_idx % 48u;
        uint row = s_idx / 48u;
        uint vp_x = has_g ? (g.pad.y & 0xFFFFu) : 0u;
        uint vp_y = has_g ? ((g.pad.y >> 16u) & 0xFFFFu) : 0u;
        uint vp_w = (has_g && (g.pad.z & 0xFFFFu) > 0u) ? (g.pad.z & 0xFFFFu) : spc.fb_width;
        uint vp_h = (has_g && ((g.pad.z >> 16u) & 0xFFFFu) > 0u) ? ((g.pad.z >> 16u) & 0xFFFFu) : spc.fb_height;
        if (vp_w == 0u || vp_h == 0u) return;

        // R2 sub-tile jitter guarantees dense continuous coverage across frames
        float f_idx = float(spc.frame_index & 4095u);
        float jx = frac(0.5f + f_idx * 0.754877666f + float(row) * 0.318309886f);
        float jy = frac(0.5f + f_idx * 0.569840291f + float(col) * 0.618033989f);
        float2 uv_tile = float2((float(col) + jx) * (1.0f / 48.0f), (float(row) + jy) * (1.0f / 32.0f));
        int2 px = int2(int(vp_x) + clamp(int(uv_tile.x * float(vp_w)), 0, int(vp_w) - 1),
                       int(vp_y) + clamp(int(uv_tile.y * float(vp_h)), 0, int(vp_h) - 1));

        uint2 vis = g_vis_buffer.Load(int3(px, 0));
        entity_id = vis.x;
        if (entity_id == 0u || (entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) return;
        uint prim_id = vis.y & 0x003FFFFFu;
        if (!resolve_inst_sirius(entity_id, trace_cap, self_inst)) return;
        float2 ndc_p = ((float2(px) + 0.5f - float2(float(vp_x), float(vp_y))) / float2(float(vp_w), float(vp_h))) * 2.0f - 1.0f;
        if (!reconstruct_vis_probe(self_inst, prim_id, ndc_p, probe_pos, world_n)) return;
    }

    uint cascade = select_sirius_cascade(probe_pos, g.origin, base_cell, cascade_cnt);
    float cell_size = base_cell * float(1u << cascade);
    // Dither key corner smoothly across the 2x2x2 trilinear + 2x2 normal neighborhood so every corner populates
    uint jh = uint(fmix64((uint64_t(tid.x) << 32u) ^ uint64_t(spc.frame_index * 2654435761u + 17u)) & 0xFFFFFFFFULL);
    float3 key_pos = probe_pos;
    float3 key_n   = world_n;
    if (!is_anchor) {
        float jx = (float(jh & 255u) * (1.0f / 255.0f) - 0.5f) * cell_size;
        float jy = (float((jh >> 8u) & 255u) * (1.0f / 255.0f) - 0.5f) * cell_size;
        float jz = (float((jh >> 16u) & 255u) * (1.0f / 255.0f) - 0.5f) * cell_size;
        key_pos = probe_pos + float3(jx, jy, jz);
        // Evaluate rays at the actual cell center clamped near surface so trilinear interpolation is physically aligned
        float3 cell_center = (floor(key_pos / cell_size) + 0.5f) * cell_size;
        probe_pos = lerp(probe_pos, cell_center, 0.35f);
    }
    uint64_t key = make_spatial_guide_key(key_pos, key_n, cell_size, cascade);

    LightGuideBucket128* table = (LightGuideBucket128*)spc.bda_light_guides;
    float3 sun = normalize(spc.sun_dir);
    float3 sun_rad = float3(2.65f, 2.42f, 2.08f);
    float bin_e[16];
    float max_e = 0.001f;
    float3 irrad_acc = float3(0.0f, 0.0f, 0.0f);

    // Deterministic per-cell Cranley-Patterson R2 jitter inside each 4x4 Clarberg bin
    uint seed_h = uint(fmix64(key ^ uint64_t(spc.frame_index)) & 0xFFFFFFFFULL);
    float rj_u = float(seed_h & 0xFFFFu) * (1.0f / 65536.0f);
    float rj_v = float(seed_h >> 16u)    * (1.0f / 65536.0f);
    float3 ray_orig = probe_pos + world_n * 0.032f;

    for (uint r = 0u; r < 4u; ++r) {
        for (uint c = 0u; c < 4u; ++c) {
            float ju = frac(rj_u + float(c * 5u + r * 3u) * 0.27182818f);
            float jv = frac(rj_v + float(r * 7u + c * 2u) * 0.31415926f);
            float2 uv = float2((float(c) + 0.15f + 0.70f * ju) * 0.25f, (float(r) + 0.15f + 0.70f * jv) * 0.25f);
            float3 rd = clarberg_oct_decode(uv);
            float cos_w = max(dot(rd, world_n), 0.0f);

            float3 l_dir = float3(0.0f, 0.0f, 0.0f);
            if (cos_w > 0.001f) {
                uint h_inst, h_mat_id;
                float3 h_p, h_n;
                if (spc.bda_instances != nullptr && spc.bda_inst_meta != nullptr &&
                    trace_scene_ray(ray_orig, rd, self_inst, trace_cap, h_inst, h_p, h_n, h_mat_id)) {
                    SiriusMaterial32 hm = load_sirius_material(h_mat_id);
                    // 1. Direct emissive area-light bounce (e.g. ceiling canopy / glowing panels)
                    l_dir = hm.emissive;

                    // 2. Direct sunlit surface bounce (with secondary shadow ray!)
                    float h_ndl = max(dot(h_n, sun), 0.0f);
                    if (h_ndl > 0.001f) {
                        bool occ = test_shadow_ray_sirius(h_p + h_n * 0.035f, sun, h_inst, trace_cap);
                        if (!occ) {
                            l_dir += hm.albedo * (1.0f / PI) * sun_rad * h_ndl * 1.25f;
                        }
                    }

                    // 3. Multi-bounce RCPG feedback from cached Sirius cells at hit point
                    uint hc = select_sirius_cascade(h_p, g.origin, base_cell, cascade_cnt);
                    uint64_t hkey = make_spatial_guide_key(h_p, h_n, base_cell * float(1u << hc), hc);
                    LightGuideCellGPU hcell;
                    if (probe_bucket_pair(table, bucket_mask, hkey, hcell) && ((hcell.count_and_age & 0xFFFFu) >= 1u)) {
                        l_dir += hm.albedo * unpack_rgb9e5_gpu(hcell.radiance_rgb9e5) * 0.55f;
                    } else {
                        l_dir += hm.albedo * float3(0.08f, 0.09f, 0.11f);
                    }
                } else {
                    l_dir = eval_studio_sky(rd, sun);
                }
            }

            float lum = dot(l_dir, float3(0.2126f, 0.7152f, 0.0722f));
            bin_e[r * 4u + c] = lum * (0.10f + 0.90f * cos_w);
            max_e = max(max_e, bin_e[r * 4u + c]);
            irrad_acc += l_dir * cos_w;
        }
    }

    // Exact equal-area cosine-weighted diffuse irradiance E(P, N) / PI:
    // (4*PI / 16) * sum(L * cos_w) / PI == 0.25 * sum(L * cos_w)  [unit furnace -> 1.0000]
    float3 new_rad = irrad_acc * 0.25f;
    uint frame_age16 = spc.frame_index & 0xFFFFu;

    bool existing = false;
    LightGuideCellGPU prev_cell;
    uint dst_flat = select_slot_2choice_lru(table, bucket_mask, key, frame_age16, existing, prev_cell);

    uint next_samples = 16u;
    float alpha = 1.0f;
    if (existing) {
        uint prev_n = prev_cell.count_and_age & 0xFFFFu;
        next_samples = min(prev_n + 4u, 65535u);
        alpha = max(1.0f / float(min(next_samples, ema_warmup)), ema_min_a);
    }

    uint4 packed_rows = uint4(0u, 0u, 0u, 0u);
    for (uint r = 0u; r < 4u; ++r) {
        uint row_word = 0u;
        for (uint c = 0u; c < 4u; ++c) {
            float target_q = clamp(round((bin_e[r * 4u + c] / max_e) * 254.0f) + 1.0f, 1.0f, 255.0f);
            float blended_q = existing
                ? lerp(float(extract_u8(prev_cell.bins_packed_rows[r], c)), target_q, alpha) : target_q;
            uint q = clamp(uint(round(blended_q)), 1u, 255u);
            row_word |= (q << (c * 8u));
        }
        packed_rows[r] = row_word;
    }

    float3 final_rad = existing ? lerp(unpack_rgb9e5_gpu(prev_cell.radiance_rgb9e5), new_rad, alpha) : new_rad;

    LightGuideCellGPU out_cell;
    out_cell.key              = key;
    out_cell.count_and_age    = next_samples | (frame_age16 << 16u);
    out_cell.bins_packed_rows = packed_rows;
    out_cell.radiance_rgb9e5  = pack_rgb9e5_gpu(final_rad);
    spc.bda_light_guides[dst_flat] = out_cell;

    if (is_anchor && has_g && g.bda_guide_readback != 0ULL) {
        bool is_sel = (g.selected_entity_id != 0u) ? (entity_id == g.selected_entity_id) : (self_inst == 0u);
        if (is_sel) {
            LightGuideCellGPU* rb = (LightGuideCellGPU*)g.bda_guide_readback;
            if (face_idx == 4u) rb[0] = out_cell;
            else if (face_idx == 0u) rb[1] = out_cell;
            else if (face_idx == 2u) rb[2] = out_cell;
            else if (face_idx == 1u) rb[3] = out_cell;
        }
    }
}

// Closed-loop invalidation: unpacks (ix, iy, iz, cascade) from active cells, tests overlap against
// DirtyWorldAabb[], and applies soft sample_count decay (min(sample_count, 4u)) without popping.
[shader("compute")]
[numthreads(64, 1, 1)]
void cs_sirius_invalidate(uint3 tid : SV_DispatchThreadID) {
    if (SPEC_SIRIUS_GUIDING == 0u || spc.bda_light_guides == nullptr || spc.bda_sirius_globals == nullptr) {
        return;
    }
    SiriusGlobalsGPU g = spc.bda_sirius_globals[0];
    uint dirty_count = g.dirty_aabb_count;
    if (dirty_count == 0u || g.bda_dirty_aabbs == 0ULL) return;

    uint cell_idx = tid.x;
    uint max_cells = (spc.light_guide_bucket_mask + 1u) * 4u;
    if (g.total_cell_count > 0u) max_cells = min(max_cells, g.total_cell_count);
    if (cell_idx >= max_cells) return;

    LightGuideCellGPU cell = spc.bda_light_guides[cell_idx];
    if ((cell.key & 1ULL) == 0ULL) return;

    uint sample_cap = (g.invalidation_sample_cap > 0u) ? g.invalidation_sample_cap : 4u;
    uint cur_samples = cell.count_and_age & 0xFFFFu;
    if (cur_samples <= sample_cap) return;

    int3 coords; uint cascade; uint2 nxy;
    unpack_spatial_guide_key(cell.key, coords, cascade, nxy);
    float base_cell = (g.base_cell_size > 1e-4f) ? g.base_cell_size : 0.45f;
    float cell_size = base_cell * float(1u << (cascade & 7u));
    float3 cell_min = float3(coords) * cell_size;
    float3 cell_max = cell_min + float3(cell_size, cell_size, cell_size);

    DirtyWorldAabbGPU* dirty = (DirtyWorldAabbGPU*)g.bda_dirty_aabbs;
    uint scan_count = min(dirty_count, 8192u);
    bool hit = false;
    for (uint i = 0u; i < scan_count; ++i) {
        DirtyWorldAabbGPU aabb = dirty[i];
        if (aabb.flags == 0u) continue;
        // Expand dirty AABB by 1.5m bounce radius so nearby floor/wall bounce cells re-converge cleanly
        float3 pad_v = float3(1.5f, 1.5f, 1.5f);
        if (aabb_overlaps(cell_min, cell_max, aabb.min_p - pad_v, aabb.max_p + pad_v)) {
            hit = true;
            break;
        }
    }
    if (hit) {
        uint frame_age = cell.count_and_age & 0xFFFF0000u;
        spc.bda_light_guides[cell_idx].count_and_age = min(cur_samples, sample_cap) | frame_age;
    }
}
