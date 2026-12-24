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
