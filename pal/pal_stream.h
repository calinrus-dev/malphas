#ifndef MALPHAS_PAL_STREAM_H
#define MALPHAS_PAL_STREAM_H

/*
 * Cross-platform non-blocking asynchronous .mpak / asset chunk streaming PAL.
 * - Linux: native io_uring direct syscall ring (zero liburing dependency) with
 *   automatic fallback to a POSIX pread() background worker ring if seccomp blocks io_uring.
 * - Windows: native Win32 FILE_FLAG_OVERLAPPED asynchronous ReadFile.
 * - One client thread per queue submits, polls and waits. Completions can arrive out of order.
 * - Strictly <stdint.h> fixed-width ABI types and <= 4 scalar arguments per call.
 */
#include "malphas_abi.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_STREAM_MAX_INFLIGHT 32u

#define MALPHAS_STREAM_OK        0
#define MALPHAS_STREAM_ERR_ARG  -1
#define MALPHAS_STREAM_ERR_FULL -2
#define MALPHAS_STREAM_ERR_IO   -3
#define MALPHAS_STREAM_ERR_OOM  -4

typedef struct MalphasStreamReadDesc {
    const char* path;
    void*       dst_buf;
    uint64_t    file_offset;
    uint64_t    byte_count;
    uint64_t    user_tag;
} MalphasStreamReadDesc;

typedef struct MalphasStreamCompletion {
    uint64_t user_tag;
    uint64_t bytes_read;
    int32_t  status;
    uint32_t reserved;
} MalphasStreamCompletion;
MALPHAS_STATIC_ASSERT(sizeof(MalphasStreamCompletion) == 24, "MalphasStreamCompletion must be 24 bytes");

typedef struct MalphasStreamQueue MalphasStreamQueue;
typedef struct MalphasStreamHost  MalphasStreamHost;

MalphasStreamQueue* malphas_stream_create(uint32_t ring_depth);
void                malphas_stream_destroy(MalphasStreamQueue* q);
const char*         malphas_stream_backend_name(const MalphasStreamQueue* q);
int32_t             malphas_stream_submit(MalphasStreamQueue* q, const MalphasStreamReadDesc* desc);
uint32_t            malphas_stream_poll(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items);
uint32_t            malphas_stream_wait(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items);

/* Allocates async streaming host bridge (depth 16) and binds io_table->stream_table_ptr. */
MalphasStreamHost*        pal_stream_attach(MalphasHostIoTable* io_table);
/* Drains any active async reads and frees all stream host memory cleanly (0 leaks). */
void                      pal_stream_detach(MalphasStreamHost* host);
/* Returns the bound 40-byte MalphasStreamTable pointer for direct C tests. */
const MalphasStreamTable* pal_stream_table(const MalphasStreamHost* host);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_STREAM_H */
