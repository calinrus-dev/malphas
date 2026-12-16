#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif

#include "vk_skin.h"
#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef MALPHAS_RG_STANDALONE

typedef struct SkinPush64 {
    uint64_t bda_rest_pos;
    uint64_t bda_rest_attr;
    uint64_t bda_skin_verts;
    uint64_t bda_bone_palette;
    uint64_t bda_dst_pos;
    uint64_t bda_dst_attr;
    uint32_t vertex_count;
    uint32_t bone_count;
    uint32_t pad0;
    uint32_t pad1;
} SkinPush64;
MALPHAS_STATIC_ASSERT(sizeof(SkinPush64) == 64, "SkinPush64 must be 64 bytes");

typedef struct SkinnedMeshSlot {
    uint32_t  mesh_index;
    uint32_t  joint_count;
    uint32_t  vertex_count;
    int32_t*  parents;
    float*    inv_bind;   /* joint_count * 12 (row-major 3x4) */
    float*    bind_trs;   /* joint_count * 10 (tx,ty,tz, qx,qy,qz,qw, sx,sy,sz) */
    BdaBuffer buf_rest_pos;
    BdaBuffer buf_rest_attr;
    BdaBuffer buf_skin_verts;
    BdaBuffer buf_palette[FRAMES_IN_FLIGHT];
    float*    ext_palette;      /* optional Mojo malphas_animation Mat3x4[joint_count] override */
    uint32_t  ext_palette_bones;
} SkinnedMeshSlot;

typedef struct SkinClipData {
    uint32_t        channel_count;
    uint32_t        keyframe_count;
    float           duration;
    uint32_t        looping;
    ManimChannel16* channels;
    float*          times;
    float*          values; /* keyframe_count * 4 */
} SkinClipData;

struct MalphasVkSkin {
    VkPipelineLayout pipe_layout;
    VkPipeline       pipe;
    SkinnedMeshSlot  meshes[MALPHAS_SKIN_MAX_MESHES];
    uint32_t         mesh_count;
    SkinClipData     clip;
};

static void mat3x4_from_trs(const float trs[10], float out[12]) {
    float qx = trs[3], qy = trs[4], qz = trs[5], qw = trs[6];
    float ql = sqrtf(qx*qx + qy*qy + qz*qz + qw*qw);
    if (ql > 1e-6f) { float inv = 1.0f / ql; qx *= inv; qy *= inv; qz *= inv; qw *= inv; }
    else { qx = 0.0f; qy = 0.0f; qz = 0.0f; qw = 1.0f; }
    float xx = qx * qx, yy = qy * qy, zz = qz * qz;
    float xy = qx * qy, xz = qx * qz, yz = qy * qz;
    float wx = qw * qx, wy = qw * qy, wz = qw * qz;
    float sx = trs[7], sy = trs[8], sz = trs[9];

    out[0]  = (1.0f - 2.0f * (yy + zz)) * sx;
    out[1]  = (2.0f * (xy - wz)) * sy;
    out[2]  = (2.0f * (xz + wy)) * sz;
    out[3]  = trs[0];

    out[4]  = (2.0f * (xy + wz)) * sx;
    out[5]  = (1.0f - 2.0f * (xx + zz)) * sy;
    out[6]  = (2.0f * (yz - wx)) * sz;
    out[7]  = trs[1];

    out[8]  = (2.0f * (xz - wy)) * sx;
    out[9]  = (2.0f * (yz + wx)) * sy;
    out[10] = (1.0f - 2.0f * (xx + yy)) * sz;
    out[11] = trs[2];
}

static void mat3x4_mul(const float a[12], const float b[12], float out[12]) {
    for (int r = 0; r < 3; ++r) {
        const float* ar = a + r * 4;
        out[r * 4 + 0] = ar[0] * b[0] + ar[1] * b[4] + ar[2] * b[8];
        out[r * 4 + 1] = ar[0] * b[1] + ar[1] * b[5] + ar[2] * b[9];
        out[r * 4 + 2] = ar[0] * b[2] + ar[1] * b[6] + ar[2] * b[10];
        out[r * 4 + 3] = ar[0] * b[3] + ar[1] * b[7] + ar[2] * b[11] + ar[3];
    }
}

