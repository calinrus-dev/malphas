#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif
#if !defined(_WIN32)
  #if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
    #define _DARWIN_C_SOURCE
  #endif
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
  #include <errno.h>
  #include <fcntl.h>
  #include <limits.h>
  #include <pthread.h>
  #include <sys/stat.h>
  #include <unistd.h>
#endif

#define AI_FILE_RING_CAP   32u
#define AI_FILE_SNAP_MAX   (2u * 1024u * 1024u)
#define AI_FILE_READ_MAX   16384u

#include "pal_ai_json.h"

/* =========================================================================
 * Hardened Canonical Workspace Path Validator (.git/, .., Symlink Blocking)
 * ========================================================================= */
static int32_t path_has_forbidden_segment(const char* rel_path) {
    const char* p = rel_path;
    while (*p) {
        const char* seg = p;
        while (*p && *p != '/' && *p != '\\') {
            if ((unsigned char)*p < 32u) return 1;
            ++p;
        }
        const size_t slen = (size_t)(p - seg);
        if (slen == 2u && seg[0] == '.' && seg[1] == '.') return 1;
        if (slen == 4u && seg[0] == '.' &&
            (seg[1] == 'g' || seg[1] == 'G') &&
            (seg[2] == 'i' || seg[2] == 'I') &&
            (seg[3] == 't' || seg[3] == 'T')) {
            return 1;
        }
        if (*p) ++p;
    }
    return 0;
}

int32_t pal_ai_resolve_workspace_path(
    const char* workspace_root,
    const char* rel_path,
    char*       out_abs,
    uint32_t    out_cap
) {
    if (!workspace_root || !rel_path || !out_abs || out_cap < 8u) return 0;
    out_abs[0] = '\0';
    if (rel_path[0] == '\0' || rel_path[0] == '/' || rel_path[0] == '\\') return 0;
    if (path_has_forbidden_segment(rel_path)) return 0;

#if !defined(_WIN32)
    char root_real[PATH_MAX];
    if (!realpath(workspace_root, root_real)) return 0;
    const size_t rlen = strlen(root_real);

    char joined[PATH_MAX];
    int jn = snprintf(joined, sizeof(joined), "%s/%s", root_real, rel_path);
    if (jn <= 0 || (size_t)jn >= sizeof(joined)) return 0;

    /* Reject ANY symlink (including dangling symlinks!) on the target path itself */
    struct stat lst;
    if (lstat(joined, &lst) == 0 && S_ISLNK(lst.st_mode)) return 0;

    char target_real[PATH_MAX];
    if (realpath(joined, target_real) != NULL) {
        if (strncmp(target_real, root_real, rlen) != 0) return 0;
        if (target_real[rlen] != '\0' && target_real[rlen] != '/') return 0;
        /* A linked parent directory can lead into .git, so check where the path resolved too. */
        if (path_has_forbidden_segment(target_real + rlen)) return 0;
        if (strlen(target_real) + 1u > (size_t)out_cap) return 0;
        strcpy(out_abs, target_real);
        return 1;
    }

    /* New file: validate canonical parent directory strictly inside workspace root */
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
    if (path_has_forbidden_segment(parent_real + rlen)) return 0;
    int fn = snprintf(out_abs, (size_t)out_cap, "%s/%s", parent_real, base);
    return (fn > 0 && (uint32_t)fn < out_cap) ? 1 : 0;
#else
    if (strchr(rel_path, ':') != NULL) return 0;
    int fn = snprintf(out_abs, (size_t)out_cap, "%s\\%s", workspace_root, rel_path);
    return (fn > 0 && (uint32_t)fn < out_cap) ? 1 : 0;
#endif
}

/* =========================================================================
 * Lossless In-RAM Pre-Edit File Snapshot Ring (Atomic Write + Rollback)
 * ========================================================================= */
typedef struct FileSnap {
    uint32_t id;
    uint32_t existed;
    uint32_t byte_len;
    uint32_t file_mode;
    char     rel_path[256];
    char     label[48];
    uint8_t* data;
} FileSnap;

