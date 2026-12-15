#if defined(__linux__)

#if !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_wayland.h"
#include "pal_keys.h"
#include <dlfcn.h>
#include <errno.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Self-contained Wayland client ABI (binary-exact with libwayland-client.so.0) */
struct wl_proxy;
struct wl_display;
struct wl_registry;
struct wl_compositor;
struct wl_surface;
struct wl_seat;
struct wl_pointer;
struct wl_keyboard;
struct wl_output;
struct wl_interface;

typedef int32_t wl_fixed_t;
typedef struct wl_array     { size_t size; size_t alloc; void* data; } wl_array;
typedef struct wl_message   { const char* name; const char* signature; const struct wl_interface** types; } wl_message;
typedef struct wl_interface { const char* name; int32_t version; int32_t method_count; const wl_message* methods; int32_t event_count; const wl_message* events; } wl_interface;
typedef union wl_argument   { int32_t i; uint32_t u; wl_fixed_t f; const char* s; void* o; uint32_t n; wl_array* a; int32_t h; } wl_argument;

MALPHAS_STATIC_ASSERT(sizeof(wl_message) == 24, "wl_message size");
MALPHAS_STATIC_ASSERT(sizeof(wl_interface) == 40, "wl_interface size");
MALPHAS_STATIC_ASSERT(sizeof(wl_array) == 24, "wl_array size");
MALPHAS_STATIC_ASSERT(sizeof(wl_argument) == 8, "wl_argument size");

#define WL_MARSHAL_FLAG_DESTROY      1u
#define WL_DISPLAY_GET_REGISTRY      1u
#define WL_REGISTRY_BIND             0u
#define WL_COMPOSITOR_CREATE_SURFACE 0u
#define WL_SURFACE_DESTROY           0u
#define WL_SURFACE_ATTACH            1u
#define WL_SURFACE_DAMAGE            2u
#define WL_SURFACE_COMMIT            6u
#define WL_SURFACE_SET_BUFFER_SCALE  8u
#define WL_SEAT_GET_POINTER          0u
#define WL_SEAT_GET_KEYBOARD         1u
#define WL_SEAT_CAP_POINTER          1u
#define WL_SEAT_CAP_KEYBOARD         2u
#define WL_POINTER_SET_CURSOR        0u
#define WL_POINTER_RELEASE           1u
#define WL_KEYBOARD_RELEASE          0u
#define WP_CSHAPE_MGR_DESTROY        0u
#define WP_CSHAPE_MGR_GET_POINTER    1u
#define WP_CSHAPE_DEV_DESTROY        0u
#define WP_CSHAPE_DEV_SET_SHAPE      1u
#define XDG_WM_BASE_DESTROY          0u
#define XDG_WM_BASE_GET_XDG_SURFACE  2u
#define XDG_WM_BASE_PONG             3u
#define XDG_SURFACE_DESTROY          0u
#define XDG_SURFACE_GET_TOPLEVEL     1u
#define XDG_SURFACE_ACK_CONFIGURE    4u
#define XDG_TOPLEVEL_DESTROY         0u
#define XDG_TOPLEVEL_SET_TITLE       2u
#define XDG_TOPLEVEL_SET_APP_ID      3u

typedef struct wl_display* (*PFN_wl_display_connect)(const char*);
typedef void               (*PFN_wl_display_disconnect)(struct wl_display*);
typedef int                (*PFN_wl_display_get_fd)(struct wl_display*);
typedef int                (*PFN_wl_display_roundtrip)(struct wl_display*);
typedef int                (*PFN_wl_display_dispatch_pending)(struct wl_display*);
typedef int                (*PFN_wl_display_prepare_read)(struct wl_display*);
typedef int                (*PFN_wl_display_read_events)(struct wl_display*);
typedef void               (*PFN_wl_display_cancel_read)(struct wl_display*);
typedef int                (*PFN_wl_display_flush)(struct wl_display*);
typedef int                (*PFN_wl_proxy_add_listener)(struct wl_proxy*, void (**)(void), void*);
typedef void               (*PFN_wl_proxy_destroy)(struct wl_proxy*);
typedef uint32_t           (*PFN_wl_proxy_get_version)(struct wl_proxy*);
typedef struct wl_proxy*   (*PFN_wl_proxy_marshal_array_flags)(struct wl_proxy*, uint32_t, const wl_interface*, uint32_t, uint32_t, wl_argument*);

typedef struct wl_registry_listener {
    void (*global)(void*, struct wl_registry*, uint32_t, const char*, uint32_t);
    void (*global_remove)(void*, struct wl_registry*, uint32_t);
} wl_registry_listener;

typedef struct wl_seat_listener {
    void (*capabilities)(void*, struct wl_seat*, uint32_t);
    void (*name)(void*, struct wl_seat*, const char*);
} wl_seat_listener;

typedef struct wl_pointer_listener {
    void (*enter)(void*, struct wl_pointer*, uint32_t, struct wl_surface*, wl_fixed_t, wl_fixed_t);
    void (*leave)(void*, struct wl_pointer*, uint32_t, struct wl_surface*);
    void (*motion)(void*, struct wl_pointer*, uint32_t, wl_fixed_t, wl_fixed_t);
    void (*button)(void*, struct wl_pointer*, uint32_t, uint32_t, uint32_t, uint32_t);
    void (*axis)(void*, struct wl_pointer*, uint32_t, uint32_t, wl_fixed_t);
    void (*frame)(void*, struct wl_pointer*);
    void (*axis_source)(void*, struct wl_pointer*, uint32_t);
    void (*axis_stop)(void*, struct wl_pointer*, uint32_t, uint32_t);
    void (*axis_discrete)(void*, struct wl_pointer*, uint32_t, int32_t);
    void (*axis_value120)(void*, struct wl_pointer*, uint32_t, int32_t);
    void (*axis_relative_direction)(void*, struct wl_pointer*, uint32_t, uint32_t);
    void (*warp)(void*, struct wl_pointer*, wl_fixed_t, wl_fixed_t);
} wl_pointer_listener;

