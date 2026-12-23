#if defined(_WIN32)

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "malphas_abi.h"
#include "pal_ai.h"
#include "pal_audio.h"
#include "pal_file.h"
#include "pal_bench.h"
#include "pal_asset_reload.h"
#include "pal_win32_core.h"
#include "pal_win32_project.h"
#include "vk_bootstrap.h"

#ifndef WM_MOUSEHWHEEL
  #define WM_MOUSEHWHEEL 0x020Eu
#endif
#ifndef WM_DPICHANGED
  #define WM_DPICHANGED 0x02E0u
#endif

typedef UINT (WINAPI *PFN_GetDpiForWindow)(HWND);
typedef BOOL (WINAPI *PFN_SetDpiAwareness)(HANDLE);

/* =========================================================================
 * Host Callbacks & Win32 Binary File I/O Table
 * ========================================================================= */
#define WIN32_MAX_REGISTERED_SCHEMAS 32u

static MalphasComponentSchema g_win32_schemas[WIN32_MAX_REGISTERED_SCHEMAS];
static uint32_t g_win32_schema_count = 0u;
static int32_t  g_win32_schema_validating_reload = 0;

static void* host_alloc_pages(uint64_t size_bytes, uint32_t align_bytes) {
    (void)align_bytes;
    return VirtualAlloc(NULL, (SIZE_T)size_bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
}

static void host_free_pages(void* ptr, uint64_t size_bytes) {
    (void)size_bytes;
    if (ptr) VirtualFree(ptr, 0, MEM_RELEASE);
}

static void host_dispatch_jobs(void* job_fn_ptr, void* job_ctx, uint32_t item_count, uint32_t grain_size) {
    if (!job_fn_ptr || item_count == 0u) return;
    MalphasJobFn fn = NULL;
    memcpy(&fn, &job_fn_ptr, sizeof(fn));
    const uint32_t step = grain_size == 0u ? item_count : grain_size;
    for (uint32_t i = 0u; i < item_count; i += step) {
        const uint32_t end = (i + step < item_count) ? (i + step) : item_count;
        fn(job_ctx, i, end, 0u);
    }
}

static int32_t host_register_schema(const void* schema_ptr, uint32_t count) {
    if (!schema_ptr || count == 0u || count > WIN32_MAX_REGISTERED_SCHEMAS) return -1;
    const MalphasComponentSchema* incoming = (const MalphasComponentSchema*)schema_ptr;
    for (uint32_t i = 0u; i < count; ++i) {
        if (incoming[i].schema_hash == 0ULL || incoming[i].element_size == 0u) return -1;
    }
    if (g_win32_schema_validating_reload && g_win32_schema_count > 0u) {
        if (count != g_win32_schema_count) return -2;
        for (uint32_t i = 0u; i < count; ++i) {
            if (incoming[i].schema_hash != g_win32_schemas[i].schema_hash ||
                incoming[i].element_size != g_win32_schemas[i].element_size ||
                incoming[i].alignment != g_win32_schemas[i].alignment) {
                return -2;
            }
        }
        return (int32_t)count;
    }
    memcpy(g_win32_schemas, incoming, (size_t)count * sizeof(MalphasComponentSchema));
    g_win32_schema_count = count;
    return (int32_t)count;
}

static void host_log_msg(uint32_t level, const char* utf8_ptr, uint32_t byte_len) {
    (void)level;
    if (utf8_ptr && byte_len > 0u) {
        fwrite(utf8_ptr, 1u, (size_t)byte_len, stdout);
        fputc('\n', stdout);
    }
}

static int32_t host_read_file(const char* path, void* out_buf, uint64_t max_bytes, uint64_t* out_size) {
    if (!path || path[0] == '\0' || !out_size) return -1;
    *out_size = 0ULL;
    HANDLE h = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return -1;
    LARGE_INTEGER li;
    if (!GetFileSizeEx(h, &li) || li.QuadPart < 0) {
        CloseHandle(h);
        return -1;
    }
    const uint64_t fsz = (uint64_t)li.QuadPart;
    *out_size = fsz;
    if (!out_buf) {
        CloseHandle(h);
        return 0;
    }
    if (fsz > max_bytes) {
        CloseHandle(h);
        return -2;
    }
    uint8_t* dst = (uint8_t*)out_buf;
    uint64_t off = 0ULL;
    while (off < fsz) {
        const DWORD chunk = (fsz - off > 0x40000000ULL) ? 0x40000000u : (DWORD)(fsz - off);
        DWORD got = 0u;
        if (!ReadFile(h, dst + off, chunk, &got, NULL)) {
            CloseHandle(h);
            return -3;
        }
        if (got == 0u) break;
        off += (uint64_t)got;
    }
    CloseHandle(h);
    *out_size = off;
    return (off == fsz) ? 0 : -4;
}

/* Win32 Core & Project Systems DLL loader ops; ctx is the staged file stem so
 * core and systems generations never overwrite each other's live DLL. */
static char g_win32_core_stem[]    = "malphas_core";
static char g_win32_systems_stem[] = "malphas_systems";

static int32_t win32_stat_module_file(void* ctx, const char* path, uint64_t* out_mtime, uint64_t* out_size) {
    (void)ctx;
    WIN32_FILE_ATTRIBUTE_DATA attr;
    if (!GetFileAttributesExA(path, GetFileExInfoStandard, &attr)) return -1;
    if ((attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0u) return -1;
    *out_mtime = ((uint64_t)attr.ftLastWriteTime.dwHighDateTime << 32u) |
                 (uint64_t)attr.ftLastWriteTime.dwLowDateTime;
    *out_size  = ((uint64_t)attr.nFileSizeHigh << 32u) | (uint64_t)attr.nFileSizeLow;
    return 0;
}

static int32_t win32_stage_and_load_module(
    void* ctx, const char* src_path, uint32_t gen, void** out_handle,
    char* out_staged, uint32_t staged_cap
) {
    const char* stem = (const char*)ctx;
    *out_handle = NULL;
    if (!out_staged || staged_cap < 32u) return -2;
    out_staged[0] = '\0';

    char tmp_dir[MAX_PATH];
    const DWORD n = GetTempPathA((DWORD)sizeof(tmp_dir), tmp_dir);
    const unsigned long pid = (unsigned long)GetCurrentProcessId();
    int written = 0;
    if (n > 0u && n < (DWORD)(sizeof(tmp_dir) - 64u)) {
        written = snprintf(out_staged, (size_t)staged_cap, "%s%s_%lu_%u.dll", tmp_dir, stem, pid, gen);
    } else {
        written = snprintf(out_staged, (size_t)staged_cap, "%s_%lu_%u.live.dll", stem, pid, gen);
    }
    if (written <= 0 || (uint32_t)written >= staged_cap) {
        out_staged[0] = '\0';
        return -2;
    }
    if (!CopyFileA(src_path, out_staged, FALSE)) {
        out_staged[0] = '\0';
        return -2;
    }
    HMODULE m = LoadLibraryA(out_staged);
    if (!m) {
        DeleteFileA(out_staged);
        out_staged[0] = '\0';
        return -2;
    }
    *out_handle = (void*)m;
    return 0;
}

static void* win32_resolve_module_sym(void* ctx, void* handle, const char* sym_name) {
    (void)ctx;
    FARPROC sym = GetProcAddress((HMODULE)handle, sym_name);
    void* ptr = NULL;
    memcpy(&ptr, &sym, sizeof(ptr));
    return ptr;
}

static void win32_unload_module(void* ctx, void* handle, const char* staged_path) {
    (void)ctx;
    if (handle) FreeLibrary((HMODULE)handle);
    if (staged_path && staged_path[0] != '\0') DeleteFileA(staged_path);
}

static void win32_set_schema_validating(void* ctx, int32_t validating) {
    (void)ctx;
    g_win32_schema_validating_reload = validating;
}

static const Win32CoreOps g_win32_core_ops = {
    win32_stat_module_file,
    win32_stage_and_load_module,
    win32_resolve_module_sym,
    win32_unload_module,
    win32_set_schema_validating
};

/* =========================================================================
 * Win32 Input Normalization & Dynamic DPI Query
 * ========================================================================= */
#define WIN32_EVENT_CAP 64u

typedef struct Win32InputState {
    int               running;
    int               close_requested;
    float             mouse_x;
    float             mouse_y;
    float             dpi_scale;
    uint32_t          mod_bits;
    uint32_t          buttons;       /* Held buttons, 1 << MALPHAS_MOUSE_* */
    uint32_t          cursor_shape;
    uint32_t          ev_count;
    MalphasInputEvent events[WIN32_EVENT_CAP];
} Win32InputState;

static Win32InputState g_win32;

static uint32_t win32_query_mods(void) {
    uint32_t m = 0u;
    if ((GetKeyState(VK_SHIFT)   & 0x8000) != 0) m |= MALPHAS_MOD_SHIFT;
    if ((GetKeyState(VK_CONTROL) & 0x8000) != 0) m |= MALPHAS_MOD_CTRL;
    if ((GetKeyState(VK_MENU)    & 0x8000) != 0) m |= MALPHAS_MOD_ALT;
    return m;
}

static uint32_t win32_vk_to_key(WPARAM wp) {
    if (wp >= (WPARAM)'A' && wp <= (WPARAM)'Z') return (uint32_t)wp;
    if (wp >= (WPARAM)'0' && wp <= (WPARAM)'9') return (uint32_t)wp;
    if (wp >= VK_NUMPAD0 && wp <= VK_NUMPAD9) return (uint32_t)'0' + (uint32_t)(wp - VK_NUMPAD0);
    switch (wp) {
        case VK_ESCAPE: return MALPHAS_KEY_ESC;
        case VK_RETURN: return MALPHAS_KEY_ENTER;
        case VK_BACK:   return MALPHAS_KEY_BACKSPACE;
        case VK_DELETE: return MALPHAS_KEY_DELETE;
        case VK_TAB:    return MALPHAS_KEY_TAB;
        case VK_SPACE:  return MALPHAS_KEY_SPACE;
        case VK_LEFT:   return MALPHAS_KEY_LEFT;
        case VK_RIGHT:  return MALPHAS_KEY_RIGHT;
        case VK_UP:     return MALPHAS_KEY_UP;
        case VK_DOWN:   return MALPHAS_KEY_DOWN;
        case VK_HOME:   return MALPHAS_KEY_HOME;
        case VK_END:    return MALPHAS_KEY_END;
        case VK_F1:     return MALPHAS_KEY_F1;
        case VK_F11:    return MALPHAS_KEY_F11;
        case VK_F12:    return MALPHAS_KEY_F12;
        case VK_OEM_3:  return (uint32_t)'`';
        default:        return MALPHAS_KEY_NONE;
    }
}

static void win32_push_ev(uint32_t kind, uint32_t code, float x, float y) {
    if (g_win32.ev_count < WIN32_EVENT_CAP) {
        g_win32.events[g_win32.ev_count++] = (MalphasInputEvent){ kind, code, x, y };
    }
}

static float win32_query_dpi_scale(HWND hwnd) {
    HMODULE u32 = GetModuleHandleA("user32.dll");
    if (u32) {
        FARPROC sym = GetProcAddress(u32, "GetDpiForWindow");
        PFN_GetDpiForWindow fn_dpi = NULL;
        memcpy(&fn_dpi, &sym, sizeof(fn_dpi));
        if (fn_dpi) {
            const UINT dpi = fn_dpi(hwnd);
            if (dpi >= 48u && dpi <= 480u) return (float)dpi / 96.0f;
        }
    }
    return 1.0f;
}

/* Without this Windows reports 96 DPI and stretches the window. Windows 10 1703 and later. */
static void win32_enable_dpi_awareness(void) {
    FARPROC sym = GetProcAddress(GetModuleHandleA("user32.dll"), "SetProcessDpiAwarenessContext");
    PFN_SetDpiAwareness fn = NULL;
    memcpy(&fn, &sym, sizeof(fn));
    if (fn) (void)fn((HANDLE)(intptr_t)-4); /* DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 */
}

static LRESULT CALLBACK malphas_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CLOSE: /* The core decides: it may prompt to save before it approves. */
            g_win32.close_requested = 1;
            return 0;
        case WM_DESTROY:
            g_win32.running = 0;
            PostQuitMessage(0);
            return 0;

        case WM_SIZE: {
            const uintptr_t ulp = (uintptr_t)lp;
            const float w = (float)(uint16_t)(ulp & 0xFFFFu);
            const float h = (float)(uint16_t)((ulp >> 16u) & 0xFFFFu);
            if (w > 0.0f && h > 0.0f) win32_push_ev(MALPHAS_EVENT_RESIZE, 0u, w, h);
            return 0;
        }

        case WM_DPICHANGED: {
            const uint32_t dpi = (uint32_t)((uintptr_t)wp & 0xFFFFu);
            if (dpi >= 48u && dpi <= 480u) g_win32.dpi_scale = (float)dpi / 96.0f;
            const RECT* r = (const RECT*)lp;
            SetWindowPos(hwnd, NULL, r->left, r->top, r->right - r->left, r->bottom - r->top, SWP_NOZORDER | SWP_NOACTIVATE);
            return 0;
        }

        case WM_MOUSEMOVE: {
            const uintptr_t ulp = (uintptr_t)lp;
            g_win32.mouse_x = (float)(int16_t)(uint16_t)(ulp & 0xFFFFu);
            g_win32.mouse_y = (float)(int16_t)(uint16_t)((ulp >> 16u) & 0xFFFFu);
            g_win32.mod_bits = win32_query_mods();
            win32_push_ev(MALPHAS_EVENT_POINTER_MOV, 0u, g_win32.mouse_x, g_win32.mouse_y);
            return 0;
        }

        case WM_LBUTTONDOWN:
        case WM_MBUTTONDOWN:
        case WM_RBUTTONDOWN:
        case WM_LBUTTONUP:
        case WM_MBUTTONUP:
        case WM_RBUTTONUP: {
            const uintptr_t ulp = (uintptr_t)lp;
            g_win32.mouse_x = (float)(int16_t)(uint16_t)(ulp & 0xFFFFu);
            g_win32.mouse_y = (float)(int16_t)(uint16_t)((ulp >> 16u) & 0xFFFFu);
            g_win32.mod_bits = win32_query_mods();
            uint32_t btn = (msg == WM_LBUTTONDOWN || msg == WM_LBUTTONUP) ? MALPHAS_MOUSE_LEFT :
                           ((msg == WM_MBUTTONDOWN || msg == WM_MBUTTONUP) ? MALPHAS_MOUSE_MIDDLE : MALPHAS_MOUSE_RIGHT);
            const uint32_t is_up = (msg == WM_LBUTTONUP || msg == WM_MBUTTONUP || msg == WM_RBUTTONUP) ? 1u : 0u;
            win32_push_ev(MALPHAS_EVENT_POINTER_BTN, is_up ? (btn | MALPHAS_MOUSE_RELEASE_BIT) : btn,
                          g_win32.mouse_x, g_win32.mouse_y);
            /* A drag keeps its release when it ends outside the window. */
            g_win32.buttons = is_up ? (g_win32.buttons & ~(1u << btn)) : (g_win32.buttons | (1u << btn));
            if (!is_up) SetCapture(hwnd);
            else if (g_win32.buttons == 0u) ReleaseCapture();
            return 0;
        }

        case WM_CAPTURECHANGED:
            for (uint32_t b = MALPHAS_MOUSE_LEFT; b <= MALPHAS_MOUSE_RIGHT; ++b)
                if ((g_win32.buttons & (1u << b)) != 0u)
                    win32_push_ev(MALPHAS_EVENT_POINTER_BTN, b | MALPHAS_MOUSE_RELEASE_BIT, g_win32.mouse_x, g_win32.mouse_y);
            g_win32.buttons = 0u;
            return 0;

        case WM_KILLFOCUS:
            g_win32.mod_bits = 0u;
            win32_push_ev(MALPHAS_EVENT_FOCUS_LOST, 0u, g_win32.mouse_x, g_win32.mouse_y);
            return 0;

        case WM_MOUSEWHEEL: {
            const float dy = (float)(int16_t)(uint16_t)(((uintptr_t)wp >> 16u) & 0xFFFFu) / 120.0f;
            win32_push_ev(MALPHAS_EVENT_POINTER_SCROLL, 0u, 0.0f, dy);
            return 0;
        }

        case WM_MOUSEHWHEEL: {
            const float dx = (float)(int16_t)(uint16_t)(((uintptr_t)wp >> 16u) & 0xFFFFu) / 120.0f;
            win32_push_ev(MALPHAS_EVENT_POINTER_SCROLL, 0u, dx, 0.0f);
            return 0;
        }

        case WM_KEYDOWN:
        case WM_SYSKEYDOWN: {
            g_win32.mod_bits = win32_query_mods();
            const uint32_t mk = win32_vk_to_key(wp);
            if (mk != MALPHAS_KEY_NONE) {
                win32_push_ev(MALPHAS_EVENT_KEY, mk, g_win32.mouse_x, g_win32.mouse_y);
            }
            if (msg == WM_SYSKEYDOWN) break; /* Alt+F4, Alt+Space */
            return 0;
        }

        case WM_KEYUP:
        case WM_SYSKEYUP: {
            g_win32.mod_bits = win32_query_mods();
            const uint32_t mk = win32_vk_to_key(wp);
            if (mk != MALPHAS_KEY_NONE) {
                win32_push_ev(MALPHAS_EVENT_KEY_UP, mk, g_win32.mouse_x, g_win32.mouse_y);
            }
            if (msg == WM_SYSKEYUP) break;
            return 0;
        }

        case WM_SYSCOMMAND: /* Alt or F10 alone would stop the frame loop in a menu this window does not have. */
            if ((wp & 0xFFF0u) == SC_KEYMENU && lp != ' ') return 0;
            break;

        case WM_CHAR: {
            g_win32.mod_bits = win32_query_mods();
            const uint32_t chord = g_win32.mod_bits & (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT);
            /* AltGr reports Ctrl and Alt together. */
            if (wp >= 32u && wp <= 126u && (chord == 0u || chord == (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT))) {
                win32_push_ev(MALPHAS_EVENT_TEXT_CHAR, (uint32_t)wp, g_win32.mouse_x, g_win32.mouse_y);
            }
            return 0;
        }

        case WM_SETCURSOR: {
            if (((uintptr_t)lp & 0xFFFFu) == (uintptr_t)HTCLIENT) {
                LPCSTR idc = IDC_ARROW;
                switch (g_win32.cursor_shape) {
                    case MALPHAS_CURSOR_POINTER:   idc = IDC_HAND;    break;
                    case MALPHAS_CURSOR_TEXT:      idc = IDC_IBEAM;   break;
                    case MALPHAS_CURSOR_RESIZE_EW: idc = IDC_SIZEWE;  break;
                    case MALPHAS_CURSOR_RESIZE_NS: idc = IDC_SIZENS;  break;
                    case MALPHAS_CURSOR_GRAB:
                    case MALPHAS_CURSOR_GRABBING:  idc = IDC_SIZEALL; break;
                    case MALPHAS_CURSOR_CROSSHAIR: idc = IDC_CROSS;   break;
                    default: break;
                }
                SetCursor(LoadCursorA(NULL, idc));
                return TRUE;
            }
            break;
        }

        default:
            break;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* =========================================================================
 * Win32 Frame-Step Callbacks
 * ========================================================================= */
typedef struct Win32FrameContext {
    void*                     vk_renderer;
    MalphasVkCaps*            vk_caps;
    MalphasFrameState*        frame;
    const MalphasBenchConfig* bench;
    uint32_t                  cur_w;
    uint32_t                  cur_h;
} Win32FrameContext;

static int32_t win32_cb_begin_frame(void* ctx, uint64_t frame_index) {
    Win32FrameContext* f = (Win32FrameContext*)ctx;
    const int32_t rc = malphas_vk_renderer_begin_frame(f->vk_renderer, frame_index, f->vk_caps);
    if (rc < 0) return rc;
    f->frame->ui_primitives_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_ui_buffer_ptr(f->vk_renderer, frame_index);
    f->frame->light_guides_ptr      = (uint64_t)(uintptr_t)malphas_vk_renderer_guides_readback_ptr(f->vk_renderer, frame_index);
    f->frame->upload_ring_ptr       = (uint64_t)(uintptr_t)malphas_vk_renderer_upload_ring_ptr(f->vk_renderer, frame_index);
    f->frame->camera_gpu_ptr        = (uint64_t)(uintptr_t)malphas_vk_renderer_camera_buffer_ptr(f->vk_renderer, frame_index);
    f->frame->gpu_telemetry_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_telemetry_ptr(f->vk_renderer);
    f->frame->upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(f->vk_renderer);
    f->frame->ui_primitive_capacity = malphas_vk_renderer_ui_capacity(f->vk_renderer);
    return rc;
}

static double win32_cb_last_gpu_us(void* ctx) {
    Win32FrameContext* f = (Win32FrameContext*)ctx;
    return malphas_vk_renderer_last_gpu_us(f->vk_renderer);
}

static void win32_cb_after_tick(void* ctx) {
    Win32FrameContext* f = (Win32FrameContext*)ctx;
    g_win32.cursor_shape = f->frame->cursor_shape;
    if (f->bench->hide_ui) {
        f->frame->ui_primitive_count = 0u;
        f->frame->vp_x = 0u;
        f->frame->vp_y = 0u;
        f->frame->vp_w = f->cur_w;
        f->frame->vp_h = f->cur_h;
    }
    if (f->bench->cam_override != 0u && f->frame->camera_gpu_ptr != 0ULL) {
        const uint32_t cw = f->frame->vp_w ? f->frame->vp_w : f->cur_w;
        const uint32_t ch = f->frame->vp_h ? f->frame->vp_h : f->cur_h;
        malphas_bench_write_camera(f->bench, cw, ch, (void*)(uintptr_t)f->frame->camera_gpu_ptr);
        f->frame->frame_flags |= MALPHAS_FRAME_FLAG_CAMERA_WRITTEN;
    }
    if (f->vk_renderer && f->frame->ui_atlas_dirty != 0u && f->frame->ui_atlas_rgba_ptr != 0ULL) {
        uint32_t aw = f->frame->ui_atlas_dirty & 0xFFFFu;
        uint32_t ah = (f->frame->ui_atlas_dirty >> 16u) & 0xFFFFu;
        if (aw == 0u) aw = 512u;
        if (ah == 0u) ah = 512u;
        if (malphas_vk_renderer_upload_ui_atlas(
                f->vk_renderer, (const void*)(uintptr_t)f->frame->ui_atlas_rgba_ptr, aw, ah) == 0) {
            f->frame->ui_atlas_dirty = 0u;
        }
    }
}

static int32_t win32_cb_draw_frame(void* ctx, const char* capture_ppm_path) {
    Win32FrameContext* f = (Win32FrameContext*)ctx;
    const uint32_t show_guides = (f->frame->frame_flags & MALPHAS_FRAME_FLAG_SHOW_GUIDES) != 0u ? 1u : 0u;
    return malphas_vk_renderer_draw_frame(
        f->vk_renderer, f->frame, f->vk_caps, f->frame->selected_entity_id, show_guides,
        f->frame->vp_x, f->frame->vp_y, f->frame->vp_w, f->frame->vp_h, capture_ppm_path
    );
}

static const Win32FrameOps g_win32_frame_ops = {
    win32_cb_begin_frame,
    win32_cb_last_gpu_us,
    win32_cb_after_tick,
    win32_cb_draw_frame
};

int main(int argc, char** argv) {
    int headless = 0, check_player = 0, headless_ren = 0;
    const char* core_dll = "malphas_core.dll";
    const char* shader_dir = "build/shaders";
    const char* pak_path = NULL;
    const char* screenshot_ppm = NULL;
    const char* project_root = NULL;
    const char* systems_stage = NULL;
    const char* systems_lib = NULL;
    uint32_t req_w = 1440u, req_h = 900u;
    uint32_t max_frames = 0u;
    uint32_t swarm_n = 0u;
    uint32_t swarm_mode = 0u;
    MalphasBenchConfig bench;
    malphas_bench_config_init(&bench);
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--headless-check") == 0) headless = 1;
        else if (strcmp(argv[i], "--check-player") == 0) check_player = 1;
        else if (strcmp(argv[i], "--headless-render") == 0) headless_ren = 1;
        else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) req_w = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--height") == 0 && i + 1 < argc) req_h = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--core") == 0 && i + 1 < argc) core_dll = argv[++i];
        else if (strcmp(argv[i], "--shaders") == 0 && i + 1 < argc) shader_dir = argv[++i];
        else if (strcmp(argv[i], "--project") == 0 && i + 1 < argc) project_root = argv[++i];
        else if (strcmp(argv[i], "--systems-stage") == 0 && i + 1 < argc) systems_stage = argv[++i];
        else if (strcmp(argv[i], "--systems-lib") == 0 && i + 1 < argc) systems_lib = argv[++i];
        else if (strcmp(argv[i], "--pak") == 0 && i + 1 < argc) pak_path = argv[++i];
        else if (strcmp(argv[i], "--screenshot") == 0 && i + 1 < argc) screenshot_ppm = argv[++i];
        else if (strcmp(argv[i], "--max-frames") == 0 && i + 1 < argc) max_frames = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--swarm") == 0 && i + 1 < argc) swarm_n = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--swarm-mode") == 0 && i + 1 < argc) swarm_mode = (uint32_t)strtoul(argv[++i], NULL, 10);
        else {
            int32_t parsed = malphas_bench_parse_arg(&bench, argc, argv, &i);
            if (parsed < 0) {
                fprintf(stderr, "Invalid value for %s\n", argv[i]);
                return 2;
            }
            if (!parsed) core_dll = argv[i];
        }
    }
    max_frames = malphas_bench_frame_budget(&bench, max_frames);
    if (req_w < 320u) req_w = 1440u;
    if (req_h < 240u) req_h = 900u;

    MALPHAS_ALIGN(64) MalphasVkCaps      vk_caps;
    MALPHAS_ALIGN(64) MalphasFrameState  frame;
    MALPHAS_ALIGN(64) MalphasHostTable   host;
    MalphasHostIoTable io_table;
    MalphasVkRuntime   vk_rt;

    memset(&frame, 0, sizeof(frame));
    memset(&host, 0, sizeof(host));
    memset(&io_table, 0, sizeof(io_table));
    memset(&g_win32, 0, sizeof(g_win32));
    g_win32.running   = 1;
    g_win32.dpi_scale = 1.0f;

    io_table.read_file  = host_read_file;
    io_table.write_file = malphas_write_file;
    MalphasAudioHost* audio_host = pal_audio_attach(&io_table);
    frame.io_table_ptr  = (uint64_t)(uintptr_t)&io_table;
    frame.dpi_scale     = 1.0f;

    const int32_t vk_rc = malphas_vk_probe(&vk_rt, &vk_caps);

    host.abi_version     = MALPHAS_ABI_VERSION;
    host.platform_id     = MALPHAS_PLATFORM_WIN64;
    host.alloc_pages     = host_alloc_pages;
    host.free_pages      = host_free_pages;
    host.dispatch_jobs   = host_dispatch_jobs;
    host.register_schema = host_register_schema;
    host.log_msg         = host_log_msg;
    host.vk_caps         = &vk_caps;
    host.frame_state     = &frame;

    if (headless && !check_player) {
        printf("PAL=win64 ABI=%u VK_RC=%d GPU=\"%s\" TIER=%u SUBGROUP=%u WIN32_SURF=%u\n",
               host.abi_version, vk_rc,
               vk_rc == 0 ? vk_rt.device_name : "none",
               vk_caps.hw_ray_query, vk_caps.subgroup_size, vk_rt.has_win32_surface);
        pal_audio_detach(audio_host);
        malphas_vk_unload(&vk_rt);
        return 0;
    }

    if (pak_path && pak_path[0] != '\0') (void)_putenv_s("MALPHAS_PAK", pak_path);

    Win32CoreLib core;
    memset(&core, 0, sizeof(core));
    const int32_t load_rc = win32_core_load_initial(&core, core_dll, &host, &g_win32_core_ops, g_win32_core_stem);
    if (load_rc != 0) {
        fprintf(stderr, "error: failed to load or initialize core '%s' (rc=%d)\n", core_dll, load_rc);
        pal_audio_detach(audio_host);
        malphas_vk_unload(&vk_rt);
        return (load_rc <= -4) ? 2 : 1;
    }

    int exit_code = 0;
    if (check_player) {
        frame.dt_seconds = 1.0f / 60.0f;
        frame.fb_width   = req_w;
        frame.fb_height  = req_h;
        if (!frame.world_state_ptr || core.tick_fn(&host) != 0) {
            exit_code = 3;
        }
        if (exit_code == 0) {
            frame.frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_REQUEST;
            if (core.tick_fn(&host) != 0 ||
                (frame.frame_flags & MALPHAS_FRAME_FLAG_CLOSE_REQUEST) != 0u ||
                (frame.frame_flags & MALPHAS_FRAME_FLAG_CLOSE_APPROVED) == 0u) {
                fprintf(stderr, "Player did not acknowledge close\n");
                exit_code = 5;
            }
        }
        core.shutdown_fn(&host);
        if (exit_code == 0 && frame.world_state_ptr != 0ULL) exit_code = 4;
        win32_core_unload(&core, &g_win32_core_ops, g_win32_core_stem);
        pal_audio_detach(audio_host);
        malphas_vk_unload(&vk_rt);
        if (exit_code == 0) puts("PASS PLAYER | init tick shutdown");
        return exit_code;
    }

    HWND hwnd = NULL;
    HINSTANCE hinst = GetModuleHandleA(NULL);
    uint32_t last_w = req_w;
    uint32_t last_h = req_h;
    void* vk_renderer = NULL;
    int use_headless = 0;

    if (headless_ren) {
        if (vk_rc != 0) {
            fprintf(stderr, "error: --headless-render requires Vulkan 1.3 (vk_probe rc=%d)\n", vk_rc);
            exit_code = 3;
            goto shutdown_core;
        }
        const int32_t rrc = malphas_vk_renderer_create_headless(
            &vk_rt, &vk_caps, req_w, req_h, shader_dir, &vk_renderer
        );
        if (rrc != 0 || !vk_renderer) {
            fprintf(stderr, "error: headless Vulkan renderer init failed (rc=%d, shaders=%s)\n", rrc, shader_dir);
            exit_code = 3;
            goto shutdown_core;
        }
        use_headless = 1;
        if (max_frames == 0u) max_frames = 3u;
    } else {
        WNDCLASSEXA wc;
        memset(&wc, 0, sizeof(wc));
        wc.cbSize        = sizeof(wc);
        wc.lpfnWndProc   = malphas_wndproc;
        wc.hInstance     = hinst;
        wc.lpszClassName = "MalphasWindowClass";
        RegisterClassExA(&wc);
        win32_enable_dpi_awareness();

        hwnd = CreateWindowExA(
            0, wc.lpszClassName, "Malphas", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            CW_USEDEFAULT, CW_USEDEFAULT, (int)req_w, (int)req_h, NULL, NULL, hinst, NULL
        );
        if (!hwnd) {
            exit_code = 1;
            goto shutdown_core;
        }
        g_win32.dpi_scale = win32_query_dpi_scale(hwnd);

        RECT init_rc;
        GetClientRect(hwnd, &init_rc);
        last_w = (uint32_t)(init_rc.right - init_rc.left);
        last_h = (uint32_t)(init_rc.bottom - init_rc.top);
        if (last_w == 0u) last_w = req_w;
        if (last_h == 0u) last_h = req_h;

        if (vk_rc == 0 && vk_rt.has_win32_surface) {
            const int32_t rrc = malphas_vk_renderer_create_win32(
                &vk_rt, &vk_caps, hinst, hwnd, last_w, last_h, shader_dir, &vk_renderer
            );
            if (rrc != 0 || !vk_renderer) {
                fprintf(stderr, "error: Vulkan renderer init failed (rc=%d, shaders=%s)\n", rrc, shader_dir);
                exit_code = 3;
                goto shutdown_core;
            }
        }
    }

    if (vk_renderer) {
        if (swarm_n > 0u) {
            (void)malphas_vk_renderer_set_swarm(vk_renderer, swarm_n, swarm_mode);
        }
        malphas_vk_renderer_set_env(vk_renderer, &bench);
        if (bench.hdri_path) (void)malphas_vk_renderer_load_hdri(vk_renderer, shader_dir, bench.hdri_path);
        io_table.render_table_ptr   = (uint64_t)(uintptr_t)malphas_vk_renderer_render_table_ptr(vk_renderer);
        frame.upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(vk_renderer);
        frame.ui_primitive_capacity = malphas_vk_renderer_ui_capacity(vk_renderer);
    }

    MalphasBenchStats bench_stats;
    malphas_bench_stats_init(&bench_stats, bench.bench_frames);
    Win32ProjectIo project;
    Win32ProjectSystems project_sys;
    memset(&project, 0, sizeof(project));
    memset(&project_sys, 0, sizeof(project_sys));
    project.root = project_root;
    const Win32ProjectOps proj_ops = {
        win32_stat_module_file, win32_stage_and_load_module, win32_resolve_module_sym, win32_unload_module
    };
    MalphasAssetReloader asset_reloader;
    const MalphasAssetReloaderConfig reload_cfg = { shader_dir, NULL, pak_path, project_root, NULL, MALPHAS_WATCH_DEFAULT_DEBOUNCE_MS, 0u };
    const MalphasAssetReloadCallbacks reload_cbs = { NULL, NULL, NULL, NULL };
    (void)malphas_reloader_init(&asset_reloader, &reload_cfg, &reload_cbs);
    malphas_reloader_watch_project_stage(&asset_reloader, systems_stage, systems_lib);

    MalphasAiRuntime* ai_rt = (strstr(core_dll, "player") != NULL) ? NULL : pal_ai_create(NULL, NULL);
    MalphasAiBridgeTable ai_bridge;
    memset(&ai_bridge, 0, sizeof(ai_bridge));
    if (ai_rt) {
        pal_ai_fill_bridge(ai_rt, &ai_bridge);
        frame.ai_bridge_ptr = (uint64_t)(uintptr_t)&ai_bridge;
    }

    LARGE_INTEGER freq, t_start, prev;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&t_start);
    prev = t_start;

    Win32FrameLoopState loop;
    win32_frame_loop_init(&loop, max_frames);

    Win32FrameContext fctx = { vk_renderer, &vk_caps, &frame, &bench, last_w, last_h };

    while (g_win32.running) {
        if (!use_headless && frame.request_idle_wait != 0u && frame.pick_drain_frames == 0u && loop.max_frames == 0u) {
            /* 0.0% CPU & GPU idle block until an OS event, a watched file change or a watcher timer. */
            void* changes[MALPHAS_WATCH_MAX_DIRS];
            const uint32_t n = malphas_watcher_wait_handles(asset_reloader.watcher, changes);
            const int32_t tmo = malphas_reloader_idle_timeout_ms(&asset_reloader, -1, malphas_watcher_now_ms());
            (void)MsgWaitForMultipleObjects(n, (const HANDLE*)changes, FALSE, tmo < 0 ? INFINITE : (DWORD)tmo, QS_ALLINPUT);
            QueryPerformanceCounter(&prev); prev.QuadPart -= freq.QuadPart / 60; /* The wait counts as one frame at 60 Hz. */
        }

        /* A minimized window has no present to wait for. */
        if (!use_headless && IsIconic(hwnd)) (void)MsgWaitForMultipleObjects(0, NULL, FALSE, 16u, QS_ALLINPUT);

        g_win32.ev_count = 0u;
        if (!use_headless) {
            MSG msg;
            while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
                if (msg.message == WM_QUIT) g_win32.running = 0;
                TranslateMessage(&msg);
                DispatchMessageA(&msg);
            }
            if (!g_win32.running) break;
        }

        uint32_t cur_w = last_w, cur_h = last_h;
        if (!use_headless && hwnd) {
            RECT rc;
            GetClientRect(hwnd, &rc);
            cur_w = (uint32_t)(rc.right - rc.left);
            cur_h = (uint32_t)(rc.bottom - rc.top);
            if (vk_renderer && cur_w > 0u && cur_h > 0u && (cur_w != last_w || cur_h != last_h)) {
                (void)malphas_vk_renderer_resize(vk_renderer, cur_w, cur_h);
                last_w = cur_w;
                last_h = cur_h;
            }
        }

        LARGE_INTEGER now;
        QueryPerformanceCounter(&now);
        const double now_sec       = (double)(now.QuadPart - t_start.QuadPart) / (double)freq.QuadPart;
        const double frame_wall_us = ((double)(now.QuadPart - prev.QuadPart) * 1e6) / (double)freq.QuadPart;
        frame.dt_seconds           = (float)(frame_wall_us * 1e-6);
        frame.time_seconds         = (float)now_sec;
        frame.fb_width             = cur_w;
        frame.fb_height            = cur_h;
        frame.dpi_scale            = use_headless ? 1.0f : g_win32.dpi_scale;
        frame.mouse_x              = g_win32.mouse_x;
        frame.mouse_y              = g_win32.mouse_y;
        frame.key_modifiers        = g_win32.mod_bits;
        frame.input_count          = g_win32.ev_count;
        if (g_win32.close_requested) { frame.frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_REQUEST; g_win32.close_requested = 0; }
        frame.input_events_ptr     = (uint64_t)(uintptr_t)g_win32.events;
        frame.io_table_ptr         = (uint64_t)(uintptr_t)&io_table;
        const uint32_t reload_ev = malphas_reloader_poll(&asset_reloader);
        if (project.root && (systems_stage || systems_lib)) {
            if (systems_lib && (!project_sys.handle || (reload_ev & MALPHAS_RELOAD_SYSTEM) != 0u)) {
                (void)win32_project_try_reload_library(&project, &project_sys, systems_lib, &host, &proj_ops, g_win32_systems_stem);
            } else if (systems_stage && ((reload_ev & MALPHAS_RELOAD_SYSTEM) != 0u || frame.frame_index % 12u == 0u)) {
                (void)win32_project_refresh_stage(&project, &project_sys, systems_stage, &host, &proj_ops, g_win32_systems_stem);
            }
            project.base = io_table;
            frame.io_table_ptr = (uint64_t)(uintptr_t)&project;
            frame.frame_flags |= MALPHAS_FRAME_FLAG_PROJECT;
        }
        frame.ai_bridge_ptr        = ai_rt ? (uint64_t)(uintptr_t)&ai_bridge : 0ULL;
        prev                       = now;

        fctx.cur_w = cur_w;
        fctx.cur_h = cur_h;

        const int32_t step_rc = win32_frame_step(
            &loop, &core, core_dll, &host, &bench, &bench_stats, now_sec,
            vk_renderer != NULL ? 1 : 0, (cur_w > 0u && cur_h > 0u) ? 1 : 0,
            screenshot_ppm, &g_win32_core_ops, g_win32_core_stem, &g_win32_frame_ops, &fctx
        );
        if (step_rc == WIN32_STEP_ERR_RENDER) {
            fprintf(stderr, "error: Vulkan begin_frame failed (rc=%d)\n", loop.last_error_rc);
            exit_code = 4;
            break;
        }
        if (step_rc == WIN32_STEP_ERR_TICK) {
            fprintf(stderr, "error: malphas_tick failed (rc=%d)\n", loop.last_error_rc);
            exit_code = 3;
            break;
        }
        if (step_rc == WIN32_STEP_ERR_DRAW) {
            fprintf(stderr, "error: Vulkan draw_frame failed (rc=%d)\n", loop.last_error_rc);
            exit_code = 4;
            break;
        }
        if (step_rc == WIN32_STEP_STOP) {
            break;
        }
    }

    if (bench.bench_frames > 0u && exit_code == 0) {
        malphas_bench_stats_print(&bench_stats, &bench, last_w, last_h);
    }
    malphas_bench_stats_destroy(&bench_stats);
    malphas_reloader_destroy(&asset_reloader);
    win32_project_unload(&project, &project_sys, &proj_ops, g_win32_systems_stem);
    if (ai_rt) pal_ai_destroy(ai_rt);

shutdown_core:
    if (core.shutdown_fn) core.shutdown_fn(&host);
    io_table.render_table_ptr = 0ULL;
    if (vk_renderer) malphas_vk_renderer_destroy(vk_renderer);
    pal_audio_detach(audio_host);
    win32_core_unload(&core, &g_win32_core_ops, g_win32_core_stem);
    if (hwnd) DestroyWindow(hwnd);
    malphas_vk_unload(&vk_rt);
    return exit_code;
}

#else

typedef int malphas_pal_win32_nonempty_tu;

#endif /* _WIN32 */
