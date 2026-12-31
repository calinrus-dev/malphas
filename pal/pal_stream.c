#if defined(__linux__) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#elif !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
    #define _DARWIN_C_SOURCE
  #endif
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_stream.h"
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>

typedef struct WinStreamSlot {
    HANDLE     file;
    OVERLAPPED ov;
    uint64_t   user_tag;
    uint64_t   req_bytes;
    uint32_t   active;
    uint32_t   done;
    int32_t    status;
    uint64_t   bytes_read;
} WinStreamSlot;

struct MalphasStreamQueue {
    WinStreamSlot slots[MALPHAS_STREAM_MAX_INFLIGHT];
    uint32_t      cap;
    uint32_t      inflight;
};

MalphasStreamQueue* malphas_stream_create(uint32_t ring_depth) {
    MalphasStreamQueue* q = (MalphasStreamQueue*)calloc(1u, sizeof(MalphasStreamQueue));
    if (!q) return NULL;
    if (ring_depth == 0u || ring_depth > MALPHAS_STREAM_MAX_INFLIGHT) ring_depth = MALPHAS_STREAM_MAX_INFLIGHT;
    q->cap = ring_depth;
    for (uint32_t i = 0u; i < q->cap; ++i) q->slots[i].file = INVALID_HANDLE_VALUE;
    return q;
}

void malphas_stream_destroy(MalphasStreamQueue* q) {
    if (!q) return;
    for (uint32_t i = 0u; i < q->cap; ++i) {
        if (q->slots[i].active) {
            if (q->slots[i].file != INVALID_HANDLE_VALUE) {
                CancelIoEx(q->slots[i].file, &q->slots[i].ov);
                DWORD tr = 0u;
                (void)GetOverlappedResult(q->slots[i].file, &q->slots[i].ov, &tr, TRUE);
                CloseHandle(q->slots[i].file);
                q->slots[i].file = INVALID_HANDLE_VALUE;
            }
            if (q->slots[i].ov.hEvent) { CloseHandle(q->slots[i].ov.hEvent); q->slots[i].ov.hEvent = NULL; }
        }
    }
    free(q);
}

const char* malphas_stream_backend_name(const MalphasStreamQueue* q) {
    (void)q;
    return "win32-overlapped";
}

int32_t malphas_stream_submit(MalphasStreamQueue* q, const MalphasStreamReadDesc* desc) {
    if (!q || !desc || !desc->path || !desc->dst_buf || desc->byte_count == 0ULL) return MALPHAS_STREAM_ERR_ARG;
    if (desc->byte_count > 0x7FFFFFFFULL) return MALPHAS_STREAM_ERR_ARG;
    uint32_t slot = q->cap;
    for (uint32_t i = 0u; i < q->cap; ++i) {
        if (!q->slots[i].active) { slot = i; break; }
    }
    if (slot >= q->cap) return MALPHAS_STREAM_ERR_FULL;

    WinStreamSlot* s = &q->slots[slot];
    memset(s, 0, sizeof(*s));
    s->file = CreateFileA(
        desc->path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED, NULL
    );
    if (s->file == INVALID_HANDLE_VALUE) return MALPHAS_STREAM_ERR_IO;

    s->ov.hEvent     = CreateEventA(NULL, TRUE, FALSE, NULL);
    s->ov.Offset     = (DWORD)(desc->file_offset & 0xFFFFFFFFULL);
    s->ov.OffsetHigh = (DWORD)(desc->file_offset >> 32u);
    s->user_tag      = desc->user_tag;
    s->req_bytes     = desc->byte_count;
    s->active        = 1u;

    DWORD imm = 0u;
    BOOL ok = ReadFile(s->file, desc->dst_buf, (DWORD)desc->byte_count, &imm, &s->ov);
    if (ok) {
        s->done       = 1u;
        s->status     = MALPHAS_STREAM_OK;
        s->bytes_read = (uint64_t)imm;
    } else {
        DWORD err = GetLastError();
        if (err != ERROR_IO_PENDING) {
            CloseHandle(s->file);
            if (s->ov.hEvent) CloseHandle(s->ov.hEvent);
            s->file = INVALID_HANDLE_VALUE;
            s->active = 0u;
            return MALPHAS_STREAM_ERR_IO;
        }
    }
    q->inflight++;
    return MALPHAS_STREAM_OK;
}

