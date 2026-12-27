// Shared physical shading, packing, and surface helpers for Sirius GI and Specular RT.
// Included after scene_common.slang, alpha_mask.slang, and emission.slang.

#ifndef MALPHAS_SIRIUS_COMMON_SLANG
#define MALPHAS_SIRIUS_COMMON_SLANG

#include "lut_bank.slang"

// 32-byte pre-sampled world-space light tile entry (4 entries = 128B L1 cache line).
struct SiriusLightSample32 {
    float3 pos;
    uint   normal_oct;
    uint   rad_rgb9e5;
    float  inv_pdf_area;
    float  pdf_area;
    uint   flags;
};

static const uint SIRIUS_LIGHT_TILE_COUNT = 128u;
static const uint SIRIUS_LIGHT_TILE_SIZE  = 512u;

// 32-byte binary-compatible SiriusReservoir (matches packages/sirius/restir.mojo & sirius_denoise.slang)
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

// Reservoir and light sample buffers start on 256 bytes. The scalar layout alone promises the driver 4, and it splits
// the loads.
SiriusReservoir32 sirius_load_reservoir(SiriusReservoir32* at) {
    uint4 a = loadAligned<16>((uint4*)at), b = loadAligned<16>((uint4*)at + 1);
    SiriusReservoir32 r;
    r.dir_oct_packed    = a.x;
    r.radiance_rgb9e5   = a.y;
    r.w_sum             = asfloat(a.z);
    r.weight_W          = asfloat(a.w);
    r.target_p          = asfloat(b.x);
    r.m_and_flags       = b.y;
    r.hit_dist          = asfloat(b.z);
    r.normal_oct_packed = b.w;
    return r;
}

void sirius_store_reservoir(SiriusReservoir32* at, SiriusReservoir32 r) {
    storeAligned<16>((uint4*)at, uint4(r.dir_oct_packed, r.radiance_rgb9e5, asuint(r.w_sum), asuint(r.weight_W)));
    storeAligned<16>((uint4*)at + 1, uint4(asuint(r.target_p), r.m_and_flags, asuint(r.hit_dist), r.normal_oct_packed));
}

SiriusLightSample32 sirius_load_light_sample(SiriusLightSample32* at) {
    uint4 a = loadAligned<16>((uint4*)at), b = loadAligned<16>((uint4*)at + 1);
    SiriusLightSample32 s;
    s.pos          = asfloat(a.xyz);
    s.normal_oct   = a.w;
    s.rad_rgb9e5   = b.x;
    s.inv_pdf_area = asfloat(b.y);
    s.pdf_area     = asfloat(b.z);
    s.flags        = b.w;
    return s;
}

struct SiriusRestirPush128 {
    uint64_t           bda_camera;
    GpuInstanceXform*  bda_instances;
    GpuInstanceMeta*   bda_inst_meta;
    uint64_t           bda_light_guides;
    uint64_t           bda_mesh_assets;
    uint64_t           bda_sdf_clipmap;
    SiriusGlobalsGPU*  bda_sirius_globals;
    SiriusReservoir32* bda_res_curr;
    SiriusReservoir32* bda_res_prev;
    uint               vp_xy_packed;
    uint               vp_wh_packed;
    uint               half_wh_packed;
    uint               frame_index;
    uint               bucket_mask;
    float              sun_x;
    float              sun_y;
    float              sun_z;
    uint               flags;
    uint               fb_width;
    uint               fb_height;
    uint               light_tiles_lo;
    uint               light_tiles_hi;
    uint               light_tile_cfg; // low16 = tile_count, high16 = tile_size
};

// Finds the World Cache cell of a key. `cell` counts cells from the start of the table, `samples` is zero without one.
// Reads the four keys of a bucket together, because a chain of early exits waits for each load.
bool sirius_find_cell(LightGuideBucketVis* table, uint bucket_mask, uint64_t key, out uint cell, out uint samples) {
    cell = 0u;
    samples = 0u;
    uint2 want = uint2(uint(key), uint(key >> 32u));
    uint2 bp = sirius_hash_bucket_pair_vis(key, bucket_mask);
    [unroll] for (uint i = 0u; i < 2u; ++i) {
        uint4* at = (uint4*)(table + bp[i]);
        uint4 a = loadAligned<16>(at), b = loadAligned<16>(at + 2), c = loadAligned<16>(at + 4), d = loadAligned<16>(at + 6);
        bool4 hit = bool4(all(a.xy == want), all(b.xy == want), all(c.xy == want), all(d.xy == want));
        if (any(hit)) {
            cell = bp[i] * 4u + (hit.x ? 0u : hit.y ? 1u : hit.z ? 2u : 3u);
            samples = (hit.x ? a.z : hit.y ? b.z : hit.z ? c.z : d.z) & 0xFFFFu;
            return true;
        }
    }
    return false;
}