static void sample_clip_channel(const SkinClipData* clip, const ManimChannel16* ch, float t, float out4[4]) {
    const uint32_t off = ch->key_offset;
    const uint32_t cnt = ch->key_count;
    if (cnt == 0u || off + cnt > clip->keyframe_count) return;
    if (cnt == 1u || t <= clip->times[off]) {
        memcpy(out4, clip->values + (size_t)off * 4u, 16u);
        return;
    }
    if (t >= clip->times[off + cnt - 1u]) {
        memcpy(out4, clip->values + (size_t)(off + cnt - 1u) * 4u, 16u);
        return;
    }
    uint32_t lo = 0u, hi = cnt - 1u;
    while (lo + 1u < hi) {
        uint32_t mid = (lo + hi) >> 1u;
        if (clip->times[off + mid] <= t) lo = mid;
        else hi = mid;
    }
    const float t0 = clip->times[off + lo];
    const float t1 = clip->times[off + lo + 1u];
    const float alpha = (t1 > t0 + 1e-6f) ? ((t - t0) / (t1 - t0)) : 0.0f;
    const float* v0 = clip->values + (size_t)(off + lo) * 4u;
    const float* v1 = clip->values + (size_t)(off + lo + 1u) * 4u;

    if (ch->target_path == 1u) {
        /* Quaternion NLERP with shortest-hemisphere sign flip */
        float dot = v0[0]*v1[0] + v0[1]*v1[1] + v0[2]*v1[2] + v0[3]*v1[3];
        float s1  = (dot < 0.0f) ? -1.0f : 1.0f;
        float q[4];
        for (int k = 0; k < 4; ++k) q[k] = v0[k] * (1.0f - alpha) + (v1[k] * s1) * alpha;
        float l = sqrtf(q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3]);
        float inv = (l > 1e-6f) ? (1.0f / l) : 1.0f;
        for (int k = 0; k < 4; ++k) out4[k] = q[k] * inv;
    } else {
        for (int k = 0; k < 3; ++k) out4[k] = v0[k] + (v1[k] - v0[k]) * alpha;
        out4[3] = 0.0f;
    }
}

static struct MalphasVkSkin* skin_ensure(MalphasVkRenderer* r) {
    if (!r) return NULL;
    if (!r->skin) {
        r->skin = (struct MalphasVkSkin*)calloc(1u, sizeof(struct MalphasVkSkin));
    }
    return r->skin;
}

int32_t malphas_vk_skin_create_pipeline(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r || !shader_dir) return -1;
    struct MalphasVkSkin* sk = skin_ensure(r);
    if (!sk) return -2;
    malphas_vk_skin_destroy_pipeline(r);

    VkShaderModule cs = malphas_vk_load_spv_module(r, shader_dir, "skinning.comp.spv");
    if (!cs) return 0;

    VkPushConstantRange pcr = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, sizeof(SkinPush64) };
    VkPipelineLayoutCreateInfo plci = {
        VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, NULL, 0u, 0u, NULL, 1u, &pcr
    };
    if (r->create_pipe_layout(r->device, &plci, NULL, &sk->pipe_layout) != VK_SUCCESS) {
        r->destroy_shader_module(r->device, cs, NULL);
        return -3;
    }
    VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
    cpci.stage.module = cs;
    cpci.stage.pName  = "main";
    cpci.layout       = sk->pipe_layout;
    int32_t rc = (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &sk->pipe) == VK_SUCCESS) ? 0 : -4;
    r->destroy_shader_module(r->device, cs, NULL);
    return rc;
}

void malphas_vk_skin_destroy_pipeline(MalphasVkRenderer* r) {
    if (!r || !r->skin || !r->device) return;
    if (r->skin->pipe) { r->destroy_pipe(r->device, r->skin->pipe, NULL); r->skin->pipe = 0; }
    if (r->skin->pipe_layout) { r->destroy_pipe_layout(r->device, r->skin->pipe_layout, NULL); r->skin->pipe_layout = 0; }
}

