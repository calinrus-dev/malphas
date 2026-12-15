// Single-pass Visibility Buffer shader (TBDR GMEM-friendly + 0.00ms Editor picking + Sirius RCPG).
// Output attachment: R32G32_UINT (x = entity_id, y = prim_id[23:0] | material_id[7:0] << 24) + D32_SFLOAT.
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

struct SiriusGlobalsGPU {
    uint64_t bda_dirty_aabbs;
    uint64_t bda_guide_readback;
    uint64_t bda_radiance_staging;
    uint64_t bda_reserved0;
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
        empty_o.entity_id = 0u;
        empty_o.material_id = 0u;
        return empty_o;
    }

    GpuInstanceXform xf = pc.bda_instances[inst_idx];
    uint mesh_id = (meta.mesh_asset_id < 64u) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mesh_id];
    float3* positions = (float3*)mesh.vertex_pos_bda;

    float3 local_p = positions[vertex_id];
    float3 rel_p = mul(xf.world_rel_cam, float4(local_p, 1.0));
    float4 clip = mul(pc.bda_camera->view_proj, float4(rel_p, 1.0));

    // Always-on-top depth mapping for 3D EDITOR_GIZMO handles (preserves inter-gizmo sorting)
    if ((meta.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u && clip.w > 1e-5f) {
        float ndc_z = saturate(clip.z / clip.w);
        clip.z = ndc_z * 0.002f * clip.w;
    }

    VSOut o;
    o.sv_pos = clip;
    o.entity_id = meta.entity_id;
    o.material_id = meta.material_id;
    return o;
}

[shader("fragment")]
[earlydepthstencil]
uint2 fs_main(VSOut input, uint prim_id : SV_PrimitiveID) : SV_Target0 {
    return uint2(input.entity_id, (prim_id & 0x00FFFFFFu) | ((input.material_id & 0xFFu) << 24u));
}

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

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

float3 entity_palette(uint entity_id) {
    uint idx = entity_id % 6u;
    if (idx == 1u) return float3(0.27f, 0.56f, 0.94f);
    if (idx == 2u) return float3(0.92f, 0.45f, 0.24f);
    if (idx == 3u) return float3(0.24f, 0.78f, 0.58f);
    if (idx == 4u) return float3(0.30f, 0.34f, 0.42f);
    if (idx == 5u) return float3(0.92f, 0.76f, 0.26f);
    return float3(0.55f, 0.60f, 0.68f);
}

float3 gizmo_axis_color(uint entity_id, uint material_id) {
    uint handle = entity_id & VIS_ENTITY_ID_MASK;
    uint axis = (material_id > 0u) ? (material_id & 3u) : (handle & 3u);
    if (axis == 1u) return float3(0.95f, 0.26f, 0.26f); // X axis
    if (axis == 2u) return float3(0.22f, 0.86f, 0.42f); // Y axis
    if (axis == 3u) return float3(0.26f, 0.56f, 0.98f); // Z axis
    return float3(0.98f, 0.82f, 0.22f);                 // Uniform / center handle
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
    return float3(
        float(p & 0x1FFu),
        float((p >> 9u) & 0x1FFu),
        float((p >> 18u) & 0x1FFu)
    ) * scale;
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
    float2 sgn = float2((d.x >= 0.0f) ? u : -u, (d.y >= 0.0f) ? v : -v);
    return saturate(sgn * 0.5f + 0.5f);
}

int floor_i32_18b_vis(float x) {
    float cx = clamp(x, -131072.0f, 131071.0f);
    return clamp(int(floor(cx)), -131072, 131071);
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
    uint64_t cb = uint64_t(cascade & 7u);
    return (ux << 46u) | (uy << 28u) | (uz << 10u) | (cb << 7u) | (nb << 1u) | 1ULL;
}

uint2 sirius_hash_bucket_pair_vis(uint64_t key, uint bucket_mask) {
    uint64_t h = key;
    h ^= h >> 33u;
    h *= 0xFF51AFD7ED558CCDULL;
    h ^= h >> 33u;
    h *= 0xC4CEB9FE1A85EC53ULL;
    h ^= h >> 33u;
    uint b0 = uint(h & 0xFFFFFFFFULL) & bucket_mask;
    uint b1 = uint(h >> 32u) & bucket_mask;
    if (b1 == b0 && bucket_mask != 0u) {
        b1 = (b0 + 1u) & bucket_mask;
    }
    return uint2(b0, b1);
}

