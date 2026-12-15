#ifndef MALPHAS_PAL_WAYLAND_H
#define MALPHAS_PAL_WAYLAND_H

/*
 * Thin forwarding adapter over deps/stolas/pal/stolas_wayland.h.
 * Strictly <stdint.h> types only.
 */
#include "malphas_abi.h"
#include "stolas_wayland.h"

typedef StolasWaylandWindow MalphasWaylandWindow;

#define pal_wl_open             stolas_wl_open
#define pal_wl_fd               stolas_wl_fd
#define pal_wl_prepare_and_poll stolas_wl_prepare_and_poll
#define pal_wl_drain_events     stolas_wl_drain_events
#define pal_wl_set_cursor       stolas_wl_set_cursor
#define pal_wl_close            stolas_wl_close

#endif /* MALPHAS_PAL_WAYLAND_H */
