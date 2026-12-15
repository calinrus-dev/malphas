#if defined(__linux__)

#if !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_xcb.h"
#include "pal_keys.h"
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

typedef xcb_connection_t*        (*PFN_xcb_connect)(const char*, int*);
typedef int                      (*PFN_xcb_connection_has_error)(xcb_connection_t*);
typedef int                      (*PFN_xcb_get_file_descriptor)(xcb_connection_t*);
typedef const void*              (*PFN_xcb_get_setup)(xcb_connection_t*);
typedef xcb_screen_iterator_t    (*PFN_xcb_setup_roots_iterator)(const void*);
typedef uint32_t                 (*PFN_xcb_generate_id)(xcb_connection_t*);
typedef xcb_void_cookie_t        (*PFN_xcb_create_window)(xcb_connection_t*, uint8_t, uint32_t, uint32_t, int16_t, int16_t, uint16_t, uint16_t, uint16_t, uint16_t, uint32_t, uint32_t, const void*);
typedef xcb_void_cookie_t        (*PFN_xcb_map_window)(xcb_connection_t*, uint32_t);
typedef xcb_void_cookie_t        (*PFN_xcb_change_property)(xcb_connection_t*, uint8_t, uint32_t, uint32_t, uint32_t, uint8_t, uint32_t, const void*);
typedef xcb_intern_atom_cookie_t (*PFN_xcb_intern_atom)(xcb_connection_t*, uint8_t, uint16_t, const char*);
typedef xcb_intern_atom_reply_t* (*PFN_xcb_intern_atom_reply)(xcb_connection_t*, xcb_intern_atom_cookie_t, void**);
typedef xcb_void_cookie_t        (*PFN_xcb_open_font)(xcb_connection_t*, uint32_t, uint16_t, const char*);
typedef xcb_void_cookie_t        (*PFN_xcb_close_font)(xcb_connection_t*, uint32_t);
typedef xcb_void_cookie_t        (*PFN_xcb_create_glyph_cursor)(xcb_connection_t*, uint32_t, uint32_t, uint32_t, uint16_t, uint16_t, uint16_t, uint16_t, uint16_t, uint16_t, uint16_t, uint16_t);
typedef xcb_void_cookie_t        (*PFN_xcb_change_window_attributes)(xcb_connection_t*, uint32_t, uint32_t, const void*);
typedef xcb_void_cookie_t        (*PFN_xcb_free_cursor)(xcb_connection_t*, uint32_t);

#define LOAD_XCB_SYM(dst, lib, name) \
    do { void* _sym = dlsym((lib), (name)); memcpy(&(dst), &_sym, sizeof(dst)); } while (0)

static uint32_t xcb_state_to_mods(uint16_t state) {
    uint32_t m = 0u;
    if (state & 0x0001u) m |= MALPHAS_MOD_SHIFT;
    if (state & 0x0004u) m |= MALPHAS_MOD_CTRL;
    if (state & 0x0008u) m |= MALPHAS_MOD_ALT;
    return m;
}

