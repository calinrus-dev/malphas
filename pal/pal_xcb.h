#ifndef MALPHAS_PAL_XCB_H
#define MALPHAS_PAL_XCB_H

/*
 * Thin forwarding adapter over deps/stolas/pal/stolas_xcb.h.
 * Strictly <stdint.h> types only.
 */
#include "malphas_abi.h"
#include "stolas_xcb.h"

#include <errno.h>
#include <poll.h>
#include <sys/socket.h>

typedef StolasXcbWindow MalphasXcbWindow;

#define malphas_xcb_window_create  stolas_xcb_window_create
#define malphas_xcb_drain_events   stolas_xcb_drain_events
#define malphas_xcb_set_cursor     stolas_xcb_set_cursor
#define malphas_xcb_set_pointer_capture stolas_xcb_set_pointer_capture
#define malphas_xcb_set_fullscreen stolas_xcb_set_fullscreen
#define malphas_xcb_window_destroy stolas_xcb_window_destroy

/* poll(2) on the X connection and an optional extra fd. Returns -1 once the server is gone: the socket
 * then stays readable with nothing left to read, so waiting on it again would spin. TCP reports no
 * POLLHUP, hence the end-of-stream peek. */
static inline int32_t malphas_xcb_wait(
    MalphasXcbWindow* w, int32_t extra_fd, int32_t timeout_ms, uint32_t* out_extra_ready
) {
    w->flush(w->conn);
    struct pollfd pfds[2] = { { w->fd, POLLIN, 0 }, { extra_fd, POLLIN, 0 } }; /* poll ignores a negative fd */
    const int prc = poll(pfds, 2u, (int)timeout_ms);
    if (prc < 0) return errno == EINTR ? 0 : -1;
    /* libxcb stops reading after a failed write, so an unread event must not hide the hangup. */
    if (pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) return -1;
    char byte;
    if ((pfds[0].revents & POLLIN) && recv(w->fd, &byte, 1u, MSG_PEEK | MSG_DONTWAIT) == 0) return -1;
    if (pfds[1].revents & POLLIN) *out_extra_ready = 1u;
    return (int32_t)prc;
}

#endif /* MALPHAS_PAL_XCB_H */
