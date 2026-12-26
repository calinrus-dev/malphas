#ifndef MALPHAS_PAL_MACOS_WIN_H
#define MALPHAS_PAL_MACOS_WIN_H

#include "malphas_abi.h"
#include "pal_bench.h"
#include "vk_bootstrap.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasMacosRunDesc {
    MalphasHostTable*         host;
    MalphasHostIoTable*       io_table;
    MalphasVkRuntime*         vk_rt;
    MalphasVkCaps*            vk_caps;
    MalphasFrameState*        frame;
    const MalphasBenchConfig* bench;
    MalphasTickFn             tick_fn;
    const char*               shader_dir;
    const char*               pak_path;
    const char*               screenshot_ppm;
    const char*               title;
    uint32_t                  req_w;
    uint32_t                  req_h;
    uint32_t                  max_frames;
    uint32_t                  swarm_n;
    uint32_t                  swarm_mode;
    int32_t                   headless_ren;
    int32_t                   vk_rc;
} MalphasMacosRunDesc;

int32_t malphas_macos_run_workbench(const MalphasMacosRunDesc* d);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_MACOS_WIN_H */
