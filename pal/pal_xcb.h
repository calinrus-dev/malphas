#ifndef MALPHAS_PAL_XCB_H
#define MALPHAS_PAL_XCB_H

/*
 * Thin forwarding adapter over deps/stolas/pal/stolas_xcb.h.
 * Strictly <stdint.h> types only.
 */
#include "malphas_abi.h"
#include "stolas_xcb.h"

typedef StolasXcbWindow MalphasXcbWindow;

#define malphas_xcb_window_create  stolas_xcb_window_create
#define malphas_xcb_drain_events   stolas_xcb_drain_events
#define malphas_xcb_set_cursor     stolas_xcb_set_cursor
#define malphas_xcb_window_destroy stolas_xcb_window_destroy

#endif /* MALPHAS_PAL_XCB_H */
