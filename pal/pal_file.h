#ifndef MALPHAS_PAL_FILE_H
#define MALPHAS_PAL_FILE_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "malphas_abi.h"

#if defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
#else
  #include <dirent.h>
  #include <errno.h>
  #include <fcntl.h>
  #include <sys/stat.h>
  #include <unistd.h>
#endif

/* Publish only complete writes. Keep the temporary file beside the destination
 * so replacement never needs a cross-volume copy. */
static int32_t malphas_write_file(const char* path, const void* data, uint64_t size_bytes, uint32_t flags) {
    /* An empty path with no bytes probes support before a hot-reloaded core
     * asks an older host to publish without replacement. */
    if (path && !path[0] && size_bytes == 0u && flags == MALPHAS_WRITE_CREATE_ONLY)
        return MALPHAS_WRITE_CREATE_ONLY;
    const uint32_t exclusive = flags & MALPHAS_WRITE_CREATE_ONLY;
    if (!path || !path[0] || (!data && size_bytes != 0u)) return -1;
    if (strncmp(path, ".malphas/", 9u) == 0) {
#if defined(_WIN32)
        (void)CreateDirectoryA(".malphas", NULL);
#else
        (void)mkdir(".malphas", 0755);
#endif
    }
    const uint8_t* src = (const uint8_t*)data;
    uint64_t off = 0u;
    int32_t rc = 0;
    char tmp[4096];
#if defined(_WIN32)
    HANDLE file = INVALID_HANDLE_VALUE;
    for (unsigned attempt = 0u; attempt < 16u; ++attempt) {
        const int n = snprintf(tmp, sizeof(tmp), "%s.%u.%u.%u.tmp", path,
                               (uint32_t)GetCurrentProcessId(), (uint32_t)GetCurrentThreadId(), attempt);
        if (n < 0 || (size_t)n >= sizeof(tmp)) return -1;
        file = CreateFileA(tmp, GENERIC_WRITE, 0u, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        if (file != INVALID_HANDLE_VALUE) break;
        if (GetLastError() != ERROR_FILE_EXISTS) return -1;
    }
    if (file == INVALID_HANDLE_VALUE) return -1;
    while (off < size_bytes) {
        const DWORD chunk = (DWORD)((size_bytes - off > 65536u) ? 65536u : size_bytes - off);
        DWORD written = 0u;
        if (!WriteFile(file, src + off, chunk, &written, NULL) || !written) { rc = -2; break; }
        off += written;
    }
    if (!rc && !FlushFileBuffers(file)) rc = -3;
    if (!CloseHandle(file)) rc = -3;
    const DWORD mode = MOVEFILE_WRITE_THROUGH | (exclusive ? 0u : MOVEFILE_REPLACE_EXISTING);
    if (!rc && !MoveFileExA(tmp, path, mode)) {
        const DWORD err = GetLastError();
        rc = exclusive && (err == ERROR_FILE_EXISTS || err == ERROR_ALREADY_EXISTS) ? MALPHAS_FILE_ERR_EXISTS : -4;
    }
    if (rc) (void)DeleteFileA(tmp);
#else
    const int n = snprintf(tmp, sizeof(tmp), "%s.XXXXXX", path);
    if (n < 0 || (size_t)n >= sizeof(tmp)) return -1;
    struct stat previous;
    const int exists = lstat(path, &previous) == 0;
    if (exists ? (!S_ISREG(previous.st_mode) || access(path, W_OK) != 0) : errno != ENOENT) return -1;

    const int fd = mkstemp(tmp);
    if (fd < 0) return -1;
    while (off < size_bytes) {
        const size_t chunk = (size_bytes - off > 65536u) ? 65536u : (size_t)(size_bytes - off);
        const ssize_t written = write(fd, src + off, chunk);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) { rc = -2; break; }
        off += (uint64_t)written;
    }
    if (!rc && exists && fchmod(fd, previous.st_mode & 0777u) != 0) rc = -3;
    if (!rc && fsync(fd) != 0) rc = -3;
    if (close(fd) != 0) rc = -3;
    /* Test and publish atomically. A concurrent creator must keep their file. */
    if (!rc && exclusive) {
        if (link(tmp, path) != 0) rc = errno == EEXIST ? MALPHAS_FILE_ERR_EXISTS : -4;
    } else if (!rc && rename(tmp, path) != 0) rc = -4;
    if (exclusive || rc) (void)unlink(tmp);
#endif
    return rc;
}

