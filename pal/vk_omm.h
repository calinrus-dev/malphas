#ifndef MALPHAS_VK_OMM_H
#define MALPHAS_VK_OMM_H

/*
 * VK_EXT_opacity_micromap types, device probe and CPU baker (zero Vulkan SDK headers).
 * The extension needs VK_KHR_acceleration_structure and synchronization2.
 *
 * The baker classifies each micro-triangle against the mip 0 alpha that mask_solid() in
 * shaders/alpha_mask.slang samples with the linear repeat sampler. Opaque and transparent
 * states hold for every sample inside the micro-triangle, so traversal can resolve them
 * without a candidate. Every other micro-triangle stays unknown and keeps the shader test.
 */
#include "vk_pipeline_types.h"
#include "vk_rt.h"
#include "vk_tex.h"
#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define VK_EXT_OPACITY_MICROMAP_EXTENSION_NAME "VK_EXT_opacity_micromap"

#define VK_STRUCTURE_TYPE_MICROMAP_BUILD_INFO_EXT                           1000396000
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_OPACITY_MICROMAP_FEATURES_EXT     1000396005
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_OPACITY_MICROMAP_PROPERTIES_EXT   1000396006
#define VK_STRUCTURE_TYPE_MICROMAP_CREATE_INFO_EXT                          1000396007
#define VK_STRUCTURE_TYPE_MICROMAP_BUILD_SIZES_INFO_EXT                     1000396008
#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_TRIANGLES_OPACITY_MICROMAP_EXT 1000396009
#define VK_BUFFER_USAGE_MICROMAP_BUILD_INPUT_READ_ONLY_BIT_EXT              0x00800000u
#define VK_BUFFER_USAGE_MICROMAP_STORAGE_BIT_EXT                            0x01000000u
#define VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT                               0u
#define VK_BUILD_MICROMAP_MODE_BUILD_EXT                                    0u
#define VK_BUILD_MICROMAP_PREFER_FAST_TRACE_BIT_EXT                         0x00000001u
#define VK_PIPELINE_STAGE_2_MICROMAP_BUILD_BIT_EXT                          0x40000000ULL
#define VK_ACCESS_2_MICROMAP_READ_BIT_EXT                                   0x100000000000ULL
#define VK_ACCESS_2_MICROMAP_WRITE_BIT_EXT                                  0x200000000000ULL
#define VK_OPACITY_MICROMAP_FORMAT_2_STATE_EXT                              1u
#define VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT                              2u
#define VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_TRANSPARENT_EXT             (-1)
#define VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_OPAQUE_EXT                  (-2)
#define VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_TRANSPARENT_EXT     (-3)
#define VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_OPAQUE_EXT          (-4)

typedef uint64_t VkMicromapEXT;

typedef struct VkPhysicalDeviceOpacityMicromapFeaturesEXT {
    int32_t  sType;
    uint32_t pad0;
    void*    pNext;
    VkBool32 micromap;
    VkBool32 micromapCaptureReplay;
    VkBool32 micromapHostCommands;
    uint32_t pad1;
} VkPhysicalDeviceOpacityMicromapFeaturesEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceOpacityMicromapFeaturesEXT) == 32, "OmmFeaturesEXT must be 32B");

typedef struct VkPhysicalDeviceOpacityMicromapPropertiesEXT {
    int32_t  sType;
    uint32_t pad0;
    void*    pNext;
    uint32_t maxOpacity2StateSubdivisionLevel;
    uint32_t maxOpacity4StateSubdivisionLevel;
} VkPhysicalDeviceOpacityMicromapPropertiesEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceOpacityMicromapPropertiesEXT) == 24, "OmmPropertiesEXT must be 24B");

typedef struct VkMicromapUsageEXT {
    uint32_t count;
    uint32_t subdivisionLevel;
    uint32_t format;
} VkMicromapUsageEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkMicromapUsageEXT) == 12, "MicromapUsageEXT must be 12B");

typedef struct VkMicromapTriangleEXT {
    uint32_t dataOffset;
    uint16_t subdivisionLevel;
    uint16_t format;
} VkMicromapTriangleEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkMicromapTriangleEXT) == 8, "MicromapTriangleEXT must be 8B");

typedef struct VkMicromapBuildInfoEXT {
    int32_t                          sType;
    uint32_t                         pad0;
    const void*                      pNext;
    uint32_t                         type;
    VkFlags                          flags;
    uint32_t                         mode;
    uint32_t                         pad1;
    VkMicromapEXT                    dstMicromap;
    uint32_t                         usageCountsCount;
    uint32_t                         pad2;
    const VkMicromapUsageEXT*        pUsageCounts;
    const VkMicromapUsageEXT* const* ppUsageCounts;
    VkDeviceOrHostAddressConstKHR    data;
    VkDeviceOrHostAddressKHR         scratchData;
    VkDeviceOrHostAddressConstKHR    triangleArray;
    VkDeviceSize                     triangleArrayStride;
} VkMicromapBuildInfoEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkMicromapBuildInfoEXT) == 96, "MicromapBuildInfoEXT must be 96B");

typedef struct VkMicromapCreateInfoEXT {
    int32_t         sType;
    uint32_t        pad0;
    const void*     pNext;
    VkFlags         createFlags;
    uint32_t        pad1;
    VkBuffer        buffer;
    VkDeviceSize    offset;
    VkDeviceSize    size;
    uint32_t        type;
    uint32_t        pad2;
    VkDeviceAddress deviceAddress;
} VkMicromapCreateInfoEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkMicromapCreateInfoEXT) == 64, "MicromapCreateInfoEXT must be 64B");

