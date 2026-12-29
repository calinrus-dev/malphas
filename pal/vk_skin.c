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

typedef struct SkinPush128 {
    uint64_t bda_rest_pos;
    uint64_t bda_rest_attr;
    uint64_t bda_skin_verts;
    uint64_t bda_bone_palette;
    uint64_t bda_dst_pos;
    uint64_t bda_dst_attr;
    uint64_t bda_morph_pos;
    uint64_t bda_morph_nrm;
    uint32_t vertex_count;
    uint32_t bone_count;
    uint32_t morph_count;
    uint32_t pad0;
    float    morph_weights[MALPHAS_SKIN_MAX_MORPHS];
    uint32_t pad1[4];
} SkinPush128;
MALPHAS_STATIC_ASSERT(sizeof(SkinPush128) == 128, "SkinPush128 must be 128 bytes");

typedef struct SkinnedMeshSlot {
    uint32_t  mesh_index;
    uint32_t  joint_count;
    uint32_t  vertex_count;
    uint32_t  morph_target_count;
    int32_t*  parents;
    float*    inv_bind;   /* joint_count * 12 (row-major 3x4) */
    float*    bind_trs;   /* joint_count * 10 (tx,ty,tz, qx,qy,qz,qw, sx,sy,sz) */
    BdaBuffer buf_rest_pos;
    BdaBuffer buf_rest_attr;
    BdaBuffer buf_skin_verts;
    BdaBuffer buf_palette[FRAMES_IN_FLIGHT];
    BdaBuffer buf_morph_pos;
    BdaBuffer buf_morph_nrm;
    float     morph_weights[MALPHAS_SKIN_MAX_MORPHS];
    float*    ext_palette;      /* optional Mojo malphas_animation Mat3x4[joint_count] override */
    uint32_t  ext_palette_bones;
    uint64_t  dst_pos_bda;
    uint64_t  dst_attr_bda;
    uint32_t  slot;             /* of an instance: the entry that owns all but its palettes and vertices */
    BdaBuffer buf_pos;          /* vertices of an instance; those of a slot are in the mesh pool */
    BdaBuffer buf_attr;
    uint32_t  pose_changed;     /* the vertex buffers do not hold the current palette and morph weights */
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

#define SKIN_POSES (MALPHAS_SKIN_MAX_SLOTS + MALPHAS_SKIN_MAX_INSTANCES)

struct MalphasVkSkin {
    VkPipelineLayout    pipe_layout;
    VkPipeline          pipe;
    SkinnedMeshSlot     meshes[SKIN_POSES]; /* slots, then instances. A hole has no vertices */
    uint32_t            mesh_count;
    SkinClipData        clips[MALPHAS_SKIN_MAX_CLIPS];
    MalphasAnimClipDesc clip_descs[MALPHAS_SKIN_MAX_CLIPS];
    uint32_t            clip_count;
    uint32_t            recorded_fi; /* frame slot of the last recording */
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
    if (!malphas_manim_channel_valid(ch, clip->keyframe_count)) return;
    const uint32_t off = ch->key_offset;
    const uint32_t cnt = ch->key_count;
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
    for (uint32_t i = 0u; i < SKIN_POSES; ++i) sk->meshes[i].pose_changed = 1u;

    VkShaderModule cs = malphas_vk_load_spv_module(r, shader_dir, "skinning.comp.spv");
    if (!cs) return 0;

    VkPushConstantRange pcr = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, sizeof(SkinPush128) };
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

static void skin_destroy_slot(MalphasVkRenderer* r, SkinnedMeshSlot* m) {
    free(m->parents);
    free(m->inv_bind);
    free(m->bind_trs);
    free(m->ext_palette);
    malphas_vk_destroy_bda_buffer(r, &m->buf_rest_pos);
    malphas_vk_destroy_bda_buffer(r, &m->buf_rest_attr);
    malphas_vk_destroy_bda_buffer(r, &m->buf_skin_verts);
    malphas_vk_destroy_bda_buffer(r, &m->buf_morph_pos);
    malphas_vk_destroy_bda_buffer(r, &m->buf_morph_nrm);
    for (uint32_t f = 0u; f < FRAMES_IN_FLIGHT; ++f) {
        malphas_vk_destroy_bda_buffer(r, &m->buf_palette[f]);
    }
    memset(m, 0, sizeof(*m));
}

static void skin_destroy_instance(MalphasVkRenderer* r, SkinnedMeshSlot* m) {
    free(m->ext_palette);
    malphas_vk_destroy_bda_buffer(r, &m->buf_pos);
    malphas_vk_destroy_bda_buffer(r, &m->buf_attr);
    for (uint32_t f = 0u; f < FRAMES_IN_FLIGHT; ++f) malphas_vk_destroy_bda_buffer(r, &m->buf_palette[f]);
    memset(m, 0, sizeof(*m));
}

void malphas_vk_skin_unload(MalphasVkRenderer* r) {
    if (!r || !r->skin) return;
    struct MalphasVkSkin* sk = r->skin;
    for (uint32_t i = MALPHAS_SKIN_MAX_SLOTS; i < SKIN_POSES; ++i) {
        if (sk->meshes[i].vertex_count) skin_destroy_instance(r, &sk->meshes[i]); /* the pool owns their BLASes */
    }
    for (uint32_t i = 0u; i < sk->mesh_count; ++i) {
        skin_destroy_slot(r, &sk->meshes[i]);
    }
    sk->mesh_count = 0u;
    for (uint32_t c = 0u; c < sk->clip_count; ++c) {
        free(sk->clips[c].channels);
        free(sk->clips[c].times);
        free(sk->clips[c].values);
    }
    memset(sk->clips, 0, sizeof(sk->clips));
    memset(sk->clip_descs, 0, sizeof(sk->clip_descs));
    sk->clip_count = 0u;
    r->render_table.skin_generation++;
}

void malphas_vk_skin_destroy(MalphasVkRenderer* r) {
    if (!r || !r->skin) return;
    malphas_vk_skin_unload(r);
    malphas_vk_skin_destroy_pipeline(r);
    free(r->skin);
    r->skin = NULL;
}

/* Strictly picks a host-visible coherent type without DEVICE_LOCAL so ReBAR exhaustion reaches system RAM. */
static int32_t skin_create_sysram_buffer(MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, BdaBuffer* out) {
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    memset(out, 0, sizeof(*out));
    out->size = size;

    VkBufferCreateInfo bci;
    memset(&bci, 0, sizeof(bci));
    bci.sType       = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bci.size        = size;
    bci.usage       = usage | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (r->create_buffer(r->device, &bci, NULL, &out->buf) != VK_SUCCESS) {
        out->size = 0ULL;
        return -1;
    }

    VkMemoryRequirements req;
    r->get_buf_mem_req(r->device, out->buf, &req);
    uint32_t mtype = UINT32_MAX;
    for (uint32_t i = 0u; i < r->mem_props.memoryTypeCount; ++i) {
        const VkFlags flags = r->mem_props.memoryTypes[i].propertyFlags;
        if ((req.memoryTypeBits & (1u << i)) &&
            ((flags & host_vis) == host_vis) &&
            ((flags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) == 0u)) {
            mtype = i;
            break;
        }
    }
    if (mtype == UINT32_MAX) {
        malphas_vk_destroy_bda_buffer(r, out);
        return -2;
    }
    const uint32_t aflags = MALPHAS_VRAM_ALLOC_FLAG_BDA | MALPHAS_VRAM_ALLOC_FLAG_HOST_VIS;
    if (malphas_vram_alloc(&r->vram, mtype, MALPHAS_VRAM_CLASS_LINEAR_HOST, req.size, req.alignment, aflags, &out->alloc) != 0) {
        malphas_vk_destroy_bda_buffer(r, out);
        return -3;
    }
    if (r->bind_buf_mem(r->device, out->buf, (VkDeviceMemory)out->alloc.device_memory, out->alloc.offset) != VK_SUCCESS) {
        malphas_vk_destroy_bda_buffer(r, out);
        return -4;
    }
    out->mapped = out->alloc.mapped;
    if (!out->mapped) {
        malphas_vk_destroy_bda_buffer(r, out);
        return -5;
    }
    memset(out->mapped, 0, (size_t)size);

    VkBufferDeviceAddressInfo bdai = { VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO, NULL, out->buf };
    out->bda = r->get_buf_bda(r->device, &bdai);
    if (out->bda == 0ULL) {
        malphas_vk_destroy_bda_buffer(r, out);
        return -6;
    }
    return 0;
}

/* Prefers mapped VRAM so the dispatch avoids PCIe; a full BAR heap falls back strictly to non-DEVICE_LOCAL RAM. */
static int32_t skin_create_buffer(MalphasVkRenderer* r, VkDeviceSize size, BdaBuffer* out) {
    const VkFlags ssbo       = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags host_vis   = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkFlags host_rebar = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | host_vis;
    if (malphas_vk_create_bda_buffer_ex(r, size, ssbo, host_rebar, host_vis, 1u, out) == 0) return 0;
    return skin_create_sysram_buffer(r, size, ssbo, out);
}

int32_t malphas_vk_skin_load_from_mpak(MalphasVkRenderer* r, const MalphasMpakView* mpak) {
    if (!r || !mpak || !r->buf_mesh_assets.mapped || !r->buf_verts.mapped || !r->buf_attrs.mapped) return 0;
    struct MalphasVkSkin* sk = skin_ensure(r);
    if (!sk) return -1;
    malphas_vk_skin_unload(r);

    const GpuMeshAsset* assets = (const GpuMeshAsset*)r->buf_mesh_assets.mapped;

    for (uint32_t mi = 0u; mi < r->mesh_count && sk->mesh_count < MALPHAS_SKIN_MAX_SLOTS; ++mi) {
        char spath[64], mpath[64];
        snprintf(spath, sizeof(spath), "skin/%u.mskin", mi);
        snprintf(mpath, sizeof(mpath), "morph/%u.mmorph", mi);
        MalphasMpakSlice sl, msl;
        const int has_skin  = (malphas_mpak_find_path(mpak, spath, &sl) == 0 && sl.size >= sizeof(MskinHeader32));
        const int has_morph = (malphas_mpak_find_path(mpak, mpath, &msl) == 0 && msl.size >= sizeof(MmorphHeader32));
        if (!has_skin && !has_morph) continue;

        const uint32_t vc = r->mesh_vcounts[mi];
        if (vc == 0u) continue;
        SkinnedMeshSlot* slot = &sk->meshes[sk->mesh_count];
        memset(slot, 0, sizeof(*slot));
        slot->mesh_index   = mi;
        slot->vertex_count = vc;
        slot->pose_changed = 1u;
        slot->dst_pos_bda  = assets[mi].vertex_pos_bda;
        slot->dst_attr_bda = assets[mi].vertex_attr_bda;

        const VkDeviceSize pos_bytes  = (VkDeviceSize)vc * 12ULL;
        const VkDeviceSize attr_bytes = (VkDeviceSize)vc * (VkDeviceSize)sizeof(GpuVertexAttr32);
        int loaded_any = 0;

        if (has_skin) {
            MskinHeader32 hdr;
            memcpy(&hdr, sl.data, sizeof(hdr));
            if (hdr.magic == MALPHAS_MSKIN_MAGIC_U64 && hdr.version == MALPHAS_ASSET_VERSION_U32 &&
                hdr.joint_count > 0u && hdr.joint_count <= MALPHAS_SKIN_MAX_BONES && hdr.vertex_count == vc) {
                const size_t sz_par = (size_t)hdr.joint_count * sizeof(int32_t);
                const size_t sz_ibm = (size_t)hdr.joint_count * 12u * sizeof(float);
                const size_t sz_trs = (size_t)hdr.joint_count * 10u * sizeof(float);
                const size_t sz_sv  = (size_t)vc * sizeof(GpuSkinVertex16);
                if ((size_t)sl.size >= sizeof(MskinHeader32) + sz_par + sz_ibm + sz_trs + sz_sv) {
                    slot->joint_count = hdr.joint_count;
                    slot->parents     = (int32_t*)malloc(sz_par);
                    slot->inv_bind    = (float*)malloc(sz_ibm);
                    slot->bind_trs    = (float*)malloc(sz_trs);
                    const VkDeviceSize pal_bytes = (VkDeviceSize)hdr.joint_count * 48ULL;
                    if (!slot->parents || !slot->inv_bind || !slot->bind_trs ||
                        skin_create_buffer(r, (VkDeviceSize)sz_sv, &slot->buf_skin_verts) != 0 ||
                        skin_create_buffer(r, pal_bytes, &slot->buf_palette[0]) != 0 ||
                        skin_create_buffer(r, pal_bytes, &slot->buf_palette[1]) != 0) {
                        skin_destroy_slot(r, slot);
                        malphas_vk_skin_unload(r);
                        return -2;
                    }
                    const uint8_t* ptr = sl.data + sizeof(MskinHeader32);
                    memcpy(slot->parents,  ptr, sz_par); ptr += sz_par;
                    for (uint32_t jb = 0u; jb < hdr.joint_count; ++jb) {
                        if (slot->parents[jb] < -1 || (slot->parents[jb] >= 0 && (uint32_t)slot->parents[jb] >= hdr.joint_count)) {
                            slot->parents[jb] = -1;
                        }
                    }
                    memcpy(slot->inv_bind, ptr, sz_ibm); ptr += sz_ibm;
                    memcpy(slot->bind_trs, ptr, sz_trs); ptr += sz_trs;
                    memcpy(slot->buf_skin_verts.mapped, ptr, sz_sv);
                    loaded_any = 1;
                }
            }
        }

        if (has_morph) {
            MmorphHeader32 mh;
            memcpy(&mh, msl.data, sizeof(mh));
            if (mh.magic == MALPHAS_MMORP_MAGIC_U64 && mh.version == MALPHAS_ASSET_VERSION_U32 &&
                mh.target_count > 0u && mh.target_count <= MALPHAS_SKIN_MAX_MORPHS && mh.vertex_count == vc) {
                const size_t sz_w = (size_t)mh.target_count * sizeof(float);
                const size_t sz_d = (size_t)mh.target_count * (size_t)vc * 12u;
                if ((size_t)msl.size >= sizeof(MmorphHeader32) + sz_w + sz_d * 2u) {
                    if (skin_create_buffer(r, (VkDeviceSize)sz_d, &slot->buf_morph_pos) != 0 ||
                        skin_create_buffer(r, (VkDeviceSize)sz_d, &slot->buf_morph_nrm) != 0) {
                        skin_destroy_slot(r, slot);
                        malphas_vk_skin_unload(r);
                        return -3;
                    }
                    const uint8_t* mp = msl.data + sizeof(MmorphHeader32);
                    memcpy(slot->morph_weights, mp, sz_w); mp += sz_w;
                    memcpy(slot->buf_morph_pos.mapped, mp, sz_d); mp += sz_d;
                    memcpy(slot->buf_morph_nrm.mapped, mp, sz_d);
                    slot->morph_target_count = mh.target_count;
                    loaded_any = 1;
                }
            }
        }
        if (!loaded_any) continue;

        if (skin_create_buffer(r, pos_bytes, &slot->buf_rest_pos) != 0 ||
            skin_create_buffer(r, attr_bytes, &slot->buf_rest_attr) != 0) {
            skin_destroy_slot(r, slot);
            malphas_vk_skin_unload(r);
            return -4;
        }
        if (assets[mi].vertex_pos_bda < r->buf_verts.bda || assets[mi].vertex_attr_bda < r->buf_attrs.bda) {
            skin_destroy_slot(r, slot);
            malphas_vk_skin_unload(r);
            return -5;
        }
        const VkDeviceSize pos_off  = (VkDeviceSize)(assets[mi].vertex_pos_bda - r->buf_verts.bda);
        const VkDeviceSize attr_off = (VkDeviceSize)(assets[mi].vertex_attr_bda - r->buf_attrs.bda);
        if (pos_off > r->buf_verts.size || pos_bytes > r->buf_verts.size - pos_off ||
            attr_off > r->buf_attrs.size || attr_bytes > r->buf_attrs.size - attr_off) {
            skin_destroy_slot(r, slot);
            malphas_vk_skin_unload(r);
            return -5;
        }
        memcpy(slot->buf_rest_pos.mapped,  (const uint8_t*)r->buf_verts.mapped + (size_t)pos_off,  (size_t)pos_bytes);
        memcpy(slot->buf_rest_attr.mapped, (const uint8_t*)r->buf_attrs.mapped + (size_t)attr_off, (size_t)attr_bytes);
        sk->mesh_count++;
    }

    /* Load all baked animation clips anim/0.manim .. anim/15.manim */
    for (uint32_t ci = 0u; sk->mesh_count > 0u && ci < MALPHAS_SKIN_MAX_CLIPS; ++ci) {
        char apath[64];
        snprintf(apath, sizeof(apath), "anim/%u.manim", ci);
        MalphasMpakSlice asl;
        if (malphas_mpak_find_path(mpak, apath, &asl) != 0 || asl.size < sizeof(ManimHeader32)) break;
        ManimHeader32 ah;
        memcpy(&ah, asl.data, sizeof(ah));
        if (ah.magic != MALPHAS_MANIM_MAGIC_U64 || ah.version != MALPHAS_ASSET_VERSION_U32 ||
            ah.channel_count == 0u || ah.keyframe_count == 0u || ah.channel_count > 2048u || ah.keyframe_count > 262144u) {
            continue;
        }
        const size_t sz_ch = (size_t)ah.channel_count * sizeof(ManimChannel16);
        const size_t sz_tm = (size_t)ah.keyframe_count * sizeof(float);
        const size_t sz_vl = (size_t)ah.keyframe_count * 4u * sizeof(float);
        if ((size_t)asl.size < sizeof(ManimHeader32) + sz_ch + sz_tm + sz_vl) continue;

        SkinClipData* dst = &sk->clips[sk->clip_count];
        dst->channels = (ManimChannel16*)malloc(sz_ch);
        dst->times    = (float*)malloc(sz_tm);
        dst->values   = (float*)malloc(sz_vl);
        if (!dst->channels || !dst->times || !dst->values) {
            free(dst->channels); free(dst->times); free(dst->values);
            memset(dst, 0, sizeof(*dst));
            continue;
        }
        const uint8_t* p = asl.data + sizeof(ManimHeader32);
        memcpy(dst->channels, p, sz_ch); p += sz_ch;
        memcpy(dst->times,    p, sz_tm); p += sz_tm;
        memcpy(dst->values,   p, sz_vl);
        int clip_valid = isfinite(ah.duration) && ah.duration >= 0.0f;
        for (uint32_t k = 0u; clip_valid && k < ah.channel_count; ++k) {
            if (!malphas_manim_channel_valid(&dst->channels[k], ah.keyframe_count)) {
                clip_valid = 0;
            }
        }
        if (!clip_valid) {
            free(dst->channels); free(dst->times); free(dst->values);
            memset(dst, 0, sizeof(*dst));
            continue;
        }
        dst->channel_count  = ah.channel_count;
        dst->keyframe_count = ah.keyframe_count;
        dst->duration       = ah.duration > 1e-4f ? ah.duration : 1.0f;
        dst->looping        = ah.looping;

        MalphasAnimClipDesc* cd = &sk->clip_descs[sk->clip_count];
        cd->channels_ptr   = (uint64_t)(uintptr_t)dst->channels;
        cd->times_ptr      = (uint64_t)(uintptr_t)dst->times;
        cd->values_ptr     = (uint64_t)(uintptr_t)dst->values;
        cd->channel_count  = dst->channel_count;
        cd->keyframe_count = dst->keyframe_count;
        cd->duration       = dst->duration;
        cd->looping        = dst->looping;
        sk->clip_count++;
    }

    if (sk->mesh_count > 0u) {
        fprintf(stderr, "malphas-skin: loaded %u animated mesh(es) (clips=%u morphs0=%u dur0=%.2fs)\n",
                sk->mesh_count, sk->clip_count, sk->meshes[0].morph_target_count,
                sk->clip_count > 0u ? sk->clips[0].duration : 0.0f);
    }
    r->render_table.skin_generation++;
    return (int32_t)sk->mesh_count;
}

uint32_t malphas_vk_skin_active_count(const MalphasVkRenderer* r) {
    return (r && r->skin && r->skin->pipe) ? r->skin->mesh_count : 0u;
}

static void skin_eval_palette(const SkinnedMeshSlot* m, const SkinClipData* clip, float t, float* pal_out) {
    float local_trs[MALPHAS_SKIN_MAX_BONES * 10u];
    float global_mat[MALPHAS_SKIN_MAX_BONES * 12u];
    float palette[MALPHAS_SKIN_MAX_BONES * 12u];
    const uint32_t nb = m->joint_count;
    memcpy(local_trs, m->bind_trs, (size_t)nb * 10u * sizeof(float));
    for (uint32_t c = 0u; clip && c < clip->channel_count; ++c) {
        const ManimChannel16* ch = &clip->channels[c];
        if (ch->joint_index >= nb) continue;
        float v[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
        sample_clip_channel(clip, ch, t, v);
        float* dst = local_trs + (size_t)ch->joint_index * 10u;
        if (ch->target_path == 0u)      { dst[0] = v[0]; dst[1] = v[1]; dst[2] = v[2]; }
        else if (ch->target_path == 1u) { dst[3] = v[0]; dst[4] = v[1]; dst[5] = v[2]; dst[6] = v[3]; }
        else if (ch->target_path == 2u) { dst[7] = v[0]; dst[8] = v[1]; dst[9] = v[2]; }
    }
    for (uint32_t b = 0u; b < nb; ++b) {
        float lmat[12];
        mat3x4_from_trs(local_trs + (size_t)b * 10u, lmat);
        const int32_t par = m->parents[b];
        if (par >= 0 && (uint32_t)par < b) {
            mat3x4_mul(global_mat + (size_t)par * 12u, lmat, global_mat + (size_t)b * 12u);
        } else {
            memcpy(global_mat + (size_t)b * 12u, lmat, 12u * sizeof(float));
        }
        mat3x4_mul(global_mat + (size_t)b * 12u, m->inv_bind + (size_t)b * 12u, palette + (size_t)b * 12u);
    }
    memcpy(pal_out, palette, (size_t)nb * 12u * sizeof(float)); /* mapped VRAM is write-combined */
}

static void skin_dispatch(MalphasVkRenderer* r, VkCommandBuffer cb, const SkinnedMeshSlot* m, uint32_t fi, const SkinClipData* clip, float t) {
    const uint32_t nb = m->joint_count;
    if (nb > 0u) {
        float* pal_out = (float*)m->buf_palette[fi].mapped;
        if (m->ext_palette_bones > 0u) {
            memcpy(pal_out, m->ext_palette, (size_t)m->ext_palette_bones * 12u * sizeof(float));
        } else {
            skin_eval_palette(m, clip, t, pal_out);
        }
    }

    SkinPush128 push;
    memset(&push, 0, sizeof(push));
    push.bda_rest_pos     = m->buf_rest_pos.bda;
    push.bda_rest_attr    = m->buf_rest_attr.bda;
    push.bda_skin_verts   = m->buf_skin_verts.bda;
    push.bda_bone_palette = nb > 0u ? m->buf_palette[fi].bda : 0ULL;
    push.bda_dst_pos      = m->dst_pos_bda;
    push.bda_dst_attr     = m->dst_attr_bda;
    push.bda_morph_pos    = m->buf_morph_pos.bda;
    push.bda_morph_nrm    = m->buf_morph_nrm.bda;
    push.vertex_count     = m->vertex_count;
    push.bone_count       = nb;
    push.morph_count      = m->morph_target_count;
    memcpy(push.morph_weights, m->morph_weights, sizeof(push.morph_weights));
    r->cmd_push_constants(cb, r->skin->pipe_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, sizeof(push), &push);
    r->cmd_dispatch(cb, (m->vertex_count + 63u) / 64u, 1u, 1u);
}

static void skin_barrier(MalphasVkRenderer* r, VkCommandBuffer cb) {
    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT |
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT
    };
    if (r->rt_enabled) { /* BLAS refit input */
        mb.dstStageMask  |= VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
        mb.dstAccessMask |= VK_ACCESS_2_SHADER_READ_BIT;
    }
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);
}

