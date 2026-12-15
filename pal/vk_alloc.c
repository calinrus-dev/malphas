#include "vk_alloc.h"
#include <stdlib.h>
#include <string.h>

#if defined(_MSC_VER)
  #include <intrin.h>
#endif

#define TLSF_NONE UINT32_MAX
#define TLSF_SMALL_THRESHOLD (1ULL << (MALPHAS_TLSF_ALIGN_SHIFT + MALPHAS_TLSF_SL_BITS)) /* 8192 */

typedef struct TlsfNode {
    uint64_t offset;
    uint64_t size;
    uint32_t block_idx;
    uint32_t phys_prev;
    uint32_t phys_next;
    uint32_t free_prev;
    uint32_t free_next;
    uint32_t is_free;
} TlsfNode;

typedef struct TlsfSuperBlock {
    uint64_t device_memory;
    uint64_t size_bytes;
    void*    mapped_base;
    uint32_t first_node;
    uint32_t alloc_count;
    uint32_t active;
    uint32_t host_mapped;
} TlsfSuperBlock;

struct MalphasVramPool {
    uint32_t       mem_type;
    uint32_t       resource_class;
    uint32_t       host_vis;
    uint32_t       bda_enabled;
    uint64_t       block_bytes;

    uint32_t       fl_bitmap;
    uint32_t       sl_bitmap[MALPHAS_TLSF_FL_MAX];
    uint32_t       bins[MALPHAS_TLSF_FL_MAX][MALPHAS_TLSF_SL_COUNT];

    TlsfSuperBlock* blocks;
    uint32_t        block_cap;
    uint32_t        active_blocks;

    TlsfNode*       nodes;
    uint32_t        node_cap;
    uint32_t        node_free_head;

    uint64_t        reserved_bytes;
    uint64_t        used_bytes;
    uint32_t        active_allocs;
    uint32_t        free_nodes;
};

static uint32_t tlsf_ffs32(uint32_t v) {
#if defined(_MSC_VER)
    unsigned long idx = 0;
    _BitScanForward(&idx, (unsigned long)v);
    return (uint32_t)idx;
#elif defined(__GNUC__) || defined(__clang__)
    return (uint32_t)__builtin_ctz(v);
#else
    uint32_t i = 0u;
    while (((v >> i) & 1u) == 0u) ++i;
    return i;
#endif
}

static uint32_t tlsf_fls64(uint64_t v) {
#if defined(_MSC_VER) && defined(_M_X64)
    unsigned long idx = 0;
    _BitScanReverse64(&idx, v);
    return (uint32_t)idx;
#elif defined(__GNUC__) || defined(__clang__)
    return 63u - (uint32_t)__builtin_clzll(v);
#else
    uint32_t i = 63u;
    while (i > 0u && ((v >> i) & 1ULL) == 0ULL) --i;
    return i;
#endif
}

static uint64_t align_up_u64(uint64_t v, uint64_t a) {
    uint64_t mask = a - 1ULL;
    if (v > UINT64_MAX - mask) return 0ULL;
    return (v + mask) & ~mask;
}

static uint32_t is_pow2_u64(uint64_t v) {
    return (v != 0ULL) && ((v & (v - 1ULL)) == 0ULL);
}

static void tlsf_mapping_insert(uint64_t size, uint32_t* out_fl, uint32_t* out_sl) {
    if (size < TLSF_SMALL_THRESHOLD) {
        *out_fl = 0u;
        *out_sl = (uint32_t)(size >> MALPHAS_TLSF_ALIGN_SHIFT);
    } else {
        uint32_t fl_raw = tlsf_fls64(size);
        uint32_t fl     = fl_raw - (MALPHAS_TLSF_ALIGN_SHIFT + MALPHAS_TLSF_SL_BITS - 1u);
        uint32_t sl     = (uint32_t)((size >> (fl_raw - MALPHAS_TLSF_SL_BITS)) ^ (uint64_t)MALPHAS_TLSF_SL_COUNT);
        if (fl >= MALPHAS_TLSF_FL_MAX) {
            fl = MALPHAS_TLSF_FL_MAX - 1u;
            sl = MALPHAS_TLSF_SL_COUNT - 1u;
        }
        *out_fl = fl;
        *out_sl = sl;
    }
}

