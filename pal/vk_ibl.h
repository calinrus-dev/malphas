#ifndef MALPHAS_VK_IBL_H
#define MALPHAS_VK_IBL_H

/*
 * Sirius HDRI Equirectangular IBL Loader & GPU GGX Mip-Chain Prefilter.
 * Supports Radiance .hdr (RGBE RLE and uncompressed) plus procedural "studio" HDRI.
 */
#include "malphas_abi.h"
#include "vk_types.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_IBL_MIP_COUNT 6u

struct MalphasVkRenderer;

int32_t  malphas_vk_ibl_load(
    struct MalphasVkRenderer* r,
    const char*               shader_dir,
    const char*               hdri_path
);
void     malphas_vk_ibl_destroy(struct MalphasVkRenderer* r);
uint32_t malphas_vk_ibl_tex_slot(const struct MalphasVkRenderer* r);
uint32_t malphas_vk_ibl_mip_count(const struct MalphasVkRenderer* r);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_IBL_H */
