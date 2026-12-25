#ifndef MALPHAS_VK_ALPHA_SORT_H
#define MALPHAS_VK_ALPHA_SORT_H

#include <stdint.h>
#include <string.h>

typedef struct AlphaSortItem {
    uint32_t inst_idx;
    float dist_sq;
} AlphaSortItem;

/* While they are sorted, items hold a 64-bit key instead of their fields. */
static inline uint64_t sort_key_load(const AlphaSortItem* item) {
    uint64_t key;
    memcpy(&key, item, sizeof(key));
    return key;
}

static inline void sort_key_store(AlphaSortItem* item, uint64_t key) { memcpy(item, &key, sizeof(key)); }

/* Sorts keys in ascending order, in place. Each pass splits their range in up to 256 parts, so eight passes are the most
 * that 64 bits can take. */
static inline void malphas_sort_keys(AlphaSortItem* items, uint32_t count) {
    if (count <= 64u) {
        for (uint32_t i = 1u; i < count; ++i) {
            const uint64_t key = sort_key_load(&items[i]);
            uint32_t at = i;
            for (; at > 0u && sort_key_load(&items[at - 1u]) > key; --at) items[at] = items[at - 1u];
            sort_key_store(&items[at], key);
        }
        return;
    }
    uint64_t lo = UINT64_MAX, hi = 0u;
    for (uint32_t i = 0u; i < count; ++i) {
        const uint64_t key = sort_key_load(&items[i]);
        lo = key < lo ? key : lo;
        hi = key > hi ? key : hi;
    }
    uint32_t shift = 0u, next[256], end[256] = { 0u };
    while ((hi - lo) >> shift > 255u) ++shift;
    for (uint32_t i = 0u; i < count; ++i) ++end[(sort_key_load(&items[i]) - lo) >> shift];
    for (uint32_t b = 0u, sum = 0u; b < 256u; ++b) {
        next[b] = sum;
        sum += end[b];
        end[b] = sum;
    }
    for (uint32_t b = 0u, begin = 0u; b < 256u; begin = end[b++]) {
        while (next[b] < end[b]) {
            uint64_t key = sort_key_load(&items[next[b]]);
            for (uint32_t to; (to = (uint32_t)((key - lo) >> shift)) != b;) {
                AlphaSortItem* slot = &items[next[to]++];
                const uint64_t moved = sort_key_load(slot);
                sort_key_store(slot, key);
                key = moved;
            }
            sort_key_store(&items[next[b]++], key);
        }
        if (shift > 0u && end[b] - begin > 1u) malphas_sort_keys(items + begin, end[b] - begin);
    }
}

/* Draw far to near and preserve packed order at equal distances. Squared distances are never negative, so their bits
 * sort like their values. */
static inline void malphas_alpha_sort(AlphaSortItem* items, uint32_t count) {
    for (uint32_t i = 0u; i < count; ++i) {
        uint32_t bits;
        memcpy(&bits, &items[i].dist_sq, sizeof(bits));
        sort_key_store(&items[i], (uint64_t)~bits << 32u | items[i].inst_idx);
    }
    malphas_sort_keys(items, count);
    for (uint32_t i = 0u; i < count; ++i) {
        const uint64_t key = sort_key_load(&items[i]);
        const uint32_t bits = ~(uint32_t)(key >> 32u);
        items[i].inst_idx = (uint32_t)key;
        memcpy(&items[i].dist_sq, &bits, sizeof(bits));
    }
}
#endif