typedef struct wl_keyboard_listener {
    void (*keymap)(void*, struct wl_keyboard*, uint32_t, int32_t, uint32_t);
    void (*enter)(void*, struct wl_keyboard*, uint32_t, struct wl_surface*, wl_array*);
    void (*leave)(void*, struct wl_keyboard*, uint32_t, struct wl_surface*);
    void (*key)(void*, struct wl_keyboard*, uint32_t, uint32_t, uint32_t, uint32_t);
    void (*modifiers)(void*, struct wl_keyboard*, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
    void (*repeat_info)(void*, struct wl_keyboard*, int32_t, int32_t);
} wl_keyboard_listener;

typedef struct wl_surface_listener {
    void (*enter)(void*, struct wl_surface*, struct wl_output*);
    void (*leave)(void*, struct wl_surface*, struct wl_output*);
    void (*preferred_buffer_scale)(void*, struct wl_surface*, int32_t);
    void (*preferred_buffer_transform)(void*, struct wl_surface*, uint32_t);
} wl_surface_listener;

typedef struct wl_output_listener {
    void (*geometry)(void*, struct wl_output*, int32_t, int32_t, int32_t, int32_t, int32_t, const char*, const char*, int32_t);
    void (*mode)(void*, struct wl_output*, uint32_t, int32_t, int32_t, int32_t);
    void (*done)(void*, struct wl_output*);
    void (*scale)(void*, struct wl_output*, int32_t);
} wl_output_listener;

typedef struct xdg_wm_base_listener  { void (*ping)(void*, void*, uint32_t); } xdg_wm_base_listener;
typedef struct xdg_surface_listener  { void (*configure)(void*, void*, uint32_t); } xdg_surface_listener;
typedef struct xdg_toplevel_listener {
    void (*configure)(void*, void*, int32_t, int32_t, wl_array*);
    void (*close)(void*, void*);
} xdg_toplevel_listener;

struct wl_shm;
struct wl_buffer;
struct wl_cursor_theme;
typedef struct wl_cursor_image {
    uint32_t width, height, hotspot_x, hotspot_y, delay;
} wl_cursor_image;
typedef struct wl_cursor {
    uint32_t          image_count;
    wl_cursor_image** images;
    char*             name;
} wl_cursor;
typedef struct wl_cursor_theme* (*PFN_wl_cursor_theme_load)(const char*, int, struct wl_shm*);
typedef void                    (*PFN_wl_cursor_theme_destroy)(struct wl_cursor_theme*);
typedef wl_cursor*              (*PFN_wl_cursor_theme_get_cursor)(struct wl_cursor_theme*, const char*);
typedef struct wl_buffer*       (*PFN_wl_cursor_image_get_buffer)(wl_cursor_image*);

#define PAL_WL_EVENT_QUEUE_CAP 64u

typedef struct PalWlImpl {
    void*                            lib;
    void*                            lib_cursor;
    MalphasWaylandWindow*            pub;
    struct wl_display*               display;
    struct wl_registry*              registry;
    struct wl_compositor*            compositor;
    struct wl_shm*                   shm;
    struct wl_surface*               surface;
    struct wl_surface*               cursor_surface;
    struct wl_cursor_theme*          cursor_theme;
    struct wl_seat*                  seat;
    struct wl_pointer*               pointer;
    struct wl_keyboard*              keyboard;
    struct wl_output*                output;
    void*                            xdg_wm_base;
    void*                            xdg_surface;
    void*                            xdg_toplevel;
    void*                            cshape_mgr;
    void*                            cshape_dev;
    int32_t                          fd;
    uint32_t                         compositor_ver;
    uint32_t                         seat_ver;
    uint32_t                         ptr_enter_serial;
    uint32_t                         ptr_entered;
    uint32_t                         cur_cursor_shape;
    uint32_t                         cursor_applied;
    uint32_t                         logical_w;
    uint32_t                         logical_h;
    uint32_t                         pending_w;
    uint32_t                         pending_h;
    uint32_t                         dpi_scale;
    uint32_t                         configured;
    uint32_t                         resized;
    uint32_t                         should_close;
    uint32_t                         mods;
    uint32_t                         ev_count;
    MalphasInputEvent                ev_queue[PAL_WL_EVENT_QUEUE_CAP];

    PFN_wl_display_connect           fn_connect;
    PFN_wl_display_disconnect        fn_disconnect;
    PFN_wl_display_get_fd            fn_get_fd;
    PFN_wl_display_roundtrip         fn_roundtrip;
    PFN_wl_display_dispatch_pending  fn_dispatch_pending;
    PFN_wl_display_prepare_read      fn_prepare_read;
    PFN_wl_display_read_events       fn_read_events;
    PFN_wl_display_cancel_read       fn_cancel_read;
    PFN_wl_display_flush             fn_flush;
    PFN_wl_proxy_add_listener        fn_add_listener;
    PFN_wl_proxy_destroy             fn_proxy_destroy;
    PFN_wl_proxy_get_version         fn_proxy_get_version;
    PFN_wl_proxy_marshal_array_flags fn_marshal;

    const wl_interface*              iface_registry;
    const wl_interface*              iface_compositor;
    const wl_interface*              iface_surface;
    const wl_interface*              iface_seat;
    const wl_interface*              iface_pointer;
    const wl_interface*              iface_keyboard;
    const wl_interface*              iface_output;
    const wl_interface*              iface_shm;
    PFN_wl_cursor_theme_load         fn_ct_load;
    PFN_wl_cursor_theme_destroy      fn_ct_destroy;
    PFN_wl_cursor_theme_get_cursor   fn_ct_get;
    PFN_wl_cursor_image_get_buffer   fn_ct_buf;

    /* Per-instance xdg-shell v2 & wp_cursor_shape_v1 protocol descriptors */
    const wl_interface*              types_null[4];
    const wl_interface*              types_get_xdg_surface[2];
    const wl_interface*              types_get_toplevel[1];
    const wl_interface*              types_get_cshape_dev[2];
    wl_message                       xdg_wm_base_reqs[4];
    wl_message                       xdg_wm_base_evs[1];
    wl_message                       xdg_surface_reqs[5];
    wl_message                       xdg_surface_evs[1];
    wl_message                       xdg_toplevel_reqs[14];
    wl_message                       xdg_toplevel_evs[2];
    wl_message                       cshape_mgr_reqs[3];
    wl_message                       cshape_dev_reqs[2];
    wl_interface                     iface_xdg_wm_base;
    wl_interface                     iface_xdg_surface;
    wl_interface                     iface_xdg_toplevel;
    wl_interface                     iface_cshape_mgr;
    wl_interface                     iface_cshape_dev;
} PalWlImpl;

#define LOAD_WL_SYM(dst, lib, name) \
    do { void* _s = dlsym((lib), (name)); memcpy(&(dst), &_s, sizeof(dst)); } while (0)

static void wl_listen(PalWlImpl* w, void* proxy, const void* listener) {
    void (**lfn)(void) = NULL;
    memcpy(&lfn, &listener, sizeof(lfn));
    w->fn_add_listener((struct wl_proxy*)proxy, lfn, w);
}

static void* wl_call(PalWlImpl* w, void* proxy, uint32_t op, const wl_interface* iface, uint32_t flags, wl_argument* args) {
    return w->fn_marshal((struct wl_proxy*)proxy, op, iface, w->fn_proxy_get_version((struct wl_proxy*)proxy), flags, args);
}

static void wl_push_ev(PalWlImpl* w, uint32_t kind, uint32_t code, float x, float y) {
    if (w->ev_count < PAL_WL_EVENT_QUEUE_CAP) {
        w->ev_queue[w->ev_count++] = (MalphasInputEvent){ kind, code, x, y };
    }
}

static void wl_apply_scale_and_size(PalWlImpl* w) {
    uint32_t sc = w->dpi_scale < 1u ? 1u : (w->dpi_scale > 4u ? 4u : w->dpi_scale);
    uint32_t pw = w->logical_w * sc;
    uint32_t ph = w->logical_h * sc;
    if (pw == 0u) pw = 1u;
    if (ph == 0u) ph = 1u;
    w->pub->dpi_scale = sc;
    if (w->surface && w->compositor_ver >= 3u) {
        wl_argument a[1];
        a[0].i = (int32_t)sc;
        wl_call(w, w->surface, WL_SURFACE_SET_BUFFER_SCALE, NULL, 0u, a);
    }
    if (pw != w->pub->width || ph != w->pub->height) {
        w->pub->width  = pw;
        w->pub->height = ph;
        if (w->configured) {
            w->resized = 1u;
            wl_push_ev(w, MALPHAS_EVENT_RESIZE, 0u, (float)pw, (float)ph);
        }
    }
}

/* =========================================================================
 * Protocol Callbacks
 * ========================================================================= */
static void on_xdg_ping(void* d, void* wm, uint32_t serial) {
    wl_argument a[1]; a[0].u = serial;
    wl_call((PalWlImpl*)d, wm, XDG_WM_BASE_PONG, NULL, 0u, a);
}
static void on_xdg_surf_cfg(void* d, void* xs, uint32_t serial) {
    PalWlImpl* w = (PalWlImpl*)d;
    wl_argument a[1]; a[0].u = serial;
    wl_call(w, xs, XDG_SURFACE_ACK_CONFIGURE, NULL, 0u, a);
    if (w->pending_w > 0u && w->pending_h > 0u) { w->logical_w = w->pending_w; w->logical_h = w->pending_h; }
    w->configured = 1u;
    wl_apply_scale_and_size(w);
}
static void on_xdg_top_cfg(void* d, void* top, int32_t width, int32_t height, wl_array* states) {
    (void)top; (void)states;
    PalWlImpl* w = (PalWlImpl*)d;
    if (width > 0 && height > 0) { w->pending_w = (uint32_t)width; w->pending_h = (uint32_t)height; }
}
static void on_xdg_top_close(void* d, void* top) { (void)top; ((PalWlImpl*)d)->should_close = 1u; }

static void on_surf_enter(void* d, struct wl_surface* s, struct wl_output* o) { (void)d; (void)s; (void)o; }
static void on_surf_leave(void* d, struct wl_surface* s, struct wl_output* o) { (void)d; (void)s; (void)o; }
static void on_surf_scale(void* d, struct wl_surface* s, int32_t factor) {
    (void)s;
    PalWlImpl* w = (PalWlImpl*)d;
    if (factor >= 1 && factor <= 4) { w->dpi_scale = (uint32_t)factor; wl_apply_scale_and_size(w); }
}
static void on_surf_tf(void* d, struct wl_surface* s, uint32_t tf) { (void)d; (void)s; (void)tf; }

static void on_out_geom(void* d, struct wl_output* o, int32_t a, int32_t b, int32_t c, int32_t e,
                        int32_t f, const char* g, const char* h, int32_t i) {
    (void)d; (void)o; (void)a; (void)b; (void)c; (void)e; (void)f; (void)g; (void)h; (void)i;
}
static void on_out_mode(void* d, struct wl_output* o, uint32_t f, int32_t x, int32_t y, int32_t r) { (void)d; (void)o; (void)f; (void)x; (void)y; (void)r; }
static void on_out_done(void* d, struct wl_output* o) { (void)d; (void)o; }
static void on_out_scale(void* d, struct wl_output* o, int32_t factor) {
    (void)o;
    PalWlImpl* w = (PalWlImpl*)d;
    if (w->compositor_ver < 6u && factor >= 1 && factor <= 4) { w->dpi_scale = (uint32_t)factor; wl_apply_scale_and_size(w); }
}

static void wl_update_ptr_xy(PalWlImpl* w, wl_fixed_t sx, wl_fixed_t sy) {
    const float sc = (float)(w->dpi_scale > 0u ? w->dpi_scale : 1u);
    w->pub->mouse_x = ((float)sx / 256.0f) * sc;
    w->pub->mouse_y = ((float)sy / 256.0f) * sc;
    wl_push_ev(w, MALPHAS_EVENT_POINTER_MOV, 0u, w->pub->mouse_x, w->pub->mouse_y);
}
static void wl_apply_cursor_now(PalWlImpl* w, uint32_t shape) {
    if (!w || !w->pointer || !w->ptr_entered) return;
    static const uint32_t wp_shapes[8] = { 1u, 4u, 9u, 26u, 27u, 16u, 17u, 8u };
    static const char* const xcur_names[8] = {
        "default", "pointer", "xterm", "ew-resize", "ns-resize", "grab", "grabbing", "crosshair"
    };
    const uint32_t s = shape < 8u ? shape : 0u;
    if (w->cshape_dev) {
        wl_argument a[2];
        a[0].u = w->ptr_enter_serial;
        a[1].u = wp_shapes[s];
        wl_call(w, w->cshape_dev, WP_CSHAPE_DEV_SET_SHAPE, NULL, 0u, a);
        w->fn_flush(w->display);
        w->cur_cursor_shape = s;
        w->cursor_applied   = 1u;
        return;
    }
    if (w->cursor_theme && w->cursor_surface && w->fn_ct_get && w->fn_ct_buf) {
        wl_cursor* cur = w->fn_ct_get(w->cursor_theme, xcur_names[s]);
        if (!cur) cur = w->fn_ct_get(w->cursor_theme, "left_ptr");
        if (cur && cur->image_count > 0u && cur->images[0]) {
            wl_cursor_image* img = cur->images[0];
            struct wl_buffer* buf = w->fn_ct_buf(img);
            if (buf) {
                wl_argument aa[3]; aa[0].o = buf; aa[1].i = 0; aa[2].i = 0;
                wl_call(w, w->cursor_surface, WL_SURFACE_ATTACH, NULL, 0u, aa);
                wl_argument ad[4]; ad[0].i = 0; ad[1].i = 0; ad[2].i = (int32_t)img->width; ad[3].i = (int32_t)img->height;
                wl_call(w, w->cursor_surface, WL_SURFACE_DAMAGE, NULL, 0u, ad);
                wl_call(w, w->cursor_surface, WL_SURFACE_COMMIT, NULL, 0u, NULL);
                wl_argument ap[4];
                ap[0].u = w->ptr_enter_serial;
                ap[1].o = w->cursor_surface;
                ap[2].i = (int32_t)img->hotspot_x;
                ap[3].i = (int32_t)img->hotspot_y;
                wl_call(w, w->pointer, WL_POINTER_SET_CURSOR, NULL, 0u, ap);
                w->fn_flush(w->display);
                w->cur_cursor_shape = s;
                w->cursor_applied   = 1u;
            }
        }
    }
}

static void on_ptr_enter(void* d, struct wl_pointer* p, uint32_t s, struct wl_surface* sf, wl_fixed_t x, wl_fixed_t y) {
    (void)p; (void)sf;
    PalWlImpl* w = (PalWlImpl*)d;
    w->ptr_enter_serial = s;
    w->ptr_entered      = 1u;
    w->cursor_applied   = 0u;
    wl_apply_cursor_now(w, w->cur_cursor_shape);
    wl_update_ptr_xy(w, x, y);
}
static void on_ptr_leave(void* d, struct wl_pointer* p, uint32_t s, struct wl_surface* sf) {
    (void)p; (void)s; (void)sf;
    ((PalWlImpl*)d)->ptr_entered = 0u;
}
static void on_ptr_motion(void* d, struct wl_pointer* p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)p; (void)t; wl_update_ptr_xy((PalWlImpl*)d, x, y);
}
static void on_ptr_button(void* d, struct wl_pointer* p, uint32_t s, uint32_t t, uint32_t button, uint32_t state) {
    (void)p; (void)s; (void)t;
    PalWlImpl* w = (PalWlImpl*)d;
    uint32_t btn = (button == 0x110u) ? MALPHAS_MOUSE_LEFT :
                   ((button == 0x112u) ? MALPHAS_MOUSE_MIDDLE : ((button == 0x111u) ? MALPHAS_MOUSE_RIGHT : 0u));
    if (btn != 0u) {
        wl_push_ev(w, MALPHAS_EVENT_POINTER_BTN, state ? btn : (btn | MALPHAS_MOUSE_RELEASE_BIT), w->pub->mouse_x, w->pub->mouse_y);
    }
}
static void on_ptr_axis(void* d, struct wl_pointer* p, uint32_t t, uint32_t axis, wl_fixed_t val) {
    (void)p; (void)t;
    PalWlImpl* w = (PalWlImpl*)d;
    const float steps = ((float)val / 256.0f) * 0.1f;
    if (axis == 0u) wl_push_ev(w, MALPHAS_EVENT_POINTER_SCROLL, 0u, 0.0f, -steps);
    else if (axis == 1u) wl_push_ev(w, MALPHAS_EVENT_POINTER_SCROLL, 0u, steps, 0.0f);
}
static void on_ptr_frame(void* d, struct wl_pointer* p) { (void)d; (void)p; }
static void on_ptr_u32(void* d, struct wl_pointer* p, uint32_t a) { (void)d; (void)p; (void)a; }
static void on_ptr_uu(void* d, struct wl_pointer* p, uint32_t a, uint32_t b) { (void)d; (void)p; (void)a; (void)b; }
static void on_ptr_ui(void* d, struct wl_pointer* p, uint32_t a, int32_t b) { (void)d; (void)p; (void)a; (void)b; }
static void on_ptr_warp(void* d, struct wl_pointer* p, wl_fixed_t x, wl_fixed_t y) { (void)d; (void)p; (void)x; (void)y; }

