#ifndef MALPHAS_VK_SKIN_INTERNAL_H
#define MALPHAS_VK_SKIN_INTERNAL_H

/* Skin slots and instances, shared by pal/vk_skin.c and pal/vk_skin_instances.c. */
#include "vk_internal.h"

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
    float     baked_weights[MALPHAS_SKIN_MAX_MORPHS]; /* those of the pack, which no upload changes */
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

int32_t malphas_vk_skin_create_buffer(MalphasVkRenderer* r, VkDeviceSize size, BdaBuffer* out);
void    malphas_vk_skin_destroy_instance(MalphasVkRenderer* r, SkinnedMeshSlot* m);
void    malphas_vk_skin_dispatch(
    MalphasVkRenderer* r, VkCommandBuffer cb, const SkinnedMeshSlot* m, uint32_t fi, const SkinClipData* clip, float t
);
void    malphas_vk_skin_barrier(MalphasVkRenderer* r, VkCommandBuffer cb);

#endif /* MALPHAS_VK_SKIN_INTERNAL_H */
