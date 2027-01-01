#ifndef MALPHAS_ABI_H
#define MALPHAS_ABI_H

#include <stddef.h>
#include <stdint.h>
#include "stolas_abi.h"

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

#define MALPHAS_ABI_VERSION 7u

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
#define MALPHAS_FRAME_FLAG_PROJECT        16u
#define MALPHAS_FRAME_FLAG_CLOSE_REQUEST   64u
#define MALPHAS_FRAME_FLAG_CLOSE_APPROVED 128u
#define MALPHAS_FRAME_FLAG_CAMERA_WRITTEN 1u
#define MALPHAS_FRAME_FLAG_SHOW_GUIDES    2u
#define MALPHAS_FRAME_FLAG_SIM_RUNNING    4u
#define MALPHAS_FRAME_FLAG_SCENE_WRITTEN  8u /* The submitted instance count can be zero. */
/* Window requests of the core. 32 and 256 are private to pal_project.h and window_close.mojo. */
#define MALPHAS_FRAME_FLAG_POINTER_CAPTURE   512u  /* Hide the pointer and send its motion as POINTER_DELTA while set. The host refuses without the focus. */
#define MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN 1024u /* The host clears it when it asks the window to enter or leave. */

/* Input event kinds (forwarded from Stolas ABI) */
#define MALPHAS_EVENT_NONE           STOLAS_EVENT_NONE
#define MALPHAS_EVENT_POINTER_MOV    STOLAS_EVENT_POINTER_MOV
#define MALPHAS_EVENT_POINTER_BTN    STOLAS_EVENT_POINTER_BTN
#define MALPHAS_EVENT_KEY            STOLAS_EVENT_KEY
#define MALPHAS_EVENT_RESIZE         STOLAS_EVENT_RESIZE
#define MALPHAS_EVENT_TEXT_CHAR      STOLAS_EVENT_TEXT_CHAR
#define MALPHAS_EVENT_POINTER_SCROLL STOLAS_EVENT_POINTER_SCROLL
#define MALPHAS_EVENT_KEY_UP         STOLAS_EVENT_KEY_UP
#define MALPHAS_EVENT_FOCUS_LOST     STOLAS_EVENT_FOCUS_LOST
#define MALPHAS_EVENT_GAMEPAD_BTN    STOLAS_EVENT_GAMEPAD_BTN
#define MALPHAS_EVENT_GAMEPAD_AXIS   STOLAS_EVENT_GAMEPAD_AXIS
#define MALPHAS_EVENT_GAMEPAD_CONN   STOLAS_EVENT_GAMEPAD_CONN
#define MALPHAS_EVENT_POINTER_DELTA  STOLAS_EVENT_POINTER_DELTA

/* Normalized cross-platform key codes (forwarded from Stolas ABI) */
#define MALPHAS_KEY_NONE      STOLAS_KEY_NONE
#define MALPHAS_KEY_ESC       STOLAS_KEY_ESC
#define MALPHAS_KEY_ENTER     STOLAS_KEY_ENTER
#define MALPHAS_KEY_BACKSPACE STOLAS_KEY_BACKSPACE
#define MALPHAS_KEY_DELETE    STOLAS_KEY_DELETE
#define MALPHAS_KEY_TAB       STOLAS_KEY_TAB
#define MALPHAS_KEY_SPACE     STOLAS_KEY_SPACE
#define MALPHAS_KEY_LEFT      STOLAS_KEY_LEFT
#define MALPHAS_KEY_RIGHT     STOLAS_KEY_RIGHT
#define MALPHAS_KEY_UP        STOLAS_KEY_UP
#define MALPHAS_KEY_DOWN      STOLAS_KEY_DOWN
#define MALPHAS_KEY_HOME      STOLAS_KEY_HOME
#define MALPHAS_KEY_END       STOLAS_KEY_END
#define MALPHAS_KEY_F1        STOLAS_KEY_F1
#define MALPHAS_KEY_F11       STOLAS_KEY_F11
#define MALPHAS_KEY_F12       STOLAS_KEY_F12
#define MALPHAS_KEY_F5        STOLAS_KEY_F5

