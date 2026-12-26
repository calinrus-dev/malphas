#ifndef MALPHAS_VK_GUIDE_BVH_H
#define MALPHAS_VK_GUIDE_BVH_H

#include "vk_mesh.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "vk_alpha_sort.h"

/* Preorder BVH over immutable MINST transforms. The escape index skips a subtree. */
typedef struct GuideNode32 {
    float lo[3];
    uint32_t escape;
    float hi[3];
    uint32_t slot;
} GuideNode32;
MALPHAS_STATIC_ASSERT(sizeof(GuideNode32) == 32, "GuideNode32 layout");

static inline void guide_grow(GuideNode32* node, const GuideNode32* by) {
    for (unsigned k = 0; k < 3; ++k) {
        node->lo[k] = by->lo[k] < node->lo[k] ? by->lo[k] : node->lo[k];
        node->hi[k] = by->hi[k] > node->hi[k] ? by->hi[k] : node->hi[k];
    }
}

static inline float guide_half_area(const GuideNode32* node) {
    const float x = node->hi[0] - node->lo[0], y = node->hi[1] - node->lo[1], z = node->hi[2] - node->lo[2];
    return x * y + y * z + z * x;
}

typedef struct GuideBuild {
    GuideNode32*   dst;
    GuideNode32*   leaves;
    AlphaSortItem* keys;     /* sorts one axis */
    uint32_t*      order[3]; /* leaves from low to high center on each axis */
    uint32_t*      spare;
    float*         cost;
    uint8_t*       right;    /* 1 for a leaf in the second half of a split */
} GuideBuild;

/* Leaves with equal centers keep their slot order. */
static void guide_sort_axis(const GuideBuild* g, uint32_t first, uint32_t n, unsigned k) {
    for (uint32_t i = 0u; i < n; ++i) {
        const GuideNode32* leaf = g->leaves + first + i;
        const float center = leaf->lo[k] + leaf->hi[k] + 0.0f; /* the sum turns -0 into 0 */
        uint32_t bits;
        memcpy(&bits, &center, sizeof(bits));
        sort_key_store(&g->keys[i], (uint64_t)(bits ^ (bits >> 31u ? UINT32_MAX : 0x80000000u)) << 32u | (first + i));
    }
    malphas_sort_keys(g->keys, n);
    for (uint32_t i = 0u; i < n; ++i) g->order[k][first + i] = (uint32_t)sort_key_load(&g->keys[i]);
}

/* Splits where the surface area heuristic expects the fewest visits. An eighth of the leaves on each side bounds the depth.
 * The three orders hold the same n leaves from `first` on, and a split keeps each half in order. */
static void guide_partition(const GuideBuild* g, uint32_t at, uint32_t first, uint32_t n) {
    GuideNode32 node = g->leaves[g->order[2][first]];
    node.escape = at + n * 2u - 1u;
    if (n > 1u) {
        unsigned axis = 2u;
        uint32_t left = n / 2u;
        float best = INFINITY;
        for (unsigned k = 0; k < 3; ++k) {
            const uint32_t* order = g->order[k] + first;
            node = g->leaves[order[n - 1u]];
            for (uint32_t i = n - 1u; i > 0u; --i) {
                guide_grow(&node, g->leaves + order[i]);
                g->cost[i] = guide_half_area(&node) * (float)(n - i);
            }
            GuideNode32 low = g->leaves[order[0]];
            for (uint32_t i = 1u; i < n; ++i) {
                const float c = guide_half_area(&low) * (float)i + g->cost[i];
                if (i >= n / 8u && n - i >= n / 8u && c < best) { best = c; axis = k; left = i; }
                guide_grow(&low, g->leaves + order[i]);
            }
            guide_grow(&node, g->leaves + order[0]);
        }
        node.escape = at + n * 2u - 1u;
        node.slot = UINT32_MAX;
        for (uint32_t i = 0u; i < n; ++i) g->right[g->order[axis][first + i]] = i >= left;
        for (unsigned k = 0; k < 3; ++k) {
            uint32_t* order = g->order[k] + first;
            uint32_t to = 0u, over = 0u;
            if (k == axis) continue;
            for (uint32_t i = 0u; i < n; ++i) {
                const uint32_t leaf = order[i], r = g->right[leaf];
                order[to] = leaf;
                g->spare[over] = leaf;
                to += 1u - r;
                over += r;
            }
            memcpy(order + to, g->spare, over * sizeof(*order));
        }
        guide_partition(g, at + 1u, first, left);
        guide_partition(g, at + 2u * left, first + left, n - left);
    }
    g->dst[at] = node;
}

static void guide_subtree(const GuideBuild* g, uint32_t at, uint32_t first, uint32_t n) {
    for (unsigned k = 0; k < 3; ++k) guide_sort_axis(g, first, n, k);
    guide_partition(g, at, first, n);
}

/* Caller supplies 2*n - 1 nodes. `group` drops the meshes at 0 and lists those at 2 after those at 1. NULL puts all at 1.
 * Fall back to the full live list if bounds are invalid. */
static inline int malphas_guide_build(GuideNode32* dst, const MinstRecord64* instances, uint32_t n,
                                      const GpuMeshBounds32* meshes, uint32_t mesh_count, const uint8_t* group) {
    if (!dst || !instances || !meshes || !mesh_count || !n || n > 65536u) return 0;
    /* One block, largest alignment first. */
    GuideNode32* leaves = (GuideNode32*)malloc((size_t)n * (sizeof(*leaves) + sizeof(AlphaSortItem) + 4u * sizeof(uint32_t) + sizeof(float) + 1u));
    if (!leaves) return 0;
    uint32_t ahead = 0u;
    for (uint32_t i = 0u; group && i < n; ++i) ahead += group[instances[i].mesh_id < mesh_count ? instances[i].mesh_id : 0u] == 1u;
    uint32_t next[2] = { 0u, ahead };
    for (uint32_t i = 0; i < n; ++i) {
        const MinstRecord64* rec = instances + i;
        const uint32_t mesh = rec->mesh_id < mesh_count ? rec->mesh_id : 0u;
        const GpuMeshBounds32* b = meshes + mesh;
        if (group && !group[mesh]) continue;
        GuideNode32* leaf = leaves + next[group ? group[mesh] - 1u : 0u]++;
        int sphere = (b->proxy_flags & MALPHAS_MESH_SPHERE_PROXY) != 0u;
        leaf->slot = i;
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
            leaf->lo[k] = lo - margin;
            leaf->hi[k] = hi + margin;
        }
    }
    const uint32_t kept = next[0] + next[1] - ahead;
    if (kept) {
        AlphaSortItem* keys = (AlphaSortItem*)(leaves + n);
        uint32_t* order = (uint32_t*)(keys + n);
        float* cost = (float*)(order + 4u * (size_t)n);
        const GuideBuild g = { dst, leaves, keys, { order, order + n, order + 2u * (size_t)n }, order + 3u * (size_t)n, cost, (uint8_t*)(cost + n) };
        if (ahead && ahead < kept) {
            GuideNode32 root = leaves[0];
            for (uint32_t i = 1u; i < kept; ++i) guide_grow(&root, leaves + i);
            root.escape = 2u * kept - 1u;
            root.slot = UINT32_MAX;
            dst[0] = root;
            guide_subtree(&g, 1u, 0u, ahead);
            guide_subtree(&g, 2u * ahead, ahead, kept - ahead);
        } else {
            guide_subtree(&g, 0u, 0u, kept);
        }
    }
    free(leaves);
    return kept != 0u;
}
#endif