int32_t malphas_xcb_window_create(MalphasXcbWindow* w, uint32_t width, uint32_t height, const char* title) {
    memset(w, 0, sizeof(*w));
    w->fd = -1;
    w->lib = dlopen("libxcb.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!w->lib) w->lib = dlopen("libxcb.so", RTLD_NOW | RTLD_LOCAL);
    if (!w->lib) return -1;

    PFN_xcb_connect              fn_connect = NULL;
    PFN_xcb_connection_has_error fn_has_err = NULL;
    PFN_xcb_get_file_descriptor  fn_get_fd  = NULL;
    PFN_xcb_get_setup            fn_setup   = NULL;
    PFN_xcb_setup_roots_iterator fn_roots   = NULL;
    PFN_xcb_generate_id          fn_gen_id  = NULL;
    PFN_xcb_create_window        fn_create  = NULL;
    PFN_xcb_map_window           fn_map     = NULL;
    PFN_xcb_change_property      fn_prop    = NULL;
    PFN_xcb_intern_atom          fn_intern  = NULL;
    PFN_xcb_intern_atom_reply    fn_ireply  = NULL;

    LOAD_XCB_SYM(fn_connect,        w->lib, "xcb_connect");
    LOAD_XCB_SYM(fn_has_err,        w->lib, "xcb_connection_has_error");
    LOAD_XCB_SYM(fn_get_fd,         w->lib, "xcb_get_file_descriptor");
    LOAD_XCB_SYM(fn_setup,          w->lib, "xcb_get_setup");
    LOAD_XCB_SYM(fn_roots,          w->lib, "xcb_setup_roots_iterator");
    LOAD_XCB_SYM(fn_gen_id,         w->lib, "xcb_generate_id");
    LOAD_XCB_SYM(fn_create,         w->lib, "xcb_create_window");
    LOAD_XCB_SYM(fn_map,            w->lib, "xcb_map_window");
    LOAD_XCB_SYM(fn_prop,           w->lib, "xcb_change_property");
    LOAD_XCB_SYM(fn_intern,         w->lib, "xcb_intern_atom");
    LOAD_XCB_SYM(fn_ireply,         w->lib, "xcb_intern_atom_reply");
    LOAD_XCB_SYM(w->disconnect,     w->lib, "xcb_disconnect");
    LOAD_XCB_SYM(w->flush,          w->lib, "xcb_flush");
    LOAD_XCB_SYM(w->poll_for_event, w->lib, "xcb_poll_for_event");

    if (!fn_connect || !fn_has_err || !fn_get_fd || !fn_setup || !fn_roots || !fn_gen_id ||
        !fn_create || !fn_map || !fn_prop || !fn_intern || !fn_ireply ||
        !w->disconnect || !w->flush || !w->poll_for_event) {
        dlclose(w->lib);
        w->lib = NULL;
        return -2;
    }

    int screen_idx = 0;
    w->conn = fn_connect(NULL, &screen_idx);
    if (!w->conn || fn_has_err(w->conn)) {
        if (w->conn) w->disconnect(w->conn);
        dlclose(w->lib);
        memset(w, 0, sizeof(*w));
        w->fd = -1;
        return -3;
    }

    xcb_screen_iterator_t iter = fn_roots(fn_setup(w->conn));
    xcb_screen_t* scr = iter.data;
    if (!scr) {
        w->disconnect(w->conn);
        dlclose(w->lib);
        memset(w, 0, sizeof(*w));
        w->fd = -1;
        return -4;
    }

    w->win = fn_gen_id(w->conn);
    const uint32_t event_mask = 0x00008000u /* EXPOSE */ | 0x00000004u /* BTN_PRESS */ |
                                0x00000008u /* BTN_REL */ | 0x00000040u /* PTR_MOTION */ |
                                0x00000001u /* KEY_PRESS */ | 0x00000002u /* KEY_RELEASE */ |
                                0x00020000u /* STRUCTURE */;
    const uint32_t vals[2] = { scr->black_pixel, event_mask };
    fn_create(w->conn, 0u /* COPY_FROM_PARENT */, w->win, scr->root,
              0, 0, (uint16_t)width, (uint16_t)height, 0u,
              1u /* INPUT_OUTPUT */, scr->root_visual,
              0x00000002u /* BACK_PIXEL */ | 0x00000800u /* EVENT_MASK */, vals);

    fn_prop(w->conn, 0u /* REPLACE */, w->win, 39u /* WM_NAME */, 31u /* STRING */,
            8u, (uint32_t)strlen(title), title);

    xcb_intern_atom_cookie_t c_proto = fn_intern(w->conn, 1u, 12u, "WM_PROTOCOLS");
    xcb_intern_atom_cookie_t c_del   = fn_intern(w->conn, 0u, 16u, "WM_DELETE_WINDOW");
    xcb_intern_atom_reply_t* r_proto = fn_ireply(w->conn, c_proto, NULL);
    xcb_intern_atom_reply_t* r_del   = fn_ireply(w->conn, c_del, NULL);
    if (r_proto && r_del) {
        w->atom_wm_delete = r_del->atom;
        fn_prop(w->conn, 0u, w->win, r_proto->atom, 4u /* ATOM */, 32u, 1u, &r_del->atom);
    }
    free(r_proto);
    free(r_del);

    fn_map(w->conn, w->win);

    /* Load standard X11 glyph cursors so window never inherits terminal I-beam */
    PFN_xcb_open_font fn_open_font = NULL;
    PFN_xcb_close_font fn_close_font = NULL;
    PFN_xcb_create_glyph_cursor fn_mk_cur = NULL;
    LOAD_XCB_SYM(fn_open_font,       w->lib, "xcb_open_font");
    LOAD_XCB_SYM(fn_close_font,      w->lib, "xcb_close_font");
    LOAD_XCB_SYM(fn_mk_cur,          w->lib, "xcb_create_glyph_cursor");
    LOAD_XCB_SYM(w->fn_change_attrs, w->lib, "xcb_change_window_attributes");
    LOAD_XCB_SYM(w->fn_free_cursor,  w->lib, "xcb_free_cursor");
    if (fn_open_font && fn_close_font && fn_mk_cur && w->fn_change_attrs) {
        static const uint16_t x11_glyphs[8] = { 68u, 60u, 152u, 108u, 116u, 52u, 52u, 34u };
        uint32_t font_id = fn_gen_id(w->conn);
        fn_open_font(w->conn, font_id, 6u, "cursor");
        for (uint32_t i = 0u; i < 8u; ++i) {
            uint32_t cid = fn_gen_id(w->conn);
            fn_mk_cur(w->conn, cid, font_id, font_id, x11_glyphs[i], (uint16_t)(x11_glyphs[i] + 1u),
                      0u, 0u, 0u, 65535u, 65535u, 65535u);
            w->cursors[i] = cid;
        }
        fn_close_font(w->conn, font_id);
        w->cur_cursor_shape = 99u;
        malphas_xcb_set_cursor(w, MALPHAS_CURSOR_DEFAULT);
    }

    w->flush(w->conn);
    w->fd     = (int32_t)fn_get_fd(w->conn);
    w->width  = width;
    w->height = height;
    return 0;
}

void malphas_xcb_set_cursor(MalphasXcbWindow* w, uint32_t cursor_shape) {
    if (!w || !w->conn || !w->fn_change_attrs) return;
    const uint32_t s = cursor_shape < 8u ? cursor_shape : 0u;
    if (s == w->cur_cursor_shape || w->cursors[s] == 0u) return;
    PFN_xcb_change_window_attributes fn_attr = NULL;
    memcpy(&fn_attr, &w->fn_change_attrs, sizeof(fn_attr));
    uint32_t cid = w->cursors[s];
    fn_attr(w->conn, w->win, 0x00004000u /* CW_CURSOR */, &cid);
    w->flush(w->conn);
    w->cur_cursor_shape = s;
}

uint32_t malphas_xcb_drain_events(
    MalphasXcbWindow*  w,
    MalphasInputEvent* out_events,
    uint32_t           max_events,
    uint32_t*          out_resized,
    uint32_t*          out_closed
) {
    if (out_resized) *out_resized = 0u;
    if (out_closed)  *out_closed  = 0u;
    if (!w || !w->conn || !w->poll_for_event) return 0u;

    uint32_t ev_count = 0u;
    xcb_generic_event_t* ev;
    while ((ev = w->poll_for_event(w->conn)) != NULL) {
        const uint8_t kind = ev->response_type & 0x7Fu;
        if (kind == 33u /* CLIENT_MESSAGE */) {
            const xcb_client_message_event_t* cm = (const xcb_client_message_event_t*)ev;
            if (cm->data32[0] == w->atom_wm_delete && out_closed) *out_closed = 1u;
        } else if (kind == 22u /* CONFIGURE_NOTIFY */) {
            const xcb_configure_notify_event_t* cn = (const xcb_configure_notify_event_t*)ev;
            if (cn->width > 0u && cn->height > 0u && (cn->width != w->width || cn->height != w->height)) {
                w->width  = cn->width;
                w->height = cn->height;
                if (out_resized) *out_resized = 1u;
                if (out_events && ev_count < max_events) {
                    out_events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_RESIZE, 0u, (float)w->width, (float)w->height };
                }
            }
        } else if (kind == 12u /* EXPOSE */) {
            if (out_events && ev_count < max_events) {
                out_events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_RESIZE, 0u, (float)w->width, (float)w->height };
            }
        } else if (kind == 6u /* MOTION_NOTIFY */) {
            const xcb_pointer_event_t* pe = (const xcb_pointer_event_t*)ev;
            w->mouse_x = (float)pe->event_x;
            w->mouse_y = (float)pe->event_y;
            w->key_modifiers = xcb_state_to_mods(pe->state);
            if (out_events && ev_count < max_events) {
                out_events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_MOV, 0u, w->mouse_x, w->mouse_y };
            }
        } else if (kind == 4u /* BUTTON_PRESS */) {
            const xcb_pointer_event_t* pe = (const xcb_pointer_event_t*)ev;
            w->mouse_x = (float)pe->event_x;
            w->mouse_y = (float)pe->event_y;
            w->key_modifiers = xcb_state_to_mods(pe->state);
            if (out_events && ev_count < max_events) {
                if (pe->detail >= 1u && pe->detail <= 3u) {
                    out_events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_BTN, pe->detail, w->mouse_x, w->mouse_y };
                } else if (pe->detail == 4u || pe->detail == 5u) {
                    const float dy = (pe->detail == 4u) ? 1.0f : -1.0f;
                    out_events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_SCROLL, 0u, 0.0f, dy };
                } else if (pe->detail == 6u || pe->detail == 7u) {
                    const float dx = (pe->detail == 6u) ? -1.0f : 1.0f;
                    out_events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_SCROLL, 0u, dx, 0.0f };
                }
            }
        } else if (kind == 5u /* BUTTON_RELEASE */) {
            const xcb_pointer_event_t* pe = (const xcb_pointer_event_t*)ev;
            w->mouse_x = (float)pe->event_x;
            w->mouse_y = (float)pe->event_y;
            w->key_modifiers = xcb_state_to_mods(pe->state);
            if (out_events && ev_count < max_events && pe->detail >= 1u && pe->detail <= 3u) {
                out_events[ev_count++] = (MalphasInputEvent){
                    MALPHAS_EVENT_POINTER_BTN, (uint32_t)pe->detail | MALPHAS_MOUSE_RELEASE_BIT, w->mouse_x, w->mouse_y
                };
            }
        } else if (kind == 2u /* KEY_PRESS */ || kind == 3u /* KEY_RELEASE */) {
            const xcb_pointer_event_t* ke = (const xcb_pointer_event_t*)ev;
            const uint32_t evdev = (ke->detail >= 8u) ? (uint32_t)(ke->detail - 8u) : 0u;
            uint32_t mods = xcb_state_to_mods(ke->state);
            const uint32_t mbit = malphas_evdev_mod_bit(evdev);
            if (kind == 2u) mods |= mbit;
            else mods &= ~mbit;
            w->key_modifiers = mods;

            const uint32_t mkey = malphas_evdev_to_key(evdev);
            if (out_events && mkey != MALPHAS_KEY_NONE && ev_count < max_events) {
                const uint32_t ek = (kind == 2u) ? MALPHAS_EVENT_KEY : MALPHAS_EVENT_KEY_UP;
                out_events[ev_count++] = (MalphasInputEvent){ ek, mkey, w->mouse_x, w->mouse_y };
            }
            if (kind == 2u && out_events && ev_count < max_events &&
                (mods & (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT)) == 0u) {
                const uint32_t ch = malphas_evdev_to_ascii(evdev, (mods & MALPHAS_MOD_SHIFT) ? 1u : 0u);
                if (ch >= 32u && ch <= 126u) {
                    out_events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_TEXT_CHAR, ch, w->mouse_x, w->mouse_y };
                }
            }
        }
        free(ev);
    }
    return ev_count;
}

void malphas_xcb_window_destroy(MalphasXcbWindow* w) {
    if (w->conn && w->fn_free_cursor) {
        PFN_xcb_free_cursor fn_fc = NULL;
        memcpy(&fn_fc, &w->fn_free_cursor, sizeof(fn_fc));
        for (uint32_t i = 0u; i < 8u; ++i) {
            if (w->cursors[i]) fn_fc(w->conn, w->cursors[i]);
        }
    }
    if (w->conn && w->disconnect) w->disconnect(w->conn);
    if (w->lib) dlclose(w->lib);
    memset(w, 0, sizeof(*w));
    w->fd = -1;
}

#else

typedef int malphas_pal_xcb_nonempty_tu;

#endif /* __linux__ */