static SkinnedMeshSlot* skin_pose_at(MalphasVkRenderer* r, uint32_t pose) {
    if (!r || !r->skin || pose >= SKIN_POSES) return NULL;
    SkinnedMeshSlot* m = &r->skin->meshes[pose];
    /* A mesh that failed to load can leave its size in the slot after the last. */
    return (pose < MALPHAS_SKIN_MAX_SLOTS ? pose < r->skin->mesh_count : m->vertex_count > 0u) ? m : NULL;
}

/* What a list changes, beside the live entries until all of it exists. */
typedef struct SkinStage {
    SkinnedMeshSlot poses[MALPHAS_SKIN_MAX_INSTANCES];
    PosedBlas       blas[MALPHAS_SKIN_MAX_INSTANCES];
} SkinStage;

static int32_t skin_create_instance(MalphasVkRenderer* r, uint32_t slot, uint32_t entry, SkinnedMeshSlot* out) {
    const VkFlags dev_loc = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags ssbo    = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags rt_in   = r->rt_enabled ? VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR : 0u;
    *out = r->skin->meshes[slot];
    out->slot              = slot;
    out->mesh_index        = FIRST_POSED_MESH + entry;
    out->ext_palette       = NULL;
    out->ext_palette_bones = 0u;
    out->pose_changed      = 1u;
    memset(out->buf_palette, 0, sizeof(out->buf_palette));
    const VkDeviceSize vc = out->vertex_count, palette = (VkDeviceSize)out->joint_count * 48ULL;
    if (malphas_vk_create_bda_buffer_ex(r, vc * 12ULL, ssbo | rt_in, dev_loc, dev_loc, 0u, &out->buf_pos) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, vc * sizeof(GpuVertexAttr32), ssbo, dev_loc, dev_loc, 0u, &out->buf_attr) != 0) return -2;
    for (uint32_t f = 0u; palette && f < FRAMES_IN_FLIGHT; ++f) {
        if (skin_create_buffer(r, palette, &out->buf_palette[f]) != 0) return -2;
    }
    out->dst_pos_bda  = out->buf_pos.bda;
    out->dst_attr_bda = out->buf_attr.bda;
    return 0;
}

