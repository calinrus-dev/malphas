// Sirius Phase 3: Half-Res ReSTIR DI + Guided ReSTIR PT Reservoir Resampling (Vulkan 1.3 Compute).
// - Primary bounce (bounce 0): NEE sun + emissive canopy with ReSTIR DI temporal reuse.
// - Secondary bounce (bounce >= 1): Steered by 32B LightGuideCell (4x4 Clarberg + Defensive MIS)
//   when SPEC_SIRIUS_GUIDING == 1, or exact unguided uniform sphere when SPEC_SIRIUS_GUIDING == 0.
// - Tier 1 (USE_HW_RAY_QUERY): per-triangle hardware VK_KHR_ray_query BVH.
// - Tier 0 (!USE_HW_RAY_QUERY): 3-cascade 128^3 Global SDF Clipmap sphere-tracing with analytic fallback.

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

struct LightGuideCell32 {
    uint64_t key;
    uint     count_and_age;
    uint4    bins_packed_rows;
    uint     radiance_rgb9e5;
};

struct LightGuideBucket128 {
    LightGuideCell32 slots[4];
};

// 32-byte binary-compatible SiriusReservoir (matches src/sirius/restir.mojo & shaders/sirius_denoise.slang)
struct SiriusReservoir32 {
    uint  dir_oct_packed;
    uint  radiance_rgb9e5;
    float w_sum;
    float weight_W;
    float target_p;
    uint  m_and_flags;
    float hit_dist;
    uint  normal_oct_packed;
};

struct RestirCameraGPU {
    float4x4 view_proj;
    int3     cam_sector_km;
    uint     pad0;
    float3   cam_local_m;
    float    pad1;
};

struct RestirMeshAssetGPU {
    uint64_t vertex_pos_bda;
    uint64_t vertex_attr_bda;
    uint64_t index_bda;
    uint64_t meshlet_desc_bda;
    uint64_t meshlet_bounds_bda;
    uint     index_count;
    uint     meshlet_count;
};

struct RestirVertexAttr32 {
    float3 normal;
    float2 uv;
    float3 tangent;
};

struct RestirMaterial32 {
    float3 albedo;
    float  roughness;
    float3 emissive;
    float  metallic;
};

struct RestirInstanceXform {
    float3x4 world_rel_cam;
    float4   bound_sphere;
};

struct RestirInstanceMeta {
    uint mesh_asset_id;
    uint material_id;
    uint entity_id;
    uint flags;
};

struct RestirGlobalsGPU {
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
    uint4    pad;
};

struct SdfClipmapHeader64 {
    float3   origin;
    float    base_voxel_size;
    uint     dim;
    uint     cascade_count;
    float    range_voxels;
    uint     frame_index;
    uint     dirty_slice_idx;
    uint     active_instances;
    uint     flags;
    uint     reserved0;
    uint64_t reserved1;
    uint64_t reserved2;
};

struct SiriusRestirPush128 {
    uint64_t             bda_camera;
    RestirInstanceXform* bda_instances;
    RestirInstanceMeta*  bda_inst_meta;
    uint64_t             bda_light_guides;
    uint64_t             bda_mesh_assets;
    uint64_t             bda_sdf_clipmap;
    RestirGlobalsGPU*    bda_sirius_globals;
    SiriusReservoir32*   bda_res_curr;
    SiriusReservoir32*   bda_res_prev;
    uint                 vp_xy_packed;
    uint                 vp_wh_packed;
    uint                 half_wh_packed;
    uint                 frame_index;
    uint                 bucket_mask;
    float                sun_x;
    float                sun_y;
    float                sun_z;
    uint                 flags;
    uint                 fb_width;
    uint                 fb_height;
    uint                 pad0;
    uint                 pad1;
    uint                 pad2;
};

[[vk::push_constant]]
ConstantBuffer<SiriusRestirPush128> rpc;