struct MalphasFileSnapRing {
    FileSnap slots[AI_FILE_RING_CAP];
    uint32_t next_id;
    uint32_t pending_id;
    uint32_t pending_len;
    char     pending_rel[256];
    uint8_t* pending_data;
#if !defined(_WIN32)
    pthread_mutex_t mu;
#endif
};

MalphasFileSnapRing* pal_ai_file_ring_create(void) {
    MalphasFileSnapRing* r = (MalphasFileSnapRing*)calloc(1u, sizeof(MalphasFileSnapRing));
    if (!r) return NULL;
#if !defined(_WIN32)
    pthread_mutex_init(&r->mu, NULL);
#endif
    return r;
}

void pal_ai_file_ring_destroy(MalphasFileSnapRing* ring) {
    if (!ring) return;
    for (uint32_t i = 0u; i < AI_FILE_RING_CAP; ++i) {
        free(ring->slots[i].data);
        ring->slots[i].data = NULL;
    }
    free(ring->pending_data);
    ring->pending_data = NULL;
#if !defined(_WIN32)
    pthread_mutex_destroy(&ring->mu);
#endif
    free(ring);
}

static int32_t atomic_write_bytes(const char* abs_p, const void* data, size_t len, uint32_t mode_hint) {
#if !defined(_WIN32)
    mode_t mode = (mode_hint != 0u) ? (mode_t)(mode_hint & 07777u) : (mode_t)0644;
    if (mode_hint == 0u) {
        struct stat st;
        if (stat(abs_p, &st) == 0 && S_ISREG(st.st_mode)) mode = (mode_t)(st.st_mode & 07777u);
    }
    char tmp_p[PATH_MAX];
    int tn = snprintf(tmp_p, sizeof(tmp_p), "%s.malphas_tmp_%d", abs_p, (int)getpid());
    if (tn <= 0 || (size_t)tn >= sizeof(tmp_p)) return 0;
    int fd = open(tmp_p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return 0;
    const uint8_t* src = (const uint8_t*)data;
    size_t off = 0u;
    while (off < len) {
        ssize_t w = write(fd, src + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd); (void)unlink(tmp_p);
            return 0;
        }
        off += (size_t)w;
    }
    (void)fchmod(fd, mode);
    if (close(fd) != 0) { (void)unlink(tmp_p); return 0; }
    if (rename(tmp_p, abs_p) != 0) { (void)unlink(tmp_p); return 0; }
    return 1;
#else
    (void)mode_hint;
    FILE* f = fopen(abs_p, "wb");
    if (!f) return 0;
    size_t wr = (len > 0u) ? fwrite(data, 1u, len, f) : 0u;
    fclose(f);
    return (wr == len) ? 1 : 0;
#endif
}

#define AI_DIFF_NEW_MAX 384u
/* Per-side limits in response bytes, so the escaped diff and both paths fit the 4 KiB tool reply. */
#define AI_DIFF_OLD_BUDGET 1100u
#define AI_DIFF_NEW_BUDGET 1900u
#define AI_DIFF_CAP        4096u
#define AI_DIFF_MARK       "\n[truncated]"

/* JSON escaping drops control bytes, so spell them as visible \u00XX text. A CR before LF is kept.
   Returns 1 when the budget cut the text. */
static int diff_append_visible(char* out, uint32_t cap, uint32_t* pos, const char* s, size_t len, uint32_t budget) {
    for (size_t i = 0u; i < len; ++i) {
        const unsigned char c = (unsigned char)s[i];
        const int crlf = c == '\r' && i + 1u < len && s[i + 1u] == '\n';
        const int hidden = (c < 32u && c != '\n' && c != '\t' && !crlf) || c == 127u;
        char piece[8] = { (char)c, '\0' };
        uint32_t n = 1u, cost = (c == '"' || c == '\\' || c < 32u) ? 2u : 1u;
        if (hidden) { n = (uint32_t)snprintf(piece, sizeof(piece), "\\u%04x", c); cost = n + 1u; }
        if (cost > budget || *pos + n >= cap) return 1;
        memcpy(out + *pos, piece, n);
        *pos += n;
        out[*pos] = '\0';
        budget -= cost;
    }
    return 0;
}