static void tlsf_mapping_search(uint64_t size, uint32_t* out_fl, uint32_t* out_sl) {
    if (size >= TLSF_SMALL_THRESHOLD) {
        uint32_t fl_raw = tlsf_fls64(size);
        uint64_t round  = (1ULL << (fl_raw - MALPHAS_TLSF_SL_BITS)) - 1ULL;
        if (size <= UINT64_MAX - round) {
            size += round;
        }
    }
    tlsf_mapping_insert(size, out_fl, out_sl);
}

static int32_t pool_grow_nodes(MalphasVramPool* p) {
    uint32_t old_cap = p->node_cap;
    uint32_t new_cap = (old_cap == 0u) ? 256u : (old_cap * 2u);
    TlsfNode* mem = (TlsfNode*)realloc(p->nodes, (size_t)new_cap * sizeof(TlsfNode));
    if (!mem) return -1;
    p->nodes = mem;
    for (uint32_t i = old_cap; i < new_cap; ++i) {
        memset(&p->nodes[i], 0, sizeof(TlsfNode));
        p->nodes[i].free_next = (i + 1u < new_cap) ? (i + 1u) : p->node_free_head;
    }
    p->node_free_head = old_cap;
    p->node_cap       = new_cap;
    return 0;
}

static uint32_t pool_alloc_node(MalphasVramPool* p) {
    if (p->node_free_head == TLSF_NONE) {
        if (pool_grow_nodes(p) != 0) return TLSF_NONE;
    }
    uint32_t idx = p->node_free_head;
    p->node_free_head = p->nodes[idx].free_next;
    memset(&p->nodes[idx], 0, sizeof(TlsfNode));
    p->nodes[idx].phys_prev = TLSF_NONE;
    p->nodes[idx].phys_next = TLSF_NONE;
    p->nodes[idx].free_prev = TLSF_NONE;
    p->nodes[idx].free_next = TLSF_NONE;
    return idx;
}

static void pool_release_node(MalphasVramPool* p, uint32_t idx) {
    p->nodes[idx].is_free   = 0u;
    p->nodes[idx].size      = 0ULL;
    p->nodes[idx].free_next = p->node_free_head;
    p->node_free_head       = idx;
}

static void pool_insert_free(MalphasVramPool* p, uint32_t idx) {
    uint32_t fl = 0u, sl = 0u;
    tlsf_mapping_insert(p->nodes[idx].size, &fl, &sl);
    uint32_t head = p->bins[fl][sl];
    p->nodes[idx].is_free   = 1u;
    p->nodes[idx].free_prev = TLSF_NONE;
    p->nodes[idx].free_next = head;
    if (head != TLSF_NONE) {
        p->nodes[head].free_prev = idx;
    }
    p->bins[fl][sl]   = idx;
    p->fl_bitmap     |= (1u << fl);
    p->sl_bitmap[fl] |= (1u << sl);
    p->free_nodes    += 1u;
}

static void pool_remove_free(MalphasVramPool* p, uint32_t idx) {
    uint32_t fl = 0u, sl = 0u;
    tlsf_mapping_insert(p->nodes[idx].size, &fl, &sl);
    uint32_t prev = p->nodes[idx].free_prev;
    uint32_t next = p->nodes[idx].free_next;
    if (next != TLSF_NONE) p->nodes[next].free_prev = prev;
    if (prev != TLSF_NONE) {
        p->nodes[prev].free_next = next;
    } else {
        p->bins[fl][sl] = next;
        if (next == TLSF_NONE) {
            p->sl_bitmap[fl] &= ~(1u << sl);
            if (p->sl_bitmap[fl] == 0u) {
                p->fl_bitmap &= ~(1u << fl);
            }
        }
    }
    p->nodes[idx].is_free   = 0u;
    p->nodes[idx].free_prev = TLSF_NONE;
    p->nodes[idx].free_next = TLSF_NONE;
    p->free_nodes          -= 1u;
}

