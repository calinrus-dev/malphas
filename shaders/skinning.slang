// Sirius GPU Morph Target + Linear Blend Skinning (LBS) Compute Shader (Vulkan 1.3 BDA).
// Applies up to 8 morph targets (position + normal deltas) followed by 4-bone LBS into live
// GpuMeshAsset vertex buffers before BLAS refit, Hi-Z culling, and Visibility Buffer rasterization.

#include "scene_common.slang"

struct GpuSkinVertex16 {
    uint joints_01;   // low 16 = j0, high 16 = j1
    uint joints_23;   // low 16 = j2, high 16 = j3
    uint weights_01;  // low 16 = w0 (unorm16), high 16 = w1 (unorm16)
    uint weights_23;  // low 16 = w2 (unorm16), high 16 = w3 (unorm16)
};

struct SkinMat3x4 {
    float4 r0; // (m00, m01, m02, tx)
    float4 r1; // (m10, m11, m12, ty)
    float4 r2; // (m20, m21, m22, tz)
};

struct SkinPush128 {
    float3*          bda_rest_pos;
    GpuVertexAttr32* bda_rest_attr;
    GpuSkinVertex16* bda_skin_verts;
    SkinMat3x4*      bda_bone_palette;
    float3*          bda_dst_pos;
    GpuVertexAttr32* bda_dst_attr;
    float3*          bda_morph_pos;
    float3*          bda_morph_nrm;
    uint             vertex_count;
    uint             bone_count;
    uint             morph_count;
    uint             pad0;
    float4           morph_w0; // targets 0..3
    float4           morph_w1; // targets 4..7
    uint4            pad1;
};

[[vk::push_constant]]
ConstantBuffer<SkinPush128> pc;

float3 skin_xform_pos(SkinMat3x4 m, float3 p) {
    return float3(
        dot(m.r0.xyz, p) + m.r0.w,
        dot(m.r1.xyz, p) + m.r1.w,
        dot(m.r2.xyz, p) + m.r2.w
    );
}

float3 skin_xform_dir(SkinMat3x4 m, float3 d) {
    return float3(
        dot(m.r0.xyz, d),
        dot(m.r1.xyz, d),
        dot(m.r2.xyz, d)
    );
}

float morph_weight_at(uint t) {
    if (t == 0u) return pc.morph_w0.x;
    if (t == 1u) return pc.morph_w0.y;
    if (t == 2u) return pc.morph_w0.z;
    if (t == 3u) return pc.morph_w0.w;
    if (t == 4u) return pc.morph_w1.x;
    if (t == 5u) return pc.morph_w1.y;
    if (t == 6u) return pc.morph_w1.z;
    return pc.morph_w1.w;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_skin_mesh(uint3 tid : SV_DispatchThreadID) {
    uint vid = tid.x;
    if (vid >= pc.vertex_count) return;
    if (pc.bda_rest_pos == nullptr || pc.bda_rest_attr == nullptr ||
        pc.bda_dst_pos == nullptr || pc.bda_dst_attr == nullptr) {
        return;
    }

    float3 rest_p = pc.bda_rest_pos[vid];
    GpuVertexAttr32 rest_a = pc.bda_rest_attr[vid];

    // Step 1: Apply additive morph target deltas in rest space
    uint mc = min(pc.morph_count, 8u);
    if (mc > 0u && pc.bda_morph_pos != nullptr) {
        float3 n_acc = rest_a.normal;
        for (uint t = 0u; t < mc; ++t) {
            float w = morph_weight_at(t);
            if (abs(w) > 1e-5f) {
                uint off = t * pc.vertex_count + vid;
                rest_p += pc.bda_morph_pos[off] * w;
                if (pc.bda_morph_nrm != nullptr) {
                    n_acc += pc.bda_morph_nrm[off] * w;
                }
            }
        }
        float nl0 = length(n_acc);
        rest_a.normal = (nl0 > 1e-6f) ? (n_acc / nl0) : rest_a.normal;
    }

    // Step 2: Optional 4-bone Linear Blend Skinning (morph-only meshes skip cleanly)
    if (pc.bone_count == 0u || pc.bda_skin_verts == nullptr || pc.bda_bone_palette == nullptr) {
        pc.bda_dst_pos[vid]  = rest_p;
        pc.bda_dst_attr[vid] = rest_a;
        return;
    }

    GpuSkinVertex16 sv = pc.bda_skin_verts[vid];
    uint j0 = min(sv.joints_01 & 0xFFFFu, pc.bone_count - 1u);
    uint j1 = min((sv.joints_01 >> 16u) & 0xFFFFu, pc.bone_count - 1u);
    uint j2 = min(sv.joints_23 & 0xFFFFu, pc.bone_count - 1u);
    uint j3 = min((sv.joints_23 >> 16u) & 0xFFFFu, pc.bone_count - 1u);

    float w0 = float(sv.weights_01 & 0xFFFFu) * (1.0f / 65535.0f);
    float w1 = float((sv.weights_01 >> 16u) & 0xFFFFu) * (1.0f / 65535.0f);
    float w2 = float(sv.weights_23 & 0xFFFFu) * (1.0f / 65535.0f);
    float w3 = float((sv.weights_23 >> 16u) & 0xFFFFu) * (1.0f / 65535.0f);
    float wsum = w0 + w1 + w2 + w3;
    if (wsum > 1e-5f) {
        float inv = 1.0f / wsum;
        w0 *= inv; w1 *= inv; w2 *= inv; w3 *= inv;
    } else {
        w0 = 1.0f; w1 = 0.0f; w2 = 0.0f; w3 = 0.0f;
    }

    SkinMat3x4 m0 = pc.bda_bone_palette[j0];
    SkinMat3x4 m1 = pc.bda_bone_palette[j1];
    SkinMat3x4 m2 = pc.bda_bone_palette[j2];
    SkinMat3x4 m3 = pc.bda_bone_palette[j3];

    SkinMat3x4 m;
    m.r0 = m0.r0 * w0 + m1.r0 * w1 + m2.r0 * w2 + m3.r0 * w3;
    m.r1 = m0.r1 * w0 + m1.r1 * w1 + m2.r1 * w2 + m3.r1 * w3;
    m.r2 = m0.r2 * w0 + m1.r2 * w1 + m2.r2 * w2 + m3.r2 * w3;

    pc.bda_dst_pos[vid] = skin_xform_pos(m, rest_p);

    GpuVertexAttr32 out_a;
    float3 sn = skin_xform_dir(m, rest_a.normal);
    float3 st = skin_xform_dir(m, rest_a.tangent);
    float nl = length(sn);
    float tl = length(st);
    out_a.normal  = (nl > 1e-6f) ? (sn / nl) : float3(0.0f, 1.0f, 0.0f);
    out_a.uv      = rest_a.uv;
    out_a.tangent = (tl > 1e-6f) ? (st / tl) : float3(1.0f, 0.0f, 0.0f);
    pc.bda_dst_attr[vid] = out_a;
}
