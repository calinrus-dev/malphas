// Straight-alpha coverage and optional screen-space transmission over the opaque depth buffer.

#include "scene_common.slang"
#include "tangent_frame.slang"

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];
#include "emission.slang"
#include "half_res_lighting.slang"

struct AlphaVSOut {
    float4 sv_pos  : SV_Position;
    float3 world_p : TEXCOORD0;
    float3 world_n : TEXCOORD1;
    float2 uv      : TEXCOORD2;
    nointerpolation uint mat_id : TEXCOORD3;
    nointerpolation uint entity_id : TEXCOORD4;
};

[shader("vertex")]
AlphaVSOut vs_forward_alpha(uint vid : SV_VertexID, uint inst_id : SV_StartInstanceLocation) {
    AlphaVSOut o;
    o.sv_pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.world_p = float3(0.0f, 0.0f, 0.0f);
    o.world_n = float3(0.0f, 1.0f, 0.0f);
    o.uv = float2(0.0f, 0.0f);
    o.mat_id = 0u;
    o.entity_id = 0u;
    if (pc.bda_instances == nullptr || pc.bda_inst_meta == nullptr ||
        pc.bda_mesh_assets == nullptr || pc.bda_camera == nullptr) return o;

    GpuInstanceXform xf = pc.bda_instances[inst_id];
    GpuInstanceMeta  mt = pc.bda_inst_meta[inst_id];
    uint mid = (mt.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? mt.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mid];
    if (mesh.vertex_pos_bda == 0ULL) return o;

    float3 lp = ((float3*)mesh.vertex_pos_bda)[vid];
    float3 wp = mul(xf.world_rel_cam, float4(lp, 1.0f));
    o.sv_pos  = mul(pc.bda_camera->view_proj, float4(wp, 1.0f));
    o.world_p = wp;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32 a = ((GpuVertexAttr32*)mesh.vertex_attr_bda)[vid];
        float hand;
        o.world_n = frame_normal(xf.world_rel_cam, a.normal, hand);
        o.uv = a.uv;
    }
    o.entity_id = mt.entity_id;
    o.mat_id = (mt.material_id > 0u) ? mt.material_id : (mt.entity_id & VIS_ENTITY_ID_MASK);
    return o;
}