/* The path rules of malphas_abi.h. */
static inline int malphas_file_name_ok(const char* name, size_t len) {
    if (len == 0u || name[len - 1u] == '.' || name[len - 1u] == ' ') return 0;
    size_t dot = 0u;
    while (dot < len && name[dot] != '.') ++dot;
    /* An NTFS short name such as GIT~1 can open a file that has another name. */
    size_t tail = dot;
    while (tail > 0u && name[tail - 1u] >= '0' && name[tail - 1u] <= '9') --tail;
    if (dot <= 8u && len - dot <= 4u && tail < dot && tail > 0u && name[tail - 1u] == '~') return 0;
    /* Windows ignores the spaces before the dot of a device name. */
    size_t stem = dot;
    while (stem > 0u && name[stem - 1u] == ' ') --stem;
    char low[9] = { 0 };
    for (size_t i = 0u; i < 8u && i < (dot ? stem : len); ++i) low[i] = (char)(name[i] | 32);
    static const char* const reserved[] = { ".git", "con", "prn", "aux", "nul", "conin$", "conout$" };
    for (size_t i = 0u; i < sizeof(reserved) / sizeof(reserved[0]); ++i)
        if (strcmp(low, reserved[i]) == 0) return 0;
    return stem != 4u || low[3] < '1' || low[3] > '9' || (memcmp(low, "com", 3u) && memcmp(low, "lpt", 3u));
}

static inline int malphas_file_path_ok(const char* path) {
    const char* part = path;
    for (const char* c = path; c - path <= 255; ++c) {
        if (*c == '/' || !*c) {
            if (!malphas_file_name_ok(part, (size_t)(c - part))) return 0;
            if (!*c) return 1;
            part = c + 1;
        } else if ((uint8_t)*c < 32u || *c == 127 || strchr("\\:*?\"<>|", *c)) return 0;
    }
    return 0;
}

/* Keeps the first `max` entries of a folder in byte order. `count` files came before this one. */
static inline void malphas_file_insert(
    MalphasFileEntry* out, uint32_t max, uint32_t count, const char* name, uint64_t size_bytes, uint64_t mtime_ns
) {
    const uint32_t used = count < max ? count : max;
    uint32_t at = used;
    while (at > 0u && strcmp(name, out[at - 1u].name) < 0) --at;
    if (at == max) return;
    memmove(out + at + 1u, out + at, (size_t)((used < max ? used : max - 1u) - at) * sizeof(*out));
    out[at] = (MalphasFileEntry){ .size_bytes = size_bytes, .mtime_ns = mtime_ns };
    memcpy(out[at].name, name, strlen(name));
}

#if defined(_WIN32)
static inline int32_t malphas_file_error(void) {
    switch (GetLastError()) {
        case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: return MALPHAS_FILE_ERR_MISSING;
        case ERROR_FILE_EXISTS: case ERROR_ALREADY_EXISTS:    return MALPHAS_FILE_ERR_EXISTS;
        default:                                              return MALPHAS_FILE_ERR_IO;
    }
}

/* Joins the path, and refuses a reparse point in it and a last component that is a folder when `folder` is 0 or no folder
 * when it is 1. */
static inline int32_t malphas_file_resolve(char full[MAX_PATH], const char* root, const char* path, int folder) {
    if (!malphas_file_path_ok(path)) return MALPHAS_FILE_ERR_PATH;
    const int n = snprintf(full, MAX_PATH, "%s/%s", root, path);
    if (n < 0 || n >= MAX_PATH) return MALPHAS_FILE_ERR_PATH;
    for (char* end = full + strlen(root); end; ) {
        end = strchr(end + 1, '/');
        if (end) *end = '\0';
        const DWORD attr = GetFileAttributesA(full);
        if (attr == INVALID_FILE_ATTRIBUTES) return malphas_file_error();
        if (attr & FILE_ATTRIBUTE_REPARSE_POINT || !(attr & FILE_ATTRIBUTE_DIRECTORY) != !(end || folder)) return MALPHAS_FILE_ERR_PATH;
        if (end) *end = '/';
    }
    return 0;
}

static inline int32_t malphas_remove_file(const char* root, const char* path) {
    char full[MAX_PATH];
    const int32_t rc = malphas_file_resolve(full, root, path, 0);
    return rc ? rc : DeleteFileA(full) ? 0 : malphas_file_error();
}

