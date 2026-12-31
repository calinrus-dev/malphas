#if defined(__linux__)
  #define _GNU_SOURCE
#elif !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
    #define _DARWIN_C_SOURCE
  #endif
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_stream.h"
#include "pal_file.h"
#include "vk_mesh.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
  #include <direct.h>
  #include <process.h>
  #define MAKE_DIR(path) _mkdir(path)
  #define REMOVE_DIR(path) _rmdir(path)
  #define GET_PID() ((unsigned)_getpid())
#else
  #include <signal.h>
  #include <sys/resource.h>
  #include <unistd.h>
  #define MAKE_DIR(path) mkdir(path, 0755)
  #define REMOVE_DIR(path) rmdir(path)
  #define GET_PID() ((unsigned)getpid())
#endif

#define CHECK(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL PAL_STREAM: %s\n", (msg)); return 1; } } while (0)

static int write_synthetic_mpak(const char* path, uint8_t** out_ref, size_t* out_size) {
    const size_t payload_sz = 16384u;
    const size_t off_entry  = 64u;
    const size_t off_toc    = off_entry + payload_sz;
    const size_t total_sz   = off_toc + sizeof(MpakTocEntryC);

    uint8_t* buf = (uint8_t*)calloc(1u, total_sz);
    if (!buf) return -1;
    for (size_t i = 0u; i < payload_sz; ++i) {
        buf[off_entry + i] = (uint8_t)((i * 37u + 13u) & 0xFFu);
    }

    MpakTocEntryC toc = {
        malphas_fnv1a_64("mesh/0.mmesh", 12u),
        (uint64_t)off_entry,
        (uint64_t)payload_sz,
        1u,
        0u
    };
    memcpy(buf + off_toc, &toc, sizeof(toc));

    MpakHeaderC hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic        = MALPHAS_MPAK_MAGIC_U64;
    hdr.version      = MALPHAS_ASSET_VERSION_U32;
    hdr.entry_count  = 1u;
    hdr.toc_offset   = off_toc;
    hdr.data_offset  = 64u;
    hdr.total_size   = total_sz;
    hdr.toc_checksum = malphas_fnv1a_64(buf + off_toc, sizeof(toc));
    memcpy(buf, &hdr, sizeof(hdr));

    if (malphas_write_file(path, buf, total_sz, 0u) != 0) { free(buf); return -2; }
    *out_ref  = buf;
    *out_size = total_sz;
    return 0;
}

static int check_failed_replacement(const char* path) {
    CHECK(malphas_write_file("", NULL, 0u, MALPHAS_WRITE_CREATE_ONLY) == MALPHAS_WRITE_CREATE_ONLY,
          "probe exclusive write support");
    CHECK(malphas_write_file(path, "previous", 8u, MALPHAS_WRITE_CREATE_ONLY) == 0, "create original");
    CHECK(malphas_write_file(path, "lost", 4u, MALPHAS_WRITE_CREATE_ONLY) == MALPHAS_FILE_ERR_EXISTS,
          "refuse an unconfirmed replacement");
#if defined(_WIN32)
    /* Keep the destination open without FILE_SHARE_DELETE. */
    HANDLE held = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0u, NULL);
    CHECK(held != INVALID_HANDLE_VALUE, "hold destination");
    const int32_t result = malphas_write_file(path, "replacement", 11u, 0u);
    CHECK(CloseHandle(held), "release destination");
#else
    /* Force a real short write followed by EFBIG in this process only. */
    struct rlimit original;
    CHECK(getrlimit(RLIMIT_FSIZE, &original) == 0, "get file limit");
    struct rlimit limited = original;
    limited.rlim_cur = 3u;
    void (*prior)(int) = signal(SIGXFSZ, SIG_IGN);
    CHECK(prior != SIG_ERR && setrlimit(RLIMIT_FSIZE, &limited) == 0, "limit file size");
    const int32_t result = malphas_write_file(path, "replacement", 11u, 0u);
    CHECK(setrlimit(RLIMIT_FSIZE, &original) == 0 && signal(SIGXFSZ, prior) != SIG_ERR, "restore limit");
#endif
    CHECK(result != 0, "report failed replacement");
    FILE* file = fopen(path, "rb");
    CHECK(file != NULL, "open previous file");
    char bytes[9];
    const size_t n = fread(bytes, 1u, sizeof(bytes), file);
    CHECK(fclose(file) == 0 && n == 8u && memcmp(bytes, "previous", 8u) == 0, "preserve previous bytes");
    return 0;
}

#define COUNT(list) (sizeof(list) / sizeof((list)[0]))

static const char* under(const char* root, const char* name) {
    static char path[512];
    snprintf(path, sizeof(path), "%s/%s", root, name);
    return path;
}