static uint32_t win_collect(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items, BOOL wait_one) {
    if (!q || !out_items || max_items == 0u || q->inflight == 0u) return 0u;
    uint32_t collected = 0u;
    for (uint32_t i = 0u; i < q->cap && collected < max_items; ++i) {
        WinStreamSlot* s = &q->slots[i];
        if (!s->active) continue;
        if (!s->done) {
            DWORD tr = 0u;
            BOOL ready = GetOverlappedResult(s->file, &s->ov, &tr, (wait_one && collected == 0u) ? TRUE : FALSE);
            if (!ready) {
                DWORD err = GetLastError();
                if (err == ERROR_IO_INCOMPLETE) continue;
                s->status = MALPHAS_STREAM_ERR_IO;
                s->bytes_read = 0ULL;
                s->done = 1u;
            } else {
                s->status = MALPHAS_STREAM_OK;
                s->bytes_read = (uint64_t)tr;
                s->done = 1u;
            }
        }
        out_items[collected].user_tag   = s->user_tag;
        out_items[collected].bytes_read = s->bytes_read;
        out_items[collected].status     = s->status;
        out_items[collected].reserved   = 0u;
        collected++;
        CloseHandle(s->file);
        if (s->ov.hEvent) CloseHandle(s->ov.hEvent);
        s->file = INVALID_HANDLE_VALUE;
        s->ov.hEvent = NULL;
        s->active = 0u;
        s->done = 0u;
        q->inflight--;
        wait_one = FALSE;
    }
    return collected;
}

uint32_t malphas_stream_poll(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items) {
    return win_collect(q, out_items, max_items, FALSE);
}

uint32_t malphas_stream_wait(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items) {
    return win_collect(q, out_items, max_items, TRUE);
}

#else /* POSIX / Linux */

  #include <errno.h>
  #include <fcntl.h>
  #include <pthread.h>
  #include <stdatomic.h>
  #include <sys/mman.h>
  #include <unistd.h>

  #if defined(__linux__) && !defined(__ANDROID__)
    #include <sys/syscall.h>
  #endif

  #if defined(__linux__) && !defined(__ANDROID__) && defined(__NR_io_uring_setup) && defined(__NR_io_uring_enter)
    #include <linux/io_uring.h>
    #define MALPHAS_HAS_IO_URING 1
  #else
    #define MALPHAS_HAS_IO_URING 0
  #endif

#define POSIX_STREAM_WORKERS 4u

typedef struct PosixAsyncReq {
    int      fd;
    void*    dst;
    uint64_t offset;
    uint64_t count;
    uint64_t tag;
} PosixAsyncReq;

struct MalphasStreamQueue {
    uint32_t cap;
    uint32_t use_uring;
#if MALPHAS_HAS_IO_URING
    int      ring_fd;
    uint8_t* sq_ring;
    size_t   sq_ring_sz;
    uint8_t* cq_ring;
    size_t   cq_ring_sz;
    struct io_uring_sqe* sqes;
    size_t   sqes_sz;
    uint32_t* sq_head;
    uint32_t* sq_tail;
    uint32_t* sq_mask;
    uint32_t* sq_array;
    uint32_t* cq_head;
    uint32_t* cq_tail;
    uint32_t* cq_mask;
    struct io_uring_cqe* cqes;
    int      uring_fds[MALPHAS_STREAM_MAX_INFLIGHT];
    uint64_t uring_tags[MALPHAS_STREAM_MAX_INFLIGHT];
    uint8_t  uring_used[MALPHAS_STREAM_MAX_INFLIGHT];
#endif
    /* Fallback POSIX pread() background workers. mu guards the two rings and stop. */
    pthread_t       workers[POSIX_STREAM_WORKERS];
    pthread_mutex_t mu;
    pthread_cond_t  cv_req;
    pthread_cond_t  cv_done;
    PosixAsyncReq   req_q[MALPHAS_STREAM_MAX_INFLIGHT];
    uint32_t        req_head;
    uint32_t        req_tail;
    uint32_t        req_count;
    MalphasStreamCompletion done_q[MALPHAS_STREAM_MAX_INFLIGHT];
    uint32_t        done_head;
    uint32_t        done_tail;
    uint32_t        done_count;
    uint32_t        inflight; /* only the client thread submits and collects */
    uint32_t        stop;
    uint32_t        worker_count;
};

