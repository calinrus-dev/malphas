// Single-draw instanced AABB SDF + MTSDF UI renderer (64 bytes per UIPrimitive via BDA).
// Supports rounded rect SDF + border + shadow, MTSDF/SDF atlas glyphs & icons, viewport holes,
// anti-aliased line segment SDFs (2D/3D gizmo axes/connectors), and tinted atlas textures.

static const uint UI_KIND_RECT_SDF      = 0u;
static const uint UI_KIND_GLYPH_MTSDF   = 1u;
static const uint UI_KIND_VIEWPORT_HOLE = 2u;
static const uint UI_KIND_LINE_SDF      = 3u;
static const uint UI_KIND_IMAGE_TEX     = 4u;
static const uint UI_FLAG_CLIP_ACTIVE   = 1u;

struct UIPrimitiveGPU {
    float4 rect;            // x0, y0, x1, y1 (or line endpoints a, b for LINE_SDF)
    float4 clip_rect;       // cx0, cy0, cx1, cy1
    uint2  uv_fp16_packed;  // u0,v0 in .x (lo16,hi16), u1,v1 in .y (lo16,hi16)
    uint   radii_packed;    // tl, tr, br, bl in px (u8x4); radii_px.x = thickness for LINE_SDF
    uint   style_packed;    // border_px, shadow_blur_px, kind, flags (u8x4)
    uint   bg_rgba8;
    uint   fg_rgba8;
    uint   border_rgba8;
    uint   glyph_or_tex_id;
};

[[vk::binding(1, 0)]]
Sampler2D g_ui_atlas;

[[vk::push_constant]]
cbuffer UIPush {
    UIPrimitiveGPU* bda_ui_primitives;
    float2          inv_fb_size;
};

struct UIVSOut {
    float4 sv_pos : SV_Position;
    float2 screen_px : SCREEN_PX;
    nointerpolation uint prim_idx : PRIM_IDX;
};

float4 unpack_rgba8(uint c) {
    return float4(
        float((c >> 24u) & 0xFFu),
        float((c >> 16u) & 0xFFu),
        float((c >> 8u)  & 0xFFu),
        float(c & 0xFFu)
    ) * (1.0f / 255.0f);
}

float median3(float a, float b, float c) {
    return max(min(a, b), min(max(a, b), c));
}

float unpack_fp16_u16(uint h) {
    uint sign = (h & 0x8000u) << 16u;
    uint exp_b = (h >> 10u) & 0x1Fu;
    uint mant = h & 0x03FFu;
    if (exp_b == 0u) {
        if (mant == 0u) return asfloat(sign);
        float sub = float(mant) * 5.9604644775390625e-8f;
        return (sign != 0u) ? -sub : sub;
    }
    if (exp_b == 31u) {
        return asfloat(sign | 0x7F800000u | (mant << 13u));
    }
    return asfloat(sign | ((exp_b + 112u) << 23u) | (mant << 13u));
}

void unpack_uv_fp16(uint2 packed, out float2 uv0, out float2 uv1) {
    uv0 = float2(
        unpack_fp16_u16(packed.x & 0xFFFFu),
        unpack_fp16_u16(packed.x >> 16u)
    );
    uv1 = float2(
        unpack_fp16_u16(packed.y & 0xFFFFu),
        unpack_fp16_u16(packed.y >> 16u)
    );
}

float sd_rounded_box(float2 p, float2 half_extents, float4 radii) {
    float2 r_pair = (p.x > 0.0f) ? radii.yz : radii.xw;
    float r = (p.y > 0.0f) ? r_pair.y : r_pair.x;
    float2 q = abs(p) - half_extents + r;
    return min(max(q.x, q.y), 0.0f) + length(max(q, 0.0f)) - r;
}

float sd_segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float denom = max(dot(ba, ba), 1e-6f);
    float h = saturate(dot(pa, ba) / denom);
    return length(pa - ba * h);
}