/* Modifier bitmask (forwarded from Stolas ABI) */
#define MALPHAS_MOD_SHIFT STOLAS_MOD_SHIFT
#define MALPHAS_MOD_CTRL  STOLAS_MOD_CTRL
#define MALPHAS_MOD_ALT   STOLAS_MOD_ALT

/* Pointer button codes (forwarded from Stolas ABI) */
#define MALPHAS_MOUSE_LEFT        STOLAS_MOUSE_LEFT
#define MALPHAS_MOUSE_MIDDLE      STOLAS_MOUSE_MIDDLE
#define MALPHAS_MOUSE_RIGHT       STOLAS_MOUSE_RIGHT
#define MALPHAS_MOUSE_RELEASE_BIT STOLAS_MOUSE_RELEASE_BIT

/* Gamepad button and axis codes (forwarded from Stolas ABI) */
#define MALPHAS_PAD_MAX_DEVICES STOLAS_PAD_MAX_COUNT
#define MALPHAS_PAD_BTN_A       STOLAS_PAD_BTN_A
#define MALPHAS_PAD_BTN_B       STOLAS_PAD_BTN_B
#define MALPHAS_PAD_BTN_X       STOLAS_PAD_BTN_X
#define MALPHAS_PAD_BTN_Y       STOLAS_PAD_BTN_Y
#define MALPHAS_PAD_BTN_LB      STOLAS_PAD_BTN_LB
#define MALPHAS_PAD_BTN_RB      STOLAS_PAD_BTN_RB
#define MALPHAS_PAD_BTN_BACK    STOLAS_PAD_BTN_BACK
#define MALPHAS_PAD_BTN_START   STOLAS_PAD_BTN_START
#define MALPHAS_PAD_BTN_GUIDE   STOLAS_PAD_BTN_GUIDE
#define MALPHAS_PAD_BTN_LS      STOLAS_PAD_BTN_LS
#define MALPHAS_PAD_BTN_RS      STOLAS_PAD_BTN_RS
#define MALPHAS_PAD_BTN_UP      STOLAS_PAD_BTN_UP
#define MALPHAS_PAD_BTN_DOWN    STOLAS_PAD_BTN_DOWN
#define MALPHAS_PAD_BTN_LEFT    STOLAS_PAD_BTN_LEFT
#define MALPHAS_PAD_BTN_RIGHT   STOLAS_PAD_BTN_RIGHT
#define MALPHAS_PAD_BTN_COUNT   STOLAS_PAD_BTN_COUNT
#define MALPHAS_PAD_AXIS_LX     STOLAS_PAD_AXIS_LX
#define MALPHAS_PAD_AXIS_LY     STOLAS_PAD_AXIS_LY
#define MALPHAS_PAD_AXIS_RX     STOLAS_PAD_AXIS_RX
#define MALPHAS_PAD_AXIS_RY     STOLAS_PAD_AXIS_RY
#define MALPHAS_PAD_AXIS_LT     STOLAS_PAD_AXIS_LT
#define MALPHAS_PAD_AXIS_RT     STOLAS_PAD_AXIS_RT
#define MALPHAS_PAD_AXIS_COUNT  STOLAS_PAD_AXIS_COUNT

/* Cursor shape hints (forwarded from Stolas ABI) */
#define MALPHAS_CURSOR_DEFAULT   STOLAS_CURSOR_DEFAULT
#define MALPHAS_CURSOR_POINTER   STOLAS_CURSOR_POINTER
#define MALPHAS_CURSOR_TEXT      STOLAS_CURSOR_TEXT
#define MALPHAS_CURSOR_RESIZE_EW STOLAS_CURSOR_RESIZE_EW
#define MALPHAS_CURSOR_RESIZE_NS STOLAS_CURSOR_RESIZE_NS
#define MALPHAS_CURSOR_GRAB      STOLAS_CURSOR_GRAB
#define MALPHAS_CURSOR_GRABBING  STOLAS_CURSOR_GRABBING
#define MALPHAS_CURSOR_CROSSHAIR STOLAS_CURSOR_CROSSHAIR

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
 * Core entry points and host callbacks take at most four pointer or fixed-width
 * integer arguments. Core entry points return int32_t or void. Match each
 * callback typedef exactly, including pointer and unsigned return types.
 */