#if MALPHAS_HAS_IO_URING
static int try_init_uring(MalphasStreamQueue* q, uint32_t entries) {
    struct io_uring_params p;
    memset(&p, 0, sizeof(p));
    int fd = (int)syscall(__NR_io_uring_setup, entries, &p);
    if (fd < 0) return -1;

    size_t sq_sz = (size_t)p.sq_off.array + (size_t)p.sq_entries * sizeof(uint32_t);
    size_t cq_sz = (size_t)p.cq_off.cqes + (size_t)p.cq_entries * sizeof(struct io_uring_cqe);
    if (p.features & IORING_FEAT_SINGLE_MMAP) {
        if (cq_sz > sq_sz) sq_sz = cq_sz;
        cq_sz = sq_sz;
    }
    void* sq_ptr = mmap(NULL, sq_sz, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQ_RING);
    if (sq_ptr == MAP_FAILED) { close(fd); return -1; }
    void* cq_ptr = (p.features & IORING_FEAT_SINGLE_MMAP)
        ? sq_ptr
        : mmap(NULL, cq_sz, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_CQ_RING);
    if (cq_ptr == MAP_FAILED) { munmap(sq_ptr, sq_sz); close(fd); return -1; }
    size_t sqes_sz = (size_t)p.sq_entries * sizeof(struct io_uring_sqe);
    void* sqes_ptr = mmap(NULL, sqes_sz, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQES);
    if (sqes_ptr == MAP_FAILED) {
        if (cq_ptr != sq_ptr) munmap(cq_ptr, cq_sz);
        munmap(sq_ptr, sq_sz);
        close(fd);
        return -1;
    }

    q->ring_fd    = fd;
    q->sq_ring    = (uint8_t*)sq_ptr;
    q->sq_ring_sz = sq_sz;
    q->cq_ring    = (uint8_t*)cq_ptr;
    q->cq_ring_sz = cq_sz;
    q->sqes       = (struct io_uring_sqe*)sqes_ptr;
    q->sqes_sz    = sqes_sz;
    q->sq_head    = (uint32_t*)(q->sq_ring + p.sq_off.head);
    q->sq_tail    = (uint32_t*)(q->sq_ring + p.sq_off.tail);
    q->sq_mask    = (uint32_t*)(q->sq_ring + p.sq_off.ring_mask);
    q->sq_array   = (uint32_t*)(q->sq_ring + p.sq_off.array);
    q->cq_head    = (uint32_t*)(q->cq_ring + p.cq_off.head);
    q->cq_tail    = (uint32_t*)(q->cq_ring + p.cq_off.tail);
    q->cq_mask    = (uint32_t*)(q->cq_ring + p.cq_off.ring_mask);
    q->cqes       = (struct io_uring_cqe*)(q->cq_ring + p.cq_off.cqes);
    for (uint32_t i = 0u; i < MALPHAS_STREAM_MAX_INFLIGHT; ++i) q->uring_fds[i] = -1;
    q->use_uring  = 1u;
    return 0;
}
#endif