uint select_sirius_cascade_vis(float3 pos, float3 origin, float base_cell_size, uint cascade_count) {
    float d = length(pos - origin);
    float r = max(base_cell_size, 0.1f) * 32.0f;
    uint c = 0u;
    uint max_c = min(max(cascade_count, 1u), 8u) - 1u;
    [unroll]
    for (uint k = 0u; k < 7u; ++k) {
        if (c < max_c && d > r) {
            c += 1u;
            r *= 2.0f;
        }
    }
    return c;
}

bool probe_bucket_pair_vis(
    LightGuideBucketVis* table,
    uint bucket_mask,
    uint64_t key,
    out LightGuideCellVis out_cell
) {
    out_cell = (LightGuideCellVis)0;
    if ((key & 1ULL) == 0ULL) return false;
    uint2 bp = sirius_hash_bucket_pair_vis(key, bucket_mask);

    LightGuideBucketVis b0 = table[bp.x];
    [unroll]
    for (uint i = 0u; i < 4u; ++i) {
        if (b0.slots[i].key == key) {
            out_cell = b0.slots[i];
            return true;
        }
    }
    if (bp.y != bp.x) {
        LightGuideBucketVis b1 = table[bp.y];
        [unroll]
        for (uint i = 0u; i < 4u; ++i) {
            if (b1.slots[i].key == key) {
                out_cell = b1.slots[i];
                return true;
            }
        }
    }
    return false;
}

// Canonical wave-coalesced 2-choice Sirius lookup (peels up to 4 unique keys/wave)
bool lookup_light_guide_cell(
    LightGuideBucketVis* table,
    uint bucket_mask,
    uint64_t key,
    out LightGuideCellVis out_cell
) {
    out_cell = (LightGuideCellVis)0;
    if (table == nullptr || (key & 1ULL) == 0ULL) return false;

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

                if (is_match) {
                    out_cell = bcast;
                    matched = bhit;
                    done = true;
                }
            }
        }
    }

    if (!done) {
        matched = probe_bucket_pair_vis(table, bucket_mask, key, out_cell);
    }
    return matched && ((out_cell.count_and_age & 0xFFFFu) >= 16u);
}

uint guide_bin_u8(LightGuideCellVis cell, uint row, uint col) {
    return (cell.bins_packed_rows[row] >> (col * 8u)) & 0xFFu;
}

float eval_guide_lobe_norm(LightGuideCellVis cell, float3 dir) {
    float2 uv = clarberg_encode_vis(dir);
    uint col = min(uint(uv.x * 4.0f), 3u);
    uint row = min(uint(uv.y * 4.0f), 3u);
    uint w = guide_bin_u8(cell, row, col);
    return float(w) * (1.0f / 255.0f);
}

float3 heatmap_sirius(float t) {
    float3 a = float3(0.08f, 0.14f, 0.38f);
    float3 b = float3(0.10f, 0.72f, 0.76f);
    float3 c = float3(0.98f, 0.82f, 0.18f);
    return (t < 0.5f) ? lerp(a, b, t * 2.0f) : lerp(b, c, (t - 0.5f) * 2.0f);
}

float3 transform_face_normal_vis(GpuInstanceXform xf, uint face) {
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

bool resolve_instance_xform(uint entity_id, out GpuInstanceXform out_xf) {
    out_xf = (GpuInstanceXform)0;
    if (pc.bda_instances == nullptr || pc.bda_inst_meta == nullptr) return false;
    uint raw_id = entity_id & VIS_ENTITY_ID_MASK;
    uint guess = ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u)
        ? raw_id
        : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (guess < 65536u) {
        GpuInstanceMeta m = pc.bda_inst_meta[guess];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_xf = pc.bda_instances[guess];
            return true;
        }
    }
    uint scan_max = 64u;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].active_instance_count > 0u) {
        scan_max = min(pc.bda_sirius_globals[0].active_instance_count, 64u);
    }
    for (uint i = 0u; i < scan_max; ++i) {
        GpuInstanceMeta m = pc.bda_inst_meta[i];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_xf = pc.bda_instances[i];
            return true;
        }
    }
    return false;
}

