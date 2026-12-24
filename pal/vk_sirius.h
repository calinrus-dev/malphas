#ifndef MALPHAS_VK_SIRIUS_H
#define MALPHAS_VK_SIRIUS_H

/*
 * Sirius Vulkan 1.3 Compute Backend:
 *   - Tier 0 incremental 128^3 3-cascade Global SDF Clipmap (18.0 MiB BDA buffer: SNORM8 distances and instance slots)
 *   - Half-res ReSTIR DI + Guided ReSTIR PT ping-pong 32B reservoir buffers
 *   - Half-res spatiotemporal variance-guided bilateral denoiser -> global bindless GI texture
 */
#include "malphas_abi.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_SDF_CLIPMAP_DIM        128u
#define MALPHAS_SDF_BASE_VOXEL_M       0.125f
#define MALPHAS_SDF_CLIPMAP_VOXELS     (3ULL * 128ULL * 128ULL * 128ULL)
#define MALPHAS_SDF_CLIPMAP_BYTES      (64ULL + 3ULL * MALPHAS_SDF_CLIPMAP_VOXELS) /* a distance byte and a 16-bit slot */
#define MALPHAS_MAX_EMISSIVE_TRIS      65536u
#define MALPHAS_SIRIUS_LIGHT_TILES     128u
#define MALPHAS_SIRIUS_LIGHT_TILE_SIZE 512u
#define MALPHAS_SIRIUS_LIGHT_SAMPLES   (MALPHAS_SIRIUS_LIGHT_TILES * MALPHAS_SIRIUS_LIGHT_TILE_SIZE)

typedef struct SiriusLightSample32GPU {
    float    pos[3];
    uint32_t normal_oct;
    uint32_t rad_rgb9e5;
    float    inv_pdf_area;
    float    pdf_area;
    uint32_t flags;
} SiriusLightSample32GPU;
MALPHAS_STATIC_ASSERT(sizeof(SiriusLightSample32GPU) == 32, "SiriusLightSample32GPU must be 32 bytes");

typedef struct SiriusLightTilePush64GPU {
    uint64_t bda_instances;
    uint64_t bda_inst_meta;
    uint64_t bda_mesh_assets;
    uint64_t bda_sirius_globals;
    uint64_t bda_emissive_tris;
    uint64_t bda_light_tiles;
    uint32_t emissive_tri_count;
    uint32_t total_samples;
    uint32_t frame_index;
    uint32_t pad0;
} SiriusLightTilePush64GPU;
MALPHAS_STATIC_ASSERT(sizeof(SiriusLightTilePush64GPU) == 64, "SiriusLightTilePush64GPU must be 64 bytes");

typedef struct EmissiveTri32GPU {
    uint32_t inst_idx;
    uint32_t prim_id;
    uint32_t mat_idx;
    uint32_t alias_idx;
    float    prob;
    float    area;
    float    power;
    float    inv_total_power;
} EmissiveTri32GPU;
MALPHAS_STATIC_ASSERT(sizeof(EmissiveTri32GPU) == 32, "EmissiveTri32GPU must be 32 bytes");

typedef struct SdfUpdatePush64GPU {
    uint64_t bda_sdf_clipmap;
    uint64_t bda_instances;
    uint64_t bda_inst_meta;
    uint64_t bda_mesh_assets;
    float    origin[3];
    float    base_voxel_size;
    uint32_t active_instances;
    uint32_t slice_start;
    uint32_t slice_count;
    uint32_t slice_axis;
} SdfUpdatePush64GPU;
MALPHAS_STATIC_ASSERT(sizeof(SdfUpdatePush64GPU) == 64, "SdfUpdatePush64GPU must be 64 bytes");

typedef struct SiriusRestirPush128GPU {
    uint64_t bda_camera;
    uint64_t bda_instances;
    uint64_t bda_inst_meta;
    uint64_t bda_light_guides;
    uint64_t bda_mesh_assets;
    uint64_t bda_sdf_clipmap;
    uint64_t bda_sirius_globals;
    uint64_t bda_res_curr;
    uint64_t bda_res_prev;
    uint32_t vp_xy_packed;
    uint32_t vp_wh_packed;
    uint32_t half_wh_packed;
    uint32_t frame_index;
    uint32_t bucket_mask;
    float    sun_dir[3];
    uint32_t flags;
    uint32_t fb_width;
    uint32_t fb_height;
    uint32_t light_tiles_lo;
    uint32_t light_tiles_hi;
    uint32_t light_tile_cfg;
} SiriusRestirPush128GPU;
MALPHAS_STATIC_ASSERT(sizeof(SiriusRestirPush128GPU) == 128, "SiriusRestirPush128GPU must be 128 bytes");

typedef struct SiriusDenoisePush64GPU {
    uint64_t bda_res_curr;
    uint64_t bda_moments_curr;
    uint64_t bda_moments_prev;
    uint64_t bda_sirius_globals;
    uint32_t half_w;
    uint32_t half_h;
    uint32_t frame_index;
    uint32_t src_img_slot;
    uint32_t dst_img_slot;
    uint32_t step_size;
    uint32_t pass_idx;
    uint32_t flags;
} SiriusDenoisePush64GPU;
MALPHAS_STATIC_ASSERT(sizeof(SiriusDenoisePush64GPU) == 64, "SiriusDenoisePush64GPU must be 64 bytes");

struct MalphasVkRenderer;

int32_t  malphas_vk_sirius_create_pipelines(struct MalphasVkRenderer* r, const MalphasVkCaps* caps, const char* shader_dir);
void     malphas_vk_sirius_destroy_pipelines(struct MalphasVkRenderer* r);
int32_t  malphas_vk_sirius_resize(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h);
void     malphas_vk_sirius_destroy_screen(struct MalphasVkRenderer* r);
void     malphas_vk_sirius_destroy(struct MalphasVkRenderer* r);
uint64_t malphas_vk_sirius_sdf_bda(const struct MalphasVkRenderer* r);
uint32_t malphas_vk_sirius_denoised_slot(const struct MalphasVkRenderer* r);
void     malphas_vk_sirius_rebuild_emissive_table(struct MalphasVkRenderer* r);
uint64_t malphas_vk_sirius_emissive_bda(const struct MalphasVkRenderer* r);
uint32_t malphas_vk_sirius_emissive_count(const struct MalphasVkRenderer* r);
uint64_t malphas_vk_sirius_light_tiles_bda(const struct MalphasVkRenderer* r);
void     malphas_vk_sirius_record_passes(
    struct MalphasVkRenderer* r,
    void*                     cb_ptr,
    uint32_t                  fi,
    const void*               pc_128,
    const MalphasFrameState*  frame,
    uint32_t                  dirty_count,
    uint32_t                  scene_instances,
    uint32_t                  p_sir_inv,
    uint32_t                  p_sir_upd
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_SIRIUS_H */