[shader("vertex")]
UIVSOut vs_ui(uint vid : SV_VertexID, uint iid : SV_InstanceID) {
    UIPrimitiveGPU prim = bda_ui_primitives[iid];
    uint kind  = (prim.style_packed >> 16u) & 0xFFu;
    uint flags = (prim.style_packed >> 24u) & 0xFFu;

    float2 mn, mx;
    if (kind == UI_KIND_LINE_SDF) {
        float half_w = max(float(prim.radii_packed & 0xFFu), 1.0f) * 0.5f + 2.0f;
        mn = min(prim.rect.xy, prim.rect.zw) - half_w;
        mx = max(prim.rect.xy, prim.rect.zw) + half_w;
    } else {
        float shadow_pad = (kind == UI_KIND_RECT_SDF)
            ? (float((prim.style_packed >> 8u) & 0xFFu) * 2.0f + 1.0f)
            : 1.0f;
        mn = prim.rect.xy - shadow_pad;
        mx = prim.rect.zw + shadow_pad;
    }

    // Clamp vertex quad directly against clip_rect when UI_FLAG_CLIP_ACTIVE is set
    if ((flags & UI_FLAG_CLIP_ACTIVE) != 0u) {
        mn = max(mn, prim.clip_rect.xy);
        mx = min(mx, prim.clip_rect.zw);
        if (mn.x >= mx.x || mn.y >= mx.y) {
            UIVSOut culled;
            culled.screen_px = float2(0.0f, 0.0f);
            culled.prim_idx  = iid;
            culled.sv_pos    = float4(2.0f, 2.0f, 2.0f, 1.0f);
            return culled;
        }
    }

    float2 corner = float2(
        (vid == 1u || vid == 2u || vid == 4u) ? 1.0f : 0.0f,
        (vid == 2u || vid == 4u || vid == 5u) ? 1.0f : 0.0f
    );
    float2 px = lerp(mn, mx, corner);

    UIVSOut o;
    o.screen_px = px;
    o.prim_idx  = iid;
    o.sv_pos    = float4(px * inv_fb_size * 2.0f - 1.0f, 0.0f, 1.0f);
    return o;
}

