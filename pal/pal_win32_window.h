#ifndef PAL_WIN32_WINDOW_H
#define PAL_WIN32_WINDOW_H

/* Pointer capture and fullscreen of the Win32 window, with the rules of the Stolas backends of the other desktops. */
#include <windows.h>
#include "malphas_abi.h"
#include "pal_win32_core.h"
#include "stolas_pointer.h"

typedef struct Win32Window {
    HWND            hwnd; /* NULL in a headless host */
    int             captured;
    uint32_t        cursor_shape;
    Win32RawMouse   mouse;
    WINDOWPLACEMENT windowed; /* Where leaving fullscreen puts the window back */
} Win32Window;

static inline void win32_show_cursor(const Win32Window* w) {
    LPCSTR idc = IDC_ARROW;
    switch (w->cursor_shape) {
        case MALPHAS_CURSOR_POINTER:   idc = IDC_HAND;    break;
        case MALPHAS_CURSOR_TEXT:      idc = IDC_IBEAM;   break;
        case MALPHAS_CURSOR_RESIZE_EW: idc = IDC_SIZEWE;  break;
        case MALPHAS_CURSOR_RESIZE_NS: idc = IDC_SIZENS;  break;
        case MALPHAS_CURSOR_GRAB:
        case MALPHAS_CURSOR_GRABBING:  idc = IDC_SIZEALL; break;
        case MALPHAS_CURSOR_CROSSHAIR: idc = IDC_CROSS;   break;
        default: break;
    }
    SetCursor(w->captured ? NULL : LoadCursorA(NULL, idc));
}

/* Hides the pointer and holds it on its pixel, while raw input still reports the motion. Without the focus it does nothing,
 * and hosts can call it every frame. */
static inline void win32_set_pointer_capture(Win32Window* w, int captured) {
    if (captured == w->captured || (captured && GetFocus() != w->hwnd)) return;
    const RAWINPUTDEVICE mouse = { 1 /* generic desktop */, 2 /* mouse */, captured ? 0u : RIDEV_REMOVE, captured ? w->hwnd : NULL };
    if (!RegisterRawInputDevices(&mouse, 1, sizeof(mouse)) && captured) return;
    w->captured = captured;
    win32_show_cursor(w);
    if (!captured) {
        ClipCursor(NULL);
        return;
    }
    RECT  area;
    POINT at;
    GetClientRect(w->hwnd, &area);
    MapWindowPoints(w->hwnd, NULL, (POINT*)&area, 2);
    GetCursorPos(&at);
    if (!PtInRect(&area, at)) { /* A click goes to the window under the pointer */
        at.x = (area.left + area.right) / 2;
        at.y = (area.top + area.bottom) / 2;
    }
    const RECT pixel = { at.x, at.y, at.x + 1, at.y + 1 };
    ClipCursor(&pixel);
    w->mouse.has_position = 0;
}

/* Adds the motion of a WM_INPUT message to the events of the frame, and returns the new count. */
static inline uint32_t win32_push_raw_motion(Win32Window* w, LPARAM input, MalphasInputEvent* events, uint32_t count, uint32_t capacity) {
    RAWINPUT raw;
    UINT     size = sizeof(raw);
    if (!w->captured || GetRawInputData((HRAWINPUT)input, RID_INPUT, &raw, &size, sizeof(RAWINPUTHEADER)) == (UINT)-1 ||
        raw.header.dwType != RIM_TYPEMOUSE) {
        return count;
    }
    const RAWMOUSE* m   = &raw.data.mouse;
    const int       all = (m->usFlags & MOUSE_VIRTUAL_DESKTOP) != 0; /* Of a position: over every screen, not the first */
    float delta[2];
    win32_raw_motion(
        &w->mouse, (m->usFlags & MOUSE_MOVE_ABSOLUTE) != 0, m->lLastX, m->lLastY,
        GetSystemMetrics(all ? SM_CXVIRTUALSCREEN : SM_CXSCREEN), GetSystemMetrics(all ? SM_CYVIRTUALSCREEN : SM_CYSCREEN), delta
    );
    return stolas_push_delta(events, count, capacity, delta[0], delta[1]);
}

/* Covers the screen that has most of the window, or puts the window back. */
static inline void win32_toggle_fullscreen(Win32Window* w) {
    const LONG_PTR style = GetWindowLongPtrA(w->hwnd, GWL_STYLE);
    if ((style & WS_OVERLAPPEDWINDOW) == 0) {
        SetWindowLongPtrA(w->hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW);
        SetWindowPlacement(w->hwnd, &w->windowed);
        SetWindowPos(w->hwnd, NULL, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
        return;
    }
    MONITORINFO screen;
    screen.cbSize      = sizeof(screen);
    w->windowed.length = sizeof(w->windowed);
    if (!GetWindowPlacement(w->hwnd, &w->windowed) ||
        !GetMonitorInfoA(MonitorFromWindow(w->hwnd, MONITOR_DEFAULTTONEAREST), &screen)) {
        return;
    }
    const RECT* r = &screen.rcMonitor;
    SetWindowLongPtrA(w->hwnd, GWL_STYLE, style & ~(LONG_PTR)WS_OVERLAPPEDWINDOW);
    SetWindowPos(w->hwnd, HWND_TOP, r->left, r->top, r->right - r->left, r->bottom - r->top, SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
}

/* Does what the core asked for in the last tick. */
static inline void win32_apply_window_requests(Win32Window* w, MalphasFrameState* frame) {
    const int toggle = (frame->frame_flags & MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN) != 0u;
    frame->frame_flags &= ~MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN;
    w->cursor_shape = frame->cursor_shape;
    if (!w->hwnd) return;
    if (toggle) {
        win32_set_pointer_capture(w, 0); /* The pixel that holds the pointer may end up outside of the window */
        win32_toggle_fullscreen(w);
    }
    win32_set_pointer_capture(w, (frame->frame_flags & MALPHAS_FRAME_FLAG_POINTER_CAPTURE) != 0u);
}

#endif /* PAL_WIN32_WINDOW_H */