/* The row of a slot with the vertices of the instance. A hole shows mesh 0, as any unused row. */
static GpuMeshAsset skin_mesh_row(const MalphasVkRenderer* r, const SkinnedMeshSlot* m, uint32_t* source) {
    *source = m->vertex_count ? r->skin->meshes[m->slot].mesh_index : 0u;
    GpuMeshAsset row = ((const GpuMeshAsset*)r->buf_mesh_assets.mapped)[*source];
    if (m->vertex_count) {
        row.vertex_pos_bda  = m->dst_pos_bda;
        row.vertex_attr_bda = m->dst_attr_bda;
    }
    return row;
}

/* Poses the new instances once, because their BLASes are built from those vertices. The queue is idle. */
static int32_t skin_build_blases(MalphasVkRenderer* r, SkinStage* next, uint32_t count) {
    const struct MalphasVkSkin* sk = r->skin;
    VkCommandBuffer cb = r->cmd_buf[0];
    BdaBuffer scratch = {0};
    const VkCommandBufferBeginInfo begin = {
        VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
    };
    r->reset_cmd_buf(cb, 0u);
    if (r->begin_cmd_buf(cb, &begin) != VK_SUCCESS) return -2;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sk->pipe);
    for (uint32_t i = 0u; i < count; ++i) {
        PosedBlas* b = &next->blas[i];
        b->asset        = skin_mesh_row(r, &next->poses[i], &b->source_mesh);
        b->vertex_count = next->poses[i].vertex_count;
        skin_dispatch(r, cb, &next->poses[i], 0u, sk->clip_count > 0u ? &sk->clips[0] : NULL, 0.0f);
    }
    skin_barrier(r, cb);
    int32_t rc = malphas_vk_rt_build_posed(r, cb, next->blas, count, &scratch);
    const VkSubmitInfo submit = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1u, .pCommandBuffers = &cb };
    if (r->end_cmd_buf(cb) != VK_SUCCESS) rc = -2;
    if (rc == 0 && (r->queue_submit(r->queue, 1u, &submit, 0) != VK_SUCCESS || r->device_wait_idle(r->device) != VK_SUCCESS)) rc = -2;
    malphas_vk_destroy_bda_buffer(r, &scratch);
    return rc;
}