static uint32_t pool_find_suitable(MalphasVramPool* p, uint64_t search_size) {
    uint32_t fl = 0u, sl = 0u;
    tlsf_mapping_search(search_size, &fl, &sl);
    uint32_t sl_map = p->sl_bitmap[fl] & (~0u << sl);
    if (sl_map == 0u) {
        uint32_t fl_map = (fl + 1u < MALPHAS_TLSF_FL_MAX) ? (p->fl_bitmap & (~0u << (fl + 1u))) : 0u;
        if (fl_map == 0u) return TLSF_NONE;
        fl     = tlsf_ffs32(fl_map);
        sl_map = p->sl_bitmap[fl];
    }
    sl = tlsf_ffs32(sl_map);
    return p->bins[fl][sl];
}

static int32_t pool_add_superblock(
    MalphasVramAllocator* alloc,
    MalphasVramPool*      p,
    uint64_t              min_size,
    uint32_t*             out_block_idx,
    uint32_t*             out_node_idx
) {
    uint64_t sz = p->block_bytes;
    if (min_size > sz) {
        sz = align_up_u64(min_size, MALPHAS_TLSF_MIN_BLOCK);
        if (sz == 0ULL) return -1;
    }

    uint32_t slot = TLSF_NONE;
    for (uint32_t i = 0u; i < p->block_cap; ++i) {
        if (!p->blocks[i].active) {
            slot = i;
            break;
        }
    }
    if (slot == TLSF_NONE) {
        uint32_t old_cap = p->block_cap;
        uint32_t new_cap = (old_cap == 0u) ? 8u : (old_cap * 2u);
        TlsfSuperBlock* nb = (TlsfSuperBlock*)realloc(p->blocks, (size_t)new_cap * sizeof(TlsfSuperBlock));
        if (!nb) return -2;
        memset(nb + old_cap, 0, (size_t)(new_cap - old_cap) * sizeof(TlsfSuperBlock));
        p->blocks    = nb;
        p->block_cap = new_cap;
        slot         = old_cap;
    }

    uint64_t dev_mem = 0ULL;
    if (alloc->backend.alloc_mem(alloc->backend.ctx, p->mem_type, sz, p->bda_enabled, &dev_mem) != 0 || dev_mem == 0ULL) {
        return -3;
    }

    void* mapped = NULL;
    uint32_t host_mapped = 0u;
    if (p->host_vis && alloc->backend.map_mem) {
        if (alloc->backend.map_mem(alloc->backend.ctx, dev_mem, sz, &mapped) != 0) {
            alloc->backend.free_mem(alloc->backend.ctx, dev_mem);
            return -4;
        }
        host_mapped = 1u;
    }

    uint32_t nidx = pool_alloc_node(p);
    if (nidx == TLSF_NONE) {
        if (host_mapped && alloc->backend.unmap_mem) alloc->backend.unmap_mem(alloc->backend.ctx, dev_mem);
        alloc->backend.free_mem(alloc->backend.ctx, dev_mem);
        return -5;
    }

    TlsfSuperBlock* blk = &p->blocks[slot];
    blk->device_memory  = dev_mem;
    blk->size_bytes     = sz;
    blk->mapped_base    = mapped;
    blk->first_node     = nidx;
    blk->alloc_count    = 0u;
    blk->active         = 1u;
    blk->host_mapped    = host_mapped;

    p->nodes[nidx].offset    = 0ULL;
    p->nodes[nidx].size      = sz;
    p->nodes[nidx].block_idx = slot;
    pool_insert_free(p, nidx);

    p->active_blocks  += 1u;
    p->reserved_bytes += sz;
    if (out_block_idx) *out_block_idx = slot;
    if (out_node_idx)  *out_node_idx  = nidx;
    return 0;
}

static void pool_release_superblock(MalphasVramAllocator* alloc, MalphasVramPool* p, uint32_t bidx) {
    TlsfSuperBlock* blk = &p->blocks[bidx];
    if (!blk->active) return;
    if (blk->first_node != TLSF_NONE) {
        uint32_t n = blk->first_node;
        if (p->nodes[n].is_free) pool_remove_free(p, n);
        pool_release_node(p, n);
        blk->first_node = TLSF_NONE;
    }
    if (blk->host_mapped && alloc->backend.unmap_mem) {
        alloc->backend.unmap_mem(alloc->backend.ctx, blk->device_memory);
    }
    alloc->backend.free_mem(alloc->backend.ctx, blk->device_memory);
    p->reserved_bytes -= blk->size_bytes;
    p->active_blocks  -= 1u;
    memset(blk, 0, sizeof(*blk));
}

