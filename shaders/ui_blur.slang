// Real-time 13-tap Dual-Kawase Gaussian disk blur for frosted-glass UI overlays.
// Reads the 1/4-res downsampled 3D viewport via global bindless texture table
// and writes a smooth blurred backdrop into a bindless RGBA8 storage image.

[[vk::binding(2, 0)]]
Texture2D<float4> g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[];

[[vk::binding(4, 0)]]
[[vk::image_format("rgba8")]]
RWTexture2D<float4> g_bindless_storage_images[];

struct UiBlurPush {
    uint  src_slot;
    uint  dst_slot;
    uint  width;
    uint  height;
    float radius_px;
    uint  pad0;
};

[[vk::push_constant]]
ConstantBuffer<UiBlurPush> pc;

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_ui_backdrop_blur(uint3 gid : SV_DispatchThreadID) {
    if (gid.x >= pc.width || gid.y >= pc.height) {
        return;
    }

    float2 inv_sz = 1.0f / float2(float(pc.width), float(pc.height));
    float2 uv = (float2(gid.xy) + 0.5f) * inv_sz;
    float2 r1 = inv_sz * pc.radius_px;
    float2 r2 = inv_sz * (pc.radius_px * 2.1f);
    SamplerState lin = g_bindless_samplers[0]; // LINEAR_CLAMP

    float4 sum = g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv, 0.0f) * 4.0f;
    // Inner diagonal ring (4 taps, weight 2 each)
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2(-r1.x, -r1.y), 0.0f) * 2.0f;
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2( r1.x, -r1.y), 0.0f) * 2.0f;
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2(-r1.x,  r1.y), 0.0f) * 2.0f;
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2( r1.x,  r1.y), 0.0f) * 2.0f;
    // Outer 8-point Kawase ring (4 cardinals weight 1.5 + 4 diagonals weight 1.0)
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2( 0.0f, -r2.y), 0.0f) * 1.5f;
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2( 0.0f,  r2.y), 0.0f) * 1.5f;
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2(-r2.x,  0.0f), 0.0f) * 1.5f;
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2( r2.x,  0.0f), 0.0f) * 1.5f;
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2(-r2.x, -r2.y), 0.0f);
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2( r2.x, -r2.y), 0.0f);
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2(-r2.x,  r2.y), 0.0f);
    sum += g_bindless_textures[NonUniformResourceIndex(pc.src_slot)].SampleLevel(lin, uv + float2( r2.x,  r2.y), 0.0f);

    g_bindless_storage_images[NonUniformResourceIndex(pc.dst_slot)][gid.xy] = float4(sum.rgb * (1.0f / 22.0f), 1.0f);
}
