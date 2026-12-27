#ifndef MALPHAS_VK_TEX_H
#define MALPHAS_VK_TEX_H

/*
 * Cross-platform C11 MTEX0001 mipmapped texture parser and Vulkan 1.3
 * TLSF-backed global bindless PBR texture loader.
 */
#include "malphas_abi.h"
#include "vk_mesh.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_MTEX_MAGIC_U64          0x313030305845544DULL /* "MTEX0001" */
#define MALPHAS_MTEX_FMT_RGBA8_SRGB     1u
#define MALPHAS_MTEX_FMT_RGBA8_UNORM    2u
#define MALPHAS_MTEX_FMT_BC7_SRGB       3u
#define MALPHAS_MTEX_FMT_BC7_UNORM      4u
#define MALPHAS_MTEX_FMT_ASTC4X4_SRGB   5u
#define MALPHAS_MTEX_FMT_ASTC4X4_UNORM  6u
/* The baker stores tinted RGB in MTEX. KTX2 carries the original texture. */
#define MALPHAS_MTEX_FLAG_RAW_COLOR     2u
#define MALPHAS_MTEX_MAX_DIM            4096u
#define MALPHAS_MTEX_MAX_MIPS           13u
#define MALPHAS_MAX_PBR_TEXTURES        2048u
/* Set in the nrm_arm and emission slots of an import. Its maps are raw, so the values of an entity multiply them. The maps
 * of a pack contain the factors of their material, and the values of an entity replace those of nrm_arm. */
#define MALPHAS_TEX_SLOT_RAW            0x80000000u

typedef struct MtexHeaderC {
    uint64_t magic;
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t mip_count;
    uint32_t format;      /* 1 = RGBA8_SRGB, 2 = RGBA8_UNORM */
    uint32_t flags;
    uint64_t data_size;   /* Total bytes across all mip levels following 64B header */
    uint32_t reserved[6];
} MtexHeaderC;
MALPHAS_STATIC_ASSERT(sizeof(MtexHeaderC) == 64, "MtexHeaderC must be 64 bytes");

typedef struct GpuMaterialTexInfo16 {
    uint32_t albedo_slot;   /* bindless texture slot or UINT32_MAX if untextured */
    uint32_t nrm_arm_slot;  /* RG = tangent normal XY, B = roughness, A = metallic, or UINT32_MAX */
    float    uv_scale;
    uint32_t flags;         /* bit 0 = has albedo, bit 1 = has nrm_arm */
} GpuMaterialTexInfo16;
MALPHAS_STATIC_ASSERT(sizeof(GpuMaterialTexInfo16) == 16, "GpuMaterialTexInfo16 must be 16 bytes");

typedef struct MalphasMtexView {
    MtexHeaderC    header;
    const uint8_t* mip_data;
    uint64_t       mip_offsets[MALPHAS_MTEX_MAX_MIPS];
    uint64_t       mip_sizes[MALPHAS_MTEX_MAX_MIPS];
    uint32_t       mip_widths[MALPHAS_MTEX_MAX_MIPS];
    uint32_t       mip_heights[MALPHAS_MTEX_MAX_MIPS];
} MalphasMtexView;

static inline uint32_t malphas_albedo_flags(const MalphasMtexView* view) {
    uint32_t flags = MALPHAS_MAT_FLAG_HAS_ALBEDO |
                     ((view->header.flags & MALPHAS_MTEX_FLAG_RAW_COLOR) ? MALPHAS_MAT_FLAG_RAW_ALBEDO : 0u);
    /* A proxy has no triangle UVs. Only drop it if the entire base level is empty. */
    if (view->header.format == MALPHAS_MTEX_FMT_RGBA8_SRGB || view->header.format == MALPHAS_MTEX_FMT_RGBA8_UNORM) {
        const uint8_t* pixels = view->mip_data + view->mip_offsets[0];
        for (uint64_t i = 3u; i < view->mip_sizes[0]; i += 4u) {
            if (pixels[i]) return flags;
        }
        flags |= MALPHAS_MAT_FLAG_EMPTY_ALPHA;
    }
    return flags;
}

/* Pure C11 cross-platform MTEX0001 + KTX2 (RGBA8 / BC7 / ASTC 4x4) parsers */
uint64_t malphas_mtex_mip_bytes(uint32_t fmt, uint32_t w, uint32_t h);
int32_t  malphas_ktx2_parse(const uint8_t* data, size_t size, MalphasMtexView* out);
int32_t  malphas_mtex_parse(const uint8_t* data, size_t size, MalphasMtexView* out);

/* Vulkan 1.3 TLSF + Bindless PBR texture loader (Linux Vulkan backend) */
struct MalphasVkRenderer;
/* Parses the emission entries of the first material_count materials, the ones the loader reads, so a malformed
   one is rejected while the live pool is intact. Upload failures (memory, texture or bindless slots) still happen
   after the pool is freed. */
int32_t malphas_vk_tex_check_mpak(const MalphasMpakView* mpak, uint32_t material_count);

int32_t malphas_vk_tex_load_from_mpak(
    struct MalphasVkRenderer* r,
    const MalphasMpakView*    mpak,
    uint32_t                  material_count,
    GpuMaterialTexInfo16*     out_tex_info,
    uint32_t*                 emission_slots
);
void malphas_vk_tex_destroy_all(struct MalphasVkRenderer* r);

/* Real-time 1/4-res Dual-Kawase UI frosted-glass backdrop blur */
int32_t  malphas_vk_ui_backdrop_create(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h);
void     malphas_vk_ui_backdrop_destroy(struct MalphasVkRenderer* r);
uint32_t malphas_vk_ui_backdrop_record(struct MalphasVkRenderer* r, void* cb_ptr, uint64_t swap_image);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_TEX_H */
