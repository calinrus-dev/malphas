// Sirius RCPG (Radiance-Cached Path Guiding) GPU Module.
// Fused 32-byte World Cache + 4x4 Clarberg Equal-Area Light Guide cells (4 cells = 128B bucket).
// Features lossless invertible 64-bit spatial keys, fmix64 2-choice probing, bounded wave-coalesced
// lookups, Clarberg CDF importance sampling + defensive MIS, SIMT-deadlock-free EMA updates,
// and closed-loop DirtyWorldAabb soft invalidation.

[[vk::constant_id(0)]] const uint SPEC_HW_RAY_QUERY   = 1u;
[[vk::constant_id(1)]] const uint SPEC_SIRIUS_GUIDING = 1u;

static const float PI          = 3.14159265358979323846f;
static const float INV_FOUR_PI = 0.07957747154594766788f;
static const float QUARTER_PI  = 0.78539816339744830962f;

static const uint VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;

// 32-byte unified cell (4 slots per 128-byte L2 cache sector bucket)
struct LightGuideCellGPU {
    uint64_t key;              // bytes 0..7   (0 == empty; valid keys enforce bit 0 == 1)
    uint     count_and_age;    // bytes 8..11  (low16 = sample_count, high16 = frame_age)
    uint4    bins_packed_rows; // bytes 12..27 (16 x uint8 Clarberg 4x4 weights, each >= 1)
    uint     radiance_rgb9e5;  // bytes 28..31 (fused World Cache diffuse radiance)
};

struct LightGuideBucket128 {
    LightGuideCellGPU slots[4];
};

// 128-byte Sirius global state block addressed via FramePushConstants128.bda_sirius_globals
struct SiriusGlobalsGPU {
    uint64_t bda_dirty_aabbs;         // 0..7
    uint64_t bda_guide_readback;      // 8..15
    uint64_t bda_radiance_staging;    // 16..23
    uint64_t bda_reserved0;           // 24..31
    float    base_cell_size;          // 32..35
    float    inv_base_cell_size;      // 36..39
    float    ema_min_alpha;           // 40..43
    float    defensive_bsdf_prob;     // 44..47
    uint     dirty_aabb_count;        // 48..51
    uint     active_instance_count;   // 52..55
    uint     total_cell_count;        // 56..59
    uint     bucket_mask;             // 60..63
    uint     invalidation_sample_cap; // 64..67
    uint     ema_warmup_samples;      // 68..71
    uint     min_guide_samples;       // 72..75
    uint     lru_evict_age;           // 76..79
    float3   origin;                  // 80..91
    uint     cascade_count;           // 92..95
    uint     selected_entity_id;      // 96..99
    uint     frame_index;             // 100..103
    uint     flags;                   // 104..107
    uint     staging_count;           // 108..111
    uint4    pad;                     // 112..127
};

// 32-byte staged sample for lock-free 2-stage trace -> accumulate pipelines
struct SiriusStagedSampleGPU {
    uint64_t key;
    float3   radiance;
    float3   world_dir;
};

struct DirtyWorldAabbGPU {
    float3 min_p;
    uint   gpu_slot;
    float3 max_p;
    uint   flags;
};

// Detached radiometric vs reflectance throughput to prevent Russian Roulette from canceling guiding PDF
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

