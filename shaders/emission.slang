// Match MALPHAS_TEX_SLOT_RAW. The maps of an imported .glb are raw, so the values of an entity multiply them.
static const uint TEX_SLOT_RAW = 0x80000000u;

// Material values and texture metadata retain their strides. The final table holds emission slots.
uint emission_slot(uint64_t materials, uint index) {
    return ((uint*)(materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 48ULL))[index];
}

// `factor` is the emission of the pool material. A raw map scales that of the entity, which apply_surface adds later.
float3 sample_emission(uint64_t materials, uint index, float3 factor, inout SurfaceOverride surface, float2 uv, float level) {
    bool entity_emits = surface.active && any(surface.data.emissive * surface.data.emissive_strength > 0.0f);
    if (!any(factor > 0.0f) && !entity_emits) return factor;
    uint slot = emission_slot(materials, index);
    if ((slot & ~TEX_SLOT_RAW) >= 4096u) return factor;
    float3 map = g_bindless_textures[NonUniformResourceIndex(slot & ~TEX_SLOT_RAW)]
        .SampleLevel(g_bindless_samplers[1], uv, level).rgb;
    if ((slot & TEX_SLOT_RAW) != 0u) surface.data.emissive *= map;
    return factor * map;
}

// Makes apply_surface scale a raw roughness (x) and metallic (y) map, where it would replace the map of a pack.
void scale_surface(uint slot, float2 map, inout SurfaceOverride surface) {
    if ((slot & TEX_SLOT_RAW) == 0u) return;
    surface.data.roughness *= map.x;
    surface.data.metallic *= map.y;
}