typedef struct VkMicromapBuildSizesInfoEXT {
    int32_t      sType;
    uint32_t     pad0;
    const void*  pNext;
    VkDeviceSize micromapSize;
    VkDeviceSize buildScratchSize;
    VkBool32     discardable;
    uint32_t     pad1;
} VkMicromapBuildSizesInfoEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkMicromapBuildSizesInfoEXT) == 40, "MicromapBuildSizesInfoEXT must be 40B");

typedef struct VkAccelerationStructureTrianglesOpacityMicromapEXT {
    int32_t                          sType;
    uint32_t                         pad0;
    void*                            pNext;
    uint32_t                         indexType;
    uint32_t                         pad1;
    VkDeviceOrHostAddressConstKHR    indexBuffer;
    VkDeviceSize                     indexStride;
    uint32_t                         baseTriangle;
    uint32_t                         usageCountsCount;
    const VkMicromapUsageEXT*        pUsageCounts;
    const VkMicromapUsageEXT* const* ppUsageCounts;
    VkMicromapEXT                    micromap;
} VkAccelerationStructureTrianglesOpacityMicromapEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureTrianglesOpacityMicromapEXT) == 72, "ASTrianglesOmmEXT must be 72B");

typedef void (VK_CALL *PFN_vkGetPhysicalDeviceFeatures2)(VkPhysicalDevice, VkPhysicalDeviceFeatures2*);
typedef VkResult (VK_CALL *PFN_vkCreateMicromapEXT)(
    VkDevice, const VkMicromapCreateInfoEXT*, const void*, VkMicromapEXT*
);
typedef void (VK_CALL *PFN_vkDestroyMicromapEXT)(VkDevice, VkMicromapEXT, const void*);
typedef void (VK_CALL *PFN_vkCmdBuildMicromapsEXT)(VkCommandBuffer, uint32_t, const VkMicromapBuildInfoEXT*);
typedef void (VK_CALL *PFN_vkGetMicromapBuildSizesEXT)(
    VkDevice, uint32_t, const VkMicromapBuildInfoEXT*, VkMicromapBuildSizesInfoEXT*
);

/* All zero when the device cannot build micromaps. */
typedef struct PalVkOmmCaps {
    uint32_t                       supported;
    uint32_t                       max_2state_subdiv;
    uint32_t                       max_4state_subdiv;
    uint32_t                       pad0;
    PFN_vkCreateMicromapEXT        vkCreateMicromapEXT;
    PFN_vkDestroyMicromapEXT       vkDestroyMicromapEXT;
    PFN_vkCmdBuildMicromapsEXT     vkCmdBuildMicromapsEXT;
    PFN_vkGetMicromapBuildSizesEXT vkGetMicromapBuildSizesEXT;
} PalVkOmmCaps;

/* Fills the levels from an extension list the caller already enumerated. Returns caps->supported. */
static inline uint32_t malphas_vk_omm_probe(
    PFN_vkGetInstanceProcAddr gipa, VkInstance inst, VkPhysicalDevice phys,
    const VkExtensionProperties* exts, uint32_t ext_count, PalVkOmmCaps* caps
) {
    memset(caps, 0, sizeof(*caps));
    uint32_t found = 0u;
    for (uint32_t i = 0u; i < ext_count && !found; ++i) {
        found = strcmp(exts[i].extensionName, VK_EXT_OPACITY_MICROMAP_EXTENSION_NAME) == 0 ? 1u : 0u;
    }
    if (!found) return 0u;

    PFN_vkGetPhysicalDeviceFeatures2 get_features =
        (PFN_vkGetPhysicalDeviceFeatures2)gipa(inst, "vkGetPhysicalDeviceFeatures2");
    PFN_vkGetPhysicalDeviceProperties2 get_props =
        (PFN_vkGetPhysicalDeviceProperties2)gipa(inst, "vkGetPhysicalDeviceProperties2");
    if (!get_features || !get_props) return 0u;

    VkPhysicalDeviceOpacityMicromapFeaturesEXT omm_features;
    VkPhysicalDeviceFeatures2 features;
    memset(&omm_features, 0, sizeof(omm_features));
    memset(&features, 0, sizeof(features));
    omm_features.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_OPACITY_MICROMAP_FEATURES_EXT;
    features.sType     = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
    features.pNext     = &omm_features;
    get_features(phys, &features);
    if (!omm_features.micromap) return 0u;

    VkPhysicalDeviceOpacityMicromapPropertiesEXT omm_props;
    VkPhysicalDeviceProperties2 props;
    memset(&omm_props, 0, sizeof(omm_props));
    memset(&props, 0, sizeof(props));
    omm_props.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_OPACITY_MICROMAP_PROPERTIES_EXT;
    props.sType     = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
    props.pNext     = &omm_props;
    get_props(phys, &props);
    caps->max_2state_subdiv = omm_props.maxOpacity2StateSubdivisionLevel;
    caps->max_4state_subdiv = omm_props.maxOpacity4StateSubdivisionLevel;
    caps->supported         = 1u;
    return 1u;
}

