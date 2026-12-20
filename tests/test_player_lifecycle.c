/* Exercise the exported Player ABI without loading a renderer. */
#define _GNU_SOURCE
#include "malphas_abi.h"
#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

extern int32_t malphas_init(MalphasHostTable*);
extern int32_t malphas_tick(MalphasHostTable*);
extern int32_t malphas_reload(MalphasHostTable*, uint64_t);
extern void malphas_shutdown(MalphasHostTable*);

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "FAIL Player: %s\n", #expr); return 1; } } while (0)

static uint64_t live_bytes;
static unsigned allocations;

static void* alloc_pages(uint64_t bytes, uint32_t alignment) {
    (void)alignment;
    void* p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return NULL;
    live_bytes += bytes;
    ++allocations;
    return p;
}

static void free_pages(void* p, uint64_t bytes) {
    if (munmap(p, bytes) == 0) live_bytes -= bytes;
}

static void dispatch_jobs(void* ptr, void* ctx, uint32_t count, uint32_t grain) {
    (void)grain;
    MalphasJobFn job;
    memcpy(&job, &ptr, sizeof(job));
    job(ctx, 0, count, 0);
}

static int32_t register_schema(const void* schema, uint32_t count) {
    return schema && count == 1u ? 0 : -1;
}

static int32_t tick(MalphasHostTable* host, const MalphasInputEvent* event) {
    ++host->frame_state->frame_index;
    host->frame_state->input_events_ptr = (uintptr_t)event;
    host->frame_state->input_count = event != NULL;
    return malphas_tick(host);
}