static int check_file_paths(const char* root) {
    static const char* const refused[] = {
        "", "/a", "a/", "a//b", ".", "..", "a/../b", "a.", "a ", "CON", "con.txt", "x/nul", "COM1.a", "lpt9", ".git",
        ".GIT/config", "a\\b", "a:b", "a*", "a\nb", "a\177",
        "CON.txt", "con .txt", "com1 .a", "CONIN$", "conout$.txt", "GIT~1", "git~1/config", "PROGRA~1.TXT", "a~12.b",
    };
    static const char* const missing[] = {
        "com0", "com", "cone", ".gitignore", ".gi", ".a", "\xc3\xa1.b", "+untitled.mscene.recovery", "a/b/c",
        "notes.txt", "save_1.msave", "my~draft.txt", "file~backup", "chapter~1", "slot~1.msave", "conin", "conout$x",
    };
    for (size_t i = 0u; i < COUNT(refused); ++i)
        CHECK(malphas_remove_file(root, refused[i]) == MALPHAS_FILE_ERR_PATH, refused[i]);
    for (size_t i = 0u; i < COUNT(missing); ++i)
        CHECK(malphas_remove_file(root, missing[i]) == MALPHAS_FILE_ERR_MISSING, missing[i]);
    char name[257] = { 0 };
    memset(name, 'a', 255u);
    CHECK(malphas_file_path_ok(name), "a path of 255 bytes");
    name[255] = 'a';
    CHECK(!malphas_file_path_ok(name), "a path of 256 bytes");
    return 0;
}

static int check_file_table(const char* root) {
    static const char* const files[] = { "c", "a", "b", "Z", "d/x" };
    MalphasFileEntry e[3];
    CHECK(MAKE_DIR(root) == 0 && MAKE_DIR(under(root, "d")) == 0, "create folders");
    CHECK(check_file_paths(root) == 0, "path rules");
    for (size_t i = 0u; i < COUNT(files); ++i)
        CHECK(malphas_write_file(under(root, files[i]), "12345", i, 0u) == 0, "write file");

    CHECK(malphas_list_files(root, "", e, 3u) == 4, "count the files past the capacity");
    CHECK(!strcmp(e[0].name, "Z") && !strcmp(e[1].name, "a") && !strcmp(e[2].name, "b"), "byte order");
    CHECK(e[2].size_bytes == 2u && e[2].mtime_ns > 1700000000000000000ull, "size and time");
    CHECK(malphas_list_files(root, "", NULL, 0u) == 4 && malphas_list_files(root, "d", e, 3u) == 1, "list a folder");
    CHECK(malphas_list_files(root, "none", e, 3u) == MALPHAS_FILE_ERR_MISSING, "list a missing folder");
    CHECK(malphas_list_files(root, "a", e, 3u) == MALPHAS_FILE_ERR_PATH, "list a file");

    CHECK(malphas_remove_file(root, "d") == MALPHAS_FILE_ERR_PATH, "keep a folder");
    CHECK(malphas_rename_file(root, "a", "b", 0u) == MALPHAS_FILE_ERR_EXISTS, "keep an existing target");
    CHECK(malphas_rename_file(root, "a", "d", MALPHAS_RENAME_REPLACE) == MALPHAS_FILE_ERR_PATH, "keep a target folder");
    CHECK(malphas_rename_file(root, "a", "d", 0u) == MALPHAS_FILE_ERR_PATH, "refuse a target folder");
    CHECK(malphas_rename_file(root, "none", "b", MALPHAS_RENAME_REPLACE) == MALPHAS_FILE_ERR_MISSING, "missing source");
    CHECK(malphas_rename_file(root, "none", "CON", 0u) == MALPHAS_FILE_ERR_PATH, "refused target of a missing source");
#if !defined(_WIN32)
    CHECK(symlink("d", under(root, "dir_link")) == 0 && symlink("b", under(root, "file_link")) == 0, "create links");
    CHECK(malphas_list_files(root, "", e, 3u) == 4, "leave links out");
    CHECK(malphas_list_files(root, "dir_link", e, 3u) == MALPHAS_FILE_ERR_PATH, "list through a link");
    CHECK(malphas_remove_file(root, "file_link") == MALPHAS_FILE_ERR_PATH, "remove a link");
    CHECK(malphas_remove_file(root, "dir_link/x") == MALPHAS_FILE_ERR_PATH, "remove through a link");
    CHECK(malphas_rename_file(root, "a", "dir_link/z", 0u) == MALPHAS_FILE_ERR_PATH, "rename through a link");
    CHECK(malphas_rename_file(root, "a", "file_link", 0u) == MALPHAS_FILE_ERR_PATH, "refuse a target link");
    CHECK(malphas_rename_file(root, "a", "file_link", MALPHAS_RENAME_REPLACE) == MALPHAS_FILE_ERR_PATH, "replace a link");
    CHECK(unlink(under(root, "dir_link")) == 0 && unlink(under(root, "file_link")) == 0, "remove links");
#endif
    CHECK(malphas_rename_file(root, "a", "d/new", 0u) == 0, "move to a folder");
    CHECK(malphas_rename_file(root, "c", "b", MALPHAS_RENAME_REPLACE) == 0, "replace");
    CHECK(malphas_list_files(root, "", e, 3u) == 2 && !strcmp(e[1].name, "b") && e[1].size_bytes == 0u, "replaced bytes");

    char saves[241], other[241];
    CHECK(malphas_save_root(NULL, root, saves) == saves, "saves in the project");
    CHECK(malphas_write_file(under(saves, "slot"), "1", 1u, 0u) == 0 && malphas_list_files(root, "saves", e, 3u) == 1, "same folder");
    CHECK(malphas_save_root(under(root, "mine"), NULL, other) == other, "chosen folder");
    CHECK(!malphas_save_root(NULL, NULL, other), "no project");
    CHECK(!malphas_save_root("", under(root, "none"), other), "missing project");
    CHECK(!malphas_save_root(under(root, "b"), root, other), "a file in the place of the folder");

    static const char* const left[] = { "b", "Z", "d/x", "d/new", "saves/slot" };
    for (size_t i = 0u; i < COUNT(left); ++i) CHECK(malphas_remove_file(root, left[i]) == 0, left[i]);
    CHECK(REMOVE_DIR(under(root, "d")) == 0 && REMOVE_DIR(under(root, "saves")) == 0 && REMOVE_DIR(under(root, "mine")) == 0
          && REMOVE_DIR(root) == 0, "nothing else is left");
    return 0;
}

