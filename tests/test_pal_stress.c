#if defined(__linux__) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#endif
#if !defined(_WIN32)
  #if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
    #define _DARWIN_C_SOURCE
  #endif
  #if !defined(_DEFAULT_SOURCE)
    #define _DEFAULT_SOURCE
  #endif
  #if !defined(_POSIX_C_SOURCE)
    #define _POSIX_C_SOURCE 200809L
  #endif
#endif

#include "../pal/malphas_abi.h"
#include "../pal/pal_ai.h"
#include "../pal/vk_skin.h"
#include "../pal/pal_gamepad.h"
#include "../pal/pal_jobs.h"
#include "../pal/vk_internal.h"
#include "stolas_keys.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdalign.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#if !defined(MAP_ANONYMOUS) && defined(MAP_ANON)
  #define MAP_ANONYMOUS MAP_ANON
#endif
#include <time.h>
#include <unistd.h>

extern void* KGEN_CompilerRT_AlignedAlloc(size_t alignment, size_t size);
extern void  KGEN_CompilerRT_AlignedFree(void* ptr);

#define CHECK(cond, msg)                                                           \
    do {                                                                           \
        if (!(cond)) {                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg));      \
            return 1;                                                              \
        }                                                                          \
    } while (0)

/* =========================================================================
 * 1. Compile-Time & Runtime ABI Layout Verification (pal/malphas_abi.h)
 * ========================================================================= */
MALPHAS_STATIC_ASSERT(sizeof(MalphasInputEvent) == 16, "MalphasInputEvent size");
MALPHAS_STATIC_ASSERT(alignof(MalphasInputEvent) == 4, "MalphasInputEvent align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasInputEvent, kind) == 0, "InputEvent.kind");
MALPHAS_STATIC_ASSERT(offsetof(MalphasInputEvent, code) == 4, "InputEvent.code");
MALPHAS_STATIC_ASSERT(offsetof(MalphasInputEvent, x) == 8, "InputEvent.x");
MALPHAS_STATIC_ASSERT(offsetof(MalphasInputEvent, y) == 12, "InputEvent.y");

MALPHAS_STATIC_ASSERT(sizeof(MalphasComponentSchema) == 32, "MalphasComponentSchema size");
MALPHAS_STATIC_ASSERT(alignof(MalphasComponentSchema) == 8, "MalphasComponentSchema align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasComponentSchema, schema_hash) == 0, "Schema.schema_hash");
MALPHAS_STATIC_ASSERT(offsetof(MalphasComponentSchema, type_id) == 8, "Schema.type_id");
MALPHAS_STATIC_ASSERT(offsetof(MalphasComponentSchema, element_size) == 12, "Schema.element_size");
MALPHAS_STATIC_ASSERT(offsetof(MalphasComponentSchema, alignment) == 16, "Schema.alignment");
MALPHAS_STATIC_ASSERT(offsetof(MalphasComponentSchema, flags) == 20, "Schema.flags");
MALPHAS_STATIC_ASSERT(offsetof(MalphasComponentSchema, reserved) == 24, "Schema.reserved");

MALPHAS_STATIC_ASSERT(sizeof(MalphasLightGuideCell) == 32, "MalphasLightGuideCell size");
MALPHAS_STATIC_ASSERT(alignof(MalphasLightGuideCell) == 32, "MalphasLightGuideCell align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasLightGuideCell, key) == 0, "LightGuide.key");
MALPHAS_STATIC_ASSERT(offsetof(MalphasLightGuideCell, sample_count) == 8, "LightGuide.sample_count");
MALPHAS_STATIC_ASSERT(offsetof(MalphasLightGuideCell, frame_age) == 10, "LightGuide.frame_age");
MALPHAS_STATIC_ASSERT(offsetof(MalphasLightGuideCell, bins_u8x16) == 12, "LightGuide.bins_u8x16");
MALPHAS_STATIC_ASSERT(offsetof(MalphasLightGuideCell, radiance_rgb9e5) == 28, "LightGuide.radiance_rgb9e5");

MALPHAS_STATIC_ASSERT(sizeof(MalphasUIPrimitive) == 64, "MalphasUIPrimitive size");
MALPHAS_STATIC_ASSERT(alignof(MalphasUIPrimitive) == 64, "MalphasUIPrimitive align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, rect) == 0, "UI.rect");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, clip_rect) == 16, "UI.clip_rect");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, uv_fp16) == 32, "UI.uv_fp16");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, radii_px) == 40, "UI.radii_px");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, style_u8) == 44, "UI.style_u8");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, bg_rgba8) == 48, "UI.bg_rgba8");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, fg_rgba8) == 52, "UI.fg_rgba8");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, border_rgba8) == 56, "UI.border_rgba8");
MALPHAS_STATIC_ASSERT(offsetof(MalphasUIPrimitive, glyph_or_tex_id) == 60, "UI.glyph_or_tex_id");

MALPHAS_STATIC_ASSERT(sizeof(MalphasVkCaps) == 64, "MalphasVkCaps size");
MALPHAS_STATIC_ASSERT(alignof(MalphasVkCaps) == 64, "MalphasVkCaps align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, api_version) == 0, "VkCaps.api_version");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, hw_ray_query) == 4, "VkCaps.hw_ray_query");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, subgroup_size) == 8, "VkCaps.subgroup_size");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, unified_memory) == 12, "VkCaps.unified_memory");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, vram_bytes) == 16, "VkCaps.vram_bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, picked_entity_id) == 24, "VkCaps.picked_entity_id");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, bda_ui_primitives) == 32, "VkCaps.bda_ui_primitives");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, bda_light_guides) == 40, "VkCaps.bda_light_guides");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, device_name_hash) == 48, "VkCaps.device_name_hash");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, transfer_caps) == 56, "VkCaps.transfer_caps");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, max_gpu_instances) == 60, "VkCaps.max_gpu_instances");

MALPHAS_STATIC_ASSERT(sizeof(MalphasHostIoTable) == 48, "MalphasHostIoTable size");
MALPHAS_STATIC_ASSERT(alignof(MalphasHostIoTable) == 8, "MalphasHostIoTable align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostIoTable, read_file) == 0, "IoTable.read_file");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostIoTable, write_file) == 8, "IoTable.write_file");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostIoTable, audio_table_ptr) == 16, "IoTable.audio_table_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostIoTable, render_table_ptr) == 24, "IoTable.render_table_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostIoTable, stream_table_ptr) == 32, "IoTable.stream_table_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostIoTable, file_table_ptr) == 40, "IoTable.file_table_ptr");
MALPHAS_STATIC_ASSERT(sizeof(MalphasFileTable) == 32, "MalphasFileTable size");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFileTable, save_root) == 24, "FileTable.save_root");
MALPHAS_STATIC_ASSERT(sizeof(MalphasStreamTable) == 40, "MalphasStreamTable size");
MALPHAS_STATIC_ASSERT(offsetof(MalphasStreamTable, ring_depth) == 32, "StreamTable.ring_depth");
MALPHAS_STATIC_ASSERT(offsetof(MalphasStreamTable, backend_kind) == 36, "StreamTable.backend_kind");
MALPHAS_STATIC_ASSERT(sizeof(MalphasAnimClipDesc) == 40, "MalphasAnimClipDesc size");
MALPHAS_STATIC_ASSERT(sizeof(MalphasSkinDesc) == 64, "MalphasSkinDesc size");
MALPHAS_STATIC_ASSERT(offsetof(MalphasSkinDesc, parents_ptr) == 16, "SkinDesc.parents_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasSkinDesc, clip_count) == 40, "SkinDesc.clip_count");
MALPHAS_STATIC_ASSERT(offsetof(MalphasSkinDesc, clips_ptr) == 48, "SkinDesc.clips_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasSkinDesc, morph_weights_ptr) == 56, "SkinDesc.morph_weights_ptr");
MALPHAS_STATIC_ASSERT(sizeof(MalphasHostRenderTable) == 64, "MalphasHostRenderTable size");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostRenderTable, skin_set_palette) == 24, "RenderTable.skin_set_palette");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostRenderTable, skin_generation) == 32, "RenderTable.skin_generation");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostRenderTable, skin_set_morph_weights) == 40, "RenderTable.skin_set_morph_weights");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostRenderTable, import_glb) == 56, "RenderTable.import_glb");
MALPHAS_STATIC_ASSERT(sizeof(MalphasAudioTable) == 64, "MalphasAudioTable size");
MALPHAS_STATIC_ASSERT(sizeof(MalphasAudioTelemetry) == 64, "MalphasAudioTelemetry size");
MALPHAS_STATIC_ASSERT(sizeof(MalphasFdtdBakeDesc) == 64, "MalphasFdtdBakeDesc size");