static int32_t skin_set_instances(MalphasVkRenderer* r, const uint32_t* slots, uint32_t count, uint32_t* out_first_mesh) {
    struct MalphasVkSkin* sk = r->skin;
    const uint32_t active = malphas_vk_skin_active_count(r);
    uint32_t added = 0u, changed = 0u, entry[MALPHAS_SKIN_MAX_INSTANCES]; /* the new poses, then the holes */
    if (count > MALPHAS_SKIN_MAX_INSTANCES) return -1;
    for (uint32_t i = 0u; i < count; ++i) {
        if (slots[i] != MALPHAS_SKIN_NO_SLOT && slots[i] >= active) return -1;
    }
    for (uint32_t hole = 0u; sk && hole < 2u; ++hole) {
        for (uint32_t i = 0u; i < MALPHAS_SKIN_MAX_INSTANCES; ++i) {
            const SkinnedMeshSlot* m = &sk->meshes[MALPHAS_SKIN_MAX_SLOTS + i];
            const uint32_t want = i < count ? slots[i] : MALPHAS_SKIN_NO_SLOT;
            if ((want == MALPHAS_SKIN_NO_SLOT ? 1u : 0u) != hole || want == (m->vertex_count ? m->slot : MALPHAS_SKIN_NO_SLOT)) continue;
            entry[changed++] = i;
            added += !hole;
        }
    }
    if (changed > 0u) {
        if (r->mesh_count > FIRST_POSED_MESH) return -2;
        SkinStage* next = (SkinStage*)calloc(1u, sizeof(*next));
        if (!next) return -2;
        int32_t rc = 0;
        for (uint32_t k = 0u; rc == 0 && k < added; ++k) rc = skin_create_instance(r, slots[entry[k]], entry[k], &next->poses[k]);
        const int has_blas = r->rt_enabled && r->rt_blas_count > 0u;
        if (rc == 0 && r->device_wait_idle(r->device) != VK_SUCCESS) rc = -2; /* frames in flight read the rows */
        if (rc == 0 && has_blas && added > 0u) rc = skin_build_blases(r, next, added);
        for (uint32_t k = 0u; k < changed; ++k) {
            const uint32_t mesh = FIRST_POSED_MESH + entry[k];
            SkinnedMeshSlot* live = &sk->meshes[MALPHAS_SKIN_MAX_SLOTS + entry[k]];
            if (rc == 0) {
                const SkinnedMeshSlot old = *live;
                uint32_t source;
                *live = next->poses[k];
                next->poses[k] = old;
                ((GpuMeshAsset*)r->buf_mesh_assets.mapped)[mesh] = skin_mesh_row(r, live, &source);
                r->mesh_vcounts[mesh]    = r->mesh_vcounts[source];
                r->mesh_bounds[mesh]     = r->mesh_bounds[source];
                r->mesh_alpha_mask[mesh] = r->mesh_alpha_mask[source];
                if (has_blas) malphas_vk_rt_swap_posed(r, mesh, &next->blas[k]);
            }
            skin_destroy_instance(r, &next->poses[k]);
            malphas_vk_rt_destroy_posed(r, &next->blas[k]);
        }
        free(next);
        if (rc != 0) return rc;
    }
    *out_first_mesh = FIRST_POSED_MESH;
    return 0;
}

