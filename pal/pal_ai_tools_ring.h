#ifndef MALPHAS_PAL_AI_TOOLS_RING_H
#define MALPHAS_PAL_AI_TOOLS_RING_H

/* Internal file snapshot ring, atomic write and write diff preview included only by pal/pal_ai_tools.c. */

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
            int64_t sz = ftell(f);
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

#endif /* MALPHAS_PAL_AI_TOOLS_RING_H */