MALPHAS_STATIC_ASSERT(sizeof(MalphasFrameState) == 192, "MalphasFrameState size");
MALPHAS_STATIC_ASSERT(alignof(MalphasFrameState) == 64, "MalphasFrameState align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, frame_index) == 0, "Frame.frame_index");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, dt_seconds) == 8, "Frame.dt_seconds");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, time_seconds) == 12, "Frame.time_seconds");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, fb_width) == 16, "Frame.fb_width");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, fb_height) == 20, "Frame.fb_height");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, dpi_scale) == 24, "Frame.dpi_scale");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, input_count) == 28, "Frame.input_count");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, mouse_x) == 32, "Frame.mouse_x");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, mouse_y) == 36, "Frame.mouse_y");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, request_idle_wait) == 40, "Frame.request_idle_wait");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ui_primitive_count) == 44, "Frame.ui_primitive_count");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, active_entity_count) == 48, "Frame.active_entity_count");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, sirius_guiding_enabled) == 52, "Frame.sirius_guiding_enabled");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ray_tier) == 56, "Frame.ray_tier");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, frame_flags) == 60, "Frame.frame_flags");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, world_state_ptr) == 64, "Frame.world_state_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, input_events_ptr) == 72, "Frame.input_events_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ui_primitives_ptr) == 80, "Frame.ui_primitives_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, light_guides_ptr) == 88, "Frame.light_guides_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, upload_ring_ptr) == 96, "Frame.upload_ring_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, camera_gpu_ptr) == 104, "Frame.camera_gpu_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, io_table_ptr) == 112, "Frame.io_table_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ui_atlas_rgba_ptr) == 120, "Frame.ui_atlas_rgba_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, upload_ring_capacity) == 128, "Frame.upload_ring_capacity");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, dirty_packet_count) == 132, "Frame.dirty_packet_count");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ui_primitive_capacity) == 136, "Frame.ui_primitive_capacity");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, selected_entity_id) == 140, "Frame.selected_entity_id");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, vp_x) == 144, "Frame.vp_x");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, vp_y) == 148, "Frame.vp_y");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, vp_w) == 152, "Frame.vp_w");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, vp_h) == 156, "Frame.vp_h");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, cursor_shape) == 160, "Frame.cursor_shape");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, key_modifiers) == 164, "Frame.key_modifiers");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, pick_drain_frames) == 168, "Frame.pick_drain_frames");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ui_atlas_dirty) == 172, "Frame.ui_atlas_dirty");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ai_bridge_ptr) == 176, "Frame.ai_bridge_ptr");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, gpu_telemetry_ptr) == 184, "Frame.gpu_telemetry_ptr");
MALPHAS_STATIC_ASSERT(sizeof(MalphasGpuTelemetry) == 128, "MalphasGpuTelemetry size");
MALPHAS_STATIC_ASSERT(alignof(MalphasGpuTelemetry) == 64, "MalphasGpuTelemetry align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasGpuTelemetry, vram_used_bytes) == 64, "GpuTelemetry.vram_used_bytes");
MALPHAS_STATIC_ASSERT(sizeof(MalphasAiStatus) == 64, "MalphasAiStatus size");
MALPHAS_STATIC_ASSERT(sizeof(MalphasAiBridgeTable) == 64, "MalphasAiBridgeTable size");

MALPHAS_STATIC_ASSERT(offsetof(FramePushConstants128GPU, bda_sirius_globals) == 48, "FramePC.bda_sirius_globals");
MALPHAS_STATIC_ASSERT(offsetof(FramePushConstants128GPU, sirius_guiding_enabled) == 88, "FramePC.sirius_guiding_enabled");
MALPHAS_STATIC_ASSERT(sizeof(SiriusGlobalsGPU) == 128, "SiriusGlobalsGPU size");
MALPHAS_STATIC_ASSERT(offsetof(SiriusGlobalsGPU, base_cell_size) == 32, "SiriusGlobals.base_cell_size");
MALPHAS_STATIC_ASSERT(offsetof(SiriusGlobalsGPU, dirty_aabb_count) == 48, "SiriusGlobals.dirty_aabb_count");
MALPHAS_STATIC_ASSERT(offsetof(SiriusGlobalsGPU, origin_x) == 80, "SiriusGlobals.origin_x");
MALPHAS_STATIC_ASSERT(offsetof(SiriusGlobalsGPU, pad) == 112, "SiriusGlobals.pad");

MALPHAS_STATIC_ASSERT(sizeof(MalphasHostTable) == 64, "MalphasHostTable size");
MALPHAS_STATIC_ASSERT(alignof(MalphasHostTable) == 64, "MalphasHostTable align");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, abi_version) == 0, "Host.abi_version");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, platform_id) == 4, "Host.platform_id");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, alloc_pages) == 8, "Host.alloc_pages");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, free_pages) == 16, "Host.free_pages");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, dispatch_jobs) == 24, "Host.dispatch_jobs");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, register_schema) == 32, "Host.register_schema");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, log_msg) == 40, "Host.log_msg");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, vk_caps) == 48, "Host.vk_caps");
MALPHAS_STATIC_ASSERT(offsetof(MalphasHostTable, frame_state) == 56, "Host.frame_state");

typedef struct AbiExpect {
    const char* name;
    size_t      actual_size;
    size_t      expect_size;
    size_t      actual_align;
    size_t      expect_align;
} AbiExpect;

static int test_abi_layouts(void) {
    const AbiExpect table[] = {
        { "MalphasInputEvent",       sizeof(MalphasInputEvent),       16u,  alignof(MalphasInputEvent),       4u  },
        { "MalphasComponentSchema",  sizeof(MalphasComponentSchema),  32u,  alignof(MalphasComponentSchema),  8u  },
        { "MalphasHostIoTable",      sizeof(MalphasHostIoTable),      48u,  alignof(MalphasHostIoTable),      8u  },
        { "MalphasStreamTable",      sizeof(MalphasStreamTable),      40u,  alignof(MalphasStreamTable),      8u  },
        { "MalphasLightGuideCell",   sizeof(MalphasLightGuideCell),   32u,  alignof(MalphasLightGuideCell),   32u },
        { "MalphasUIPrimitive",      sizeof(MalphasUIPrimitive),      64u,  alignof(MalphasUIPrimitive),      64u },
        { "MalphasVkCaps",           sizeof(MalphasVkCaps),           64u,  alignof(MalphasVkCaps),           64u },
        { "MalphasGpuTelemetry",     sizeof(MalphasGpuTelemetry),     128u, alignof(MalphasGpuTelemetry),     64u },
        { "MalphasFrameState",       sizeof(MalphasFrameState),       192u, alignof(MalphasFrameState),       64u },
        { "MalphasHostTable",        sizeof(MalphasHostTable),        64u,  alignof(MalphasHostTable),        64u },
        { "CameraDataGPU",           sizeof(CameraDataGPU),           96u,  alignof(CameraDataGPU),           4u  },
        { "GpuInstanceXform",        sizeof(GpuInstanceXform),        64u,  alignof(GpuInstanceXform),        4u  },
        { "GpuInstanceMeta",         sizeof(GpuInstanceMeta),         16u,  alignof(GpuInstanceMeta),         4u  },
        { "GpuMeshAsset",            sizeof(GpuMeshAsset),            48u,  alignof(GpuMeshAsset),            8u  },
        { "DirtyXformPacket",        sizeof(DirtyXformPacket),        80u,  alignof(DirtyXformPacket),        4u  },
        { "DirtyWorldAabb",          sizeof(DirtyWorldAabb),          32u,  alignof(DirtyWorldAabb),          4u  },
        { "ScatterPushConstantsGPU", sizeof(ScatterPushConstantsGPU), 64u,  alignof(ScatterPushConstantsGPU), 8u  },
        { "SiriusGlobalsGPU",        sizeof(SiriusGlobalsGPU),        128u, alignof(SiriusGlobalsGPU),        8u  },
        { "FramePushConstants128GPU",sizeof(FramePushConstants128GPU),128u, alignof(FramePushConstants128GPU),8u  },
        { "UIPushGPU",               sizeof(UIPushGPU),               32u,  alignof(UIPushGPU),               8u  },
    };
    const size_t n = sizeof(table) / sizeof(table[0]);
    for (size_t i = 0; i < n; ++i) {
        CHECK(table[i].actual_size == table[i].expect_size, table[i].name);
        CHECK(table[i].actual_align == table[i].expect_align, table[i].name);
    }
    CHECK(UI_BUFFER_CAPACITY == 16384u, "UI_BUFFER_CAPACITY must be 16384");
    CHECK(GUIDE_BUFFER_CAP == 65536u, "GUIDE_BUFFER_CAP must be 65536");
    return 0;
}

static int32_t test_posix_read_file(const char* path, void* out_buf, uint64_t max_bytes, uint64_t* out_size) {
    if (!path || path[0] == '\0' || !out_size) return -1;
    *out_size = 0ULL;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) { close(fd); return -1; }
    const uint64_t fsz = (uint64_t)st.st_size;
    *out_size = fsz;
    if (!out_buf) { close(fd); return 0; }
    if (fsz > max_bytes) { close(fd); return -2; }
    uint8_t* dst = (uint8_t*)out_buf;
    uint64_t off = 0ULL;
    while (off < fsz) {
        ssize_t r = read(fd, dst + off, (size_t)(fsz - off));
        if (r < 0) { if (errno == EINTR) continue; close(fd); return -3; }
        if (r == 0) break;
        off += (uint64_t)r;
    }
    close(fd);
    *out_size = off;
    return (off == fsz) ? 0 : -4;
}