/* Call after creating a device with the extension and its micromap feature enabled. */
static inline void malphas_vk_omm_load_dispatch(PFN_vkGetDeviceProcAddr gdpa, VkDevice dev, PalVkOmmCaps* caps) {
    caps->vkCreateMicromapEXT    = (PFN_vkCreateMicromapEXT)gdpa(dev, "vkCreateMicromapEXT");
    caps->vkDestroyMicromapEXT   = (PFN_vkDestroyMicromapEXT)gdpa(dev, "vkDestroyMicromapEXT");
    caps->vkCmdBuildMicromapsEXT = (PFN_vkCmdBuildMicromapsEXT)gdpa(dev, "vkCmdBuildMicromapsEXT");
    caps->vkGetMicromapBuildSizesEXT =
        (PFN_vkGetMicromapBuildSizesEXT)gdpa(dev, "vkGetMicromapBuildSizesEXT");
    if (!caps->vkCreateMicromapEXT || !caps->vkDestroyMicromapEXT ||
        !caps->vkCmdBuildMicromapsEXT || !caps->vkGetMicromapBuildSizesEXT) {
        memset(caps, 0, sizeof(*caps));
    }
}

/* ---- CPU baker ---- */

#define MALPHAS_OMM_MAX_LEVEL             5u
#define MALPHAS_OMM_MAX_MICRO_TRIS        1024u
#define MALPHAS_OMM_TEXELS                8.0
/* A micro-triangle over more bilinear cells than this stays unknown. */
#define MALPHAS_OMM_MAX_CELLS             (1 << 20)

/* 4-state element values. The 2-state format uses the first two. */
#define MALPHAS_OMM_TRANSPARENT           0u
#define MALPHAS_OMM_OPAQUE                1u
#define MALPHAS_OMM_UNKNOWN_TRANSPARENT   2u
#define MALPHAS_OMM_UNKNOWN_OPAQUE        3u

/* The triangle needs its own micromap entry instead of a special index. */
#define MALPHAS_OMM_MIXED                 0

/* Mip 0 alpha of an ALPHA_MASK material, tightly packed. A sample is solid when
 * alpha_base * alpha >= alpha_cutoff, with both factors in UNORM8 as in materials_flags.bin. */
typedef struct MalphasOmmAlphaMask {
    const uint8_t* alpha_u8;
    uint32_t       width;
    uint32_t       height;
    uint32_t       alpha_base;
    uint32_t       alpha_cutoff;
} MalphasOmmAlphaMask;

static inline uint32_t malphas_omm_micro_tri_count(uint32_t level) { return 1u << (2u * level); }

/* The Vulkan format value is also the number of bits per element. */
static inline uint32_t malphas_omm_packed_bytes(uint32_t level, uint32_t format) {
    return (malphas_omm_micro_tri_count(level) * format + 7u) >> 3u;
}

static inline uint32_t malphas_omm_spread_bits(uint32_t v) {
    v = (v | (v << 8u)) & 0x00ff00ffu;
    v = (v | (v << 4u)) & 0x0f0f0f0fu;
    v = (v | (v << 2u)) & 0x33333333u;
    return (v | (v << 1u)) & 0x55555555u;
}

/* Position on the Vulkan space filling curve of cell (iu, iv), with iu + iv < 2^level.
 * u weights vertex 1 and v weights vertex 2. The upper half exists for iu + iv < 2^level - 1. */
static inline uint32_t malphas_omm_micro_tri_index(uint32_t iu, uint32_t iv, uint32_t upper, uint32_t level) {
    const uint32_t iw = ~(iu + iv) - upper;
    uint32_t b0 = ~(iu ^ iw) & ((1u << level) - 1u);
    const uint32_t t = (iu ^ iv) & b0;
    uint32_t f = t;
    f ^= f >> 1u;
    f ^= f >> 2u;
    f ^= f >> 4u;
    f ^= f >> 8u;
    const uint32_t b1 = ((f ^ iu) & ~b0) | t;
    return malphas_omm_spread_bits(b0) | (malphas_omm_spread_bits(b1) << 1u);
}

/* Texel coordinates stay below 2^31, where the conversion is exact and cheaper than floor(). */
static inline int64_t malphas_omm_floor(double v) {
    const int64_t i = (int64_t)v;
    return i - ((double)i > v ? 1 : 0);
}

/* Most samples stay inside the first repeat, where the division would dominate the bake. */
static inline size_t malphas_omm_wrap(int64_t v, int64_t size) {
    if (v >= 0 && v < size) return (size_t)v;
    v %= size;
    return (size_t)(v < 0 ? v + size : v);
}

/* Verdicts in a run of texels: 1 if one is transparent, plus 2 if one is solid. */
static inline uint32_t malphas_omm_verdicts(const MalphasOmmAlphaMask* mask, const uint8_t* texels, size_t count) {
    uint8_t lo = 255u, hi = 0u;
    size_t at = 0u;
    if (count >= 16u) {
        uint8_t los[16], his[16];
        memcpy(los, texels, sizeof(los));
        memcpy(his, texels, sizeof(his));
        for (at = 16u; count - at >= 16u; at += 16u) {
            for (uint32_t i = 0u; i < 16u; ++i) { /* compiles to one vector minimum and maximum */
                const uint8_t a = texels[at + i];
                los[i] = a < los[i] ? a : los[i];
                his[i] = a > his[i] ? a : his[i];
            }
        }
        for (uint32_t i = 0u; i < 16u; ++i) {
            lo = los[i] < lo ? los[i] : lo;
            hi = his[i] > hi ? his[i] : hi;
        }
    }
    for (; at < count; ++at) {
        lo = texels[at] < lo ? texels[at] : lo;
        hi = texels[at] > hi ? texels[at] : hi;
    }
    const uint32_t threshold = mask->alpha_cutoff * 255u;
    return (mask->alpha_base * lo >= threshold ? 0u : 1u) | (mask->alpha_base * hi >= threshold ? 2u : 0u);
}