static MalphasVramPool* pool_get_or_create(
    MalphasVramAllocator* alloc,
    uint32_t              mem_type,
    uint32_t              resource_class,
    uint32_t              alloc_flags,
    uint32_t*             out_pool_idx
) {
    uint32_t pidx = mem_type * MALPHAS_VRAM_CLASS_COUNT + resource_class;
    *out_pool_idx = pidx;
    if (alloc->pools[pidx] != NULL) return alloc->pools[pidx];

    MalphasVramPool* p = (MalphasVramPool*)calloc(1u, sizeof(MalphasVramPool));
    if (!p) return NULL;
    p->mem_type       = mem_type;
    p->resource_class = resource_class;
    p->host_vis       = (resource_class == MALPHAS_VRAM_CLASS_LINEAR_HOST) ? 1u : 0u;
    p->bda_enabled    = (resource_class != MALPHAS_VRAM_CLASS_OPTIMAL) ? 1u : ((alloc_flags & MALPHAS_VRAM_ALLOC_FLAG_BDA) ? 1u : 0u);
    p->block_bytes    = p->host_vis ? alloc->default_host_block_bytes : alloc->default_device_block_bytes;
    p->node_free_head = TLSF_NONE;
    for (uint32_t fl = 0u; fl < MALPHAS_TLSF_FL_MAX; ++fl) {
        for (uint32_t sl = 0u; sl < MALPHAS_TLSF_SL_COUNT; ++sl) {
            p->bins[fl][sl] = TLSF_NONE;
        }
    }
    alloc->pools[pidx] = p;
    return p;
}

int32_t malphas_vram_init(
    MalphasVramAllocator*      alloc,
    const MalphasVkMemBackend* backend,
    uint64_t                   device_block_bytes,
    uint64_t                   host_block_bytes
) {
    if (!alloc || !backend || !backend->alloc_mem || !backend->free_mem) return -1;
    memset(alloc, 0, sizeof(*alloc));
    alloc->backend                    = *backend;
    alloc->default_device_block_bytes = device_block_bytes ? align_up_u64(device_block_bytes, MALPHAS_TLSF_MIN_BLOCK)
                                                           : MALPHAS_VRAM_DEFAULT_DEVICE_BLOCK;
    alloc->default_host_block_bytes   = host_block_bytes ? align_up_u64(host_block_bytes, MALPHAS_TLSF_MIN_BLOCK)
                                                         : MALPHAS_VRAM_DEFAULT_HOST_BLOCK;
    return 0;
}

void malphas_vram_destroy(MalphasVramAllocator* alloc) {
    if (!alloc) return;
    malphas_vram_transient_release(alloc);
    for (uint32_t i = 0u; i < MALPHAS_VRAM_MAX_POOLS; ++i) {
        MalphasVramPool* p = alloc->pools[i];
        if (!p) continue;
        for (uint32_t b = 0u; b < p->block_cap; ++b) {
            if (!p->blocks[b].active) continue;
            if (p->blocks[b].host_mapped && alloc->backend.unmap_mem) {
                alloc->backend.unmap_mem(alloc->backend.ctx, p->blocks[b].device_memory);
            }
            alloc->backend.free_mem(alloc->backend.ctx, p->blocks[b].device_memory);
        }
        free(p->blocks);
        free(p->nodes);
        free(p);
        alloc->pools[i] = NULL;
    }
    memset(alloc, 0, sizeof(*alloc));
}

