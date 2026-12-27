/* Exercise pal/pal_macos_win.c frame accounting and failure propagation on Linux and macOS. */
#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#define MALPHAS_TEST_MACOS_PAL 1

#include <time.h>

/* The loop reads this clock, which moves only while the loop waits for an event. */
#define IDLE_WAIT_SEC 600
static time_t g_clock_sec;

static int stub_clock_gettime(clockid_t id, struct timespec* ts) {
    (void)id;
    *ts = (struct timespec){ .tv_sec = g_clock_sec };
    return 0;
}

#define clock_gettime stub_clock_gettime
#include "pal_macos_win.c"
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "FAIL test_macos_loop:%d: %s\n", __LINE__, #expr); \
        return 1; \
    } \
} while (0)

typedef struct StubState {
    int32_t  create_headless_rc;
    int32_t  create_metal_rc;
    int      return_null_renderer;
    int32_t  open_window_rc;
    int32_t  begin_frame_rc;
    int32_t  tick_rc;
    int32_t  draw_statuses[16];
    uint32_t draw_status_count;
    uint32_t close_on_drain;  /* drain call that reports a click on the close button, or 0 */
    uint32_t approve_on_tick; /* tick in which the core approves the close, or 0 */
    uint32_t requests[4];     /* window requests of the core in the first ticks */

    const StolasMacosWindow* window;
    uint32_t window_states[4]; /* in each draw: 1 with the pointer captured, plus 2 in fullscreen */
    float    longest_dt;
    uint32_t close_requests;
    uint32_t request_tick;
    uint32_t create_headless_calls;
    uint32_t create_metal_calls;
    uint32_t open_window_calls;
    const char* window_title;
    uint32_t close_window_calls;
    uint32_t drain_events_calls;
    uint32_t set_cursor_calls;
    uint32_t begin_frame_calls;
    uint32_t tick_calls;
    uint32_t draw_calls;
    uint32_t destroy_calls;
    uint64_t draw_frame_indices[16];
    int      dummy_renderer;
    int      dummy_render_table;
} StubState;

static StubState g_stub;

static void stub_reset(void) {
    memset(&g_stub, 0, sizeof(g_stub));
    g_stub.open_window_rc = STOLAS_OK;
}

int32_t stolas_macos_open(StolasMacosWindow* out_win, uint32_t width, uint32_t height, const char* title) {
    g_stub.open_window_calls++;
    g_stub.window_title = title;
    if (g_stub.open_window_rc != STOLAS_OK) return g_stub.open_window_rc;
    memset(out_win, 0, sizeof(*out_win));
    out_win->metal_layer = &g_stub.dummy_renderer;
    out_win->width = width;
    out_win->height = height;
    out_win->dpi_scale = 2.0f;
    g_stub.window = out_win;
    return STOLAS_OK;
}

int32_t stolas_macos_set_pointer_capture(StolasMacosWindow* win, int32_t captured) {
    win->pointer_captured = captured != 0;
    return STOLAS_OK;
}

void stolas_macos_set_fullscreen(StolasMacosWindow* win, int32_t fullscreen) { win->fullscreen = fullscreen != 0; }

uint32_t stolas_macos_drain_events(
    StolasMacosWindow* win, StolasInputEvent* out_events, uint32_t max_events,
    uint32_t* out_resized, uint32_t* out_closed, int32_t wait_idle
) {
    (void)win; (void)out_events; (void)max_events;
    if (wait_idle) g_clock_sec += IDLE_WAIT_SEC;
    g_stub.drain_events_calls++;
    if (out_resized) *out_resized = 0u;
    if (out_closed) *out_closed = g_stub.drain_events_calls == g_stub.close_on_drain;
    return 0u;
}

void stolas_macos_set_cursor(StolasMacosWindow* win, uint32_t cursor_shape) {
    (void)win; (void)cursor_shape;
    g_stub.set_cursor_calls++;
}

void stolas_macos_close(StolasMacosWindow* win) {
    (void)win;
    g_stub.close_window_calls++;
}

int32_t malphas_vk_renderer_create_headless(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, uint32_t width, uint32_t height,
    const char* shader_dir, void** out_renderer
) {
    (void)rt; (void)caps; (void)width; (void)height; (void)shader_dir;
    g_stub.create_headless_calls++;
    if (g_stub.create_headless_rc != 0) return g_stub.create_headless_rc;
    *out_renderer = g_stub.return_null_renderer ? NULL : &g_stub.dummy_renderer;
    return 0;
}

int32_t malphas_vk_renderer_create_metal(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, const void* metal_layer,
    uint32_t width, uint32_t height, const char* shader_dir, void** out_renderer
) {
    (void)rt; (void)caps; (void)metal_layer; (void)width; (void)height; (void)shader_dir;
    g_stub.create_metal_calls++;
    if (g_stub.create_metal_rc != 0) return g_stub.create_metal_rc;
    *out_renderer = g_stub.return_null_renderer ? NULL : &g_stub.dummy_renderer;
    return 0;
}