static int32_t test_posix_write_file(const char* path, const void* data, uint64_t size_bytes, uint32_t flags) {
    (void)flags;
    if (!path || path[0] == '\0' || (!data && size_bytes > 0ULL)) return -1;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return -1;
    const uint8_t* src = (const uint8_t*)data;
    uint64_t off = 0ULL;
    while (off < size_bytes) {
        ssize_t w = write(fd, src + off, (size_t)(size_bytes - off));
        if (w < 0) { if (errno == EINTR) continue; close(fd); return -2; }
        off += (uint64_t)w;
    }
    return (close(fd) == 0) ? 0 : -3;
}

static int test_keys_and_io_table(void) {
    const struct { uint32_t ev; uint32_t key; uint32_t ch_lo; uint32_t ch_hi; } cases[] = {
        { 1u,   MALPHAS_KEY_ESC,       0u,            0u           },
        { 28u,  MALPHAS_KEY_ENTER,     0u,            0u           },
        { 14u,  MALPHAS_KEY_BACKSPACE, 0u,            0u           },
        { 111u, MALPHAS_KEY_DELETE,    0u,            0u           },
        { 15u,  MALPHAS_KEY_TAB,       0u,            0u           },
        { 57u,  MALPHAS_KEY_SPACE,     (uint32_t)' ', (uint32_t)' '},
        { 105u, MALPHAS_KEY_LEFT,      0u,            0u           },
        { 106u, MALPHAS_KEY_RIGHT,     0u,            0u           },
        { 103u, MALPHAS_KEY_UP,        0u,            0u           },
        { 108u, MALPHAS_KEY_DOWN,      0u,            0u           },
        { 102u, MALPHAS_KEY_HOME,      0u,            0u           },
        { 107u, MALPHAS_KEY_END,       0u,            0u           },
        { 30u,  (uint32_t)'A',         (uint32_t)'a', (uint32_t)'A'},
        { 38u,  (uint32_t)'L',         (uint32_t)'l', (uint32_t)'L'},
        { 49u,  (uint32_t)'N',         (uint32_t)'n', (uint32_t)'N'},
        { 2u,   (uint32_t)'1',         (uint32_t)'1', (uint32_t)'!'},
        { 12u,  MALPHAS_KEY_NONE,      (uint32_t)'-', (uint32_t)'_'},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        CHECK(stolas_evdev_to_key(cases[i].ev) == cases[i].key, "evdev key mismatch");
        CHECK(stolas_evdev_to_ascii(cases[i].ev, 0u) == cases[i].ch_lo, "evdev ascii lo mismatch");
        CHECK(stolas_evdev_to_ascii(cases[i].ev, 1u) == cases[i].ch_hi, "evdev ascii hi mismatch");
    }
    CHECK(stolas_evdev_mod_bit(42u) == MALPHAS_MOD_SHIFT, "left shift mod");
    CHECK(stolas_evdev_mod_bit(29u) == MALPHAS_MOD_CTRL,  "left ctrl mod");
    CHECK(stolas_evdev_mod_bit(56u) == MALPHAS_MOD_ALT,   "left alt mod");

    MalphasHostIoTable io = { test_posix_read_file, test_posix_write_file, 0ULL, 0ULL, 0ULL, 0ULL };
    char tmp_path[128];
    snprintf(tmp_path, sizeof(tmp_path), "/tmp/malphas_pal_io_test_%d.bin", (int)getpid());
    const uint8_t payload[16] = { 0x4Du,0x50u,0x41u,0x4Bu,0u,1u,2u,3u,0xFEu,0xEDu,0xFAu,0xCEu,9u,8u,7u,6u };
    CHECK(io.write_file(tmp_path, payload, sizeof(payload), 0u) == 0, "io.write_file failed");

    uint64_t qsz = 0ULL;
    CHECK(io.read_file(tmp_path, NULL, 0ULL, &qsz) == 0 && qsz == sizeof(payload), "io.read_file size query");
    uint8_t tiny[4];
    CHECK(io.read_file(tmp_path, tiny, sizeof(tiny), &qsz) == -2, "io.read_file overflow rejection");
    uint8_t back[32];
    memset(back, 0, sizeof(back));
    CHECK(io.read_file(tmp_path, back, sizeof(back), &qsz) == 0 && qsz == sizeof(payload), "io.read_file readback");
    CHECK(memcmp(back, payload, sizeof(payload)) == 0, "io.read_file byte parity");
    unlink(tmp_path);
    CHECK(io.read_file(tmp_path, back, sizeof(back), &qsz) < 0, "io.read_file missing file");
    return 0;
}

/* packages/input/input.mojo repeats these numbers, because a package cannot import the ABI. */
MALPHAS_STATIC_ASSERT(MALPHAS_EVENT_GAMEPAD_BTN == 9u && MALPHAS_EVENT_GAMEPAD_AXIS == 10u && MALPHAS_EVENT_GAMEPAD_CONN == 11u,
                      "gamepad event kinds");
MALPHAS_STATIC_ASSERT(MALPHAS_EVENT_POINTER_DELTA == 12u, "captured motion event kind");
MALPHAS_STATIC_ASSERT(MALPHAS_PAD_BTN_A == 0u && MALPHAS_PAD_BTN_Y == 3u && MALPHAS_PAD_BTN_START == 7u &&
                      MALPHAS_PAD_BTN_RS == 10u && MALPHAS_PAD_BTN_RIGHT == 14u && MALPHAS_PAD_BTN_COUNT == 15u, "gamepad buttons");
MALPHAS_STATIC_ASSERT(MALPHAS_PAD_AXIS_LX == 0u && MALPHAS_PAD_AXIS_RY == 3u && MALPHAS_PAD_AXIS_RT == 5u &&
                      MALPHAS_PAD_AXIS_COUNT == 6u && MALPHAS_PAD_MAX_DEVICES == 4u, "gamepad axes");

static int test_gamepad_events(void) {
    CHECK(stolas_pad_normalize_stick(1000, -32768, 32767, 0.15f) == 0.0f, "stick at rest");
    CHECK(stolas_pad_normalize_stick(32767, -32768, 32767, 0.15f) == 1.0f, "stick at full travel");

    /* One pad connects with A and the left stick held, then leaves. The other one stays. */
    StolasPadState prev = { 0 }, next = { 1u, 1u << MALPHAS_PAD_BTN_A, { 0.0f } };
    next.axes[MALPHAS_PAD_AXIS_LY] = -0.75f;
    MalphasInputEvent evs[8];
    uint32_t n = stolas_pad_diff_state(2u, &prev, &next, evs, 8u);
    CHECK(n == 3u && evs[0].kind == MALPHAS_EVENT_GAMEPAD_CONN && evs[0].code == 2u, "connect comes first");
    CHECK(evs[1].kind == MALPHAS_EVENT_GAMEPAD_BTN && evs[1].code == MALPHAS_PAD_BTN_A && evs[1].x == 1.0f && evs[1].y == 2.0f, "press");
    CHECK(evs[2].kind == MALPHAS_EVENT_GAMEPAD_AXIS && evs[2].code == MALPHAS_PAD_AXIS_LY && evs[2].x == -0.75f && evs[2].y == 2.0f, "axis");
    CHECK(malphas_gamepad_connected(1u, evs, n) == 5u, "two pads connected");

    memset(&next, 0, sizeof(next));
    n = stolas_pad_diff_state(2u, &prev, &next, evs, 8u);
    CHECK(n == 3u && evs[0].x == 0.0f && evs[1].x == 0.0f && evs[2].x == 0.0f, "disconnect releases the pad");
    CHECK(malphas_gamepad_connected(5u, evs, n) == 1u, "one pad left");

    /* Headless hosts pass NULL. The poll of a real host opens the evdev nodes, and ASan checks that it frees all. */
    CHECK(stolas_gamepad_poll(NULL, evs, 8u) == 0u, "poll without a host");
    stolas_gamepad_destroy(NULL);
    StolasGamepadHost* pads = stolas_gamepad_create();
    CHECK(pads != NULL && stolas_gamepad_poll(pads, evs, 8u) <= 8u, "poll the pads of this machine");
    stolas_gamepad_destroy(pads);
    return 0;
}

/* =========================================================================
 * 2. Lock-Free JobPool Stress & Dekker Spin-Then-Park Verification
 * ========================================================================= */
typedef struct JobStressCtx {
    uint8_t*         visited;
    uint32_t         max_wid;
    _Atomic uint64_t sum;
    _Atomic uint64_t batches_run;
    _Atomic uint32_t bad_worker_id;
    _Atomic uint32_t workers_seen_mask;
} JobStressCtx;

