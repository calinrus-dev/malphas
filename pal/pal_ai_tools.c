#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif
#if !defined(_WIN32)
  #define _DEFAULT_SOURCE
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_ai.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if !defined(_WIN32)
  #include <dirent.h>
  #include <limits.h>
#endif

/* =========================================================================
 * Portable Minimal JSON Helpers (Zero External Dependencies)
 * ========================================================================= */
uint32_t pal_ai_json_append_str(char* dst, uint32_t cap, uint32_t pos, const char* s) {
    if (!dst || !s || pos >= cap) return pos;
    while (*s && pos + 1u < cap) dst[pos++] = *s++;
    dst[pos] = '\0';
    return pos;
}

uint32_t pal_ai_json_append_escaped(
    char* dst, uint32_t cap, uint32_t pos, const char* src, uint32_t len
) {
    if (!dst || !src || pos >= cap) return pos;
    for (uint32_t i = 0u; i < len && pos + 2u < cap; ++i) {
        const unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            dst[pos++] = '\\';
            dst[pos++] = (char)c;
        } else if (c == '\n') {
            dst[pos++] = '\\'; dst[pos++] = 'n';
        } else if (c == '\r') {
            dst[pos++] = '\\'; dst[pos++] = 'r';
        } else if (c == '\t') {
            dst[pos++] = '\\'; dst[pos++] = 't';
        } else if (c >= 32u) {
            dst[pos++] = (char)c;
        }
    }
    dst[pos] = '\0';
    return pos;
}

static const char* json_find_key_val(const char* json, const char* key) {
    if (!json || !key) return NULL;
    char pat[80];
    int pn = snprintf(pat, sizeof(pat), "\"%s\"", key);
    if (pn <= 0 || (size_t)pn >= sizeof(pat)) return NULL;
    const char* p = json;
    while ((p = strstr(p, pat)) != NULL) {
        p += (size_t)pn;
        while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') ++p;
        if (*p == ':') {
            ++p;
            while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') ++p;
            return p;
        }
    }
    return NULL;
}

int32_t pal_ai_json_find_str(const char* json, const char* key, char* out, uint32_t cap) {
    if (!out || cap == 0u) return 0;
    out[0] = '\0';
    const char* p = json_find_key_val(json, key);
    if (!p || *p != '"') return 0;
    ++p;
    uint32_t w = 0u;
    while (*p && *p != '"') {
        if (*p == '\\' && p[1] != '\0') {
            ++p;
            char ch = *p;
            if (ch == 'n') ch = '\n';
            else if (ch == 'r') ch = '\r';
            else if (ch == 't') ch = '\t';
            if (w + 1u < cap) out[w++] = ch;
            ++p;
        } else {
            if (w + 1u < cap) out[w++] = *p;
            ++p;
        }
    }
    out[w] = '\0';
    return 1;
}

int32_t pal_ai_json_find_u32(const char* json, const char* key, uint32_t* out_val) {
    const char* p = json_find_key_val(json, key);
    if (!p || (!isdigit((unsigned char)*p) && *p != '-')) return 0;
    char* end = NULL;
    unsigned long v = strtoul(p, &end, 10);
    if (end == p) return 0;
    if (out_val) *out_val = (uint32_t)v;
    return 1;
}

int32_t pal_ai_json_find_f32(const char* json, const char* key, float* out_val) {
    const char* p = json_find_key_val(json, key);
    if (!p) return 0;
    char* end = NULL;
    double v = strtod(p, &end);
    if (end == p) return 0;
    if (out_val) *out_val = (float)v;
    return 1;
}

/* =========================================================================
 * Canonical Workspace-Confined Project File Tools
 * ========================================================================= */
int32_t pal_ai_resolve_workspace_path(
    const char* workspace_root,
    const char* rel_path,
    char*       out_abs,
    uint32_t    out_cap
) {
    if (!workspace_root || !rel_path || !out_abs || out_cap < 8u) return 0;
    out_abs[0] = '\0';
    if (rel_path[0] == '\0' || rel_path[0] == '/' || rel_path[0] == '\\') return 0;
    if (strstr(rel_path, "..") != NULL) return 0;
#if !defined(_WIN32)
    char root_real[PATH_MAX];
    if (!realpath(workspace_root, root_real)) return 0;
    const size_t rlen = strlen(root_real);

    char joined[PATH_MAX];
    int jn = snprintf(joined, sizeof(joined), "%s/%s", root_real, rel_path);
    if (jn <= 0 || (size_t)jn >= sizeof(joined)) return 0;

    char target_real[PATH_MAX];
    if (realpath(joined, target_real) != NULL) {
        if (strncmp(target_real, root_real, rlen) != 0) return 0;
        if (target_real[rlen] != '\0' && target_real[rlen] != '/') return 0;
        if (strlen(target_real) + 1u > (size_t)out_cap) return 0;
        strcpy(out_abs, target_real);
        return 1;
    }

    char parent[PATH_MAX];
    strcpy(parent, joined);
    char* slash = strrchr(parent, '/');
    if (!slash) return 0;
    const char* base = slash + 1;
    if (base[0] == '\0' || strcmp(base, ".") == 0 || strcmp(base, "..") == 0) return 0;
    *slash = '\0';
    char parent_real[PATH_MAX];
    if (!realpath(parent, parent_real)) return 0;
    if (strncmp(parent_real, root_real, rlen) != 0) return 0;
    if (parent_real[rlen] != '\0' && parent_real[rlen] != '/') return 0;
    int fn = snprintf(out_abs, (size_t)out_cap, "%s/%s", parent_real, base);
    return (fn > 0 && (uint32_t)fn < out_cap) ? 1 : 0;
#else
    int fn = snprintf(out_abs, (size_t)out_cap, "%s\\%s", workspace_root, rel_path);
    return (fn > 0 && (uint32_t)fn < out_cap) ? 1 : 0;
#endif
}

