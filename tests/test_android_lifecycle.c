/* Exercise the Android PAL loader on Linux without probing host audio or Vulkan. */
#define _GNU_SOURCE
#define __ANDROID__ 1
#include "pal_android.h"
#include "vk_internal.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int32_t probe_rc = -5, headless_rc = -7;
static int headless_calls, android_pak_calls, fake_renderer_mode;

static int32_t test_create_headless_pak(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, uint32_t width, uint32_t height,
    const char* shader_dir, const char* pak_path, void** out_renderer
);
static int32_t test_create_android_pak(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, void* anative_window, uint32_t width, uint32_t height,
    const char* shader_dir, const char* pak_path, void** out_renderer
);
static int32_t draw_rc[2];
static uint32_t draw_calls;

/* Returns the scripted results in order. */
static int32_t test_draw_frame(
    void* renderer, MalphasFrameState* frame, MalphasVkCaps* caps, uint32_t selected, uint32_t guides,
    uint32_t vp_x, uint32_t vp_y, uint32_t vp_w, uint32_t vp_h, const char* ppm
) {
    (void)renderer; (void)frame; (void)caps; (void)selected; (void)guides;
    (void)vp_x; (void)vp_y; (void)vp_w; (void)vp_h; (void)ppm;
    assert(draw_calls < 2u);
    return draw_rc[draw_calls++];
}

typedef int (*LogWriteFn)(void* cookie, const char* text, int byte_len);
static LogWriteFn log_write;
static ssize_t write_log_cookie(void* cookie, const char* text, size_t byte_len) {
    return log_write(cookie, text, (int)byte_len);
}
/* glibc has fopencookie in place of the funopen of Android. */
static FILE* funopen(const void* cookie, void* read_fn, LogWriteFn write_fn, void* seek_fn, void* close_fn) {
    (void)cookie; (void)read_fn; (void)seek_fn; (void)close_fn;
    log_write = write_fn;
    return fopencookie(NULL, "w", (cookie_io_functions_t){ .write = write_log_cookie });
}

#define malphas_vk_renderer_create_headless_pak test_create_headless_pak
#define malphas_vk_renderer_create_android_pak  test_create_android_pak
#define malphas_vk_renderer_draw_frame          test_draw_frame
#include "pal_android.c"
#undef malphas_vk_renderer_create_headless_pak
#undef malphas_vk_renderer_create_android_pak
#undef malphas_vk_renderer_draw_frame

int32_t __wrap_malphas_vk_probe(MalphasVkRuntime* rt, MalphasVkCaps* caps) {
    (void)rt; (void)caps;
    return probe_rc;
}

MalphasAudioHost* __wrap_pal_audio_attach(MalphasHostIoTable* io) {
    (void)io;
    return NULL;
}

/* ---- Core tick observer (strict lifecycle mode vs touch inspection mode) ---- */
static int init_rc = -7, tick_rc = -2, init_count, shutdown_count;
static int tick_mode; /* 0 = strict lifecycle assertions, 1 = touch/event recorder */
static uint32_t last_presses, last_releases, last_moves, last_resizes, last_scrolls;
static uint32_t last_ev_count, sim_left_held;
static float last_move_x, last_move_y;

MALPHAS_EXPORT int32_t malphas_init(MalphasHostTable* host) {
    assert(host->platform_id == MALPHAS_PLATFORM_ANDROID);
    ++init_count;
    return init_rc;
}

MALPHAS_EXPORT int32_t malphas_tick(MalphasHostTable* host) {
    if (tick_mode == 0) {
        assert(host->frame_state->frame_index == 0 && host->frame_state->input_count == 1);
        assert(host->frame_state->time_seconds == 0.25f);
        return tick_rc;
    }
    if (tick_rc != 0) return tick_rc;
    last_presses  = 0u;
    last_releases = 0u;
    last_moves    = 0u;
    last_resizes  = 0u;
    last_scrolls  = 0u;
    last_ev_count = host->frame_state->input_count;
    const MalphasInputEvent* evs = (const MalphasInputEvent*)(uintptr_t)host->frame_state->input_events_ptr;
    for (uint32_t i = 0u; i < last_ev_count; ++i) {
        const MalphasInputEvent e = evs[i];
        if (e.kind == MALPHAS_EVENT_POINTER_BTN) {
            const uint32_t released = (e.code & MALPHAS_MOUSE_RELEASE_BIT) != 0u;
            const uint32_t btn      = e.code & 0xFFu;
            assert(btn == MALPHAS_MOUSE_LEFT);
            if (released) {
                ++last_releases;
                sim_left_held = 0u;
            } else {
                ++last_presses;
                sim_left_held = 1u;
            }
        } else if (e.kind == MALPHAS_EVENT_POINTER_MOV) {
            ++last_moves;
            last_move_x = e.x;
            last_move_y = e.y;
        } else if (e.kind == MALPHAS_EVENT_RESIZE) {
            ++last_resizes;
        } else if (e.kind == MALPHAS_EVENT_POINTER_SCROLL) {
            ++last_scrolls;
        }
    }
    return 0;
}

MALPHAS_EXPORT void malphas_shutdown(MalphasHostTable* host) {
    if (tick_mode == 0) {
        assert(host->frame_state->frame_index == (shutdown_count == 0 ? 1u : 0u));
    }
    ++shutdown_count;
}

/* ---- Lightweight CPU-backed Vulkan buffer mock to exercise real malphas_vk_mesh_pool_init ---- */
typedef struct FakeVkBuf {
    uint64_t size;
} FakeVkBuf;

static VkResult VK_CALL fake_device_wait_idle(VkDevice dev) { (void)dev; return VK_SUCCESS; }

static VkResult VK_CALL fake_create_buffer(
    VkDevice dev, const VkBufferCreateInfo* ci, const void* alloc, VkBuffer* out_buf
) {
    (void)dev; (void)alloc;
    FakeVkBuf* b = (FakeVkBuf*)calloc(1u, sizeof(FakeVkBuf));
    if (!b) return ((VkResult)-1);
    b->size = ci->size > 0ULL ? ci->size : 64ULL;
    *out_buf = (VkBuffer)(uintptr_t)b;
    return VK_SUCCESS;
}

static void VK_CALL fake_destroy_buffer(VkDevice dev, VkBuffer buf, const void* alloc) {
    (void)dev; (void)alloc;
    free((void*)(uintptr_t)buf);
}

static void VK_CALL fake_get_buf_mem_req(VkDevice dev, VkBuffer buf, VkMemoryRequirements* req) {
    (void)dev;
    const FakeVkBuf* b = (const FakeVkBuf*)(uintptr_t)buf;
    req->size           = b ? b->size : 64ULL;
    req->alignment      = 64ULL;
    req->memoryTypeBits = 1u;
}

static VkResult VK_CALL fake_alloc_mem(
    VkDevice dev, const VkMemoryAllocateInfo* ai, const void* alloc, VkDeviceMemory* out_mem
) {
    (void)dev; (void)alloc;
    const size_t sz = ai->allocationSize > 0ULL ? (size_t)ai->allocationSize : 64u;
    void* p = calloc(1u, sz);
    if (!p) return ((VkResult)-1);
    *out_mem = (VkDeviceMemory)(uintptr_t)p;
    return VK_SUCCESS;
}

static void VK_CALL fake_free_mem(VkDevice dev, VkDeviceMemory mem, const void* alloc) {
    (void)dev; (void)alloc;
    free((void*)(uintptr_t)mem);
}