int32_t malphas_vk_renderer_set_swarm(void* r, uint32_t count, uint32_t mode) { (void)r; (void)count; (void)mode; return 0; }
void malphas_vk_renderer_set_env(void* r, const MalphasBenchConfig* b) { (void)r; (void)b; }
int32_t malphas_vk_renderer_load_hdri(void* r, const char* sd, const char* hp) { (void)r; (void)sd; (void)hp; return 0; }
int32_t malphas_vk_renderer_import_glb(void* r, const char* p, uint32_t m, void* o) { (void)r; (void)p; (void)m; (void)o; return -1; }
void* malphas_vk_renderer_render_table_ptr(void* r, MalphasImportGlbFn import_glb) { (void)r; (void)import_glb; return &g_stub.dummy_render_table; }
int32_t malphas_vk_renderer_resize(void* r, uint32_t w, uint32_t h) { (void)r; (void)w; (void)h; return 0; }

int32_t malphas_vk_renderer_begin_frame(void* r, uint64_t frame_index, MalphasVkCaps* caps) {
    (void)r; (void)frame_index; (void)caps;
    g_stub.begin_frame_calls++;
    return g_stub.begin_frame_rc;
}

double malphas_vk_renderer_last_gpu_us(void* r) { (void)r; return 100.0; }
void* malphas_vk_renderer_ui_buffer_ptr(void* r, uint64_t fi) { (void)r; (void)fi; return NULL; }
void* malphas_vk_renderer_guides_readback_ptr(void* r, uint64_t fi) { (void)r; (void)fi; return NULL; }
void* malphas_vk_renderer_upload_ring_ptr(void* r, uint64_t fi) { (void)r; (void)fi; return NULL; }
void* malphas_vk_renderer_camera_buffer_ptr(void* r, uint64_t fi) { (void)r; (void)fi; return NULL; }
const MalphasGpuTelemetry* malphas_vk_renderer_telemetry_ptr(void* r) { (void)r; return NULL; }
uint32_t malphas_vk_renderer_upload_ring_capacity(void* r) { (void)r; return 64u; }
uint32_t malphas_vk_renderer_ui_capacity(void* r) { (void)r; return 64u; }
int32_t malphas_vk_renderer_upload_ui_atlas(void* r, const void* p, uint32_t w, uint32_t h) {
    (void)r; (void)p; (void)w; (void)h; return 0;
}

int32_t malphas_vk_renderer_draw_frame(
    void* renderer, MalphasFrameState* frame, MalphasVkCaps* caps,
    uint32_t sel, uint32_t guides, uint32_t x, uint32_t y, uint32_t w, uint32_t h, const char* ppm
) {
    (void)renderer; (void)caps; (void)sel; (void)guides; (void)x; (void)y; (void)w; (void)h; (void)ppm;
    const uint32_t idx = g_stub.draw_calls++;
    if (idx < 16u) g_stub.draw_frame_indices[idx] = frame->frame_index;
    if (idx < 4u && g_stub.window) g_stub.window_states[idx] = g_stub.window->pointer_captured + 2u * g_stub.window->fullscreen;
    if (idx < g_stub.draw_status_count) return g_stub.draw_statuses[idx];
    return 0;
}

void malphas_vk_renderer_destroy(void* r) {
    (void)r;
    g_stub.destroy_calls++;
}

/* Consumes each close request once, as both cores do. A loop that ignores the approval ends with an error. */
static int32_t stub_tick(MalphasHostTable* host) {
    MalphasFrameState* frame = host->frame_state;
    if (++g_stub.tick_calls > 16u) return -9;
    if (frame->dt_seconds > g_stub.longest_dt) g_stub.longest_dt = frame->dt_seconds;
    if (frame->frame_flags & MALPHAS_FRAME_FLAG_CLOSE_REQUEST) {
        frame->frame_flags &= ~MALPHAS_FRAME_FLAG_CLOSE_REQUEST;
        g_stub.close_requests++;
        g_stub.request_tick = g_stub.tick_calls;
    }
    if (g_stub.tick_calls == g_stub.approve_on_tick) frame->frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_APPROVED;
    frame->frame_flags &= ~MALPHAS_FRAME_FLAG_POINTER_CAPTURE;
    if (g_stub.tick_calls <= 4u) frame->frame_flags |= g_stub.requests[g_stub.tick_calls - 1u];
    frame->request_idle_wait = 1u;
    return g_stub.tick_rc;
}

