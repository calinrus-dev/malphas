/* The XCB idle wait must report a dead X server instead of returning "ready" forever. */
#define _POSIX_C_SOURCE 200809L
#include "pal_xcb.h"

#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);                        \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

static int no_flush(xcb_connection_t* c) { (void)c; return 0; }

int main(void) {
    int server[2], extra[2], killed[2];
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, server) == 0 && pipe(extra) == 0, "fds");
    MalphasXcbWindow w = { .fd = server[0], .flush = no_flush };
    uint32_t ready = 0u;
    CHECK(malphas_xcb_wait(&w, -1, 0, &ready) == 0 && !ready, "a quiet server times out");
    CHECK(write(server[1], "e", 1) == 1 && malphas_xcb_wait(&w, -1, 0, &ready) == 1, "an event is ready");
    CHECK(write(extra[1], "r", 1) == 1 && malphas_xcb_wait(&w, extra[0], 0, &ready) == 2 && ready, "extra fd");
    char event;
    CHECK(read(server[0], &event, 1) == 1 && read(extra[0], &event, 1) == 1, "drain");
    /* A half-close leaves what a dead TCP server does: end of stream and no POLLHUP. */
    CHECK(shutdown(server[1], SHUT_WR) == 0 && malphas_xcb_wait(&w, -1, 0, &ready) < 0, "a closed server ends the wait");
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, killed) == 0 && write(killed[1], "e", 1) == 1 && close(killed[1]) == 0, "fds");
    w.fd = killed[0];
    CHECK(malphas_xcb_wait(&w, -1, 0, &ready) < 0, "an unread event does not hide the hangup");
    close(killed[0]);
    close(server[0]); close(server[1]); close(extra[0]); close(extra[1]);
    puts("PASS PAL_XCB | idle wait reports a dead server");
    return 0;
}