uint pcg_u32(inout uint state) {
    state = state * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float rand01(inout uint state) {
    return float(pcg_u32(state) & 0x00FFFFFFu) * (1.0f / 16777216.0f);
}

float2 clarberg_encode(float3 dir) {
    float3 d = normalize(dir);
    float ax = abs(d.x), ay = abs(d.y), az = abs(d.z);
    float r = sqrt(max(0.0f, 1.0f - az));
    float phi = atan2(min(ax, ay), max(max(ax, ay), 1e-20f));
    float v = r * phi * (2.0f / PI), u = r - v;
    if (d.z < 0.0f) { float tmp = u; u = 1.0f - v; v = 1.0f - tmp; }
    if (ax < ay) { float s = u; u = v; v = s; }
    return saturate(float2((d.x >= 0.0f) ? u : -u, (d.y >= 0.0f) ? v : -v) * 0.5f + 0.5f);
}

float3 clarberg_decode(float2 uv) {
    float2 s = uv * 2.0f - 1.0f;
    float u = abs(s.x), v = abs(s.y);
    float sd = 1.0f - (u + v), r = 1.0f - abs(sd);
    float phi = (r > 1e-12f) ? (((v - u) / r + 1.0f) * QUARTER_PI) : 0.0f;
    float z = (sd >= 0.0f) ? (1.0f - r * r) : -(1.0f - r * r);
    float2 xy = float2(cos(phi), sin(phi)) * (r * sqrt(max(0.0f, 2.0f - r * r)));
    return normalize(float3((s.x < 0.0f) ? -xy.x : xy.x, (s.y < 0.0f) ? -xy.y : xy.y, z));
}

uint pack_oct_u16x2(float3 dir) {
    float2 uv = clarberg_encode(dir);
    uint ux = min(uint(uv.x * 65535.0f + 0.5f), 65535u);
    uint uy = min(uint(uv.y * 65535.0f + 0.5f), 65535u);
    return ux | (uy << 16u);
}

float3 unpack_oct_u16x2(uint p) {
    return clarberg_decode(float2(float(p & 0xFFFFu), float(p >> 16u)) * (1.0f / 65535.0f));
}

uint pack_rgb9e5(float3 rgb_in) {
    float3 c = clamp(rgb_in, float3(0.0f, 0.0f, 0.0f), float3(65408.0f, 65408.0f, 65408.0f));
    float max_c = max(c.x, max(c.y, c.z));
    if (max_c < 1.52587890625e-5f) return 0u;
    int exp_s = clamp(int(floor(log2(max_c))) + 1, -15, 16);
    float scale = 512.0f / exp2(float(exp_s));
    return min(uint(c.x * scale + 0.5f), 511u)
         | (min(uint(c.y * scale + 0.5f), 511u) << 9u)
         | (min(uint(c.z * scale + 0.5f), 511u) << 18u)
         | (uint(exp_s + 15) << 27u);
}

float3 unpack_rgb9e5(uint p) {
    if (p == 0u) return float3(0.0f, 0.0f, 0.0f);
    float scale = exp2(float(int((p >> 27u) & 0x1Fu) - 15 - 9));
    return float3(float(p & 0x1FFu), float((p >> 9u) & 0x1FFu), float((p >> 18u) & 0x1FFu)) * scale;
}

uint64_t fmix64(uint64_t h) {
    h ^= h >> 33u; h *= 0xFF51AFD7ED558CCDULL;
    h ^= h >> 33u; h *= 0xC4CEB9FE1A85EC53ULL;
    return h ^ (h >> 33u);
}

uint64_t make_guide_key(float3 pos, float3 n, float csize, uint cascade) {
    float inv = 1.0f / max(csize, 1e-4f);
    int3 c = clamp(int3(floor(pos * inv)), int3(-131072, -131072, -131072), int3(131071, 131071, 131071));
    float2 nuv = clarberg_encode(n);
    uint nx = min(uint(nuv.x * 8.0f), 7u), ny = min(uint(nuv.y * 8.0f), 7u);
    return (uint64_t(uint(c.x) & 0x3FFFFu) << 46u)
         | (uint64_t(uint(c.y) & 0x3FFFFu) << 28u)
         | (uint64_t(uint(c.z) & 0x3FFFFu) << 10u)
         | (uint64_t(cascade & 7u) << 7u)
         | (uint64_t(nx | (ny << 3u)) << 1u) | 1ULL;
}

bool lookup_guide_cell(uint64_t key, out LightGuideCell32 out_cell) {
    out_cell = (LightGuideCell32)0;
    LightGuideBucket128* tbl = (LightGuideBucket128*)rpc.bda_light_guides;
    uint mask = rpc.bucket_mask;
    uint64_t h = fmix64(key);
    uint b0 = uint(h & 0xFFFFFFFFULL) & mask;
    uint b1 = uint(h >> 32u) & mask;
    if (b1 == b0 && mask != 0u) b1 = (b0 + 1u) & mask;
    LightGuideBucket128 k0 = tbl[b0];
    [unroll] for (uint i = 0u; i < 4u; ++i) { if (k0.slots[i].key == key) { out_cell = k0.slots[i]; return true; } }
    if (b1 != b0) {
        LightGuideBucket128 k1 = tbl[b1];
        [unroll] for (uint i = 0u; i < 4u; ++i) { if (k1.slots[i].key == key) { out_cell = k1.slots[i]; return true; } }
    }
    return false;
}

uint row_sum4(uint r) {
    uint p = (r & 0x00FF00FFu) + ((r >> 8u) & 0x00FF00FFu);
    return (p & 0xFFFFu) + (p >> 16u);
}

float3 sample_guided_defensive_mis(LightGuideCell32 cell, float u_sel, float u1, float u2, out float out_pdf) {
    uint4 rs = uint4(row_sum4(cell.bins_packed_rows.x), row_sum4(cell.bins_packed_rows.y),
                     row_sum4(cell.bins_packed_rows.z), row_sum4(cell.bins_packed_rows.w));
    uint total = max(rs.x + rs.y + rs.z + rs.w, 16u);
    float3 d;
    uint row = 0u, col = 0u;
    if (u_sel < 0.25f) {
        d = clarberg_decode(float2(u1, u2));
        float2 uv = clarberg_encode(d);
        col = min(uint(uv.x * 4.0f), 3u);
        row = min(uint(uv.y * 4.0f), 3u);
    } else {
        float target_r = u1 * float(total);
        float acc_r = 0.0f;
        [unroll] for (uint r = 0u; r < 4u; ++r) {
            float nr = acc_r + float(rs[r]);
            if (target_r <= nr || r == 3u) { row = r; break; }
            acc_r = nr;
        }
        float v_loc = saturate((target_r - acc_r) / max(float(rs[row]), 1.0f));
        float target_c = u2 * float(rs[row]);
        float acc_c = 0.0f;
        uint cw = 1u;
        [unroll] for (uint c = 0u; c < 4u; ++c) {
            cw = (cell.bins_packed_rows[row] >> (c * 8u)) & 0xFFu;
            float nc = acc_c + float(cw);
            if (target_c <= nc || c == 3u) { col = c; break; }
            acc_c = nc;
        }
        float u_loc = saturate((target_c - acc_c) / max(float(cw), 1.0f));
        d = clarberg_decode(float2((float(col) + u_loc) * 0.25f, (float(row) + v_loc) * 0.25f));
    }
    uint bw = max((cell.bins_packed_rows[row] >> (col * 8u)) & 0xFFu, 1u);
    float p_guide = (float(bw) / float(total)) * (16.0f * INV_FOUR_PI);
    out_pdf = 0.75f * p_guide + 0.25f * INV_FOUR_PI;
    return d;
}

// Tier 0 128^3 3-cascade SDF Clipmap sample & sphere-tracer (used when !USE_HW_RAY_QUERY)
float sample_sdf_clipmap(float3 p, out uint out_cas) {
    out_cas = 3u;
    if (rpc.bda_sdf_clipmap == 0ULL) return 1e6f;
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)rpc.bda_sdf_clipmap;
    if (hdr->flags == 0u) return 1e6f;
    float3 rel = p - hdr->origin;
    float m = max(abs(rel.x), max(abs(rel.y), abs(rel.z)));
    float h0 = hdr->base_voxel_size * 61.0f;
    uint cas = (m < h0) ? 0u : ((m < h0 * 2.0f) ? 1u : ((m < h0 * 4.0f) ? 2u : 3u));
    out_cas = cas;
    if (cas >= 3u) return 1e6f;

    float vsize = hdr->base_voxel_size * float(1u << cas);
    float3 g = rel / vsize + float3(63.5f, 63.5f, 63.5f);
    int3 ic = clamp(int3(round(g)), int3(0, 0, 0), int3(127, 127, 127));
    uint* words = (uint*)(rpc.bda_sdf_clipmap + 64ULL);
    uint widx = (cas * 128u * 128u * 32u) + (uint(ic.z) * 128u * 32u) + (uint(ic.y) * 32u) + (uint(ic.x) >> 2u);
    uint byte_u = (words[widx] >> ((uint(ic.x) & 3u) * 8u)) & 0xFFu;
    int s8 = (byte_u >= 128u) ? (int(byte_u) - 256) : int(byte_u);
    return (float(s8) * (1.0f / 127.0f)) * (vsize * hdr->range_voxels);
}

