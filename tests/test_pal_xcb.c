/* The XCB idle wait must report a dead X server instead of returning "ready" forever. */
#define _POSIX_C_SOURCE 200809L
#include "pal_xcb_drop.h"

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

static const char list[] = "# comment\r\nfile:///a%20b.glb\r\nhttp://x/y.glb\r\nfile://host/c%zz.glb\r\n";
static uint32_t sent[2], converted;
static xcb_void_cookie_t record_event(xcb_connection_t* c, uint8_t p, uint32_t to, uint32_t mask, const char* ev) {
    (void)c; (void)p; (void)to; (void)mask;
    sent[0] = ((const xcb_client_message_event_t*)(const void*)ev)->type;
    sent[1] = ((const xcb_client_message_event_t*)(const void*)ev)->data32[1];
    return (xcb_void_cookie_t){ 0u };
}
static xcb_void_cookie_t convert(xcb_connection_t* c, uint32_t w, uint32_t s, uint32_t t, uint32_t p, uint32_t time) {
    (void)c; (void)w; (void)s; (void)t; (void)p; converted = time;
    return (xcb_void_cookie_t){ 0u };
}

static int check_drop(void) {
    MalphasXcbWindow w = { .flush = no_flush, .win = 7u };
    XcbDrop d = { .window = &w, .send_event = record_event, .convert_selection = convert };
    for (uint32_t i = 0u; i < XDND_ATOM_COUNT; ++i) d.atoms[i] = 100u + i;
    uint32_t enter[8] = { 33u, 7u, 100u + XDND_ENTER, 9u, 0u, 100u + XDND_URI_LIST }, move[8] = { 33u, 7u, 100u + XDND_POSITION, 9u };
    uint32_t drop[8] = { 33u, 7u, 100u + XDND_DROP, 9u, 0u, 55u }, failed[8] = { 31u, 0u, 7u, 100u + XDND_SELECTION }, other[8] = { 33u, 7u, 3u };
    CHECK(xcb_drop_handle(&d, (void*)enter) && xcb_drop_handle(&d, (void*)move) && sent[0] == 100u + XDND_STATUS && sent[1] == 1u, "accepts files");
    CHECK(xcb_drop_handle(&d, (void*)drop) && converted == 55u && !xcb_drop_handle(&d, (void*)other), "asks for the list");
    CHECK(xcb_drop_handle(&d, (void*)failed) && sent[0] == 100u + XDND_FINISHED && sent[1] == 0u && d.source == 0u, "no list");
    pal_import_push_uri_list(list, sizeof(list) - 1u);
    char path[PAL_IMPORT_PATH_CAP];
    CHECK(pal_import_take(NULL, path, 8u) == 0 && pal_import_take(NULL, path, sizeof(path)) == 8 && strcmp(path, "/a b.glb") == 0, "oldest file");
    CHECK(pal_import_take(NULL, path, sizeof(path)) == 9 && strcmp(path, "/c%zz.glb") == 0 && !pal_import_take(NULL, path, sizeof(path)), "last file");
    return 0;
}

int main(void) {
    CHECK(check_drop() == 0, "file drops");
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