int32_t pal_ai_exec_workspace_tool(
    const char* workspace_root,
    const char* tool_json,
    char*       out_res_json,
    uint32_t    out_cap
) {
    if (!workspace_root || !tool_json || !out_res_json || out_cap < 32u) return 0;
    char tool[48];
    if (!pal_ai_json_find_str(tool_json, "tool", tool, (uint32_t)sizeof(tool))) return 0;

    if (strcmp(tool, "read_file") == 0) {
        char rel[256], abs_p[1024];
        if (!pal_ai_json_find_str(tool_json, "path", rel, (uint32_t)sizeof(rel)) ||
            !pal_ai_resolve_workspace_path(workspace_root, rel, abs_p, (uint32_t)sizeof(abs_p))) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"invalid_or_outside_workspace_path\"}");
            return 1;
        }
        FILE* f = fopen(abs_p, "rb");
        if (!f) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"file_not_found\"}");
            return 1;
        }
        char buf[3072];
        size_t n = fread(buf, 1u, sizeof(buf) - 1u, f);
        fclose(f);
        buf[n] = '\0';
        uint32_t pos = 0u;
        pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "{\"ok\":true,\"tool\":\"read_file\",\"content\":\"");
        pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, buf, (uint32_t)n);
        (void)pal_ai_json_append_str(out_res_json, out_cap, pos, "\"}");
        return 1;
    }

    if (strcmp(tool, "write_file") == 0) {
        char rel[256], abs_p[1024], content[3072];
        if (!pal_ai_json_find_str(tool_json, "path", rel, (uint32_t)sizeof(rel)) ||
            !pal_ai_resolve_workspace_path(workspace_root, rel, abs_p, (uint32_t)sizeof(abs_p))) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"invalid_or_outside_workspace_path\"}");
            return 1;
        }
        if (!pal_ai_json_find_str(tool_json, "content", content, (uint32_t)sizeof(content))) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"missing_content\"}");
            return 1;
        }
        FILE* f = fopen(abs_p, "wb");
        if (!f) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"write_open_failed\"}");
            return 1;
        }
        const size_t len = strlen(content);
        const size_t wr = fwrite(content, 1u, len, f);
        fclose(f);
        snprintf(out_res_json, (size_t)out_cap, "{\"ok\":%s,\"tool\":\"write_file\",\"bytes\":%u}",
                 (wr == len) ? "true" : "false", (unsigned)wr);
        return 1;
    }

    if (strcmp(tool, "list_files") == 0) {
#if !defined(_WIN32)
        char rel[256], abs_p[1024];
        int has_rel = pal_ai_json_find_str(tool_json, "path", rel, (uint32_t)sizeof(rel));
        if (!has_rel || rel[0] == '\0' || strcmp(rel, ".") == 0) {
            snprintf(abs_p, sizeof(abs_p), "%s", workspace_root);
        } else if (!pal_ai_resolve_workspace_path(workspace_root, rel, abs_p, (uint32_t)sizeof(abs_p))) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"invalid_or_outside_workspace_path\"}");
            return 1;
        }
        DIR* d = opendir(abs_p);
        if (!d) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"dir_open_failed\"}");
            return 1;
        }
        uint32_t pos = 0u;
        pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "{\"ok\":true,\"tool\":\"list_files\",\"entries\":[");
        struct dirent* de;
        int first = 1, count = 0;
        while ((de = readdir(d)) != NULL && count < 64) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            if (!first) pos = pal_ai_json_append_str(out_res_json, out_cap, pos, ",");
            pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "\"");
            pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, de->d_name, (uint32_t)strlen(de->d_name));
            pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "\"");
            first = 0;
            ++count;
        }
        closedir(d);
        (void)pal_ai_json_append_str(out_res_json, out_cap, pos, "]}");
        return 1;
#else
        snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"list_files_win32_stub\"}");
        return 1;
#endif
    }
    return 0;
}