/* ---- MalphasHostRenderTable services (core-driven skeletal animation) ---- */

static int32_t render_skin_describe(void* ctx, uint32_t slot, void* out_desc_56b) {
    const MalphasVkRenderer* r = (const MalphasVkRenderer*)ctx;
    if (!out_desc_56b || slot >= malphas_vk_skin_active_count(r)) return -1;
    const SkinnedMeshSlot* m = &r->skin->meshes[slot];
    MalphasSkinDesc d;
    memset(&d, 0, sizeof(d));
    d.mesh_index         = m->mesh_index;
    d.joint_count        = m->joint_count;
    d.vertex_count       = m->vertex_count;
    d.generation         = (uint32_t)r->render_table.skin_generation;
    d.parents_ptr        = (uint64_t)(uintptr_t)m->parents;
    d.inv_bind_ptr       = (uint64_t)(uintptr_t)m->inv_bind;
    d.bind_trs_ptr       = (uint64_t)(uintptr_t)m->bind_trs;
    d.clip_count         = r->skin->clip_count;
    d.morph_target_count = m->morph_target_count;
    d.clips_ptr          = r->skin->clip_count > 0u ? (uint64_t)(uintptr_t)r->skin->clip_descs : 0ULL;
    memcpy(out_desc_56b, &d, sizeof(d));
    return 0;
}