static void on_kbd_keymap(void* d, struct wl_keyboard* k, uint32_t f, int32_t fd, uint32_t sz) {
    (void)d; (void)k; (void)f; (void)sz; if (fd >= 0) close(fd);
}
static void on_kbd_enter(void* d, struct wl_keyboard* k, uint32_t s, struct wl_surface* sf, wl_array* keys) { (void)d; (void)k; (void)s; (void)sf; (void)keys; }
static void on_kbd_leave(void* d, struct wl_keyboard* k, uint32_t s, struct wl_surface* sf) {
    (void)k; (void)s; (void)sf;
    PalWlImpl* w = (PalWlImpl*)d; w->mods = 0u; w->pub->key_modifiers = 0u;
}
static void on_kbd_key(void* d, struct wl_keyboard* k, uint32_t s, uint32_t t, uint32_t key, uint32_t state) {
    (void)k; (void)s; (void)t;
    PalWlImpl* w = (PalWlImpl*)d;
    const uint32_t mb = malphas_evdev_mod_bit(key);
    if (mb != 0u) {
        if (state != 0u) w->mods |= mb; else w->mods &= ~mb;
        w->pub->key_modifiers = w->mods;
    }
    const uint32_t mk = malphas_evdev_to_key(key);
    if (mk != MALPHAS_KEY_NONE) {
        wl_push_ev(w, state ? MALPHAS_EVENT_KEY : MALPHAS_EVENT_KEY_UP, mk, w->pub->mouse_x, w->pub->mouse_y);
    }
    if (state != 0u && (w->mods & (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT)) == 0u) {
        const uint32_t ch = malphas_evdev_to_ascii(key, (w->mods & MALPHAS_MOD_SHIFT) ? 1u : 0u);
        if (ch >= 32u && ch <= 126u) wl_push_ev(w, MALPHAS_EVENT_TEXT_CHAR, ch, w->pub->mouse_x, w->pub->mouse_y);
    }
}
static void on_kbd_mods(void* d, struct wl_keyboard* k, uint32_t s, uint32_t dep, uint32_t lat, uint32_t loc, uint32_t grp) {
    (void)k; (void)s; (void)lat; (void)loc; (void)grp;
    PalWlImpl* w = (PalWlImpl*)d;
    uint32_t m = 0u;
    if (dep & 0x01u) m |= MALPHAS_MOD_SHIFT;
    if (dep & 0x04u) m |= MALPHAS_MOD_CTRL;
    if (dep & 0x08u) m |= MALPHAS_MOD_ALT;
    w->mods = m; w->pub->key_modifiers = m;
}
static void on_kbd_repeat(void* d, struct wl_keyboard* k, int32_t r, int32_t dl) { (void)d; (void)k; (void)r; (void)dl; }