static VkResult VK_CALL fake_map_mem(
    VkDevice dev, VkDeviceMemory mem, VkDeviceSize off, VkDeviceSize sz, VkFlags flags, void** pp
) {
    (void)dev; (void)sz; (void)flags;
    *pp = (uint8_t*)(uintptr_t)mem + (size_t)off;
    return VK_SUCCESS;
}

static void VK_CALL fake_unmap_mem(VkDevice dev, VkDeviceMemory mem) { (void)dev; (void)mem; }

static VkResult VK_CALL fake_bind_buf_mem(VkDevice dev, VkBuffer buf, VkDeviceMemory mem, VkDeviceSize off) {
    (void)dev; (void)buf; (void)mem; (void)off;
    return VK_SUCCESS;
}

static VkDeviceAddress VK_CALL fake_get_buf_bda(VkDevice dev, const VkBufferDeviceAddressInfo* info) {
    (void)dev;
    return ((VkDeviceAddress)(uintptr_t)info->buffer) | 0x10000ULL;
}

static int32_t fake_vram_alloc_cb(void* ctx, uint32_t mem_type, uint64_t size, uint32_t bda, uint64_t* out_mem) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    (void)bda;
    VkMemoryAllocateInfo mai;
    memset(&mai, 0, sizeof(mai));
    mai.sType           = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    mai.allocationSize  = size;
    mai.memoryTypeIndex = mem_type;
    VkDeviceMemory mem = 0;
    if (r->alloc_mem(r->device, &mai, NULL, &mem) != VK_SUCCESS || !mem) return -1;
    *out_mem = mem;
    return 0;
}

static void fake_vram_free_cb(void* ctx, uint64_t mem) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    if (r && mem) r->free_mem(r->device, (VkDeviceMemory)mem, NULL);
}

static int32_t fake_vram_map_cb(void* ctx, uint64_t mem, uint64_t size, void** out_ptr) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    return r->map_mem(r->device, (VkDeviceMemory)mem, 0ULL, size, 0u, out_ptr) == VK_SUCCESS ? 0 : -1;
}

static void fake_vram_unmap_cb(void* ctx, uint64_t mem) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    if (r && mem) r->unmap_mem(r->device, (VkDeviceMemory)mem);
}

static int32_t fake_create_mesh_renderer(const char* pak_path, void** out_renderer) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;
    r->device           = (VkDevice)(uintptr_t)1u;
    r->headless         = 1u;
    r->device_wait_idle = fake_device_wait_idle;
    r->create_buffer    = fake_create_buffer;
    r->destroy_buffer   = fake_destroy_buffer;
    r->get_buf_mem_req  = fake_get_buf_mem_req;
    r->alloc_mem        = fake_alloc_mem;
    r->free_mem         = fake_free_mem;
    r->map_mem          = fake_map_mem;
    r->unmap_mem        = fake_unmap_mem;
    r->bind_buf_mem     = fake_bind_buf_mem;
    r->get_buf_bda      = fake_get_buf_bda;
    r->mem_props.memoryTypeCount = 1u;
    r->mem_props.memoryTypes[0].propertyFlags =
        VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT |
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
        VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

    MalphasVkMemBackend vram_be = {
        fake_vram_alloc_cb, fake_vram_free_cb, fake_vram_map_cb, fake_vram_unmap_cb, r
    };
    assert(malphas_vram_init(&r->vram, &vram_be, 4ULL * 1024ULL * 1024ULL, 4ULL * 1024ULL * 1024ULL) == 0);

    r->mesh_vcounts = (uint32_t*)calloc(MAX_MESH_ASSETS, sizeof(uint32_t));
    r->mesh_bounds  = (GpuMeshBounds32*)calloc(MAX_MESH_ASSETS, sizeof(GpuMeshBounds32));
    if (!r->mesh_vcounts || !r->mesh_bounds ||
        malphas_vk_create_bda_buffer(r, (VkDeviceSize)MAX_MESH_ASSETS * sizeof(GpuMeshAsset),
                                     VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, &r->buf_mesh_assets) != 0) {
        malphas_vk_renderer_destroy(r);
        return -10;
    }

    int32_t rc = malphas_vk_mesh_pool_init(r, pak_path);
    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    *out_renderer = r;
    return 0;
}

static int32_t test_create_headless_pak(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, uint32_t width, uint32_t height,
    const char* shader_dir, const char* pak_path, void** out_renderer
) {
    (void)rt; (void)caps; (void)width; (void)height; (void)shader_dir;
    ++headless_calls;
    if (!fake_renderer_mode) return headless_rc;
    return fake_create_mesh_renderer(pak_path, out_renderer);
}

static int32_t test_create_android_pak(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, void* anative_window, uint32_t width, uint32_t height,
    const char* shader_dir, const char* pak_path, void** out_renderer
) {
    ++android_pak_calls;
    if (!fake_renderer_mode) {
        return malphas_vk_renderer_create_android_pak(
            rt, caps, anative_window, width, height, shader_dir, pak_path, out_renderer
        );
    }
    (void)rt; (void)caps; (void)anative_window; (void)width; (void)height; (void)shader_dir;
    return fake_create_mesh_renderer(pak_path, out_renderer);
}

/* ---- Valid MPAK0001 builder with distinct MINST mesh_id ---- */
typedef struct TestMpakEntry {
    const char*    path;
    uint64_t       hash;
    const uint8_t* data;
    size_t         size;
    uint32_t       kind;
} TestMpakEntry;