static uint32_t build_write_diff_preview(
    const char* abs_p, const char* rel, const char* next_s, size_t next_len, char* out, uint32_t cap, int* out_truncated
) {
    uint32_t pos = 0u;
    char old_buf[512];
    size_t old_n = 0u;
    int old_cut = 0;
    FILE* f = fopen(abs_p, "rb");
    if (f) { old_n = fread(old_buf, 1u, sizeof(old_buf) - 1u, f); old_cut = old_n == sizeof(old_buf) - 1u && fgetc(f) != EOF; fclose(f); }
    pos = pal_ai_json_append_str(out, cap, pos, "--- a/");
    pos = pal_ai_json_append_str(out, cap, pos, rel);
    pos = pal_ai_json_append_str(out, cap, pos, "\n+++ b/");
    pos = pal_ai_json_append_str(out, cap, pos, rel);
    pos = pal_ai_json_append_str(out, cap, pos, "\n- ");
    if (old_n == 0u) pos = pal_ai_json_append_str(out, cap, pos, "(new file)");
    old_cut |= diff_append_visible(out, cap, &pos, old_buf, old_n, AI_DIFF_OLD_BUDGET);
    if (old_cut) pos = pal_ai_json_append_str(out, cap, pos, AI_DIFF_MARK);
    pos = pal_ai_json_append_str(out, cap, pos, "\n+ ");
    const size_t show = (next_len < AI_DIFF_NEW_MAX) ? next_len : AI_DIFF_NEW_MAX;
    const int new_cut = diff_append_visible(out, cap, &pos, next_s, show, AI_DIFF_NEW_BUDGET) || next_len > show;
    if (new_cut) pos = pal_ai_json_append_str(out, cap, pos, AI_DIFF_MARK);
    *out_truncated = old_cut || new_cut;
    return pos;
}

/* Returns snapshot id (>0) on lossless capture, or 0 on error (too large / non-regular / OOM -> ABORT write). */
static uint32_t ring_capture_before_write(
    MalphasFileSnapRing* ring, const char* abs_p, const char* rel_path, const char* label
) {
    if (!ring) return 1u;
    uint32_t existed = 0u, flen = 0u, fmode = 0644u;
    uint8_t* copy = NULL;

#if !defined(_WIN32)
    int fd = open(abs_p, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || (uint64_t)st.st_size > (uint64_t)AI_FILE_SNAP_MAX) {
            close(fd);
            return 0u; /* refuse to truncate large/special files */
        }
        existed = 1u;
        flen = (uint32_t)st.st_size;
        fmode = (uint32_t)(st.st_mode & 07777u);
        if (flen > 0u) {
            copy = (uint8_t*)malloc((size_t)flen);
            if (!copy) { close(fd); return 0u; }
            uint32_t off = 0u;
            while (off < flen) {
                ssize_t n = read(fd, copy + off, (size_t)(flen - off));
                if (n < 0) { if (errno == EINTR) continue; free(copy); close(fd); return 0u; }
                if (n == 0) break;
                off += (uint32_t)n;
            }
            if (off != flen) { free(copy); close(fd); return 0u; }
        }
        close(fd);
    } else if (errno != ENOENT) {
        return 0u;
    }
    pthread_mutex_lock(&ring->mu);
#else
    FILE* f = fopen(abs_p, "rb");
    if (f) {
        existed = 1u;
        if (fseek(f, 0, SEEK_END) == 0) {
            long sz = ftell(f);
            if (sz < 0 || (uint64_t)sz > (uint64_t)AI_FILE_SNAP_MAX) { fclose(f); return 0u; }
            flen = (uint32_t)sz;
            (void)fseek(f, 0, SEEK_SET);
        }
        if (flen > 0u) {
            copy = (uint8_t*)malloc((size_t)flen);
            if (!copy) { fclose(f); return 0u; }
            if (fread(copy, 1u, (size_t)flen, f) != (size_t)flen) { free(copy); fclose(f); return 0u; }
        }
        fclose(f);
    }