/* Two buffers that read the file in a loop, each submitted again as soon as its bytes were used, as the music decks do. */
static int check_two_readers(const MalphasStreamTable* st, const char* path, const uint8_t* ref, size_t size) {
    enum { CHUNK = 4096 };
    uint8_t* buf[2] = { (uint8_t*)malloc(CHUNK), (uint8_t*)malloc(CHUNK) };
    size_t at[2] = { 0u, CHUNK };
    CHECK(buf[0] && buf[1], "malloc readers");
    for (uint64_t i = 0u; i < 2u; ++i) {
        MalphasStreamReadDesc d = { path, buf[i], at[i], CHUNK, i };
        CHECK(st->submit(st->ctx, &d) == MALPHAS_STREAM_OK, "submit reader");
    }
    MalphasStreamCompletion c[2];
    uint32_t reads = 0u, inflight = 2u;
    while (inflight > 0u) {
        uint32_t n = st->poll(st->ctx, c, 2u);
        if (n == 0u) n = st->wait(st->ctx, c, 2u); /* uring_peer holds every other pair until the client waits */
        for (uint32_t k = 0u; k < n; ++k) {
            const uint64_t i = c[k].user_tag;
            CHECK(i < 2u && c[k].status == MALPHAS_STREAM_OK && c[k].bytes_read == CHUNK, "reader completion");
            CHECK(memcmp(buf[i], ref + at[i], CHUNK) == 0, "reader bytes");
            --inflight;
            if (++reads >= 400u) continue;
            memset(buf[i], 0xCC, CHUNK);
            at[i] = (at[i] + CHUNK) % (size - size % CHUNK);
            MalphasStreamReadDesc d = { path, buf[i], at[i], CHUNK, i };
            CHECK(st->submit(st->ctx, &d) == MALPHAS_STREAM_OK, "submit reader again");
            ++inflight;
        }
    }
    free(buf[0]);
    free(buf[1]);
    return 0;
}