static void write_test_mpak(const char* file_path, uint32_t mesh_id) {
    MbakManifestC man;
    memset(&man, 0, sizeof(man));
    man.magic          = MALPHAS_MBAK_MAGIC_U64;
    man.version        = MALPHAS_ASSET_VERSION_U32;
    man.mesh_count     = 6u;
    man.material_count = 1u;

    uint8_t mmesh_buf[64u + 64u + 128u + 64u];
    memset(mmesh_buf, 0, sizeof(mmesh_buf));
    MmeshHeaderC mh;
    memset(&mh, 0, sizeof(mh));
    mh.magic        = MALPHAS_MMSH_MAGIC_U64;
    mh.version      = MALPHAS_ASSET_VERSION_U32;
    mh.vertex_count = 3u;
    mh.index_count  = 3u;
    mh.aabb_max[0]  = 1.0f;
    mh.aabb_max[1]  = 1.0f;
    mh.aabb_max[2]  = 1.0f;
    mh.bound_radius = 1.0f;
    memcpy(mmesh_buf, &mh, sizeof(mh));
    const float pos[9] = { 0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f };
    memcpy(mmesh_buf + 64u, pos, sizeof(pos));
    const uint32_t idx[3] = { 0u, 1u, 2u };
    memcpy(mmesh_buf + 64u + 64u + 128u, idx, sizeof(idx));

    uint8_t minst_buf[sizeof(MinstHeaderC) + sizeof(MinstRecord64)];
    memset(minst_buf, 0, sizeof(minst_buf));
    MinstHeaderC ih;
    memset(&ih, 0, sizeof(ih));
    ih.magic          = MALPHAS_MINST_MAGIC_U64;
    ih.version        = MALPHAS_ASSET_VERSION_U32;
    ih.instance_count = 1u;
    MinstRecord64 rec;
    memset(&rec, 0, sizeof(rec));
    rec.world[0]    = 1.0f;
    rec.world[5]    = 1.0f;
    rec.world[10]   = 1.0f;
    rec.mesh_id     = mesh_id;
    rec.material_id = 1u;
    memcpy(minst_buf, &ih, sizeof(ih));
    memcpy(minst_buf + sizeof(MinstHeaderC), &rec, sizeof(rec));

    TestMpakEntry entries[3] = {
        { "manifest.mbak",   malphas_fnv1a_64("manifest.mbak", 13u),   (const uint8_t*)&man, sizeof(man),       1u },
        { "mesh/0.mmesh",    malphas_fnv1a_64("mesh/0.mmesh", 12u),    mmesh_buf,            sizeof(mmesh_buf), 2u },
        { "instances.minst", malphas_fnv1a_64("instances.minst", 15u), minst_buf,            sizeof(minst_buf), 4u },
    };
    for (int i = 0; i < 3; ++i) {
        for (int j = i + 1; j < 3; ++j) {
            if (entries[j].hash < entries[i].hash) {
                TestMpakEntry tmp = entries[i];
                entries[i] = entries[j];
                entries[j] = tmp;
            }
        }
    }

    MpakTocEntryC toc[3];
    memset(toc, 0, sizeof(toc));
    uint64_t off = (uint64_t)sizeof(MpakHeaderC) + (uint64_t)sizeof(toc);
    for (int i = 0; i < 3; ++i) {
        toc[i].path_hash   = entries[i].hash;
        toc[i].data_offset = off;
        toc[i].data_size   = (uint64_t)entries[i].size;
        toc[i].kind        = entries[i].kind;
        off += (uint64_t)entries[i].size;
    }

    MpakHeaderC hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic        = MALPHAS_MPAK_MAGIC_U64;
    hdr.version      = MALPHAS_ASSET_VERSION_U32;
    hdr.entry_count  = 3u;
    hdr.toc_offset   = (uint64_t)sizeof(MpakHeaderC);
    hdr.data_offset  = (uint64_t)sizeof(MpakHeaderC) + (uint64_t)sizeof(toc);
    hdr.total_size   = off;
    hdr.toc_checksum = malphas_fnv1a_64(toc, sizeof(toc));

    FILE* f = fopen(file_path, "wb");
    assert(f != NULL);
    assert(fwrite(&hdr, 1u, sizeof(hdr), f) == sizeof(hdr));
    assert(fwrite(toc, 1u, sizeof(toc), f) == sizeof(toc));
    for (int i = 0; i < 3; ++i) {
        assert(fwrite(entries[i].data, 1u, entries[i].size, f) == entries[i].size);
    }
    assert(fclose(f) == 0);
}

static void run_cancel_load_case(MalphasAndroidApp* app, uint32_t n_moves, uint32_t cancel_pointer_id, int with_resize) {
    sim_left_held = 0u;
    malphas_android_push_touch(app, MALPHAS_TOUCH_DOWN, 7u, 10.0f, 20.0f);
    for (uint32_t i = 0u; i < n_moves; ++i) {
        malphas_android_push_touch(app, MALPHAS_TOUCH_MOVE, 7u, 11.0f + (float)i, 21.0f + (float)i);
    }
    if (with_resize) {
        assert(malphas_android_resize(app, 1080u, 1920u) == 0);
    }
    malphas_android_push_touch(app, MALPHAS_TOUCH_CANCEL, cancel_pointer_id, 99.0f, 88.0f);

    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 1u);
    assert(last_releases == 1u);
    assert(sim_left_held == 0u);
    assert(app->touch_active == 0u);
    if (with_resize) assert(last_resizes == 1u);
    if (n_moves > 0u) {
        assert(fabsf(last_move_x - (10.0f + (float)n_moves)) < 1e-4f);
        assert(fabsf(last_move_y - (20.0f + (float)n_moves)) < 1e-4f);
    }

    /* Next tick must deliver no duplicate release and leave no button active. */
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 0u);
    assert(last_releases == 0u);
    assert(last_ev_count == 0u);
    assert(sim_left_held == 0u);
    assert(app->touch_active == 0u);
}

static void test_touch_ownership_and_cancel_under_load(void) {
    probe_rc           = -5; /* simulation-only mode (no Vulkan needed for touch tests) */
    fake_renderer_mode = 0;
    init_rc            = 0;
    tick_rc            = 0;
    tick_mode          = 1;

    MalphasAndroidApp* app = malphas_android_create(NULL, 640u, 360u, NULL, NULL, NULL);
    assert(app != NULL);

    /* #231 AC 1: DOWN(0), DOWN(1), UP(1) -> 1 press, 0 releases, contact 0 still held. */
    sim_left_held = 0u;
    malphas_android_push_touch(app, MALPHAS_TOUCH_DOWN, 0u, 100.0f, 200.0f);
    malphas_android_push_touch(app, MALPHAS_TOUCH_DOWN, 1u, 300.0f, 400.0f);
    malphas_android_push_touch(app, MALPHAS_TOUCH_MOVE, 1u, 350.0f, 450.0f);
    malphas_android_push_touch(app, MALPHAS_TOUCH_UP,   1u, 350.0f, 450.0f);
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 1u);
    assert(last_releases == 0u);
    assert(last_moves == 0u);
    assert(sim_left_held == 1u);
    assert(app->touch_active == 1u && app->touch_pointer_id == 0u);
    assert(app->frame.mouse_x == 100.0f && app->frame.mouse_y == 200.0f);

    /* Now UP(0) -> 1 release, zero held buttons, and no stray release on next tick. */
    malphas_android_push_touch(app, MALPHAS_TOUCH_UP, 0u, 120.0f, 220.0f);
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 0u);
    assert(last_releases == 1u);
    assert(sim_left_held == 0u);
    assert(app->touch_active == 0u);
    assert(app->frame.mouse_x == 120.0f && app->frame.mouse_y == 220.0f);

    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 0u && last_releases == 0u && sim_left_held == 0u);

    /* #231 AC 2: DOWN(7) + 62, 63, 64 moves + CANCEL (both matching and gesture-wide pointer_id). */
    const uint32_t counts[3] = { 62u, 63u, 64u };
    for (int c = 0; c < 3; ++c) {
        run_cancel_load_case(app, counts[c], 7u, 0);
        run_cancel_load_case(app, counts[c], 0u, 0);
    }

    /* Repeat across resize (both before and interleaved under full move load). */
    assert(malphas_android_resize(app, 1280u, 720u) == 0);
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_resizes == 1u);
    for (int c = 0; c < 3; ++c) {
        run_cancel_load_case(app, counts[c], 7u, 1);
    }

    /* Failed tick retry must preserve full queue including terminal CANCEL without duplicate release. */
    sim_left_held = 0u;
    malphas_android_push_touch(app, MALPHAS_TOUCH_DOWN, 7u, 10.0f, 20.0f);
    for (uint32_t i = 0u; i < 63u; ++i) {
        malphas_android_push_touch(app, MALPHAS_TOUCH_MOVE, 7u, 20.0f + (float)i, 30.0f);
    }
    malphas_android_push_touch(app, MALPHAS_TOUCH_CANCEL, 7u, 83.0f, 30.0f);
    tick_rc = -2;
    assert(malphas_android_step(app, 1.0f / 60.0f) == -2);
    tick_rc = 0;
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 1u && last_releases == 1u && sim_left_held == 0u);
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 0u && last_releases == 0u && sim_left_held == 0u);

    /* Saturated non-MOVE queue fallback (63 scrolls after DOWN): release delivered on next tick without loss. */
    sim_left_held = 0u;
    malphas_android_push_touch(app, MALPHAS_TOUCH_DOWN, 7u, 5.0f, 6.0f);
    for (uint32_t i = 0u; i < 63u; ++i) malphas_android_push_scroll(app, 0.0f, 1.0f);
    malphas_android_push_touch(app, MALPHAS_TOUCH_CANCEL, 7u, 5.0f, 6.0f);
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 1u && last_scrolls == 63u && last_releases == 0u && app->touch_active == 0u);
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 0u && last_releases == 1u && sim_left_held == 0u);
    assert(malphas_android_step(app, 1.0f / 60.0f) == 0);
    assert(last_presses == 0u && last_releases == 0u && sim_left_held == 0u);

    /* Resume (destroy while contact 7 is held, recreate fresh app): zero leaked held state. */
    malphas_android_push_touch(app, MALPHAS_TOUCH_DOWN, 7u, 15.0f, 25.0f);
    assert(app->touch_active == 1u);
    malphas_android_destroy(app);

    app = malphas_android_create(NULL, 640u, 360u, NULL, NULL, NULL);
    assert(app != NULL && app->touch_active == 0u);
    for (int c = 0; c < 3; ++c) {
        run_cancel_load_case(app, counts[c], 7u, 0);
    }
    malphas_android_destroy(app);
    puts("PASS ANDROID TOUCH | ownership, multi-touch isolation, cancel under load, resize and resume");
}