void malphas_vk_skin_unload(MalphasVkRenderer* r) {
    if (!r || !r->skin) return;
    struct MalphasVkSkin* sk = r->skin;
    for (uint32_t i = 0u; i < sk->mesh_count; ++i) {
        SkinnedMeshSlot* m = &sk->meshes[i];
        free(m->parents);
        free(m->inv_bind);
        free(m->bind_trs);
        free(m->ext_palette);
        malphas_vk_destroy_bda_buffer(r, &m->buf_rest_pos);
        malphas_vk_destroy_bda_buffer(r, &m->buf_rest_attr);
        malphas_vk_destroy_bda_buffer(r, &m->buf_skin_verts);
        for (uint32_t f = 0u; f < FRAMES_IN_FLIGHT; ++f) {
            malphas_vk_destroy_bda_buffer(r, &m->buf_palette[f]);
        }
        memset(m, 0, sizeof(*m));
    }
    sk->mesh_count = 0u;
    free(sk->clip.channels);
    free(sk->clip.times);
    free(sk->clip.values);
    memset(&sk->clip, 0, sizeof(sk->clip));
    r->render_table.skin_generation++;
}

void malphas_vk_skin_destroy(MalphasVkRenderer* r) {
    if (!r || !r->skin) return;
    malphas_vk_skin_unload(r);
    malphas_vk_skin_destroy_pipeline(r);
    free(r->skin);
    r->skin = NULL;
}