static inline int32_t malphas_rename_file(const char* root, const char* from, const char* to, uint32_t flags) {
    if (!malphas_file_path_ok(from) || !malphas_file_path_ok(to)) return MALPHAS_FILE_ERR_PATH;
    char source[MAX_PATH], target[MAX_PATH];
    int32_t rc = malphas_file_resolve(source, root, from, 0);
    if (rc) return rc;
    rc = malphas_file_resolve(target, root, to, 0);
    if (rc == 0 && !(flags & MALPHAS_RENAME_REPLACE)) return MALPHAS_FILE_ERR_EXISTS;
    if (rc && rc != MALPHAS_FILE_ERR_MISSING) return rc;
    return MoveFileExA(source, target, flags & MALPHAS_RENAME_REPLACE ? MOVEFILE_REPLACE_EXISTING : 0u) ? 0 : malphas_file_error();
}

static inline int32_t malphas_list_files(const char* root, const char* folder, MalphasFileEntry* out_entries, uint32_t max_entries) {
    char full[MAX_PATH], pattern[MAX_PATH + 2];
    const int32_t rc = folder[0] ? malphas_file_resolve(full, root, folder, 1) : 0;
    if (rc) return rc;
    if (snprintf(pattern, sizeof(pattern), "%s/*", folder[0] ? full : root) >= MAX_PATH) return MALPHAS_FILE_ERR_PATH;
    WIN32_FIND_DATAA found;
    const HANDLE dir = FindFirstFileA(pattern, &found);
    if (dir == INVALID_HANDLE_VALUE) return malphas_file_error();
    uint32_t count = 0u;
    do {
        const size_t len = strlen(found.cFileName);
        if (found.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) || len > 63u || !malphas_file_path_ok(found.cFileName)) continue;
        const uint64_t ticks = (uint64_t)found.ftLastWriteTime.dwHighDateTime << 32u | found.ftLastWriteTime.dwLowDateTime;
        malphas_file_insert(out_entries, max_entries, count++, found.cFileName, (uint64_t)found.nFileSizeHigh << 32u | found.nFileSizeLow,
                            (ticks - 116444736000000000ULL) * 100u); /* 100 ns since 1601 */
    } while (FindNextFileA(dir, &found));
    const int complete = GetLastError() == ERROR_NO_MORE_FILES;
    FindClose(dir);
    return complete ? (int32_t)count : MALPHAS_FILE_ERR_IO;
}
#else
static inline int32_t malphas_file_error(void) {
    if (errno == ENOENT) return MALPHAS_FILE_ERR_MISSING;
    if (errno == EEXIST) return MALPHAS_FILE_ERR_EXISTS;
    return errno == ELOOP || errno == ENOTDIR ? MALPHAS_FILE_ERR_PATH : MALPHAS_FILE_ERR_IO;
}

/* Opens the folder that holds the last component of a valid path, or returns -1. */
static inline int malphas_file_parent(const char* root, const char* path, const char** leaf) {
    int dir = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    for (const char* end; dir >= 0 && (end = strchr(path, '/')) != NULL; path = end + 1) {
        char part[256] = { 0 };
        memcpy(part, path, (size_t)(end - path));
        const int next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), error = errno;
        close(dir);
        errno = error;
        dir = next;
    }
    *leaf = path;
    return dir;
}

static inline int32_t malphas_file_stat(int dir, const char* name, struct stat* st) {
    if (fstatat(dir, name, st, AT_SYMLINK_NOFOLLOW) != 0) return malphas_file_error();
    return S_ISREG(st->st_mode) ? 0 : MALPHAS_FILE_ERR_PATH;
}

static inline int32_t malphas_remove_file(const char* root, const char* path) {
    if (!malphas_file_path_ok(path)) return MALPHAS_FILE_ERR_PATH;
    struct stat st;
    const char* name;
    const int dir = malphas_file_parent(root, path, &name);
    if (dir < 0) return malphas_file_error();
    int32_t rc = malphas_file_stat(dir, name, &st);
    if (!rc && unlinkat(dir, name, 0) != 0) rc = malphas_file_error();
    close(dir);
    return rc;
}

/* Fails with EEXIST if the target exists. */
static inline int malphas_rename_new(int from_dir, const char* from, int to_dir, const char* to) {
#if defined(__linux__) && !defined(__ANDROID__)
    if (renameat2(from_dir, from, to_dir, to, RENAME_NOREPLACE) == 0) return 0;
    if (errno != EINVAL && errno != ENOSYS) return -1;
#elif defined(__APPLE__)
    if (renameatx_np(from_dir, from, to_dir, to, RENAME_EXCL) == 0) return 0;
    if (errno != ENOTSUP) return -1;
#endif
    return linkat(from_dir, from, to_dir, to, 0) == 0 ? unlinkat(from_dir, from, 0) : -1;
}

