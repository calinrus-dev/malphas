#ifndef MALPHAS_PAL_XCB_DROP_H
#define MALPHAS_PAL_XCB_DROP_H

/* File drops on the X11 window: the target side of XDND 5, for text/uri-list. The Stolas drain discards the messages it
 * does not know, so this takes them first, from inside its poll_for_event. One window per process. */
#include "pal_import.h"
#include "pal_xcb.h"

#include <dlfcn.h>

typedef struct xcb_get_property_cookie_t { uint32_t sequence; } xcb_get_property_cookie_t;

enum {
    XDND_AWARE, XDND_ENTER, XDND_POSITION, XDND_STATUS, XDND_LEAVE, XDND_DROP, XDND_FINISHED, XDND_SELECTION,
    XDND_COPY, XDND_URI_LIST, XDND_DATA, XDND_ATOM_COUNT
};

typedef struct XcbDrop {
    MalphasXcbWindow*      window;
    PFN_xcb_poll_for_event poll;
    uint32_t               atoms[XDND_ATOM_COUNT];
    uint32_t               source;  /* window of the drag over ours, 0 without one */
    uint32_t               offered; /* 1 if the drag can hold files */
    xcb_void_cookie_t (*change_property)(xcb_connection_t*, uint8_t, uint32_t, uint32_t, uint32_t, uint8_t, uint32_t, const void*);
    xcb_void_cookie_t (*send_event)(xcb_connection_t*, uint8_t, uint32_t, uint32_t, const char*);
    xcb_void_cookie_t (*convert_selection)(xcb_connection_t*, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
    xcb_get_property_cookie_t (*get_property)(xcb_connection_t*, uint8_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
    void* (*get_property_reply)(xcb_connection_t*, xcb_get_property_cookie_t, void**);
    void* (*property_value)(const void*);
    int (*property_length)(const void*);
} XcbDrop;

static XcbDrop g_xcb_drop;

/* Answers the source. The accepted action goes in data word `action`. */
static void xcb_drop_send(XcbDrop* d, uint32_t type, uint32_t accept, uint32_t action) {
    xcb_client_message_event_t ev = { 33u, 32u, 0u, d->source, d->atoms[type], { d->window->win, accept, 0u, 0u, 0u } };
    ev.data32[action] = accept ? d->atoms[XDND_COPY] : 0u;
    d->send_event(d->window->conn, 0u, d->source, 0u, (const char*)&ev);
    d->window->flush(d->window->conn);
}

/* The source converted the list into a property of our window, or could not and sent none. */
static void xcb_drop_receive(XcbDrop* d, uint32_t property) {
    xcb_connection_t* c = d->window->conn;
    void* reply = property ? d->get_property_reply(c, d->get_property(c, 1u, d->window->win, property, d->atoms[XDND_URI_LIST], 0u, 16384u), NULL) : NULL;
    const int length = reply ? d->property_length(reply) : 0;
    if (length > 0) pal_import_push_uri_list((const char*)d->property_value(reply), (size_t)length);
    free(reply);
    xcb_drop_send(d, XDND_FINISHED, length > 0, 2u);
    d->source = 0u;
}

/* Returns 1 for an event of the drag, which the window does not need to see. */
static int xcb_drop_handle(XcbDrop* d, const xcb_generic_event_t* ev) {
    const uint8_t kind = ev->response_type & 0x7Fu;
    uint32_t word[8];
    memcpy(word, ev, sizeof(word));
    if (kind == 31u /* SELECTION_NOTIFY */ && word[3] == d->atoms[XDND_SELECTION]) {
        if (d->source) xcb_drop_receive(d, word[5]);
        return 1;
    }
    if (kind != 33u /* CLIENT_MESSAGE */) return 0;
    const uint32_t type = word[2], *data = word + 3;
    if (type == d->atoms[XDND_ENTER]) {
        d->source  = data[0];
        d->offered = data[1] & 1u; /* more than three types: the conversion will tell */
        for (unsigned i = 2u; i < 5u; ++i) d->offered |= data[i] == d->atoms[XDND_URI_LIST];
        return 1;
    }
    if (type != d->atoms[XDND_POSITION] && type != d->atoms[XDND_LEAVE] && type != d->atoms[XDND_DROP]) return 0;
    if (d->source == 0u || data[0] != d->source) return 1;
    if (type == d->atoms[XDND_POSITION]) xcb_drop_send(d, XDND_STATUS, d->offered, 4u);
    else if (type == d->atoms[XDND_LEAVE]) d->source = 0u;
    else if (!d->offered) xcb_drop_receive(d, 0u);
    else {
        d->convert_selection(d->window->conn, d->window->win, d->atoms[XDND_SELECTION], d->atoms[XDND_URI_LIST], d->atoms[XDND_DATA], data[2]);
        d->window->flush(d->window->conn);
    }
    return 1;
}

static inline xcb_generic_event_t* xcb_drop_poll(xcb_connection_t* conn) {
    xcb_generic_event_t* ev;
    while ((ev = g_xcb_drop.poll(conn)) != NULL && xcb_drop_handle(&g_xcb_drop, ev)) free(ev);
    return ev;
}

/* Without the symbols or the atoms, the window opens as before and takes no drops. */
static inline void malphas_xcb_accept_drops(MalphasXcbWindow* w) {
    static const char* const names[XDND_ATOM_COUNT] = {
        "XdndAware", "XdndEnter", "XdndPosition", "XdndStatus", "XdndLeave", "XdndDrop", "XdndFinished", "XdndSelection",
        "XdndActionCopy", "text/uri-list", "MALPHAS_DROP"
    };
    XcbDrop d = { .window = w, .poll = w->poll_for_event };
    xcb_intern_atom_cookie_t (*intern)(xcb_connection_t*, uint8_t, uint16_t, const char*) = NULL;
    xcb_intern_atom_reply_t* (*intern_reply)(xcb_connection_t*, xcb_intern_atom_cookie_t, void**) = NULL;
    const struct { const char* name; void* fn; } symbols[] = {
        { "xcb_intern_atom", &intern }, { "xcb_intern_atom_reply", &intern_reply },
        { "xcb_change_property", &d.change_property }, { "xcb_send_event", &d.send_event },
        { "xcb_convert_selection", &d.convert_selection }, { "xcb_get_property", &d.get_property },
        { "xcb_get_property_reply", &d.get_property_reply }, { "xcb_get_property_value", &d.property_value },
        { "xcb_get_property_value_length", &d.property_length },
    };
    for (size_t i = 0u; i < sizeof(symbols) / sizeof(symbols[0]); ++i) {
        void* fn = dlsym(w->lib, symbols[i].name);
        if (!fn) return;
        memcpy(symbols[i].fn, &fn, sizeof(fn));
    }
    for (uint32_t i = 0u; i < XDND_ATOM_COUNT; ++i) {
        xcb_intern_atom_reply_t* reply = intern_reply(w->conn, intern(w->conn, 0u, (uint16_t)strlen(names[i]), names[i]), NULL);
        if (!reply) return;
        d.atoms[i] = reply->atom;
        free(reply);
    }
    d.change_property(w->conn, 0u /* REPLACE */, w->win, d.atoms[XDND_AWARE], 4u /* ATOM */, 32u, 1u, &(const uint32_t){ 5u });
    w->flush(w->conn);
    g_xcb_drop = d;
    w->poll_for_event = xcb_drop_poll;
}

#endif /* MALPHAS_PAL_XCB_DROP_H */
