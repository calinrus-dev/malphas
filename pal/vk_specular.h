#ifndef MALPHAS_VK_SPECULAR_H
#define MALPHAS_VK_SPECULAR_H

/*
 * SiriusSpecular: Half-Res Area Sun Shadow + RTAO/GTAO, Heitz GGX VNDF RT / Hi-Z SSR Reflections,
 * and Forward Translucent/Glass Pass over Visibility Buffer depth.
 * Zero C ABI churn: binds via FrameExt320GPU slots and BDA pointers.
 */
#include "malphas_abi.h"
#include "vk_types.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SpecularPush128GPU {
    uint64_t bda_camera;
    uint64_t bda_instances;
    uint64_t bda_inst_meta;
    uint64_t bda_light_guides;
    uint64_t bda_mesh_assets;
    uint64_t bda_sdf_clipmap;
    uint64_t bda_sirius_globals;
    uint64_t bda_aux0;       /* shadow_curr / spec_src_bda */
    uint64_t bda_aux1;       /* shadow_prev / shadow_out */
    uint32_t vp_xy_packed;
    uint32_t vp_wh_packed;
    uint32_t half_wh_packed;
    uint32_t frame_index;
    uint32_t hiz_tex_slot;
    uint32_t history_tex_slot; /* specular trace: the color that the last frame resolved */
    uint32_t src_img_slot;
    uint32_t dst_img_slot;
    float    sun_dir[3];
    uint32_t flags;          /* bit0: rt_enabled, bit1: outdoor, bit2: initialized, bits8..15: pass/step */
    uint32_t fb_width;
    uint32_t fb_height;
} SpecularPush128GPU;
MALPHAS_STATIC_ASSERT(sizeof(SpecularPush128GPU) == 128, "SpecularPush128GPU must be 128 bytes");

struct MalphasVkRenderer;

int32_t  malphas_vk_spec_create_pipelines(struct MalphasVkRenderer* r, const char* shader_dir);
void     malphas_vk_spec_destroy_pipelines(struct MalphasVkRenderer* r);
int32_t  malphas_vk_spec_resize(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h);
void     malphas_vk_spec_destroy_screen(struct MalphasVkRenderer* r);
void     malphas_vk_spec_destroy(struct MalphasVkRenderer* r);

/* Drops what the forward pass remembers of the mesh pool. */
void     malphas_vk_spec_forget_pool(struct MalphasVkRenderer* r);

uint32_t malphas_vk_spec_is_ready(const struct MalphasVkRenderer* r);
uint64_t malphas_vk_spec_shadow_hist_bda(const struct MalphasVkRenderer* r, uint64_t frame_index);
uint64_t malphas_vk_spec_shadow_out_bda(const struct MalphasVkRenderer* r);
uint32_t malphas_vk_spec_tex_slot(const struct MalphasVkRenderer* r);

/* Each pass needs a compute barrier after the one it reads: trace, then filter; trace, then denoise. */
void malphas_vk_spec_record_shadow_trace(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame
);

void malphas_vk_spec_record_shadow_filter(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame
);

void malphas_vk_spec_record_specular_trace(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame
);

void malphas_vk_spec_record_specular_denoise(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    const MalphasFrameState*  frame
);

void malphas_vk_spec_record_forward_alpha(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    const void*               pc_128,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_SPECULAR_H */
