/* Compile the pinned backend once here. Its public drain leaves should_close
 * latched, which would replay a cancelled request and prevent idle sleep. */
#include "stolas_wayland.c"

#if defined(__linux__)
#include "pal_wayland.h"

uint32_t pal_wl_drain_events(MalphasWaylandWindow* win, MalphasInputEvent* events,
                             uint32_t capacity, uint32_t* resized, uint32_t* closed) {
    uint32_t count = stolas_wl_drain_events(win, events, capacity, resized, closed);
    if (closed && *closed) ((PalWlImpl*)win->impl)->should_close = 0u;
    return count;
}
#endif