typedef StolasJobFn MalphasJobFn;

typedef void* (*MalphasAllocPagesFn)(uint64_t size_bytes, uint32_t align_bytes);
typedef void  (*MalphasFreePagesFn)(void* ptr, uint64_t size_bytes);
/*
 * Dispatches [0, item_count) to job_fn_ptr(job_ctx, begin, end, worker).
 * When grain_size == 0, split into up to min(threads, item_count) non-empty
 * contiguous shares with distinct worker IDs 0..N-1. The share holding item 0
 * leads internal loops and must make forward progress without waiting on peers.
 */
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

/* GPU Swarm execution modes & external voxel instance flags */
#define MALPHAS_SWARM_MODE_ORBIT          0u
#define MALPHAS_SWARM_MODE_FIELD          1u
#define MALPHAS_SWARM_MODE_EXTERNAL_VOXEL 2u

#define MALPHAS_VOXEL_FLAG_HIDDEN         1u
#define MALPHAS_VOXEL_FLAG_EMISSIVE       2u
#define MALPHAS_VOXEL_META_FLAG_ARGB      64u
#define MALPHAS_VOXEL_META_FLAG_EMISSIVE  128u

/* Host render services (skeletal skin palettes & GPU Swarm voxel uploads); see MalphasHostRenderTable */
#define MALPHAS_SKIN_MAX_SLOTS     16u
#define MALPHAS_SKIN_MAX_INSTANCES 64u
#define MALPHAS_SKIN_NO_SLOT       0xFFFFFFFFu
/* States the whole list of skinned instances. Entry i shows the mesh of slots[i] as mesh *out_first_mesh + i, in pose
 * MALPHAS_SKIN_MAX_SLOTS + i. Returns 0, -1 for an unknown slot or more than MALPHAS_SKIN_MAX_INSTANCES entries, or -2
 * without room. After an error the last list stays. Poses below MALPHAS_SKIN_MAX_SLOTS are those of the slots. */
typedef int32_t  (*MalphasSkinSetInstancesFn)(void* ctx, const uint32_t* slots, uint32_t count, uint32_t* out_first_mesh);
/* Returns -1 after the last slot, and for every slot without a skinning pipeline. */
typedef int32_t  (*MalphasSkinDescribeFn)(void* ctx, uint32_t slot, void* out_desc);
typedef int32_t  (*MalphasSkinSetPaletteFn)(void* ctx, uint32_t pose, const float* rows_3x4, uint32_t bone_count);
typedef int32_t  (*MalphasSkinSetMorphFn)(void* ctx, uint32_t pose, const float* weights, uint32_t target_count);
typedef int32_t  (*MalphasSwarmConfigureFn)(void* ctx, uint32_t count, uint32_t mode);
typedef int32_t  (*MalphasSwarmWriteVoxelsFn)(void* ctx, uint32_t first_slot, const void* voxels_ptr, uint32_t count);
typedef int32_t  (*MalphasParticleEmitFn)(void* ctx, const void* emitter_80b);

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

/* One object of an imported .glb: a mesh that fits a unit cube around its origin, and its glTF material factors */
typedef struct MalphasGlbInstance {
    float    position[3];
    float    size;
    float    base_color[4];
    float    emissive[3];
    float    emissive_strength;
    float    roughness;
    float    metallic;
    float    alpha_cutoff;
    uint32_t alpha_mode; /* 0 = opaque, 1 = mask, 2 = blend */
    uint32_t mesh;       /* added to first_mesh_id */
    uint32_t material;   /* added to first_material_id. It holds the maps, and the factors above multiply them. */
    uint32_t name_offset; /* of the node name in names_ptr */
    uint32_t name_length; /* 0 to 63 bytes, 0 for a node without a name */
} MalphasGlbInstance;