static void stress_job_fn(void* raw_ctx, uint32_t begin, uint32_t end, uint32_t worker_id) {
    JobStressCtx* ctx = (JobStressCtx*)raw_ctx;
    if (worker_id > ctx->max_wid || worker_id >= MALPHAS_JOB_POOL_MAX_THREADS) {
        atomic_fetch_add_explicit(&ctx->bad_worker_id, 1u, memory_order_relaxed);
    }
    if (worker_id < 32u) {
        atomic_fetch_or_explicit(&ctx->workers_seen_mask, 1u << worker_id, memory_order_relaxed);
    }
    uint64_t local_sum = 0ULL;
    for (uint32_t i = begin; i < end; ++i) {
        ctx->visited[i] += 1u;
        local_sum += (uint64_t)(i + 1u);
    }
    atomic_fetch_add_explicit(&ctx->sum, local_sum, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->batches_run, 1ULL, memory_order_relaxed);
}

static uint32_t popcount_u32(uint32_t x) {
    uint32_t n = 0u;
    while (x != 0u) {
        n += x & 1u;
        x >>= 1u;
    }
    return n;
}

static uint32_t expected_auto_workers(void) {
    int64_t ncpu = malphas_detect_cpu_count();
    if (ncpu >= (int64_t)MALPHAS_JOB_POOL_MAX_THREADS) {
        return MALPHAS_JOB_POOL_MAX_WORKERS;
    }
    return (ncpu > 1) ? (uint32_t)(ncpu - 1) : 1u;
}

static void sleep_ms(uint32_t ms) {
    struct timespec ts;
    ts.tv_sec  = (time_t)(ms / 1000u);
    ts.tv_nsec = (long)(ms % 1000u) * 1000000L;
    nanosleep(&ts, NULL);
}

static void restore_max_threads_env(int had_env, const char* saved_env) {
    if (had_env) {
        setenv("MALPHAS_MAX_THREADS", saved_env, 1);
    } else {
        unsetenv("MALPHAS_MAX_THREADS");
    }
}

static int run_single_dispatch_check(
    uint32_t item_count, uint32_t grain_size, uint32_t expected_max_wid,
    uint8_t* scratch, uint64_t* total_items_out, uint32_t* seen_mask_out
) {
    memset(scratch, 0, (size_t)item_count);
    JobStressCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.visited = scratch;
    ctx.max_wid = expected_max_wid;
    atomic_init(&ctx.sum, 0ULL);
    atomic_init(&ctx.batches_run, 0ULL);
    atomic_init(&ctx.bad_worker_id, 0u);
    atomic_init(&ctx.workers_seen_mask, 0u);

    void* fn_ptr = NULL;
    MalphasJobFn fn = stress_job_fn;
    memcpy(&fn_ptr, &fn, sizeof(fn_ptr));
    malphas_job_pool_dispatch(fn_ptr, &ctx, item_count, grain_size);

    const uint64_t expected_sum = ((uint64_t)item_count * (uint64_t)(item_count + 1u)) / 2ULL;
    const uint32_t seen_mask = atomic_load(&ctx.workers_seen_mask);
    const uint32_t valid_mask = (1u << MALPHAS_JOB_POOL_MAX_THREADS) - 1u;
    CHECK(atomic_load(&ctx.bad_worker_id) == 0u, "worker_id out of range (< 16)");
    CHECK((seen_mask & ~valid_mask) == 0u, "worker_id >= 16 bit observed");
    CHECK(atomic_load(&ctx.sum) == expected_sum, "exact atomic sum mismatch");
    for (uint32_t i = 0; i < item_count; ++i) {
        if (scratch[i] != 1u) {
            fprintf(stderr, "FAIL: item %u visited %u times (N=%u, grain=%u)\n",
                    i, (unsigned)scratch[i], item_count, grain_size);
            return 1;
        }
    }
    if (seen_mask_out) {
        *seen_mask_out |= seen_mask;
    }
    *total_items_out += (uint64_t)item_count;
    return 0;
}

typedef struct EnvClampCase {
    const char* env_val;
    uint32_t    expect_workers;
} EnvClampCase;

static int test_job_pool_env_clamping(
    uint8_t* scratch, uint64_t* total_items_out, uint32_t* out_cases
) {
    malphas_job_pool_shutdown();
    const uint32_t auto_w = expected_auto_workers();
    const EnvClampCase cases[] = {
        { "0",                               0u                           },
        { "-7",                              0u                           },
        { "1",                               0u                           },
        { "2",                               1u                           },
        { "4",                               3u                           },
        { "6",                               5u                           },
        { "16",                              MALPHAS_JOB_POOL_MAX_WORKERS },
        { "32",                              MALPHAS_JOB_POOL_MAX_WORKERS },
        { "99999999999999999999999999999",   MALPHAS_JOB_POOL_MAX_WORKERS },
        { "-99999999999999999999999999999",  0u                           },
        { "invalid",                         auto_w                       },
        { "",                                auto_w                       },
        { NULL,                              auto_w                       },
    };
    const size_t n = sizeof(cases) / sizeof(cases[0]);
    for (size_t ci = 0; ci < n; ++ci) {
        if (cases[ci].env_val != NULL) {
            CHECK(setenv("MALPHAS_MAX_THREADS", cases[ci].env_val, 1) == 0, "setenv MALPHAS_MAX_THREADS");
        } else {
            CHECK(unsetenv("MALPHAS_MAX_THREADS") == 0, "unsetenv MALPHAS_MAX_THREADS");
        }
        malphas_job_pool_init();
        const uint32_t w = malphas_job_pool_worker_count();
        if (w != cases[ci].expect_workers) {
            fprintf(stderr, "FAIL: MALPHAS_MAX_THREADS='%s' got %u workers, expected %u\n",
                    cases[ci].env_val ? cases[ci].env_val : "<unset>", w, cases[ci].expect_workers);
            malphas_job_pool_shutdown();
            return 1;
        }
        CHECK(w <= MALPHAS_JOB_POOL_MAX_WORKERS, "worker_count exceeded MALPHAS_JOB_POOL_MAX_WORKERS");
        uint32_t mask = 0u;
        if (run_single_dispatch_check(4096u, 32u, w, scratch, total_items_out, &mask) != 0) {
            malphas_job_pool_shutdown();
            return 1;
        }
        if (w == 0u) {
            CHECK(mask == 1u, "single-thread mode must only use worker_id 0");
        }
        malphas_job_pool_shutdown();
        CHECK(malphas_job_pool_worker_count() == 0u, "worker_count after shutdown must be 0");
    }
    *out_cases = (uint32_t)n;
    return 0;
}

