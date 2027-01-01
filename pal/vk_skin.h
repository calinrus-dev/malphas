#ifndef MALPHAS_VK_SKIN_H
#define MALPHAS_VK_SKIN_H

/*
 * Sirius GPU Linear Blend Skinning & Skeletal Animation Runtime (MSKIN001 / MANIM001).
 * Evaluates glTF 2.0 bone hierarchies + keyframes and dispatches skinning.comp.spv
 * directly into live GpuMeshAsset vertex buffers before culling and VisBuffer rasterization.
 */
#include "malphas_abi.h"
#include "vk_mesh.h"
#include "vk_types.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_SKIN_MAX_BONES   256u
#define MALPHAS_SKIN_MAX_CLIPS   16u
#define MALPHAS_SKIN_MAX_MORPHS  8u

typedef struct MmorphHeader32 {
    uint64_t magic;        /* "MMORP001" */
    uint32_t version;
    uint32_t mesh_index;
    uint32_t target_count;
    uint32_t vertex_count;
    uint32_t flags;
    uint32_t reserved;
} MmorphHeader32;
MALPHAS_STATIC_ASSERT(sizeof(MmorphHeader32) == 32, "MmorphHeader32 must be 32 bytes");

typedef struct MskinHeader32 {
    uint64_t magic;        /* "MSKIN001" */
    uint32_t version;
    uint32_t mesh_index;
    uint32_t joint_count;
    uint32_t vertex_count;
    uint32_t flags;
    uint32_t reserved;
} MskinHeader32;
MALPHAS_STATIC_ASSERT(sizeof(MskinHeader32) == 32, "MskinHeader32 must be 32 bytes");

typedef struct GpuSkinVertex16 {
    uint16_t joints[4];
    uint16_t weights[4];
} GpuSkinVertex16;
MALPHAS_STATIC_ASSERT(sizeof(GpuSkinVertex16) == 16, "GpuSkinVertex16 must be 16 bytes");

typedef struct ManimHeader32 {
    uint64_t magic;        /* "MANIM001" */
    uint32_t version;
    uint32_t channel_count;
    uint32_t keyframe_count;
    float    duration;
    uint32_t looping;
    uint32_t reserved;
} ManimHeader32;
MALPHAS_STATIC_ASSERT(sizeof(ManimHeader32) == 32, "ManimHeader32 must be 32 bytes");

typedef struct ManimChannel16 {
    uint32_t joint_index;  /* of paths 3 and 4, the mesh index in the pack */
    uint32_t target_path;  /* 0 = translation, 1 = rotation, 2 = scale, 3 = morph weights 0-3, 4 = morph weights 4-7 */
    uint32_t key_offset;
    uint32_t key_count;
} ManimChannel16;
MALPHAS_STATIC_ASSERT(sizeof(ManimChannel16) == 16, "ManimChannel16 must be 16 bytes");

static inline int32_t malphas_manim_channel_valid(const ManimChannel16* ch, uint32_t keyframe_count) {
    if (!ch || ch->target_path > 4u || ch->key_count == 0u) return 0;
    if (ch->key_count > keyframe_count || ch->key_offset > keyframe_count - ch->key_count) return 0;
    return 1;
}

struct MalphasVkRenderer;

int32_t  malphas_vk_skin_create_pipeline(struct MalphasVkRenderer* r, const char* shader_dir);
void     malphas_vk_skin_destroy_pipeline(struct MalphasVkRenderer* r);
int32_t  malphas_vk_skin_load_from_mpak(struct MalphasVkRenderer* r, const MalphasMpakView* mpak);
void     malphas_vk_skin_unload(struct MalphasVkRenderer* r);
void     malphas_vk_skin_destroy(struct MalphasVkRenderer* r);
uint32_t malphas_vk_skin_active_count(const struct MalphasVkRenderer* r);
int32_t  malphas_vk_skin_set_external_palette(
    struct MalphasVkRenderer* r,
    uint32_t                  pose,
    const float*              mat3x4_12f,
    uint32_t                  bone_count
);
int32_t  malphas_vk_skin_set_morph_weights(
    struct MalphasVkRenderer* r,
    uint32_t                  pose,
    const float*              weights,
    uint32_t                  target_count
);
void     malphas_vk_skin_record(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    uint32_t                  fi,
    float                     time_sec
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_SKIN_H */