bool trace_secondary_bounce(
    float3 ro, float3 rd, float3 sun,
    out float3 out_rad, out float out_dist
) {
    out_rad = float3(0.0f, 0.0f, 0.0f);
    out_dist = 32.0f;
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.015f;
    ray.TMax      = 48.0f;
    RayQuery<RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_FORCE_OPAQUE, 0xFFu, ray);
    q.Proceed();
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        out_dist = q.CommittedRayT();
        uint hi = q.CommittedInstanceID();
        RestirInstanceMeta hm = rpc.bda_inst_meta[hi];
        uint mat_id = (hm.material_id != 0u) ? hm.material_id : (hi + 1u);
        float3 alb = float3(0.68f, 0.70f, 0.74f);
        float3 em  = float3(0.0f, 0.0f, 0.0f);
        if (rpc.bda_sirius_globals != nullptr && rpc.bda_sirius_globals[0].bda_materials != 0ULL) {
            uint mcnt = max(rpc.bda_sirius_globals[0].pad.x, 1u);
            RestirMaterial32* mats = (RestirMaterial32*)rpc.bda_sirius_globals[0].bda_materials;
            RestirMaterial32 mat = mats[(mat_id > 0u) ? ((mat_id - 1u) % mcnt) : 0u];
            alb = mat.albedo; em = mat.emissive;
        }
        out_rad = em + alb * (float3(0.55f, 0.50f, 0.44f) * saturate(sun.y * 0.8f + 0.35f) + float3(0.08f, 0.09f, 0.11f));
        return true;
    }