// Lossless invertible 64-bit spatial key (exact CPU/GPU match):
// bit 0: 1 | 1..6: nx|(ny<<3) | 7..9: cascade | 10..27: iz | 28..45: iy | 46..63: ix
uint64_t pack_spatial_guide_key(int3 coords, uint cascade, uint2 nxy) {
    uint64_t ux = uint64_t(uint(coords.x) & 0x3FFFFu), uy = uint64_t(uint(coords.y) & 0x3FFFFu), uz = uint64_t(uint(coords.z) & 0x3FFFFu);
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

// Subgroup-width-agnostic wave-coalesced O(1) 2-choice lookup (peeling up to 4 unique keys/wave)
bool lookup_light_guide_cell(
    LightGuideBucket128* table,
    uint bucket_mask,
    uint64_t key,
    out LightGuideCellGPU out_cell
) {
    out_cell = (LightGuideCellGPU)0;
    if (SPEC_SIRIUS_GUIDING == 0u || table == nullptr || (key & 1ULL) == 0ULL) {
        return false;
    }

    bool done = false;
    bool matched = false;
    uint key_lo = uint(key & 0xFFFFFFFFULL);
    uint key_hi = uint(key >> 32u);

    [unroll]
    for (uint iter = 0u; iter < 4u; ++iter) {
        if (!done) {
            uint lead_lo = WaveReadLaneFirst(key_lo);
            uint lead_hi = WaveReadLaneFirst(key_hi);
            uint64_t leader_key = (uint64_t(lead_hi) << 32u) | uint64_t(lead_lo);
            bool is_match = (key == leader_key);
            uint4 ballot = WaveActiveBallot(is_match);

            if (any(ballot != uint4(0u, 0u, 0u, 0u))) {
                LightGuideCellGPU lcell = (LightGuideCellGPU)0;
                uint lhit = 0u;
                if (WaveIsFirstLane()) {
                    lhit = probe_bucket_pair(table, bucket_mask, leader_key, lcell) ? 1u : 0u;
                }
                LightGuideCellGPU bcast;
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

                if (is_match) {
                    out_cell = bcast;
                    matched = bhit;
                    done = true;
                }
            }
        }
    }

    if (!done) {
        matched = probe_bucket_pair(table, bucket_mask, key, out_cell);
    }
    return matched && ((out_cell.count_and_age & 0xFFFFu) >= 16u);
}

// Zero-bias PDF evaluation: integral_{S^2} eval_light_guide_pdf(w) dw == 1.000000
float eval_light_guide_pdf(LightGuideCellGPU cell, float3 world_dir) {
    float2 uv = clarberg_oct_encode(world_dir);
    uint col = min(uint(uv.x * 4.0f), 3u);
    uint row = min(uint(uv.y * 4.0f), 3u);

    uint4 rsums = uint4(
        sum_row_u8x4(cell.bins_packed_rows.x),
        sum_row_u8x4(cell.bins_packed_rows.y),
        sum_row_u8x4(cell.bins_packed_rows.z),
        sum_row_u8x4(cell.bins_packed_rows.w)
    );
    uint total = rsums.x + rsums.y + rsums.z + rsums.w;
    uint w = extract_u8(cell.bins_packed_rows[row], col);
    return (float(w) / float(total)) * (16.0f * INV_FOUR_PI);
}

// Exact GPU Clarberg 4x4 CDF importance sampler matching CPU LightGuideCell.sample_direction
float3 sample_light_guide_direction(
    LightGuideCellGPU cell,
    float u1,
    float u2,
    out float out_pdf
) {
    uint4 rsums = uint4(
        sum_row_u8x4(cell.bins_packed_rows.x),
        sum_row_u8x4(cell.bins_packed_rows.y),
        sum_row_u8x4(cell.bins_packed_rows.z),
        sum_row_u8x4(cell.bins_packed_rows.w)
    );
    uint total = rsums.x + rsums.y + rsums.z + rsums.w;

    float target_r = float(total) * clamp(u1, 0.0f, 0.99999994f);
    uint acc_r = 0u;
    uint row = 3u;
    float rem_r = 0.0f;
    [unroll]
    for (uint r = 0u; r < 4u; ++r) {
        uint next_acc = acc_r + rsums[r];
        if (target_r < float(next_acc) || r == 3u) {
            row = r;
            rem_r = (target_r - float(acc_r)) / float(rsums[r]);
            break;
        }
        acc_r = next_acc;
    }

    uint row_total = rsums[row];
    float target_c = float(row_total) * clamp(u2, 0.0f, 0.99999994f);
    uint acc_c = 0u;
    uint col = 3u;
    float rem_c = 0.0f;
    [unroll]
    for (uint c = 0u; c < 4u; ++c) {
        uint wc = extract_u8(cell.bins_packed_rows[row], c);
        uint next_c = acc_c + wc;
        if (target_c < float(next_c) || c == 3u) {
            col = c;
            rem_c = (target_c - float(acc_c)) / float(wc);
            break;
        }
        acc_c = next_c;
    }

    uint chosen_w = extract_u8(cell.bins_packed_rows[row], col);
    out_pdf = (float(chosen_w) / float(total)) * (16.0f * INV_FOUR_PI);

    float2 uv = float2(
        (float(col) + saturate(rem_c)) * 0.25f,
        (float(row) + saturate(rem_r)) * 0.25f
    );
    return clarberg_oct_decode(uv);
}

// One-sample defensive MIS mixture: p_mix(w) = (1 - alpha) * p_guide(w) + alpha / (4*pi)
float3 sample_sirius_defensive_mis(
    LightGuideCellGPU cell,
    float u_sel,
    float u1,
    float u2,
    out float out_mix_pdf
) {
    const float alpha = 0.25f;
    float p_guide = 0.0f;
    float3 dir;
    if (u_sel < (1.0f - alpha)) {
        dir = sample_light_guide_direction(cell, u1, u2, p_guide);
    } else {
        dir = clarberg_oct_decode(float2(u1, u2));
        p_guide = eval_light_guide_pdf(cell, dir);
    }
    out_mix_pdf = (1.0f - alpha) * p_guide + alpha * INV_FOUR_PI;
    return dir;
}

uint pack_rgb9e5_gpu(float3 rgb_in) {
    float3 c = clamp(rgb_in, float3(0.0f, 0.0f, 0.0f), float3(65408.0f, 65408.0f, 65408.0f));
    float max_c = max(c.x, max(c.y, c.z));
    if (max_c < 1.52587890625e-5f) return 0u;
    int exp_s = clamp(int(floor(log2(max_c))) + 1, -15, 16);
    float denom = exp2(float(exp_s));
    float scale = 512.0f / denom;
    uint rm = min(uint(c.x * scale + 0.5f), 511u);
    uint gm = min(uint(c.y * scale + 0.5f), 511u);
    uint bm = min(uint(c.z * scale + 0.5f), 511u);
    uint eb = uint(exp_s + 15);
    return rm | (gm << 9u) | (bm << 18u) | (eb << 27u);
}

float3 unpack_rgb9e5_gpu(uint p) {
    if (p == 0u) return float3(0.0f, 0.0f, 0.0f);
    int exp_s = int((p >> 27u) & 0x1Fu) - 15 - 9;
    float scale = exp2(float(exp_s));
    return float3(
        float(p & 0x1FFu),
        float((p >> 9u) & 0x1FFu),
        float((p >> 18u) & 0x1FFu)
    ) * scale;
}

float3 probe_entity_albedo(uint material_id) {
    uint idx = material_id % 6u;
    if (idx == 1u) return float3(0.27f, 0.56f, 0.94f);
    if (idx == 2u) return float3(0.92f, 0.45f, 0.24f);
    if (idx == 3u) return float3(0.24f, 0.78f, 0.58f);
    if (idx == 4u) return float3(0.30f, 0.34f, 0.42f);
    if (idx == 5u) return float3(0.92f, 0.76f, 0.26f);
    return float3(0.55f, 0.60f, 0.68f);
}

float3 transform_face_normal(SiriusInstanceXformGPU xf, uint face) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 v = float3(0.0f, 1.0f, 0.0f);
    if (face == 0u) v = c2;
    else if (face == 1u) v = -c2;
    else if (face == 2u) v = c0;
    else if (face == 3u) v = -c0;
    else if (face == 4u) v = c1;
    else v = -c1;
    float l2 = dot(v, v);
    return (l2 > 1e-12f) ? (v * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

bool aabb_overlaps(float3 a_min, float3 a_max, float3 b_min, float3 b_max) {
    return all(a_min <= b_max) && all(a_max >= b_min);
}

// Lock-free, SIMT-deadlock-free 2-choice slot selection with frame_age LRU eviction
uint select_slot_2choice_lru(
    LightGuideBucket128* table,
    uint bucket_mask,
    uint64_t key,
    uint frame_age16,
    out bool out_existing,
    out LightGuideCellGPU out_prev
) {
    uint2 bp = sirius_hash_bucket_pair(key, bucket_mask);
    uint empty_cell = 0xFFFFFFFFu;
    uint victim_cell = bp.x * 4u;
    uint oldest_age = 0u;
    out_existing = false;
    out_prev = (LightGuideCellGPU)0;

    [unroll]
    for (uint pass = 0u; pass < 2u; ++pass) {
        uint bidx = (pass == 0u) ? bp.x : bp.y;
        if (pass == 1u && bp.y == bp.x) break;
        LightGuideBucket128 b = table[bidx];
        [unroll]
        for (uint s = 0u; s < 4u; ++s) {
            LightGuideCellGPU cur = b.slots[s];
            uint flat = bidx * 4u + s;
            if (cur.key == key) {
                out_existing = true;
                out_prev = cur;
                return flat;
            }
            if ((cur.key & 1ULL) == 0ULL && empty_cell == 0xFFFFFFFFu) {
                empty_cell = flat;
            } else if ((cur.key & 1ULL) != 0ULL) {
                uint age_diff = (frame_age16 - (cur.count_and_age >> 16u)) & 0xFFFFu;
                if (age_diff >= oldest_age) {
                    oldest_age = age_diff;
                    victim_cell = flat;
                }
            }
        }
    }

    return (empty_cell != 0xFFFFFFFFu) ? empty_cell : victim_cell;
}

// Stage-2 lock-free temporal EMA update for 32-byte fused Sirius Light Guide cells.
// Zero-cost OFF parity when specialized with SPEC_SIRIUS_GUIDING == 0.
[shader("compute")]
[numthreads(64, 1, 1)]
void cs_sirius_update(uint3 tid : SV_DispatchThreadID) {
    if (SPEC_SIRIUS_GUIDING == 0u || spc.bda_light_guides == nullptr) {
        return;
    }

    bool has_g = (spc.bda_sirius_globals != nullptr);
    SiriusGlobalsGPU g = has_g ? spc.bda_sirius_globals[0] : (SiriusGlobalsGPU)0;

    float base_cell = (has_g && g.base_cell_size > 1e-4f) ? g.base_cell_size : 0.5f;
    float ema_min_a = (has_g && g.ema_min_alpha > 0.0f) ? g.ema_min_alpha : 0.04f;
    uint ema_warmup = (has_g && g.ema_warmup_samples > 0u) ? g.ema_warmup_samples : 32u;
    uint cascade_cnt = (has_g && g.cascade_count > 0u) ? g.cascade_count : 4u;
    uint bucket_mask = spc.light_guide_bucket_mask;
    uint active_inst = (has_g && g.active_instance_count > 0u) ? min(g.active_instance_count, 4096u) : 4u;
    uint probe_idx = tid.x;
    uint inst_idx = probe_idx / 6u;
    uint face_idx = probe_idx % 6u;
    if (inst_idx >= active_inst) {
        return;
    }

    float3 probe_pos = float3(0.0f, 0.5f, 0.0f);
    float3 world_n = float3(0.0f, 1.0f, 0.0f);
    uint entity_id = inst_idx + 1u;

    if (spc.bda_instances != nullptr && spc.bda_inst_meta != nullptr) {
        SiriusInstanceMetaGPU meta = spc.bda_inst_meta[inst_idx];
        if (meta.flags == 0u || (meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
            return;
        }
        entity_id = meta.entity_id;
        SiriusInstanceXformGPU self_xf = spc.bda_instances[inst_idx];
        probe_pos = float3(self_xf.world_rel_cam[0][3], self_xf.world_rel_cam[1][3], self_xf.world_rel_cam[2][3]);
        world_n = transform_face_normal(self_xf, face_idx);
    } else {
        if (face_idx == 0u) world_n = float3(0.0f, 0.0f, 1.0f);
        else if (face_idx == 1u) world_n = float3(0.0f, 0.0f, -1.0f);
        else if (face_idx == 2u) world_n = float3(1.0f, 0.0f, 0.0f);
        else if (face_idx == 3u) world_n = float3(-1.0f, 0.0f, 0.0f);
        else if (face_idx == 4u) world_n = float3(0.0f, 1.0f, 0.0f);
        else world_n = float3(0.0f, -1.0f, 0.0f);
    }

    uint cascade = select_sirius_cascade(probe_pos, g.origin, base_cell, cascade_cnt);
    float cell_size = base_cell * float(1u << cascade);
    uint64_t key = make_spatial_guide_key(probe_pos, world_n, cell_size, cascade);

    float3 sun = normalize(spc.sun_dir);
    float bin_e[16];
    float max_e = 0.001f;
    float3 rad_acc = float3(0.0f, 0.0f, 0.0f);
    uint neighbor_cap = min(active_inst, 32u);

    for (uint r = 0u; r < 4u; ++r) {
        for (uint c = 0u; c < 4u; ++c) {
            float2 uv = float2((float(c) + 0.5f) * 0.25f, (float(r) + 0.5f) * 0.25f);
            float3 dir = clarberg_oct_decode(uv);

            float hemi_w = saturate(dot(dir, world_n) * 0.5f + 0.5f);
            float sun_cos = max(dot(dir, sun), 0.0f);
            float sky = 0.14f + 0.26f * saturate(dir.y * 0.5f + 0.5f);
            float3 l_dir = (float3(0.65f, 0.78f, 0.96f) * sky
                + float3(1.0f, 0.92f, 0.78f) * pow(sun_cos, 6.0f) * 1.85f) * (0.45f + 0.55f * hemi_w);

            if (spc.bda_instances != nullptr && spc.bda_inst_meta != nullptr) {
                for (uint j = 0u; j < neighbor_cap; ++j) {
                    if (j == inst_idx) continue;
                    SiriusInstanceMetaGPU ometa = spc.bda_inst_meta[j];
                    if (ometa.flags == 0u || (ometa.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;
                    SiriusInstanceXformGPU other = spc.bda_instances[j];
                    float3 opos = float3(other.world_rel_cam[0][3], other.world_rel_cam[1][3], other.world_rel_cam[2][3]);
                    float3 to_o = opos - probe_pos;
                    float dist_sq = max(dot(to_o, to_o), 0.35f);
                    float3 to_dir = to_o * rsqrt(dist_sq);
                    float lobe = pow(max(dot(dir, to_dir), 0.0f), 4.0f);
                    float atten = 1.65f / (1.0f + dist_sq * 0.45f);
                    uint mat_id = (ometa.material_id != 0u) ? ometa.material_id : (j + 1u);
                    l_dir += probe_entity_albedo(mat_id) * (lobe * atten);
                }
            }

            float lum = dot(l_dir, float3(0.2126f, 0.7152f, 0.0722f));
            bin_e[r * 4u + c] = lum;
            max_e = max(max_e, lum);
            rad_acc += l_dir;
        }
    }

    float3 new_rad = rad_acc * (1.0f / 16.0f);
    uint frame_age16 = spc.frame_index & 0xFFFFu;
    LightGuideBucket128* table = (LightGuideBucket128*)spc.bda_light_guides;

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
                ? lerp(float(extract_u8(prev_cell.bins_packed_rows[r], c)), target_q, alpha)
                : target_q;
            // Strict >= 1 floor preserves zero-division-by-zero & full-sphere defensive support
            uint q = clamp(uint(round(blended_q)), 1u, 255u);
            row_word |= (q << (c * 8u));
        }
        packed_rows[r] = row_word;
    }

    float3 final_rad = existing
        ? lerp(unpack_rgb9e5_gpu(prev_cell.radiance_rgb9e5), new_rad, alpha)
        : new_rad;

    LightGuideCellGPU out_cell;
    out_cell.key              = key;
    out_cell.count_and_age    = next_samples | (frame_age16 << 16u);
    out_cell.bins_packed_rows = packed_rows;
    out_cell.radiance_rgb9e5  = pack_rgb9e5_gpu(final_rad);
    spc.bda_light_guides[dst_flat] = out_cell;

    // Mirror selected entity's primary face cells to HOST_CACHED readback for Editor telemetry
    if (has_g && g.bda_guide_readback != 0ULL) {
        bool is_sel = (g.selected_entity_id != 0u) ? (entity_id == g.selected_entity_id) : (inst_idx == 0u);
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
    if (dirty_count == 0u || g.bda_dirty_aabbs == 0ULL) {
        return;
    }

    uint cell_idx = tid.x;
    uint max_cells = (spc.light_guide_bucket_mask + 1u) * 4u;
    if (g.total_cell_count > 0u) {
        max_cells = min(max_cells, g.total_cell_count);
    }
    if (cell_idx >= max_cells) {
        return;
    }

    LightGuideCellGPU cell = spc.bda_light_guides[cell_idx];
    if ((cell.key & 1ULL) == 0ULL) {
        return;
    }

    uint sample_cap = (g.invalidation_sample_cap > 0u) ? g.invalidation_sample_cap : 4u;
    uint cur_samples = cell.count_and_age & 0xFFFFu;
    if (cur_samples <= sample_cap) {
        return;
    }

    int3 coords;
    uint cascade;
    uint2 nxy;
    unpack_spatial_guide_key(cell.key, coords, cascade, nxy);

    float base_cell = (g.base_cell_size > 1e-4f) ? g.base_cell_size : 0.5f;
    float cell_size = base_cell * float(1u << (cascade & 7u));
    float3 cell_min = float3(coords) * cell_size;
    float3 cell_max = cell_min + float3(cell_size, cell_size, cell_size);

    DirtyWorldAabbGPU* dirty = (DirtyWorldAabbGPU*)g.bda_dirty_aabbs;
    uint scan_count = min(dirty_count, 8192u);
    bool hit = false;
    for (uint i = 0u; i < scan_count; ++i) {
        DirtyWorldAabbGPU aabb = dirty[i];
        if (aabb.flags == 0u) {
            continue;
        }
        if (aabb_overlaps(cell_min, cell_max, aabb.min_p, aabb.max_p)) {
            hit = true;
            break;
        }
    }

    if (hit) {
        uint frame_age = cell.count_and_age & 0xFFFF0000u;
        spc.bda_light_guides[cell_idx].count_and_age = min(cur_samples, sample_cap) | frame_age;
    }
}