MALPHAS_STATIC_ASSERT(sizeof(MalphasGlbInstance) == 80, "MalphasGlbInstance must be 80 bytes");

/* Triangles of a mesh of an imported .glb. Their corners run counterclockwise seen from outside. */
typedef struct MALPHAS_ALIGN(8) MalphasGlbMesh {
    uint64_t positions_ptr; /* const float[vertex_count * 3] */
    uint64_t indices_ptr;   /* const uint32_t[index_count] */
    uint32_t vertex_count;
    uint32_t index_count;
} MalphasGlbMesh;

MALPHAS_STATIC_ASSERT(sizeof(MalphasGlbMesh) == 24, "MalphasGlbMesh must be 24 bytes");

/* The host owns what the pointers lead to until the renderer is destroyed. */
typedef struct MALPHAS_ALIGN(8) MalphasGlbImport {
    uint64_t instances_ptr; /* const MalphasGlbInstance[instance_count] */
    uint64_t meshes_ptr;    /* const MalphasGlbMesh[mesh_count] */
    uint64_t names_ptr;     /* const char[], UTF-8, without terminators */
    uint32_t instance_count;
    uint32_t mesh_count;
    uint32_t first_mesh_id;
    uint32_t first_material_id;
    char     message[96];   /* what was imported, or why the import failed */
} MalphasGlbImport;

MALPHAS_STATIC_ASSERT(sizeof(MalphasGlbImport) == 136, "MalphasGlbImport must be 136 bytes");

/* Adds the meshes and textures of a .glb to the live pool. A file with the same bytes as an earlier one is not added
 * again. With a nonzero `mesh_id` the file waits, and its ids hold if the next call without one can rebuild the pool. If
 * that mesh belongs to an import, which mesh 1 never does, the rebuild puts the file in its place and frees it.
 * A NULL path rebuilds the pool with the files that wait, then asks for the import that `mesh_id` of the pool belongs
 * to. A failed rebuild drops those files and leaves the pool as it was. Returns 0, or -1 with a message if there was a
 * path. */
typedef int32_t (*MalphasImportGlbFn)(void* ctx, const char* path, uint32_t mesh_id, void* out_import_136b);

/* Takes the path of the oldest file dropped on the window. Returns its length, or 0 if none waits. */
typedef int32_t (*MalphasTakeDropFn)(void* ctx, char* out_path, uint32_t path_cap);

/* 64-byte Host AI Bridge vtable (pointed to by frame_state->ai_bridge_ptr; NULL in Player) */
typedef struct MALPHAS_ALIGN(8) MalphasAiBridgeTable {
    void*                 ctx;
    MalphasAiSubmitFn     submit_prompt;
    MalphasAiConfigFn     configure;
    MalphasAiPollStateFn  poll_state;
    MalphasAiPollToolFn   poll_tool_req;
    MalphasAiToolResultFn submit_tool_result;
    MalphasAiPublishCtxFn publish_scene_ctx;
    MalphasTakeDropFn     take_drop;
} MalphasAiBridgeTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasAiBridgeTable) == 64 || sizeof(void*) != 8,
                      "MalphasAiBridgeTable must be 64 bytes on 64-bit targets");

/* 16-byte input event (alias of StolasInputEvent) */
typedef StolasInputEvent MalphasInputEvent;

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

/* 40-byte Host -> Core async streaming bridge table (pointed to by io_table->stream_table_ptr) */
#define MALPHAS_STREAM_BACKEND_NONE     0u
#define MALPHAS_STREAM_BACKEND_IO_URING 1u
#define MALPHAS_STREAM_BACKEND_POSIX    2u
#define MALPHAS_STREAM_BACKEND_WIN32    3u