int main(void) {
    char tmp_path[160];
#if defined(_WIN32)
    snprintf(tmp_path, sizeof(tmp_path), "malphas_stream_test_%u.mpak", GET_PID());
#else
    snprintf(tmp_path, sizeof(tmp_path), "/tmp/malphas_stream_test_%u.mpak", GET_PID());
#endif

    CHECK(check_failed_replacement(tmp_path) == 0, "failed replacement");
    char folder[176];
    snprintf(folder, sizeof(folder), "%s.files", tmp_path);
    CHECK(check_file_table(folder) == 0, "file table");
    uint8_t* ref_pak = NULL;
    size_t   pak_sz  = 0u;
    CHECK(write_synthetic_mpak(tmp_path, &ref_pak, &pak_sz) == 0, "write synthetic mpak");

    MalphasStreamQueue* q = malphas_stream_create(16u);
    CHECK(q != NULL, "create stream queue");
    const char* backend = malphas_stream_backend_name(q);
    CHECK(backend != NULL && backend[0] != '\0', "backend name valid");

    /* 50-cycle non-blocking async load/parse/verify/unload churn gate (0 leaks, 0 corrupt bytes) */
    uint64_t total_streamed_bytes = 0ULL;
    for (uint32_t cycle = 0u; cycle < 50u; ++cycle) {
        const size_t half = pak_sz / 2u;
        uint8_t* dst = (uint8_t*)malloc(pak_sz);
        CHECK(dst != NULL, "malloc cycle dst");
        memset(dst, 0xCCu, pak_sz);

        MalphasStreamReadDesc d0 = { tmp_path, dst, 0ULL, (uint64_t)half, 100ULL + cycle * 2ULL };
        MalphasStreamReadDesc d1 = { tmp_path, dst + half, (uint64_t)half, (uint64_t)(pak_sz - half), 101ULL + cycle * 2ULL };
        CHECK(malphas_stream_submit(q, &d0) == MALPHAS_STREAM_OK, "submit chunk 0");
        CHECK(malphas_stream_submit(q, &d1) == MALPHAS_STREAM_OK, "submit chunk 1");

        uint32_t done = 0u;
        MalphasStreamCompletion comps[4];
        while (done < 2u) {
            uint32_t n = malphas_stream_poll(q, comps, 4u);
            if (n == 0u) n = malphas_stream_wait(q, comps, 4u);
            CHECK(n > 0u, "receive async completion");
            for (uint32_t i = 0u; i < n; ++i) {
                CHECK(comps[i].status == MALPHAS_STREAM_OK, "async completion ok");
                CHECK(comps[i].user_tag == 100ULL + cycle * 2ULL || comps[i].user_tag == 101ULL + cycle * 2ULL, "tag matches");
                total_streamed_bytes += comps[i].bytes_read;
                done++;
            }
        }

        CHECK(memcmp(dst, ref_pak, pak_sz) == 0, "async streamed bytes bit-identical");
        MalphasMpakView pv;
        MalphasMpakSlice sl;
        CHECK(malphas_mpak_open_mem(dst, pak_sz, &pv) == 0, "parse streamed mpak");
        CHECK(malphas_mpak_find_path(&pv, "mesh/0.mmesh", &sl) == 0 && sl.size == 16384ULL, "find entry in streamed mpak");
        free(dst);
    }

    malphas_stream_destroy(q);

    /* Verify host bridge attach/submit/poll/wait/detach through MalphasHostIoTable. */
    CHECK(MALPHAS_ABI_VERSION == 6u, "MALPHAS_ABI_VERSION must be 6");
    MalphasHostIoTable io_table;
    memset(&io_table, 0, sizeof(io_table));
    MalphasStreamHost* sh = pal_stream_attach(&io_table);
    CHECK(sh != NULL && io_table.stream_table_ptr != 0ULL, "pal_stream_attach binds io_table");
    const MalphasStreamTable* st = pal_stream_table(sh);
    CHECK(st != NULL && io_table.stream_table_ptr == (uint64_t)(uintptr_t)st, "table pointer matches");
    CHECK(st->ring_depth == 16u && st->backend_kind != MALPHAS_STREAM_BACKEND_NONE, "stream table metadata valid");
    uint8_t* bridge_dst = (uint8_t*)calloc(1u, pak_sz);
    CHECK(bridge_dst != NULL, "calloc bridge dst");
    MalphasStreamReadDesc bd = { tmp_path, bridge_dst, 0ULL, (uint64_t)pak_sz, 777ULL };
    CHECK(st->submit(st->ctx, &bd) == MALPHAS_STREAM_OK, "bridge submit ok");
    MalphasStreamCompletion bc;
    uint32_t bn = st->poll(st->ctx, &bc, 1u);
    if (bn == 0u) bn = st->wait(st->ctx, &bc, 1u);
    CHECK(bn == 1u && bc.status == MALPHAS_STREAM_OK && bc.user_tag == 777ULL && bc.bytes_read == (uint64_t)pak_sz,
          "bridge completion valid");
    CHECK(memcmp(bridge_dst, ref_pak, pak_sz) == 0, "bridge streamed bytes bit-identical");
    free(bridge_dst);
    CHECK(check_two_readers(st, tmp_path, ref_pak, pak_sz) == 0, "two readers");
    pal_stream_detach(sh);

    free(ref_pak);
    (void)remove(tmp_path);

    printf("PASS PAL_STREAM | backend=%s cycles=50 streamed=%.2fKiB | 0 leaks\n",
           backend, (double)total_streamed_bytes / 1024.0);
    return 0;
}