#endif

    const uint32_t id = ++ring->next_id;
    const uint32_t slot = (id - 1u) % AI_FILE_RING_CAP;
    free(ring->slots[slot].data);
    memset(&ring->slots[slot], 0, sizeof(FileSnap));
    ring->slots[slot].id        = id;
    ring->slots[slot].existed   = existed;
    ring->slots[slot].byte_len  = flen;
    ring->slots[slot].file_mode = fmode;
    ring->slots[slot].data      = copy;
    snprintf(ring->slots[slot].rel_path, sizeof(ring->slots[slot].rel_path), "%s", rel_path);
    snprintf(ring->slots[slot].label, sizeof(ring->slots[slot].label), "%s", (label && label[0]) ? label : "pre-edit");
#if !defined(_WIN32)
    pthread_mutex_unlock(&ring->mu);
#endif
    return id;
}

int32_t pal_ai_exec_workspace_tool_ex(
    MalphasFileSnapRing* ring,
    const char*          workspace_root,
    const char*          tool_json,
    uint32_t             writes_locked,
    char*                out_res_json,
    uint32_t             out_cap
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
#if !defined(_WIN32)
        int fd = open(abs_p, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"file_not_found\"}"); return 1; }
        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
            close(fd);
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"not_a_regular_file\"}");
            return 1;
        }
        const uint64_t total_sz = (st.st_size > 0) ? (uint64_t)st.st_size : 0ULL;
        const size_t max_read = (out_cap > 256u) ? (size_t)(out_cap / 2u - 64u) : 512u;
        const size_t cap_r = (max_read < AI_FILE_READ_MAX) ? max_read : AI_FILE_READ_MAX;
        char* buf = (char*)malloc(cap_r + 1u);
        if (!buf) { close(fd); snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"oom\"}"); return 1; }
        ssize_t n = read(fd, buf, cap_r);
        close(fd);
        if (n < 0) n = 0;
        buf[n] = '\0';
#else
        FILE* f = fopen(abs_p, "rb");
        if (!f) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"file_not_found\"}"); return 1; }
        (void)fseek(f, 0, SEEK_END);
        const uint64_t total_sz = (uint64_t)(ftell(f) > 0 ? ftell(f) : 0);
        (void)fseek(f, 0, SEEK_SET);
        const size_t cap_r = 2048u;
        char* buf = (char*)malloc(cap_r + 1u);
        if (!buf) { fclose(f); snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"oom\"}"); return 1; }
        size_t n = fread(buf, 1u, cap_r, f);
        fclose(f);
        buf[n] = '\0';
