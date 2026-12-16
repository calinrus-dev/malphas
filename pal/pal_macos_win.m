#if defined(__APPLE__)

#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#include "pal_macos_win.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

@interface MalphasWindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) MalphasMacosWindow* owner;
@end

@implementation MalphasWindowDelegate
- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    if (self.owner) self.owner->closed = 1u;
}
- (void)windowDidResize:(NSNotification*)notification {
    (void)notification;
    if (!self.owner || !self.owner->ns_window) return;
    NSWindow* w = (__bridge NSWindow*)self.owner->ns_window;
    NSRect backing = [w.contentView convertRectToBacking:w.contentView.bounds];
    const float scale = (float)w.backingScaleFactor;
    self.owner->dpi_scale = scale > 0.5f ? scale : 1.0f;
    self.owner->width     = backing.size.width > 1.0 ? (uint32_t)backing.size.width : 1u;
    self.owner->height    = backing.size.height > 1.0 ? (uint32_t)backing.size.height : 1u;
    if (self.owner->metal_layer) {
        CAMetalLayer* layer = (__bridge CAMetalLayer*)self.owner->metal_layer;
        layer.contentsScale = w.backingScaleFactor;
        layer.drawableSize  = CGSizeMake((CGFloat)self.owner->width, (CGFloat)self.owner->height);
    }
    self.owner->resized = 1u;
}
- (void)windowDidChangeBackingProperties:(NSNotification*)notification {
    [self windowDidResize:notification];
}
@end

static uint32_t macos_mod_bits(NSEventModifierFlags flags) {
    uint32_t m = 0u;
    if (flags & NSEventModifierFlagShift)   m |= MALPHAS_MOD_SHIFT;
    if (flags & NSEventModifierFlagControl) m |= MALPHAS_MOD_CTRL;
    if (flags & NSEventModifierFlagCommand) m |= MALPHAS_MOD_CTRL;
    if (flags & NSEventModifierFlagOption)  m |= MALPHAS_MOD_ALT;
    return m;
}

static uint32_t macos_keycode_to_malphas(unsigned short kc, NSString* chars) {
    switch (kc) {
        case 53:  return MALPHAS_KEY_ESC;
        case 36:
        case 76:  return MALPHAS_KEY_ENTER;
        case 51:  return MALPHAS_KEY_BACKSPACE;
        case 117: return MALPHAS_KEY_DELETE;
        case 48:  return MALPHAS_KEY_TAB;
        case 49:  return MALPHAS_KEY_SPACE;
        case 123: return MALPHAS_KEY_LEFT;
        case 124: return MALPHAS_KEY_RIGHT;
        case 126: return MALPHAS_KEY_UP;
        case 125: return MALPHAS_KEY_DOWN;
        case 115: return MALPHAS_KEY_HOME;
        case 119: return MALPHAS_KEY_END;
        case 122: return MALPHAS_KEY_F1;
        case 103: return MALPHAS_KEY_F11;
        case 111: return MALPHAS_KEY_F12;
        default: break;
    }
    if (chars && chars.length > 0) {
        unichar ch = [chars characterAtIndex:0];
        if (ch >= 'a' && ch <= 'z') return (uint32_t)(ch - 'a' + 'A');
        if (ch >= 'A' && ch <= 'Z') return (uint32_t)ch;
        if (ch >= '0' && ch <= '9') return (uint32_t)ch;
        if (ch == '`') return (uint32_t)'`';
    }
    return MALPHAS_KEY_NONE;
}

static void macos_update_mouse(MalphasMacosWindow* win, NSWindow* w, NSEvent* ev) {
    NSPoint pt = [ev locationInWindow];
    NSRect bounds = w.contentView.bounds;
    const float sc = win->dpi_scale > 0.5f ? win->dpi_scale : 1.0f;
    win->mouse_x = (float)pt.x * sc;
    win->mouse_y = (float)(bounds.size.height - pt.y) * sc;
}