/* The unknown state that suits a triangle best: the verdict at its center. */
static inline uint32_t malphas_omm_unknown(const MalphasOmmAlphaMask* mask, double p[3][2]) {
    const double cx = (p[0][0] + p[1][0] + p[2][0]) / 3.0, cy = (p[0][1] + p[1][1] + p[2][1]) / 3.0;
    const int64_t ix = malphas_omm_floor(cx), iy = malphas_omm_floor(cy);
    const double fx = cx - (double)ix, fy = cy - (double)iy;
    const uint8_t* row0 = mask->alpha_u8 + malphas_omm_wrap(iy, mask->height) * mask->width;
    const uint8_t* row1 = mask->alpha_u8 + malphas_omm_wrap(iy + 1, mask->height) * mask->width;
    const size_t x0 = malphas_omm_wrap(ix, mask->width), x1 = malphas_omm_wrap(ix + 1, mask->width);
    const double center = (1.0 - fy) * ((1.0 - fx) * row0[x0] + fx * row0[x1]) + fy * ((1.0 - fx) * row1[x0] + fx * row1[x1]);
    return center * mask->alpha_base >= (double)(mask->alpha_cutoff * 255u) ? MALPHAS_OMM_UNKNOWN_OPAQUE : MALPHAS_OMM_UNKNOWN_TRANSPARENT;
}

/* Classifies one triangle given in texel units with texel centers on integers. */
static inline uint32_t malphas_omm_classify_micro(const MalphasOmmAlphaMask* mask, double p[3][2], double margin) {
    double lo[2], hi[2];
    for (uint32_t k = 0u; k < 2u; ++k) {
        const double a = p[0][k], b = p[1][k], c = p[2][k];
        lo[k] = (a < b ? (a < c ? a : c) : (b < c ? b : c)) - margin;
        hi[k] = (a > b ? (a > c ? a : c) : (b > c ? b : c)) + margin;
    }
    const int64_t x0 = malphas_omm_floor(lo[0]), x1 = malphas_omm_floor(hi[0]);
    const int64_t y0 = malphas_omm_floor(lo[1]), y1 = malphas_omm_floor(hi[1]);
    if ((x1 - x0 + 1) > MALPHAS_OMM_MAX_CELLS / (y1 - y0 + 1)) return malphas_omm_unknown(mask, p);

    /* Inward edge normals. bias reaches the cell corner farthest along each normal. */
    const double area = (p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[1][1] - p[0][1]) * (p[2][0] - p[0][0]);
    const double side = area < 0.0 ? -1.0 : 1.0;
    double nx[3], ny[3], bias[3];
    for (uint32_t e = 0u; e < 3u; ++e) {
        const double* a = p[e];
        const double* b = p[e < 2u ? e + 1u : 0u];
        nx[e]   = (a[1] - b[1]) * side;
        ny[e]   = (b[0] - a[0]) * side;
        bias[e] = (nx[e] > 0.0 ? nx[e] : 0.0) + (ny[e] > 0.0 ? ny[e] : 0.0) + margin * (fabs(nx[e]) + fabs(ny[e])) -
                  nx[e] * a[0] - ny[e] * a[1];
    }

    /* Linear filtering stays between the four texels of a cell, so their verdicts bound every sample. A cell only needs
     * the edge tests if it can add a verdict. */
    const uint32_t threshold = mask->alpha_cutoff * 255u, base = mask->alpha_base;
    const size_t first = malphas_omm_wrap(x0, mask->width), texels = (size_t)(x1 - x0) + 2u;
    const uint32_t flat = first + texels <= mask->width;
    uint32_t seen = 0u, above = 0u;
    for (int64_t y = y0; y <= y1; ++y) {
        const uint8_t* row0 = mask->alpha_u8 + malphas_omm_wrap(y, mask->height) * mask->width;
        const uint8_t* row1 = mask->alpha_u8 + malphas_omm_wrap(y + 1, mask->height) * mask->width;
        if (flat) {
            const uint32_t here = y == y0 ? malphas_omm_verdicts(mask, row0 + first, texels) : above;
            above = malphas_omm_verdicts(mask, row1 + first, texels);
            if ((here | above | seen) == seen) continue;
        }
        size_t tx = first;
        uint32_t left = (base * row0[tx] >= threshold ? 2u : 1u) | (base * row1[tx] >= threshold ? 2u : 1u);
        for (int64_t x = x0; x <= x1; ++x) {
            tx = tx + 1u < mask->width ? tx + 1u : 0u;
            const uint32_t right = (base * row0[tx] >= threshold ? 2u : 1u) | (base * row1[tx] >= threshold ? 2u : 1u);
            const uint32_t cell = left | right;
            left = right;
            if ((cell | seen) == seen) continue;
            uint32_t outside = 0u;
            for (uint32_t e = 0u; e < 3u; ++e) {
                outside |= nx[e] * (double)x + ny[e] * (double)y + bias[e] < 0.0 ? 1u : 0u;
            }
            if (outside) continue;
            seen |= cell;
            if (seen == 3u) return malphas_omm_unknown(mask, p);
        }
    }
    return seen == 2u ? MALPHAS_OMM_OPAQUE : MALPHAS_OMM_TRANSPARENT;
}

/* Writes malphas_omm_micro_tri_count(level) states in curve order, for level <= MALPHAS_OMM_MAX_LEVEL.
 * uv holds u0, v0, u1, v1, u2, v2 after uv_scale. The 2-state format has no unknown state and stores a
 * mixed micro-triangle as opaque, which can fill cutouts but never opens a hole.
 * Returns the special index of a uniform triangle, or MALPHAS_OMM_MIXED. */
