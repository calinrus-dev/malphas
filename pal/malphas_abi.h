#ifndef MALPHAS_ABI_H
#define MALPHAS_ABI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_MSC_VER) && !defined(__clang__)
  #define MALPHAS_ALIGN(N) __declspec(align(N))
  #define MALPHAS_STATIC_ASSERT(cond, msg) static_assert(cond, msg)
  #define MALPHAS_EXPORT __declspec(dllexport)
#else
  #define MALPHAS_ALIGN(N) __attribute__((aligned(N)))
  #define MALPHAS_STATIC_ASSERT(cond, msg) _Static_assert(cond, msg)
  #define MALPHAS_EXPORT __attribute__((visibility("default")))
#endif

#define MALPHAS_ABI_VERSION 1u

/* Platform IDs */
#define MALPHAS_PLATFORM_WIN64   1u
#define MALPHAS_PLATFORM_LINUX   2u
#define MALPHAS_PLATFORM_MACOS   3u
#define MALPHAS_PLATFORM_ANDROID 4u

/* Vulkan memory/transfer hardware capability bits (MalphasVkCaps.transfer_caps) */
#define MALPHAS_VK_CAP_UMA_COHERENT   1u
#define MALPHAS_VK_CAP_REBAR          2u
#define MALPHAS_VK_CAP_ASYNC_TRANSFER 4u

/* Frame flags (MalphasFrameState.frame_flags) */
#define MALPHAS_FRAME_FLAG_CAMERA_WRITTEN 1u
#define MALPHAS_FRAME_FLAG_SHOW_GUIDES    2u
#define MALPHAS_FRAME_FLAG_SIM_RUNNING    4u

/* Input event kinds (MalphasInputEvent.kind) */
#define MALPHAS_EVENT_NONE           0u
#define MALPHAS_EVENT_POINTER_MOV    1u
#define MALPHAS_EVENT_POINTER_BTN    2u
#define MALPHAS_EVENT_KEY            3u
#define MALPHAS_EVENT_RESIZE         4u
#define MALPHAS_EVENT_TEXT_CHAR      5u
#define MALPHAS_EVENT_POINTER_SCROLL 6u
#define MALPHAS_EVENT_KEY_UP         7u

/* Normalized cross-platform key codes (letters use ASCII 'A'..'Z', digits '0'..'9') */
#define MALPHAS_KEY_NONE      0u
#define MALPHAS_KEY_ESC       1u
#define MALPHAS_KEY_ENTER     2u
#define MALPHAS_KEY_BACKSPACE 3u
#define MALPHAS_KEY_DELETE    4u
#define MALPHAS_KEY_TAB       5u
#define MALPHAS_KEY_SPACE     6u
#define MALPHAS_KEY_LEFT      7u
#define MALPHAS_KEY_RIGHT     8u
#define MALPHAS_KEY_UP        9u
#define MALPHAS_KEY_DOWN      10u
#define MALPHAS_KEY_HOME      11u
#define MALPHAS_KEY_END       12u
#define MALPHAS_KEY_F1        13u
#define MALPHAS_KEY_F11       14u
#define MALPHAS_KEY_F12       15u

/* Modifier bitmask (MalphasFrameState.key_modifiers) */
#define MALPHAS_MOD_SHIFT 1u
#define MALPHAS_MOD_CTRL  2u
#define MALPHAS_MOD_ALT   4u

/* Pointer button codes (MalphasInputEvent.code for POINTER_BTN) */
#define MALPHAS_MOUSE_LEFT        1u
#define MALPHAS_MOUSE_MIDDLE      2u
#define MALPHAS_MOUSE_RIGHT       3u
#define MALPHAS_MOUSE_RELEASE_BIT 0x100u

/* Cursor shape hints (MalphasFrameState.cursor_shape) */
#define MALPHAS_CURSOR_DEFAULT   0u
#define MALPHAS_CURSOR_POINTER   1u
#define MALPHAS_CURSOR_TEXT      2u
#define MALPHAS_CURSOR_RESIZE_EW 3u
#define MALPHAS_CURSOR_RESIZE_NS 4u
#define MALPHAS_CURSOR_GRAB      5u
#define MALPHAS_CURSOR_GRABBING  6u
#define MALPHAS_CURSOR_CROSSHAIR 7u

/* AI Assistant runtime states & submit modes (MalphasAiBridgeTable) */
#define MALPHAS_AI_STATE_IDLE       0u
#define MALPHAS_AI_STATE_THINKING   1u
#define MALPHAS_AI_STATE_STREAMING  2u
#define MALPHAS_AI_STATE_TOOL_WAIT  3u
#define MALPHAS_AI_STATE_ERROR      4u