#endif
        const int trunc = ((uint64_t)n < total_sz) ? 1 : 0;
        uint32_t pos = 0u;
        char hdr[160];
        snprintf(hdr, sizeof(hdr), "{\"ok\":true,\"tool\":\"read_file\",\"total_bytes\":%llu,\"truncated\":%s,\"content\":\"",
                 (unsigned long long)total_sz, trunc ? "true" : "false");
        pos = pal_ai_json_append_str(out_res_json, out_cap, pos, hdr);
        pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, buf, (uint32_t)n);
        (void)pal_ai_json_append_str(out_res_json, out_cap, pos, "\"}");
        free(buf);
        return 1;
    }

    if (strcmp(tool, "write_file") == 0) {
        char rel[256], abs_p[1024];
        if (!pal_ai_json_find_str(tool_json, "path", rel, (uint32_t)sizeof(rel)) ||
            strcmp(rel, ".") == 0 ||
            !pal_ai_resolve_workspace_path(workspace_root, rel, abs_p, (uint32_t)sizeof(abs_p))) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"invalid_or_outside_workspace_path\"}");
            return 1;
        }
        char* content = (char*)malloc(AI_FILE_READ_MAX);
        if (!content) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"oom\"}"); return 1; }
        if (!pal_ai_json_find_str(tool_json, "content", content, AI_FILE_READ_MAX)) {
            free(content);
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"missing_or_too_large_content\"}");
            return 1;
        }
        const size_t len = strlen(content);
        if (writes_locked) {
            uint32_t pid = 0u;
            if (ring) {
#if !defined(_WIN32)
                pthread_mutex_lock(&ring->mu);
#endif
                free(ring->pending_data);
                ring->pending_data = (uint8_t*)malloc(len + 1u);
                if (ring->pending_data) {
                    memcpy(ring->pending_data, content, len + 1u);
                    ring->pending_len = (uint32_t)len;
                    ring->pending_id += 1u;
                    pid = ring->pending_id;
                    snprintf(ring->pending_rel, sizeof(ring->pending_rel), "%s", rel);
                }
#if !defined(_WIN32)
                pthread_mutex_unlock(&ring->mu);
#endif
            }
            char diff_buf[AI_DIFF_CAP];
            diff_buf[0] = '\0';
            int truncated = 0;
            (void)build_write_diff_preview(abs_p, rel, content, len, diff_buf, (uint32_t)sizeof(diff_buf), &truncated);
            free(content);
            char hdr[160];
            snprintf(hdr, sizeof(hdr), "{\"ok\":false,\"error\":\"writes_locked\",\"approval_required\":true,\"pending_id\":%u,\"path\":\"", pid);
            uint32_t pos = pal_ai_json_append_str(out_res_json, out_cap, 0u, hdr);
            pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, rel, (uint32_t)strlen(rel));
            snprintf(hdr, sizeof(hdr), "\",\"new_bytes\":%u,\"diff_truncated\":%s,\"diff\":\"", (unsigned)len, truncated ? "true" : "false");
            pos = pal_ai_json_append_str(out_res_json, out_cap, pos, hdr);
            pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, diff_buf, (uint32_t)strlen(diff_buf));
            (void)pal_ai_json_append_str(out_res_json, out_cap, pos, "\"}");
            return 1;
        }
        const uint32_t snap_id = ring_capture_before_write(ring, abs_p, rel, "pre-write");
        if (snap_id == 0u) {
            free(content);
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"snapshot_failed_or_file_too_large\"}");
            return 1;
        }
        const int32_t ok = atomic_write_bytes(abs_p, content, len, 0u);
        free(content);
        snprintf(out_res_json, (size_t)out_cap, "{\"ok\":%s,\"tool\":\"write_file\",\"bytes\":%u,\"snap_id\":%u}",
                 ok ? "true" : "false", (unsigned)len, snap_id);
        return 1;
    }

    if (strcmp(tool, "approve_write") == 0 || strcmp(tool, "reject_write") == 0) {
        if (!ring) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"no_file_ring\"}"); return 1; }
        if (strcmp(tool, "approve_write") == 0 && writes_locked) {
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"writes_locked\"}");
            return 1;
        }
        uint32_t req_pid = 0u;
        int has_pid = pal_ai_json_find_u32(tool_json, "pending_id", &req_pid);
#if !defined(_WIN32)
        pthread_mutex_lock(&ring->mu);
#endif
        if (!ring->pending_data || (has_pid && req_pid != ring->pending_id)) {
#if !defined(_WIN32)
            pthread_mutex_unlock(&ring->mu);
#endif
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"no_pending_write\"}");
            return 1;
        }
        uint32_t pid = ring->pending_id, plen = ring->pending_len;
        char rel[256], abs_p[1024];
        snprintf(rel, sizeof(rel), "%s", ring->pending_rel);
        uint8_t* staged = ring->pending_data;
        ring->pending_data = NULL;
        ring->pending_len = 0u;
        ring->pending_rel[0] = '\0';
#if !defined(_WIN32)
        pthread_mutex_unlock(&ring->mu);
