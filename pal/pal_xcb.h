#ifndef MALPHAS_PAL_XCB_H
#define MALPHAS_PAL_XCB_H

/*
 * Minimal dynamic XCB ABI definitions (zero compile-time X11/XCB header dependency).
 * Strictly <stdint.h> types only.
 */
#include "malphas_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct xcb_connection_t xcb_connection_t;

typedef struct xcb_screen_t {
    uint32_t root;
    uint32_t default_colormap;
    uint32_t white_pixel;
    uint32_t black_pixel;
    uint32_t current_input_masks;
    uint16_t width_in_pixels;
    uint16_t height_in_pixels;
    uint16_t width_in_millimeters;
    uint16_t height_in_millimeters;
    uint16_t min_installed_maps;
    uint16_t max_installed_maps;
    uint32_t root_visual;
    uint8_t  backing_stores;
    uint8_t  save_unders;
    uint8_t  root_depth;
    uint8_t  allowed_depths_len;
} xcb_screen_t;
MALPHAS_STATIC_ASSERT(sizeof(xcb_screen_t) == 40, "xcb_screen_t must be 40 bytes");

typedef struct xcb_screen_iterator_t {
    xcb_screen_t* data;
    int32_t       rem;
    int32_t       index;
} xcb_screen_iterator_t;

typedef struct xcb_void_cookie_t       { uint32_t sequence; } xcb_void_cookie_t;
typedef struct xcb_intern_atom_cookie_t { uint32_t sequence; } xcb_intern_atom_cookie_t;

typedef struct xcb_intern_atom_reply_t {
    uint8_t  response_type;
    uint8_t  pad0;
    uint16_t sequence;
    uint32_t length;
    uint32_t atom;
} xcb_intern_atom_reply_t;

typedef struct xcb_generic_event_t {
    uint8_t  response_type;
    uint8_t  pad0;
    uint16_t sequence;
    uint32_t pad[7];
    uint32_t full_sequence;
} xcb_generic_event_t;

typedef struct xcb_configure_notify_event_t {
    uint8_t  response_type;
    uint8_t  pad0;
    uint16_t sequence;
    uint32_t event;
    uint32_t window;
    uint32_t above_sibling;
    int16_t  x;
    int16_t  y;
    uint16_t width;
    uint16_t height;
    uint16_t border_width;
    uint8_t  override_redirect;
    uint8_t  pad1;
} xcb_configure_notify_event_t;

typedef struct xcb_pointer_event_t {
    uint8_t  response_type;
    uint8_t  detail;
    uint16_t sequence;
    uint32_t time;
    uint32_t root;
    uint32_t event;
    uint32_t child;
    int16_t  root_x;
    int16_t  root_y;
    int16_t  event_x;
    int16_t  event_y;
    uint16_t state;
    uint8_t  same_screen;
    uint8_t  pad0;
} xcb_pointer_event_t;

typedef struct xcb_client_message_event_t {
    uint8_t  response_type;
    uint8_t  format;
    uint16_t sequence;
    uint32_t window;
    uint32_t type;
    uint32_t data32[5];
} xcb_client_message_event_t;

typedef void                 (*PFN_xcb_disconnect)(xcb_connection_t*);
typedef int32_t              (*PFN_xcb_flush)(xcb_connection_t*);
typedef xcb_generic_event_t* (*PFN_xcb_poll_for_event)(xcb_connection_t*);

typedef struct MalphasXcbWindow {
    void*                  lib;
    xcb_connection_t*      conn;
    uint32_t               win;
    uint32_t               atom_wm_delete;
    int32_t                fd;
    uint32_t               width;
    uint32_t               height;
    float                  mouse_x;
    float                  mouse_y;
    uint32_t               key_modifiers;
    PFN_xcb_disconnect     disconnect;
    PFN_xcb_flush          flush;
    PFN_xcb_poll_for_event poll_for_event;
    void*                  fn_change_attrs;
    void*                  fn_free_cursor;
    uint32_t               cursors[8];
    uint32_t               cur_cursor_shape;
} MalphasXcbWindow;

int32_t  malphas_xcb_window_create(MalphasXcbWindow* w, uint32_t width, uint32_t height, const char* title);
uint32_t malphas_xcb_drain_events(
    MalphasXcbWindow*  w,
    MalphasInputEvent* out_events,
    uint32_t           max_events,
    uint32_t*          out_resized,
    uint32_t*          out_closed
);
void     malphas_xcb_set_cursor(MalphasXcbWindow* w, uint32_t cursor_shape);
void     malphas_xcb_window_destroy(MalphasXcbWindow* w);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_XCB_H */
