#ifndef MALPHAS_VK_TAA_POST_H
#define MALPHAS_VK_TAA_POST_H

/*
 * SiriusPost: Temporal Anti-Aliasing (1080p B10G11R11), 5-Mip Dual-Filter Kawase
 * Physical Bloom, 256-Bin Log-Luminance Auto-Exposure, and 270p Volumetric Sun Shafts.
 * Zero C ABI churn: binds through FrameExt320GPU slots and BDA pointers.
 */
#include "malphas_abi.h"
#include "vk_types.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef VK_ATTACHMENT_LOAD_OP_DONT_CARE
  #define VK_ATTACHMENT_LOAD_OP_DONT_CARE 2
#endif

#define MALPHAS_BLOOM_MIPS 5u

typedef struct AutoExposureStateGPU {
    uint32_t hist[256];
    float    avg_lum;
    float    adapted_ev;
    float    exp_mul;
    float    initialized;
} AutoExposureStateGPU;
MALPHAS_STATIC_ASSERT(sizeof(AutoExposureStateGPU) == 1040, "AutoExposureStateGPU must be 1040 bytes");

typedef struct TaaPostPush128GPU {
    uint64_t bda_camera;
    uint64_t bda_sirius_globals;
    uint64_t bda_auto_exposure;
    uint64_t bda_sdf_clipmap;
    uint32_t vp_xy_packed;
    uint32_t vp_wh_packed;
    uint32_t dst_wh_packed;
    uint32_t src_wh_packed;
    uint32_t src_tex_slot;
    uint32_t aux_tex_slot;
    uint32_t motion_tex_slot;
    uint32_t depth_tex_slot;
    uint32_t dst_img_slot;
    uint32_t frame_index;
    uint32_t fb_width;
    uint32_t fb_height;
    uint32_t flags;
    uint32_t pass_idx;
    float    sun_dir[3];
    float    dt_seconds; /* volumetrics: the time of all frames so far */
    float    param0;
    float    param1;
    uint64_t bda_inst_meta;
    uint64_t bda_mesh_assets;
} TaaPostPush128GPU;
MALPHAS_STATIC_ASSERT(sizeof(TaaPostPush128GPU) == 128, "TaaPostPush128GPU must be 128 bytes");

MALPHAS_STATIC_ASSERT(offsetof(TaaPostPush128GPU, bda_inst_meta) == 112, "Volumetric metadata offset");
MALPHAS_STATIC_ASSERT(offsetof(TaaPostPush128GPU, bda_mesh_assets) == 120, "Volumetric mesh offset");

struct MalphasVkRenderer;

int32_t  malphas_vk_taa_create_pipelines(struct MalphasVkRenderer* r, const char* shader_dir);
void     malphas_vk_taa_destroy_pipelines(struct MalphasVkRenderer* r);
int32_t  malphas_vk_taa_resize(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h);
void     malphas_vk_taa_destroy_screen(struct MalphasVkRenderer* r);
void     malphas_vk_taa_destroy(struct MalphasVkRenderer* r);

uint32_t malphas_vk_taa_is_ready(const struct MalphasVkRenderer* r);
uint32_t malphas_vk_taa_out_slot(const struct MalphasVkRenderer* r, uint64_t frame_index);
/* What the frame before this one resolved. Invalid until there is one of this size. */
uint32_t malphas_vk_taa_history_slot(const struct MalphasVkRenderer* r, uint64_t frame_index);
uint32_t malphas_vk_taa_bloom_slot(const struct MalphasVkRenderer* r);
uint32_t malphas_vk_taa_vol_slot(const struct MalphasVkRenderer* r, uint64_t frame_index);
uint64_t malphas_vk_taa_exposure_bda(const struct MalphasVkRenderer* r);

void malphas_vk_taa_record_volumetrics(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

void malphas_vk_taa_record_taa(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

void malphas_vk_taa_record_bloom(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

void malphas_vk_taa_record_exposure(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_TAA_POST_H */