static uint32_t app_scene_mesh_id(const MalphasAndroidApp* app) {
    assert(app != NULL && app->vk_renderer != NULL);
    const MalphasVkRenderer* r = (const MalphasVkRenderer*)app->vk_renderer;
    assert(r->pak_inst_count == 1u && r->pak_insts != NULL);
    return r->pak_insts[0].mesh_id;
}

static void test_scoped_pak_selection(void) {
    char orig_cwd[1024];
    assert(getcwd(orig_cwd, sizeof(orig_cwd)) != NULL);
    const char* orig_pak_env = getenv("MALPHAS_PAK");
    char saved_pak[1024];
    int had_pak_env = 0;
    if (orig_pak_env) {
        strncpy(saved_pak, orig_pak_env, sizeof(saved_pak) - 1u);
        saved_pak[sizeof(saved_pak) - 1u] = '\0';
        had_pak_env = 1;
    }

    char tmp_dir[] = "/tmp/malphas_android_pak_XXXXXX";
    assert(mkdtemp(tmp_dir) != NULL);

    char build_dir[1152], assets_dir[1152];
    char first_pak[1200], default_pak[1200], second_pak[1200], failed_pak[1200], showcase_pak[1200];
    snprintf(build_dir,    sizeof(build_dir),    "%s/build", tmp_dir);
    snprintf(assets_dir,   sizeof(assets_dir),   "%s/build/assets", tmp_dir);
    snprintf(first_pak,    sizeof(first_pak),    "%s/first.mpak", tmp_dir);
    snprintf(default_pak,  sizeof(default_pak),  "%s/default.mpak", tmp_dir);
    snprintf(second_pak,   sizeof(second_pak),   "%s/second.mpak", tmp_dir);
    snprintf(failed_pak,   sizeof(failed_pak),   "%s/failed.mpak", tmp_dir);
    snprintf(showcase_pak, sizeof(showcase_pak), "%s/build/assets/showcase.mpak", tmp_dir);

    assert(mkdir(build_dir, 0700) == 0);
    assert(mkdir(assets_dir, 0700) == 0);
    write_test_mpak(first_pak,    1u);
    write_test_mpak(default_pak,  2u);
    write_test_mpak(second_pak,   3u);
    write_test_mpak(showcase_pak, 4u);
    write_test_mpak(failed_pak,   5u);
    assert(chdir(tmp_dir) == 0);

    probe_rc           = 0;
    fake_renderer_mode = 1;
    init_rc            = 0;
    tick_rc            = 0;
    tick_mode          = 1;

    /* #232 AC 1: MALPHAS_PAK unset -> create+destroy with first.mpak -> create with NULL. */
    assert(unsetenv("MALPHAS_PAK") == 0);
    assert(getenv("MALPHAS_PAK") == NULL);

    MalphasAndroidApp* app1 = malphas_android_create(NULL, 640u, 360u, NULL, first_pak, NULL);
    assert(app1 != NULL && malphas_android_renderer_status(app1) == 0);
    assert(app_scene_mesh_id(app1) == 1u);
    assert(getenv("MALPHAS_PAK") == NULL);
    malphas_android_destroy(app1);
    assert(getenv("MALPHAS_PAK") == NULL);

    MalphasAndroidApp* app_def = malphas_android_create(NULL, 640u, 360u, NULL, NULL, NULL);
    assert(app_def != NULL && malphas_android_renderer_status(app_def) == 0);
    assert(app_scene_mesh_id(app_def) == 4u); /* distinct default scene (showcase.mpak) */
    assert(getenv("MALPHAS_PAK") == NULL);
    malphas_android_destroy(app_def);
    assert(getenv("MALPHAS_PAK") == NULL);

    /* Without showcase.mpak in cwd, NULL still selects builtin procedural pool and leaves env unset. */
    assert(unlink(showcase_pak) == 0);
    MalphasAndroidApp* app_builtin = malphas_android_create(NULL, 640u, 360u, NULL, NULL, NULL);
    assert(app_builtin != NULL && malphas_android_renderer_status(app_builtin) == 0);
    {
        const MalphasVkRenderer* rb = (const MalphasVkRenderer*)app_builtin->vk_renderer;
        assert(rb->pak_inst_count == 0u && rb->mesh_count == 4u);
        assert(rb->gpu_telemetry.reserved0 == MALPHAS_MESH_POOL_BUILTIN);
    }
    assert(getenv("MALPHAS_PAK") == NULL);
    malphas_android_destroy(app_builtin);

    /* #232 AC 2: MALPHAS_PAK=default.mpak -> failed creation with failed.mpak + missing core ->
     * second.mpak -> NULL (default.mpak). Env remains default.mpak throughout. */
    assert(setenv("MALPHAS_PAK", default_pak, 1) == 0);
    assert(!malphas_android_create(NULL, 640u, 360u, NULL, failed_pak, "/dev/null/no-player.so"));
    assert(getenv("MALPHAS_PAK") != NULL && strcmp(getenv("MALPHAS_PAK"), default_pak) == 0);

    MalphasAndroidApp* app2 = malphas_android_create(NULL, 640u, 360u, NULL, second_pak, NULL);
    assert(app2 != NULL && malphas_android_renderer_status(app2) == 0);
    assert(app_scene_mesh_id(app2) == 3u);
    assert(getenv("MALPHAS_PAK") != NULL && strcmp(getenv("MALPHAS_PAK"), default_pak) == 0);

    /* Concurrent session with NULL resolves MALPHAS_PAK=default.mpak independently of app2. */
    MalphasAndroidApp* app3 = malphas_android_create(NULL, 640u, 360u, NULL, NULL, NULL);
    assert(app3 != NULL && malphas_android_renderer_status(app3) == 0);
    assert(app_scene_mesh_id(app3) == 2u);
    assert(app_scene_mesh_id(app2) == 3u);
    assert(getenv("MALPHAS_PAK") != NULL && strcmp(getenv("MALPHAS_PAK"), default_pak) == 0);
    malphas_android_destroy(app3);
    malphas_android_destroy(app2);
    assert(getenv("MALPHAS_PAK") != NULL && strcmp(getenv("MALPHAS_PAK"), default_pak) == 0);

    /* Windowed path also scopes pak_path per instance without mutating MALPHAS_PAK. */
    int window_sentinel = 1;
    const int prev_android_calls = android_pak_calls;
    MalphasAndroidApp* app_win = malphas_android_create(&window_sentinel, 640u, 360u, NULL, first_pak, NULL);
    assert(app_win != NULL && malphas_android_renderer_status(app_win) == 0);
    assert(android_pak_calls == prev_android_calls + 1);
    assert(app_scene_mesh_id(app_win) == 1u);
    assert(getenv("MALPHAS_PAK") != NULL && strcmp(getenv("MALPHAS_PAK"), default_pak) == 0);
    malphas_android_destroy(app_win);

    /* Restore cwd & environment and clean up temp directory. */
    assert(chdir(orig_cwd) == 0);
    if (had_pak_env) assert(setenv("MALPHAS_PAK", saved_pak, 1) == 0);
    else assert(unsetenv("MALPHAS_PAK") == 0);
    (void)unlink(first_pak);
    (void)unlink(default_pak);
    (void)unlink(second_pak);
    (void)unlink(failed_pak);
    (void)rmdir(assets_dir);
    (void)rmdir(build_dir);
    (void)rmdir(tmp_dir);
    puts("PASS ANDROID PAK | per-instance asset pack scoping, failed init safety and env isolation");
}