int32_t malphas_macos_open(MalphasMacosWindow* out_win, uint32_t width, uint32_t height, const char* title) {
    if (!out_win) return -1;
    memset(out_win, 0, sizeof(*out_win));
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        const CGFloat w_pt = (CGFloat)(width > 0u ? width : 1440u);
        const CGFloat h_pt = (CGFloat)(height > 0u ? height : 900u);
        NSRect frame = NSMakeRect(0.0, 0.0, w_pt, h_pt);
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        NSWindow* window = [[NSWindow alloc] initWithContentRect:frame
                                                       styleMask:style
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        if (!window) return -2;

        window.title = title ? [NSString stringWithUTF8String:title] : @"Malphas Engine";
        window.acceptsMouseMovedEvents = YES;
        [window center];

        CAMetalLayer* layer = [CAMetalLayer layer];
        layer.contentsScale = window.backingScaleFactor;
        NSView* view = window.contentView;
        view.wantsLayer = YES;
        view.layer = layer;

        MalphasWindowDelegate* del = [[MalphasWindowDelegate alloc] init];
        del.owner = out_win;
        window.delegate = del;

        NSRect backing = [view convertRectToBacking:view.bounds];
        out_win->dpi_scale   = (float)window.backingScaleFactor;
        out_win->width       = backing.size.width > 1.0 ? (uint32_t)backing.size.width : (uint32_t)w_pt;
        out_win->height      = backing.size.height > 1.0 ? (uint32_t)backing.size.height : (uint32_t)h_pt;
        layer.drawableSize   = CGSizeMake((CGFloat)out_win->width, (CGFloat)out_win->height);

        out_win->ns_window   = (__bridge_retained void*)window;
        out_win->ns_delegate = (__bridge_retained void*)del;
        out_win->metal_layer = (__bridge_retained void*)layer;

        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        [NSApp finishLaunching];
    }
    return 0;
}

uint32_t malphas_macos_drain_events(
    MalphasMacosWindow* win,
    MalphasInputEvent*  out_events,
    uint32_t            max_events,
    uint32_t*           out_resized,
    uint32_t*           out_closed,
    int32_t             wait_idle
) {
    uint32_t count = 0u;
    if (!win || !win->ns_window) return 0u;
    @autoreleasepool {
        NSWindow* w = (__bridge NSWindow*)win->ns_window;
        NSDate* first_until = wait_idle ? [NSDate distantFuture] : [NSDate distantPast];
        for (;;) {
            NSEvent* ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                             untilDate:first_until
                                                inMode:NSDefaultRunLoopMode
                                               dequeue:YES];
            first_until = [NSDate distantPast];
            if (!ev) break;

            win->key_modifiers = macos_mod_bits(ev.modifierFlags);
            const NSEventType et = ev.type;
            if (et == NSEventTypeMouseMoved || et == NSEventTypeLeftMouseDragged ||
                et == NSEventTypeRightMouseDragged || et == NSEventTypeOtherMouseDragged) {
                macos_update_mouse(win, w, ev);
                if (out_events && count < max_events) {
                    out_events[count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_MOV, 0u, win->mouse_x, win->mouse_y };
                }
            } else if (et == NSEventTypeLeftMouseDown || et == NSEventTypeLeftMouseUp ||
                       et == NSEventTypeRightMouseDown || et == NSEventTypeRightMouseUp ||
                       et == NSEventTypeOtherMouseDown || et == NSEventTypeOtherMouseUp) {
                macos_update_mouse(win, w, ev);
                uint32_t btn = (et == NSEventTypeLeftMouseDown || et == NSEventTypeLeftMouseUp) ? MALPHAS_MOUSE_LEFT :
                               ((et == NSEventTypeRightMouseDown || et == NSEventTypeRightMouseUp) ? MALPHAS_MOUSE_RIGHT : MALPHAS_MOUSE_MIDDLE);
                const int is_up = (et == NSEventTypeLeftMouseUp || et == NSEventTypeRightMouseUp || et == NSEventTypeOtherMouseUp);
                if (out_events && count < max_events) {
                    out_events[count++] = (MalphasInputEvent){
                        MALPHAS_EVENT_POINTER_BTN, is_up ? (btn | MALPHAS_MOUSE_RELEASE_BIT) : btn, win->mouse_x, win->mouse_y
                    };
                }
            } else if (et == NSEventTypeScrollWheel) {
                if (out_events && count < max_events) {
                    out_events[count++] = (MalphasInputEvent){
                        MALPHAS_EVENT_POINTER_SCROLL, 0u, (float)ev.scrollingDeltaX * 0.25f, (float)ev.scrollingDeltaY * 0.25f
                    };
                }
            } else if (et == NSEventTypeKeyDown || et == NSEventTypeKeyUp) {
                const uint32_t mk = macos_keycode_to_malphas(ev.keyCode, ev.charactersIgnoringModifiers);
                if (mk != MALPHAS_KEY_NONE && out_events && count < max_events) {
                    out_events[count++] = (MalphasInputEvent){
                        et == NSEventTypeKeyDown ? MALPHAS_EVENT_KEY : MALPHAS_EVENT_KEY_UP,
                        mk, win->mouse_x, win->mouse_y
                    };
                }
                if (et == NSEventTypeKeyDown && (win->key_modifiers & (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT)) == 0u) {
                    NSString* s = ev.characters;
                    if (s && s.length > 0 && out_events && count < max_events) {
                        unichar ch = [s characterAtIndex:0];
                        if (ch >= 32 && ch <= 126) {
                            out_events[count++] = (MalphasInputEvent){
                                MALPHAS_EVENT_TEXT_CHAR, (uint32_t)ch, win->mouse_x, win->mouse_y
                            };
                        }
                    }
                }
            }
            [NSApp sendEvent:ev];
        }
        [NSApp updateWindows];
    }
    if (out_resized) { *out_resized = win->resized; win->resized = 0u; }
    if (out_closed)  { *out_closed  = win->closed; }
    return count;
}