static int32_t render_skin_set_instances(void* ctx, const uint32_t* slots, uint32_t count, uint32_t* out_first_mesh) {
    return skin_set_instances((MalphasVkRenderer*)ctx, slots, count, out_first_mesh);
}

static int32_t render_skin_set_palette(void* ctx, uint32_t slot, const float* rows_3x4, uint32_t bone_count) {
    return malphas_vk_skin_set_external_palette((MalphasVkRenderer*)ctx, slot, rows_3x4, bone_count);
}

static int32_t render_skin_set_morph_weights(void* ctx, uint32_t slot, const float* weights, uint32_t target_count) {
    return malphas_vk_skin_set_morph_weights((MalphasVkRenderer*)ctx, slot, weights, target_count);
}

void* malphas_vk_renderer_render_table_ptr(void* renderer, MalphasImportGlbFn import_glb) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return NULL;
    r->render_table.ctx                    = r;
    r->render_table.skin_set_instances     = render_skin_set_instances;
    r->render_table.skin_describe          = render_skin_describe;
    r->render_table.skin_set_palette       = render_skin_set_palette;
    r->render_table.skin_set_morph_weights = render_skin_set_morph_weights;
    r->render_table.import_glb             = import_glb;
    return &r->render_table;
}

int32_t malphas_vk_skin_set_morph_weights(
    MalphasVkRenderer* r,
    uint32_t           pose,
    const float*       weights,
    uint32_t           target_count
) {
    SkinnedMeshSlot* m = skin_pose_at(r, pose);
    if (!m) return -1;
    float next[MALPHAS_SKIN_MAX_MORPHS];
    memset(next, 0, sizeof(next));
    if (weights && target_count > 0u) {
        const uint32_t lim = target_count < MALPHAS_SKIN_MAX_MORPHS ? target_count : MALPHAS_SKIN_MAX_MORPHS;
        memcpy(next, m->morph_weights, sizeof(next));
        for (uint32_t t = 0u; t < lim; ++t) {
            float w = weights[t];
            if (w < -2.0f) w = -2.0f;
            if (w >  2.0f) w =  2.0f;
            next[t] = w;
        }
    }
    if (memcmp(next, m->morph_weights, sizeof(next)) != 0) {
        memcpy(m->morph_weights, next, sizeof(next));
        m->pose_changed = 1u;
    }
    return 0;
}

