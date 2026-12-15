#ifndef MALPHAS_PAL_WAYLAND_H
#define MALPHAS_PAL_WAYLAND_H

/*
 * Dynamic native Wayland client backend (libwayland-client.so.0 via dlopen,
 * zero compile-time Wayland or xdg-shell header dependencies).
 * Strictly <stdint.h> types only.
 */
#include "malphas_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasWaylandWindow {
    void*    impl;
    void*    display;
    void*    surface;
    uint32_t width;
    uint32_t height;
    uint32_t dpi_scale;
    float    mouse_x;
    float    mouse_y;
    uint32_t key_modifiers;
} MalphasWaylandWindow;

int32_t  pal_wl_open(MalphasWaylandWindow* win, uint32_t width, uint32_t height, const char* title);
int32_t  pal_wl_fd(const MalphasWaylandWindow* win);
int32_t  pal_wl_prepare_and_poll(
    MalphasWaylandWindow* win,
    int32_t               extra_fd,
    int32_t               timeout_ms,
    uint32_t*             out_extra_ready
);
uint32_t pal_wl_drain_events(
    MalphasWaylandWindow* win,
    MalphasInputEvent*    out_events,
    uint32_t              max_events,
    uint32_t*             out_resized,
    uint32_t*             out_closed
);
void     pal_wl_set_cursor(MalphasWaylandWindow* win, uint32_t cursor_shape);
void     pal_wl_close(MalphasWaylandWindow* win);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_WAYLAND_H */