int32_t malphas_vk_skin_load_from_mpak(MalphasVkRenderer* r, const MalphasMpakView* mpak) {
    if (!r || !mpak || !r->buf_mesh_assets.mapped || !r->buf_verts.mapped || !r->buf_attrs.mapped) return 0;
    struct MalphasVkSkin* sk = skin_ensure(r);
    if (!sk) return -1;
    malphas_vk_skin_unload(r);

    const VkFlags ssbo = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const GpuMeshAsset* assets = (const GpuMeshAsset*)r->buf_mesh_assets.mapped;

    for (uint32_t mi = 0u; mi < r->mesh_count && sk->mesh_count < MALPHAS_SKIN_MAX_MESHES; ++mi) {
        char path[64];
        snprintf(path, sizeof(path), "skin/%u.mskin", mi);
        MalphasMpakSlice sl;
        if (malphas_mpak_find_path(mpak, path, &sl) != 0 || sl.size < sizeof(MskinHeader32)) continue;

        MskinHeader32 hdr;
        memcpy(&hdr, sl.data, sizeof(hdr));
        if (hdr.magic != MALPHAS_MSKIN_MAGIC_U64 || hdr.version != MALPHAS_ASSET_VERSION_U32) continue;
        if (hdr.joint_count == 0u || hdr.joint_count > MALPHAS_SKIN_MAX_BONES) continue;
        if (hdr.vertex_count == 0u || hdr.vertex_count != r->mesh_vcounts[mi]) continue;

        const size_t sz_par  = (size_t)hdr.joint_count * sizeof(int32_t);
        const size_t sz_ibm  = (size_t)hdr.joint_count * 12u * sizeof(float);
        const size_t sz_trs  = (size_t)hdr.joint_count * 10u * sizeof(float);
        const size_t sz_sv   = (size_t)hdr.vertex_count * sizeof(GpuSkinVertex16);
        const size_t need    = sizeof(MskinHeader32) + sz_par + sz_ibm + sz_trs + sz_sv;
        if ((size_t)sl.size < need) continue;

        SkinnedMeshSlot* slot = &sk->meshes[sk->mesh_count];
        slot->mesh_index   = mi;
        slot->joint_count  = hdr.joint_count;
        slot->vertex_count = hdr.vertex_count;
        slot->parents      = (int32_t*)malloc(sz_par);
        slot->inv_bind     = (float*)malloc(sz_ibm);
        slot->bind_trs     = (float*)malloc(sz_trs);
        if (!slot->parents || !slot->inv_bind || !slot->bind_trs) {
            malphas_vk_skin_unload(r);
            return -2;
        }
        const uint8_t* ptr = sl.data + sizeof(MskinHeader32);
        memcpy(slot->parents,  ptr, sz_par); ptr += sz_par;
        memcpy(slot->inv_bind, ptr, sz_ibm); ptr += sz_ibm;
        memcpy(slot->bind_trs, ptr, sz_trs); ptr += sz_trs;

        const VkDeviceSize pos_bytes  = (VkDeviceSize)hdr.vertex_count * 12ULL;
        const VkDeviceSize attr_bytes = (VkDeviceSize)hdr.vertex_count * (VkDeviceSize)sizeof(GpuVertexAttr32);
        const VkDeviceSize pal_bytes  = (VkDeviceSize)hdr.joint_count * 48ULL;

        if (malphas_vk_create_bda_buffer_ex(r, pos_bytes, ssbo, host_vis, host_vis, 1u, &slot->buf_rest_pos) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, attr_bytes, ssbo, host_vis, host_vis, 1u, &slot->buf_rest_attr) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)sz_sv, ssbo, host_vis, host_vis, 1u, &slot->buf_skin_verts) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, pal_bytes, ssbo, host_vis, host_vis, 1u, &slot->buf_palette[0]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, pal_bytes, ssbo, host_vis, host_vis, 1u, &slot->buf_palette[1]) != 0) {
            malphas_vk_skin_unload(r);
            return -3;
        }

        const size_t pos_off  = (size_t)(assets[mi].vertex_pos_bda - r->buf_verts.bda);
        const size_t attr_off = (size_t)(assets[mi].vertex_attr_bda - r->buf_attrs.bda);
        memcpy(slot->buf_rest_pos.mapped,  (const uint8_t*)r->buf_verts.mapped + pos_off,  (size_t)pos_bytes);
        memcpy(slot->buf_rest_attr.mapped, (const uint8_t*)r->buf_attrs.mapped + attr_off, (size_t)attr_bytes);
        memcpy(slot->buf_skin_verts.mapped, ptr, sz_sv);
        sk->mesh_count++;
    }

    /* Optional primary animation clip anim/0.manim */
    MalphasMpakSlice asl;
    if (sk->mesh_count > 0u && malphas_mpak_find_path(mpak, "anim/0.manim", &asl) == 0 &&
        asl.size >= sizeof(ManimHeader32)) {
        ManimHeader32 ah;
        memcpy(&ah, asl.data, sizeof(ah));
        if (ah.magic == MALPHAS_MANIM_MAGIC_U64 && ah.version == MALPHAS_ASSET_VERSION_U32 &&
            ah.channel_count > 0u && ah.keyframe_count > 0u && ah.channel_count <= 2048u && ah.keyframe_count <= 262144u) {
            const size_t sz_ch = (size_t)ah.channel_count * sizeof(ManimChannel16);
            const size_t sz_tm = (size_t)ah.keyframe_count * sizeof(float);
            const size_t sz_vl = (size_t)ah.keyframe_count * 4u * sizeof(float);
            if ((size_t)asl.size >= sizeof(ManimHeader32) + sz_ch + sz_tm + sz_vl) {
                sk->clip.channels = (ManimChannel16*)malloc(sz_ch);
                sk->clip.times    = (float*)malloc(sz_tm);
                sk->clip.values   = (float*)malloc(sz_vl);
                if (sk->clip.channels && sk->clip.times && sk->clip.values) {
                    const uint8_t* p = asl.data + sizeof(ManimHeader32);
                    memcpy(sk->clip.channels, p, sz_ch); p += sz_ch;
                    memcpy(sk->clip.times,    p, sz_tm); p += sz_tm;
                    memcpy(sk->clip.values,   p, sz_vl);
                    sk->clip.channel_count  = ah.channel_count;
                    sk->clip.keyframe_count = ah.keyframe_count;
                    sk->clip.duration       = ah.duration > 1e-4f ? ah.duration : 1.0f;
                    sk->clip.looping        = ah.looping;
                }
            }
        }
    }

    if (sk->mesh_count > 0u) {
        fprintf(stderr, "malphas-skin: loaded %u skinned mesh(es) (clip_channels=%u dur=%.2fs)\n",
                sk->mesh_count, sk->clip.channel_count, sk->clip.duration);
    }
    r->render_table.skin_generation++;
    return (int32_t)sk->mesh_count;
}