// Light that a cell holds. False without samples.
bool sirius_cell_radiance(LightGuideBucketVis* table, uint bucket_mask, uint64_t key, out float3 radiance) {
    radiance = float3(0.0f, 0.0f, 0.0f);
    uint cell, samples;
    if (!sirius_find_cell(table, bucket_mask, key, cell, samples) || samples == 0u) return false;
    radiance = unpack_rgb9e5_vis(((LightGuideCellVis*)table)[cell].radiance_rgb9e5);
    return true;
}

uint sirius_pcg_u32(inout uint state) {
    state = state * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float sirius_rand01(inout uint state) {
    return float(sirius_pcg_u32(state) & 0x00FFFFFFu) * (1.0f / 16777216.0f);
}

uint sirius_pack_oct_u16x2(float3 dir) {
    float2 uv = clarberg_encode_vis(dir);
    return min(uint(uv.x * 65535.0f + 0.5f), 65535u)
         | (min(uint(uv.y * 65535.0f + 0.5f), 65535u) << 16u);
}

float3 sirius_unpack_oct_u16x2(uint p) {
    return clarberg_decode_vis(float2(float(p & 0xFFFFu), float(p >> 16u)) * (1.0f / 65535.0f));
}

uint sirius_pack_oct_u8x2(float3 dir) {
    float2 uv = clarberg_encode_vis(dir);
    return min(uint(uv.x * 255.0f + 0.5f), 255u)
         | (min(uint(uv.y * 255.0f + 0.5f), 255u) << 8u);
}

float3 sirius_unpack_oct_u8x2(uint p16) {
    return clarberg_decode_vis(float2(float(p16 & 0xFFu), float((p16 >> 8u) & 0xFFu)) * (1.0f / 255.0f));
}

// EXT_texture_shared_exponent. NaN and negatives give 0.
uint sirius_pack_rgb9e5(float3 rgb) {
    // Patterns above +Inf are NaN or negative. 0x477F8000 is 65408, the largest code.
    uint3 bits = asuint(rgb);
    bits = select(bits > 0x7F800000u, uint3(0u), min(bits, uint3(0x477F8000u)));
    // Adding 0x4000 carries into the exponent when the largest mantissa would round to 512.
    uint e = max((max(bits.x, max(bits.y, bits.z)) + 0x4000u) >> 23u, 111u) - 111u;
    float3 scaled = asfloat(bits) * asfloat((151u - e) << 23u);
    uint3 m = uint3(scaled);
    m += uint3(scaled - float3(m) >= 0.5f);
    return m.x | (m.y << 9u) | (m.z << 18u) | (e << 27u);
}

uint sirius_row_sum4(uint r) {
    uint p = (r & 0x00FF00FFu) + ((r >> 8u) & 0x00FF00FFu);
    return (p & 0xFFFFu) + (p >> 16u);
}

uint sirius_extract_u8(uint packed_row, uint col) {
    return (packed_row >> (col * 8u)) & 0xFFu;
}

// Power-heuristic (beta=2) MIS weight between two solid-angle PDFs.
float sirius_mis_power2(float pdf_a, float pdf_b) {
    float a2 = pdf_a * pdf_a;
    float b2 = pdf_b * pdf_b;
    return (a2 + b2 > 1e-20f) ? (a2 / (a2 + b2)) : 0.5f;
}

// Hue-preserving NaN/Inf sanitizer with soft luminance ceiling (avoids per-channel color shifts).
float3 sirius_sanitize_hdr(float3 c, float max_lum) {
    float3 r = float3(
        (isnan(c.x) || isinf(c.x)) ? 0.0f : max(c.x, 0.0f),
        (isnan(c.y) || isinf(c.y)) ? 0.0f : max(c.y, 0.0f),
        (isnan(c.z) || isinf(c.z)) ? 0.0f : max(c.z, 0.0f)
    );
    float lum = dot(r, float3(0.2126f, 0.7152f, 0.0722f));
    if (lum > max_lum) {
        r *= (max_lum / lum);
    }
    return r;
}

// Shadow ray from the lifted origin ro to the sample at P + L * dist. Tracing L for dist from ro instead ends
// 3 cm * (1 - dot(N, L)) behind an emitter that faces P, so the emitter shadows its own sample.
// The 0.1 % margin keeps the end point in front of the emitter plane by more than the position rounding.
float3 sirius_shadow_dir(float3 ro, float3 P, float3 L, float dist, out float t_max) {
    float3 to_s = P + L * dist - ro;
    float len = max(length(to_s), 1e-4f);
    t_max = max(len * 0.999f, 0.016f);
    return to_s / len;
}

float3 sample_cosine_hemisphere(float3 N, float u1, float u2) {
    float r = sqrt(saturate(u1));
    float phi = 6.2831853f * u2;
    float x = r * cos(phi), y = r * sin(phi), z = sqrt(max(0.0f, 1.0f - u1));
    float3 up = (abs(N.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);
    return normalize(T * x + B * y + N * z);
}

// 4-candidate L1-coherent Light Tile RIS selection (caller traces 1 visibility ray to out_L up to out_dist).
// When apply_mis == true, multiplies candidate by exact power-heuristic w_NEE against cosine reference PDF.
bool sirius_pick_light_tile_nee4(
    SiriusLightSample32* tiles, uint tile_idx, float3 P, float3 N, bool apply_mis, inout uint rng,
    out float3 out_rad_weighted, out float3 out_L, out float out_dist
) {
    out_rad_weighted = float3(0.0f, 0.0f, 0.0f);
    out_L = N;
    out_dist = 32.0f;
    if (tiles == nullptr) return false;

    uint tile_base = (tile_idx & (SIRIUS_LIGHT_TILE_COUNT - 1u)) * SIRIUS_LIGHT_TILE_SIZE;
    uint size_mask = SIRIUS_LIGHT_TILE_SIZE - 1u;
    uint start_off = sirius_pcg_u32(rng) & size_mask;

    float w_sum = 0.0f;
    float win_tp = 0.0f;
    float3 win_rad = float3(0.0f, 0.0f, 0.0f);
    float3 win_L = N;
    float win_dist = 32.0f;

    [unroll]
    for (uint s = 0u; s < 4u; ++s) {
        SiriusLightSample32 ls = sirius_load_light_sample(tiles + (tile_base + ((start_off + s) & size_mask)));
        if ((ls.flags & 1u) == 0u) continue;
        float3 to_e = ls.pos - P;
        float d2 = dot(to_e, to_e);
        if (d2 < 1e-4f) continue;
        float dist = sqrt(d2);
        float3 L = to_e / dist;
        float cos_s = max(dot(N, L), 0.0f);
        if (cos_s <= 0.005f) continue;
        float3 ne = sirius_unpack_oct_u16x2(ls.normal_oct);
        float raw_cos_e = dot(ne, -L);
        float cos_e = ((ls.flags & 2u) != 0u) ? abs(raw_cos_e) : raw_cos_e;
        if (cos_e <= 0.005f) continue;
        float safe_d2 = max(d2, 0.04f);
        float G = (cos_s * cos_e) / safe_d2;

        float w_mis = 1.0f;
        if (apply_mis) {
            float pdf_nee_w = ls.pdf_area * (safe_d2 / cos_e);
            float pdf_cos_w = cos_s * (1.0f / PI);
            w_mis = sirius_mis_power2(pdf_nee_w, pdf_cos_w);
        }

        float3 em = unpack_rgb9e5_vis(ls.rad_rgb9e5);
        float3 contrib = em * (G * (1.0f / PI) * w_mis);
        float tp = dot(contrib, float3(0.2126f, 0.7152f, 0.0722f));
        float w = tp * ls.inv_pdf_area;
        if (w > 0.0f && w < 1e12f) {
            w_sum += w;
            if (sirius_rand01(rng) * w_sum <= w) {
                win_tp = tp; win_rad = contrib; win_L = L; win_dist = dist;
            }
        }
    }
    if (w_sum <= 0.0f || win_tp <= 1e-6f) return false;
    out_rad_weighted = win_rad * (w_sum / (4.0f * win_tp));
    out_L = win_L;
    out_dist = win_dist;
    return true;
}

// The front of a triangle is the side from which its corners turn counterclockwise, as in glTF. Vertex normals can
// point to the back; a hit that followed them would see an emitter shine on the side that light sampling leaves dark.
float3 sirius_front_normal(float3 ln, float3* verts, uint i0, uint i1, uint i2) {
    float3 face = cross(verts[i1] - verts[i0], verts[i2] - verts[i0]);
    return (dot(ln, face) < 0.0f) ? -ln : ln;
}

float3 sirius_xform_normal(GpuInstanceXform xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-30f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

// Gently bends shading normal toward view vector at grazing angles to prevent black grazing pixels.
float3 sirius_bend_grazing_normal(float3 N, float3 V) {
    float ndv = dot(N, V);
    if (ndv >= 0.05f) return N;
    float3 bent = N + V * (0.05f - ndv);
    float l2 = dot(bent, bent);
    return (l2 > 1e-12f) ? (bent * rsqrt(l2)) : N;
}

// Returns false when a secondary ray hits the backface of a single-sided surface (rejects cache leaks).
bool sirius_resolve_hit_normal(float3 raw_n, float3 ray_dir, uint mat_flags, out float3 out_n) {
    if (dot(raw_n, ray_dir) > 0.0f) {
        if ((mat_flags & MAT_FLAG_DOUBLE_SIDED) == 0u) {
            out_n = raw_n;
            return false;
        }
        out_n = -raw_n;
        return true;
    }
    out_n = raw_n;
    return true;
}

struct SiriusSurfaceHit {
    float3 albedo;
    float3 emissive;
    float  roughness;
    float  metallic;
    float  em_factor_lum;
    uint   mat_flags;
};

SiriusSurfaceHit sirius_load_secondary_surface(
    SiriusGlobalsGPU* scene, uint entity_id, uint material_id, float2 uv, float albedo_mip, float emissive_mip
) {
    SiriusSurfaceHit out_s;
    out_s.albedo        = float3(0.68f, 0.70f, 0.74f);
    out_s.emissive      = float3(0.0f, 0.0f, 0.0f);
    out_s.roughness     = 0.6f;
    out_s.metallic      = 0.0f;
    out_s.em_factor_lum = 0.0f;
    out_s.mat_flags     = 0u;

    SurfaceOverride ov = load_surface(scene, entity_id);
    float2 huv = uv * surface_uv_scale(ov);

    if (scene != nullptr && scene[0].bda_materials != 0ULL) {
        uint mcnt = max(scene[0].pad.x, 1u);
        uint midx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        GpuMaterial32 mat = ((GpuMaterial32*)scene[0].bda_materials)[midx];
        out_s.albedo        = mat.albedo;
        out_s.roughness     = mat.roughness;
        out_s.metallic      = mat.metallic;
        out_s.em_factor_lum = max(dot(mat.emissive, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f);
        out_s.emissive      = sample_emission(scene[0].bda_materials, midx, mat.emissive, ov, huv, emissive_mip);

        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(scene[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
        GpuMaterialTexInfo16 ti = tinfos[midx];
        out_s.mat_flags = ti.flags;
        if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
            float3 tex_alb = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                .SampleLevel(g_bindless_samplers[1], huv * ti.uv_scale, albedo_mip).rgb;
            out_s.albedo = resolve_albedo(out_s.albedo, tex_alb, ti.flags);
        }
    }
    apply_surface_color(ov, out_s.albedo, out_s.emissive);
    if (ov.active) {
        out_s.roughness = surface_roughness(ov, out_s.roughness);
        out_s.metallic  = saturate(ov.data.metallic);
        uint draw_flags = surface_draw_flags(scene, entity_id);
        if ((draw_flags & 1u) != 0u) {
            out_s.mat_flags = (out_s.mat_flags & 0xABu) | (draw_flags & ~1u);
        }
    }
    return out_s;
}

// Unified environment miss radiance (bound HDRI IBL -> physical sky -> studio indoor sky).
// Indirect/cache rays pass include_sun_disc=false because sun NEE already evaluates direct sunlight.
float3 sirius_eval_miss_radiance(
    float3 rd, float3 sun, float sun_scale, bool outdoor, uint sky_mode,
    SiriusGlobalsGPU* scene, bool include_sun_disc
) {
    uint64_t ext_bda = (scene != nullptr) ? scene[0].bda_radiance_staging : 0ULL;
    if (ext_bda != 0ULL) {
        FrameExt320* ext = (FrameExt320*)ext_bda;
        if (ext[0].pad.x < 4096u && ext[0].pad.y > 0u) {
            float mip = include_sun_disc ? 0.0f : min(2.0f, float(ext[0].pad.y - 1u));
            return g_bindless_textures[NonUniformResourceIndex(ext[0].pad.x)]
                .SampleLevel(g_bindless_samplers[1], equirect_uv_from_dir(rd), mip).rgb;
        }
    }
    if (outdoor || sky_mode != 0u) return eval_physical_sky(rd, sun, sky_mode, sun_scale, include_sun_disc);
    float up_t = saturate(rd.y * 0.5f + 0.5f);
    return include_sun_disc
        ? lerp(float3(0.015f, 0.020f, 0.028f), float3(0.28f, 0.25f, 0.22f), up_t)
        : lerp(float3(0.012f, 0.015f, 0.022f), float3(0.042f, 0.055f, 0.078f), up_t);
}

#endif // MALPHAS_SIRIUS_COMMON_SLANG