static inline int32_t malphas_omm_classify_triangle(
    const MalphasOmmAlphaMask* mask, const float uv[6], uint32_t level, uint32_t format, uint8_t* states
) {
    const uint32_t n = 1u << level, count = malphas_omm_micro_tri_count(level);
    double p[3][2], reach = 0.0;
    uint32_t finite = 1u;
    for (uint32_t v = 0u; v < 3u; ++v) {
        p[v][0] = (double)uv[v * 2u] * mask->width - 0.5;
        p[v][1] = (double)uv[v * 2u + 1u] * mask->height - 0.5;
        for (uint32_t k = 0u; k < 2u; ++k) {
            /* Written so that NaN fails, and so that texel coordinates fit in int64_t. */
            if (!(fabs(p[v][k]) < 1073741824.0)) finite = 0u;
            else reach = fmax(reach, fabs(p[v][k]));
        }
    }
    /* Covers the sampler's fixed point texel fraction and 8 ulp of float error in the shader's UV. */
    const double margin = 1.0 / 64.0 + reach * (1.0 / 1048576.0);

    /* Corners of the micro-triangles between lines iv and iv + 1. */
    double line[2][(1u << MALPHAS_OMM_MAX_LEVEL) + 1u][2];
    for (uint32_t iv = 0u; iv <= n; ++iv) {
        double (*below)[2] = line[(iv + 1u) & 1u], (*above)[2] = line[iv & 1u];
        for (uint32_t iu = 0u; iu + iv <= n; ++iu) {
            const double u = (double)iu / n, v = (double)iv / n;
            for (uint32_t k = 0u; k < 2u; ++k) above[iu][k] = p[0][k] * (1.0 - u - v) + p[1][k] * u + p[2][k] * v;
        }
        for (uint32_t iu = 0u; iv > 0u && iu + iv <= n; ++iu) {
            for (uint32_t upper = 0u; upper < (iu + iv < n ? 2u : 1u); ++upper) {
                double q[3][2];
                memcpy(q[0], upper ? above[iu + 1u] : below[iu], sizeof(q[0]));
                memcpy(q[1], below[iu + 1u], sizeof(q[1]));
                memcpy(q[2], above[iu], sizeof(q[2]));
                uint32_t s = finite ? malphas_omm_classify_micro(mask, q, margin) : MALPHAS_OMM_UNKNOWN_OPAQUE;
                if (format == VK_OPACITY_MICROMAP_FORMAT_2_STATE_EXT && s > MALPHAS_OMM_OPAQUE) s = MALPHAS_OMM_OPAQUE;
                states[malphas_omm_micro_tri_index(iu, iv - 1u, upper, level)] = (uint8_t)s;
            }
        }
    }
    for (uint32_t i = 1u; i < count; ++i) {
        if (states[i] != states[0]) return MALPHAS_OMM_MIXED;
    }
    return VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_TRANSPARENT_EXT - (int32_t)states[0];
}

/* Packs states with element 0 in the lowest bits. Returns the bytes written, or 0 if out_cap is too small. */
static inline uint32_t malphas_omm_pack_subdivision(
    const uint8_t* states, uint32_t level, uint32_t format, uint8_t* out, uint32_t out_cap
) {
    const uint32_t count = malphas_omm_micro_tri_count(level), bytes = malphas_omm_packed_bytes(level, format);
    if (out_cap < bytes) return 0u;
    memset(out, 0, bytes);
    for (uint32_t i = 0u; i < count; ++i) {
        const uint32_t bit = i * format;
        out[bit >> 3u] = (uint8_t)(out[bit >> 3u] | (uint32_t)states[i] << (bit & 7u));
    }
    return bytes;
}

/* ---- Mask decoding and triangle sets ---- */

static inline uint32_t malphas_omm_bits(const uint8_t b[16], uint32_t pos, uint32_t count) {
    const uint32_t i = pos >> 3u, v = b[i] | (i < 15u ? (uint32_t)b[i + 1u] << 8u : 0u);
    return (v >> (pos & 7u)) & ((1u << count) - 1u);
}