static int test_job_pool_stress(
    uint64_t* out_total_jobs,
    uint32_t* out_parked_wakeups,
    uint32_t* out_workers_seen,
    uint32_t* out_env_cases
) {
    char saved_env[128];
    int had_env = 0;
    const char* orig_env = getenv("MALPHAS_MAX_THREADS");
    if (orig_env) {
        snprintf(saved_env, sizeof(saved_env), "%s", orig_env);
        had_env = 1;
    }

    const uint32_t max_n = 131072u;
    uint8_t* scratch = (uint8_t*)malloc(max_n);
    CHECK(scratch != NULL, "malloc scratch");

    uint64_t total_jobs = 0ULL;
    uint32_t env_cases = 0u;
    if (test_job_pool_env_clamping(scratch, &total_jobs, &env_cases) != 0) {
        restore_max_threads_env(had_env, saved_env);
        free(scratch);
        return 1;
    }
#if defined(__linux__) && defined(CPU_COUNT)
    {
        cpu_set_t orig_set, sub_set;
        CPU_ZERO(&orig_set);
        CPU_ZERO(&sub_set);
        if (sched_getaffinity(0, sizeof(orig_set), &orig_set) == 0 && CPU_COUNT(&orig_set) >= 4) {
            int picked = 0;
            for (int c = 0; c < CPU_SETSIZE && picked < 3; ++c) {
                if (CPU_ISSET(c, &orig_set)) {
                    CPU_SET(c, &sub_set);
                    ++picked;
                }
            }
            if (picked == 3 && sched_setaffinity(0, sizeof(sub_set), &sub_set) == 0) {
                unsetenv("MALPHAS_MAX_THREADS");
                malphas_job_pool_init();
                const uint32_t aw = malphas_job_pool_worker_count();
                malphas_job_pool_shutdown();
                const int restored = sched_setaffinity(0, sizeof(orig_set), &orig_set);
                if (restored != 0 || aw != 2u) {
                    fprintf(stderr, "FAIL: affinity mask 3 CPUs got %u workers (expected 2, restore=%d)\n", aw, restored);
                    restore_max_threads_env(had_env, saved_env);
                    free(scratch);
                    return 1;
                }
            }
        }
    }
#endif

    /* Exercise full 16-thread pool (auto-detected on >=16-core hosts, pinned on smaller CI runners) */
    if (expected_auto_workers() == MALPHAS_JOB_POOL_MAX_WORKERS) {
        unsetenv("MALPHAS_MAX_THREADS");
    } else {
        setenv("MALPHAS_MAX_THREADS", "16", 1);
    }

    malphas_job_pool_init();
    const uint32_t workers = malphas_job_pool_worker_count();
    if (workers != MALPHAS_JOB_POOL_MAX_WORKERS) {
        fprintf(stderr, "FAIL: expected %u workers (16 threads), got %u\n",
                MALPHAS_JOB_POOL_MAX_WORKERS, workers);
        malphas_job_pool_shutdown();
        restore_max_threads_env(had_env, saved_env);
        free(scratch);
        return 1;
    }

    /* Null / zero-item edge cases must be safe no-ops */
    malphas_job_pool_dispatch(NULL, NULL, 100u, 8u);
    void* fn_ptr = NULL;
    MalphasJobFn fn = stress_job_fn;
    memcpy(&fn_ptr, &fn, sizeof(fn_ptr));
    malphas_job_pool_dispatch(fn_ptr, NULL, 0u, 8u);

    uint32_t all_seen_mask = 0u;

    /* Table-driven matrix of mixed batch sizes (1, 13, 256, 8192, 131072) and grain sizes */
    const uint32_t sizes[]  = { 1u, 13u, 256u, 8192u, 131072u };
    const uint32_t grains[] = { 0u, 1u, 3u, 16u, 64u, 257u, 4096u };
    for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); ++si) {
        for (size_t gi = 0; gi < sizeof(grains) / sizeof(grains[0]); ++gi) {
            if (sizes[si] >= 131072u && grains[gi] == 1u) continue; /* keep sanitizer runtime snappy */
            if (run_single_dispatch_check(sizes[si], grains[gi], workers, scratch, &total_jobs, &all_seen_mask) != 0) {
                malphas_job_pool_shutdown();
                restore_max_threads_env(had_env, saved_env);
                free(scratch);
                return 1;
            }
        }
    }

    /* At grain 0 the first min(N, 16) threads get one share each, whatever the others do */
    const uint32_t share_counts[] = { 2u, 3u, 4u, 8u, 15u, 16u, 17u, 256u };
    for (size_t si = 0; si < sizeof(share_counts) / sizeof(share_counts[0]); ++si) {
        const uint32_t n = share_counts[si];
        const uint32_t threads = n < MALPHAS_JOB_POOL_MAX_THREADS ? n : MALPHAS_JOB_POOL_MAX_THREADS;
        uint32_t seen = 0u;
        const int failed = run_single_dispatch_check(n, 0u, threads - 1u, scratch, &total_jobs, &seen);
        if (failed || seen != (1u << threads) - 1u) {
            fprintf(stderr, "FAIL: %u items at grain 0 ran on workers 0x%x, expected 0..%u\n", n, seen, threads - 1u);
            malphas_job_pool_shutdown();
            restore_max_threads_env(had_env, saved_env);
            free(scratch);
            return 1;
        }
    }

    /* Sustained 16-thread large sweeps to push total verified items well past >2M */
    const uint32_t sweep_grains[] = { 64u, 128u, 256u, 512u };
    for (uint32_t wave = 0u; wave < 12u; ++wave) {
        const uint32_t g = sweep_grains[wave % (sizeof(sweep_grains) / sizeof(sweep_grains[0]))];
        if (run_single_dispatch_check(131072u, g, workers, scratch, &total_jobs, &all_seen_mask) != 0) {
            malphas_job_pool_shutdown();
            restore_max_threads_env(had_env, saved_env);
            free(scratch);
            return 1;
        }
    }

    /* Repeated burst / idle-park / Dekker wakeup cycles across all 15 workers */
    uint32_t parked_wakeups = 0u;
    for (uint32_t cycle = 0u; cycle < 24u; ++cycle) {
        for (uint32_t wait_try = 0u; wait_try < 200u; ++wait_try) {
            if (malphas_job_pool_sleeping_count() == workers) break;
            sleep_ms(1u);
        }
        if (malphas_job_pool_sleeping_count() > 0u) {
            ++parked_wakeups;
        }
        for (uint32_t burst = 0u; burst < 12u; ++burst) {
            const uint32_t n = (burst % 4u == 0u) ? 8192u :
                               ((burst % 4u == 1u) ? 256u : ((burst % 4u == 2u) ? 13u : 1u));
            const uint32_t g = (burst % 3u == 0u) ? 16u : ((burst % 3u == 1u) ? 7u : 1u);
            if (run_single_dispatch_check(n, g, workers, scratch, &total_jobs, &all_seen_mask) != 0) {
                malphas_job_pool_shutdown();
                restore_max_threads_env(had_env, saved_env);
                free(scratch);
                return 1;
            }
        }
    }
    if (parked_wakeups < 12u) {
        malphas_job_pool_shutdown();
        restore_max_threads_env(had_env, saved_env);
        free(scratch);
        CHECK(0, "workers never entered Dekker spin-then-park sleep");
    }

    /* Shutdown + clean lazy re-initialization cycle */
    malphas_job_pool_shutdown();
    if (malphas_job_pool_worker_count() != 0u) {
        restore_max_threads_env(had_env, saved_env);
        free(scratch);
        CHECK(0, "worker_count after shutdown must be 0");
    }
    if (run_single_dispatch_check(16384u, 64u, workers, scratch, &total_jobs, &all_seen_mask) != 0) {
        malphas_job_pool_shutdown();
        restore_max_threads_env(had_env, saved_env);
        free(scratch);
        return 1;
    }
    const uint32_t reinit_workers = malphas_job_pool_worker_count();
    malphas_job_pool_shutdown();
    restore_max_threads_env(had_env, saved_env);
    free(scratch);

    CHECK(reinit_workers == workers, "worker_count after re-init mismatch");
    CHECK(total_jobs > 2000000ULL, "expected > 2,000,000 verified items executed");
    const uint32_t workers_seen = popcount_u32(all_seen_mask);
    CHECK(workers_seen >= 2u, "expected multiple threads participating across 16-thread pool");

    *out_total_jobs     = total_jobs;
    *out_parked_wakeups = parked_wakeups;
    *out_workers_seen   = workers_seen;
    *out_env_cases      = env_cases;
    return 0;
}

/* =========================================================================
 * 3. Page Allocator (mmap/munmap 4 KiB & 64 KiB) + KGEN Aligned Alloc Stress
 * ========================================================================= */