#endif
        if (strcmp(tool, "reject_write") == 0) {
            free(staged);
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":true,\"tool\":\"reject_write\",\"pending_id\":%u}", pid);
            return 1;
        }
        if (!pal_ai_resolve_workspace_path(workspace_root, rel, abs_p, (uint32_t)sizeof(abs_p))) {
            free(staged);
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"invalid_path\"}");
            return 1;
        }
        const uint32_t snap_id = ring_capture_before_write(ring, abs_p, rel, "pre-approve");
        const int32_t ok = (snap_id != 0u) ? atomic_write_bytes(abs_p, staged, (size_t)plen, 0u) : 0;
        free(staged);
        snprintf(out_res_json, (size_t)out_cap, "{\"ok\":%s,\"tool\":\"approve_write\",\"pending_id\":%u,\"bytes\":%u,\"snap_id\":%u}",
                 ok ? "true" : "false", pid, plen, snap_id);
        return 1;
    }

    if (strcmp(tool, "file_history") == 0) {
        if (!ring) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":true,\"tool\":\"file_history\",\"snapshots\":[]}"); return 1; }
        char filter[256];
        int has_f = pal_ai_json_find_str(tool_json, "path", filter, (uint32_t)sizeof(filter)) && filter[0];
#if !defined(_WIN32)
        pthread_mutex_lock(&ring->mu);
#endif
        uint32_t pos = 0u, emitted = 0u;
        pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "{\"ok\":true,\"tool\":\"file_history\",\"snapshots\":[");
        const uint32_t tot = ring->next_id;
        const uint32_t lo = (tot > AI_FILE_RING_CAP) ? (tot - AI_FILE_RING_CAP + 1u) : 1u;
        for (uint32_t id = tot; tot > 0u && id >= lo && emitted < 20u; --id) {
            const FileSnap* s = &ring->slots[(id - 1u) % AI_FILE_RING_CAP];
            if (s->id != id) break;
            if (!has_f || strcmp(s->rel_path, filter) == 0) {
                if (emitted > 0u) pos = pal_ai_json_append_str(out_res_json, out_cap, pos, ",");
                char h[128];
                snprintf(h, sizeof(h), "{\"id\":%u,\"existed\":%u,\"bytes\":%u,\"path\":\"", s->id, s->existed, s->byte_len);
                pos = pal_ai_json_append_str(out_res_json, out_cap, pos, h);
                pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, s->rel_path, (uint32_t)strlen(s->rel_path));
                pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "\",\"label\":\"");
                pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, s->label, (uint32_t)strlen(s->label));
                pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "\"}");
                ++emitted;
            }
            if (id == lo) break;
        }
        (void)pal_ai_json_append_str(out_res_json, out_cap, pos, "]}");
#if !defined(_WIN32)
        pthread_mutex_unlock(&ring->mu);
#endif
        return 1;
    }

    if (strcmp(tool, "file_rollback") == 0) {
        if (writes_locked) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"writes_locked\"}"); return 1; }
        if (!ring) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"no_file_ring\"}"); return 1; }
        uint32_t req_id = 0u;
        int has_id = pal_ai_json_find_u32(tool_json, "snap_id", &req_id);
        char filter[256];
        int has_f = pal_ai_json_find_str(tool_json, "path", filter, (uint32_t)sizeof(filter)) && filter[0];

#if !defined(_WIN32)
        pthread_mutex_lock(&ring->mu);
#endif
        const FileSnap* tgt = NULL;
        if (has_id && req_id > 0u) {
            const FileSnap* c = &ring->slots[(req_id - 1u) % AI_FILE_RING_CAP];
            if (c->id == req_id) tgt = c;
        } else if (ring->next_id > 0u) {
            const uint32_t tot = ring->next_id;
            const uint32_t lo = (tot > AI_FILE_RING_CAP) ? (tot - AI_FILE_RING_CAP + 1u) : 1u;
            for (uint32_t id = tot; id >= lo; --id) {
                const FileSnap* c = &ring->slots[(id - 1u) % AI_FILE_RING_CAP];
                if (c->id == id && (!has_f || strcmp(c->rel_path, filter) == 0)) { tgt = c; break; }
                if (id == lo) break;
            }
        }
        if (!tgt) {
#if !defined(_WIN32)
            pthread_mutex_unlock(&ring->mu);
#endif
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"no_file_snapshot\"}");
            return 1;
        }
        char rel[256], abs_p[1024];
        snprintf(rel, sizeof(rel), "%s", tgt->rel_path);
        const uint32_t sid = tgt->id, existed = tgt->existed, blen = tgt->byte_len, fmode = tgt->file_mode;
        uint8_t* dup = NULL;
        if (existed && blen > 0u) {
            dup = (uint8_t*)malloc((size_t)blen);
            if (!dup) {
#if !defined(_WIN32)
                pthread_mutex_unlock(&ring->mu);
#endif
                snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"oom\"}");
                return 1;
            }
            memcpy(dup, tgt->data, (size_t)blen);
        }