int32_t malphas_vk_skin_set_external_palette(
    MalphasVkRenderer* r,
    uint32_t           pose,
    const float*       mat3x4_12f,
    uint32_t           bone_count
) {
    SkinnedMeshSlot* m = skin_pose_at(r, pose);
    if (!m) return -1;
    if (!mat3x4_12f || bone_count == 0u) {
        if (m->ext_palette_bones > 0u) m->pose_changed = 1u;
        m->ext_palette_bones = 0u;
        return 0;
    }
    const uint32_t nb = bone_count < m->joint_count ? bone_count : m->joint_count;
    if (!m->ext_palette) {
        m->ext_palette = (float*)malloc((size_t)m->joint_count * 12u * sizeof(float));
        if (!m->ext_palette) return -2;
    }
    const size_t bytes = (size_t)nb * 12u * sizeof(float);
    if (nb == m->ext_palette_bones && memcmp(m->ext_palette, mat3x4_12f, bytes) == 0) return 0;
    memcpy(m->ext_palette, mat3x4_12f, bytes);
    m->pose_changed = 1u;
    if (m->ext_palette_bones == 0u) {
        fprintf(stderr, "malphas-skin: pose %u now driven by the core (%u bones)\n", pose, nb);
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

    const SkinClipData* clip0 = (sk->clip_count > 0u) ? &sk->clips[0] : NULL;
    float t_eval = time_sec;
    if (clip0 && clip0->duration > 1e-4f) {
        t_eval = fmodf(time_sec, clip0->duration);
        if (t_eval < 0.0f) t_eval += clip0->duration;
    }

    /* The vertex buffers keep the pose of the previous frame unless its command buffer was never submitted. */
    const uint32_t held = sk->recorded_fi != fi && r->frame_submitted[sk->recorded_fi];
    uint32_t posed[SKIN_POSES];
    uint32_t posed_count = 0u;
    sk->recorded_fi = fi;
    for (uint32_t i = 0u; i < SKIN_POSES; ++i) {
        SkinnedMeshSlot* m = skin_pose_at(r, i);
        if (!m) continue;
        const uint32_t clip_driven = m->joint_count > 0u && m->ext_palette_bones == 0u && clip0;
        if (held && !m->pose_changed && !clip_driven) continue;
        m->pose_changed = 0u;
        if (posed_count == 0u) r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sk->pipe);
        posed[posed_count++] = m->mesh_index;
        skin_dispatch(r, cb, m, fi, clip0, t_eval);
    }
    if (posed_count == 0u) return;
    skin_barrier(r, cb);

    /* Dynamic GPU BLAS refit so HW RT shadows, RTAO, and reflections see live deformed vertices */
    malphas_vk_rt_refit_blases(r, cb, posed, posed_count);
}

#else

typedef int malphas_vk_skin_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
