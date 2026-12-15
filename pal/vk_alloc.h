#ifndef MALPHAS_VK_ALLOC_H
#define MALPHAS_VK_ALLOC_H

/*
 * Thin forwarding adapter over deps/stolas/pal/stolas_vk_alloc.h.
 * Strictly <stdint.h> types only.
 */
#include "stolas_vk_alloc.h"

#define MALPHAS_VRAM_CLASS_LINEAR_DEV    STOLAS_VRAM_CLASS_LINEAR_DEV
#define MALPHAS_VRAM_CLASS_LINEAR_HOST   STOLAS_VRAM_CLASS_LINEAR_HOST
#define MALPHAS_VRAM_CLASS_OPTIMAL       STOLAS_VRAM_CLASS_OPTIMAL
#define MALPHAS_VRAM_CLASS_COUNT         STOLAS_VRAM_CLASS_COUNT

#define MALPHAS_VRAM_MAX_MEM_TYPES       STOLAS_VRAM_MAX_MEM_TYPES
#define MALPHAS_VRAM_MAX_POOLS           STOLAS_VRAM_MAX_POOLS

#define MALPHAS_TLSF_ALIGN_SHIFT         STOLAS_TLSF_ALIGN_SHIFT
#define MALPHAS_TLSF_MIN_BLOCK           STOLAS_TLSF_MIN_BLOCK
#define MALPHAS_TLSF_SL_BITS             STOLAS_TLSF_SL_BITS
#define MALPHAS_TLSF_SL_COUNT            STOLAS_TLSF_SL_COUNT
#define MALPHAS_TLSF_FL_MAX              STOLAS_TLSF_FL_MAX

#define MALPHAS_VRAM_ALLOC_FLAG_DEDICATED STOLAS_VRAM_ALLOC_FLAG_DEDICATED
#define MALPHAS_VRAM_ALLOC_FLAG_HOST_VIS  STOLAS_VRAM_ALLOC_FLAG_HOST_VIS
#define MALPHAS_VRAM_ALLOC_FLAG_BDA       STOLAS_VRAM_ALLOC_FLAG_BDA

#define MALPHAS_VRAM_DEFAULT_DEVICE_BLOCK STOLAS_VRAM_DEFAULT_DEVICE_BLOCK
#define MALPHAS_VRAM_DEFAULT_HOST_BLOCK   STOLAS_VRAM_DEFAULT_HOST_BLOCK

typedef StolasVkMemAllocFn       MalphasVkMemAllocFn;
typedef StolasVkMemFreeFn        MalphasVkMemFreeFn;
typedef StolasVkMemMapFn         MalphasVkMemMapFn;
typedef StolasVkMemUnmapFn       MalphasVkMemUnmapFn;
typedef StolasVkMemBackend       MalphasVkMemBackend;
typedef StolasVramAlloc          MalphasVramAlloc;
typedef StolasVramStats          MalphasVramStats;
typedef StolasVramTransientHeap  MalphasVramTransientHeap;
typedef StolasVramPool           MalphasVramPool;
typedef StolasVramAllocator      MalphasVramAllocator;

#define malphas_vram_init              stolas_vram_init
#define malphas_vram_destroy           stolas_vram_destroy
#define malphas_vram_alloc             stolas_vram_alloc
#define malphas_vram_free              stolas_vram_free
#define malphas_vram_trim              stolas_vram_trim
#define malphas_vram_transient_ensure  stolas_vram_transient_ensure
#define malphas_vram_transient_release stolas_vram_transient_release
#define malphas_vram_get_stats         stolas_vram_get_stats
#define malphas_vram_validate          stolas_vram_validate

#endif /* MALPHAS_VK_ALLOC_H */