bool is_selection_edge(int2 px, uint entity_id) {
    uint n_l = g_vis_buffer.Load(int3(max(px.x - 2, 0), px.y, 0)).x;
    uint n_r = g_vis_buffer.Load(int3(min(px.x + 2, int(pc.fb_width) - 1), px.y, 0)).x;
    uint n_u = g_vis_buffer.Load(int3(px.x, max(px.y - 2, 0), 0)).x;
    uint n_d = g_vis_buffer.Load(int3(px.x, min(px.y + 2, int(pc.fb_height) - 1), 0)).x;
    return (n_l != entity_id) || (n_r != entity_id) || (n_u != entity_id) || (n_d != entity_id);
}

[shader("fragment")]
float4 fs_resolve(ResolveVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    int2 px = int2(frag_coord.xy);
    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    uint entity_id = vis.x;
    uint prim_id = vis.y & 0x00FFFFFFu;
    uint material_id = (vis.y >> 24u) & 0xFFu;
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
        ? pc.bda_sirius_globals[0].base_cell_size : 0.5f;
    float3 sirius_origin = has_g ? pc.bda_sirius_globals[0].origin : float3(0.0f, 0.0f, 0.0f);
    uint cascade_cnt = (has_g && pc.bda_sirius_globals[0].cascade_count > 0u)
        ? pc.bda_sirius_globals[0].cascade_count : 4u;

    // Live 4x4 Clarberg Sirius Light Guide octahedral cell inspector inset (bottom-left of viewport)
    if (show_guides_overlay != 0u && pc.bda_light_guides != 0ULL && vp_bottom_y > 120u) {
        int gx0 = int(vp_origin_x) + 14;
        int gy0 = int(vp_bottom_y) - 110;
        int gsize = 96;
        if (px.x >= gx0 && px.x < gx0 + gsize && px.y >= gy0 && px.y < gy0 + gsize) {
            uint rel_x = uint(px.x - gx0);
            uint rel_y = uint(px.y - gy0);
            if (rel_x < 2u || rel_y < 2u || rel_x >= uint(gsize - 2) || rel_y >= uint(gsize - 2)) {
                return float4(0.23f, 0.51f, 0.96f, 1.0f);
            }
            uint cell_col = min((rel_x * 4u) / uint(gsize), 3u);
            uint cell_row = min((rel_y * 4u) / uint(gsize), 3u);
            uint local_x = (rel_x * 4u) % uint(gsize);
            uint local_y = (rel_y * 4u) % uint(gsize);
            if (local_x < 4u || local_y < 4u) {
                return float4(0.08f, 0.10f, 0.14f, 1.0f);
            }
            LightGuideBucketVis* table = (LightGuideBucketVis*)pc.bda_light_guides;
            uint inspect_eid = (selected_id != 0u && (selected_id & VIS_ENTITY_EDITOR_GIZMO_BIT) == 0u)
                ? selected_id : 1u;
            GpuInstanceXform sel_xf;
            float3 sel_pos = float3(0.0f, 0.5f, 0.0f);
            float3 sel_n = float3(0.0f, 1.0f, 0.0f);
            if (resolve_instance_xform(inspect_eid, sel_xf)) {
                sel_pos = float3(sel_xf.world_rel_cam[0][3], sel_xf.world_rel_cam[1][3], sel_xf.world_rel_cam[2][3]);
                sel_n = transform_face_normal_vis(sel_xf, 4u);
            }
            uint sc = select_sirius_cascade_vis(sel_pos, sirius_origin, base_cell, cascade_cnt);
            uint64_t skey = make_spatial_guide_key_vis(sel_pos, sel_n, base_cell * float(1u << sc), sc);
            LightGuideCellVis icell;
            float w_norm = 0.05f;
            if (probe_bucket_pair_vis(table, pc.light_guide_bucket_mask, skey, icell)) {
                w_norm = float(guide_bin_u8(icell, cell_row, cell_col)) * (1.0f / 255.0f);
            }
            return float4(heatmap_sirius(w_norm), 1.0f);
        }
    }

    float2 uv = frag_coord.xy / max(float2(float(pc.fb_width), float(pc.fb_height)), float2(1.0f, 1.0f));
    if (entity_id == 0u) {
        float3 top_col = float3(0.06f, 0.08f, 0.11f);
        float3 bot_col = float3(0.11f, 0.13f, 0.18f);
        float3 bg = lerp(top_col, bot_col, uv.y);
        float2 g = abs(frac(frag_coord.xy * (1.0f / 32.0f)) - 0.5f);
        float grid = (min(g.x, g.y) < 0.025f) ? 0.035f : 0.0f;
        return float4(bg + grid, 1.0f);
    }

    // Partition bit 30: EDITOR_GIZMO handles render with crisp unlit axis tint & highlight
    if ((entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
        float3 gcol = gizmo_axis_color(entity_id, material_id);
        bool active_gizmo = (selected_id != 0u && entity_id == selected_id)
            || ((entity_id & 0x100u) != 0u);
        if (active_gizmo) {
            bool edge = is_selection_edge(px, entity_id);
            gcol = edge ? float3(1.0f, 0.96f, 0.72f) : lerp(gcol, float3(1.0f, 0.96f, 0.85f), 0.30f);
        }
        return float4(saturate(gcol), 1.0f);
    }

    uint face = (prim_id >> 1u) % 6u;
    float3 n = float3(0.0f, 1.0f, 0.0f);
    if (face == 0u) n = float3(0.0f, 0.0f, 1.0f);
    else if (face == 1u) n = float3(0.0f, 0.0f, -1.0f);
    else if (face == 2u) n = float3(1.0f, 0.0f, 0.0f);
    else if (face == 3u) n = float3(-1.0f, 0.0f, 0.0f);
    else if (face == 4u) n = float3(0.0f, 1.0f, 0.0f);
    else n = float3(0.0f, -1.0f, 0.0f);

    GpuInstanceXform inst_xf;
    float3 probe_pos = float3(0.0f, 0.5f, 0.0f);
    if (resolve_instance_xform(entity_id, inst_xf)) {
        probe_pos = float3(inst_xf.world_rel_cam[0][3], inst_xf.world_rel_cam[1][3], inst_xf.world_rel_cam[2][3]);
        n = transform_face_normal_vis(inst_xf, face);
    }

    float3 sun = normalize(pc.sun_dir);
    float ndl = max(dot(n, sun), 0.0f);
    float hemi = 0.24f + 0.14f * (n.y * 0.5f + 0.5f);
    float3 base = entity_palette(material_id);
    float3 col = base * (hemi + 0.72f * ndl);

    // Canonical Sirius RCPG fused 32-byte World Cache + Light Guide wave-coalesced lookup
    if (pc.sirius_guiding_enabled != 0u && pc.bda_light_guides != 0ULL) {
        LightGuideBucketVis* table = (LightGuideBucketVis*)pc.bda_light_guides;
        uint cascade = select_sirius_cascade_vis(probe_pos, sirius_origin, base_cell, cascade_cnt);
        uint64_t gkey = make_spatial_guide_key_vis(probe_pos, n, base_cell * float(1u << cascade), cascade);
        LightGuideCellVis cell;
        if (lookup_light_guide_cell(table, pc.light_guide_bucket_mask, gkey, cell)) {
            float3 cached_rad = unpack_rgb9e5_vis(cell.radiance_rgb9e5);
            float lobe = eval_guide_lobe_norm(cell, n);
            col += base * cached_rad * (0.28f + 0.42f * lobe);
            if (show_guides_overlay != 0u) {
                col = lerp(col, heatmap_sirius(lobe), 0.48f);
            }
        }
    }

    if (selected_id != 0u && entity_id == selected_id) {
        bool edge = is_selection_edge(px, entity_id);
        col = edge ? float3(0.98f, 0.74f, 0.22f) : lerp(col, float3(1.0f, 0.94f, 0.78f), 0.10f);
    }

    return float4(saturate(col), 1.0f);
}
