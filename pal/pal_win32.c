#if defined(_WIN32)

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "malphas_abi.h"
#include "pal_ai.h"
#include "pal_audio.h"
#include "pal_bench.h"
#include "vk_bootstrap.h"

#ifndef WM_MOUSEHWHEEL
  #define WM_MOUSEHWHEEL 0x020Eu
#endif
#ifndef WM_DPICHANGED
  #define WM_DPICHANGED 0x02E0u
#endif

typedef UINT (WINAPI *PFN_GetDpiForWindow)(HWND);

/* =========================================================================
 * Host Callbacks & Win32 Binary File I/O Table
 * ========================================================================= */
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
    MalphasJobFn fn = (MalphasJobFn)job_fn_ptr;
    const uint32_t step = grain_size == 0u ? item_count : grain_size;
    for (uint32_t i = 0; i < item_count; i += step) {
        const uint32_t end = (i + step < item_count) ? (i + step) : item_count;
        fn(job_ctx, i, end, 0u);
    }
}

static int32_t host_register_schema(const void* schema_ptr, uint32_t count) {
    (void)schema_ptr;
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

static int32_t host_write_file(const char* path, const void* data, uint64_t size_bytes, uint32_t flags) {
    (void)flags;
    if (!path || path[0] == '\0' || (!data && size_bytes > 0ULL)) return -1;
    HANDLE h = CreateFileA(path, GENERIC_WRITE, 0u, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return -1;
    const uint8_t* src = (const uint8_t*)data;
    uint64_t off = 0ULL;
    while (off < size_bytes) {
        const DWORD chunk = (size_bytes - off > 0x40000000ULL) ? 0x40000000u : (DWORD)(size_bytes - off);
        DWORD put = 0u;
        if (!WriteFile(h, src + off, chunk, &put, NULL) || put == 0u) {
            CloseHandle(h);
            return -2;
        }
        off += (uint64_t)put;
    }
    return CloseHandle(h) ? 0 : -3;
}

/* =========================================================================
 * Hot-Reload Core DLL
 * ========================================================================= */
typedef struct Win32CoreLib {
    HMODULE           module;
    FILETIME          last_write;
    MalphasInitFn     init_fn;
    MalphasTickFn     tick_fn;
    MalphasReloadFn   reload_fn;
    MalphasShutdownFn shutdown_fn;
} Win32CoreLib;

static int32_t reload_core_dll(Win32CoreLib* lib, const char* dll_path, MalphasHostTable* host) {
    WIN32_FILE_ATTRIBUTE_DATA attr;
    if (!GetFileAttributesExA(dll_path, GetFileExInfoStandard, &attr)) {
        return -1;
    }
    if (lib->module && CompareFileTime(&attr.ftLastWriteTime, &lib->last_write) == 0) {
        return 0;
    }

    const uint64_t prev_world = host->frame_state->world_state_ptr;
    if (lib->module) {
        FreeLibrary(lib->module);
        memset(lib, 0, sizeof(*lib));
    }

    CopyFileA(dll_path, "malphas_core.live.dll", FALSE);
    HMODULE m = LoadLibraryA("malphas_core.live.dll");
    if (!m) return -2;

    lib->module      = m;
    lib->last_write  = attr.ftLastWriteTime;
    lib->init_fn     = (MalphasInitFn)(void*)GetProcAddress(m, "malphas_init");
    lib->tick_fn     = (MalphasTickFn)(void*)GetProcAddress(m, "malphas_tick");
    lib->reload_fn   = (MalphasReloadFn)(void*)GetProcAddress(m, "malphas_reload");
    lib->shutdown_fn = (MalphasShutdownFn)(void*)GetProcAddress(m, "malphas_shutdown");

    if (prev_world != 0ULL && lib->reload_fn) {
        return lib->reload_fn(host, prev_world);
    }
    return lib->init_fn ? lib->init_fn(host) : 0;
}

/* =========================================================================
 * Win32 Input Normalization & Dynamic DPI Query
 * ========================================================================= */
#define WIN32_EVENT_CAP 64u

typedef struct Win32InputState {
    int               running;
    float             mouse_x;
    float             mouse_y;
    float             dpi_scale;
    uint32_t          mod_bits;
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
        PFN_GetDpiForWindow fn_dpi = (PFN_GetDpiForWindow)(void*)GetProcAddress(u32, "GetDpiForWindow");
        if (fn_dpi) {
            const UINT dpi = fn_dpi(hwnd);
            if (dpi >= 48u && dpi <= 480u) return (float)dpi / 96.0f;
        }
    }
    return 1.0f;
}

static LRESULT CALLBACK malphas_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_DESTROY:
        case WM_CLOSE:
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
            return 0;
        }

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
            return 0;
        }

        case WM_KEYUP:
        case WM_SYSKEYUP: {
            g_win32.mod_bits = win32_query_mods();
            const uint32_t mk = win32_vk_to_key(wp);
            if (mk != MALPHAS_KEY_NONE) {
                win32_push_ev(MALPHAS_EVENT_KEY_UP, mk, g_win32.mouse_x, g_win32.mouse_y);
            }
            return 0;
        }

        case WM_CHAR: {
            g_win32.mod_bits = win32_query_mods();
            if (wp >= 32u && wp <= 126u && (g_win32.mod_bits & (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT)) == 0u) {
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

int main(int argc, char** argv) {
    int headless = 0, headless_ren = 0;
    const char* core_dll = "malphas_core.dll";
    const char* shader_dir = "build/shaders";
    const char* pak_path = NULL;
    const char* screenshot_ppm = NULL;
    uint32_t req_w = 1440u, req_h = 900u;
    uint32_t max_frames = 0u;
    uint32_t swarm_n = 0u;
    uint32_t swarm_mode = 0u;
    MalphasBenchConfig bench;
    malphas_bench_config_init(&bench);
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--headless-check") == 0) headless = 1;
        else if (strcmp(argv[i], "--headless-render") == 0) headless_ren = 1;
        else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) req_w = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--height") == 0 && i + 1 < argc) req_h = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--core") == 0 && i + 1 < argc) core_dll = argv[++i];
        else if (strcmp(argv[i], "--shaders") == 0 && i + 1 < argc) shader_dir = argv[++i];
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
    if (bench.bench_frames > 0u && max_frames == 0u) max_frames = bench.warmup_frames + bench.bench_frames;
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
    io_table.write_file = host_write_file;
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

    if (headless) {
        printf("PAL=win64 ABI=%u VK_RC=%d GPU=\"%s\" TIER=%u SUBGROUP=%u WIN32_SURF=%u\n",
               host.abi_version, vk_rc,
               vk_rc == 0 ? vk_rt.device_name : "none",
               vk_caps.hw_ray_query, vk_caps.subgroup_size, vk_rt.has_win32_surface);
        pal_audio_detach(audio_host);
        malphas_vk_unload(&vk_rt);
        return 0;
    }

    if (pak_path && pak_path[0] != '\0') (void)_putenv_s("MALPHAS_PAK", pak_path);

    HWND hwnd = NULL;
    HINSTANCE hinst = GetModuleHandleA(NULL);
    uint32_t last_w = req_w;
    uint32_t last_h = req_h;
    void* vk_renderer = NULL;
    int use_headless = 0;

    if (headless_ren && vk_rc == 0) {
        if (malphas_vk_renderer_create_headless(&vk_rt, &vk_caps, req_w, req_h, shader_dir, &vk_renderer) == 0) {
            use_headless = 1;
            if (max_frames == 0u) max_frames = 3u;
        }
    }

    if (!use_headless) {
        WNDCLASSEXA wc;
        memset(&wc, 0, sizeof(wc));
        wc.cbSize        = sizeof(wc);
        wc.lpfnWndProc   = malphas_wndproc;
        wc.hInstance     = hinst;
        wc.lpszClassName = "MalphasWindowClass";
        RegisterClassExA(&wc);

        hwnd = CreateWindowExA(
            0, wc.lpszClassName, "Malphas Engine", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            CW_USEDEFAULT, CW_USEDEFAULT, (int)req_w, (int)req_h, NULL, NULL, hinst, NULL
        );
        if (!hwnd) {
            pal_audio_detach(audio_host);
            malphas_vk_unload(&vk_rt);
            return 1;
        }
        g_win32.dpi_scale = win32_query_dpi_scale(hwnd);

        RECT init_rc;
        GetClientRect(hwnd, &init_rc);
        last_w = (uint32_t)(init_rc.right - init_rc.left);
        last_h = (uint32_t)(init_rc.bottom - init_rc.top);
        if (last_w == 0u) last_w = req_w;
        if (last_h == 0u) last_h = req_h;

        if (vk_rc == 0 && vk_rt.has_win32_surface) {
            (void)malphas_vk_renderer_create_win32(
                &vk_rt, &vk_caps, hinst, hwnd, last_w, last_h, shader_dir, &vk_renderer
            );
        }
    }

    if (vk_renderer) {
        if (swarm_n > 0u) {
            (void)malphas_vk_renderer_set_swarm(vk_renderer, swarm_n, swarm_mode);
        }
        malphas_vk_renderer_set_env(vk_renderer, &bench);
        if (bench.hdri_path) (void)malphas_vk_renderer_load_hdri(vk_renderer, shader_dir, bench.hdri_path);
        io_table.render_table_ptr = (uint64_t)(uintptr_t)malphas_vk_renderer_render_table_ptr(vk_renderer);
        frame.upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(vk_renderer);
        frame.ui_primitive_capacity = malphas_vk_renderer_ui_capacity(vk_renderer);
    }

    MalphasBenchStats bench_stats;
    malphas_bench_stats_init(&bench_stats, bench.bench_frames);

    Win32CoreLib core;
    memset(&core, 0, sizeof(core));
    MalphasAiRuntime* ai_rt = (strstr(core_dll, "player") != NULL) ? NULL : pal_ai_create(NULL, NULL);
    MalphasAiBridgeTable ai_bridge;
    memset(&ai_bridge, 0, sizeof(ai_bridge));
    if (ai_rt) {
        pal_ai_fill_bridge(ai_rt, &ai_bridge);
        frame.ai_bridge_ptr = (uint64_t)(uintptr_t)&ai_bridge;
    }
    reload_core_dll(&core, core_dll, &host);

    LARGE_INTEGER freq, prev;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&prev);
    uint32_t rendered_frames = 0u;

    while (g_win32.running) {
        if (!use_headless && frame.request_idle_wait != 0u && frame.pick_drain_frames == 0u && max_frames == 0u) {
            WaitMessage(); /* 0.0% CPU & GPU idle block until OS event arrives */
        }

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

        reload_core_dll(&core, core_dll, &host);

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
        const double frame_wall_us = ((double)(now.QuadPart - prev.QuadPart) * 1e6) / (double)freq.QuadPart;
        frame.dt_seconds       = (float)(frame_wall_us * 1e-6);
        frame.time_seconds    += frame.dt_seconds;
        frame.fb_width         = cur_w;
        frame.fb_height        = cur_h;
        frame.dpi_scale        = use_headless ? 1.0f : g_win32.dpi_scale;
        frame.mouse_x          = g_win32.mouse_x;
        frame.mouse_y          = g_win32.mouse_y;
        frame.key_modifiers    = g_win32.mod_bits;
        frame.input_count      = g_win32.ev_count;
        frame.input_events_ptr = (uint64_t)(uintptr_t)g_win32.events;
        frame.io_table_ptr     = (uint64_t)(uintptr_t)&io_table;
        frame.ai_bridge_ptr    = ai_rt ? (uint64_t)(uintptr_t)&ai_bridge : 0ULL;
        prev                   = now;

        if (vk_renderer) {
            (void)malphas_vk_renderer_begin_frame(vk_renderer, frame.frame_index, &vk_caps);
            if (bench.bench_frames > 0u && rendered_frames > 1u) {
                malphas_bench_stats_record(&bench_stats, bench.warmup_frames,
                                           malphas_vk_renderer_last_gpu_us(vk_renderer), frame_wall_us);
            }
            frame.ui_primitives_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_ui_buffer_ptr(vk_renderer, frame.frame_index);
            frame.light_guides_ptr      = (uint64_t)(uintptr_t)malphas_vk_renderer_guides_readback_ptr(vk_renderer, frame.frame_index);
            frame.upload_ring_ptr       = (uint64_t)(uintptr_t)malphas_vk_renderer_upload_ring_ptr(vk_renderer, frame.frame_index);
            frame.camera_gpu_ptr        = (uint64_t)(uintptr_t)malphas_vk_renderer_camera_buffer_ptr(vk_renderer, frame.frame_index);
            frame.gpu_telemetry_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_telemetry_ptr(vk_renderer);
            frame.upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(vk_renderer);
            frame.ui_primitive_capacity = malphas_vk_renderer_ui_capacity(vk_renderer);
        }

        if (core.tick_fn) {
            core.tick_fn(&host);
            g_win32.cursor_shape = frame.cursor_shape;
        }
        if (bench.hide_ui) {
            frame.ui_primitive_count = 0u;
            frame.vp_x = 0u; frame.vp_y = 0u; frame.vp_w = cur_w; frame.vp_h = cur_h;
        }
        if (bench.cam_override != 0u && frame.camera_gpu_ptr != 0ULL) {
            malphas_bench_write_camera(&bench, cur_w, cur_h, (void*)(uintptr_t)frame.camera_gpu_ptr);
        }

        if (vk_renderer && frame.ui_atlas_dirty != 0u && frame.ui_atlas_rgba_ptr != 0ULL) {
            uint32_t aw = frame.ui_atlas_dirty & 0xFFFFu;
            uint32_t ah = (frame.ui_atlas_dirty >> 16u) & 0xFFFFu;
            if (aw == 0u) aw = 512u;
            if (ah == 0u) ah = 512u;
            if (malphas_vk_renderer_upload_ui_atlas(
                    vk_renderer, (const void*)(uintptr_t)frame.ui_atlas_rgba_ptr, aw, ah) == 0) {
                frame.ui_atlas_dirty = 0u;
            }
        }

        if (vk_renderer && cur_w > 0u && cur_h > 0u) {
            const uint32_t show_guides = (frame.frame_flags & MALPHAS_FRAME_FLAG_SHOW_GUIDES) != 0u ? 1u : 0u;
            const char* cap_path = (max_frames > 0u && rendered_frames + 1u == max_frames) ? screenshot_ppm : NULL;
            (void)malphas_vk_renderer_draw_frame(
                vk_renderer, &frame, &vk_caps, frame.selected_entity_id, show_guides,
                frame.vp_x, frame.vp_y, frame.vp_w, frame.vp_h, cap_path
            );
            rendered_frames += 1u;
            if (max_frames > 0u && rendered_frames >= max_frames) {
                g_win32.running = 0;
            }
        }

        if (frame.pick_drain_frames > 0u) frame.pick_drain_frames -= 1u;
        frame.frame_index += 1ULL;
    }

    if (bench.bench_frames > 0u) {
        malphas_bench_stats_print(&bench_stats, &bench, last_w, last_h);
    }
    malphas_bench_stats_destroy(&bench_stats);
    if (core.shutdown_fn) core.shutdown_fn(&host);
    io_table.render_table_ptr = 0ULL;
    if (vk_renderer) malphas_vk_renderer_destroy(vk_renderer);
    if (ai_rt) pal_ai_destroy(ai_rt);
    pal_audio_detach(audio_host);
    if (core.module) FreeLibrary(core.module);
    malphas_vk_unload(&vk_rt);
    return 0;
}

#else

typedef int malphas_pal_win32_nonempty_tu;

#endif /* _WIN32 */