static VkResult VK_CALL reload_started(VkDevice dev) {
    (void)dev;
    fputs("FAIL ANDROID RELOAD | pipelines rebuilt while a ray tracing shader is missing\n", stderr);
    exit(1);
}

static void test_reload_keeps_ray_tracing(void) {
    static const char* const present[] = {
        "visibility.vert.spv", "visibility.frag.spv", "visibility_resolve.vert.spv", "visibility_resolve.frag.spv",
        "ui_sdf.vert.spv", "ui_sdf.frag.spv", "sirius_invalidate.comp.spv", "scene_scatter.comp.spv",
        "hiz_build.comp.spv", "cull_hiz_p1.comp.spv", "cull_hiz_p2.comp.spv", "sirius_guide.comp.spv",
        "sirius_guide_commit.comp.spv", "visibility_resolve_voxel.frag.spv",
    };
    static const char* const rt[] = { "sirius_guide_rt.comp.spv", "rt_tlas_instances.comp.spv" };
    const uint32_t spv[5] = { 0x07230203u, 0x00010500u, 0u, 1u, 0u };
    char dir[] = "/tmp/malphas_reload_XXXXXX", path[128];
    assert(mkdtemp(dir) != NULL);
    MalphasVkRenderer r;
    memset(&r, 0, sizeof(r));
    r.device = (VkDevice)0x1; r.rt_enabled = 1u; r.device_wait_idle = reload_started;
    for (size_t i = 0; i < sizeof(present) / sizeof(present[0]) + 2; ++i) {
        const int is_rt = i >= sizeof(present) / sizeof(present[0]);
        const char* name = is_rt ? rt[i - sizeof(present) / sizeof(present[0])] : present[i];
        /* Each ray tracing shader is the only one missing once. */
        if (is_rt) assert(malphas_vk_renderer_reload_shaders(&r, NULL, dir) == -2);
        snprintf(path, sizeof(path), "%s/%s", dir, name);
        FILE* f = fopen(path, "wb");
        assert(f && fwrite(spv, sizeof(spv), 1, f) == 1 && fclose(f) == 0);
    }
    for (size_t i = 0; i < sizeof(present) / sizeof(present[0]) + 2; ++i) {
        const int is_rt = i >= sizeof(present) / sizeof(present[0]);
        snprintf(path, sizeof(path), "%s/%s", dir, is_rt ? rt[i - sizeof(present) / sizeof(present[0])] : present[i]);
        (void)remove(path);
    }
    (void)rmdir(dir);
    puts("PASS ANDROID RELOAD | a missing ray tracing shader keeps the old pipelines");
}

static uint8_t live_handles[8192];
static uint32_t last_handle, handles_made, failing_handle; /* the one to fail, counted from 1 */

static VkResult make_handle(VkHandle64* out) {
    if (++handles_made == failing_handle) return (VkResult)-2;
    assert(++last_handle < sizeof(live_handles));
    live_handles[last_handle] = 1u;
    *out = last_handle;
    return VK_SUCCESS;
}
static void drop_handle(VkHandle64 handle) {
    assert(handle < sizeof(live_handles) && live_handles[handle]);
    live_handles[handle] = 0u;
}
static uint32_t count_live(uint32_t from, uint32_t to) {
    uint32_t n = 0u;
    for (uint32_t i = from; i <= to; ++i) n += live_handles[i];
    return n;
}
static VkResult VK_CALL fake_create_module(VkDevice dev, const VkShaderModuleCreateInfo* ci, const void* a, VkShaderModule* out) {
    (void)dev; (void)ci; (void)a;
    *out = 1u;
    return VK_SUCCESS;
}
static void VK_CALL fake_destroy_module(VkDevice dev, VkShaderModule module, const void* a) { (void)dev; (void)module; (void)a; }
static VkResult VK_CALL fake_create_layout(VkDevice dev, const VkPipelineLayoutCreateInfo* ci, const void* a, VkPipelineLayout* out) {
    (void)dev; (void)ci; (void)a;
    return make_handle(out);
}
static VkResult VK_CALL fake_create_gfx(
    VkDevice dev, VkPipelineCache cache, uint32_t n, const VkGraphicsPipelineCreateInfo* ci, const void* a, VkPipeline* out
) {
    (void)dev; (void)cache; (void)n; (void)ci; (void)a;
    return make_handle(out);
}
static VkResult VK_CALL fake_create_comp(
    VkDevice dev, VkPipelineCache cache, uint32_t n, const VkComputePipelineCreateInfo* ci, const void* a, VkPipeline* out
) {
    (void)dev; (void)cache; (void)n; (void)ci; (void)a;
    return make_handle(out);
}
static void VK_CALL fake_destroy_layout(VkDevice dev, VkPipelineLayout layout, const void* a) { (void)dev; (void)a; drop_handle(layout); }
static void VK_CALL fake_destroy_pipe(VkDevice dev, VkPipeline pipe, const void* a) { (void)dev; (void)a; drop_handle(pipe); }