/* Alpha of a BC7 block, bit exact. Modes 0 to 3 store no alpha and decode as opaque. */
static inline void malphas_omm_bc7_alpha(const uint8_t b[16], uint8_t out[16]) {
    static const uint8_t weights[3][16] = {
        { 0, 21, 43, 64 }, { 0, 9, 18, 27, 37, 46, 55, 64 },
        { 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 }
    };
    /* Texels of the second subset, and the second texel whose index drops its top bit. */
    static const uint16_t subset[64] = {
        0xcccc, 0x8888, 0xeeee, 0xecc8, 0xc880, 0xfeec, 0xfec8, 0xec80, 0xc800, 0xffec, 0xfe80, 0xe800, 0xffe8, 0xff00, 0xfff0, 0xf000,
        0xf710, 0x008e, 0x7100, 0x08ce, 0x008c, 0x7310, 0x3100, 0x8cce, 0x088c, 0x3110, 0x6666, 0x366c, 0x17e8, 0x0ff0, 0x718e, 0x399c,
        0xaaaa, 0xf0f0, 0x5a5a, 0x33cc, 0x3c3c, 0x55aa, 0x9696, 0xa55a, 0x73ce, 0x13c8, 0x324c, 0x3bdc, 0x6996, 0xc33c, 0x9966, 0x0660,
        0x0272, 0x04e4, 0x4e40, 0x2720, 0xc936, 0x936c, 0x39c6, 0x639c, 0x9336, 0x9cc6, 0x817e, 0xe718, 0xccf0, 0x0fcc, 0x7744, 0xee22
    };
    static const uint8_t anchor[64] = {
        15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 2, 8, 2, 2, 8, 8, 15, 2, 8, 2, 2, 8, 8, 2, 2,
        15, 15, 6, 8, 2, 8, 15, 15, 2, 8, 2, 2, 2, 15, 15, 6, 6, 2, 6, 8, 15, 15, 2, 2, 15, 15, 15, 15, 15, 2, 2, 15
    };
    uint32_t mode = 0u;
    while (mode < 8u && !(b[0] >> mode & 1u)) ++mode;
    if (mode < 4u || mode == 8u) {
        memset(out, mode < 4u ? 255 : 0, 16u); /* a block without a mode decodes to zero */
        return;
    }
    /* Endpoint position, stored width and index plane. A rotated block keeps alpha in a color channel. */
    uint32_t pos, width, index_pos, index_bits = 2u, part = 0u, second = 0u;
    if (mode == 4u) {
        const uint32_t rotation = malphas_omm_bits(b, 5u, 2u);
        pos = rotation ? 8u + 10u * (rotation - 1u) : 38u;
        width = rotation ? 5u : 6u;
        if (malphas_omm_bits(b, 7u, 1u) == (rotation ? 1u : 0u)) index_bits = 3u;
        index_pos = index_bits == 3u ? 81u : 50u;
    } else if (mode == 5u) {
        const uint32_t rotation = malphas_omm_bits(b, 6u, 2u);
        pos = rotation ? 8u + 14u * (rotation - 1u) : 50u;
        width = rotation ? 7u : 8u;
        index_pos = rotation ? 66u : 97u;
    } else if (mode == 6u) {
        pos = 49u; width = 7u; index_pos = 65u; index_bits = 4u;
    } else {
        pos = 74u; width = 5u; index_pos = 98u;
        part = subset[malphas_omm_bits(b, 8u, 6u)];
        second = anchor[malphas_omm_bits(b, 8u, 6u)];
    }
    uint32_t ends[4] = { 0u, 0u, 0u, 0u };
    for (uint32_t e = 0u; e < (mode == 7u ? 4u : 2u); ++e) {
        uint32_t v = malphas_omm_bits(b, pos + e * width, width), n = width;
        if (mode >= 6u) { v = v << 1u | malphas_omm_bits(b, (mode == 6u ? 63u : 94u) + e, 1u); ++n; }
        v <<= 8u - n;
        ends[e] = v | v >> n;
    }
    uint8_t alpha[2][16];
    for (uint32_t s = 0u; s < (second ? 2u : 1u); ++s) {
        for (uint32_t i = 0u; i < 1u << index_bits; ++i) {
            const uint32_t w = weights[index_bits - 2u][i];
            alpha[s][i] = (uint8_t)((ends[2u * s] * (64u - w) + ends[2u * s + 1u] * w + 32u) >> 6u);
        }
    }
    const uint32_t from = index_pos < 64u ? 6u : 8u;
    uint64_t stream = 0u;
    for (uint32_t i = 0u; i < 8u; ++i) stream |= (uint64_t)b[from + i] << (8u * i);
    stream >>= index_pos - 8u * from;
    for (uint32_t i = 0u; i < 16u; ++i) {
        const uint32_t n = i == 0u || (second && i == second) ? index_bits - 1u : index_bits;
        out[i] = alpha[part >> i & 1u][stream & ((1u << n) - 1u)];
        stream >>= n;
    }
}

typedef struct MalphasOmmMaterial {
    MalphasOmmAlphaMask mask;
    const uint8_t*      mip;
    uint8_t*            alpha; /* mask.alpha_u8 while it is decoded */
    uint32_t            bc7;
    float               uv_scale;
} MalphasOmmMaterial;

/* Job over the rows of 4x4 blocks of one material. RGBA8 also goes four rows at a time. */
static inline void malphas_omm_decode_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    const MalphasOmmMaterial* m = (const MalphasOmmMaterial*)ctx;
    const uint32_t w = m->mask.width, h = m->mask.height;
    (void)worker;
    for (uint32_t y0 = begin * 4u; y0 < h && y0 < end * 4u; y0 += 4u) {
        const uint32_t rows = h - y0 < 4u ? h - y0 : 4u;
        uint8_t* out = m->alpha + (size_t)y0 * w;
        if (!m->bc7) {
            const uint8_t* in = m->mip + (size_t)y0 * w * 4u + 3u;
            for (size_t i = 0u; i < (size_t)rows * w; ++i) out[i] = in[i * 4u];
            continue;
        }
        const uint8_t* block = m->mip + (size_t)(y0 / 4u) * ((w + 3u) / 4u) * 16u;
        for (uint32_t x = 0u; x < w; x += 4u, block += 16u) {
            uint8_t texels[16];
            malphas_omm_bc7_alpha(block, texels);
            for (uint32_t y = 0u; y < rows; ++y) memcpy(out + (size_t)y * w + x, texels + 4u * y, w - x < 4u ? w - x : 4u);
        }
    }
}

typedef struct MalphasOmmTriangle {
    const MalphasOmmAlphaMask* mask;
    float    uv[6];
    uint32_t level;
    uint32_t data_offset;
    int32_t  index; /* position in the micromap or a special index */
} MalphasOmmTriangle;

