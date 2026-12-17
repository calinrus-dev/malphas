// Material values and texture metadata retain their strides. The final table holds emission slots.
uint emission_slot(uint64_t materials, uint index) {
    return ((uint*)(materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 48ULL))[index];
}

float3 sample_emission(uint64_t materials, uint index, float3 factor, float2 uv, float level) {
    if (!any(factor > 0.0f)) return factor;
    uint slot = emission_slot(materials, index);
    if (slot >= 4096u) return factor;
    return factor * g_bindless_textures[NonUniformResourceIndex(slot)]
        .SampleLevel(g_bindless_samplers[1], uv, level).rgb;
}