/* Whichever pipeline or layout fails, also one that a renderer can start without, the old set stays and the new one goes. */
static void test_failed_reload_keeps_the_pipelines(void) {
    static const char* const names[] = {
        "visibility.vert.spv", "visibility.frag.spv", "visibility_resolve.vert.spv", "visibility_resolve.frag.spv",
        "ui_sdf.vert.spv", "ui_sdf.frag.spv", "ui_blur.comp.spv", "scene_scatter.comp.spv", "hiz_build.comp.spv",
        "cull_hiz_p1.comp.spv", "cull_hiz_p2.comp.spv", "sdf_clipmap.comp.spv", "sirius_guide.comp.spv",
        "sirius_guide_commit.comp.spv", "sirius_invalidate.comp.spv", "sirius_light_tiles.comp.spv",
        "sirius_restir.comp.spv", "sirius_temporal.comp.spv", "sirius_denoise.comp.spv", "shadow_ao.comp.spv",
        "shadow_ao_filter.comp.spv", "specular_ssr.comp.spv", "specular_denoise.comp.spv", "forward_alpha.vert.spv",
        "forward_alpha.frag.spv", "motion_gbuf.vert.spv", "motion_gbuf.frag.spv", "half_gbuf.comp.spv",
        "tonemap_post.vert.spv", "tonemap_post.frag.spv", "taa.vert.spv", "taa.frag.spv", "bloom.vert.spv",
        "bloom_down.frag.spv", "bloom_up.frag.spv", "exposure_hist.comp.spv", "exposure_adapt.comp.spv",
        "gpu_swarm_init.comp.spv", "gpu_swarm_step.comp.spv", "skinning.comp.spv", "particles_emit.comp.spv",
        "particles_step.comp.spv", "particles.vert.spv", "particles.frag.spv", "voxel_grid.comp.spv",
        "visibility_resolve_voxel.frag.spv",
    };
    const uint32_t spv[5] = { 0x07230203u, 0x00010500u, 0u, 1u, 0u };
    char dir[] = "/tmp/malphas_reload_XXXXXX", path[128];
    assert(mkdtemp(dir) != NULL);
    for (size_t i = 0u; i < sizeof(names) / sizeof(names[0]); ++i) {
        snprintf(path, sizeof(path), "%s/%s", dir, names[i]);
        FILE* f = fopen(path, "wb");
        assert(f && fwrite(spv, sizeof(spv), 1, f) == 1 && fclose(f) == 0);
    }
    void* renderer = NULL;
    assert(fake_create_mesh_renderer(NULL, &renderer) == 0);
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    r->create_shader_module = fake_create_module; r->destroy_shader_module = fake_destroy_module;
    r->create_pipe_layout   = fake_create_layout; r->destroy_pipe_layout   = fake_destroy_layout;
    r->create_gfx_pipes     = fake_create_gfx;    r->create_comp_pipes     = fake_create_comp;
    r->destroy_pipe         = fake_destroy_pipe;
    assert(malphas_vk_create_pipelines(r, NULL, dir) == 0);
    const uint32_t set = last_handle;
    assert(set > sizeof(names) / sizeof(names[0]) && count_live(1u, last_handle) == set);
    for (failing_handle = 1u; failing_handle <= set; ++failing_handle) {
        handles_made = 0u;
        assert(malphas_vk_renderer_reload_shaders(r, NULL, dir) != 0);
        assert(count_live(1u, set) == set && count_live(set + 1u, last_handle) == 0u);
    }
    handles_made = 0u;
    assert(malphas_vk_renderer_reload_shaders(r, NULL, dir) == 0);
    assert(count_live(1u, set) == 0u && count_live(set + 1u, last_handle) == set);
    malphas_vk_renderer_destroy(r); /* asserts that each field holds a live handle of its own */
    assert(count_live(1u, last_handle) == 0u);
    for (size_t i = 0u; i < sizeof(names) / sizeof(names[0]); ++i) {
        snprintf(path, sizeof(path), "%s/%s", dir, names[i]);
        (void)remove(path);
    }
    (void)rmdir(dir);
    printf("PASS ANDROID RELOAD | %u failures keep the old pipelines\n", set);
}

/* An outdated swapchain is drawn again: the core has already cleared the dirty flags of that frame. */
static void test_step_draws_an_outdated_frame_again(void) {
    static const struct { int32_t rc[2]; uint32_t calls; uint64_t frames; } cases[] = {
        { { 0, 0 }, 1u, 1u }, { { 1, 0 }, 2u, 1u }, { { 1, 1 }, 2u, 0u }, { { -2, 0 }, 1u, 0u },
    };
    probe_rc = 0; fake_renderer_mode = 1; init_rc = tick_rc = 0; tick_mode = 1;
    for (size_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        MalphasAndroidApp* app = malphas_android_create(NULL, 640u, 360u, NULL, NULL, NULL);
        assert(app && app->vk_renderer);
        draw_calls = 0u;
        memcpy(draw_rc, cases[i].rc, sizeof(draw_rc));
        assert(malphas_android_step(app, 0.25f) == cases[i].rc[cases[i].calls - 1u]);
        assert(draw_calls == cases[i].calls && app->frame.frame_index == cases[i].frames);
        malphas_android_destroy(app);
    }
}

static uint32_t images_left, live_images;
static VkFlags used_transform;

static VkResult VK_CALL fake_create_image(VkDevice dev, const VkImageCreateInfo* ci, const void* a, VkImage* out) {
    (void)dev; (void)ci; (void)a;
    if (images_left == 0u) return (VkResult)-2;
    --images_left;
    *out = (VkImage)(uintptr_t)++live_images;
    return VK_SUCCESS;
}
static void VK_CALL fake_destroy_image(VkDevice dev, VkImage image, const void* a) {
    (void)dev; (void)image; (void)a;
    --live_images;
}
static void VK_CALL fake_image_requirements(VkDevice dev, VkImage image, VkMemoryRequirements* req) {
    (void)dev; (void)image;
    req->size = 256u; req->alignment = 64u; req->memoryTypeBits = 1u;
}
static VkResult VK_CALL fake_bind_image(VkDevice dev, VkImage image, VkDeviceMemory mem, VkDeviceSize off) {
    (void)dev; (void)image; (void)mem; (void)off;
    return VK_SUCCESS;
}
static VkResult VK_CALL fake_create_view(VkDevice dev, const VkImageViewCreateInfo* ci, const void* a, VkImageView* out) {
    (void)dev; (void)ci; (void)a;
    *out = (VkImageView)(uintptr_t)1u;
    return VK_SUCCESS;
}
static void VK_CALL fake_destroy_view(VkDevice dev, VkImageView view, const void* a) { (void)dev; (void)view; (void)a; }
static VkResult VK_CALL fake_caps(VkPhysicalDevice phys, VkSurfaceKHR surface, VkSurfaceCapabilitiesKHR* caps) {
    (void)phys; (void)surface;
    memset(caps, 0, sizeof(*caps));
    caps->minImageCount = 2u;
    caps->currentExtent = (VkExtent2D){ 2400u, 1080u };
    caps->maxImageExtent = (VkExtent2D){ 4096u, 4096u };
    caps->supportedTransforms = 0x1u | 0x2u;
    caps->currentTransform = 0x2u; /* A phone held sideways: rotated by 90 degrees */
    return VK_SUCCESS;
}
static VkResult VK_CALL fake_formats(VkPhysicalDevice phys, VkSurfaceKHR surface, uint32_t* n, VkSurfaceFormatKHR* out) {
    (void)phys; (void)surface;
    *n = 1u;
    if (out) out[0] = (VkSurfaceFormatKHR){ VK_FORMAT_R8G8B8A8_UNORM, 0 };
    return VK_SUCCESS;
}
static uint32_t swapchains_left, live_swapchains, live_surfaces, live_semaphores;
static const void* surface_window;

