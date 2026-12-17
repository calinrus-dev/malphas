#ifndef MALPHAS_VK_ALPHA_SORT_H
#define MALPHAS_VK_ALPHA_SORT_H

#include <stdint.h>

typedef struct AlphaSortItem {
    uint32_t inst_idx;
    float dist_sq;
} AlphaSortItem;

/* Draw far to near and preserve packed order at equal distances. */
static inline int alpha_before(AlphaSortItem a, AlphaSortItem b) {
    return a.dist_sq > b.dist_sq || (a.dist_sq == b.dist_sq && a.inst_idx < b.inst_idx);
}

/* The last item to draw sits at the root of the heap. */
static inline void alpha_sift(AlphaSortItem* items, uint32_t root, uint32_t count) {
    AlphaSortItem key = items[root];
    for (uint32_t j = root * 2u + 1u; j < count; j = j * 2u + 1u) {
        if (j + 1u < count && alpha_before(items[j], items[j+1u])) ++j;
        if (!alpha_before(key, items[j])) break;
        items[root] = items[j];
        root = j;
    }
    items[root] = key;
}

static inline void malphas_alpha_sort(AlphaSortItem* items, uint32_t count) {
    for (uint32_t i = count / 2u; i > 0u; --i) alpha_sift(items, i-1u, count);
    while (count > 1u) {
        AlphaSortItem last = items[0];
        items[0] = items[--count];
        items[count] = last;
        alpha_sift(items, 0u, count);
    }
}
#endif