#if !defined(_WIN32)
        pthread_mutex_unlock(&ring->mu);
#endif
        if (!pal_ai_resolve_workspace_path(workspace_root, rel, abs_p, (uint32_t)sizeof(abs_p))) {
            free(dup);
            snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"invalid_path\"}");
            return 1;
        }
        (void)ring_capture_before_write(ring, abs_p, rel, "pre-rollback");
        int32_t ok = existed ? atomic_write_bytes(abs_p, dup, (size_t)blen, fmode) : ((remove(abs_p) == 0) ? 1 : 0);
        free(dup);
        uint32_t pos = 0u;
        char hdr[144];
        snprintf(hdr, sizeof(hdr), "{\"ok\":%s,\"tool\":\"file_rollback\",\"snap_id\":%u,\"restored_existed\":%u,\"path\":\"",
                 ok ? "true" : "false", sid, existed);
        pos = pal_ai_json_append_str(out_res_json, out_cap, pos, hdr);
        pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, rel, (uint32_t)strlen(rel));
        (void)pal_ai_json_append_str(out_res_json, out_cap, pos, "\"}");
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
        if (!d) { snprintf(out_res_json, (size_t)out_cap, "{\"ok\":false,\"error\":\"dir_open_failed\"}"); return 1; }
        uint32_t pos = 0u;
        pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "{\"ok\":true,\"tool\":\"list_files\",\"entries\":[");
        struct dirent* de;
        int first = 1, count = 0;
        while ((de = readdir(d)) != NULL && count < 64) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0 || strcmp(de->d_name, ".git") == 0) continue;
            if (!first) pos = pal_ai_json_append_str(out_res_json, out_cap, pos, ",");
            pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "\"");
            pos = pal_ai_json_append_escaped(out_res_json, out_cap, pos, de->d_name, (uint32_t)strlen(de->d_name));
            pos = pal_ai_json_append_str(out_res_json, out_cap, pos, "\"");
            first = 0; ++count;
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

int32_t pal_ai_exec_workspace_tool(
    const char* workspace_root, const char* tool_json, char* out_res_json, uint32_t out_cap
) {
    return pal_ai_exec_workspace_tool_ex(NULL, workspace_root, tool_json, 1u, out_res_json, out_cap);
}

/* =========================================================================
 * On-Demand Viewport Crop + Box-Downsample PPM (Agent Spatial Vision)
 * ========================================================================= */