static VkResult VK_CALL fake_swapchain(VkDevice dev, const VkSwapchainCreateInfoKHR* ci, const void* a, VkSwapchainKHR* out) {
    (void)dev; (void)a;
    used_transform = ci->preTransform;
    if (swapchains_left == 0u) return (VkResult)-3;
    --swapchains_left;
    assert(live_surfaces == 1u && ci->surface != 0);
    *out = (VkSwapchainKHR)(uintptr_t)++live_swapchains;
    return VK_SUCCESS;
}
static void VK_CALL fake_destroy_swapchain(VkDevice dev, VkSwapchainKHR swapchain, const void* a) {
    (void)dev; (void)swapchain; (void)a;
    --live_swapchains;
}
static VkResult VK_CALL fake_swap_images(VkDevice dev, VkSwapchainKHR swapchain, uint32_t* n, VkImage* out) {
    (void)dev; (void)swapchain;
    *n = 3u;
    for (uint32_t i = 0u; i < 3u; ++i) out[i] = (VkImage)(uintptr_t)(1000u + i);
    return VK_SUCCESS;
}
static VkResult VK_CALL fake_create_semaphore(VkDevice dev, const VkSemaphoreCreateInfo* ci, const void* a, VkSemaphore* out) {
    (void)dev; (void)ci; (void)a;
    *out = (VkSemaphore)(uintptr_t)++live_semaphores;
    return VK_SUCCESS;
}
static void VK_CALL fake_destroy_semaphore(VkDevice dev, VkSemaphore semaphore, const void* a) {
    (void)dev; (void)semaphore; (void)a;
    --live_semaphores;
}
static void VK_CALL fake_update_sets(
    VkDevice dev, uint32_t writes, const VkWriteDescriptorSet* w, uint32_t copies, const void* c
) {
    (void)dev; (void)writes; (void)w; (void)copies; (void)c;
}
static VkResult VK_CALL fake_create_surface(
    VkInstance instance, const VkAndroidSurfaceCreateInfoKHR* ci, const void* a, VkSurfaceKHR* out
) {
    (void)instance; (void)a;
    surface_window = ci->window;
    if (surface_window == &surface_window) return (VkResult)-1000000001; /* VK_ERROR_NATIVE_WINDOW_IN_USE_KHR */
    *out = (VkSurfaceKHR)(uintptr_t)++live_surfaces;
    return VK_SUCCESS;
}
static void VK_CALL fake_destroy_surface(VkInstance instance, VkSurfaceKHR surface, const void* a) {
    (void)instance; (void)surface; (void)a;
    assert(live_swapchains == 0u);
    --live_surfaces;
}
/* The renderer looks this up in the loader, which is this executable. */
MALPHAS_EXPORT PFN_vkVoidFunction VK_CALL vkGetInstanceProcAddr(VkInstance instance, const char* name) {
    (void)instance;
    PFN_vkVoidFunction fn = NULL;
    PFN_vkCreateAndroidSurfaceKHR create = fake_create_surface;
    if (strcmp(name, "vkCreateAndroidSurfaceKHR") == 0) memcpy(&fn, &create, sizeof(fn));
    return fn;
}

static void use_fake_swapchain(MalphasVkRenderer* r) {
    r->depth_bindless_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    r->create_image = fake_create_image;             r->destroy_image = fake_destroy_image;
    r->create_image_view = fake_create_view;         r->destroy_image_view = fake_destroy_view;
    r->get_img_mem_req = fake_image_requirements;    r->bind_img_mem = fake_bind_image;
    r->get_surf_caps = fake_caps;                    r->get_surf_fmts = fake_formats;
    r->create_swapchain = fake_swapchain;            r->destroy_swapchain = fake_destroy_swapchain;
    r->get_swap_images = fake_swap_images;           r->update_desc_sets = fake_update_sets;
    r->create_semaphore = fake_create_semaphore;     r->destroy_semaphore = fake_destroy_semaphore;
    r->destroy_surface = fake_destroy_surface;
}

static void test_failed_rebuild_leaves_no_half_built_swapchain(void) {
    void* renderer = NULL;
    assert(fake_create_mesh_renderer(NULL, &renderer) == 0);
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    use_fake_swapchain(r);

    MalphasFrameState frame;
    memset(&frame, 0, sizeof(frame));
    for (uint32_t created = 0u; created < 4u; ++created) {
        images_left = created;
        assert(malphas_vk_renderer_resize(r, 64u, 64u) != 0);
        assert(live_images == 0u && r->swap_count == 0u);
        images_left = created; /* The next frame tries again and reports the failure. */
        assert(malphas_vk_renderer_draw_frame(r, &frame, &(MalphasVkCaps){0}, 0u, 0u, 0u, 0u, 64u, 64u, NULL) == -2);
        assert(images_left == 0u && live_images == 0u);
    }

    r->headless = 0u;
    assert(malphas_vk_renderer_resize(r, 64u, 64u) != 0);
    assert(used_transform == 0x1u && r->width == 2400u && r->height == 1080u);
    r->headless = 1u;
    malphas_vk_renderer_destroy(r);
    puts("PASS ANDROID SWAPCHAIN | outdated frames, failed rebuilds and rotated screens");
}

static VkResult VK_CALL fake_create_sampler(VkDevice dev, const VkSamplerCreateInfo* ci, const void* a, VkSampler* out) {
    (void)dev; (void)ci; (void)a;
    *out = (VkSampler)(uintptr_t)1u;
    return VK_SUCCESS;
}
static void VK_CALL fake_destroy_sampler(VkDevice dev, VkSampler sampler, const void* a) { (void)dev; (void)sampler; (void)a; }
static VkResult VK_CALL fake_wait_fences(VkDevice dev, uint32_t n, const VkFence* fences, VkBool32 all, uint64_t ns) {
    (void)dev; (void)n; (void)fences; (void)all; (void)ns;
    return VK_SUCCESS;
}
static uint64_t vram_used(const MalphasVkRenderer* r) {
    MalphasVramStats stats;
    malphas_vram_get_stats(&r->vram, &stats);
    return stats.used_bytes;
}

/* The staging buffer goes once the frame that copies it ends, not with the other frame in flight. */
static void test_atlas_staging_ends_with_its_frame(void) {
    static const uint8_t texels[64 * 64 * 4];
    MalphasVkRuntime rt;
    memset(&rt, 0, sizeof(rt));
    void* renderer = NULL;
    assert(fake_create_mesh_renderer(NULL, &renderer) == 0);
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    use_fake_swapchain(r);
    r->create_sampler = fake_create_sampler; r->destroy_sampler = fake_destroy_sampler;
    r->wait_fences = fake_wait_fences;
    r->rt = &rt;
    images_left = 2u;
    assert(malphas_vk_renderer_upload_ui_atlas(r, texels, 64u, 64u) == 0);
    const uint64_t uploaded = vram_used(r);

    /* What malphas_vk_renderer_draw_frame leaves in frame slot 0 after it submits the copy. */
    r->ui_atlas_upload_pending = 0u; r->ui_atlas_initialized = 1u; r->ui_atlas_copy_slot = 1u;
    r->frame_submitted[0] = r->frame_submitted[1] = 1u;
    assert(malphas_vk_renderer_begin_frame(r, 1u, NULL) == 0);
    assert(r->buf_ui_atlas_staging.mapped && vram_used(r) == uploaded);
    assert(malphas_vk_renderer_begin_frame(r, 2u, NULL) == 0);
    assert(!r->buf_ui_atlas_staging.buf && vram_used(r) + sizeof(texels) / 4u <= uploaded);

    assert(malphas_vk_renderer_upload_ui_atlas(r, texels, 64u, 64u) == 0);
    assert(r->buf_ui_atlas_staging.mapped && vram_used(r) == uploaded);
    malphas_vk_renderer_destroy(r);
    assert(live_images == 0u);
    puts("PASS ANDROID ATLAS | the staging buffer ends with the frame that copies it");
}

static void assert_no_window_resources(void) {
    assert(live_surfaces == 0u && live_swapchains == 0u && live_images == 0u && live_semaphores == 0u);
}