#else
    if (rpc.bda_sdf_clipmap != 0ULL) {
        float t = 0.06f;
        for (uint step = 0u; step < 36u; ++step) {
            float3 p = ro + rd * t;
            uint cas;
            float d = sample_sdf_clipmap(p, cas);
            if (cas >= 3u) break;
            float eps = 0.025f * float(1u << cas);
            if (d <= eps) {
                out_dist = t;
                float3 hit_irrad = float3(0.45f, 0.44f, 0.42f) * (0.28f + 0.55f * saturate(rd.y * 0.5f + 0.5f));
                if (rpc.bda_light_guides != 0ULL && rpc.bda_sirius_globals != nullptr) {
                    float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
                    uint64_t hkey = make_guide_key(p, -rd, bcell, 0u);
                    uint hb = uint(fmix64(hkey) & 0xFFFFFFFFULL) & rpc.bucket_mask;
                    LightGuideBucket128 bk = ((LightGuideBucket128*)rpc.bda_light_guides)[hb];
                    if (bk.slots[0].key == hkey) hit_irrad += unpack_rgb9e5(bk.slots[0].radiance_rgb9e5) * 0.65f;
                }
                out_rad = hit_irrad;
                return true;
            }
            t += max(d, eps);
            if (t > 32.0f) break;
        }
    }
