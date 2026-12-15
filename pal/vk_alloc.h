#ifndef MALPHAS_VK_ALLOC_H
#define MALPHAS_VK_ALLOC_H

/*
 * Two-Level Segregated Fit (TLSF) GPU VRAM sub-allocator in strict C11.
 * Zero C++ / VMA dependencies; portable across Linux, macOS, Win64, Android.
 * Separates linear buffers, optimal-tiling images, and Render Graph transient
 * aliased heaps into disjoint pools to uphold Vulkan bufferImageGranularity.
 */
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_VRAM_CLASS_LINEAR_DEV  0u
#define MALPHAS_VRAM_CLASS_LINEAR_HOST 1u
#define MALPHAS_VRAM_CLASS_OPTIMAL     2u
#define MALPHAS_VRAM_CLASS_COUNT       3u

#define MALPHAS_VRAM_MAX_MEM_TYPES   32u
#define MALPHAS_VRAM_MAX_POOLS       (MALPHAS_VRAM_MAX_MEM_TYPES * MALPHAS_VRAM_CLASS_COUNT)

#define MALPHAS_TLSF_ALIGN_SHIFT     8u
#define MALPHAS_TLSF_MIN_BLOCK       (1ULL << MALPHAS_TLSF_ALIGN_SHIFT) /* 256 B */
#define MALPHAS_TLSF_SL_BITS         5u
#define MALPHAS_TLSF_SL_COUNT        (1u << MALPHAS_TLSF_SL_BITS)      /* 32    */
#define MALPHAS_TLSF_FL_MAX          26u                               /* up to 128 GiB */

#define MALPHAS_VRAM_ALLOC_FLAG_DEDICATED 1u
#define MALPHAS_VRAM_ALLOC_FLAG_HOST_VIS  2u
#define MALPHAS_VRAM_ALLOC_FLAG_BDA       4u

#define MALPHAS_VRAM_DEFAULT_DEVICE_BLOCK (64ULL * 1024ULL * 1024ULL)
#define MALPHAS_VRAM_DEFAULT_HOST_BLOCK   (32ULL * 1024ULL * 1024ULL)

typedef int32_t (*MalphasVkMemAllocFn)(
    void*     ctx,
    uint32_t  mem_type,
    uint64_t  size_bytes,
    uint32_t  bda_enabled,
    uint64_t* out_mem_handle
);

typedef void (*MalphasVkMemFreeFn)(void* ctx, uint64_t mem_handle);

typedef int32_t (*MalphasVkMemMapFn)(
    void*    ctx,
    uint64_t mem_handle,
    uint64_t size_bytes,
    void**   out_mapped
);

typedef void (*MalphasVkMemUnmapFn)(void* ctx, uint64_t mem_handle);

typedef struct MalphasVkMemBackend {
    MalphasVkMemAllocFn alloc_mem;
    MalphasVkMemFreeFn  free_mem;
    MalphasVkMemMapFn   map_mem;
    MalphasVkMemUnmapFn unmap_mem;
    void*               ctx;
} MalphasVkMemBackend;

typedef struct MalphasVramAlloc {
    uint64_t device_memory;
    uint64_t offset;
    uint64_t size;
    void*    mapped;
    uint32_t pool_index;
    uint32_t block_index;
    uint32_t node_index;
    uint32_t flags;
} MalphasVramAlloc;

typedef struct MalphasVramStats {
    uint64_t reserved_bytes;
    uint64_t used_bytes;
    uint64_t peak_used_bytes;
    uint64_t largest_free_bytes;
    uint32_t active_allocations;
    uint32_t active_blocks;
    uint32_t free_block_count;
    uint32_t total_alloc_calls;
    uint32_t total_free_calls;
    uint32_t dedicated_allocs;
    float    fragmentation_ratio;
    uint32_t pad0;
} MalphasVramStats;

typedef struct MalphasVramTransientHeap {
    uint64_t device_memory;
    uint64_t capacity_bytes;
    uint32_t mem_type;
    uint32_t bda_enabled;
} MalphasVramTransientHeap;

typedef struct MalphasVramPool MalphasVramPool;

typedef struct MalphasVramAllocator {
    MalphasVkMemBackend      backend;
    uint64_t                 default_device_block_bytes;
    uint64_t                 default_host_block_bytes;
    uint64_t                 peak_used_bytes;
    uint64_t                 current_used_bytes;
    uint32_t                 total_alloc_calls;
    uint32_t                 total_free_calls;
    uint32_t                 dedicated_allocs;
    uint32_t                 pad0;
    MalphasVramPool*         pools[MALPHAS_VRAM_MAX_POOLS];
    MalphasVramTransientHeap transient;
} MalphasVramAllocator;

int32_t malphas_vram_init(
    MalphasVramAllocator*      alloc,
    const MalphasVkMemBackend* backend,
    uint64_t                   device_block_bytes,
    uint64_t                   host_block_bytes
);

void malphas_vram_destroy(MalphasVramAllocator* alloc);

int32_t malphas_vram_alloc(
    MalphasVramAllocator* alloc,
    uint32_t              mem_type,
    uint32_t              resource_class,
    uint64_t              size_bytes,
    uint64_t              alignment,
    uint32_t              alloc_flags,
    MalphasVramAlloc*     out
);

void malphas_vram_free(MalphasVramAllocator* alloc, MalphasVramAlloc* allocation);

/* Releases any super-blocks with zero active allocations back to Vulkan. */
uint32_t malphas_vram_trim(MalphasVramAllocator* alloc);

/* Dedicated grow-only aliased backing heap for Render Graph transient resources. */
int32_t malphas_vram_transient_ensure(
    MalphasVramAllocator* alloc,
    uint32_t              mem_type,
    uint64_t              required_bytes,
    uint32_t              bda_enabled,
    uint64_t*             out_device_memory
);

void malphas_vram_transient_release(MalphasVramAllocator* alloc);

void malphas_vram_get_stats(const MalphasVramAllocator* alloc, MalphasVramStats* out);

/* Debug/test invariant verifier: returns 0 iff every TLSF bitmap & physical chain is consistent. */
int32_t malphas_vram_validate(const MalphasVramAllocator* alloc);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_ALLOC_H */