/* Home destroys the window and coming back creates another one. */
static void test_window_detach_keeps_the_core(void) {
    int first_window = 0, second_window = 0;
    probe_rc = 0; fake_renderer_mode = 1; init_rc = tick_rc = 0; tick_mode = 1;
    const int inits = init_count, shutdowns = shutdown_count;

    MalphasAndroidApp* app = malphas_android_create(NULL, 640u, 360u, NULL, NULL, NULL);
    assert(app && malphas_android_detach_window(app) == -1); /* Created without a window */
    assert(malphas_android_attach_window(app, &first_window, 640u, 360u) == -1);
    draw_calls = 0u; draw_rc[0] = 0;
    assert(malphas_android_step(app, 0.25f) == 0 && draw_calls == 1u);

    MalphasVkRenderer* r = (MalphasVkRenderer*)app->vk_renderer;
    use_fake_swapchain(r);
    r->headless = 0u;
    r->rt = &app->vk_rt;
    app->vk_rt.loader_module = dlopen(NULL, RTLD_NOW);
    images_left = 1000u; swapchains_left = 1u;
    assert(malphas_android_attach_window(app, &first_window, 640u, 360u) == 0);
    assert(live_surfaces == 1u && live_swapchains == 1u && r->swap_count == 3u);

    malphas_android_push_touch(app, MALPHAS_TOUCH_DOWN, 4u, 10.0f, 20.0f);
    draw_calls = 0u;
    assert(malphas_android_step(app, 0.25f) == 0 && sim_left_held == 1u);
    const float time = app->frame.time_seconds;

    for (int i = 0; i < 2; ++i) { /* A second detach changes nothing. */
        assert(malphas_android_detach_window(app) == 0);
        assert_no_window_resources();
    }
    draw_calls = 0u;
    assert(malphas_android_resize(app, 360u, 640u) == 0);
    assert(malphas_android_step(app, 0.25f) == 0);
    assert(draw_calls == 0u && app->frame.frame_index == 2u && app->frame.time_seconds == time);

    /* A failed attach leaves nothing behind: first the surface fails, then the swapchain. */
    swapchains_left = 0u;
    assert(malphas_android_attach_window(app, &surface_window, 360u, 640u) == -5);
    assert(strstr(android_log_last, "error -5") != NULL);
    assert(malphas_android_attach_window(app, &second_window, 360u, 640u) == -16);
    assert_no_window_resources();
    assert(malphas_android_step(app, 0.25f) == 0 && app->frame.frame_index == 2u);

    swapchains_left = 2u;
    assert(malphas_android_attach_window(app, &second_window, 800u, 600u) == 0);
    assert(surface_window == &second_window && live_surfaces == 1u && live_swapchains == 1u);
    assert(malphas_android_step(app, 0.25f) == 0);
    assert(last_releases == 1u && last_resizes == 2u && sim_left_held == 0u);
    assert(draw_calls == 1u && app->frame.frame_index == 3u && app->frame.fb_width == 800u);
    assert(app->vk_renderer == r && init_count == inits + 1 && shutdown_count == shutdowns);

    /* A window that replaces the current one without a detach. */
    assert(malphas_android_attach_window(app, &first_window, 800u, 600u) == 0);
    assert(live_surfaces == 1u && live_swapchains == 1u);
    malphas_android_destroy(app);
    assert_no_window_resources();
    assert(shutdown_count == shutdowns + 1);
    puts("PASS ANDROID WINDOW | detach and attach keep the core, its time and its input");
}

static void test_failures_reach_the_log(void) {
    int window = 0;
    probe_rc = 0; fake_renderer_mode = 1; init_rc = tick_rc = 0;
    assert(!malphas_android_create(&window, 640u, 360u, NULL, NULL, "/dev/null/no-player.so"));
    assert(strstr(android_log_last, "no-player.so") != NULL);
    assert(!malphas_android_create(&window, 640u, 360u, NULL, NULL, "libc.so.6"));
    assert(strstr(android_log_last, "malphas_init") != NULL);
    init_rc = -7;
    assert(!malphas_android_create(&window, 640u, 360u, NULL, NULL, NULL));
    assert(strstr(android_log_last, "returned -7") != NULL);
    init_rc = 0;
    /* The renderer writes this one to stderr. */
    MalphasAndroidApp* app = malphas_android_create(&window, 640u, 360u, NULL, "/dev/null/no.mpak", NULL);
    assert(app);
    assert(malphas_vk_load_spv_module((MalphasVkRenderer*)app->vk_renderer, "/dev/null", "no.spv") == 0);
    assert(strstr(android_log_last, "/dev/null/no.spv") != NULL);
    malphas_android_destroy(app);
    puts("PASS ANDROID LOG | core and renderer failures");
}

int main(void) {
    char text[4096];
    uint64_t text_size = 0u;
    /* A sysfs file reports 4096 bytes and has fewer. */
    assert(android_read_file("/sys/devices/system/cpu/online", text, sizeof(text), &text_size) == -4 && text_size > 0u);
    assert(android_read_file(".", text, sizeof(text), &text_size) == -3); /* a folder opens, and its read fails */
    test_reload_keeps_ray_tracing();
    test_failed_reload_keeps_the_pipelines();
    assert(!malphas_android_create(NULL, 640, 360, NULL, NULL, "/dev/null/no-player.so"));
    assert(!malphas_android_create(NULL, 640, 360, NULL, NULL, "libc.so.6"));
    assert(init_count == 0);
    assert(!malphas_android_create(NULL, 640, 360, NULL, NULL, ""));
    assert(init_count == 1 && shutdown_count == 0);
    init_rc = 0;
    MalphasAndroidApp* app = malphas_android_create(NULL, 640, 360, NULL, NULL, NULL);
    assert(app && init_count == 2);
    assert(malphas_android_renderer_status(app) == -5 && headless_calls == 0);
    malphas_android_push_scroll(app, 1.0f, 0.0f);
    assert(malphas_android_step(app, 0.25f) == -2);
    tick_rc = 0;
    assert(malphas_android_step(app, 0.25f) == 0);
    malphas_android_destroy(app);
    assert(shutdown_count == 1);
    /* A window must never fall back to headless, even without Android surface support. */
    assert(!malphas_android_create(&init_count, 640, 360, NULL, NULL, NULL));
    probe_rc = 0;
    assert(!malphas_android_create(&init_count, 640, 360, NULL, NULL, NULL));
    assert(shutdown_count == 3 && headless_calls == 0);
    app = malphas_android_create(NULL, 640, 360, NULL, NULL, NULL);
    assert(app && malphas_android_renderer_status(app) == -7 && headless_calls == 1);
    malphas_android_destroy(app);
    headless_rc = 0; /* A missing handle is never a successful renderer. */
    app = malphas_android_create(NULL, 640, 360, NULL, NULL, NULL);
    assert(app && malphas_android_renderer_status(app) != 0 && headless_calls == 2);
    malphas_android_destroy(app);
    assert(shutdown_count == 5 && malphas_android_renderer_status(NULL) != 0);
    puts("PASS ANDROID LIFECYCLE | core selection, failed init, tick retry, renderer status and shutdown");

    test_touch_ownership_and_cancel_under_load();
    test_scoped_pak_selection();
    test_step_draws_an_outdated_frame_again();
    test_failed_rebuild_leaves_no_half_built_swapchain();
    test_atlas_staging_ends_with_its_frame();
    test_window_detach_keeps_the_core();
    test_failures_reach_the_log();
    return 0;
}