int32_t malphas_vram_alloc(
    MalphasVramAllocator* alloc,
    uint32_t              mem_type,
    uint32_t              resource_class,
    uint64_t              size_bytes,
    uint64_t              alignment,
    uint32_t              alloc_flags,
    MalphasVramAlloc*     out
) {
    if (!alloc || !out || size_bytes == 0ULL ||
        mem_type >= MALPHAS_VRAM_MAX_MEM_TYPES ||
        resource_class >= MALPHAS_VRAM_CLASS_COUNT) {
        return -1;
    }
    memset(out, 0, sizeof(*out));

    uint64_t eff_align = alignment < MALPHAS_TLSF_MIN_BLOCK ? MALPHAS_TLSF_MIN_BLOCK : alignment;
    if (!is_pow2_u64(eff_align)) {
        uint32_t bit = tlsf_fls64(eff_align);
        if (bit >= 62u) return -2;
        eff_align = 1ULL << (bit + 1u);
    }
    uint64_t aligned_size = align_up_u64(size_bytes, MALPHAS_TLSF_MIN_BLOCK);
    if (aligned_size == 0ULL) return -2;

    uint32_t pidx = 0u;
    MalphasVramPool* p = pool_get_or_create(alloc, mem_type, resource_class, alloc_flags, &pidx);
    if (!p) return -3;

    /* Dedicated path for explicit dedicated flag or allocations >= half a super-block */
    if ((alloc_flags & MALPHAS_VRAM_ALLOC_FLAG_DEDICATED) != 0u || aligned_size >= (p->block_bytes / 2ULL)) {
        uint64_t dev_mem = 0ULL;
        uint32_t bda = (alloc_flags & MALPHAS_VRAM_ALLOC_FLAG_BDA) ? 1u : p->bda_enabled;
        if (alloc->backend.alloc_mem(alloc->backend.ctx, mem_type, aligned_size, bda, &dev_mem) != 0 || dev_mem == 0ULL) {
            return -4;
        }
        void* mapped = NULL;
        if ((resource_class == MALPHAS_VRAM_CLASS_LINEAR_HOST || (alloc_flags & MALPHAS_VRAM_ALLOC_FLAG_HOST_VIS)) &&
            alloc->backend.map_mem) {
            if (alloc->backend.map_mem(alloc->backend.ctx, dev_mem, aligned_size, &mapped) != 0) {
                alloc->backend.free_mem(alloc->backend.ctx, dev_mem);
                return -5;
            }
        }
        out->device_memory = dev_mem;
        out->offset        = 0ULL;
        out->size          = aligned_size;
        out->mapped        = mapped;
        out->pool_index    = pidx;
        out->block_index   = TLSF_NONE;
        out->node_index    = TLSF_NONE;
        out->flags         = alloc_flags | MALPHAS_VRAM_ALLOC_FLAG_DEDICATED;

        p->reserved_bytes        += aligned_size;
        p->used_bytes            += aligned_size;
        p->active_allocs         += 1u;
        alloc->current_used_bytes += aligned_size;
        if (alloc->current_used_bytes > alloc->peak_used_bytes) alloc->peak_used_bytes = alloc->current_used_bytes;
        alloc->total_alloc_calls += 1u;
        alloc->dedicated_allocs  += 1u;
        return 0;
    }

    uint64_t pad_slack   = (eff_align > MALPHAS_TLSF_MIN_BLOCK) ? (eff_align - MALPHAS_TLSF_MIN_BLOCK) : 0ULL;
    uint64_t search_size = aligned_size + pad_slack;
    uint32_t nidx        = pool_find_suitable(p, search_size);

    if (nidx == TLSF_NONE) {
        if (pool_add_superblock(alloc, p, search_size, NULL, &nidx) != 0) {
            return -6;
        }
    }

    /* Pre-reserve node capacity for up to 2 splits (front + back) before mutating node pointers */
    while (p->node_free_head == TLSF_NONE || p->nodes[p->node_free_head].free_next == TLSF_NONE) {
        if (pool_grow_nodes(p) != 0) return -7;
    }

    pool_remove_free(p, nidx);

    uint64_t orig_off   = p->nodes[nidx].offset;
    uint64_t orig_size  = p->nodes[nidx].size;
    uint32_t bidx       = p->nodes[nidx].block_idx;
    uint64_t aligned_off = align_up_u64(orig_off, eff_align);
    uint64_t front_pad  = aligned_off - orig_off;

    /* Split front alignment gap back into TLSF free bins */
    if (front_pad >= MALPHAS_TLSF_MIN_BLOCK) {
        uint32_t fidx = pool_alloc_node(p);
        p->nodes[fidx].offset    = orig_off;
        p->nodes[fidx].size      = front_pad;
        p->nodes[fidx].block_idx = bidx;
        p->nodes[fidx].phys_prev = p->nodes[nidx].phys_prev;
        p->nodes[fidx].phys_next = nidx;
        if (p->nodes[fidx].phys_prev != TLSF_NONE) {
            p->nodes[p->nodes[fidx].phys_prev].phys_next = fidx;
        } else {
            p->blocks[bidx].first_node = fidx;
        }
        p->nodes[nidx].phys_prev = fidx;
        p->nodes[nidx].offset    = aligned_off;
        p->nodes[nidx].size      = orig_size - front_pad;
        pool_insert_free(p, fidx);
    }

    /* Split trailing remainder back into TLSF free bins */
    uint64_t rem = p->nodes[nidx].size - aligned_size;
    if (rem >= MALPHAS_TLSF_MIN_BLOCK) {
        uint32_t ridx = pool_alloc_node(p);
        p->nodes[ridx].offset    = p->nodes[nidx].offset + aligned_size;
        p->nodes[ridx].size      = rem;
        p->nodes[ridx].block_idx = bidx;
        p->nodes[ridx].phys_prev = nidx;
        p->nodes[ridx].phys_next = p->nodes[nidx].phys_next;
        if (p->nodes[ridx].phys_next != TLSF_NONE) {
            p->nodes[p->nodes[ridx].phys_next].phys_prev = ridx;
        }
        p->nodes[nidx].phys_next = ridx;
        p->nodes[nidx].size      = aligned_size;
        pool_insert_free(p, ridx);
    }

    TlsfSuperBlock* blk = &p->blocks[bidx];
    blk->alloc_count   += 1u;
    p->active_allocs   += 1u;
    p->used_bytes      += p->nodes[nidx].size;
    alloc->current_used_bytes += p->nodes[nidx].size;
    if (alloc->current_used_bytes > alloc->peak_used_bytes) alloc->peak_used_bytes = alloc->current_used_bytes;
    alloc->total_alloc_calls += 1u;

    out->device_memory = blk->device_memory;
    out->offset        = p->nodes[nidx].offset;
    out->size          = p->nodes[nidx].size;
    out->mapped        = blk->mapped_base ? ((uint8_t*)blk->mapped_base + out->offset) : NULL;
    out->pool_index    = pidx;
    out->block_index   = bidx;
    out->node_index    = nidx;
    out->flags         = alloc_flags & ~MALPHAS_VRAM_ALLOC_FLAG_DEDICATED;
    return 0;
}