typedef int32_t  (*MalphasStreamSubmitFn)(void* ctx, const void* read_desc_40b);
typedef uint32_t (*MalphasStreamPollFn)(void* ctx, void* out_completions_24b, uint32_t max_items);
typedef uint32_t (*MalphasStreamWaitFn)(void* ctx, void* out_completions_24b, uint32_t max_items);

typedef struct MALPHAS_ALIGN(8) MalphasStreamTable {
    void*                 ctx;
    MalphasStreamSubmitFn submit;
    MalphasStreamPollFn   poll;
    MalphasStreamWaitFn   wait;
    uint32_t              ring_depth;
    uint32_t              backend_kind;
} MalphasStreamTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasStreamTable) == 40 || sizeof(void*) != 8,
                      "MalphasStreamTable must be 40 bytes on 64-bit targets");

/* `root` is trusted. `path` has 1 to 255 bytes and is relative to it, and no host follows a link below `root`. A path that
 * one host refuses is refused by all: control characters, any of \\ : * ? " < > |, a component that is empty, ends in a
 * dot or a space, is .git, has the form of an NTFS 8.3 short name (GIT~1), or is a Windows device name, also CONIN$,
 * CONOUT$ and one with spaces before the dot. */
#define MALPHAS_WRITE_CREATE_ONLY 1u
#define MALPHAS_RENAME_REPLACE    1u
#define MALPHAS_FILE_ERR_PATH     (-1)  /* refused path, folder or link. Nothing changed */
#define MALPHAS_FILE_ERR_MISSING  (-7)
#define MALPHAS_FILE_ERR_EXISTS   (-9)
#define MALPHAS_FILE_ERR_IO       (-11)

typedef struct MALPHAS_ALIGN(8) MalphasFileEntry {
    char     name[64];    /* zero-terminated */
    uint64_t size_bytes;
    uint64_t mtime_ns;    /* since 1970 */
} MalphasFileEntry;

MALPHAS_STATIC_ASSERT(sizeof(MalphasFileEntry) == 80, "MalphasFileEntry must be 80 bytes");

typedef int32_t (*MalphasRemoveFileFn)(const char* root, const char* path);
/* Never copies to another volume. Refuses an existing target without MALPHAS_RENAME_REPLACE. */
typedef int32_t (*MalphasRenameFileFn)(const char* root, const char* from, const char* to, uint32_t flags);
/* Returns the number of regular files with a valid name of up to 63 bytes, and writes the first ones by byte order. An
 * empty `folder` is `root`. */
typedef int32_t (*MalphasListFilesFn)(const char* root, const char* folder, MalphasFileEntry* out_entries, uint32_t max_entries);

/* 32-byte table of the file operations beside read_file and write_file (pointed to by io_table->file_table_ptr) */
typedef struct MALPHAS_ALIGN(8) MalphasFileTable {
    MalphasRemoveFileFn remove_file;
    MalphasRenameFileFn rename_file;
    MalphasListFilesFn  list_files;
    const char*         save_root; /* absolute, at most 240 bytes, NULL without a writable folder. Lives until shutdown */
} MalphasFileTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasFileTable) == 32 || sizeof(void*) != 8,
                      "MalphasFileTable must be 32 bytes on 64-bit targets");

/* 48-byte host binary file I/O, audio, render & stream service table (pointed to by frame_state->io_table_ptr) */
typedef struct MALPHAS_ALIGN(8) MalphasHostIoTable {
    MalphasReadFileFn  read_file;
    MalphasWriteFileFn write_file;
    uint64_t           audio_table_ptr;
    uint64_t           render_table_ptr; /* MalphasHostRenderTable*, 0 until a renderer exists */
    uint64_t           stream_table_ptr; /* MalphasStreamTable*, 0 when host has no async streaming */
    uint64_t           file_table_ptr;   /* MalphasFileTable* */
} MalphasHostIoTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasHostIoTable) == 48 || sizeof(void*) != 8,
                      "MalphasHostIoTable must be 48 bytes on 64-bit targets");