void malphas_macos_set_cursor(MalphasMacosWindow* win, uint32_t cursor_shape) {
    if (!win || win->cursor_shape == cursor_shape) return;
    win->cursor_shape = cursor_shape;
    @autoreleasepool {
        NSCursor* cur = [NSCursor arrowCursor];
        switch (cursor_shape) {
            case MALPHAS_CURSOR_POINTER:   cur = [NSCursor pointingHandCursor]; break;
            case MALPHAS_CURSOR_TEXT:      cur = [NSCursor IBeamCursor];        break;
            case MALPHAS_CURSOR_RESIZE_EW: cur = [NSCursor resizeLeftRightCursor]; break;
            case MALPHAS_CURSOR_RESIZE_NS: cur = [NSCursor resizeUpDownCursor]; break;
            case MALPHAS_CURSOR_GRAB:      cur = [NSCursor openHandCursor];     break;
            case MALPHAS_CURSOR_GRABBING:  cur = [NSCursor closedHandCursor];   break;
            case MALPHAS_CURSOR_CROSSHAIR: cur = [NSCursor crosshairCursor];    break;
            default: break;
        }
        [cur set];
    }
}

void malphas_macos_close(MalphasMacosWindow* win) {
    if (!win) return;
    @autoreleasepool {
        if (win->ns_window) {
            NSWindow* w = (__bridge_transfer NSWindow*)win->ns_window;
            w.delegate = nil;
            [w close];
            win->ns_window = NULL;
        }
        if (win->ns_delegate) {
            (void)(__bridge_transfer MalphasWindowDelegate*)win->ns_delegate;
            win->ns_delegate = NULL;
        }
        if (win->metal_layer) {
            (void)(__bridge_transfer CAMetalLayer*)win->metal_layer;
            win->metal_layer = NULL;
        }
    }
}

static double macos_monotonic_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