void malphas_vram_free(MalphasVramAllocator* alloc, MalphasVramAlloc* allocation) {
    if (!alloc || !allocation || allocation->device_memory == 0ULL) return;

    if (allocation->pool_index >= MALPHAS_VRAM_MAX_POOLS) {
        memset(allocation, 0, sizeof(*allocation));
        return;
    }
    MalphasVramPool* p = alloc->pools[allocation->pool_index];
    if (!p) {
        memset(allocation, 0, sizeof(*allocation));
        return;
    }

    if ((allocation->flags & MALPHAS_VRAM_ALLOC_FLAG_DEDICATED) != 0u) {
        if (allocation->mapped && alloc->backend.unmap_mem) {
            alloc->backend.unmap_mem(alloc->backend.ctx, allocation->device_memory);
        }
        alloc->backend.free_mem(alloc->backend.ctx, allocation->device_memory);
        p->reserved_bytes         -= allocation->size;
        p->used_bytes             -= allocation->size;
        p->active_allocs          -= 1u;
        alloc->current_used_bytes -= allocation->size;
        alloc->total_free_calls   += 1u;
        alloc->dedicated_allocs   -= 1u;
        memset(allocation, 0, sizeof(*allocation));
        return;
    }

    uint32_t nidx = allocation->node_index;
    uint32_t bidx = allocation->block_index;
    if (nidx >= p->node_cap || bidx >= p->block_cap || !p->blocks[bidx].active) {
        memset(allocation, 0, sizeof(*allocation));
        return;
    }

    uint64_t freed_sz          = p->nodes[nidx].size;
    p->used_bytes             -= freed_sz;
    p->active_allocs          -= 1u;
    p->blocks[bidx].alloc_count -= 1u;
    alloc->current_used_bytes -= freed_sz;
    alloc->total_free_calls   += 1u;

    /* Coalesce with physical next neighbor if free */
    uint32_t next = p->nodes[nidx].phys_next;
    if (next != TLSF_NONE && p->nodes[next].is_free) {
        pool_remove_free(p, next);
        p->nodes[nidx].size      += p->nodes[next].size;
        p->nodes[nidx].phys_next  = p->nodes[next].phys_next;
        if (p->nodes[nidx].phys_next != TLSF_NONE) {
            p->nodes[p->nodes[nidx].phys_next].phys_prev = nidx;
        }
        pool_release_node(p, next);
    }

    /* Coalesce with physical previous neighbor if free */
    uint32_t prev = p->nodes[nidx].phys_prev;
    if (prev != TLSF_NONE && p->nodes[prev].is_free) {
        pool_remove_free(p, prev);
        p->nodes[prev].size      += p->nodes[nidx].size;
        p->nodes[prev].phys_next  = p->nodes[nidx].phys_next;
        if (p->nodes[prev].phys_next != TLSF_NONE) {
            p->nodes[p->nodes[prev].phys_next].phys_prev = prev;
        }
        pool_release_node(p, nidx);
        nidx = prev;
    }

    pool_insert_free(p, nidx);

    /* Reclaim empty super-blocks automatically when pool keeps at least one warm block */
    if (p->blocks[bidx].alloc_count == 0u && p->active_blocks > 1u) {
        pool_release_superblock(alloc, p, bidx);
    }

    memset(allocation, 0, sizeof(*allocation));
}

