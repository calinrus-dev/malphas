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
#include <math.h>
#include <stddef.h>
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
#define VK_BUFFER_USAGE_MICROMAP_BUILD_INPUT_READ_ONLY_BIT_EXT              0x00800000u
#define VK_BUFFER_USAGE_MICROMAP_STORAGE_BIT_EXT                            0x01000000u
#define VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT                               0u
#define VK_BUILD_MICROMAP_MODE_BUILD_EXT                                    0u
#define VK_BUILD_MICROMAP_PREFER_FAST_TRACE_BIT_EXT                         0x00000001u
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

static inline uint32_t malphas_omm_texel(const MalphasOmmAlphaMask* mask, int64_t x, int64_t y) {
    const int64_t w = (int64_t)mask->width, h = (int64_t)mask->height;
    x %= w;
    y %= h;
    return mask->alpha_u8[(size_t)((y < 0 ? y + h : y) * w + (x < 0 ? x + w : x))];
}

/* Classifies one triangle given in texel units with texel centers on integers. */
static inline uint32_t malphas_omm_classify_micro(const MalphasOmmAlphaMask* mask, double p[3][2], double margin) {
    const double cx = (p[0][0] + p[1][0] + p[2][0]) / 3.0, cy = (p[0][1] + p[1][1] + p[2][1]) / 3.0;
    const int64_t ix = (int64_t)floor(cx), iy = (int64_t)floor(cy);
    const double fx = cx - (double)ix, fy = cy - (double)iy;
    const double center =
        (1.0 - fy) * ((1.0 - fx) * malphas_omm_texel(mask, ix, iy) + fx * malphas_omm_texel(mask, ix + 1, iy)) +
        fy * ((1.0 - fx) * malphas_omm_texel(mask, ix, iy + 1) + fx * malphas_omm_texel(mask, ix + 1, iy + 1));
    const uint32_t threshold = mask->alpha_cutoff * 255u;
    const uint32_t unknown = center * mask->alpha_base >= (double)threshold
        ? MALPHAS_OMM_UNKNOWN_OPAQUE : MALPHAS_OMM_UNKNOWN_TRANSPARENT;

    const int64_t x0 = (int64_t)floor(fmin(p[0][0], fmin(p[1][0], p[2][0])) - margin);
    const int64_t x1 = (int64_t)floor(fmax(p[0][0], fmax(p[1][0], p[2][0])) + margin);
    const int64_t y0 = (int64_t)floor(fmin(p[0][1], fmin(p[1][1], p[2][1])) - margin);
    const int64_t y1 = (int64_t)floor(fmax(p[0][1], fmax(p[1][1], p[2][1])) + margin);
    if ((x1 - x0 + 1) > MALPHAS_OMM_MAX_CELLS / (y1 - y0 + 1)) return unknown;

    /* Inward edge normals. bias reaches the cell corner farthest along each normal. */
    const double area = (p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[1][1] - p[0][1]) * (p[2][0] - p[0][0]);
    const double side = area < 0.0 ? -1.0 : 1.0;
    double nx[3], ny[3], bias[3];
    for (uint32_t e = 0u; e < 3u; ++e) {
        const double* a = p[e];
        const double* b = p[(e + 1u) % 3u];
        nx[e]   = (a[1] - b[1]) * side;
        ny[e]   = (b[0] - a[0]) * side;
        bias[e] = fmax(nx[e], 0.0) + fmax(ny[e], 0.0) + margin * (fabs(nx[e]) + fabs(ny[e])) -
                  nx[e] * a[0] - ny[e] * a[1];
    }

    /* Linear filtering stays between the four texels of a cell, so their verdicts bound every sample. */
    uint32_t seen = 0u;
    for (int64_t y = y0; y <= y1; ++y) {
        for (int64_t x = x0; x <= x1; ++x) {
            uint32_t outside = 0u;
            for (uint32_t e = 0u; e < 3u; ++e) {
                outside |= nx[e] * (double)x + ny[e] * (double)y + bias[e] < 0.0 ? 1u : 0u;
            }
            if (outside) continue;
            for (uint32_t c = 0u; c < 4u; ++c) {
                const uint32_t a = malphas_omm_texel(mask, x + (int64_t)(c & 1u), y + (int64_t)(c >> 1u));
                seen |= mask->alpha_base * a >= threshold ? 2u : 1u;
            }
            if (seen == 3u) return unknown;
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

    for (uint32_t iv = 0u; iv < n; ++iv) {
        for (uint32_t iu = 0u; iu + iv < n; ++iu) {
            for (uint32_t upper = 0u; upper < (iu + iv + 1u < n ? 2u : 1u); ++upper) {
                const uint32_t corner[3][2] = {
                    { iu + upper, iv + upper }, { iu + 1u, iv }, { iu, iv + 1u }
                };
                double q[3][2];
                for (uint32_t c = 0u; c < 3u; ++c) {
                    const double u = (double)corner[c][0] / n, v = (double)corner[c][1] / n;
                    for (uint32_t k = 0u; k < 2u; ++k) {
                        q[c][k] = p[0][k] * (1.0 - u - v) + p[1][k] * u + p[2][k] * v;
                    }
                }
                uint32_t s = finite ? malphas_omm_classify_micro(mask, q, margin) : MALPHAS_OMM_UNKNOWN_OPAQUE;
                if (format == VK_OPACITY_MICROMAP_FORMAT_2_STATE_EXT && s > MALPHAS_OMM_OPAQUE) s = MALPHAS_OMM_OPAQUE;
                states[malphas_omm_micro_tri_index(iu, iv, upper, level)] = (uint8_t)s;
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

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_OMM_H */
