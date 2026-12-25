#ifndef MALPHAS_PAL_AI_H
#define MALPHAS_PAL_AI_H

#include "malphas_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Provider IDs matching src/editor/state.mojo */
#define MALPHAS_AI_PROV_OPENROUTER  0u
#define MALPHAS_AI_PROV_OPENAI      1u
#define MALPHAS_AI_PROV_ANTHROPIC   2u
#define MALPHAS_AI_PROV_GEMINI      3u
#define MALPHAS_AI_PROV_OLLAMA      4u
#define MALPHAS_AI_PROV_CODEX       5u
#define MALPHAS_AI_PROV_CLAUDE_CODE 6u
#define MALPHAS_AI_PROV_ANTIGRAVITY 7u
#define MALPHAS_AI_PROV_CUSTOM      8u

typedef struct MalphasAiRuntime   MalphasAiRuntime;
typedef struct MalphasFileSnapRing MalphasFileSnapRing;

/* Creates background AI worker + hardened local Unix IPC server. */
MalphasAiRuntime* pal_ai_create(const char* workspace_root, const char* ipc_path);

/* Populates the 64-byte ABI vtable passed to core via frame->ai_bridge_ptr. */
void pal_ai_fill_bridge(MalphasAiRuntime* rt, MalphasAiBridgeTable* out_bridge);

/* Returns readable wake-up fd for poll()/epoll() integration on POSIX (-1 on Win32). */
int32_t pal_ai_wake_fd(const MalphasAiRuntime* rt);

/* Drains pending wake-up bytes after poll() wakes. */
void pal_ai_drain_wake(MalphasAiRuntime* rt);

/* Viewport capture handshake. Returns the ticket of a waiting request, or 0. */
uint32_t pal_ai_poll_capture_req(MalphasAiRuntime* rt, uint32_t* out_scope_window);

/*
 * Answers `ticket` with tightly packed 4-byte texels, or NULL on failure. A ticket that already timed out is ignored.
 * The texels must stay valid until pal_ai_poll_capture_req returns another ticket or the runtime is destroyed.
 */
void pal_ai_complete_capture(
    MalphasAiRuntime* rt,
    uint32_t          ticket,
    const uint8_t*    px,
    uint32_t          w,
    uint32_t          h,
    uint32_t          bgra
);

/* Cleanly stops worker + IPC threads, removes socket, frees all memory (0 leaks). */
void pal_ai_destroy(MalphasAiRuntime* rt);

/* String- and depth-aware minimal JSON helpers shared across pal_ai*.c */
uint32_t pal_ai_json_append_str(char* dst, uint32_t cap, uint32_t pos, const char* s);
uint32_t pal_ai_json_append_escaped(char* dst, uint32_t cap, uint32_t pos, const char* src, uint32_t len);
int32_t  pal_ai_json_has_top_key(const char* json, const char* key);
int32_t  pal_ai_json_find_str(const char* json, const char* key, char* out, uint32_t cap);
int32_t  pal_ai_json_find_u32(const char* json, const char* key, uint32_t* out_val);
int32_t  pal_ai_json_find_f32(const char* json, const char* key, float* out_val);
int32_t  pal_ai_has_unsafe_cfg_chars(const char* s);
int32_t  pal_ai_extract_tool_json(const char* text, char* out, uint32_t out_cap);

/* In-RAM lossless pre-edit file snapshot ring (aborts write if file >2 MiB or OOM). */
MalphasFileSnapRing* pal_ai_file_ring_create(void);
void                 pal_ai_file_ring_destroy(MalphasFileSnapRing* ring);

/* Hardened canonical workspace path validator (blocks .git/, .., dangling symlinks). */
int32_t pal_ai_resolve_workspace_path(
    const char* workspace_root,
    const char* rel_path,
    char*       out_abs,
    uint32_t    out_cap
);

/* Executes read_file/write_file/list_files/file_history/file_rollback with RAM rollback safety. */
int32_t pal_ai_exec_workspace_tool_ex(
    MalphasFileSnapRing* ring,
    const char*          workspace_root,
    const char*          tool_json,
    uint32_t             writes_locked,
    char*                out_res_json,
    uint32_t             out_cap
);

/* Convenience stateless wrapper for unit tests (read/write/list without ring). */
int32_t pal_ai_exec_workspace_tool(
    const char* workspace_root,
    const char* tool_json,
    char*       out_res_json,
    uint32_t    out_cap
);

/* Box-downsamples 4-byte texels to at most max_w columns and writes them as a P6 PPM. Returns 1 on success. */
int32_t pal_ai_write_reduced_ppm(
    const char*    path,
    const uint8_t* px,
    uint32_t       w,
    uint32_t       h,
    uint32_t       bgra,
    uint32_t       max_w,
    uint32_t*      out_w,
    uint32_t*      out_h
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_AI_H */