static void* posix_stream_worker(void* arg) {
    MalphasStreamQueue* q = (MalphasStreamQueue*)arg;
    pthread_mutex_lock(&q->mu);
    for (;;) {
        while (q->req_count == 0u && !q->stop) {
            pthread_cond_wait(&q->cv_req, &q->mu);
        }
        if (q->req_count == 0u) break;
        PosixAsyncReq r = q->req_q[q->req_head];
        q->req_head = (q->req_head + 1u) % MALPHAS_STREAM_MAX_INFLIGHT;
        q->req_count--;
        pthread_mutex_unlock(&q->mu);

        uint64_t done_bytes = 0ULL;
        int32_t st = MALPHAS_STREAM_OK;
        while (done_bytes < r.count) {
            ssize_t n = pread(r.fd, (uint8_t*)r.dst + done_bytes, (size_t)(r.count - done_bytes), (off_t)(r.offset + done_bytes));
            if (n < 0) {
                if (errno == EINTR) continue;
                st = MALPHAS_STREAM_ERR_IO;
                break;
            }
            if (n == 0) break;
            done_bytes += (uint64_t)n;
        }
        close(r.fd);

        pthread_mutex_lock(&q->mu);
        MalphasStreamCompletion* c = &q->done_q[q->done_tail];
        c->user_tag   = r.tag;
        c->bytes_read = done_bytes;
        c->status     = st;
        c->reserved   = 0u;
        q->done_tail  = (q->done_tail + 1u) % MALPHAS_STREAM_MAX_INFLIGHT;
        q->done_count++;
        pthread_cond_signal(&q->cv_done);
    }
    pthread_mutex_unlock(&q->mu);
    return NULL;
}

MalphasStreamQueue* malphas_stream_create(uint32_t ring_depth) {
    MalphasStreamQueue* q = (MalphasStreamQueue*)calloc(1u, sizeof(MalphasStreamQueue));
    if (!q) return NULL;
    if (ring_depth == 0u || ring_depth > MALPHAS_STREAM_MAX_INFLIGHT) ring_depth = MALPHAS_STREAM_MAX_INFLIGHT;
    q->cap = ring_depth;
#if MALPHAS_HAS_IO_URING
    q->ring_fd = -1;
    if (getenv("MALPHAS_DISABLE_IO_URING") == NULL && try_init_uring(q, ring_depth) == 0) {
        return q;
    }
#endif
    pthread_mutex_init(&q->mu, NULL);
    pthread_cond_init(&q->cv_req, NULL);
    pthread_cond_init(&q->cv_done, NULL);
    while (q->worker_count < POSIX_STREAM_WORKERS
           && pthread_create(&q->workers[q->worker_count], NULL, posix_stream_worker, q) == 0) ++q->worker_count;
    if (q->worker_count == 0u) {
        pthread_cond_destroy(&q->cv_done);
        pthread_cond_destroy(&q->cv_req);
        pthread_mutex_destroy(&q->mu);
        free(q);
        return NULL;
    }
    return q;
}

void malphas_stream_destroy(MalphasStreamQueue* q) {
    if (!q) return;
#if MALPHAS_HAS_IO_URING
    if (q->use_uring) {
        MalphasStreamCompletion tmp[MALPHAS_STREAM_MAX_INFLIGHT];
        while (q->inflight > 0u) {
            if (malphas_stream_wait(q, tmp, MALPHAS_STREAM_MAX_INFLIGHT) == 0u) break;
        }
        for (uint32_t i = 0u; i < MALPHAS_STREAM_MAX_INFLIGHT; ++i) {
            if (q->uring_fds[i] >= 0) { close(q->uring_fds[i]); q->uring_fds[i] = -1; }
        }
        if (q->sqes) munmap(q->sqes, q->sqes_sz);
        if (q->cq_ring && q->cq_ring != q->sq_ring) munmap(q->cq_ring, q->cq_ring_sz);
        if (q->sq_ring) munmap(q->sq_ring, q->sq_ring_sz);
        if (q->ring_fd >= 0) close(q->ring_fd);
        free(q);
        return;
    }
#endif
    pthread_mutex_lock(&q->mu);
    q->stop = 1u;
    pthread_cond_broadcast(&q->cv_req);
    pthread_mutex_unlock(&q->mu);
    for (uint32_t i = 0u; i < q->worker_count; ++i) pthread_join(q->workers[i], NULL);
    pthread_cond_destroy(&q->cv_done);
    pthread_cond_destroy(&q->cv_req);
    pthread_mutex_destroy(&q->mu);
    free(q);
}

const char* malphas_stream_backend_name(const MalphasStreamQueue* q) {
    if (!q) return "none";
    return q->use_uring ? "io_uring" : "posix-async";
}