[shader("fragment")]
float4 fs_ui(UIVSOut input) : SV_Target0 {
    UIPrimitiveGPU prim = bda_ui_primitives[input.prim_idx];
    uint kind  = (prim.style_packed >> 16u) & 0xFFu;
    uint flags = (prim.style_packed >> 24u) & 0xFFu;

    bool enforce_clip = ((flags & UI_FLAG_CLIP_ACTIVE) != 0u)
        || (prim.clip_rect.z > prim.clip_rect.x && prim.clip_rect.w > prim.clip_rect.y);
    if (enforce_clip) {
        if (any(input.screen_px < prim.clip_rect.xy) || any(input.screen_px > prim.clip_rect.zw)) {
            discard;
        }
    }

    if (kind == UI_KIND_GLYPH_MTSDF) {
        float2 size = max(prim.rect.zw - prim.rect.xy, float2(1.0f, 1.0f));
        float2 local_uv = (input.screen_px - prim.rect.xy) / size;
        if (any(local_uv < 0.0f) || any(local_uv > 1.0f)) discard;

        float2 uv0, uv1;
        if (prim.uv_fp16_packed.x == 0u && prim.uv_fp16_packed.y == 0u) {
            uint ch = prim.glyph_or_tex_id;
            uint cell = (ch >= 32u && ch < 128u) ? (ch - 32u) : 0u;
            uv0 = float2(float(cell & 15u) * (1.0f / 16.0f), float(cell >> 4u) * (1.0f / 8.0f));
            uv1 = uv0 + float2(1.0f / 16.0f, 1.0f / 8.0f);
        } else {
            unpack_uv_fp16(prim.uv_fp16_packed, uv0, uv1);
        }

        float4 s = g_ui_atlas.Sample(lerp(uv0, uv1, local_uv));
        float sd = median3(s.r, s.g, s.b) - 0.5f;
        float px_dist = sd / max(fwidth(sd), 1e-4f);
        float cov = saturate(px_dist + 0.5f);
        if (cov <= 0.001f) discard;

        float4 fg = unpack_rgba8(prim.fg_rgba8);
        return float4(fg.rgb, fg.a * cov);
    }

    if (kind == UI_KIND_LINE_SDF) {
        float half_thick = max(float(prim.radii_packed & 0xFFu), 1.0f) * 0.5f;
        float d = sd_segment(input.screen_px, prim.rect.xy, prim.rect.zw) - half_thick;
        float cov = saturate(0.5f - d);
        if (cov <= 0.001f) discard;
        float4 fg = unpack_rgba8(prim.fg_rgba8);
        return float4(fg.rgb, fg.a * cov);
    }

    if (kind == UI_KIND_IMAGE_TEX) {
        float2 size = max(prim.rect.zw - prim.rect.xy, float2(1.0f, 1.0f));
        float2 local_uv = (input.screen_px - prim.rect.xy) / size;
        if (any(local_uv < 0.0f) || any(local_uv > 1.0f)) discard;

        float2 uv0, uv1;
        if (prim.uv_fp16_packed.x == 0u && prim.uv_fp16_packed.y == 0u) {
            uv0 = float2(0.0f, 0.0f);
            uv1 = float2(1.0f, 1.0f);
        } else {
            unpack_uv_fp16(prim.uv_fp16_packed, uv0, uv1);
        }

        float4 tex = g_ui_atlas.Sample(lerp(uv0, uv1, local_uv));
        float4 tint = (prim.fg_rgba8 != 0u) ? unpack_rgba8(prim.fg_rgba8) : float4(1.0f, 1.0f, 1.0f, 1.0f);
        float4 out_col = tex * tint;

        if (prim.radii_packed != 0u) {
            float2 center = 0.5f * (prim.rect.xy + prim.rect.zw);
            float2 half_ext = 0.5f * (prim.rect.zw - prim.rect.xy);
            float4 radii = float4(
                float(prim.radii_packed & 0xFFu),
                float((prim.radii_packed >> 8u) & 0xFFu),
                float((prim.radii_packed >> 16u) & 0xFFu),
                float((prim.radii_packed >> 24u) & 0xFFu)
            );
            out_col.a *= saturate(0.5f - sd_rounded_box(input.screen_px - center, half_ext, radii));
        }
        return out_col;
    }

    // UI_KIND_RECT_SDF (0) and UI_KIND_VIEWPORT_HOLE (2)
    float border_w = float(prim.style_packed & 0xFFu);
    float shadow_blur = float((prim.style_packed >> 8u) & 0xFFu);

    float2 center = 0.5f * (prim.rect.xy + prim.rect.zw);
    float2 half_ext = 0.5f * (prim.rect.zw - prim.rect.xy);
    float4 radii = float4(
        float(prim.radii_packed & 0xFFu),
        float((prim.radii_packed >> 8u) & 0xFFu),
        float((prim.radii_packed >> 16u) & 0xFFu),
        float((prim.radii_packed >> 24u) & 0xFFu)
    );

    float d = sd_rounded_box(input.screen_px - center, half_ext, radii);
    float outer_cov = saturate(0.5f - d);
    float inner_cov = saturate(0.5f - (d + border_w));

    float4 bg = (kind == UI_KIND_VIEWPORT_HOLE) ? float4(0.0f, 0.0f, 0.0f, 0.0f) : unpack_rgba8(prim.bg_rgba8);
    float4 bd = unpack_rgba8(prim.border_rgba8);
    float4 col = lerp(bd, bg, inner_cov);
    col.a *= outer_cov;

    // Elevated surfaces (tooltips, menus, flyouts): crisp 1px top-edge specular hairline inside the
    // border plus a soft, slightly downward-offset ambient shadow composited under translucent mica fills.
    if (shadow_blur > 0.0f && kind != UI_KIND_VIEWPORT_HOLE) {
        float top = input.screen_px.y - prim.rect.y - border_w;
        float hl = saturate(1.0f - abs(top - 0.5f)) * inner_cov;
        col.rgb = lerp(col.rgb, float3(1.0f, 1.0f, 1.0f), 0.10f * hl);
        float ds = sd_rounded_box(input.screen_px - center - float2(0.0f, shadow_blur * 0.25f), half_ext, radii);
        float s = (ds > 0.0f) ? exp(-0.5f * (ds * ds) / max(shadow_blur * shadow_blur * 0.5f, 1.0f)) * 0.22f : 0.22f;
        float a = col.a + s * (1.0f - col.a);
        col = float4(col.rgb * (col.a / max(a, 1e-4f)), a);
    }
    return col;
}