#define MALPHAS_AI_SUBMIT_QUEUE     0u
#define MALPHAS_AI_SUBMIT_STEER     1u
#define MALPHAS_AI_SUBMIT_CANCEL    2u
#define MALPHAS_AI_SUBMIT_CLEAR     3u
#define MALPHAS_AI_SUBMIT_HOST_OP   4u

/*
 * Cross-ABI FFI Invariant:
 * Every exported entry point and host callback takes <= 4 pointer/integer
 * scalars (uint64_t / uint32_t / int32_t / void*) and returns int32_t or void.
 * No structs, floats, booleans, or platform-width integers cross register boundaries.
 */
typedef void (*MalphasJobFn)(
    void* ctx,
    uint32_t begin_index,
    uint32_t end_index,
    uint32_t worker_id
);

typedef void* (*MalphasAllocPagesFn)(uint64_t size_bytes, uint32_t align_bytes);
typedef void  (*MalphasFreePagesFn)(void* ptr, uint64_t size_bytes);
typedef void  (*MalphasDispatchJobsFn)(
    void* job_fn_ptr,
    void* job_ctx,
    uint32_t item_count,
    uint32_t grain_size
);
typedef int32_t (*MalphasRegisterSchemaFn)(const void* schema_ptr, uint32_t count);
typedef void    (*MalphasLogFn)(uint32_t level, const char* utf8_ptr, uint32_t byte_len);

typedef int32_t (*MalphasReadFileFn)(
    const char* path,
    void*       out_buf,
    uint64_t    max_bytes,
    uint64_t*   out_size
);
typedef int32_t (*MalphasWriteFileFn)(
    const char* path,
    const void* data,
    uint64_t    size_bytes,
    uint32_t    flags
);

/* AI Assistant host bridge callbacks (strict <= 4 scalar/pointer args per call) */
typedef int32_t (*MalphasAiSubmitFn)(void* ctx, const char* utf8_ptr, uint32_t byte_len, uint32_t mode);
typedef int32_t (*MalphasAiConfigFn)(void* ctx, const char* cfg_json_ptr, uint32_t byte_len, uint32_t flags);
typedef int32_t (*MalphasAiPollStateFn)(void* ctx, void* out_status, char* out_text_buf, uint32_t text_cap);
typedef int32_t (*MalphasAiPollToolFn)(void* ctx, uint32_t* out_req_id, char* out_json_buf, uint32_t json_cap);
typedef int32_t (*MalphasAiToolResultFn)(void* ctx, uint32_t req_id, int32_t ok_code, const char* res_json_ptr);
typedef int32_t (*MalphasAiPublishCtxFn)(void* ctx, const char* scene_json_ptr, uint32_t byte_len, uint32_t flags);

/* 64-byte live AI runtime telemetry block */
typedef struct MALPHAS_ALIGN(8) MalphasAiStatus {
    uint32_t state;
    uint32_t queued_count;
    uint32_t response_seq;
    uint32_t text_len;
    uint32_t prompt_tokens;
    uint32_t completion_tokens;
    uint32_t total_tokens;
    uint32_t est_cost_microusd;
    uint32_t provider_id;
    uint32_t ipc_clients;
    uint32_t active_tool_count;
    uint32_t error_code;
    uint64_t reserved0;
    uint64_t reserved1;
} MalphasAiStatus;

MALPHAS_STATIC_ASSERT(sizeof(MalphasAiStatus) == 64, "MalphasAiStatus must be 64 bytes");

/* 64-byte Host AI Bridge vtable (pointed to by frame_state->ai_bridge_ptr; NULL in Player) */
typedef struct MALPHAS_ALIGN(8) MalphasAiBridgeTable {
    void*                 ctx;
    MalphasAiSubmitFn     submit_prompt;
    MalphasAiConfigFn     configure;
    MalphasAiPollStateFn  poll_state;
    MalphasAiPollToolFn   poll_tool_req;
    MalphasAiToolResultFn submit_tool_result;
    MalphasAiPublishCtxFn publish_scene_ctx;
    uint64_t              reserved0;
} MalphasAiBridgeTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasAiBridgeTable) == 64 || sizeof(void*) != 8,
                      "MalphasAiBridgeTable must be 64 bytes on 64-bit targets");

