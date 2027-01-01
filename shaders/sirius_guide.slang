// Sirius RCPG (Radiance-Cached Path Guiding) GPU Module.
// Fused 32-byte World Cache + 4x4 Clarberg Equal-Area Light Guide cells (4 cells = 128B bucket).
// Features lossless invertible 64-bit spatial keys, fmix64 2-choice probing, bounded wave-coalesced
// lookups, Clarberg CDF importance sampling + defensive MIS, screen-space barycentric surface probes,
// real analytic ray-traced secondary multi-bounce GI, and closed-loop DirtyWorldAabb invalidation.

#include "mesh_flags.slang"
#include "scene_common.slang"
[[vk::constant_id(0)]] const uint SPEC_HW_RAY_QUERY   = 1u;
[[vk::constant_id(1)]] const uint SPEC_SIRIUS_GUIDING = 1u;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

#include "alpha_mask.slang"
#include "emission.slang"
#include "sirius_common.slang"
#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

typedef LightGuideCellVis   LightGuideCellGPU;
typedef LightGuideBucketVis LightGuideBucket128;
typedef CameraData          SiriusCameraGPU;
typedef GpuMeshAsset        SiriusMeshAssetGPU;
typedef GpuVertexAttr32     SiriusVertexAttr32;
typedef GpuMaterial32       SiriusMaterial32;
typedef GpuMeshBounds32     SiriusMeshBounds32;
typedef GpuInstanceXform    SiriusInstanceXformGPU;
typedef GpuInstanceMeta     SiriusInstanceMetaGPU;

static const uint DIRTY_AABB_CAPACITY_GPU = 8192u;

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

#include "guide_bvh.slang"

static const uint GUIDE_MAX_PROBES = 4096u;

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
    uint                    scene_slots;
    GuideNode32*            guide_nodes;
};

[[vk::push_constant]]
ConstantBuffer<SiriusPushConstants128> spc;

int sign_extend_18b(uint raw) { uint b = raw & 0x3FFFFu; return ((b & 0x20000u) != 0u) ? (int(b) - 0x40000) : int(b); }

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

#include "guide_placement.slang"

#include "guide_trace.slang"

bool aabb_overlaps(float3 a_min, float3 a_max, float3 b_min, float3 b_max) {
    return all(a_min <= b_max) && all(a_max >= b_min);
}

uint select_slot_2choice_lru(
    LightGuideBucket128* table, uint bucket_mask, uint64_t key, uint frame_age16,
    out bool out_existing, out LightGuideCellGPU out_prev
) {
    uint2 bp = sirius_hash_bucket_pair_vis(key, bucket_mask);
    uint empty_cell = 0xFFFFFFFFu, victim_cell = bp.x * 4u, oldest_age = 0u;
    out_existing = false; out_prev = (LightGuideCellGPU)0;

    [unroll]
    for (uint pass = 0u; pass < 2u; ++pass) {
        uint bidx = (pass == 0u) ? bp.x : bp.y;
        if (pass == 1u && bp.y == bp.x) break;
        [unroll]
        for (uint s = 0u; s < 4u; ++s) {
            uint64_t k = table[bidx].slots[s].key;
            uint flat = bidx * 4u + s;
            if (k == key) { out_existing = true; out_prev = table[bidx].slots[s]; return flat; }
            if ((k & 1ULL) == 0ULL && empty_cell == 0xFFFFFFFFu) {
                empty_cell = flat;
            } else if ((k & 1ULL) != 0ULL) {
                uint age = table[bidx].slots[s].count_and_age >> 16u;
                uint age_diff = (frame_age16 - age) & 0xFFFFu;
                if (age_diff >= oldest_age) { oldest_age = age_diff; victim_cell = flat; }
            }
        }
    }
    return (empty_cell != 0xFFFFFFFFu) ? empty_cell : victim_cell;
}

groupshared float4 gs_probe_pos_valid[4]; // xyz = probe_pos, w = 1 if active else 0
groupshared float4 gs_probe_n_self[4];    // xyz = world_n, w = asfloat(self_inst)
groupshared uint4  gs_probe_meta[4];      // x = key_lo, y = key_hi, z = entity_id, w = face_idx | (is_anchor << 16)
groupshared float4 gs_bin_irrad_e[64];    // xyz = l_dir * cos_w, w = bin_e

