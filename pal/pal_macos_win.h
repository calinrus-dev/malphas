#ifndef MALPHAS_PAL_MACOS_WIN_H
#define MALPHAS_PAL_MACOS_WIN_H

#include "malphas_abi.h"
#include "pal_bench.h"
#include "vk_bootstrap.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasMacosWindow {
    void*    ns_window;
    void*    ns_delegate;
    void*    metal_layer;
    uint32_t width;
    uint32_t height;
    float    dpi_scale;
    float    mouse_x;
    float    mouse_y;
    uint32_t key_modifiers;
    uint32_t cursor_shape;
    uint32_t resized;
    uint32_t closed;
} MalphasMacosWindow;

typedef struct MalphasMacosRunDesc {
    MalphasHostTable*        host;
    MalphasHostIoTable*      io_table;
    MalphasVkRuntime*        vk_rt;
    MalphasVkCaps*           vk_caps;
    MalphasFrameState*       frame;
    const MalphasBenchConfig* bench;
    MalphasTickFn            tick_fn;
    const char*              shader_dir;
    const char*              pak_path;
    const char*              screenshot_ppm;
    uint32_t                 req_w;
    uint32_t                 req_h;
    uint32_t                 max_frames;
    uint32_t                 swarm_n;
    uint32_t                 swarm_mode;
    int32_t                  headless_ren;
    int32_t                  vk_rc;
} MalphasMacosRunDesc;

int32_t  malphas_macos_open(MalphasMacosWindow* out_win, uint32_t width, uint32_t height, const char* title);
uint32_t malphas_macos_drain_events(
    MalphasMacosWindow* win,
    MalphasInputEvent*  out_events,
    uint32_t            max_events,
    uint32_t*           out_resized,
    uint32_t*           out_closed,
    int32_t             wait_idle
);
void     malphas_macos_set_cursor(MalphasMacosWindow* win, uint32_t cursor_shape);
void     malphas_macos_close(MalphasMacosWindow* win);
int32_t  malphas_macos_run_workbench(const MalphasMacosRunDesc* d);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_MACOS_WIN_H */