/* 16-byte input event */
typedef struct MalphasInputEvent {
    uint32_t kind;
    uint32_t code;
    float    x;
    float    y;
} MalphasInputEvent;

MALPHAS_STATIC_ASSERT(sizeof(MalphasInputEvent) == 16, "MalphasInputEvent must be 16 bytes");

/* 32-byte component schema descriptor for hot-reload validation/migration */
typedef struct MalphasComponentSchema {
    uint64_t schema_hash;
    uint32_t type_id;
    uint32_t element_size;
    uint32_t alignment;
    uint32_t flags;
    uint64_t reserved;
} MalphasComponentSchema;

MALPHAS_STATIC_ASSERT(sizeof(MalphasComponentSchema) == 32, "MalphasComponentSchema must be 32 bytes");

/* 32-byte host binary file I/O table (pointed to by frame_state->io_table_ptr) */
typedef struct MALPHAS_ALIGN(8) MalphasHostIoTable {
    MalphasReadFileFn  read_file;
    MalphasWriteFileFn write_file;
    uint64_t           reserved0;
    uint64_t           reserved1;
} MalphasHostIoTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasHostIoTable) == 32 || sizeof(void*) != 8,
                      "MalphasHostIoTable must be 32 bytes on 64-bit targets");

/*
 * 32-byte Fused Sirius World Cache + 4x4 Clarberg Equal-Area Light Guide Cell.
 * 4 cells form one 128-byte hash bucket (1 GPU L2 cache sector).
 * Invariants:
 *   - key == 0ULL denotes empty slot; occupied keys enforce (key |= 1ULL).
 *   - bins_u8x16[i] >= 1 (total_sum in [16, 4080], zero division-by-zero risk).
 *   - radiance_rgb9e5 fuses World Cache diffuse radiance into the same 32B read.
 */
typedef struct MALPHAS_ALIGN(32) MalphasLightGuideCell {
    uint64_t key;
    uint16_t sample_count;
    uint16_t frame_age;
    uint8_t  bins_u8x16[16];
    uint32_t radiance_rgb9e5;
} MalphasLightGuideCell;

MALPHAS_STATIC_ASSERT(sizeof(MalphasLightGuideCell) == 32, "MalphasLightGuideCell must be 32 bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasLightGuideCell, bins_u8x16) == 12, "bins_u8x16 offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasLightGuideCell, radiance_rgb9e5) == 28, "radiance_rgb9e5 offset mismatch");

/* 64-byte GPU instanced SDF + MTSDF UI primitive */
typedef struct MALPHAS_ALIGN(64) MalphasUIPrimitive {
    float    rect[4];
    float    clip_rect[4];
    uint16_t uv_fp16[4];
    uint8_t  radii_px[4];
    uint8_t  style_u8[4];
    uint32_t bg_rgba8;
    uint32_t fg_rgba8;
    uint32_t border_rgba8;
    uint32_t glyph_or_tex_id;
} MalphasUIPrimitive;

MALPHAS_STATIC_ASSERT(sizeof(MalphasUIPrimitive) == 64, "MalphasUIPrimitive must be 64 bytes");

/* 64-byte Vulkan hardware capabilities & GPU readback block */
typedef struct MALPHAS_ALIGN(64) MalphasVkCaps {
    uint32_t api_version;
    uint32_t hw_ray_query;
    uint32_t subgroup_size;
    uint32_t unified_memory;
    uint64_t vram_bytes;
    uint64_t picked_entity_id;
    uint64_t bda_ui_primitives;
    uint64_t bda_light_guides;
    uint64_t device_name_hash;
    uint32_t transfer_caps;
    uint32_t max_gpu_instances;
} MalphasVkCaps;

MALPHAS_STATIC_ASSERT(sizeof(MalphasVkCaps) == 64, "MalphasVkCaps must be 64 bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, transfer_caps) == 56, "transfer_caps offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVkCaps, max_gpu_instances) == 60, "max_gpu_instances offset mismatch");