static const wl_pointer_listener   g_ptr_listener  = { on_ptr_enter, on_ptr_leave, on_ptr_motion, on_ptr_button, on_ptr_axis, on_ptr_frame, on_ptr_u32, on_ptr_uu, on_ptr_ui, on_ptr_ui, on_ptr_uu, on_ptr_warp };
static const wl_keyboard_listener  g_kbd_listener  = { on_kbd_keymap, on_kbd_enter, on_kbd_leave, on_kbd_key, on_kbd_mods, on_kbd_repeat };
static const wl_surface_listener   g_surf_listener = { on_surf_enter, on_surf_leave, on_surf_scale, on_surf_tf };
static const wl_output_listener    g_out_listener  = { on_out_geom, on_out_mode, on_out_done, on_out_scale };
static const xdg_wm_base_listener  g_xdg_wm_l      = { on_xdg_ping };
static const xdg_surface_listener  g_xdg_surf_l    = { on_xdg_surf_cfg };
static const xdg_toplevel_listener g_xdg_top_l     = { on_xdg_top_cfg, on_xdg_top_close };

static void on_seat_caps(void* d, struct wl_seat* seat, uint32_t caps) {
    PalWlImpl* w = (PalWlImpl*)d;
    wl_argument a[1]; a[0].o = NULL;
    if ((caps & WL_SEAT_CAP_POINTER) && !w->pointer) {
        w->pointer = (struct wl_pointer*)wl_call(w, seat, WL_SEAT_GET_POINTER, w->iface_pointer, 0u, a);
        if (w->pointer) {
            wl_listen(w, w->pointer, &g_ptr_listener);
            if (w->cshape_mgr && !w->cshape_dev) {
                wl_argument ac[2]; ac[0].o = NULL; ac[1].o = w->pointer;
                w->cshape_dev = wl_call(w, w->cshape_mgr, WP_CSHAPE_MGR_GET_POINTER, &w->iface_cshape_dev, 0u, ac);
            }
        }
    } else if (!(caps & WL_SEAT_CAP_POINTER) && w->pointer) {
        if (w->cshape_dev) {
            wl_call(w, w->cshape_dev, WP_CSHAPE_DEV_DESTROY, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
            w->cshape_dev = NULL;
        }
        if (w->seat_ver >= 3u) wl_call(w, w->pointer, WL_POINTER_RELEASE, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
        else w->fn_proxy_destroy((struct wl_proxy*)w->pointer);
        w->pointer = NULL;
    }
    if ((caps & WL_SEAT_CAP_KEYBOARD) && !w->keyboard) {
        w->keyboard = (struct wl_keyboard*)wl_call(w, seat, WL_SEAT_GET_KEYBOARD, w->iface_keyboard, 0u, a);
        if (w->keyboard) wl_listen(w, w->keyboard, &g_kbd_listener);
    } else if (!(caps & WL_SEAT_CAP_KEYBOARD) && w->keyboard) {
        if (w->seat_ver >= 3u) wl_call(w, w->keyboard, WL_KEYBOARD_RELEASE, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
        else w->fn_proxy_destroy((struct wl_proxy*)w->keyboard);
        w->keyboard = NULL;
    }
}
static void on_seat_name(void* d, struct wl_seat* s, const char* name) { (void)d; (void)s; (void)name; }
static const wl_seat_listener g_seat_listener = { on_seat_caps, on_seat_name };

static void* wl_bind_global(PalWlImpl* w, struct wl_registry* reg, uint32_t name, const wl_interface* iface, uint32_t ver) {
    wl_argument a[4];
    a[0].u = name; a[1].s = iface->name; a[2].u = ver; a[3].o = NULL;
    return w->fn_marshal((struct wl_proxy*)reg, WL_REGISTRY_BIND, iface, ver, 0u, a);
}

static void on_reg_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    PalWlImpl* w = (PalWlImpl*)d;
    if (strcmp(iface, "wl_compositor") == 0 && !w->compositor) {
        w->compositor_ver = ver < 6u ? ver : 6u;
        w->compositor = (struct wl_compositor*)wl_bind_global(w, reg, name, w->iface_compositor, w->compositor_ver);
    } else if (strcmp(iface, "xdg_wm_base") == 0 && !w->xdg_wm_base) {
        w->xdg_wm_base = wl_bind_global(w, reg, name, &w->iface_xdg_wm_base, ver < 2u ? ver : 2u);
        if (w->xdg_wm_base) wl_listen(w, w->xdg_wm_base, &g_xdg_wm_l);
    } else if (strcmp(iface, "wl_seat") == 0 && !w->seat) {
        w->seat_ver = ver < 5u ? ver : 5u;
        w->seat = (struct wl_seat*)wl_bind_global(w, reg, name, w->iface_seat, w->seat_ver);
        if (w->seat) wl_listen(w, w->seat, &g_seat_listener);
    } else if (strcmp(iface, "wl_output") == 0 && !w->output) {
        w->output = (struct wl_output*)wl_bind_global(w, reg, name, w->iface_output, ver < 2u ? ver : 2u);
        if (w->output) wl_listen(w, w->output, &g_out_listener);
    } else if (strcmp(iface, "wl_shm") == 0 && !w->shm && w->iface_shm) {
        w->shm = (struct wl_shm*)wl_bind_global(w, reg, name, w->iface_shm, 1u);
    } else if (strcmp(iface, "wp_cursor_shape_manager_v1") == 0 && !w->cshape_mgr) {
        w->cshape_mgr = wl_bind_global(w, reg, name, &w->iface_cshape_mgr, 1u);
    }
}
static void on_reg_remove(void* d, struct wl_registry* r, uint32_t n) { (void)d; (void)r; (void)n; }
static const wl_registry_listener g_reg_listener = { on_reg_global, on_reg_remove };

static void init_xdg_interfaces(PalWlImpl* w) {
    w->types_get_xdg_surface[0] = &w->iface_xdg_surface;
    w->types_get_xdg_surface[1] = w->iface_surface;
    w->types_get_toplevel[0]    = &w->iface_xdg_toplevel;
    w->types_get_cshape_dev[0]  = &w->iface_cshape_dev;
    w->types_get_cshape_dev[1]  = w->iface_pointer;

    w->cshape_mgr_reqs[0] = (wl_message){ "destroy",           "",   w->types_null };
    w->cshape_mgr_reqs[1] = (wl_message){ "get_pointer",       "no", w->types_get_cshape_dev };
    w->cshape_mgr_reqs[2] = (wl_message){ "get_tablet_tool_v2","no", w->types_null };
    w->cshape_dev_reqs[0] = (wl_message){ "destroy",           "",   w->types_null };
    w->cshape_dev_reqs[1] = (wl_message){ "set_shape",         "uu", w->types_null };
    w->iface_cshape_mgr   = (wl_interface){ "wp_cursor_shape_manager_v1", 1, 3, w->cshape_mgr_reqs, 0, NULL };
    w->iface_cshape_dev   = (wl_interface){ "wp_cursor_shape_device_v1",  1, 2, w->cshape_dev_reqs, 0, NULL };

    w->xdg_wm_base_reqs[0] = (wl_message){ "destroy",           "",   w->types_null };
    w->xdg_wm_base_reqs[1] = (wl_message){ "create_positioner", "n",  w->types_null };
    w->xdg_wm_base_reqs[2] = (wl_message){ "get_xdg_surface",   "no", w->types_get_xdg_surface };
    w->xdg_wm_base_reqs[3] = (wl_message){ "pong",              "u",  w->types_null };
    w->xdg_wm_base_evs[0]  = (wl_message){ "ping",              "u",  w->types_null };
    w->iface_xdg_wm_base   = (wl_interface){ "xdg_wm_base", 2, 4, w->xdg_wm_base_reqs, 1, w->xdg_wm_base_evs };

    w->xdg_surface_reqs[0] = (wl_message){ "destroy",             "",     w->types_null };
    w->xdg_surface_reqs[1] = (wl_message){ "get_toplevel",        "n",    w->types_get_toplevel };
    w->xdg_surface_reqs[2] = (wl_message){ "get_popup",           "n?oo", w->types_null };
    w->xdg_surface_reqs[3] = (wl_message){ "set_window_geometry", "iiii", w->types_null };
    w->xdg_surface_reqs[4] = (wl_message){ "ack_configure",       "u",    w->types_null };
    w->xdg_surface_evs[0]  = (wl_message){ "configure",           "u",    w->types_null };
    w->iface_xdg_surface   = (wl_interface){ "xdg_surface", 2, 5, w->xdg_surface_reqs, 1, w->xdg_surface_evs };

    w->xdg_toplevel_reqs[0]  = (wl_message){ "destroy",          "",    w->types_null };
    w->xdg_toplevel_reqs[1]  = (wl_message){ "set_parent",       "?o",  w->types_null };
    w->xdg_toplevel_reqs[2]  = (wl_message){ "set_title",        "s",   w->types_null };
    w->xdg_toplevel_reqs[3]  = (wl_message){ "set_app_id",       "s",   w->types_null };
    w->xdg_toplevel_reqs[4]  = (wl_message){ "show_window_menu", "ouii",w->types_null };
    w->xdg_toplevel_reqs[5]  = (wl_message){ "move",             "ou",  w->types_null };
    w->xdg_toplevel_reqs[6]  = (wl_message){ "resize",           "ouu", w->types_null };
    w->xdg_toplevel_reqs[7]  = (wl_message){ "set_max_size",     "ii",  w->types_null };
    w->xdg_toplevel_reqs[8]  = (wl_message){ "set_min_size",     "ii",  w->types_null };
    w->xdg_toplevel_reqs[9]  = (wl_message){ "set_maximized",    "",    w->types_null };
    w->xdg_toplevel_reqs[10] = (wl_message){ "unset_maximized",  "",    w->types_null };
    w->xdg_toplevel_reqs[11] = (wl_message){ "set_fullscreen",   "?o",  w->types_null };
    w->xdg_toplevel_reqs[12] = (wl_message){ "unset_fullscreen", "",    w->types_null };
    w->xdg_toplevel_reqs[13] = (wl_message){ "set_minimized",    "",    w->types_null };
    w->xdg_toplevel_evs[0]   = (wl_message){ "configure",        "iia", w->types_null };
    w->xdg_toplevel_evs[1]   = (wl_message){ "close",            "",    w->types_null };
    w->iface_xdg_toplevel    = (wl_interface){ "xdg_toplevel", 2, 14, w->xdg_toplevel_reqs, 2, w->xdg_toplevel_evs };
}

/* =========================================================================
 * Public API
 * ========================================================================= */
int32_t pal_wl_open(MalphasWaylandWindow* win, uint32_t width, uint32_t height, const char* title) {
    if (!win || width == 0u || height == 0u) return -1;
    memset(win, 0, sizeof(*win));

    void* lib = dlopen("libwayland-client.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return -1;

    PalWlImpl* w = (PalWlImpl*)calloc(1u, sizeof(PalWlImpl));
    if (!w) { dlclose(lib); return -2; }
    w->lib = lib; w->pub = win; w->fd = -1; w->logical_w = width; w->logical_h = height; w->dpi_scale = 1u;

    LOAD_WL_SYM(w->fn_connect,          lib, "wl_display_connect");
    LOAD_WL_SYM(w->fn_disconnect,       lib, "wl_display_disconnect");
    LOAD_WL_SYM(w->fn_get_fd,           lib, "wl_display_get_fd");
    LOAD_WL_SYM(w->fn_roundtrip,        lib, "wl_display_roundtrip");
    LOAD_WL_SYM(w->fn_dispatch_pending, lib, "wl_display_dispatch_pending");
    LOAD_WL_SYM(w->fn_prepare_read,     lib, "wl_display_prepare_read");
    LOAD_WL_SYM(w->fn_read_events,      lib, "wl_display_read_events");
    LOAD_WL_SYM(w->fn_cancel_read,      lib, "wl_display_cancel_read");
    LOAD_WL_SYM(w->fn_flush,            lib, "wl_display_flush");
    LOAD_WL_SYM(w->fn_add_listener,     lib, "wl_proxy_add_listener");
    LOAD_WL_SYM(w->fn_proxy_destroy,    lib, "wl_proxy_destroy");
    LOAD_WL_SYM(w->fn_proxy_get_version,lib, "wl_proxy_get_version");
    LOAD_WL_SYM(w->fn_marshal,          lib, "wl_proxy_marshal_array_flags");

    w->iface_registry   = (const wl_interface*)dlsym(lib, "wl_registry_interface");
    w->iface_compositor = (const wl_interface*)dlsym(lib, "wl_compositor_interface");
    w->iface_surface    = (const wl_interface*)dlsym(lib, "wl_surface_interface");
    w->iface_seat       = (const wl_interface*)dlsym(lib, "wl_seat_interface");
    w->iface_pointer    = (const wl_interface*)dlsym(lib, "wl_pointer_interface");
    w->iface_keyboard   = (const wl_interface*)dlsym(lib, "wl_keyboard_interface");
    w->iface_output     = (const wl_interface*)dlsym(lib, "wl_output_interface");
    w->iface_shm        = (const wl_interface*)dlsym(lib, "wl_shm_interface");
    w->lib_cursor       = dlopen("libwayland-cursor.so.0", RTLD_NOW | RTLD_LOCAL);
    if (w->lib_cursor) {
        LOAD_WL_SYM(w->fn_ct_load,    w->lib_cursor, "wl_cursor_theme_load");
        LOAD_WL_SYM(w->fn_ct_destroy, w->lib_cursor, "wl_cursor_theme_destroy");
        LOAD_WL_SYM(w->fn_ct_get,     w->lib_cursor, "wl_cursor_theme_get_cursor");
        LOAD_WL_SYM(w->fn_ct_buf,     w->lib_cursor, "wl_cursor_image_get_buffer");
    }

    win->impl = w; win->width = width; win->height = height; win->dpi_scale = 1u;
    if (!w->fn_connect || !w->fn_disconnect || !w->fn_get_fd || !w->fn_roundtrip ||
        !w->fn_dispatch_pending || !w->fn_prepare_read || !w->fn_read_events ||
        !w->fn_cancel_read || !w->fn_flush || !w->fn_add_listener ||
        !w->fn_proxy_destroy || !w->fn_proxy_get_version || !w->fn_marshal ||
        !w->iface_registry || !w->iface_compositor || !w->iface_surface ||
        !w->iface_seat || !w->iface_pointer || !w->iface_keyboard || !w->iface_output) {
        pal_wl_close(win); return -3;
    }

    init_xdg_interfaces(w);
    w->display = w->fn_connect(NULL);
    if (!w->display) { pal_wl_close(win); return -4; }
    w->fd = (int32_t)w->fn_get_fd(w->display);

    wl_argument a1[1]; a1[0].o = NULL;
    w->registry = (struct wl_registry*)wl_call(w, w->display, WL_DISPLAY_GET_REGISTRY, w->iface_registry, 0u, a1);
    if (!w->registry) { pal_wl_close(win); return -5; }
    wl_listen(w, w->registry, &g_reg_listener);

    if (w->fn_roundtrip(w->display) < 0 || !w->compositor || !w->xdg_wm_base) { pal_wl_close(win); return -6; }

    w->surface = (struct wl_surface*)wl_call(w, w->compositor, WL_COMPOSITOR_CREATE_SURFACE, w->iface_surface, 0u, a1);
    if (!w->surface) { pal_wl_close(win); return -7; }
    wl_listen(w, w->surface, &g_surf_listener);

    wl_argument a2[2]; a2[0].o = NULL; a2[1].o = w->surface;
    w->xdg_surface = wl_call(w, w->xdg_wm_base, XDG_WM_BASE_GET_XDG_SURFACE, &w->iface_xdg_surface, 0u, a2);
    if (!w->xdg_surface) { pal_wl_close(win); return -8; }
    wl_listen(w, w->xdg_surface, &g_xdg_surf_l);

    w->xdg_toplevel = wl_call(w, w->xdg_surface, XDG_SURFACE_GET_TOPLEVEL, &w->iface_xdg_toplevel, 0u, a1);
    if (!w->xdg_toplevel) { pal_wl_close(win); return -9; }
    wl_listen(w, w->xdg_toplevel, &g_xdg_top_l);

    wl_argument astr[1];
    astr[0].s = title ? title : "Malphas Engine";
    wl_call(w, w->xdg_toplevel, XDG_TOPLEVEL_SET_TITLE, NULL, 0u, astr);
    astr[0].s = "malphas-engine";
    wl_call(w, w->xdg_toplevel, XDG_TOPLEVEL_SET_APP_ID, NULL, 0u, astr);
    wl_call(w, w->surface, WL_SURFACE_COMMIT, NULL, 0u, NULL);

    if (w->fn_roundtrip(w->display) < 0) { pal_wl_close(win); return -10; }
    if (w->cshape_mgr && w->pointer && !w->cshape_dev) {
        wl_argument ac[2]; ac[0].o = NULL; ac[1].o = w->pointer;
        w->cshape_dev = wl_call(w, w->cshape_mgr, WP_CSHAPE_MGR_GET_POINTER, &w->iface_cshape_dev, 0u, ac);
    }
    if (!w->cshape_dev && w->shm && w->fn_ct_load) {
        w->cursor_theme   = w->fn_ct_load(NULL, 24, w->shm);
        w->cursor_surface = (struct wl_surface*)wl_call(w, w->compositor, WL_COMPOSITOR_CREATE_SURFACE, w->iface_surface, 0u, a1);
    }

    w->resized = 0u; w->ev_count = 0u;
    win->display = w->display;
    win->surface = w->surface;
    return 0;
}

int32_t pal_wl_fd(const MalphasWaylandWindow* win) {
    return (win && win->impl) ? ((const PalWlImpl*)win->impl)->fd : -1;
}

int32_t pal_wl_prepare_and_poll(
    MalphasWaylandWindow* win, int32_t extra_fd, int32_t timeout_ms, uint32_t* out_extra_ready
) {
    if (out_extra_ready) *out_extra_ready = 0u;
    if (!win || !win->impl) return -1;
    PalWlImpl* w = (PalWlImpl*)win->impl;

    while (w->fn_prepare_read(w->display) != 0) {
        if (w->fn_dispatch_pending(w->display) < 0) return -1;
    }
    if (w->fn_flush(w->display) < 0 && errno != EAGAIN) {
        w->fn_cancel_read(w->display);
        return -1;
    }
    if (timeout_ms != 0 && (w->ev_count > 0u || w->resized != 0u || w->should_close != 0u)) {
        w->fn_cancel_read(w->display);
        return 1;
    }

    struct pollfd pfds[2];
    nfds_t nfds = 1;
    pfds[0].fd = (int)w->fd; pfds[0].events = POLLIN; pfds[0].revents = 0;
    if (extra_fd >= 0) {
        pfds[1].fd = (int)extra_fd; pfds[1].events = POLLIN; pfds[1].revents = 0;
        nfds = 2;
    }

    int prc = poll(pfds, nfds, (int)timeout_ms);
    if (prc < 0) {
        w->fn_cancel_read(w->display);
        return (errno == EINTR) ? 0 : -1;
    }
    if (prc > 0 && (pfds[0].revents & (POLLERR | POLLHUP))) {
        w->fn_cancel_read(w->display);
        w->should_close = 1u;
        return -1;
    }
    if (prc > 0 && (pfds[0].revents & POLLIN)) {
        if (w->fn_read_events(w->display) < 0) return -1;
        if (w->fn_dispatch_pending(w->display) < 0) return -1;
    } else {
        w->fn_cancel_read(w->display);
    }
    if (out_extra_ready && prc > 0 && extra_fd >= 0 && (pfds[1].revents & POLLIN)) {
        *out_extra_ready = 1u;
    }
    return (int32_t)prc;
}

uint32_t pal_wl_drain_events(
    MalphasWaylandWindow* win, MalphasInputEvent* out_events, uint32_t max_events,
    uint32_t* out_resized, uint32_t* out_closed
) {
    if (out_resized) *out_resized = 0u;
    if (out_closed)  *out_closed  = 0u;
    if (!win || !win->impl) return 0u;
    PalWlImpl* w = (PalWlImpl*)win->impl;

    (void)pal_wl_prepare_and_poll(win, -1, 0, NULL);

    uint32_t count = w->ev_count > max_events ? max_events : w->ev_count;
    if (out_events && count > 0u) memcpy(out_events, w->ev_queue, (size_t)count * sizeof(MalphasInputEvent));
    w->ev_count = 0u;
    if (out_resized) *out_resized = w->resized;
    w->resized = 0u;
    if (out_closed)  *out_closed  = w->should_close;
    return count;
}

void pal_wl_set_cursor(MalphasWaylandWindow* win, uint32_t cursor_shape) {
    if (!win || !win->impl) return;
    PalWlImpl* w = (PalWlImpl*)win->impl;
    const uint32_t s = cursor_shape < 8u ? cursor_shape : 0u;
    if (s == w->cur_cursor_shape && w->cursor_applied) return;
    w->cur_cursor_shape = s;
    wl_apply_cursor_now(w, s);
}

void pal_wl_close(MalphasWaylandWindow* win) {
    if (!win || !win->impl) return;
    PalWlImpl* w = (PalWlImpl*)win->impl;
    if (w->cshape_dev)   wl_call(w, w->cshape_dev, WP_CSHAPE_DEV_DESTROY, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
    if (w->cshape_mgr)   wl_call(w, w->cshape_mgr, WP_CSHAPE_MGR_DESTROY, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
    if (w->cursor_theme && w->fn_ct_destroy) w->fn_ct_destroy(w->cursor_theme);
    if (w->cursor_surface) wl_call(w, w->cursor_surface, WL_SURFACE_DESTROY, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
    if (w->xdg_toplevel) wl_call(w, w->xdg_toplevel, XDG_TOPLEVEL_DESTROY, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
    if (w->xdg_surface)  wl_call(w, w->xdg_surface,  XDG_SURFACE_DESTROY,  NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
    if (w->xdg_wm_base)  wl_call(w, w->xdg_wm_base,  XDG_WM_BASE_DESTROY,  NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
    if (w->pointer) {
        if (w->seat_ver >= 3u) wl_call(w, w->pointer, WL_POINTER_RELEASE, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
        else w->fn_proxy_destroy((struct wl_proxy*)w->pointer);
    }
    if (w->keyboard) {
        if (w->seat_ver >= 3u) wl_call(w, w->keyboard, WL_KEYBOARD_RELEASE, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
        else w->fn_proxy_destroy((struct wl_proxy*)w->keyboard);
    }
    if (w->surface)    wl_call(w, w->surface, WL_SURFACE_DESTROY, NULL, WL_MARSHAL_FLAG_DESTROY, NULL);
    if (w->seat)       w->fn_proxy_destroy((struct wl_proxy*)w->seat);
    if (w->output)     w->fn_proxy_destroy((struct wl_proxy*)w->output);
    if (w->compositor) w->fn_proxy_destroy((struct wl_proxy*)w->compositor);
    if (w->shm)        w->fn_proxy_destroy((struct wl_proxy*)w->shm);
    if (w->registry)   w->fn_proxy_destroy((struct wl_proxy*)w->registry);
    if (w->display && w->fn_disconnect) w->fn_disconnect(w->display);
    if (w->lib_cursor) dlclose(w->lib_cursor);
    if (w->lib) dlclose(w->lib);
    free(w);
    memset(win, 0, sizeof(*win));
}

#else

typedef int malphas_pal_wayland_nonempty_tu;

#endif /* __linux__ */