/* 40-byte read-only descriptor of one baked animation clip (pointed to by MalphasSkinDesc.clips_ptr) */
typedef struct MALPHAS_ALIGN(8) MalphasAnimClipDesc {
    uint64_t channels_ptr;        /* const 16-byte {joint, path, key_offset, key_count}[channel_count] */
    uint64_t times_ptr;           /* const float[keyframe_count] */
    uint64_t values_ptr;          /* const float[keyframe_count * 4] */
    uint32_t channel_count;
    uint32_t keyframe_count;
    float    duration;
    uint32_t looping;
} MalphasAnimClipDesc;

MALPHAS_STATIC_ASSERT(sizeof(MalphasAnimClipDesc) == 40, "MalphasAnimClipDesc must be 40 bytes");

/* 64-byte read-only description of one GPU-skinned / morph-target mesh slot (filled by skin_describe) */
typedef struct MALPHAS_ALIGN(8) MalphasSkinDesc {
    uint32_t mesh_index;
    uint32_t joint_count;
    uint32_t vertex_count;
    uint32_t generation;          /* bumps whenever skins reload; stale pointers must be dropped */
    uint64_t parents_ptr;         /* const int32_t[joint_count], -1 = root */
    uint64_t inv_bind_ptr;        /* const float[joint_count * 12], row-major 3x4 */
    uint64_t bind_trs_ptr;        /* const float[joint_count * 10]: t.xyz, q.xyzw, s.xyz */
    uint32_t clip_count;          /* number of valid MalphasAnimClipDesc entries at clips_ptr */
    uint32_t morph_target_count;  /* number of GPU morph targets (0..8) */
    uint64_t clips_ptr;           /* const MalphasAnimClipDesc[clip_count] */
    uint64_t morph_weights_ptr;   /* const float[morph_target_count], the weights of the pack; 0 without targets */
} MalphasSkinDesc;

MALPHAS_STATIC_ASSERT(sizeof(MalphasSkinDesc) == 64, "MalphasSkinDesc must be 64 bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasSkinDesc, morph_weights_ptr) == 56, "MalphasSkinDesc.morph_weights_ptr offset mismatch");

/* 32-byte compact external GPU Swarm voxel instance (MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) */
typedef struct MalphasVoxelInstance32 {
    float    pos[3];           /* world-space voxel center (x, y, z) */
    float    scale;            /* uniform edge scale; <= 0.0f hides/culls slot */
    uint32_t color_argb;       /* 0xAARRGGBB: A = material/flags, R/G/B = sRGB albedo */
    uint32_t damage_u8_packed; /* [7:0] = grayscale hardness/damage (0=black/hardest..255=white/shattered), [31:8] = chunk/mesh/flags */
    uint32_t mesh_id;          /* mesh asset index in Malphas mesh pool (0 = unit cube) */
    uint32_t flags;            /* bit 0 = hidden (MALPHAS_VOXEL_FLAG_HIDDEN), bit 1 = emissive */
} MalphasVoxelInstance32;

MALPHAS_STATIC_ASSERT(sizeof(MalphasVoxelInstance32) == 32, "MalphasVoxelInstance32 must be 32 bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVoxelInstance32, pos) == 0, "MalphasVoxelInstance32.pos offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVoxelInstance32, scale) == 12, "MalphasVoxelInstance32.scale offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVoxelInstance32, color_argb) == 16, "MalphasVoxelInstance32.color_argb offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVoxelInstance32, damage_u8_packed) == 20, "MalphasVoxelInstance32.damage_u8_packed offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVoxelInstance32, mesh_id) == 24, "MalphasVoxelInstance32.mesh_id offset mismatch");
MALPHAS_STATIC_ASSERT(offsetof(MalphasVoxelInstance32, flags) == 28, "MalphasVoxelInstance32.flags offset mismatch");