[shader("fragment")]
float4 fs_forward_alpha(AlphaVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    float3 N = normalize(input.world_n);
    float3 cam_pos = (pc.bda_camera != nullptr) ? pc.bda_camera->cam_local_m : float3(0.0f, 2.0f, 5.0f);
    float3 V = normalize(cam_pos - input.world_p);
    if (dot(N, V) < 0.0f) N = -N;
    float3 R = reflect(-V, N);
    float3 sun = normalize(pc.sun_dir);
    float sun_scale = load_light_environment(uint64_t(pc.bda_camera)).sun_intensity;

    // Load before the discard: llvmpipe still runs later loads with every lane killed, and a pointer read there is garbage.
    uint64_t ext_bda = (pc.bda_sirius_globals != nullptr) ? pc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;

    float3 albedo = float3(0.85f, 0.92f, 0.96f);
    float  rough  = 0.08f;
    float  alpha  = 1.0f;
    float  transmission = 0.0f;
    float3 emission = float3(0.0f);
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (input.mat_id > 0u) ? ((input.mat_id - 1u) % mcnt) : 0u;
        GpuMaterial32 mat = ((GpuMaterial32*)pc.bda_sirius_globals[0].bda_materials)[midx];
        SurfaceOverride surface = load_surface(pc.bda_sirius_globals, input.entity_id);
        emission = mat.emissive;
        uint slot = emission_slot(pc.bda_sirius_globals[0].bda_materials, midx);
        if ((slot & ~TEX_SLOT_RAW) < 4096u) {
            float3 map = g_bindless_textures[NonUniformResourceIndex(slot & ~TEX_SLOT_RAW)]
                .Sample(g_bindless_samplers[1], input.uv * surface_uv_scale(surface)).rgb;
            emission *= map;
            if ((slot & TEX_SLOT_RAW) != 0u) surface.data.emissive *= map;
        }
        albedo = mat.albedo;
        rough  = clamp(mat.roughness, 0.04f, 0.90f);
        GpuMaterialTexInfo16 ti = mask_material(pc.bda_sirius_globals, input.mat_id);
        if (surface.active) {
            ti.uv_scale *= surface_uv_scale(surface);
            uint draw_flags = surface_draw_words(pc.bda_sirius_globals)[input.entity_id * 6u];
            if ((draw_flags & 1u) != 0u) ti.flags = (ti.flags & 0xABu) | (draw_flags & ~1u);
        }
        float texel_alpha = 1.0f;
        if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
            float4 s = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                .Sample(g_bindless_samplers[1], input.uv * ti.uv_scale);
            albedo = resolve_albedo(albedo, s.rgb, ti.flags);
            texel_alpha = s.a;
            if ((ti.flags & MAT_FLAG_ALPHA_MASK) != 0u) {
                texel_alpha = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                    .SampleLevel(g_bindless_samplers[1], input.uv * ti.uv_scale, 0.0f).a;
            }
        }
        apply_surface_color(surface, albedo, emission);
        rough = surface_roughness(surface, rough);
        if (!coverage_solid(ti.flags, texel_alpha)) discard;
        alpha = forward_coverage(ti.flags, texel_alpha);
        transmission = forward_transmission(ti.flags);
    }

    float ndv = max(dot(N, V), 0.02f);
    float fresnel = 0.04f + 0.96f * pow(1.0f - ndv, 5.0f);
    float3 H = normalize(V + sun);
    float ndh = max(dot(N, H), 0.0f);
    float a2 = max(rough * rough, 0.002f);
    a2 *= a2;
    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float spec = (a2 / max(PI * d_den * d_den, 1e-5f)) * fresnel * max(dot(N, sun), 0.0f);

    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool has_ibl = (ext_bda != 0ULL && ext[0].pad.x < 4096u && ext[0].pad.y > 0u);
    float3 env = has_ibl
        ? g_bindless_textures[NonUniformResourceIndex(ext[0].pad.x)]
              .SampleLevel(g_bindless_samplers[1], equirect_uv_from_dir(R), rough * float(ext[0].pad.y - 1u)).rgb
        : eval_physical_sky(R, sun, 1u, sun_scale, false);

    // Take the light of the opaque surface behind: exact for a decal, close for a pane near a wall.
    float3 ambient = 0.22f;
    float  sun_vis = 1.0f;
    if (ext_bda != 0ULL) {
        SiriusGlobalsGPU g = pc.bda_sirius_globals[0];
        float2 vp_xy = float2(float(g.pad.y & 0xFFFFu), float((g.pad.y >> 16u) & 0xFFFFu));
        // Full transmission replaces the diffuse term, and env takes no GI at or below this roughness.
        bool gi_unused = transmission >= 1.0f && rough <= 0.48f && pc.pad.z < 4096u;
        uint gi_slot = (pc.sirius_guiding_enabled != 0u && !gi_unused) ? g.staging_count : 0xFFFFFFFFu;
        float4 gi, spec_rt; float2 sao; float sao_valid;
        sample_bilateral_half_bundle(
            gi_slot, 0xFFFFFFFFu, ext, frag_coord.xy - vp_xy, N,
            length(input.world_p - cam_pos), gi, sao, sao_valid, spec_rt
        );
        if (gi.a > 0.0f) {
            ambient = gi.rgb;
            env = lerp(env, gi.rgb, smoothstep(0.48f, 0.65f, rough));
        }
        if (sao_valid > 0.5f) sun_vis = sao.x;
    }
    float3 sun_light = SUN_RADIANCE * (sun_scale * sun_vis);
    float3 diffuse = albedo * (ambient + sun_light * saturate(dot(N, sun)) / PI);

    // Screen-space IOR 1.5 refraction with subtle RGB chromatic dispersion over half-res HDR background
    if (transmission > 0.0f && pc.pad.z < 4096u && pc.fb_width > 0u && pc.fb_height > 0u) {
        float3 absorb = exp(-(1.0f - saturate(albedo)) * (0.45f / max(ndv, 0.25f)));
        float2 screen_uv = frag_coord.xy / float2(float(pc.fb_width), float(pc.fb_height));
        float3 refr_dir = refract(-V, N, 1.0f / 1.5f);
        float2 offset = (refr_dir.xy - (-V).xy) * (0.045f * (1.0f - rough * 0.6f));
        float2 disp = offset * 0.12f;
        float bg_r = g_bindless_textures[NonUniformResourceIndex(pc.pad.z)]
            .SampleLevel(g_bindless_samplers[0], saturate(screen_uv + offset + disp), 0.0f).r;
        float bg_g = g_bindless_textures[NonUniformResourceIndex(pc.pad.z)]
            .SampleLevel(g_bindless_samplers[0], saturate(screen_uv + offset), 0.0f).g;
        float bg_b = g_bindless_textures[NonUniformResourceIndex(pc.pad.z)]
            .SampleLevel(g_bindless_samplers[0], saturate(screen_uv + offset - disp), 0.0f).b;
        float3 refr_col = float3(bg_r, bg_g, bg_b) * absorb;
        diffuse = lerp(diffuse, refr_col, transmission);
    }
    float3 col = emission + diffuse * (1.0f - fresnel) + env * fresnel + sun_light * spec;
    return float4(max(col, float3(0.0f, 0.0f, 0.0f)), alpha);
}