int main(void) {
    MalphasFrameState frame = {0}, other = {0};
    MalphasHostTable host = {
        .abi_version = MALPHAS_ABI_VERSION, .platform_id = MALPHAS_PLATFORM_LINUX,
        .alloc_pages = alloc_pages, .free_pages = free_pages,
        .dispatch_jobs = dispatch_jobs, .register_schema = register_schema, .frame_state = &frame
    };
    CHECK(malphas_init(&host) == 0);
    const uint64_t world = frame.world_state_ptr, bytes = live_bytes;
    const unsigned before = allocations;
    CHECK(world && bytes);
    CHECK(malphas_init(&host) == -5 && frame.world_state_ptr == world);
    CHECK(malphas_reload(&host, 0) == -5 && frame.world_state_ptr == world);
    CHECK(malphas_reload(&host, world) == 0);
    CHECK(frame.world_state_ptr == world && live_bytes == bytes && allocations == before);

    host.frame_state = &other;
    CHECK(malphas_reload(&host, 0) == 0);
    const uint64_t second = other.world_state_ptr;
    CHECK(second && second != world);
    CHECK(malphas_reload(&host, world) == -5 && other.world_state_ptr == second);
    malphas_shutdown(&host);
    CHECK(!other.world_state_ptr && live_bytes == bytes);

    host.frame_state = &frame;
    malphas_shutdown(&host);
    CHECK(!frame.world_state_ptr && !live_bytes);
    CHECK(malphas_init(&host) == 0 && frame.world_state_ptr);
    CHECK(frame.sirius_guiding_enabled == 1);
    const MalphasInputEvent tap[] = {
        {MALPHAS_EVENT_KEY, 'G', 0, 0}, {MALPHAS_EVENT_KEY, 'G', 0, 0},
        {MALPHAS_EVENT_KEY_UP, 'G', 0, 0}
    };
    frame.dt_seconds = 0.016f;
    frame.input_events_ptr = (uintptr_t)tap;
    frame.input_count = 3;
    CHECK(malphas_tick(&host) == 0);
    CHECK(frame.sirius_guiding_enabled == 0);
    ++frame.frame_index;
    frame.input_count = 0;
    CHECK(malphas_tick(&host) == 0 && frame.sirius_guiding_enabled == 0);

    CameraDataGPU* camera = alloc_pages(CAMERA_LIGHT_BUFFER_BYTES, 64);
    CHECK(camera);
    frame.camera_gpu_ptr = (uintptr_t)camera;
    const MalphasInputEvent pause = {MALPHAS_EVENT_KEY, MALPHAS_KEY_SPACE, 0, 0};
    const MalphasInputEvent down = {MALPHAS_EVENT_KEY, 'W', 0, 0}, up = {MALPHAS_EVENT_KEY_UP, 'W', 0, 0};
    CHECK(tick(&host, &pause) == 0 && !(frame.frame_flags & MALPHAS_FRAME_FLAG_SIM_RUNNING));
    const unsigned rates[] = {60, 240, 480};
    for (unsigned i = 0; i < sizeof(rates) / sizeof(*rates); ++i) {
        const float x = camera->cam_local_m[0], z = camera->cam_local_m[2];
        frame.dt_seconds = 1.0f / rates[i];
        for (unsigned j = 0; j < rates[i]; ++j) {
            CHECK(tick(&host, j == 0 ? &down : NULL) == 0 && !frame.request_idle_wait);
        }
        const float dx = camera->cam_local_m[0] - x, dz = camera->cam_local_m[2] - z;
        const float distance_sq = dx * dx + dz * dz;
        CHECK(distance_sq >= 3.999f * 3.999f && distance_sq <= 4.001f * 4.001f);
        CHECK(tick(&host, &up) == 0 && !frame.request_idle_wait);
        CHECK(tick(&host, NULL) == 0 && frame.request_idle_wait);
    }
    const float x = camera->cam_local_m[0], z = camera->cam_local_m[2];
    const float invalid[] = {0, -1, INFINITY, NAN};
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(*invalid); ++i) {
        frame.dt_seconds = invalid[i];
        CHECK(tick(&host, i == 0 ? &down : NULL) == 0 && !frame.request_idle_wait);
        CHECK(camera->cam_local_m[0] == x && camera->cam_local_m[2] == z);
    }

    /* Issue #216: viewport matches framebuffer dimensions & aspect stays finite across 0x0 resize */
    frame.dt_seconds = 1.0f / 60.0f;
    frame.fb_width = 320u; frame.fb_height = 240u;
    CHECK(tick(&host, NULL) == 0);
    CHECK(frame.vp_x == 0u && frame.vp_y == 0u && frame.vp_w == 320u && frame.vp_h == 240u);
    {
        const float r0_sq = camera->view_proj[0]*camera->view_proj[0] + camera->view_proj[4]*camera->view_proj[4] + camera->view_proj[8]*camera->view_proj[8];
        const float r1_sq = camera->view_proj[1]*camera->view_proj[1] + camera->view_proj[5]*camera->view_proj[5] + camera->view_proj[9]*camera->view_proj[9];
        const float want = (4.0f / 3.0f) * (4.0f / 3.0f);
        const float diff = (r1_sq / r0_sq) - want;
        CHECK(r0_sq > 0.0f && diff > -1e-2f && diff < 1e-2f);
    }
    const uint32_t resizes[3][2] = { { 640u, 360u }, { 0u, 0u }, { 360u, 640u } };
    for (unsigned r = 0; r < 3u; ++r) {
        frame.fb_width = resizes[r][0]; frame.fb_height = resizes[r][1];
        CHECK(tick(&host, NULL) == 0);
        CHECK(frame.vp_x == 0u && frame.vp_y == 0u && frame.vp_w == resizes[r][0] && frame.vp_h == resizes[r][1]);
        for (int k = 0; k < 16; ++k) CHECK(isfinite(camera->view_proj[k]));
    }
    {
        const float r0_sq = camera->view_proj[0]*camera->view_proj[0] + camera->view_proj[4]*camera->view_proj[4] + camera->view_proj[8]*camera->view_proj[8];
        const float r1_sq = camera->view_proj[1]*camera->view_proj[1] + camera->view_proj[5]*camera->view_proj[5] + camera->view_proj[9]*camera->view_proj[9];
        const float want = (9.0f / 16.0f) * (9.0f / 16.0f);
        const float diff = (r1_sq / r0_sq) - want;
        CHECK(r0_sq > 0.0f && diff > -1e-2f && diff < 1e-2f);
    }

    free_pages(camera, CAMERA_LIGHT_BUFFER_BYTES);
    frame.camera_gpu_ptr = 0;
    malphas_shutdown(&host);
    CHECK(!frame.world_state_ptr && !live_bytes);
    puts("PASS PLAYER | live world preserved across re-entry, clean restart");
    return 0;
}