#ifdef USE_HW_RAY_QUERY
static float3 sirius_guide_emissive_nee_opt(
    SiriusLightSample32* tiles, uint tile_idx, float3 P, float3 N, bool apply_mis, inout uint rng
) {
    float3 rad_w, win_L;
    float win_dist;
    if (!sirius_pick_light_tile_nee4(tiles, tile_idx, P, N, apply_mis, rng, rad_w, win_L, win_dist)) {
        return float3(0.0f, 0.0f, 0.0f);
    }
    RayDesc ray;
    ray.Origin    = P + N * 0.035f;
    ray.Direction = sirius_shadow_dir(ray.Origin, P, win_L, win_dist, ray.TMax);
    ray.TMin      = 0.015f;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE, 0x01u, ray);
    q.Proceed();
    return (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) ? float3(0.0f, 0.0f, 0.0f) : sirius_sanitize_hdr(rad_w, 32.0f);
}

float3 sirius_guide_emissive_nee(
    SiriusLightSample32* tiles, uint tile_idx, float3 P, float3 N, inout uint rng
) {
    return sirius_guide_emissive_nee_opt(tiles, tile_idx, P, N, true, rng);
}
#endif

// Stage-2 16-lane cooperative surface-probe ray-traced multi-bounce Sirius RCPG update.
// 4 probe cells per 64-thread workgroup (1 Clarberg bin ray per thread) -> 16x lower register pressure,
// real Light Tile NEE + BRDF MIS in cache updates, and a running mean over recent updates.
[shader("compute")]
[numthreads(64, 1, 1)]
void cs_sirius_update(uint3 wg_id : SV_GroupID, uint ltid : SV_GroupIndex) {
    if (SPEC_SIRIUS_GUIDING == 0u || spc.bda_light_guides == nullptr) {
        return;
    }

    bool has_g = (spc.bda_sirius_globals != nullptr);
    SiriusGlobalsGPU g = (SiriusGlobalsGPU)0;
    float base_cell  = 0.45f;
    uint ema_warmup  = 32u;
    uint cascade_cnt = 4u;
    if (has_g) {
        g = spc.bda_sirius_globals[0];
        if (g.base_cell_size > 1e-4f) base_cell = g.base_cell_size;
        if (g.ema_warmup_samples > 0u) ema_warmup = g.ema_warmup_samples;
        if (g.cascade_count > 0u) cascade_cnt = g.cascade_count;
    }
    uint bucket_mask = spc.light_guide_bucket_mask;
    uint trace_cap = spc.scene_slots;
    if (trace_cap == 0u) return;

    uint cell_slot   = ltid >> 4u; // 0..3 cells per workgroup
    uint bin_idx     = ltid & 15u; // 0..15 Clarberg bin lane
    uint cell_global = wg_id.x * 4u + cell_slot;
    uint anchor_total = min(trace_cap, GUIDE_ANCHORS) * 6u;
    uint cell_count = (bucket_mask + 1u) * 4u;
    LightGuideCellGPU* stage_cells = spc.bda_light_guides + cell_count;
    uint* stage_dst   = (uint*)(stage_cells + GUIDE_MAX_PROBES);
    uint* stage_claim = stage_dst + GUIDE_MAX_PROBES;
    if (bin_idx == 0u && cell_global < GUIDE_MAX_PROBES) {
        stage_dst[cell_global] = 0xFFFFFFFFu;
    }

    // Reconstruct the surface probe once on lane 0 of each 16-lane cell group (16x fewer VisBuffer decodes).
    if (bin_idx == 0u) {
        bool valid = true;
        float3 probe_pos = float3(0.0f, 0.5f, 0.0f);
        float3 world_n   = float3(0.0f, 1.0f, 0.0f);
        uint   self_inst = 0xFFFFFFFFu;
        uint   entity_id = 0u;
        uint   face_idx  = 0u;
        uint   inst_idx  = guide_anchor(cell_global / 6u, spc.frame_index, trace_cap);
        bool   is_anchor = cell_global < anchor_total && probe_box_sides(inst_idx);

        if (is_anchor) {
            face_idx = cell_global % 6u;
            self_inst = inst_idx;
            if (spc.bda_instances == nullptr || spc.bda_inst_meta == nullptr) {
                valid = false;
            } else {
                SiriusInstanceMetaGPU meta = spc.bda_inst_meta[inst_idx];
                if (meta.flags == 0u || (meta.flags & INSTANCE_EMPTY_COVERAGE) != 0u || (meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
                    valid = false;
                } else {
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
                    world_n   = sirius_xform_normal(xf, lf);
                }
            }
        } else {
            // Of four pixels, the one whose cell has the fewest samples. One tile of the screen gives the first, and the
            // others are random. A probe that the sides of a box do not need takes four random ones.
            bool spare = cell_global < anchor_total;
            uint s_idx = cell_global - anchor_total;
            uint least = 0xFFFFFFFFu;
            valid = false;
            for (uint pick = 0u; pick < 4u && (spare || s_idx < SCREEN_PROBES); ++pick) {
                uint tile = s_idx;
                uint turn = spc.frame_index;
                if (spare || pick != 0u) {
                    uint64_t h = fmix64((uint64_t(cell_global * 4u + pick) << 32u) | uint64_t(spc.frame_index));
                    tile = uint(h & 0xFFFFFFFFULL) % SCREEN_PROBES;
                    turn = uint(h >> 32u);
                }
                float3 p, n;
                uint inst, entity;
                if (!screen_probe(tile, turn, trace_cap, g, has_g, inst, entity, p, n)) continue;
                uint cas = select_sirius_cascade_vis(p, g.origin, base_cell, cascade_cnt);
                uint64_t pkey = make_spatial_guide_key_vis(p, n, base_cell * float(1u << cas), cas);
                LightGuideCellGPU cell;
                bool known = probe_bucket_pair_vis((LightGuideBucket128*)uint64_t(spc.bda_light_guides), bucket_mask, pkey, cell);
                uint samples = known ? (cell.count_and_age & 0xFFFFu) : 0u;
                if (samples < least) {
                    least = samples; valid = true;
                    probe_pos = p; world_n = n; self_inst = inst; entity_id = entity;
                }
            }
            // Every other probe, and each spare one, follows a path, half of them for one more bounce each time. So the
            // surfaces off the screen that secondary rays hit have cells too, and those that light them.
            if (valid && (spare || ((s_idx + spc.frame_index) & 1u) != 0u)) {
                uint rng = cell_global * 1973u ^ (spc.frame_index * 26699u);
                for (uint k = 0u; k < 8u && (k == 0u || sirius_rand01(rng) < 0.5f); ++k) {
                    bounce_probe(trace_cap, self_inst, probe_pos, world_n, rng);
                }
                entity_id = spc.bda_inst_meta[self_inst].entity_id;
            }
        }

        uint64_t key = 0ULL;
        if (valid) {
            uint cascade = select_sirius_cascade_vis(probe_pos, g.origin, base_cell, cascade_cnt);
            float cell_size = base_cell * float(1u << cascade);
            key = make_spatial_guide_key_vis(probe_pos, world_n, cell_size, cascade);
        }
        gs_probe_pos_valid[cell_slot] = float4(probe_pos, valid ? 1.0f : 0.0f);
        gs_probe_n_self[cell_slot]    = float4(world_n, asfloat(self_inst));
        gs_probe_meta[cell_slot]      = uint4(uint(key & 0xFFFFFFFFULL), uint(key >> 32u), entity_id, face_idx | ((is_anchor ? 1u : 0u) << 16u));
    }

    GroupMemoryBarrierWithGroupSync();

    // Trace one Clarberg bin ray per lane across all 64 threads (full RT-core occupancy, compact registers).
    float4 p_v = gs_probe_pos_valid[cell_slot];
    LightGuideBucket128* table = (LightGuideBucket128*)uint64_t(spc.bda_light_guides);
    uint4 pmeta = gs_probe_meta[cell_slot];
    uint64_t key = uint64_t(pmeta.x) | (uint64_t(pmeta.y) << 32u);

    if (p_v.w > 0.5f) {
        float3 probe_pos = p_v.xyz;
        float4 n_s = gs_probe_n_self[cell_slot];
        float3 world_n = n_s.xyz;
        uint self_inst = asuint(n_s.w);

        float3 sun = normalize(spc.sun_dir);
        GpuLightEnvHeader32 lh = load_light_environment(spc.bda_camera);
        bool outdoor = has_g && ((g.flags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u);
        float3 sun_rad = SUN_RADIANCE * lh.sun_intensity;

        uint seed_h = uint(fmix64(key ^ uint64_t(spc.frame_index)) & 0xFFFFFFFFULL);
        float rj_u = float(seed_h & 0xFFFFu) * (1.0f / 65536.0f);
        float rj_v = float(seed_h >> 16u)    * (1.0f / 65536.0f);
        uint r = bin_idx >> 2u;
        uint c = bin_idx & 3u;
        float ju = frac(rj_u + float(c * 5u + r * 3u) * 0.27182818f);
        float jv = frac(rj_v + float(r * 7u + c * 2u) * 0.31415926f);
        float2 uv = float2(float(c) + ju, float(r) + jv) * 0.25f; // the whole bin: the sum below weighs all directions alike
        float3 rd = clarberg_decode_vis(uv);
        float cos_w = max(dot(rd, world_n), 0.0f);

        float3 l_dir = float3(0.0f, 0.0f, 0.0f);
        if (cos_w > 0.001f) {
            float3 ray_orig = probe_pos + world_n * 0.032f;
            uint h_inst, h_mat_id;
            float3 h_p, h_n, h_uv_lod;
            if (spc.bda_instances != nullptr && spc.bda_inst_meta != nullptr &&
                trace_scene_ray(ray_orig, rd, self_inst, trace_cap, h_inst, h_p, h_n, h_mat_id, h_uv_lod)) {
                uint h_ent = spc.bda_inst_meta[h_inst].entity_id;
                SiriusSurfaceHit hm = sirius_load_secondary_surface(
                    spc.bda_sirius_globals, h_ent, h_mat_id, h_uv_lod.xy, max(h_uv_lod.z, 2.0f), h_uv_lod.z
                );
                float3 resolved_n;
                if (sirius_resolve_hit_normal(h_n, rd, hm.mat_flags, resolved_n)) {
                    float3 safe_alb = min(hm.albedo, float3(0.95f, 0.95f, 0.95f));
                    float3 em_term = hm.emissive;

#ifdef USE_HW_RAY_QUERY
                    // On Tier-1 RT, spc.guide_nodes carries the Light Tiles BDA. Emissive NEE is evaluated
                    // once per cell at probe_pos (bin_idx == 0) so em_term carries its exact complement MIS weight.
                    uint64_t tiles_bda = uint64_t(spc.guide_nodes);
                    uint64_t ext_bda = has_g ? g.bda_radiance_staging : 0ULL;
                    if (tiles_bda != 0ULL && ext_bda != 0ULL && hm.em_factor_lum > 0.02f) {
                        FrameExt320* ext = (FrameExt320*)ext_bda;
                        if (ext[0].emissive_tri_count > 0u && ext[0].bda_emissive_tris != 0ULL) {
                            float inv_tot = ((EmissiveTri32*)ext[0].bda_emissive_tris)[0].inv_total_power;
                            float pdf_area = hm.em_factor_lum * inv_tot;
                            float cos_e = max(abs(dot(resolved_n, -rd)), 0.05f);
                            float d2 = max(dot(h_p - probe_pos, h_p - probe_pos), 0.04f);
                            float pdf_nee_w = pdf_area * (d2 / cos_e);
                            float pdf_cos_w = max(cos_w, 0.005f) * (1.0f / PI);
                            em_term *= sirius_mis_power2(pdf_cos_w, pdf_nee_w);
                        }
                    }
                    l_dir = em_term;
#else
                    l_dir = em_term;
#endif

                    float h_ndl = max(dot(resolved_n, sun), 0.0f);
                    if (h_ndl > 0.001f) {
                        bool occ = test_shadow_ray_sirius(h_p + resolved_n * 0.035f, sun, h_inst, trace_cap);
                        if (!occ) {
                            l_dir += safe_alb * (1.0f / PI) * sun_rad * h_ndl;
                        }
                    }

                    uint hc = select_sirius_cascade_vis(h_p, g.origin, base_cell, cascade_cnt);
                    uint64_t hkey = make_spatial_guide_key_vis(h_p, resolved_n, base_cell * float(1u << hc), hc);
                    float3 cache_rad;
                    if (sirius_cell_radiance(table, bucket_mask, hkey, cache_rad)) {
                        l_dir += safe_alb * cache_rad;
                    }
#ifdef USE_HW_RAY_QUERY
                    else if (tiles_bda != 0ULL && ext_bda != 0ULL && ((FrameExt320*)ext_bda)[0].emissive_tri_count > 0u) {
                        uint h_rng = seed_h ^ (bin_idx * 2654435761u + 97u);
                        l_dir += safe_alb * sirius_guide_emissive_nee_opt(
                            (SiriusLightSample32*)tiles_bda, wg_id.x + cell_slot + bin_idx, h_p, resolved_n, false, h_rng
                        );
                    }
#endif
                }
            } else {
                l_dir = sirius_eval_miss_radiance(
                    rd, sun, lh.sun_intensity, outdoor, lh.sky_mode, spc.bda_sirius_globals, false
                );
            }
        }

        l_dir = sirius_sanitize_hdr(l_dir, 1024.0f); // well above small area lights, which a lower limit dims
        float lum = dot(l_dir, float3(0.2126f, 0.7152f, 0.0722f));
        gs_bin_irrad_e[ltid] = float4(l_dir * cos_w, lum * (0.10f + 0.90f * cos_w));
    } else {
        gs_bin_irrad_e[ltid] = float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    GroupMemoryBarrierWithGroupSync();

    // Reduce the 16 bins on lane 0 of each cell, apply the running mean, and store the 32B cell.
    if (bin_idx == 0u && p_v.w > 0.5f) {
        uint base = cell_slot * 16u;
        float max_e = 0.001f;
        float3 irrad_acc = float3(0.0f, 0.0f, 0.0f);
        [unroll]
        for (uint i = 0u; i < 16u; ++i) {
            float4 bi = gs_bin_irrad_e[base + i];
            irrad_acc += bi.xyz;
            max_e = max(max_e, bi.w);
        }

        // Exact equal-area cosine-weighted diffuse irradiance E(P, N) / PI:
        // (4*PI / 16) * sum(L * cos_w) / PI == 0.25 * sum(L * cos_w)  [unit furnace -> 1.0000]
        float3 new_rad = irrad_acc * 0.25f;
#ifdef USE_HW_RAY_QUERY
        {
            uint64_t tiles_bda_p = uint64_t(spc.guide_nodes);
            uint64_t ext_bda_p = has_g ? g.bda_radiance_staging : 0ULL;
            if (tiles_bda_p != 0ULL && ext_bda_p != 0ULL) {
                FrameExt320* ext_p = (FrameExt320*)ext_bda_p;
                if (ext_p[0].emissive_tri_count > 0u) {
                    uint nee_s0 = uint(key) ^ (spc.frame_index * 747796405u + 2891336453u);
                    uint nee_r0 = sirius_pcg_u32(nee_s0);
                    new_rad += sirius_guide_emissive_nee(
                        (SiriusLightSample32*)tiles_bda_p, wg_id.x + cell_slot, p_v.xyz, gs_probe_n_self[cell_slot].xyz, nee_r0
                    );
                }
            }
        }
#endif
        uint frame_age16 = spc.frame_index & 0xFFFFu;

        bool existing = false;
        LightGuideCellGPU prev_cell;
        uint dst_flat = select_slot_2choice_lru(table, bucket_mask, key, frame_age16, existing, prev_cell);

        uint next_samples = 16u;
        float alpha = 1.0f;
        float3 prev_rad = float3(0.0f, 0.0f, 0.0f);
        if (existing) {
            prev_rad = unpack_rgb9e5_vis(prev_cell.radiance_rgb9e5);
            uint prev_n = prev_cell.count_and_age & 0xFFFFu;
            next_samples = min(prev_n + 4u, 65535u);
            // A running mean of the last ten updates, four samples each. The limit on its step lets a cell that a moving
            // object has reset keep most of its light. The step must not depend on the new light: a longer one for
            // updates that differ would favor the rare bright rays that pass a slit.
            alpha = 4.0f / float(clamp(next_samples, min(ema_warmup, 40u), 40u));
        }

        uint4 packed_rows = uint4(0u, 0u, 0u, 0u);
        [unroll]
        for (uint r = 0u; r < 4u; ++r) {
            uint row_word = 0u;
            [unroll]
            for (uint c = 0u; c < 4u; ++c) {
                float be = gs_bin_irrad_e[base + r * 4u + c].w;
                float target_q = clamp(round((be / max_e) * 254.0f) + 1.0f, 1.0f, 255.0f);
                float blended_q = existing
                    ? lerp(float(sirius_extract_u8(prev_cell.bins_packed_rows[r], c)), target_q, alpha) : target_q;
                uint q = clamp(uint(round(blended_q)), 1u, 255u);
                row_word |= (q << (c * 8u));
            }
            packed_rows[r] = row_word;
        }

        float3 final_rad = existing ? lerp(prev_rad, new_rad, alpha) : new_rad;

        LightGuideCellGPU out_cell;
        out_cell.key              = key;
        out_cell.count_and_age    = next_samples | (frame_age16 << 16u);
        out_cell.bins_packed_rows = packed_rows;
        out_cell.radiance_rgb9e5  = sirius_pack_rgb9e5(final_rad);
        // Stage updates without writing the live table so secondary rays and slot selection see a frozen snapshot.
        // Commit pass resolves collisions deterministically by lowest probe index (anchors before screen probes).
        if (cell_global < GUIDE_MAX_PROBES) {
            uint before = existing ? prev_cell.count_and_age : spc.bda_light_guides[dst_flat].count_and_age;
            if (before == 0u || (before >> 16u) != frame_age16) {
                stage_cells[cell_global] = out_cell;
                stage_dst[cell_global]   = dst_flat;
                uint prev_claim;
                InterlockedMax(stage_claim[dst_flat], 0xFFFFFFFFu - cell_global, prev_claim);
            }
        }

        bool is_anchor = ((pmeta.w >> 16u) != 0u);
        if (is_anchor && has_g) {
            if (g.bda_guide_readback != 0ULL) {
            uint entity_id = pmeta.z;
            uint face_idx  = pmeta.w & 0xFFFFu;
            uint self_inst = asuint(gs_probe_n_self[cell_slot].w);
            if (shown_in_editor(entity_id, self_inst)) {
                LightGuideCellGPU* rb = (LightGuideCellGPU*)g.bda_guide_readback;
                if (face_idx == 4u) rb[0] = out_cell;
                else if (face_idx == 0u) rb[1] = out_cell;
                else if (face_idx == 2u) rb[2] = out_cell;
                else if (face_idx == 1u) rb[3] = out_cell;
            }
            }
        }
    }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_sirius_commit(uint3 tid : SV_DispatchThreadID) {
    if (SPEC_SIRIUS_GUIDING == 0u || spc.bda_light_guides == nullptr || spc.scene_slots == 0u) return;
    uint probe_id = tid.x;
    uint probe_count = spc.ui_primitive_count;
    if (probe_id >= probe_count || probe_id >= GUIDE_MAX_PROBES) return;
    uint cell_count = (spc.light_guide_bucket_mask + 1u) * 4u;
    LightGuideCellGPU* stage_cells = spc.bda_light_guides + cell_count;
    uint* stage_dst   = (uint*)(stage_cells + GUIDE_MAX_PROBES);
    uint* stage_claim = stage_dst + GUIDE_MAX_PROBES;
    uint dst = stage_dst[probe_id];
    if (dst >= cell_count) return;
    if (stage_claim[dst] == 0xFFFFFFFFu - probe_id) {
        spc.bda_light_guides[dst] = stage_cells[probe_id];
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
    // When more boxes changed than the buffer holds, some are missing, so every cell counts as hit.
    bool hit = dirty_count > DIRTY_AABB_CAPACITY_GPU;
    for (uint i = 0u; !hit && i < dirty_count; ++i) {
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