uint32_t malphas_vram_trim(MalphasVramAllocator* alloc) {
    if (!alloc) return 0u;
    uint32_t released = 0u;
    for (uint32_t i = 0u; i < MALPHAS_VRAM_MAX_POOLS; ++i) {
        MalphasVramPool* p = alloc->pools[i];
        if (!p) continue;
        for (uint32_t b = 0u; b < p->block_cap; ++b) {
            if (p->blocks[b].active && p->blocks[b].alloc_count == 0u) {
                pool_release_superblock(alloc, p, b);
                released += 1u;
            }
        }
    }
    return released;
}

int32_t malphas_vram_transient_ensure(
    MalphasVramAllocator* alloc,
    uint32_t              mem_type,
    uint64_t              required_bytes,
    uint32_t              bda_enabled,
    uint64_t*             out_device_memory
) {
    if (!alloc || !out_device_memory || required_bytes == 0ULL) return -1;
    uint64_t aligned = align_up_u64(required_bytes, 65536ULL);
    if (aligned == 0ULL) return -2;

    if (alloc->transient.device_memory != 0ULL &&
        alloc->transient.mem_type == mem_type &&
        alloc->transient.bda_enabled == bda_enabled &&
        alloc->transient.capacity_bytes >= aligned) {
        *out_device_memory = alloc->transient.device_memory;
        return 0;
    }

    malphas_vram_transient_release(alloc);
    uint64_t mem = 0ULL;
    if (alloc->backend.alloc_mem(alloc->backend.ctx, mem_type, aligned, bda_enabled, &mem) != 0 || mem == 0ULL) {
        return -3;
    }
    alloc->transient.device_memory  = mem;
    alloc->transient.capacity_bytes = aligned;
    alloc->transient.mem_type       = mem_type;
    alloc->transient.bda_enabled    = bda_enabled;
    *out_device_memory              = mem;
    return 0;
}

void malphas_vram_transient_release(MalphasVramAllocator* alloc) {
    if (!alloc || alloc->transient.device_memory == 0ULL) return;
    alloc->backend.free_mem(alloc->backend.ctx, alloc->transient.device_memory);
    memset(&alloc->transient, 0, sizeof(alloc->transient));
}