int32_t malphas_stream_submit(MalphasStreamQueue* q, const MalphasStreamReadDesc* desc) {
    if (!q || !desc || !desc->path || !desc->dst_buf || desc->byte_count == 0ULL) return MALPHAS_STREAM_ERR_ARG;
    if (desc->byte_count > 0x7FFFFFFFULL) return MALPHAS_STREAM_ERR_ARG;

#if MALPHAS_HAS_IO_URING
    if (q->use_uring) {
        uint32_t slot = MALPHAS_STREAM_MAX_INFLIGHT;
        for (uint32_t i = 0u; i < q->cap; ++i) {
            if (!q->uring_used[i]) { slot = i; break; }
        }
        if (slot >= q->cap) return MALPHAS_STREAM_ERR_FULL;

        int fd = open(desc->path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return MALPHAS_STREAM_ERR_IO;

        uint32_t tail = atomic_load_explicit((_Atomic uint32_t*)q->sq_tail, memory_order_relaxed);
        uint32_t idx  = tail & (*q->sq_mask);
        struct io_uring_sqe* sqe = &q->sqes[idx];
        memset(sqe, 0, sizeof(*sqe));
        sqe->opcode    = IORING_OP_READ;
        sqe->fd        = fd;
        sqe->off       = desc->file_offset;
        sqe->addr      = (uint64_t)(uintptr_t)desc->dst_buf;
        sqe->len       = (uint32_t)desc->byte_count;
        sqe->user_data = (uint64_t)slot;

        q->uring_fds[slot]  = fd;
        q->uring_tags[slot] = desc->user_tag;
        q->uring_used[slot] = 1u;
        q->sq_array[idx]    = idx;
        atomic_store_explicit((_Atomic uint32_t*)q->sq_tail, tail + 1u, memory_order_release);

        long rc = syscall(__NR_io_uring_enter, q->ring_fd, 1u, 0u, 0u, NULL, 0u);
        if (rc < 0) { /* not consumed: take the entry back */
            atomic_store_explicit((_Atomic uint32_t*)q->sq_tail, tail, memory_order_release);
            close(fd);
            q->uring_fds[slot]  = -1;
            q->uring_used[slot] = 0u;
            return MALPHAS_STREAM_ERR_IO;
        }
        q->inflight++;
        return MALPHAS_STREAM_OK;
    }
#endif

    if (q->inflight >= q->cap) return MALPHAS_STREAM_ERR_FULL;
    int fd = open(desc->path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return MALPHAS_STREAM_ERR_IO;
    pthread_mutex_lock(&q->mu);
    PosixAsyncReq* r = &q->req_q[q->req_tail];
    r->fd     = fd;
    r->dst    = desc->dst_buf;
    r->offset = desc->file_offset;
    r->count  = desc->byte_count;
    r->tag    = desc->user_tag;
    q->req_tail = (q->req_tail + 1u) % MALPHAS_STREAM_MAX_INFLIGHT;
    q->req_count++;
    q->inflight++;
    pthread_cond_signal(&q->cv_req);
    pthread_mutex_unlock(&q->mu);
    return MALPHAS_STREAM_OK;
}

static uint32_t posix_collect(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items, int do_wait) {
    if (!q || !out_items || max_items == 0u || q->inflight == 0u) return 0u;
#if MALPHAS_HAS_IO_URING
    if (q->use_uring) {
        uint32_t head = atomic_load_explicit((_Atomic uint32_t*)q->cq_head, memory_order_relaxed);
        uint32_t tail = atomic_load_explicit((_Atomic uint32_t*)q->cq_tail, memory_order_acquire);
        if (head == tail && do_wait) {
            (void)syscall(__NR_io_uring_enter, q->ring_fd, 0u, 1u, IORING_ENTER_GETEVENTS, NULL, 0u);
            tail = atomic_load_explicit((_Atomic uint32_t*)q->cq_tail, memory_order_acquire);
        }
        uint32_t n = 0u;
        while (head != tail && n < max_items) {
            const struct io_uring_cqe* cqe = &q->cqes[head & (*q->cq_mask)];
            const uint32_t slot = (uint32_t)cqe->user_data;
            out_items[n].user_tag   = (slot < MALPHAS_STREAM_MAX_INFLIGHT) ? q->uring_tags[slot] : 0ULL;
            out_items[n].bytes_read = (cqe->res >= 0) ? (uint64_t)cqe->res : 0ULL;
            out_items[n].status     = (cqe->res >= 0) ? MALPHAS_STREAM_OK : MALPHAS_STREAM_ERR_IO;
            out_items[n].reserved   = 0u;
            if (slot < MALPHAS_STREAM_MAX_INFLIGHT) {
                if (q->uring_fds[slot] >= 0) { close(q->uring_fds[slot]); q->uring_fds[slot] = -1; }
                q->uring_used[slot] = 0u;
            }
            if (q->inflight > 0u) q->inflight--;
            head++;
            n++;
        }
        atomic_store_explicit((_Atomic uint32_t*)q->cq_head, head, memory_order_release);
        return n;
    }
#endif
    pthread_mutex_lock(&q->mu);
    if (do_wait) {
        while (q->done_count == 0u && q->inflight > 0u) {
            pthread_cond_wait(&q->cv_done, &q->mu);
        }
    }
    uint32_t n = 0u;
    while (q->done_count > 0u && n < max_items) {
        out_items[n++] = q->done_q[q->done_head];
        q->done_head = (q->done_head + 1u) % MALPHAS_STREAM_MAX_INFLIGHT;
        q->done_count--;
        if (q->inflight > 0u) q->inflight--;
    }
    pthread_mutex_unlock(&q->mu);
    return n;
}

uint32_t malphas_stream_poll(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items) {
    return posix_collect(q, out_items, max_items, 0);
}

uint32_t malphas_stream_wait(MalphasStreamQueue* q, MalphasStreamCompletion* out_items, uint32_t max_items) {
    return posix_collect(q, out_items, max_items, 1);
}

#endif

struct MalphasStreamHost {
    MalphasStreamQueue* queue;
    MalphasStreamTable  table;
};

static int32_t pal_stream_submit_cb(void* ctx, const void* read_desc_40b) {
    return malphas_stream_submit((MalphasStreamQueue*)ctx, (const MalphasStreamReadDesc*)read_desc_40b);
}

static uint32_t pal_stream_poll_cb(void* ctx, void* out_completions_24b, uint32_t max_items) {
    return malphas_stream_poll((MalphasStreamQueue*)ctx, (MalphasStreamCompletion*)out_completions_24b, max_items);
}

static uint32_t pal_stream_wait_cb(void* ctx, void* out_completions_24b, uint32_t max_items) {
    return malphas_stream_wait((MalphasStreamQueue*)ctx, (MalphasStreamCompletion*)out_completions_24b, max_items);
}

static uint32_t pal_stream_backend_kind(const MalphasStreamQueue* q) {
    if (!q) return MALPHAS_STREAM_BACKEND_NONE;
#if defined(_WIN32)
    return MALPHAS_STREAM_BACKEND_WIN32;
#else
    return q->use_uring ? MALPHAS_STREAM_BACKEND_IO_URING : MALPHAS_STREAM_BACKEND_POSIX;
#endif
}

MalphasStreamHost* pal_stream_attach(MalphasHostIoTable* io_table) {
    const uint32_t depth = 16u;
    MalphasStreamHost* h = (MalphasStreamHost*)calloc(1u, sizeof(MalphasStreamHost));
    if (!h) return NULL;
    h->queue = malphas_stream_create(depth);
    if (!h->queue) {
        free(h);
        return NULL;
    }
    h->table.ctx          = h->queue;
    h->table.submit       = pal_stream_submit_cb;
    h->table.poll         = pal_stream_poll_cb;
    h->table.wait         = pal_stream_wait_cb;
    h->table.ring_depth   = depth;
    h->table.backend_kind = pal_stream_backend_kind(h->queue);
    if (io_table) {
        io_table->stream_table_ptr = (uint64_t)(uintptr_t)&h->table;
    }
    return h;
}

void pal_stream_detach(MalphasStreamHost* host) {
    if (!host) return;
    malphas_stream_destroy(host->queue);
    free(host);
}

const MalphasStreamTable* pal_stream_table(const MalphasStreamHost* host) {
    return host ? &host->table : NULL;
}