static void* pal_alloc_pages_aligned(uint64_t size_bytes, uint32_t align_bytes, void** out_raw, uint64_t* out_raw_size) {
    const uint64_t page_sz = (uint64_t)sysconf(_SC_PAGESIZE);
    const uint64_t eff_align = (align_bytes > page_sz) ? (uint64_t)align_bytes : page_sz;
    if (eff_align <= page_sz) {
        void* p = mmap(NULL, (size_t)size_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) return NULL;
        *out_raw      = p;
        *out_raw_size = size_bytes;
        return p;
    }
    const uint64_t map_size = size_bytes + eff_align;
    void* raw = mmap(NULL, (size_t)map_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (raw == MAP_FAILED) return NULL;
    uintptr_t base    = (uintptr_t)raw;
    uintptr_t aligned = (base + (uintptr_t)(eff_align - 1ULL)) & ~(uintptr_t)(eff_align - 1ULL);
    *out_raw      = raw;
    *out_raw_size = map_size;
    return (void*)aligned;
}

static int test_page_and_kgen_allocators(void) {
    const uint64_t page_sizes[]  = { 4096ULL, 16384ULL, 65536ULL, 262144ULL, 1048576ULL };
    const uint32_t page_aligns[] = { 4096u, 65536u };

    for (uint32_t round = 0u; round < 16u; ++round) {
        for (size_t si = 0; si < sizeof(page_sizes) / sizeof(page_sizes[0]); ++si) {
            for (size_t ai = 0; ai < sizeof(page_aligns) / sizeof(page_aligns[0]); ++ai) {
                const uint64_t sz = page_sizes[si];
                const uint32_t al = page_aligns[ai];
                void* raw = NULL;
                uint64_t raw_sz = 0ULL;
                uint8_t* p = (uint8_t*)pal_alloc_pages_aligned(sz, al, &raw, &raw_sz);
                CHECK(p != NULL, "mmap page allocation failed");
                CHECK((((uintptr_t)p) & (uintptr_t)(al - 1u)) == 0u, "mmap page alignment violated");
                CHECK(p[0] == 0u && p[sz - 1ULL] == 0u, "MAP_ANONYMOUS must be zero-initialized");
                const uint8_t tag = (uint8_t)(0xA5u ^ (round + si + ai));
                p[0]           = tag;
                p[sz / 2ULL]   = (uint8_t)(tag ^ 0x5Au);
                p[sz - 1ULL]   = (uint8_t)(tag ^ 0xFFu);
                CHECK(p[0] == tag && p[sz / 2ULL] == (uint8_t)(tag ^ 0x5Au) && p[sz - 1ULL] == (uint8_t)(tag ^ 0xFFu),
                      "mmap readback corrupted");
                CHECK(munmap(raw, (size_t)raw_sz) == 0, "munmap failed");
            }
        }
    }

    /* KGEN_CompilerRT_AlignedAlloc / AlignedFree stress under ASan/UBSan */
    KGEN_CompilerRT_AlignedFree(NULL);

    const size_t kgen_aligns[] = { 0u, 1u, 8u, 16u, 32u, 64u, 128u, 256u, 512u, 4096u, 65536u };
    const size_t kgen_sizes[]  = { 0u, 1u, 7u, 63u, 64u, 65u, 255u, 4096u, 65536u };
    const size_t na = sizeof(kgen_aligns) / sizeof(kgen_aligns[0]);
    const size_t ns = sizeof(kgen_sizes) / sizeof(kgen_sizes[0]);
    const size_t total_slots = na * ns;

    uint8_t** ptrs  = (uint8_t**)calloc(total_slots, sizeof(uint8_t*));
    size_t*   sizes = (size_t*)calloc(total_slots, sizeof(size_t));
    uint8_t*  tags  = (uint8_t*)calloc(total_slots, sizeof(uint8_t));
    CHECK(ptrs && sizes && tags, "calloc slot table");

    for (uint32_t pass = 0u; pass < 8u; ++pass) {
        size_t idx = 0u;
        for (size_t ai = 0; ai < na; ++ai) {
            for (size_t si = 0; si < ns; ++si) {
                const size_t req_al = kgen_aligns[ai];
                const size_t req_sz = kgen_sizes[si];
                const size_t eff_al = req_al < 64u ? 64u : req_al;
                uint8_t* mem = (uint8_t*)KGEN_CompilerRT_AlignedAlloc(req_al, req_sz);
                CHECK(mem != NULL, "KGEN_CompilerRT_AlignedAlloc returned NULL");
                CHECK((((uintptr_t)mem) & (eff_al - 1u)) == 0u, "KGEN alignment mismatch");
                const uint8_t tag = (uint8_t)((idx * 37u + pass * 13u + 7u) & 0xFFu);
                if (req_sz > 0u) {
                    memset(mem, tag, req_sz);
                } else {
                    mem[0] = tag; /* shim guarantees >= 64B even when size == 0 */
                }
                ptrs[idx]  = mem;
                sizes[idx] = req_sz;
                tags[idx]  = tag;
                ++idx;
            }
        }
        /* Verify integrity & free in pseudo-shuffled order */
        for (size_t step = 0; step < total_slots; ++step) {
            const size_t k = (step * 29u + pass) % total_slots;
            const size_t sz = sizes[k];
            const uint8_t tag = tags[k];
            if (sz > 0u) {
                CHECK(ptrs[k][0] == tag && ptrs[k][sz - 1u] == tag, "KGEN block corrupted");
            } else {
                CHECK(ptrs[k][0] == tag, "KGEN zero-size block corrupted");
            }
            KGEN_CompilerRT_AlignedFree(ptrs[k]);
            ptrs[k] = NULL;
        }
    }

    free(ptrs);
    free(sizes);
    free(tags);
    return 0;
}

typedef struct IpcClientReq {
    char sock_path[128];
    char req_line[256];
    char resp_line[512];
    int  ok;
} IpcClientReq;

static void* ipc_client_thread(void* arg) {
    IpcClientReq* r = (IpcClientReq*)arg;
    r->ok = 0;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NULL;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", r->sock_path);
    if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) == 0) {
        ssize_t w = write(fd, r->req_line, strlen(r->req_line));
        (void)w;
        size_t n = 0u;
        while (n + 1u < sizeof(r->resp_line)) {
            ssize_t k = read(fd, r->resp_line + n, sizeof(r->resp_line) - 1u - n);
            if (k <= 0) break;
            n += (size_t)k;
            r->resp_line[n] = '\0';
            if (strchr(r->resp_line, '\n') != NULL) break;
        }
        r->ok = (n > 0u) ? 1 : 0;
    }
    close(fd);
    return NULL;
}