static MalphasMacosRunDesc make_desc(
    MalphasHostTable* host, MalphasHostIoTable* io, MalphasVkRuntime* rt,
    MalphasVkCaps* caps, MalphasFrameState* frame, uint32_t max_frames, int32_t headless
) {
    memset(host, 0, sizeof(*host));
    memset(io, 0, sizeof(*io));
    memset(rt, 0, sizeof(*rt));
    memset(caps, 0, sizeof(*caps));
    memset(frame, 0, sizeof(*frame));
    host->frame_state = frame;
    rt->has_metal_surface = 1u;
    MalphasMacosRunDesc d = {
        host, io, rt, caps, frame, NULL, stub_tick,
        "build/shaders", NULL, NULL, "Malphas Player", 640u, 360u, max_frames,
        0u, 0u, headless, 0
    };
    return d;
}

int main(void) {
    MalphasHostTable host;
    MalphasHostIoTable io;
    MalphasVkRuntime rt;
    MalphasVkCaps caps;
    MalphasFrameState frame;

    /* 1. tick = -2 under 2-frame limit -> 0 draws, 0 completed frames, nonzero exit */
    stub_reset();
    g_stub.tick_rc = -2;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        CHECK(malphas_macos_run_workbench(&d) == -2);
        CHECK(g_stub.tick_calls == 1u);
        CHECK(g_stub.draw_calls == 0u);
        CHECK(frame.frame_index == 0ULL);
        CHECK(g_stub.destroy_calls == 1u);
        CHECK(io.render_table_ptr == 0ULL);
    }

    /* 2. tick = 0, draw = -3 under 2-frame limit -> 1 attempted draw, 0 completed frames, nonzero exit */
    stub_reset();
    g_stub.draw_statuses[0] = -3;
    g_stub.draw_status_count = 1u;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        CHECK(malphas_macos_run_workbench(&d) == -3);
        CHECK(g_stub.tick_calls == 1u);
        CHECK(g_stub.draw_calls == 1u);
        CHECK(frame.frame_index == 0ULL);
        CHECK(g_stub.destroy_calls == 1u);
        CHECK(io.render_table_ptr == 0ULL);
    }

    /* 3. draw statuses [1, 0, 0] under 2-frame limit -> 3 draw attempts, 2 completed frames, exit 0 */
    stub_reset();
    g_stub.draw_statuses[0] = 1;
    g_stub.draw_statuses[1] = 0;
    g_stub.draw_statuses[2] = 0;
    g_stub.draw_status_count = 3u;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        CHECK(malphas_macos_run_workbench(&d) == 0);
        CHECK(g_stub.draw_calls == 3u);
        CHECK(frame.frame_index == 2ULL);
        CHECK(g_stub.draw_frame_indices[0] == 0ULL);
        CHECK(g_stub.draw_frame_indices[1] == 0ULL);
        CHECK(g_stub.draw_frame_indices[2] == 1ULL);
        CHECK(g_stub.destroy_calls == 1u);
        CHECK(io.render_table_ptr == 0ULL);
    }

    /* 4. Consecutive retries [1, 1, 0, 0] under 2-frame limit -> 4 draw attempts, 2 completed frames */
    stub_reset();
    g_stub.draw_statuses[0] = 1;
    g_stub.draw_statuses[1] = 1;
    g_stub.draw_statuses[2] = 0;
    g_stub.draw_statuses[3] = 0;
    g_stub.draw_status_count = 4u;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        CHECK(malphas_macos_run_workbench(&d) == 0);
        CHECK(g_stub.draw_calls == 4u);
        CHECK(frame.frame_index == 2ULL);
        CHECK(g_stub.draw_frame_indices[0] == 0ULL);
        CHECK(g_stub.draw_frame_indices[1] == 0ULL);
        CHECK(g_stub.draw_frame_indices[2] == 0ULL);
        CHECK(g_stub.draw_frame_indices[3] == 1ULL);
    }

    /* 5. Retry followed by error [1, -3] -> 2 draw attempts, 0 completed frames, nonzero exit */
    stub_reset();
    g_stub.draw_statuses[0] = 1;
    g_stub.draw_statuses[1] = -3;
    g_stub.draw_status_count = 2u;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        CHECK(malphas_macos_run_workbench(&d) == -3);
        CHECK(g_stub.draw_calls == 2u);
        CHECK(frame.frame_index == 0ULL);
    }

    /* 6. Headless renderer startup returns -2 -> nonzero exit, no Metal window fallback, 0 ticks/draws */
    stub_reset();
    g_stub.create_headless_rc = -2;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        CHECK(malphas_macos_run_workbench(&d) == -2);
        CHECK(g_stub.create_headless_calls == 1u);
        CHECK(g_stub.open_window_calls == 0u);
        CHECK(g_stub.create_metal_calls == 0u);
        CHECK(g_stub.tick_calls == 0u);
        CHECK(g_stub.draw_calls == 0u);
        CHECK(frame.frame_index == 0ULL);
    }

    /* 7. Headless renderer with failed Vulkan probe (vk_rc = -2) -> nonzero exit, no renderer calls */
    stub_reset();
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        d.vk_rc = -2;
        CHECK(malphas_macos_run_workbench(&d) == -2);
        CHECK(g_stub.create_headless_calls == 0u);
        CHECK(g_stub.open_window_calls == 0u);
        CHECK(g_stub.tick_calls == 0u);
        CHECK(g_stub.draw_calls == 0u);
    }

    /* 8. Headless renderer returns 0 with NULL handle -> nonzero exit */
    stub_reset();
    g_stub.return_null_renderer = 1;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 1);
        CHECK(malphas_macos_run_workbench(&d) != 0);
        CHECK(g_stub.tick_calls == 0u);
        CHECK(g_stub.draw_calls == 0u);
    }

    /* 9. Windowed Metal path [1, 0, 0] -> 3 draws, 2 completed frames, clean window close */
    stub_reset();
    g_stub.draw_statuses[0] = 1;
    g_stub.draw_statuses[1] = 0;
    g_stub.draw_statuses[2] = 0;
    g_stub.draw_status_count = 3u;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 0);
        CHECK(malphas_macos_run_workbench(&d) == 0);
        CHECK(g_stub.open_window_calls == 1u);
        CHECK(strcmp(g_stub.window_title, "Malphas Player") == 0);
        CHECK(g_stub.create_metal_calls == 1u);
        CHECK(g_stub.draw_calls == 3u);
        CHECK(frame.frame_index == 2ULL);
        CHECK(g_stub.close_window_calls == 1u);
        CHECK(g_stub.destroy_calls == 1u);
    }

    /* 10. Windowed Metal renderer init failure -> closes window, returns error, 0 ticks/draws */
    stub_reset();
    g_stub.create_metal_rc = -4;
    {
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 2u, 0);
        CHECK(malphas_macos_run_workbench(&d) == -4);
        CHECK(g_stub.open_window_calls == 1u);
        CHECK(g_stub.create_metal_calls == 1u);
        CHECK(g_stub.close_window_calls == 1u);
        CHECK(g_stub.tick_calls == 0u);
        CHECK(g_stub.draw_calls == 0u);
    }

    /* 11. The close button only asks the core. The window goes away once the core approves, with or without a click. */
    static const struct { uint32_t close_on_drain, approve_on_tick, max_frames, requests, ticks, draws; } closes[] = {
        { 2u, 2u, 0u, 1u, 2u, 1u }, /* nothing to save */
        { 2u, 5u, 0u, 1u, 5u, 4u }, /* the save prompt stays open for three frames */
        { 0u, 3u, 0u, 0u, 3u, 2u }, /* the core ends the session by itself */
        { 1u, 0u, 3u, 1u, 3u, 3u }, /* cancelled: the session goes on and the request is not repeated */
    };
    for (size_t i = 0u; i < sizeof(closes) / sizeof(closes[0]); ++i) {
        stub_reset();
        g_stub.close_on_drain = closes[i].close_on_drain;
        g_stub.approve_on_tick = closes[i].approve_on_tick;
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, closes[i].max_frames, 0);
        CHECK(malphas_macos_run_workbench(&d) == 0);
        CHECK(g_stub.close_requests == closes[i].requests);
        CHECK(g_stub.request_tick == closes[i].close_on_drain); /* ticked before the loop can wait for another event */
        CHECK(g_stub.tick_calls == closes[i].ticks);
        CHECK(g_stub.draw_calls == closes[i].draws);
        CHECK(g_stub.close_window_calls == 1u);
        CHECK(g_stub.destroy_calls == 1u);
        /* Every tick but the first follows a wait, which advances the clock but not the simulation. */
        CHECK(g_stub.longest_dt < 0.02f);
        CHECK(frame.time_seconds == (closes[i].max_frames ? 0.0f : (float)(IDLE_WAIT_SEC * (closes[i].ticks - 1u))));
    }

    /* 12. The window follows the capture that the core holds, and toggles fullscreen once for each request. */
    stub_reset();
    g_stub.requests[0] = MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN;
    g_stub.requests[1] = MALPHAS_FRAME_FLAG_POINTER_CAPTURE;
    g_stub.requests[2] = MALPHAS_FRAME_FLAG_POINTER_CAPTURE | MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN;
    {
        static const uint32_t states[4] = { 2u, 3u, 1u, 0u };
        MalphasMacosRunDesc d = make_desc(&host, &io, &rt, &caps, &frame, 4u, 0);
        CHECK(malphas_macos_run_workbench(&d) == 0);
        CHECK(memcmp(g_stub.window_states, states, sizeof(states)) == 0);
    }

    puts("PASS MACOS LOOP | tick/draw errors, retry accounting, headless startup, close protocol, idle time, window requests");
    return 0;
}