int32_t malphas_macos_run_workbench(const MalphasMacosRunDesc* d) {
    if (!d || !d->host || !d->vk_rt || !d->vk_caps || !d->frame || !d->tick_fn) return -1;
    if (d->pak_path && d->pak_path[0] != '\0') (void)setenv("MALPHAS_PAK", d->pak_path, 1);

    MalphasMacosWindow win;
    memset(&win, 0, sizeof(win));
    void* vk_renderer = NULL;
    int use_headless = 0, have_window = 0;
    uint32_t max_frames = d->max_frames;

    if (d->headless_ren && d->vk_rc == 0) {
        if (malphas_vk_renderer_create_headless(
                d->vk_rt, d->vk_caps, d->req_w, d->req_h, d->shader_dir, &vk_renderer) == 0) {
            use_headless = 1; have_window = 1;
            if (max_frames == 0u) max_frames = 3u;
        }
    }
    if (!have_window && d->vk_rc == 0 && d->vk_rt->has_metal_surface != 0u) {
        if (malphas_macos_open(&win, d->req_w, d->req_h, "Malphas Engine — macOS (MoltenVK)") == 0) {
            if (malphas_vk_renderer_create_metal(
                    d->vk_rt, d->vk_caps, win.metal_layer, win.width, win.height, d->shader_dir, &vk_renderer) == 0) {
                have_window = 1;
            } else {
                malphas_macos_close(&win);
            }
        }
    }
    if (!have_window || !vk_renderer) return -2;

    if (d->swarm_n > 0u) (void)malphas_vk_renderer_set_swarm(vk_renderer, d->swarm_n, d->swarm_mode);
    if (d->bench) {
        malphas_vk_renderer_set_env(vk_renderer, d->bench->outdoor_sky, d->bench->sun_override ? d->bench->sun_dir : NULL);
    }

    MalphasBenchStats stats;
    malphas_bench_stats_init(&stats, d->bench ? d->bench->bench_frames : 0u);
    MalphasInputEvent events[64];
    uint32_t win_w = use_headless ? d->req_w : win.width;
    uint32_t win_h = use_headless ? d->req_h : win.height;
    double t_prev = macos_monotonic_sec();
    uint32_t rendered = 0u;
    int running = 1;

    while (running) {
        uint32_t need_resize = 0u, closed = 0u, ev_count = 0u;
        if (!use_headless) {
            const int idle = (d->frame->request_idle_wait != 0u && d->frame->pick_drain_frames == 0u && max_frames == 0u);
            ev_count = malphas_macos_drain_events(&win, events, 64u, &need_resize, &closed, idle);
            if (closed) { running = 0; break; }
            win_w = win.width; win_h = win.height;
            d->frame->dpi_scale     = win.dpi_scale > 0.5f ? win.dpi_scale : 1.0f;
            d->frame->mouse_x       = win.mouse_x;
            d->frame->mouse_y       = win.mouse_y;
            d->frame->key_modifiers = win.key_modifiers;
            if (need_resize) (void)malphas_vk_renderer_resize(vk_renderer, win_w, win_h);
        }
        const double t_now = macos_monotonic_sec();
        const double wall_us = (t_now - t_prev) * 1e6;
        t_prev = t_now;

        d->frame->dt_seconds       = (float)(wall_us * 1e-6);
        d->frame->time_seconds    += d->frame->dt_seconds;
        d->frame->fb_width         = win_w;
        d->frame->fb_height        = win_h;
        d->frame->input_count      = ev_count;
        d->frame->input_events_ptr = (uint64_t)(uintptr_t)events;
        d->frame->io_table_ptr     = (uint64_t)(uintptr_t)d->io_table;

        (void)malphas_vk_renderer_begin_frame(vk_renderer, d->frame->frame_index, d->vk_caps);
        if (d->bench && d->bench->bench_frames > 0u && rendered > 1u) {
            malphas_bench_stats_record(&stats, d->bench->warmup_frames,
                                       malphas_vk_renderer_last_gpu_us(vk_renderer), wall_us);
        }
        d->frame->ui_primitives_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_ui_buffer_ptr(vk_renderer, d->frame->frame_index);
        d->frame->light_guides_ptr      = (uint64_t)(uintptr_t)malphas_vk_renderer_guides_readback_ptr(vk_renderer, d->frame->frame_index);
        d->frame->upload_ring_ptr       = (uint64_t)(uintptr_t)malphas_vk_renderer_upload_ring_ptr(vk_renderer, d->frame->frame_index);
        d->frame->camera_gpu_ptr        = (uint64_t)(uintptr_t)malphas_vk_renderer_camera_buffer_ptr(vk_renderer, d->frame->frame_index);
        d->frame->gpu_telemetry_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_telemetry_ptr(vk_renderer);
        d->frame->upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(vk_renderer);
        d->frame->ui_primitive_capacity = malphas_vk_renderer_ui_capacity(vk_renderer);

        d->tick_fn(d->host);
        if (!use_headless) malphas_macos_set_cursor(&win, d->frame->cursor_shape);
        if (d->bench && d->bench->hide_ui) {
            d->frame->ui_primitive_count = 0u;
            d->frame->vp_x = 0u; d->frame->vp_y = 0u; d->frame->vp_w = win_w; d->frame->vp_h = win_h;
        }
        if (d->bench && d->bench->cam_override != 0u && d->frame->camera_gpu_ptr != 0ULL) {
            malphas_bench_write_camera(d->bench, win_w, win_h, (void*)(uintptr_t)d->frame->camera_gpu_ptr);
        }
        if (d->frame->ui_atlas_dirty != 0u && d->frame->ui_atlas_rgba_ptr != 0ULL) {
            uint32_t aw = d->frame->ui_atlas_dirty & 0xFFFFu;
            uint32_t ah = (d->frame->ui_atlas_dirty >> 16u) & 0xFFFFu;
            if (aw == 0u) aw = 512u;
            if (ah == 0u) ah = 512u;
            if (malphas_vk_renderer_upload_ui_atlas(
                    vk_renderer, (const void*)(uintptr_t)d->frame->ui_atlas_rgba_ptr, aw, ah) == 0) {
                d->frame->ui_atlas_dirty = 0u;
            }
        }
        const uint32_t show_guides = (d->frame->frame_flags & MALPHAS_FRAME_FLAG_SHOW_GUIDES) != 0u ? 1u : 0u;
        const char* cap = (max_frames > 0u && rendered + 1u == max_frames) ? d->screenshot_ppm : NULL;
        (void)malphas_vk_renderer_draw_frame(
            vk_renderer, d->frame, d->vk_caps, d->frame->selected_entity_id, show_guides,
            d->frame->vp_x, d->frame->vp_y, d->frame->vp_w, d->frame->vp_h, cap
        );
        rendered++;
        if (d->frame->pick_drain_frames > 0u) d->frame->pick_drain_frames--;
        d->frame->frame_index += 1ULL;
        if (max_frames > 0u && rendered >= max_frames) break;
    }

    if (d->bench && d->bench->bench_frames > 0u) {
        malphas_bench_stats_print(&stats, d->bench, win_w, win_h);
    }
    malphas_bench_stats_destroy(&stats);
    malphas_vk_renderer_destroy(vk_renderer);
    if (!use_headless) malphas_macos_close(&win);
    return 0;
}

#else

typedef int malphas_pal_macos_win_nonempty_tu;

#endif /* __APPLE__ */