static int test_ai_runtime_and_ipc(void) {
    char ws_dir[128], sock_path[128];
    snprintf(ws_dir, sizeof(ws_dir), "/tmp/malphas_ai_ws_%d", (int)getpid());
    snprintf(sock_path, sizeof(sock_path), "/tmp/malphas_ai_test_%d.sock", (int)getpid());
    (void)mkdir(ws_dir, 0700);

    /* 1. Hardened workspace path sandbox: blocks .., absolute, .git/, dangling symlinks; allows foo..bar.txt */
    char abs_p[512], res[2048];
    CHECK(pal_ai_resolve_workspace_path(ws_dir, "../etc/passwd", abs_p, (uint32_t)sizeof(abs_p)) == 0, "traversal blocked");
    CHECK(pal_ai_resolve_workspace_path(ws_dir, "/etc/passwd", abs_p, (uint32_t)sizeof(abs_p)) == 0, "absolute blocked");
    CHECK(pal_ai_resolve_workspace_path(ws_dir, ".git/config", abs_p, (uint32_t)sizeof(abs_p)) == 0, ".git blocked");
    CHECK(pal_ai_resolve_workspace_path(ws_dir, "sub/.GIT/hooks/pre-commit", abs_p, (uint32_t)sizeof(abs_p)) == 0, ".GIT blocked");
    CHECK(pal_ai_resolve_workspace_path(ws_dir, "foo..bar.txt", abs_p, (uint32_t)sizeof(abs_p)) == 1, "double-dot filename allowed");
    char dlink[256];
    snprintf(dlink, sizeof(dlink), "%s/escape_link", ws_dir);
    (void)symlink("/tmp/malphas_nonexistent_outside_target", dlink);
    CHECK(pal_ai_resolve_workspace_path(ws_dir, "escape_link", abs_p, (uint32_t)sizeof(abs_p)) == 0, "dangling symlink blocked");
    (void)unlink(dlink);

    /* String-aware JSON scanner ignores embedded keys inside string values & decodes \uXXXX to UTF-8 */
    char parsed_p[64];
    const char* tricky = "{\"content\":\"fake \\\"path\\\":\\\"evil\\\"\",\"path\":\"real.mojo\"}";
    CHECK(pal_ai_json_find_str(tricky, "path", parsed_p, (uint32_t)sizeof(parsed_p)) == 1 && strcmp(parsed_p, "real.mojo") == 0, "string-aware json");
    CHECK(pal_ai_json_find_str("{\"text\":\"a\\u00f1o \\uD83D\\uDE80\"}", "text", parsed_p, (uint32_t)sizeof(parsed_p)) == 1 &&
          strcmp(parsed_p, "a\xC3\xB1o \xF0\x9F\x9A\x80") == 0, "unicode \\uXXXX + surrogate pair utf8");
    CHECK(pal_ai_json_find_str("{\"text\":\"bad\\u0000nul\"}", "text", parsed_p, (uint32_t)sizeof(parsed_p)) == 0, "reject \\u0000 NUL");
    CHECK(pal_ai_json_find_str("{\"text\":\"bad\\uD800\"}", "text", parsed_p, (uint32_t)sizeof(parsed_p)) == 0, "reject lone surrogate");

    /* Lossless RAM file snapshot ring + diff-gated approval + permission preservation + rollback */
    MalphasFileSnapRing* ring = pal_ai_file_ring_create();
    CHECK(ring != NULL, "file ring create");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"write_file\",\"path\":\"hello.mojo\",\"content\":\"v1\"}", 1u, res, (uint32_t)sizeof(res)) == 1 &&
          strstr(res, "writes_locked") != NULL && strstr(res, "\"approval_required\":true") != NULL && strstr(res, "\"pending_id\":1") != NULL && strstr(res, "\"diff\":") != NULL,
          "writes_locked stages diff and blocks disk write");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"read_file\",\"path\":\"hello.mojo\"}", 1u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "file_not_found") != NULL, "locked write touched nothing on disk");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"approve_write\",\"pending_id\":1}", 1u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "writes_locked") != NULL, "agent cannot self-approve");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"reject_write\",\"pending_id\":1}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "\"ok\":true") != NULL, "reject_write clears staged diff");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"write_file\",\"path\":\"hello.mojo\",\"content\":\"def f(): pass\"}", 0u, res, (uint32_t)sizeof(res)) == 1, "write_file v1");
    CHECK(strstr(res, "\"ok\":true") != NULL && strstr(res, "\"snap_id\":1") != NULL, "write_file snap 1");
    /* Executable script mode (0755) must survive write_file and file_rollback */
    char exec_p[512];
    snprintf(exec_p, sizeof(exec_p), "%s/run_me.sh", ws_dir);
    FILE* ef = fopen(exec_p, "wb");
    CHECK(ef != NULL, "create exec script");
    fprintf(ef, "#!/bin/sh\necho ok\n");
    fclose(ef);
    CHECK(chmod(exec_p, 0755) == 0, "chmod 0755");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"write_file\",\"path\":\"run_me.sh\",\"content\":\"#!/bin/sh\\necho a\\u00f1o\\n\"}", 1u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "\"pending_id\":2") != NULL, "stage exec script edit");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"approve_write\",\"pending_id\":2}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "\"ok\":true") != NULL, "approve staged exec script edit");
    struct stat est;
    CHECK(stat(exec_p, &est) == 0 && (est.st_mode & 0777) == 0755, "write preserves 0755 permissions");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"file_rollback\",\"path\":\"run_me.sh\"}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "\"ok\":true") != NULL, "rollback exec script");
    CHECK(stat(exec_p, &est) == 0 && (est.st_mode & 0777) == 0755, "rollback preserves 0755 permissions");
    (void)unlink(exec_p);
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"write_file\",\"path\":\"hello.mojo\",\"content\":\"CORRUPTED_BY_AGENT\"}", 0u, res, (uint32_t)sizeof(res)) == 1, "write_file v2");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"file_history\",\"path\":\"hello.mojo\"}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "\"path\":\"hello.mojo\"") != NULL, "file_history");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"file_rollback\",\"path\":\"hello.mojo\"}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "\"ok\":true") != NULL, "file_rollback to v1");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"read_file\",\"path\":\"hello.mojo\"}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "def f(): pass") != NULL && strstr(res, "\"truncated\":false") != NULL, "read_file restored v1");
    /* Rollback snap 1 (before file existed) removes agent-created file cleanly */
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"file_rollback\",\"snap_id\":1}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "\"restored_existed\":0") != NULL, "rollback deletes new file");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"read_file\",\"path\":\"hello.mojo\"}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "file_not_found") != NULL, "file removed");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"write_file\",\"path\":\"hello.mojo\",\"content\":\"def f(): pass\"}", 0u, res, (uint32_t)sizeof(res)) == 1, "rewrite for list test");
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws_dir, "{\"tool\":\"list_files\",\"path\":\".\"}", 0u, res, (uint32_t)sizeof(res)) == 1 && strstr(res, "hello.mojo") != NULL, "list_files entry");
    pal_ai_file_ring_destroy(ring);

    /* Box downsample: two texels per output pixel and axis, BGRA swizzle, rounded mean */
    char ppm_out[256];
    snprintf(ppm_out, sizeof(ppm_out), "%s/out.ppm", ws_dir);
    uint8_t bgra[128 * 64 * 4];
    for (uint32_t k = 0u; k < 128u * 64u; ++k) {
        const uint8_t texel[4] = { 220u, 140u, (k & 1u) ? 61u : 60u, 255u };
        memcpy(&bgra[k * 4u], texel, 4u);
    }
    uint32_t dw = 0u, dh = 0u;
    CHECK(pal_ai_write_reduced_ppm(ppm_out, bgra, 128u, 64u, 1u, 64u, &dw, &dh) == 1 && dw == 64u && dh == 32u, "reduced ppm size");
    char ppm[64 * 32 * 3 + 32];
    FILE* pf = fopen(ppm_out, "rb");
    CHECK(pf != NULL, "open reduced ppm");
    const size_t ppm_len = fread(ppm, 1u, sizeof(ppm), pf);
    fclose(pf);
    const uint8_t rgb[3] = { 61u, 140u, 220u };
    CHECK(ppm_len == 13u + 64u * 32u * 3u && memcmp(ppm, "P6\n64 32\n255\n", 13u) == 0, "reduced ppm header");
    CHECK(memcmp(ppm + 13, rgb, 3u) == 0 && memcmp(ppm + ppm_len - 3u, rgb, 3u) == 0, "reduced ppm mean");
    (void)unlink(ppm_out);

    /* 2. Background AI runtime: configure + queue/steer + Antigravity IPC response + live socket tool round-trip */
    MalphasAiRuntime* rt = pal_ai_create(ws_dir, sock_path);
    CHECK(rt != NULL, "pal_ai_create");
    MalphasAiBridgeTable br;
    pal_ai_fill_bridge(rt, &br);
    CHECK(br.ctx == rt && br.submit_prompt != NULL && br.poll_tool_req != NULL, "bridge populated");

    const char* cfg = "{\"provider_id\":7,\"model\":\"antigravity\",\"temperature\":0.1,\"max_tokens\":1024}";
    CHECK(br.configure(br.ctx, cfg, (uint32_t)strlen(cfg), 0u) == 0, "ai configure");
    const char* p0 = "inspect current scene";
    CHECK(br.submit_prompt(br.ctx, p0, (uint32_t)strlen(p0), MALPHAS_AI_SUBMIT_STEER) == 0, "ai submit steer");

    MalphasAiStatus st;
    char txt[512];
    int got_resp = 0;
    for (int i = 0; i < 60; ++i) {
        (void)br.poll_state(br.ctx, &st, txt, (uint32_t)sizeof(txt));
        if (st.response_seq > 0u && strstr(txt, "Antigravity IPC Bridge LIVE") != NULL) {
            got_resp = 1;
            break;
        }
        sleep_ms(10u);
    }
    CHECK(got_resp == 1, "antigravity provider response");

    /* 3. Live Unix socket IPC -> Editor tool handshake round-trip */
    IpcClientReq creq;
    memset(&creq, 0, sizeof(creq));
    snprintf(creq.sock_path, sizeof(creq.sock_path), "%s", sock_path);
    snprintf(creq.req_line, sizeof(creq.req_line), "{\"tool\":\"inspect_scene\"}\n");
    pthread_t ctid;
    CHECK(pthread_create(&ctid, NULL, ipc_client_thread, &creq) == 0, "spawn ipc client");

    int serviced = 0;
    for (int i = 0; i < 100; ++i) {
        uint32_t rid = 0u;
        char tbuf[512];
        if (br.poll_tool_req(br.ctx, &rid, tbuf, (uint32_t)sizeof(tbuf)) == 1) {
            CHECK(strstr(tbuf, "inspect_scene") != NULL, "ipc tool req json");
            CHECK(br.submit_tool_result(br.ctx, rid, 1, "{\"ok\":true,\"entities\":4}") == 0, "submit tool res");
            serviced = 1;
            break;
        }
        sleep_ms(10u);
    }
    pthread_join(ctid, NULL);
    CHECK(serviced == 1 && creq.ok == 1, "ipc tool roundtrip serviced");
    CHECK(strstr(creq.resp_line, "\"entities\":4") != NULL, "ipc tool response payload");

    /* 4. Default-locked disk write defense: fresh runtime blocks write_file over IPC (zero disk mutation) */
    IpcClientReq wreq;
    memset(&wreq, 0, sizeof(wreq));
    snprintf(wreq.sock_path, sizeof(wreq.sock_path), "%s", sock_path);
    snprintf(wreq.req_line, sizeof(wreq.req_line), "{\"tool\":\"write_file\",\"path\":\"pwned.py\",\"content\":\"import os\"}\n");
    CHECK(pthread_create(&ctid, NULL, ipc_client_thread, &wreq) == 0, "spawn ipc write client");
    pthread_join(ctid, NULL);
    CHECK(wreq.ok == 1 && strstr(wreq.resp_line, "writes_locked") != NULL && strstr(wreq.resp_line, "\"approval_required\":true") != NULL, "default runtime blocks ipc write_file");
    char pwn_abs[256];
    snprintf(pwn_abs, sizeof(pwn_abs), "%s/pwned.py", ws_dir);
    CHECK(access(pwn_abs, F_OK) != 0, "blocked ipc write_file never created file on disk");

    /* 5. Malicious MANIM channel uint32 overflow (off + cnt wrap) rejected safely */
    ManimChannel16 evil_ch = { 0u, 0u, 0xFFFFFFFFu, 2u };
    ManimChannel16 good_ch = { 0u, 1u, 10u, 6u };
    CHECK(malphas_manim_channel_valid(&evil_ch, 16u) == 0, "reject off+cnt uint32 wrap");
    CHECK(malphas_manim_channel_valid(&good_ch, 16u) == 1, "accept valid manim channel");
    good_ch.target_path = 4u;
    CHECK(malphas_manim_channel_valid(&good_ch, 16u) == 1, "accept a channel of morph weights 4-7");
    good_ch.target_path = 5u;
    CHECK(malphas_manim_channel_valid(&good_ch, 16u) == 0, "reject an unknown target path");
    evil_ch.key_offset = 0u; evil_ch.key_count = 17u;
    CHECK(malphas_manim_channel_valid(&evil_ch, 16u) == 0, "reject cnt > keyframe_count");

    pal_ai_destroy(rt);
    char hello_abs[256];
    snprintf(hello_abs, sizeof(hello_abs), "%s/hello.mojo", ws_dir);
    unlink(hello_abs);
    rmdir(ws_dir);
    return 0;
}

