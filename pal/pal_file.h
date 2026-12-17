#ifndef MALPHAS_PAL_FILE_H
#define MALPHAS_PAL_FILE_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#if defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
#else
  #include <errno.h>
  #include <sys/stat.h>
  #include <unistd.h>
#endif

/* Publish only complete writes. Keep the temporary file beside the destination
 * so replacement never needs a cross-volume copy. */
static int32_t malphas_write_file(const char* path, const void* data, uint64_t size_bytes, uint32_t flags) {
    (void)flags;
    if (!path || !path[0] || (!data && size_bytes != 0u)) return -1;
    const uint8_t* src = (const uint8_t*)data;
    uint64_t off = 0u;
    int32_t rc = 0;
    char tmp[4096];
#if defined(_WIN32)
    HANDLE file = INVALID_HANDLE_VALUE;
    for (unsigned attempt = 0u; attempt < 16u; ++attempt) {
        const int n = snprintf(tmp, sizeof(tmp), "%s.%lu.%lu.%u.tmp", path,
                               GetCurrentProcessId(), GetCurrentThreadId(), attempt);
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
    if (!rc && !MoveFileExA(tmp, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) rc = -4;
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
    if (!rc && rename(tmp, path) != 0) rc = -4;
    if (rc) (void)unlink(tmp);
#endif
    return rc;
}

#endif