static inline int32_t malphas_rename_file(const char* root, const char* from, const char* to, uint32_t flags) {
    if (!malphas_file_path_ok(from) || !malphas_file_path_ok(to)) return MALPHAS_FILE_ERR_PATH;
    struct stat st;
    int32_t rc = 0;
    const char *source, *target;
    const int from_dir = malphas_file_parent(root, from, &source);
    if (from_dir < 0) return malphas_file_error();
    const int to_dir = malphas_file_parent(root, to, &target);
    if (to_dir < 0) rc = malphas_file_error();
    if (!rc) rc = malphas_file_stat(from_dir, source, &st);
    if (!rc && malphas_file_stat(to_dir, target, &st) == MALPHAS_FILE_ERR_PATH) rc = MALPHAS_FILE_ERR_PATH;
    if (!rc && (flags & MALPHAS_RENAME_REPLACE ? renameat(from_dir, source, to_dir, target)
                                               : malphas_rename_new(from_dir, source, to_dir, target)) != 0) rc = malphas_file_error();
    if (to_dir >= 0) close(to_dir);
    close(from_dir);
    return rc;
}

static inline int32_t malphas_list_files(const char* root, const char* folder, MalphasFileEntry* out_entries, uint32_t max_entries) {
    if (folder[0] && !malphas_file_path_ok(folder)) return MALPHAS_FILE_ERR_PATH;
    const char* name;
    const int parent = malphas_file_parent(root, folder, &name);
    if (parent < 0) return malphas_file_error();
    const int fd = openat(parent, name[0] ? name : ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int32_t rc = fd < 0 ? malphas_file_error() : 0;
    close(parent);
    DIR* dir = rc ? NULL : fdopendir(fd);
    if (!dir) {
        if (fd >= 0) close(fd);
        return rc ? rc : MALPHAS_FILE_ERR_IO;
    }
    uint32_t count = 0u;
    struct stat st;
    errno = 0;
    for (const struct dirent* it; (it = readdir(dir)) != NULL; errno = 0) {
        if (strlen(it->d_name) > 63u || !malphas_file_path_ok(it->d_name) || malphas_file_stat(fd, it->d_name, &st) != 0) continue;
#if defined(__APPLE__)
        const struct timespec at = st.st_mtimespec;
#else
        const struct timespec at = st.st_mtim;
#endif
        malphas_file_insert(out_entries, max_entries, count++, it->d_name, (uint64_t)st.st_size,
                            (uint64_t)at.tv_sec * 1000000000u + (uint64_t)at.tv_nsec);
    }
    rc = errno ? MALPHAS_FILE_ERR_IO : (int32_t)count;
    closedir(dir);
    return rc;
}
#endif

/* Creates the folder for saved games: `chosen`, or `saves` in the project. Returns its absolute path in `out`, or NULL when
 * nothing can be written there. */
static inline const char* malphas_save_root(const char* chosen, const char* project, char out[241]) {
    char path[4096];
    if (!(chosen && chosen[0]) && !project) return NULL;
    const int n = chosen && chosen[0] ? snprintf(path, sizeof(path), "%s", chosen) : snprintf(path, sizeof(path), "%s/saves", project);
    if (n < 0 || (size_t)n >= sizeof(path)) return NULL;
#if defined(_WIN32)
    (void)CreateDirectoryA(path, NULL);
    const DWORD size = GetFullPathNameA(path, 241u, out, NULL);
    if (size == 0u || size > 240u) return NULL;
    (void)snprintf(path, sizeof(path), "%s/.%u.tmp", out, (uint32_t)GetCurrentProcessId());
    const HANDLE probe = CreateFileA(path, GENERIC_WRITE, 0u, NULL, CREATE_ALWAYS, FILE_FLAG_DELETE_ON_CLOSE, NULL);
    return probe != INVALID_HANDLE_VALUE && CloseHandle(probe) ? out : NULL;
#else
    (void)mkdir(path, 0755);
    char* const full = realpath(path, NULL);
    struct stat st;
    const int usable = full && strlen(full) <= 240u && stat(full, &st) == 0 && S_ISDIR(st.st_mode) && access(full, W_OK | X_OK) == 0;
    if (usable) memcpy(out, full, strlen(full) + 1u);
    free(full);
    return usable ? out : NULL;
#endif
}

#endif