int32_t pal_ai_crop_downsample_ppm(
    const char* src_ppm, const char* dst_ppm,
    uint32_t crop_x, uint32_t crop_y, uint32_t crop_w, uint32_t crop_h,
    uint32_t max_w, uint32_t* out_w, uint32_t* out_h
) {
    if (!src_ppm || !dst_ppm) return 0;
    FILE* fi = fopen(src_ppm, "rb");
    if (!fi) return 0;
    unsigned sw = 0u, sh = 0u, maxv = 0u;
    if (fscanf(fi, "P6 %u %u %u", &sw, &sh, &maxv) != 3 || sw == 0u || sh == 0u || sw > 16384u || sh > 16384u || maxv != 255u) {
        fclose(fi); return 0;
    }
    (void)fgetc(fi); /* consume single whitespace byte after header */
    const size_t total = (size_t)sw * (size_t)sh * 3u;
    uint8_t* raw = (uint8_t*)malloc(total);
    if (!raw || fread(raw, 1u, total, fi) != total) {
        free(raw); fclose(fi); return 0;
    }
    fclose(fi);

    if (crop_x >= sw) crop_x = 0u;
    if (crop_y >= sh) crop_y = 0u;
    if (crop_w == 0u || crop_w > sw - crop_x) crop_w = sw - crop_x;
    if (crop_h == 0u || crop_h > sh - crop_y) crop_h = sh - crop_y;
    if (max_w < 64u) max_w = 640u;

    uint32_t dw = crop_w, dh = crop_h;
    if (dw > max_w) {
        dh = (uint32_t)(((uint64_t)crop_h * (uint64_t)max_w) / (uint64_t)crop_w);
        if (dh == 0u) dh = 1u;
        dw = max_w;
    }

    FILE* fo = fopen(dst_ppm, "wb");
    if (!fo) { free(raw); return 0; }
    fprintf(fo, "P6\n%u %u\n255\n", dw, dh);
    uint8_t* row = (uint8_t*)malloc((size_t)dw * 3u);
    if (row) {
        for (uint32_t y = 0u; y < dh; ++y) {
            const uint32_t sy0 = crop_y + (uint32_t)(((uint64_t)y * (uint64_t)crop_h) / (uint64_t)dh);
            const uint32_t sy1 = crop_y + (uint32_t)(((uint64_t)(y + 1u) * (uint64_t)crop_h) / (uint64_t)dh);
            const uint32_t y_end = (sy1 > sy0) ? sy1 : (sy0 + 1u);
            if (dw == crop_w) {
                (void)fwrite(raw + ((size_t)sy0 * (size_t)sw + crop_x) * 3u, 1u, (size_t)dw * 3u, fo);
                continue;
            }
            uint32_t sx0 = crop_x;
            for (uint32_t x = 0u; x < dw; ++x) {
                const uint32_t sx1 = crop_x + (uint32_t)(((uint64_t)(x + 1u) * (uint64_t)crop_w) / (uint64_t)dw);
                const uint32_t x_end = (sx1 > sx0) ? sx1 : (sx0 + 1u);
                uint32_t r = 0u, g = 0u, b = 0u, cnt = 0u;
                for (uint32_t sy = sy0; sy < y_end && sy < sh; ++sy) {
                    const uint8_t* sr = raw + ((size_t)sy * (size_t)sw) * 3u;
                    for (uint32_t sx = sx0; sx < x_end && sx < sw; ++sx) {
                        r += sr[sx * 3u + 0u]; g += sr[sx * 3u + 1u]; b += sr[sx * 3u + 2u];
                        ++cnt;
                    }
                }
                if (cnt == 0u) cnt = 1u;
                row[x * 3u + 0u] = (uint8_t)(r / cnt);
                row[x * 3u + 1u] = (uint8_t)(g / cnt);
                row[x * 3u + 2u] = (uint8_t)(b / cnt);
                sx0 = sx1;
            }
            (void)fwrite(row, 1u, (size_t)dw * 3u, fo);
        }
        free(row);
    }
    fclose(fo);
    free(raw);
    if (out_w) *out_w = dw;
    if (out_h) *out_h = dh;
    return 1;
}

int32_t pal_ai_has_unsafe_cfg_chars(const char* s) {
    if (!s) return 0;
    while (*s) { unsigned char c = (unsigned char)*s++; if (c < 32u || c == '"' || c == '\\') return 1; }
    return 0;
}

int32_t pal_ai_extract_tool_json(const char* text, char* out, uint32_t out_cap) {
    if (!text || !out || out_cap < 8u) return 0;
    const char* tag = strstr(text, "[[MALPHAS_TOOL:");
    if (!tag) return 0;
    const char* p = json_skip_ws(tag + strlen("[[MALPHAS_TOOL:"));
    if (*p != '{') return 0;
    const char* start = p;
    int depth = 0, in_str = 0;
    while (*p) {
        if (in_str) {
            if (*p == '\\' && p[1]) p += 2;
            else { if (*p == '"') in_str = 0; ++p; }
            continue;
        }
        if (*p == '"') in_str = 1;
        else if (*p == '{') ++depth;
        else if (*p == '}' && --depth == 0) {
            size_t len = (size_t)((p + 1) - start);
            if (len >= (size_t)out_cap) return 0;
            memcpy(out, start, len); out[len] = '\0';
            return 1;
        }
        ++p;
    }
    return 0;
}
