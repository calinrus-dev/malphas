#ifndef MALPHAS_VK_POST_H
#define MALPHAS_VK_POST_H

/*
 * SiriusCore HDR Post, Motion Vectors, Half-Res G-Buffer & FrameExt320 Manager.
 * Zero C ABI churn: FrameExt320GPU is bound internally via SiriusGlobalsGPU::bda_radiance_staging.
 */
#include "malphas_abi.h"
#include "vk_types.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef VK_FORMAT_R8G8B8A8_SRGB
  #define VK_FORMAT_R8G8B8A8_SRGB 43
#endif
#ifndef VK_FORMAT_B8G8R8A8_SRGB
  #define VK_FORMAT_B8G8R8A8_SRGB 50
#endif
#ifndef VK_FORMAT_R16G16_SFLOAT
  #define VK_FORMAT_R16G16_SFLOAT 83
#endif
#ifndef VK_FORMAT_R16G16B16A16_SFLOAT
  #define VK_FORMAT_R16G16B16A16_SFLOAT 97
#endif
#ifndef VK_FORMAT_B10G11R11_UFLOAT_PACK32
  #define VK_FORMAT_B10G11R11_UFLOAT_PACK32 122
#endif

typedef struct FrameExt320GPU {
    float    unjit_view_proj[16];       /* +0   */
    float    inv_unjit_view_proj[16];   /* +64  */
    float    prev_vp_from_curr_cam[16]; /* +128 */
    float    jitter_ndc[2];             /* +192 */
    float    prev_jitter_ndc[2];        /* +200 */
    uint32_t swap_is_srgb;              /* +208 */
    uint32_t emissive_tri_count;        /* +212 */
    uint32_t hdr_tex_slot;              /* +216 */
    uint32_t motion_tex_slot;           /* +220 */
    uint32_t spec_tex_slot;             /* +224 */
    uint32_t vol_tex_slot;              /* +228 */
    uint32_t bloom_tex_slot;            /* +232 */
    uint32_t flags;                     /* +236 */
    uint64_t bda_half_gbuf_curr;        /* +240 */
    uint64_t bda_half_gbuf_prev;        /* +248 */
    uint64_t bda_shadow_ao_hist;        /* +256 */
    uint64_t bda_shadow_ao_scratch;     /* +264 */
    uint64_t bda_spec_hist;             /* +272 */
    uint64_t bda_emissive_tris;         /* +280 */
    uint64_t bda_auto_exposure;         /* +288 */
    uint64_t bda_prev_inst_xform;       /* +296 */
    uint32_t half_w;                    /* +304 */
    uint32_t half_h;                    /* +308 */
    uint32_t pad[2];                    /* +312 */
} FrameExt320GPU;
MALPHAS_STATIC_ASSERT(sizeof(FrameExt320GPU) == 320, "FrameExt320GPU must be 320 bytes");

struct MalphasVkRenderer;

int32_t     malphas_vk_post_create_pipelines(struct MalphasVkRenderer* r, const char* shader_dir);
void        malphas_vk_post_destroy_pipelines(struct MalphasVkRenderer* r);
int32_t     malphas_vk_post_resize(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h);
void        malphas_vk_post_destroy_screen(struct MalphasVkRenderer* r);
void        malphas_vk_post_destroy(struct MalphasVkRenderer* r);

int32_t     malphas_vk_post_hdr_format(const struct MalphasVkRenderer* r);
VkImage     malphas_vk_post_hdr_image(const struct MalphasVkRenderer* r);
VkImageView malphas_vk_post_hdr_view(const struct MalphasVkRenderer* r);
VkImage     malphas_vk_post_motion_image(const struct MalphasVkRenderer* r);
VkImageView malphas_vk_post_motion_view(const struct MalphasVkRenderer* r);
uint32_t    malphas_vk_post_raw_hdr_slot(const struct MalphasVkRenderer* r);
uint32_t    malphas_vk_post_motion_slot(const struct MalphasVkRenderer* r);
uint32_t    malphas_vk_post_is_ready(const struct MalphasVkRenderer* r);

uint64_t malphas_vk_post_update_frame_ext(
    struct MalphasVkRenderer* r,
    uint32_t                  fi,
    void*                     camera_96b,
    uint64_t                  frame_index,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

void malphas_vk_post_record_motion(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

void malphas_vk_post_record_half_gbuf(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128
);

void malphas_vk_post_record_tonemap(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    uint32_t                  img_idx,
    const void*               pc_128,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_POST_H */