/* Distinct triangles of all masked meshes. Foliage repeats a few cards, so most triangles share one. */
typedef struct MalphasOmmSet {
    MalphasOmmMaterial* materials;
    MalphasOmmTriangle* triangles;
    uint32_t*           slots;      /* open addressing, triangle + 1 */
    uint32_t*           prims;      /* triangle of each primitive, mesh after mesh */
    uint32_t*           mesh_first; /* first entry of a mesh in prims, plus 1. 0 leaves the mesh without a micromap. */
    uint8_t*            data;
    uint32_t            material_count, slot_mask, triangle_count, prim_count, data_bytes;
} MalphasOmmSet;

typedef struct MalphasOmmMesh {
    const GpuVertexAttr32* attrs;
    const uint32_t*        indices;
    uint32_t               index_count;
    uint32_t               forward; /* drawn by the forward pass, which owns its coverage */
} MalphasOmmMesh;

static inline void malphas_omm_set_free(MalphasOmmSet* set) {
    for (uint32_t i = 0u; i < set->material_count; ++i) free(set->materials[i].alpha);
    free(set->materials);
    free(set->triangles);
    free(set->slots);
    free(set->prims);
    free(set->mesh_first);
    free(set->data);
    memset(set, 0, sizeof(*set));
}

/* Finest level whose micro-triangles still cover MALPHAS_OMM_TEXELS texels on average. */
static inline uint32_t malphas_omm_pick_level(const MalphasOmmAlphaMask* mask, const float uv[6], uint32_t max_level) {
    const double ax = (double)uv[2] - uv[0], ay = (double)uv[3] - uv[1], bx = (double)uv[4] - uv[0], by = (double)uv[5] - uv[1];
    double texels = 0.5 * fabs(ax * by - ay * bx) * mask->width * mask->height;
    uint32_t level = 0u;
    while (level < max_level && texels >= 4.0 * MALPHAS_OMM_TEXELS) { texels *= 0.25; ++level; }
    return level;
}

static inline void malphas_omm_set_add(MalphasOmmSet* set, const MalphasOmmAlphaMask* mask, const float uv[6], uint32_t max_level) {
    uint32_t bits[6], h = (uint32_t)((uintptr_t)mask >> 3u);
    memcpy(bits, uv, sizeof(bits));
    for (uint32_t k = 0u; k < 6u; ++k) { h = (h ^ bits[k]) * 0x9e3779b1u; h ^= h >> 15u; }
    for (h &= set->slot_mask; set->slots[h]; h = (h + 1u) & set->slot_mask) {
        const MalphasOmmTriangle* t = &set->triangles[set->slots[h] - 1u];
        if (t->mask == mask && memcmp(t->uv, uv, sizeof(t->uv)) == 0) break;
    }
    if (!set->slots[h]) {
        MalphasOmmTriangle* t = &set->triangles[set->triangle_count++];
        t->mask = mask;
        memcpy(t->uv, uv, sizeof(t->uv));
        t->level = malphas_omm_pick_level(mask, uv, max_level);
        t->data_offset = set->data_bytes;
        t->index = MALPHAS_OMM_MIXED;
        set->data_bytes += malphas_omm_packed_bytes(t->level, VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT);
        set->slots[h] = set->triangle_count;
    }
    set->prims[set->prim_count++] = set->slots[h] - 1u;
}

/* Job over the triangles of a gathered set, after all its materials are decoded. */
static inline void malphas_omm_bake_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    MalphasOmmSet* set = (MalphasOmmSet*)ctx;
    (void)worker;
    for (uint32_t i = begin; i < end; ++i) {
        MalphasOmmTriangle* t = &set->triangles[i];
        uint8_t states[MALPHAS_OMM_MAX_MICRO_TRIS];
        t->index = malphas_omm_classify_triangle(t->mask, t->uv, t->level, VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT, states);
        (void)malphas_omm_pack_subdivision(states, t->level, VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT,
                                           set->data + t->data_offset, set->data_bytes - t->data_offset);
    }
}

/* malphas_job_pool_dispatch, or a serial stand-in. */
typedef void (*MalphasOmmDispatch)(void* job, void* ctx, uint32_t count, uint32_t grain);

static inline void malphas_omm_set_bake(MalphasOmmSet* set, MalphasOmmDispatch dispatch) {
    const MalphasJobFn decode = malphas_omm_decode_job, bake = malphas_omm_bake_job;
    void* fn = NULL;
    memcpy(&fn, &decode, sizeof(fn));
    for (uint32_t i = 0u; i < set->material_count; ++i) {
        if (set->materials[i].alpha) dispatch(fn, &set->materials[i], (set->materials[i].mask.height + 3u) / 4u, 1u);
    }
    memcpy(&fn, &bake, sizeof(fn));
    dispatch(fn, set, set->triangle_count, 1u);
}