/* 128-byte live Vulkan 1.3 per-pass GPU timestamp, culling, RT & TLSF VRAM telemetry */
typedef struct MALPHAS_ALIGN(64) MalphasGpuTelemetry {
    float    total_gpu_us;
    float    scene_scatter_us;
    float    swarm_step_us;
    float    tlas_build_us;
    float    hiz_cull_us;
    float    vis_raster_us;
    float    hiz_build_us;
    float    sirius_us;
    float    resolve_ui_us;
    float    vram_frag_ratio;
    uint32_t rg_pass_count;
    uint32_t draw_p1_count;
    uint32_t draw_p2_count;
    uint32_t frustum_culled;
    uint32_t hiz_occluded;
    uint32_t telemetry_valid;
    uint64_t vram_used_bytes;
    uint64_t vram_reserved_bytes;
    uint32_t vram_active_blocks;
    uint32_t vram_active_allocs;
    uint32_t rt_enabled;
    uint32_t rt_blas_count;
    uint32_t mesh_count;
    uint32_t material_count;
    uint32_t pbr_tex_count;
    uint32_t swarm_count;
    uint32_t reserved0;
    uint32_t reserved1;
    uint64_t reserved2;
} MalphasGpuTelemetry;

MALPHAS_STATIC_ASSERT(sizeof(MalphasGpuTelemetry) == 128, "MalphasGpuTelemetry must be 128 bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasGpuTelemetry, vram_used_bytes) == 64, "vram_used_bytes must start at byte 64");

/* 192-byte typed per-frame state block (3 cache lines, zero bit-packed reserved fields) */
typedef struct MALPHAS_ALIGN(64) MalphasFrameState {
    uint64_t frame_index;
    float    dt_seconds;
    float    time_seconds;
    uint32_t fb_width;
    uint32_t fb_height;
    float    dpi_scale;
    uint32_t input_count;
    float    mouse_x;
    float    mouse_y;
    uint32_t request_idle_wait;
    uint32_t ui_primitive_count;
    uint32_t active_entity_count;
    uint32_t sirius_guiding_enabled;
    uint32_t ray_tier;
    uint32_t frame_flags;
    uint64_t world_state_ptr;
    uint64_t input_events_ptr;
    uint64_t ui_primitives_ptr;
    uint64_t light_guides_ptr;
    uint64_t upload_ring_ptr;
    uint64_t camera_gpu_ptr;
    uint64_t io_table_ptr;
    uint64_t ui_atlas_rgba_ptr;
    uint32_t upload_ring_capacity;
    uint32_t dirty_packet_count;
    uint32_t ui_primitive_capacity;
    uint32_t selected_entity_id;
    uint32_t vp_x;
    uint32_t vp_y;
    uint32_t vp_w;
    uint32_t vp_h;
    uint32_t cursor_shape;
    uint32_t key_modifiers;
    uint32_t pick_drain_frames;
    uint32_t ui_atlas_dirty;
    uint64_t ai_bridge_ptr;
    uint64_t gpu_telemetry_ptr;
} MalphasFrameState;

MALPHAS_STATIC_ASSERT(sizeof(MalphasFrameState) == 192, "MalphasFrameState must be 192 bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, sirius_guiding_enabled) == 52, "sirius_guiding_enabled offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, world_state_ptr) == 64, "world_state_ptr must start at byte 64");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, upload_ring_ptr) == 96, "upload_ring_ptr must start at byte 96");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, upload_ring_capacity) == 128, "upload_ring_capacity must start at byte 128");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, vp_x) == 144, "vp_x must start at byte 144");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, cursor_shape) == 160, "cursor_shape must start at byte 160");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, ai_bridge_ptr) == 176, "ai_bridge_ptr must start at byte 176");
MALPHAS_STATIC_ASSERT(offsetof(MalphasFrameState, gpu_telemetry_ptr) == 184, "gpu_telemetry_ptr must start at byte 184");

/* 64-byte Host -> Core ABI table (1 L1 cache line, zero implicit padding) */
typedef struct MALPHAS_ALIGN(64) MalphasHostTable {
    uint32_t                abi_version;
    uint32_t                platform_id;
    MalphasAllocPagesFn     alloc_pages;
    MalphasFreePagesFn      free_pages;
    MalphasDispatchJobsFn   dispatch_jobs;
    MalphasRegisterSchemaFn register_schema;
    MalphasLogFn            log_msg;
    MalphasVkCaps*          vk_caps;
    MalphasFrameState*      frame_state;
} MalphasHostTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasHostTable) == 64 || sizeof(void*) != 8,
                      "MalphasHostTable must be 64 bytes on 64-bit targets");

/* Freestanding Mojo Core entry points */
typedef int32_t (*MalphasInitFn)(MalphasHostTable* host);
typedef int32_t (*MalphasTickFn)(MalphasHostTable* host);
typedef int32_t (*MalphasReloadFn)(MalphasHostTable* host, uint64_t prev_world_ptr);
typedef void    (*MalphasShutdownFn)(MalphasHostTable* host);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_ABI_H */
