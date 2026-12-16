#ifndef MALPHAS_VK_GUIDE_BVH_H
#define MALPHAS_VK_GUIDE_BVH_H

#include "vk_mesh.h"
#include <math.h>
#include <stdlib.h>

/* Preorder BVH over immutable MINST transforms. The escape index skips a subtree. */
typedef struct GuideNode32 {
    float lo[3];
    uint32_t escape;
    float hi[3];
    uint32_t slot;
} GuideNode32;
MALPHAS_STATIC_ASSERT(sizeof(GuideNode32) == 32, "GuideNode32 layout");

static inline int guide_compare_axis(const void* lhs, const void* rhs, unsigned k) {
    const GuideNode32* a = (const GuideNode32*)lhs;
    const GuideNode32* b = (const GuideNode32*)rhs;
    const float x = a->lo[k] + a->hi[k], y = b->lo[k] + b->hi[k];
    if (x != y) return (x > y) - (x < y);
    return (a->slot > b->slot) - (a->slot < b->slot);
}

static int guide_compare_x(const void* a, const void* b) { return guide_compare_axis(a, b, 0); }
static int guide_compare_y(const void* a, const void* b) { return guide_compare_axis(a, b, 1); }
static int guide_compare_z(const void* a, const void* b) { return guide_compare_axis(a, b, 2); }

static void guide_partition(GuideNode32* dst, uint32_t at, GuideNode32* leaves, uint32_t n) {
    GuideNode32 node = leaves[0];
    node.escape = at + n * 2u - 1u;
    if (n > 1u) {
        node.slot = UINT32_MAX;
        for (uint32_t i = 1u; i < n; ++i) {
            for (unsigned k = 0; k < 3; ++k) {
                node.lo[k] = fminf(node.lo[k], leaves[i].lo[k]);
                node.hi[k] = fmaxf(node.hi[k], leaves[i].hi[k]);
            }
        }
        float extent[3];
        for (unsigned k = 0; k < 3; ++k) extent[k] = node.hi[k] - node.lo[k];
        unsigned axis = extent[1] > extent[0] ? 1u : 0u;
        if (extent[2] > extent[axis]) axis = 2u;
        qsort(leaves, n, sizeof(*leaves), axis == 0 ? guide_compare_x : axis == 1 ? guide_compare_y : guide_compare_z);
        uint32_t left = n / 2u;
        guide_partition(dst, at + 1u, leaves, left);
        guide_partition(dst, at + 2u * left, leaves + left, n - left);
    }
    dst[at] = node;
}

/* Caller supplies 2*n - 1 nodes. Fall back to the full live list if bounds are invalid. */
static inline int malphas_guide_build(GuideNode32* dst, const MinstRecord64* instances, uint32_t n,
                                      const GpuMeshBounds32* meshes, uint32_t mesh_count) {
    if (!dst || !instances || !meshes || !mesh_count || !n || n > 65536u) return 0;
    GuideNode32* leaves = (GuideNode32*)calloc(n, sizeof(*leaves));
    if (!leaves) return 0;
    for (uint32_t i = 0; i < n; ++i) {
        const MinstRecord64* rec = instances + i;
        const GpuMeshBounds32* b = meshes + (rec->mesh_id < mesh_count ? rec->mesh_id : 0u);
        int sphere = (b->proxy_flags & MALPHAS_MESH_SPHERE_PROXY) != 0u;
        leaves[i].slot = i;
        for (unsigned k = 0; k < 3; ++k) {
            const float* row = rec->world + k * 4u;
            float lo = row[3], hi = row[3], scale = fabsf(row[3]);
            for (unsigned j = 0; j < 3; ++j) {
                float a = row[j] * (sphere ? -0.5f : b->min_p[j]);
                float c = row[j] * (sphere ?  0.5f : b->max_p[j]);
                if (!isfinite(a) || !isfinite(c)) { free(leaves); return 0; }
                scale += fmaxf(fabsf(a), fabsf(c));
                lo += fminf(a, c);
                hi += fmaxf(a, c);
            }
            float margin = 1e-4f * (1.0f + scale);
            if (!isfinite(lo - margin) || !isfinite(hi + margin)) { free(leaves); return 0; }
            leaves[i].lo[k] = lo - margin;
            leaves[i].hi[k] = hi + margin;
        }
    }
    guide_partition(dst, 0u, leaves, n);
    free(leaves);
    return 1;
}
#endif