/* Finds the texture that mask_solid() samples, in the order of the texture loader. */
static inline int malphas_omm_load_material(
    const MalphasMpakView* mpak, uint32_t index, const GpuMaterialTexInfo16* info, MalphasOmmMaterial* out
) {
    MalphasMpakSlice sl;
    MalphasMtexView tv;
    char path[64];
    if ((info->flags & (MALPHAS_MAT_FLAG_ALPHA_MASK | MALPHAS_MAT_FORWARD)) != MALPHAS_MAT_FLAG_ALPHA_MASK ||
        !(info->flags & MALPHAS_MAT_FLAG_HAS_ALBEDO)) return 0;
    snprintf(path, sizeof(path), "tex/%u_albedo.ktx2", index);
    if (malphas_mpak_find_path(mpak, path, &sl) != 0) {
        snprintf(path, sizeof(path), "tex/%u_albedo.mtex", index);
        if (malphas_mpak_find_path(mpak, path, &sl) != 0) return 0;
    }
    if (malphas_mtex_parse(sl.data, (size_t)sl.size, &tv) != 0 || tv.header.format > MALPHAS_MTEX_FMT_BC7_UNORM) return 0;
    out->alpha             = (uint8_t*)malloc((size_t)tv.header.width * tv.header.height);
    out->mip               = tv.mip_data + tv.mip_offsets[0];
    out->bc7               = tv.header.format >= MALPHAS_MTEX_FMT_BC7_SRGB ? 1u : 0u;
    out->uv_scale          = info->uv_scale;
    out->mask.alpha_u8     = out->alpha;
    out->mask.width        = tv.header.width;
    out->mask.height       = tv.header.height;
    out->mask.alpha_base   = info->flags >> 16u & 255u;
    out->mask.alpha_cutoff = info->flags >> 8u & 255u;
    return out->alpha != NULL;
}

/* Collects the meshes whose packed instances all use one masked material. Entities and surfaces could change the
 * material of a mesh later, but the renderer ignores them while the pack has instances. Returns 0 with an empty set
 * when there is nothing to bake. */
static inline int malphas_omm_set_gather(
    MalphasOmmSet* set, const MalphasMpakView* mpak, const MalphasOmmMesh* meshes, uint32_t mesh_count,
    const GpuMaterialTexInfo16* infos, uint32_t material_count, uint32_t device_max_level
) {
    const uint32_t max_level = device_max_level < MALPHAS_OMM_MAX_LEVEL ? device_max_level : MALPHAS_OMM_MAX_LEVEL;
    const MinstRecord64* insts = NULL;
    MalphasMpakSlice sl;
    uint32_t inst_count = 0u, prims = 0u, slots = 16u;
    memset(set, 0, sizeof(*set));
    if (mesh_count == 0u || material_count == 0u) return 0;
    if (malphas_mpak_find_path(mpak, "instances.minst", &sl) != 0 ||
        malphas_minst_parse(sl.data, (size_t)sl.size, &insts, &inst_count) != 0) return 0;
    uint32_t* mat = (uint32_t*)calloc(mesh_count, sizeof(*mat)); /* material + 1, or UINT32_MAX when they differ */
    set->mesh_first = (uint32_t*)calloc(mesh_count, sizeof(*set->mesh_first));
    set->materials  = (MalphasOmmMaterial*)calloc(material_count, sizeof(*set->materials));
    if (!mat || !set->mesh_first || !set->materials) goto fail;
    set->material_count = material_count;
    for (uint32_t i = 0u; i < inst_count; ++i) {
        const uint32_t mesh = insts[i].mesh_id < mesh_count ? insts[i].mesh_id : 0u;
        const uint32_t m = (insts[i].material_id > 0u ? (insts[i].material_id - 1u) % material_count : 0u) + 1u;
        mat[mesh] = mat[mesh] && mat[mesh] != m ? UINT32_MAX : m;
    }
    for (uint32_t i = 0u; i < mesh_count; ++i) {
        const uint32_t m = mat[i] - 1u;
        char skin[64], morph[64];
        mat[i] = 0u;
        if (m >= material_count || meshes[i].forward) continue;
        /* A refit has to repeat the micromap of the build, so deformed meshes keep the shader test. */
        snprintf(skin, sizeof(skin), "skin/%u.mskin", i);
        snprintf(morph, sizeof(morph), "morph/%u.mmorph", i);
        if (malphas_mpak_find_path(mpak, skin, &sl) == 0 || malphas_mpak_find_path(mpak, morph, &sl) == 0) continue;
        if (!set->materials[m].alpha && !malphas_omm_load_material(mpak, m, &infos[m], &set->materials[m])) continue;
        mat[i] = m + 1u;
        prims += meshes[i].index_count / 3u;
    }
    /* An entry takes up to 256 bytes, so 2^24 of them would overflow data_bytes. */
    if (prims == 0u || prims >= 1u << 24u) goto fail;
    while (slots / 2u < prims) slots *= 2u;
    set->slot_mask = slots - 1u;
    set->triangles = (MalphasOmmTriangle*)malloc((size_t)prims * sizeof(*set->triangles));
    set->prims     = (uint32_t*)malloc((size_t)prims * sizeof(*set->prims));
    set->slots     = (uint32_t*)calloc(slots, sizeof(*set->slots));
    if (!set->triangles || !set->prims || !set->slots) goto fail;
    for (uint32_t i = 0u; i < mesh_count; ++i) {
        if (!mat[i]) continue;
        const MalphasOmmMaterial* m = &set->materials[mat[i] - 1u];
        set->mesh_first[i] = set->prim_count + 1u;
        for (uint32_t c = 0u; c + 2u < meshes[i].index_count; c += 3u) {
            float uv[6];
            for (uint32_t k = 0u; k < 6u; ++k) uv[k] = meshes[i].attrs[meshes[i].indices[c + k / 2u]].uv[k & 1u] * m->uv_scale;
            malphas_omm_set_add(set, &m->mask, uv, max_level);
        }
    }
    set->data = (uint8_t*)malloc(set->data_bytes);
    if (!set->data) goto fail;
    free(mat);
    return 1;

fail:
    free(mat);
    malphas_omm_set_free(set);
    return 0;
}

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_OMM_H */
