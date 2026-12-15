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

typedef struct MalphasAiRuntime MalphasAiRuntime;

/* Creates background AI worker + local IPC server (workspace_root may be NULL -> cwd). */
MalphasAiRuntime* pal_ai_create(const char* workspace_root, const char* ipc_path);

/* Populates the 64-byte ABI vtable passed to core via frame->ai_bridge_ptr. */
void pal_ai_fill_bridge(MalphasAiRuntime* rt, MalphasAiBridgeTable* out_bridge);

/* Returns readable wake-up fd for poll() integration on POSIX (-1 on Win32 or disabled). */
int32_t pal_ai_wake_fd(const MalphasAiRuntime* rt);

/* Drains pending wake-up bytes after poll() wakes. */
void pal_ai_drain_wake(MalphasAiRuntime* rt);

/* Cleanly stops worker + IPC threads, removes socket, frees all memory. */
void pal_ai_destroy(MalphasAiRuntime* rt);

/* Minimal portable JSON helpers shared between pal_ai.c and pal_ai_tools.c */
uint32_t pal_ai_json_append_str(char* dst, uint32_t cap, uint32_t pos, const char* s);
uint32_t pal_ai_json_append_escaped(char* dst, uint32_t cap, uint32_t pos, const char* src, uint32_t len);
int32_t  pal_ai_json_find_str(const char* json, const char* key, char* out, uint32_t cap);
int32_t  pal_ai_json_find_u32(const char* json, const char* key, uint32_t* out_val);
int32_t  pal_ai_json_find_f32(const char* json, const char* key, float* out_val);

/* Safe canonical workspace path validator (returns 1 if resolved path is strictly inside root). */
int32_t pal_ai_resolve_workspace_path(
    const char* workspace_root,
    const char* rel_path,
    char*       out_abs,
    uint32_t    out_cap
);

/* Direct JSON tool executor for workspace-scoped project file operations (read/write/list). */
int32_t pal_ai_exec_workspace_tool(
    const char* workspace_root,
    const char* tool_json,
    char*       out_res_json,
    uint32_t    out_cap
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_AI_H */