/* 32-byte host GPU Swarm service table (pointed to by GpuTelemetry.swarm_table_ptr; NULL when headless) */
typedef struct MALPHAS_ALIGN(8) MalphasSwarmTable {
    void*                     ctx;
    MalphasSwarmConfigureFn   configure;
    MalphasSwarmWriteVoxelsFn write_voxels;
    uint32_t                  max_entities;
    uint32_t                  particle_table_offset; /* bytes from this table to MalphasParticleTable, 0 = no particles */
} MalphasSwarmTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasSwarmTable) == 32 || sizeof(void*) != 8,
                      "MalphasSwarmTable must be 32 bytes on 64-bit targets");

/* 80-byte burst of GPU particles in world space: meters, seconds and linear HDR radiance. A particle takes 0.5 to 1.0
 * of speed and lifetime at random, fades out over its life and adds its light to the scene. */
typedef struct MalphasParticleEmitter {
    float    pos[3];
    float    radius;      /* particles start inside this sphere */
    float    dir[3];
    float    speed;
    float    color[3];
    float    size;        /* billboard and collision radius */
    float    spread;      /* 0 = along dir, 1 = every direction */
    float    lifetime;
    float    gravity;     /* downward acceleration, negative to rise */
    float    drag;        /* fraction of the velocity lost per second, exponential */
    float    restitution; /* 0 = stops at a surface, 1 = keeps its speed */
    float    floor_y;     /* plane that always bounces, besides the SDF scene of the renderer without ray tracing */
    float    stretch;     /* seconds of motion that the billboard covers */
    uint32_t count;
} MalphasParticleEmitter;

MALPHAS_STATIC_ASSERT(sizeof(MalphasParticleEmitter) == 80, "MalphasParticleEmitter must be 80 bytes");

/* 24-byte host GPU particle table (at MalphasSwarmTable.particle_table_offset) */
typedef struct MALPHAS_ALIGN(8) MalphasParticleTable {
    void*                 ctx;
    MalphasParticleEmitFn emit;      /* queues a burst for the next frame; < 0 when it is invalid or does not fit */
    uint32_t              capacity;  /* the oldest particles make room past this count */
    uint32_t              max_emits; /* bursts per frame */
} MalphasParticleTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasParticleTable) == 24 || sizeof(void*) != 8,
                      "MalphasParticleTable must be 24 bytes on 64-bit targets");

/* 64-byte host render service table (pointed to by io_table->render_table_ptr; NULL when headless-check) */
typedef struct MALPHAS_ALIGN(8) MalphasHostRenderTable {
    void*                     ctx;
    MalphasSkinSetInstancesFn skin_set_instances;
    MalphasSkinDescribeFn     skin_describe;
    MalphasSkinSetPaletteFn   skin_set_palette;     /* rows_3x4 == NULL returns the pose to the PAL clip */
    uint64_t                skin_generation;        /* mirrors MalphasSkinDesc.generation without a call */
    MalphasSkinSetMorphFn   skin_set_morph_weights; /* uploads up to 8 float morph weights for the pose */
    uint64_t                surface_ptr;   /* Optional per-frame material overrides, valid after begin_frame. */
    MalphasImportGlbFn      import_glb;    /* NULL on Android */
} MalphasHostRenderTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasHostRenderTable) == 64 || sizeof(void*) != 8,
                      "MalphasHostRenderTable must be 64 bytes on 64-bit targets");

/* 64-byte Phoenix spatial audio real-time telemetry snapshot */
typedef struct MALPHAS_ALIGN(8) MalphasAudioTelemetry {
    uint64_t callbacks_total;
    uint64_t frames_total;
    uint64_t xruns;
    uint32_t sample_rate;
    uint32_t channels;
    uint32_t latency_frames;
    uint32_t backend_id;
    uint32_t cpu_load_x100;
    uint32_t is_running;
    uint32_t ftz_daz_active;
    uint32_t ring_fill_frames;
    uint32_t device_count;
    uint32_t fdtd_gpu_bakes;
} MalphasAudioTelemetry;