uint32_t malphas_vk_skin_active_count(const MalphasVkRenderer* r) {
    return (r && r->skin && r->skin->pipe) ? r->skin->mesh_count : 0u;
}

/* ---- MalphasHostRenderTable services (core-driven skeletal animation) ---- */

static uint32_t render_skin_slot_count(void* ctx) {
    return malphas_vk_skin_active_count((const MalphasVkRenderer*)ctx);
}

static int32_t render_skin_describe(void* ctx, uint32_t slot, void* out_desc_96b) {
    const MalphasVkRenderer* r = (const MalphasVkRenderer*)ctx;
    if (!r || !out_desc_96b || !r->skin || slot >= r->skin->mesh_count) return -1;
    const SkinnedMeshSlot* m = &r->skin->meshes[slot];
    const SkinClipData* c = &r->skin->clip;
    MalphasSkinDesc d;
    memset(&d, 0, sizeof(d));
    d.mesh_index          = m->mesh_index;
    d.joint_count         = m->joint_count;
    d.vertex_count        = m->vertex_count;
    d.generation          = (uint32_t)r->render_table.skin_generation;
    d.parents_ptr         = (uint64_t)(uintptr_t)m->parents;
    d.inv_bind_ptr        = (uint64_t)(uintptr_t)m->inv_bind;
    d.bind_trs_ptr        = (uint64_t)(uintptr_t)m->bind_trs;
    d.clip_channels_ptr   = (uint64_t)(uintptr_t)c->channels;
    d.clip_times_ptr      = (uint64_t)(uintptr_t)c->times;
    d.clip_values_ptr     = (uint64_t)(uintptr_t)c->values;
    d.clip_channel_count  = c->channel_count;
    d.clip_keyframe_count = c->keyframe_count;
    d.clip_duration       = c->duration;
    d.clip_looping        = c->looping;
    memcpy(out_desc_96b, &d, sizeof(d));
    return 0;
}

static int32_t render_skin_set_palette(void* ctx, uint32_t slot, const float* rows_3x4, uint32_t bone_count) {
    return malphas_vk_skin_set_external_palette((MalphasVkRenderer*)ctx, slot, rows_3x4, bone_count);
}

void* malphas_vk_renderer_render_table_ptr(void* renderer) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return NULL;
    r->render_table.ctx              = r;
    r->render_table.skin_slot_count  = render_skin_slot_count;
    r->render_table.skin_describe    = render_skin_describe;
    r->render_table.skin_set_palette = render_skin_set_palette;
    return &r->render_table;
}

int32_t malphas_vk_skin_set_external_palette(
    MalphasVkRenderer* r,
    uint32_t           skin_slot,
    const float*       mat3x4_12f,
    uint32_t           bone_count
) {
    if (!r || !r->skin || skin_slot >= r->skin->mesh_count) return -1;
    SkinnedMeshSlot* m = &r->skin->meshes[skin_slot];
    if (!mat3x4_12f || bone_count == 0u) {
        m->ext_palette_bones = 0u;
        return 0;
    }
    const uint32_t nb = bone_count < m->joint_count ? bone_count : m->joint_count;
    if (!m->ext_palette) {
        m->ext_palette = (float*)malloc((size_t)m->joint_count * 12u * sizeof(float));
        if (!m->ext_palette) return -2;
    }
    memcpy(m->ext_palette, mat3x4_12f, (size_t)nb * 12u * sizeof(float));
    if (m->ext_palette_bones == 0u) {
        fprintf(stderr, "malphas-skin: slot %u now driven by the core (%u bones)\n", skin_slot, nb);
    }
    m->ext_palette_bones = nb;
    return 0;
}

