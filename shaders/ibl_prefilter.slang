// Sirius IBL: Equirectangular HDRI GGX Importance-Sampled Prefilter Compute Shader.
// Generates roughness mip chain (mip 0 = mirror copy, mips 1..5 = GGX split-sum prefilter).

static const float PI     = 3.14159265358979323846f;
static const float TWO_PI = 6.28318530717958647692f;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

[[vk::binding(4, 0)]]
[[vk::image_format("rgba16f")]]
RWTexture2D<float4> g_storage_images[];

struct IblPrefilterPush {
    uint  src_tex_slot;
    uint  dst_img_slot;
    uint  dst_w;
    uint  dst_h;
    float roughness;
    uint  sample_count;
    uint  src_w;
    uint  src_h;
};

[[vk::push_constant]]
ConstantBuffer<IblPrefilterPush> pc;

float radical_inverse_vdc(uint bits) {
    bits = (bits << 16u) | (bits >> 16u);
    bits = ((bits & 0x55555555u) << 1u) | ((bits & 0xAAAAAAAAu) >> 1u);
    bits = ((bits & 0x33333333u) << 2u) | ((bits & 0xCCCCCCCCu) >> 2u);
    bits = ((bits & 0x0F0F0F0Fu) << 4u) | ((bits & 0xF0F0F0F0u) >> 4u);
    bits = ((bits & 0x00FF00FFu) << 8u) | ((bits & 0xFF00FF00u) >> 8u);
    return float(bits) * 2.3283064365386963e-10f;
}

float2 hammersley(uint i, uint n) {
    return float2(float(i) / float(n), radical_inverse_vdc(i));
}

float3 equirect_uv_to_dir(float2 uv) {
    float phi   = (uv.x - 0.5f) * TWO_PI;
    float theta = uv.y * PI;
    float st    = sin(theta);
    return normalize(float3(cos(phi) * st, cos(theta), sin(phi) * st));
}

float2 dir_to_equirect_uv(float3 d) {
    float u = atan2(d.z, d.x) / TWO_PI + 0.5f;
    float v = acos(clamp(d.y, -1.0f, 1.0f)) / PI;
    return float2(u, v);
}

// Reflection of N about half vector i of the GGX lobe, in tangent space. It is the same for every texel.
float3 lobe_direction(uint i, uint n, float roughness) {
    float2 xi = hammersley(i, n);
    float a = max(roughness * roughness, 0.002f);
    float phi = TWO_PI * xi.x;
    float cos2 = saturate((1.0f - xi.y) / max(1.0f + (a * a - 1.0f) * xi.y, 1e-6f));
    float r = 2.0f * sqrt(cos2 * (1.0f - cos2));
    return float3(cos(phi) * r, sin(phi) * r, 2.0f * cos2 - 1.0f);
}

groupshared float3 g_lobe[64];

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_ibl_prefilter(uint3 tid : SV_DispatchThreadID, uint lane : SV_GroupIndex) {
    float2 uv = (float2(tid.xy) + 0.5f) / float2(float(pc.dst_w), float(pc.dst_h));
    if (pc.roughness <= 0.01f || pc.sample_count <= 1u) {
        if (tid.x >= pc.dst_w || tid.y >= pc.dst_h) return;
        float3 c = g_bindless_textures[NonUniformResourceIndex(pc.src_tex_slot)]
            .SampleLevel(g_bindless_samplers[1], uv, 0.0f).rgb;
        c = min(max(c, float3(0.0f, 0.0f, 0.0f)), float3(64.0f, 64.0f, 64.0f));
        g_storage_images[NonUniformResourceIndex(pc.dst_img_slot)][tid.xy] = float4(c, 1.0f);
        return;
    }

    uint n_samples = clamp(pc.sample_count, 8u, 64u);
    g_lobe[lane] = lobe_direction(lane, n_samples, pc.roughness);
    GroupMemoryBarrierWithGroupSync();
    if (tid.x >= pc.dst_w || tid.y >= pc.dst_h) return;

    float3 N = equirect_uv_to_dir(uv);
    float3 up = (abs(N.y) < 0.995f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);
    float3 acc = float3(0.0f, 0.0f, 0.0f);
    float  w_sum = 0.0f;
    for (uint i = 0u; i < n_samples; ++i) {
        float3 l = g_lobe[i];
        if (l.z > 0.0f) {
            float2 suv = dir_to_equirect_uv(T * l.x + B * l.y + N * l.z);
            float3 rad = g_bindless_textures[NonUniformResourceIndex(pc.src_tex_slot)]
                .SampleLevel(g_bindless_samplers[1], suv, 0.0f).rgb;
            rad = min(max(rad, float3(0.0f, 0.0f, 0.0f)), float3(32.0f, 32.0f, 32.0f));
            acc   += rad * l.z;
            w_sum += l.z;
        }
    }

    float3 prefiltered = (w_sum > 1e-5f) ? (acc / w_sum) : float3(0.0f, 0.0f, 0.0f);
    g_storage_images[NonUniformResourceIndex(pc.dst_img_slot)][tid.xy] = float4(prefiltered, 1.0f);
}