#endif
    float up_t = saturate(rd.y * 0.5f + 0.5f);
    out_rad = lerp(float3(0.04f, 0.045f, 0.055f), float3(0.14f, 0.21f, 0.34f), up_t);
    return false;
}

void reservoir_stream(
    inout SiriusReservoir32 res,
    float3 dir, float3 rad, float tp, float inv_pdf, float dist, float3 n, float u, uint flg
) {
    uint m = (res.m_and_flags & 0xFFFFu) + 1u;
    float w = max(tp, 0.0f) * max(inv_pdf, 0.0f);
    if (!(w >= 0.0f && w < 1e20f)) w = 0.0f;
    res.w_sum += w;
    res.m_and_flags = min(m, 65535u) | (((res.m_and_flags >> 16u) | flg) << 16u);
    if (res.w_sum > 0.0f && u * res.w_sum <= w) {
        res.dir_oct_packed    = pack_oct_u16x2(dir);
        res.radiance_rgb9e5   = pack_rgb9e5(rad);
        res.target_p          = max(tp, 0.0f);
        res.hit_dist          = dist;
        res.normal_oct_packed = pack_oct_u16x2(n);
    }
}

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_restir(uint3 tid : SV_DispatchThreadID) {
    uint hw = rpc.half_wh_packed & 0xFFFFu;
    uint hh = rpc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || rpc.bda_res_curr == nullptr) return;
    uint idx = tid.y * hw + tid.x;

    uint vp_x = rpc.vp_xy_packed & 0xFFFFu;
    uint vp_y = rpc.vp_xy_packed >> 16u;
    uint vp_w = max(rpc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(rpc.vp_wh_packed >> 16u, 1u);
    int2 fpx = int2(int(vp_x + min(tid.x * 2u, vp_w - 1u)), int(vp_y + min(tid.y * 2u, vp_h - 1u)));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));

    SiriusReservoir32 res = (SiriusReservoir32)0;
    if (vis.x == 0u || (vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
        rpc.bda_instances == nullptr || rpc.bda_inst_meta == nullptr || rpc.bda_camera == 0ULL) {
        rpc.bda_res_curr[idx] = res;
        return;
    }

    uint raw_id = vis.x & VIS_ENTITY_ID_MASK;
    uint inst_idx = ((vis.x & VIS_ENTITY_GPU_SWARM_BIT) != 0u) ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (inst_idx >= 65536u) { rpc.bda_res_curr[idx] = res; return; }
    RestirInstanceXform xf = rpc.bda_instances[inst_idx];
    float3 P = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    float3 N = float3(0.0f, 1.0f, 0.0f);
    if (rpc.bda_mesh_assets != 0ULL) {
        RestirInstanceMeta meta = rpc.bda_inst_meta[inst_idx];
        uint mid = (meta.mesh_asset_id < 2048u) ? meta.mesh_asset_id : 0u;
        RestirMeshAssetGPU* mtbl = (RestirMeshAssetGPU*)rpc.bda_mesh_assets;
        RestirMeshAssetGPU mesh = mtbl[mid];
        uint prim = vis.y & 0x003FFFFFu;
        if (mesh.index_bda != 0ULL && mesh.vertex_pos_bda != 0ULL && prim * 3u + 2u < mesh.index_count) {
            uint* idxs = (uint*)mesh.index_bda;
            float3* verts = (float3*)mesh.vertex_pos_bda;
            uint i0 = idxs[prim * 3u], i1 = idxs[prim * 3u + 1u], i2 = idxs[prim * 3u + 2u];
            float3 wp0 = mul(xf.world_rel_cam, float4(verts[i0], 1.0f));
            float3 wp1 = mul(xf.world_rel_cam, float4(verts[i1], 1.0f));
            float3 wp2 = mul(xf.world_rel_cam, float4(verts[i2], 1.0f));
            P = (wp0 + wp1 + wp2) * (1.0f / 3.0f);
            float3 fn = cross(wp1 - wp0, wp2 - wp0);
            float l2 = dot(fn, fn);
            if (l2 > 1e-12f) N = fn * rsqrt(l2);
        }
    }

    uint rng_seed = idx ^ (rpc.frame_index * 747796405u + 17u);
    uint rng = pcg_u32(rng_seed);
    float3 sun = normalize(float3(rpc.sun_x, rpc.sun_y, rpc.sun_z));
    float3 ro = P + N * 0.03f;

    bool has_cell = false;
    LightGuideCell32 cell = (LightGuideCell32)0;
    if (SPEC_SIRIUS_GUIDING != 0u && rpc.bda_light_guides != 0ULL && rpc.bda_sirius_globals != nullptr) {
        float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
        uint64_t gkey = make_guide_key(P, N, bcell, 0u);
        has_cell = lookup_guide_cell(gkey, cell)
                   && ((cell.count_and_age & 0xFFFFu) >= 16u);
    }

    // 2 guided / unguided secondary-bounce ReSTIR PT candidates per half-res pixel
    [unroll]
    for (uint s = 0u; s < 2u; ++s) {
        float u1 = rand01(rng), u2 = rand01(rng), us = rand01(rng);
        float pdf = INV_FOUR_PI;
        float3 rd;
        if (SPEC_SIRIUS_GUIDING != 0u && has_cell) {
            rd = sample_guided_defensive_mis(cell, us, u1, u2, pdf);
        } else {
            rd = clarberg_decode(float2(u1, u2));
        }
        float cos_w = max(dot(rd, N), 0.0f);
        float3 rad = float3(0.0f, 0.0f, 0.0f);
        float dist = 32.0f;
        if (cos_w > 0.01f) {
            trace_secondary_bounce(ro, rd, sun, rad, dist);
            rad *= cos_w;
        }
        float tp = max(dot(rad, float3(0.2126f, 0.7152f, 0.0722f)), 1e-4f);
        reservoir_stream(res, rd, rad, tp, INV_FOUR_PI / max(pdf, 1e-5f), dist, N, rand01(rng), has_cell ? 1u : 0u);
    }

    // Temporal reservoir reuse (M clamped <= 20, normal & finite guard)
    if (rpc.bda_res_prev != nullptr && rpc.frame_index > 0u) {
        SiriusReservoir32 prev = rpc.bda_res_prev[idx];
        uint pm = min(prev.m_and_flags & 0xFFFFu, 20u);
        if (pm > 0u && prev.weight_W > 0.0f && prev.weight_W < 1e20f) {
            float3 pn = unpack_oct_u16x2(prev.normal_oct_packed);
            if (dot(pn, N) > 0.85f) {
                float3 prad = unpack_rgb9e5(prev.radiance_rgb9e5);
                float3 pdir = unpack_oct_u16x2(prev.dir_oct_packed);
                float ptp = max(dot(prad, float3(0.2126f, 0.7152f, 0.0722f)), 1e-4f);
                float w = ptp * prev.weight_W * float(pm);
                res.w_sum += w;
                uint nm = min((res.m_and_flags & 0xFFFFu) + pm, 24u);
                res.m_and_flags = nm | (res.m_and_flags & 0xFFFF0000u);
                if (res.w_sum > 0.0f && rand01(rng) * res.w_sum <= w) {
                    res.dir_oct_packed    = pack_oct_u16x2(pdir);
                    res.radiance_rgb9e5   = prev.radiance_rgb9e5;
                    res.target_p          = ptp;
                    res.hit_dist          = prev.hit_dist;
                    res.normal_oct_packed = pack_oct_u16x2(N);
                }
            }
        }
    }

    uint final_m = res.m_and_flags & 0xFFFFu;
    float denom = float(final_m) * res.target_p;
    res.weight_W = (final_m > 0u && denom > 1e-8f) ? clamp(res.w_sum / denom, 0.0f, 8.0f) : 0.0f;
    if (!(res.weight_W >= 0.0f && res.weight_W < 1e20f)) res.weight_W = 0.0f;
    rpc.bda_res_curr[idx] = res;
}