void malphas_vk_skin_record(MalphasVkRenderer* r, void* cb_ptr, uint32_t fi, float time_sec) {
    if (!r || !r->skin || !r->skin->pipe || r->skin->mesh_count == 0u || !cb_ptr || !r->buf_mesh_assets.mapped) {
        return;
    }
    struct MalphasVkSkin* sk = r->skin;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    const GpuMeshAsset* assets = (const GpuMeshAsset*)r->buf_mesh_assets.mapped;

    float t_eval = time_sec;
    if (sk->clip.duration > 1e-4f) {
        t_eval = fmodf(time_sec, sk->clip.duration);
        if (t_eval < 0.0f) t_eval += sk->clip.duration;
    }

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sk->pipe);
    for (uint32_t i = 0u; i < sk->mesh_count; ++i) {
        SkinnedMeshSlot* m = &sk->meshes[i];
        const uint32_t nb = m->joint_count;
        float local_trs[MALPHAS_SKIN_MAX_BONES * 10u];
        float global_mat[MALPHAS_SKIN_MAX_BONES * 12u];
        memcpy(local_trs, m->bind_trs, (size_t)nb * 10u * sizeof(float));

        for (uint32_t c = 0u; c < sk->clip.channel_count; ++c) {
            const ManimChannel16* ch = &sk->clip.channels[c];
            if (ch->joint_index >= nb) continue;
            float v[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
            sample_clip_channel(&sk->clip, ch, t_eval, v);
            float* dst = local_trs + (size_t)ch->joint_index * 10u;
            if (ch->target_path == 0u)      { dst[0] = v[0]; dst[1] = v[1]; dst[2] = v[2]; }
            else if (ch->target_path == 1u) { dst[3] = v[0]; dst[4] = v[1]; dst[5] = v[2]; dst[6] = v[3]; }
            else if (ch->target_path == 2u) { dst[7] = v[0]; dst[8] = v[1]; dst[9] = v[2]; }
        }

        float* pal_out = (float*)m->buf_palette[fi].mapped;
        if (m->ext_palette && m->ext_palette_bones > 0u) {
            memcpy(pal_out, m->ext_palette, (size_t)m->ext_palette_bones * 12u * sizeof(float));
        } else {
            for (uint32_t b = 0u; b < nb; ++b) {
                float lmat[12];
                mat3x4_from_trs(local_trs + (size_t)b * 10u, lmat);
                const int32_t par = m->parents[b];
                if (par >= 0 && (uint32_t)par < b) {
                    mat3x4_mul(global_mat + (size_t)par * 12u, lmat, global_mat + (size_t)b * 12u);
                } else {
                    memcpy(global_mat + (size_t)b * 12u, lmat, 12u * sizeof(float));
                }
                mat3x4_mul(global_mat + (size_t)b * 12u, m->inv_bind + (size_t)b * 12u, pal_out + (size_t)b * 12u);
            }
        }

        SkinPush64 push;
        push.bda_rest_pos     = m->buf_rest_pos.bda;
        push.bda_rest_attr    = m->buf_rest_attr.bda;
        push.bda_skin_verts   = m->buf_skin_verts.bda;
        push.bda_bone_palette = m->buf_palette[fi].bda;
        push.bda_dst_pos      = assets[m->mesh_index].vertex_pos_bda;
        push.bda_dst_attr     = assets[m->mesh_index].vertex_attr_bda;
        push.vertex_count     = m->vertex_count;
        push.bone_count       = nb;
        push.pad0             = 0u;
        push.pad1             = 0u;
        r->cmd_push_constants(cb, sk->pipe_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, sizeof(push), &push);
        r->cmd_dispatch(cb, (m->vertex_count + 63u) / 64u, 1u, 1u);
    }

    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT |
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR
    };
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);

    /* Dynamic GPU BLAS refit so HW RT shadows, RTAO, and reflections see live deformed vertices */
    if (r->rt_enabled) {
        for (uint32_t i = 0u; i < sk->mesh_count; ++i) {
            malphas_vk_rt_refit_blas(r, cb, sk->meshes[i].mesh_index);
        }
    }
}

#else

typedef int malphas_vk_skin_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
