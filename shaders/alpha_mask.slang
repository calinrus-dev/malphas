// Shared material addressing and mip-zero coverage for visibility and hardware rays.
[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

bool mask_solid(GpuMaterialTexInfo16 ti, float2 uv) {
    float alpha = 1.0f;
    if (coverage_has_texture(ti)) {
        alpha = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
            .SampleLevel(g_bindless_samplers[1], uv * ti.uv_scale, 0.0f).a;
    }
    return coverage_solid(ti.flags, alpha);
}

#ifdef USE_HW_RAY_QUERY
bool mask_candidate_solid(GpuInstanceMeta* meta, uint64_t meshes, SiriusGlobalsGPU* scene,
                          uint instance, uint primitive, float2 bary) {
    if (meta == nullptr) return true;
    GpuInstanceMeta m = meta[instance];
    GpuMaterialTexInfo16 ti = surface_coverage(scene, m.material_id, m.entity_id);
    if (!coverage_has_texture(ti) || meshes == 0ULL) return coverage_solid(ti.flags, 1.0f);
    uint mid = (m.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? m.mesh_asset_id : 0u;
    GpuMeshAsset mesh = ((GpuMeshAsset*)meshes)[mid];
    if (mesh.index_bda == 0ULL || primitive >= mesh.index_count / 3u) return coverage_solid(ti.flags, 1.0f);
    float2 uv = float2(0.0f);
    if (mesh.vertex_attr_bda != 0ULL) {
        uint* idx = (uint*)mesh.index_bda;
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        uint i = primitive * 3u;
        uv = attrs[idx[i]].uv * (1.0f - bary.x - bary.y)
           + attrs[idx[i + 1u]].uv * bary.x + attrs[idx[i + 2u]].uv * bary.y;
    }
    return mask_solid(ti, uv);
}

void commit_masked_hits<let flags : uint>(inout RayQuery<flags> q, GpuInstanceMeta* meta,
                                          uint64_t meshes, SiriusGlobalsGPU* scene) {
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE &&
            mask_candidate_solid(meta, meshes, scene, q.CandidateInstanceID(),
                                 q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) {
            q.CommitNonOpaqueTriangleHit();
        }
    }
}
#endif
