// Stolas owns all ordinary primitives. The editor adds one read-only material sample.
#include "../deps/stolas/shaders/ui_sdf.slang"
#include "scene_common.slang"
#include "emission.slang"

float3 display_rgb(float3 c) {
    c = saturate(c);
    return lerp(12.92f * c, 1.055f * pow(c, 1.0f / 2.4f) - 0.055f, step(0.0031308f, c));
}

float3 studio(float3 n, GpuMaterial32 m, float coat, float ao) {
    float3 l = normalize(float3(-0.57f, 0.76f, 0.63f));
    float3 r = reflect(float3(0, 0, -1), n);
    float3 h = normalize(l + float3(0, 0, 1));
    float nl = saturate(dot(n, l));
    float nh = saturate(dot(n, h));
    float a = max(m.roughness * m.roughness, 0.018f);
    float a2 = a * a;
    float d = nh * nh * (a2 - 1.0f) + 1.0f;
    float3 f0 = lerp(float3(0.04f), m.albedo, m.metallic);
    float3 fresnel = f0 + (1.0f - f0) * pow(1.0f - saturate(n.z), 5.0f);
    float3 fill = lerp(float3(0.07f, 0.06f, 0.08f), float3(0.44f, 0.53f, 0.65f), n.y * 0.5f + 0.5f);
    float horizon = smoothstep(-0.15f - a, 0.08f + a, r.y);
    float3 room = lerp(float3(0.085f), float3(0.82f, 0.88f, 1.0f), horizon);
    float strip = smoothstep(0.87f - 0.38f * a, 1.0f, dot(r, normalize(float3(1, 0.4f, -0.5f))));
    room += strip * float3(2.4f, 3.1f, 4.0f) * (1.0f - a);
    float3 diffuse = m.albedo * (1.0f - m.metallic) * (nl * 1.22f + fill * ao);
    float3 spec = f0 * (0.27f * nl * a2 / (d * d)) + fresnel * room;
    return diffuse + spec + coat * (0.9f * pow(nh, 170.0f) + 0.12f * strip) + m.emissive;
}

[shader("fragment")]
float4 fs_workbench(UIVSOut input) : SV_Target0 {
    UIPrimitiveGPU p = bda_ui_primitives[input.prim_idx];
    if (((p.style_packed >> 16u) & 255u) != 128u) return fs_ui(input);
    float2 px = input.screen_px;
    if (any(px < p.clip_rect.xy) || any(px >= p.clip_rect.zw)) discard;
    float2 size = max(p.rect.zw - p.rect.xy, 1.0f);
    float2 uv = (px - p.rect.xy) / size;
    if (any(uv < 0.0f) || any(uv >= 1.0f)) discard;
    // The host allocates UI_FRAME_HEADER_BYTES before the first Stolas primitive.
    uint64_t addr = ((uint64_t*)(uint64_t(bda_ui_primitives) - 64ULL))[0];
    if (addr == 0ULL) discard;
    SiriusGlobalsGPU* scene = (SiriusGlobalsGPU*)addr;
    uint64_t materials = scene[0].bda_materials;
    if (materials == 0ULL) discard;
    uint id = p.glyph_or_tex_id;
    uint handle = p.bg_rgba8;
    uint mode = p.fg_rgba8;
    uint index = (max(1u, handle) - 1u) % max(1u, scene[0].pad.x);
    GpuMaterial32 mat = ((GpuMaterial32*)materials)[index];
    SurfaceOverride surface = load_surface(scene, id);
    GpuMaterialTexInfo16 ti = surface_coverage(scene, handle, id);
    float2 v = (uv - 0.5f) * float2(2.0f, -2.0f);
    float rr = dot(v, v);
    float3 normal = float3(v, sqrt(saturate(1.0f - rr)));
    float2 st = uv;
    if (mode == 0u) {
        if (rr >= 1.0f) discard;
        st = float2(atan2(normal.x, normal.z) / (2.0f * PI), -asin(normal.y) / PI) + 0.5f;
    }
    float2 tex_uv = st * ti.uv_scale;
    float alpha = 1.0f;
    if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
        float4 texel = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
            .Sample(g_bindless_samplers[1], tex_uv);
        mat.albedo = resolve_albedo(mat.albedo, texel.rgb, ti.flags);
        alpha = texel.a;
    }
    float3 tangent_n = float3(0, 0, 1);
    if ((ti.flags & 2u) != 0u && (ti.nrm_arm_slot & ~TEX_SLOT_RAW) < 4096u) {
        float4 packed = g_bindless_textures[NonUniformResourceIndex(ti.nrm_arm_slot & ~TEX_SLOT_RAW)]
            .Sample(g_bindless_samplers[1], tex_uv);
        float2 xy = packed.xy * 2.0f - 1.0f;
        tangent_n = normalize(float3(xy, sqrt(max(1.0f - dot(xy, xy), 0.01f))));
        mat.roughness = clamp(packed.b, 0.04f, 0.98f);
        mat.metallic = saturate(packed.a);
        scale_surface(ti.nrm_arm_slot, packed.ba, surface);
    }
    if (mode == 2u) return float4(tangent_n * 0.5f + 0.5f, 1.0f);
    mat.emissive = sample_emission(materials, index, mat.emissive, surface, st * surface_uv_scale(surface), 0.0f);
    apply_surface(surface, mat);
    if (mode == 3u) return float4(mat.roughness.xxx, 1.0f);
    if (mode == 1u) return float4(display_rgb(mat.albedo), 1.0f);
    float3 t = normalize(float3(normal.z, 0, -normal.x));
    float3 n = normalize(t * tangent_n.x + cross(t, normal) * tangent_n.y + normal * tangent_n.z);
    float coat = 0.0f, ao = 1.0f;
    if (surface.active) {
        coat = surface.data.clearcoat;
        ao -= surface.data.ao_strength * 0.45f * saturate(-normal.y);
    }
    float3 lit = studio(n, mat, coat, ao);
    float3 col = display_rgb(lit / (1.0f + lit));
    float coverage = mask_passes(ti.flags, alpha) ? forward_coverage(ti.flags, alpha) : 0.0f;
    coverage *= 1.0f - forward_transmission(ti.flags) * 0.8f * saturate(n.z);
    return float4(col, saturate((1.0f - sqrt(rr)) * size.y * 0.5f) * coverage);
}
