// Placement of World Cache probes: on visible surfaces, on the surfaces their bounces reach, and on instance bounds.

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
        out_n = sirius_xform_normal(xf, ln);
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float fl2 = dot(fn, fn);
        out_n = (fl2 > 1e-30f) ? (fn * rsqrt(fl2)) : float3(0.0f, 1.0f, 0.0f);
    }
    return true;
}

static const uint SCREEN_PROBES = 64u * 36u;

// The surface behind a pixel of one tile of a 64x36 grid over the viewport. `turn` chooses the pixel.
bool screen_probe(
    uint tile, uint turn, uint inst_cap, SiriusGlobalsGPU g, bool has_g,
    out uint inst_idx, out uint entity_id, out float3 p, out float3 n
) {
    inst_idx = 0u; entity_id = 0u; p = float3(0.0f, 0.0f, 0.0f); n = float3(0.0f, 1.0f, 0.0f);
    uint col = tile % 64u;
    uint row = tile / 64u;
    uint vp_x = has_g ? (g.pad.y & 0xFFFFu) : 0u;
    uint vp_y = has_g ? ((g.pad.y >> 16u) & 0xFFFFu) : 0u;
    uint vp_w = (has_g && (g.pad.z & 0xFFFFu) > 0u) ? (g.pad.z & 0xFFFFu) : spc.fb_width;
    uint vp_h = (has_g && ((g.pad.z >> 16u) & 0xFFFFu) > 0u) ? ((g.pad.z >> 16u) & 0xFFFFu) : spc.fb_height;
    if (vp_w == 0u || vp_h == 0u) return false;
    float f_idx = float(turn & 4095u);
    float jx = frac(0.5f + f_idx * 0.754877666f + float(row) * 0.318309886f);
    float jy = frac(0.5f + f_idx * 0.569840291f + float(col) * 0.618033989f);
    float2 uv_tile = float2((float(col) + jx) * (1.0f / 64.0f), (float(row) + jy) * (1.0f / 36.0f));
    int2 px = int2(int(vp_x) + clamp(int(uv_tile.x * float(vp_w)), 0, int(vp_w) - 1),
                   int(vp_y) + clamp(int(uv_tile.y * float(vp_h)), 0, int(vp_h) - 1));
    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    entity_id = vis.x;
    if (entity_id == 0u || (entity_id & (VIS_ENTITY_EDITOR_GIZMO_BIT | VIS_ENTITY_GPU_SWARM_BIT)) != 0u ||
        !visibility_slot(spc.bda_sirius_globals, spc.bda_inst_meta, entity_id, inst_idx) || inst_idx >= inst_cap) {
        return false;
    }
    float2 ndc_p = ((float2(px) + 0.5f - float2(float(vp_x), float(vp_y))) / float2(float(vp_w), float(vp_h))) * 2.0f - 1.0f;
    return reconstruct_vis_probe(inst_idx, vis.y & 0x003FFFFFu, ndc_p, p, n);
}

// The editor shows the cells of the selected object, or of the first instance.
bool shown_in_editor(uint entity_id, uint inst_idx) {
    uint selected = (spc.bda_sirius_globals != nullptr) ? spc.bda_sirius_globals[0].selected_entity_id : 0u;
    return (selected != 0u) ? (entity_id == selected) : (inst_idx == 0u);
}

// Whether to put a probe in the middle of each side of the box of an instance. Those points lie on a built-in shape,
// whose box is the unit cube, and far from most imported meshes.
bool probe_box_sides(uint inst_idx) {
    if (spc.bda_inst_meta == nullptr || spc.bda_mesh_assets == 0ULL) return true;
    uint mid = spc.bda_inst_meta[inst_idx].mesh_asset_id;
    if (mid >= 2048u || shown_in_editor(spc.bda_inst_meta[inst_idx].entity_id, inst_idx)) return true;
    uint64_t box = ((SiriusMeshAssetGPU*)spc.bda_mesh_assets)[mid].meshlet_bounds_bda;
    if (box == 0ULL) return true;
    SiriusMeshBounds32 b = ((SiriusMeshBounds32*)box)[0];
    return all(abs(b.min_p + 0.5f) < 0.01f) && all(abs(b.max_p - 0.5f) < 0.01f);
}

// Moves a probe from a visible point to where a cosine-distributed bounce from it lands. ReSTIR and the cache look
// cells up at such hits, so within a cell the probes that fill it follow the density of the lookups that read it.
// A bounce that leaves the scene, or meets the back of a single-sided surface, leaves the probe where it was.
void bounce_probe(uint inst_cap, inout uint inst_idx, inout float3 p, inout float3 n, inout uint rng) {
    float3 rd = sample_cosine_hemisphere(n, sirius_rand01(rng), sirius_rand01(rng));
    uint hit_inst, hit_mat;
    float3 hit_p, hit_n, uv_lod;
    if (!trace_scene_ray(p + n * 0.032f, rd, inst_idx, inst_cap, hit_inst, hit_p, hit_n, hit_mat, uv_lod)) return;
    SiriusSurfaceHit hit = sirius_load_secondary_surface(
        spc.bda_sirius_globals, spc.bda_inst_meta[hit_inst].entity_id, hit_mat, uv_lod.xy, max(uv_lod.z, 2.0f), uv_lod.z
    );
    float3 front_n;
    if (!sirius_resolve_hit_normal(hit_n, rd, hit.mat_flags, front_n)) return;
    inst_idx = hit_inst;
    p = hit_p;
    n = front_n;
}