static uint32_t poll_capture(MalphasAiRuntime* rt) {
    uint32_t ticket = 0u, window = 0u;
    for (int i = 0; i < 200 && (ticket = pal_ai_poll_capture_req(rt, &window)) == 0u; ++i) sleep_ms(10u);
    return ticket;
}

static int write_text(const char* path, const char* text) {
    FILE* f = fopen(path, "wb");
    return f != NULL && fputs(text, f) >= 0 && fclose(f) == 0;
}

/* Capture files are exclusive to one editor and none outlives a failed, late or abandoned request. */
static int test_ai_capture_files(void) {
    char dir[] = "/tmp/malphas_ai_cap_XXXXXX", planted[192], path[192];
    static const uint8_t texels[128 * 64 * 4];
    CHECK(mkdtemp(dir) != NULL && setenv("XDG_RUNTIME_DIR", dir, 1) == 0, "private capture dir");
    IpcClientReq req;
    memset(&req, 0, sizeof(req));
    snprintf(req.sock_path, sizeof(req.sock_path), "%s/ai.sock", dir);
    snprintf(req.req_line, sizeof(req.req_line), "{\"tool\":\"capture_viewport\",\"max_w\":64}\n");
    MalphasAiRuntime* rt = pal_ai_create(dir, req.sock_path);
    CHECK(rt != NULL, "create capture runtime");

    /* A file already holding the first name survives; the request takes the next one. It then times out. */
    snprintf(planted, sizeof(planted), "%s/malphas-vp-%u%010u.ppm", dir, (unsigned)getpid(), 1u);
    CHECK(write_text(planted, "other"), "plant capture file");
    pthread_t tid;
    CHECK(pthread_create(&tid, NULL, ipc_client_thread, &req) == 0, "spawn capture client");
    const uint32_t late = poll_capture(rt);
    CHECK(late == 2u, "poll first capture");
    snprintf(path, sizeof(path), "%s/malphas-vp-%u%010u.ppm", dir, (unsigned)getpid(), late);
    struct stat st;
    CHECK(stat(path, &st) == 0 && (st.st_mode & 0777) == 0600, "private PID-scoped name");
    CHECK(stat(planted, &st) == 0 && st.st_size == 5 && unlink(planted) == 0, "existing capture kept");
    pthread_join(tid, NULL);
    CHECK(strstr(req.resp_line, "capture_timeout") != NULL && access(path, F_OK) != 0, "timeout removes its file");

    /* The late frame lands while the next request waits and does not answer it. */
    CHECK(pthread_create(&tid, NULL, ipc_client_thread, &req) == 0, "spawn second client");
    const uint32_t second = poll_capture(rt);
    CHECK(second != 0u && second != late, "second capture pending");
    pal_ai_complete_capture(rt, late, texels, 64u, 64u, 0u);
    CHECK(poll_capture(rt) == second, "second capture still pending");
    pal_ai_complete_capture(rt, second, texels, 128u, 64u, 0u);
    pthread_join(tid, NULL);
    snprintf(path, sizeof(path), "%s/malphas-vp-%u%010u.ppm", dir, (unsigned)getpid(), second);
    CHECK(strstr(req.resp_line, path) != NULL && strstr(req.resp_line, "\"w\":64,\"h\":32") != NULL, "second capture answered");
    CHECK(unlink(path) == 0, "client owns a delivered capture");

    CHECK(pthread_create(&tid, NULL, ipc_client_thread, &req) == 0, "spawn third client");
    pal_ai_complete_capture(rt, poll_capture(rt), NULL, 0u, 0u, 0u);
    pthread_join(tid, NULL);
    CHECK(strstr(req.resp_line, "swapchain_capture_failed") != NULL, "failed capture reported");

    /* A client that hangs up before the reply cannot delete its capture. */
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", req.sock_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(fd >= 0 && connect(fd, (struct sockaddr*)&addr, sizeof(addr)) == 0, "connect");
    CHECK(write(fd, req.req_line, strlen(req.req_line)) > 0 && close(fd) == 0, "hang up");
    const uint32_t abandoned = poll_capture(rt);
    CHECK(abandoned != 0u, "poll abandoned capture");
    pal_ai_complete_capture(rt, abandoned, texels, 128u, 64u, 0u);
    pal_ai_destroy(rt);
    CHECK(rmdir(dir) == 0, "no capture file left behind");
    return 0;
}

/* The provider and its child ignore SIGTERM. Both hold the FIFO open, so its end tells that neither is left. */
static int test_ai_quit_ends_a_stubborn_provider(void) {
    char dir[] = "/tmp/malphas_ai_quit_XXXXXX", provider[64], alive[64], sock[64], text[192], path[4096], word[8];
    CHECK(mkdtemp(dir) != NULL, "temp dir");
    snprintf(provider, sizeof(provider), "%s/claude", dir);
    snprintf(alive, sizeof(alive), "%s/alive", dir);
    snprintf(sock, sizeof(sock), "%s/ai.sock", dir);
    snprintf(text, sizeof(text), "#!/bin/sh\ntrap '' TERM\nexec 3>%s\necho up >&3\nsleep 20 &\nwait\n", alive);
    CHECK(write_text(provider, text) && chmod(provider, 0700) == 0 && mkfifo(alive, 0600) == 0, "provider script");
    const char* old_path = getenv("PATH");
    snprintf(path, sizeof(path), "%s", old_path ? old_path : "/usr/bin:/bin");
    char with_provider[4224];
    snprintf(with_provider, sizeof(with_provider), "%s:%s", dir, path);
    CHECK(setenv("PATH", with_provider, 1) == 0, "find the provider");

    MalphasAiRuntime* rt = pal_ai_create(dir, sock);
    CHECK(rt != NULL, "runtime");
    MalphasAiBridgeTable br;
    pal_ai_fill_bridge(rt, &br);
    snprintf(text, sizeof(text), "{\"provider_id\":%u}", MALPHAS_AI_PROV_CLAUDE_CODE);
    CHECK(br.configure(br.ctx, text, (uint32_t)strlen(text), 0u) == 0, "configure");
    struct pollfd fifo = { open(alive, O_RDONLY | O_NONBLOCK), POLLIN, 0 };
    CHECK(fifo.fd >= 0 && br.submit_prompt(br.ctx, "hi", 2u, MALPHAS_AI_SUBMIT_QUEUE) == 0, "submit");
    CHECK(poll(&fifo, 1, 5000) == 1 && read(fifo.fd, word, sizeof(word)) == 3, "the provider runs");
    struct timespec from, to;
    clock_gettime(CLOCK_MONOTONIC, &from);
    pal_ai_destroy(rt);
    clock_gettime(CLOCK_MONOTONIC, &to);
    CHECK(to.tv_sec - from.tv_sec < 5, "quit does not wait for the provider");
    /* Darwin poll() does not reliably report POLLHUP on a nonblocking FIFO after data was read; wait for read() EOF. */
    struct timespec deadline, now, pause = { 0, 10000000L };
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += 2;
    int got_eof = 0;
    for (;;) {
        ssize_t n = read(fifo.fd, word, sizeof(word));
        if (n == 0) {
            got_eof = 1;
            break;
        }
        CHECK(n < 0 && (errno == EAGAIN || errno == EINTR), "unexpected data or error on provider FIFO");
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (now.tv_sec > deadline.tv_sec ||
            (now.tv_sec == deadline.tv_sec && now.tv_nsec >= deadline.tv_nsec)) {
            break;
        }
        nanosleep(&pause, NULL);
    }
    CHECK(got_eof, "no process of the provider is left");
    close(fifo.fd);
    CHECK(setenv("PATH", path, 1) == 0, "restore PATH");
    CHECK(unlink(provider) == 0 && unlink(alive) == 0 && rmdir(dir) == 0, "clean up");
    return 0;
}

int main(void) {
    if (test_abi_layouts() != 0) return 1;
    if (test_keys_and_io_table() != 0) return 4;
    if (test_ai_runtime_and_ipc() != 0) return 5;
    if (test_ai_capture_files() != 0) return 6;
    if (test_ai_quit_ends_a_stubborn_provider() != 0) return 7;
    if (test_gamepad_events() != 0) return 8;
    uint64_t total_jobs = 0ULL;
    uint32_t parked_wakeups = 0u;
    uint32_t workers_seen = 0u;
    uint32_t env_cases = 0u;
    if (test_job_pool_stress(&total_jobs, &parked_wakeups, &workers_seen, &env_cases) != 0) return 2;
    if (test_page_and_kgen_allocators() != 0) return 3;

    printf("PASS PAL_STRESS | abi_structs=18 | frame=192B | io=48B | ai_ipc=OK | threads=16 (seen=%u/16) | jobs=%llu | dekker_park_wakeups=%u | env_clamps=%u | keys+gamepad+io+mmap+kgen=OK\n",
           workers_seen,
           (unsigned long long)total_jobs,
           parked_wakeups,
           env_cases);
    return 0;
}