void malphas_vram_get_stats(const MalphasVramAllocator* alloc, MalphasVramStats* out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!alloc) return;

    uint64_t total_free = 0ULL;
    uint64_t largest    = 0ULL;
    for (uint32_t i = 0u; i < MALPHAS_VRAM_MAX_POOLS; ++i) {
        const MalphasVramPool* p = alloc->pools[i];
        if (!p) continue;
        out->reserved_bytes     += p->reserved_bytes;
        out->used_bytes         += p->used_bytes;
        out->active_allocations += p->active_allocs;
        out->active_blocks      += p->active_blocks;
        out->free_block_count   += p->free_nodes;
        if (p->reserved_bytes > p->used_bytes) {
            total_free += (p->reserved_bytes - p->used_bytes);
        }
        if (p->fl_bitmap != 0u) {
            uint32_t max_fl = tlsf_fls64((uint64_t)p->fl_bitmap);
            uint32_t max_sl = tlsf_fls64((uint64_t)p->sl_bitmap[max_fl]);
            uint32_t n      = p->bins[max_fl][max_sl];
            while (n != TLSF_NONE) {
                if (p->nodes[n].size > largest) largest = p->nodes[n].size;
                n = p->nodes[n].free_next;
            }
        }
    }
    out->reserved_bytes     += alloc->transient.capacity_bytes;
    out->peak_used_bytes     = alloc->peak_used_bytes;
    out->largest_free_bytes  = largest;
    out->total_alloc_calls   = alloc->total_alloc_calls;
    out->total_free_calls    = alloc->total_free_calls;
    out->dedicated_allocs    = alloc->dedicated_allocs;
    out->fragmentation_ratio = (total_free > 0ULL && largest <= total_free)
        ? (1.0f - (float)((double)largest / (double)total_free))
        : 0.0f;
}

int32_t malphas_vram_validate(const MalphasVramAllocator* alloc) {
    if (!alloc) return -1;
    for (uint32_t i = 0u; i < MALPHAS_VRAM_MAX_POOLS; ++i) {
        const MalphasVramPool* p = alloc->pools[i];
        if (!p) continue;
        uint32_t seen_free  = 0u;
        uint32_t seen_alloc = 0u;
        uint64_t sum_used   = 0ULL;
        for (uint32_t b = 0u; b < p->block_cap; ++b) {
            const TlsfSuperBlock* blk = &p->blocks[b];
            if (!blk->active) continue;
            uint32_t cur = blk->first_node;
            uint32_t prev = TLSF_NONE;
            uint64_t cursor = 0ULL;
            uint32_t blk_allocs = 0u;
            while (cur != TLSF_NONE) {
                const TlsfNode* nd = &p->nodes[cur];
                if (nd->block_idx != b || nd->phys_prev != prev || nd->offset != cursor || nd->size < MALPHAS_TLSF_MIN_BLOCK) {
                    return -2;
                }
                if (nd->is_free) {
                    if (prev != TLSF_NONE && p->nodes[prev].is_free) return -3; /* uncoalesced adjacent free */
                    seen_free += 1u;
                } else {
                    blk_allocs += 1u;
                    seen_alloc += 1u;
                    sum_used   += nd->size;
                }
                cursor += nd->size;
                prev = cur;
                cur = nd->phys_next;
            }
            if (cursor != blk->size_bytes || blk_allocs != blk->alloc_count) return -4;
        }
        if (seen_free != p->free_nodes) return -5;
        uint32_t bin_free = 0u;
        for (uint32_t fl = 0u; fl < MALPHAS_TLSF_FL_MAX; ++fl) {
            uint32_t fl_set = ((p->fl_bitmap & (1u << fl)) != 0u) ? 1u : 0u;
            uint32_t sl_any = (p->sl_bitmap[fl] != 0u) ? 1u : 0u;
            if (fl_set != sl_any) return -6;
            for (uint32_t sl = 0u; sl < MALPHAS_TLSF_SL_COUNT; ++sl) {
                uint32_t sl_set = ((p->sl_bitmap[fl] & (1u << sl)) != 0u) ? 1u : 0u;
                uint32_t cur = p->bins[fl][sl];
                uint32_t bin_any = (cur != TLSF_NONE) ? 1u : 0u;
                if (sl_set != bin_any) return -7;
                while (cur != TLSF_NONE) {
                    if (!p->nodes[cur].is_free) return -8;
                    bin_free += 1u;
                    cur = p->nodes[cur].free_next;
                }
            }
        }
        if (bin_free != seen_free) return -9;
        if (sum_used > p->used_bytes || seen_alloc > p->active_allocs) return -10;
    }
    return 0;
}
