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

static inline void guide_grow(GuideNode32* node, const GuideNode32* by) {
    for (unsigned k = 0; k < 3; ++k) {
        node->lo[k] = fminf(node->lo[k], by->lo[k]);
        node->hi[k] = fmaxf(node->hi[k], by->hi[k]);
    }
}

static inline float guide_half_area(const GuideNode32* node) {
    const float x = node->hi[0] - node->lo[0], y = node->hi[1] - node->lo[1], z = node->hi[2] - node->lo[2];
    return x * y + y * z + z * x;
}

/* Splits where the surface area heuristic expects the fewest visits. An eighth of the leaves on each side bounds the depth.
 * `cost` holds n floats. */
static void guide_partition(GuideNode32* dst, uint32_t at, GuideNode32* leaves, float* cost, uint32_t n) {
    static int (*const compare[3])(const void*, const void*) = { guide_compare_x, guide_compare_y, guide_compare_z };
    GuideNode32 node = leaves[0];
    node.escape = at + n * 2u - 1u;
    if (n > 1u) {
        node.slot = UINT32_MAX;
        unsigned axis = 2u;
        uint32_t left = n / 2u;
        float best = INFINITY;
        for (unsigned k = 0; k < 3; ++k) {
            qsort(leaves, n, sizeof(*leaves), compare[k]);
            node = (GuideNode32){ { leaves[n - 1u].lo[0], leaves[n - 1u].lo[1], leaves[n - 1u].lo[2] }, node.escape,
                                  { leaves[n - 1u].hi[0], leaves[n - 1u].hi[1], leaves[n - 1u].hi[2] }, UINT32_MAX };
            for (uint32_t i = n - 1u; i > 0u; --i) {
                guide_grow(&node, leaves + i);
                cost[i] = guide_half_area(&node) * (float)(n - i);
            }
            GuideNode32 low = leaves[0];
            for (uint32_t i = 1u; i < n; ++i) {
                const float c = guide_half_area(&low) * (float)i + cost[i];
                if (i >= n / 8u && n - i >= n / 8u && c < best) { best = c; axis = k; left = i; }
                guide_grow(&low, leaves + i);
            }
        }
        guide_grow(&node, leaves);
        if (axis != 2u) qsort(leaves, n, sizeof(*leaves), compare[axis]);
        guide_partition(dst, at + 1u, leaves, cost, left);
        guide_partition(dst, at + 2u * left, leaves + left, cost, n - left);
    }
    dst[at] = node;
}

/* Caller supplies 2*n - 1 nodes. `solid` marks the meshes to keep, all without it. Fall back to the full live list if
 * bounds are invalid. */
static inline int malphas_guide_build(GuideNode32* dst, const MinstRecord64* instances, uint32_t n,
                                      const GpuMeshBounds32* meshes, uint32_t mesh_count, const uint8_t* solid) {
    if (!dst || !instances || !meshes || !mesh_count || !n || n > 65536u) return 0;
    GuideNode32* leaves = (GuideNode32*)calloc(n, sizeof(*leaves));
    float* cost = (float*)calloc(n, sizeof(*cost));
    if (!leaves || !cost) { free(leaves); free(cost); return 0; }
    uint32_t kept = 0u;
    for (uint32_t i = 0; i < n; ++i) {
        const MinstRecord64* rec = instances + i;
        const uint32_t mesh = rec->mesh_id < mesh_count ? rec->mesh_id : 0u;
        const GpuMeshBounds32* b = meshes + mesh;
        if (solid && !solid[mesh]) continue;
        int sphere = (b->proxy_flags & MALPHAS_MESH_SPHERE_PROXY) != 0u;
        leaves[kept].slot = i;
        for (unsigned k = 0; k < 3; ++k) {
            const float* row = rec->world + k * 4u;
            float lo = row[3], hi = row[3], scale = fabsf(row[3]);
            for (unsigned j = 0; j < 3; ++j) {
                float a = row[j] * (sphere ? -0.5f : b->min_p[j]);
                float c = row[j] * (sphere ?  0.5f : b->max_p[j]);
                if (!isfinite(a) || !isfinite(c)) { free(leaves); free(cost); return 0; }
                scale += fmaxf(fabsf(a), fabsf(c));
                lo += fminf(a, c);
                hi += fmaxf(a, c);
            }
            float margin = 1e-4f * (1.0f + scale);
            if (!isfinite(lo - margin) || !isfinite(hi + margin)) { free(leaves); free(cost); return 0; }
            leaves[kept].lo[k] = lo - margin;
            leaves[kept].hi[k] = hi + margin;
        }
        ++kept;
    }
    if (kept) guide_partition(dst, 0u, leaves, cost, kept);
    free(leaves);
    free(cost);
    return kept != 0u;
}
#endif