MALPHAS_STATIC_ASSERT(sizeof(MalphasAudioTelemetry) == 64, "MalphasAudioTelemetry must be 64 bytes");

/* 64-byte Vulkan 2D/3D acoustic FDTD impulse response bake descriptor (matches PhxFdtdBakeDesc) */
typedef struct MALPHAS_ALIGN(8) MalphasFdtdBakeDesc {
    uint32_t nx;
    uint32_t ny;
    uint32_t nz;
    uint32_t sample_rate;
    uint32_t num_steps;
    uint32_t pml_width;
    uint32_t src_x;
    uint32_t src_y;
    uint32_t src_z;
    uint32_t dst_x;
    uint32_t dst_y;
    uint32_t dst_z;
    float    dx_m;
    float    speed_of_sound;
    uint32_t normalize_ir;
    uint32_t reserved;
} MalphasFdtdBakeDesc;

MALPHAS_STATIC_ASSERT(sizeof(MalphasFdtdBakeDesc) == 64, "MalphasFdtdBakeDesc must be 64 bytes");

/* Phoenix real-time hardware audio + Vulkan FDTD callback signatures (all <= 4 args) */
typedef int32_t  (*MalphasAudioOpenFn)(
    void*    ctx,
    uint32_t sample_rate,
    uint32_t channels,
    uint32_t backend_pref
);
typedef void     (*MalphasAudioCloseFn)(void* ctx);
typedef uint32_t (*MalphasAudioPushPcmFn)(
    void*        ctx,
    const float* interleaved_f32,
    uint32_t     num_frames
);
typedef int32_t  (*MalphasAudioTelemetryFn)(
    void* ctx,
    void* out_telemetry_64b
);
typedef int32_t  (*MalphasAudioBakeFdtdFn)(
    void*          ctx,
    const void*    desc_64b,
    const uint8_t* voxel_mat,
    float*         out_ir
);
typedef int32_t  (*MalphasAudioNullPumpFn)(
    void*    ctx,
    float*   out_interleaved_f32,
    uint32_t num_frames
);

/* 64-byte Host -> Core Phoenix audio bridge table (pointed to by io_table->audio_table_ptr) */
typedef struct MALPHAS_ALIGN(8) MalphasAudioTable {
    void*                   ctx;
    MalphasAudioOpenFn      open_stream;
    MalphasAudioCloseFn     close_stream;
    MalphasAudioPushPcmFn   push_pcm;
    MalphasAudioTelemetryFn get_telemetry;
    MalphasAudioBakeFdtdFn  bake_fdtd_ir;
    MalphasAudioNullPumpFn  pump_null;
    uint64_t                reserved0;
} MalphasAudioTable;

MALPHAS_STATIC_ASSERT(sizeof(MalphasAudioTable) == 64 || sizeof(void*) != 8,
                      "MalphasAudioTable must be 64 bytes on 64-bit targets");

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

/* 64-byte GPU instanced SDF + MTSDF UI primitive (alias of StolasUIPrimitive) */
typedef StolasUIPrimitive MalphasUIPrimitive;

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

/* GpuTelemetry.reserved0 describes the active mesh pool even without timestamp support. */
#define MALPHAS_MESH_POOL_BUILTIN 1u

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
    uint64_t swarm_table_ptr;
} MalphasGpuTelemetry;

MALPHAS_STATIC_ASSERT(sizeof(MalphasGpuTelemetry) == 128, "MalphasGpuTelemetry must be 128 bytes");
MALPHAS_STATIC_ASSERT(offsetof(MalphasGpuTelemetry, vram_used_bytes) == 64, "vram_used_bytes must start at byte 64");
MALPHAS_STATIC_ASSERT(offsetof(MalphasGpuTelemetry, swarm_table_ptr) == 120, "swarm_table_ptr must start at byte 120");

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
