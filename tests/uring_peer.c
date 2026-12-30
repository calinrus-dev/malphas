/*
 * The kernel side of io_uring for the ThreadSanitizer build of test_pal_stream.c. TSan cannot see the kernel, so a race
 * on a shared ring index stays silent there. This peer completes the reads on an instrumented thread. It replaces
 * syscall() and mmap() through the --wrap option of the linker.
 *
 * As in a ring without SQPOLL, io_uring_enter consumes the submissions on the calling thread. Completions reach the
 * client only through the release store of the CQ tail. The pipe orders the client before the peer, never the reverse.
 *
 * A peer that always finishes before the client polls hides two accesses: the client never reloads the tail after
 * io_uring_enter, and its head store follows every load by the peer. So the peer holds every other pair of completions,
 * each until the client waits for it. The other pairs run free, so a poll can also find a completion. A client must
 * call malphas_stream_wait to receive a held completion.
 */
#define _GNU_SOURCE
#include <linux/io_uring.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#define REQUIRE(cond) do { if (!(cond)) abort(); } while (0)

enum { SQ_HEAD, SQ_TAIL, SQ_MASK, CQ_HEAD = 16, CQ_TAIL = 32, CQ_MASK, SQ_ARRAY = 48 };

static _Atomic uint32_t*    g_ring; /* the word offsets above, then the CQEs */
static struct io_uring_sqe* g_sqes;
static uint32_t             g_entries;
static _Atomic uint32_t     g_awaited; /* the tail that the client waits for; relaxed, so that TSan sees no ordering */

static uint32_t cqe_offset(void) { return (SQ_ARRAY + g_entries + 15u) / 16u * 64u; }

void* __real_mmap(void* addr, size_t size, int prot, int flags, int fd, off_t offset);
void* __wrap_mmap(void* addr, size_t size, int prot, int flags, int fd, off_t offset);
long  __wrap_syscall(long number, ...);

void* __wrap_mmap(void* addr, size_t size, int prot, int flags, int fd, off_t offset) {
    (void)flags; (void)fd;
    void* p = __real_mmap(addr, size, prot, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    REQUIRE(p != MAP_FAILED);
    if (offset == (off_t)IORING_OFF_SQES) {
        g_sqes = (struct io_uring_sqe*)p;
    } else {
        g_ring = (_Atomic uint32_t*)p;
        atomic_init(&g_ring[SQ_MASK], g_entries - 1u);
        atomic_init(&g_ring[CQ_MASK], g_entries - 1u);
    }
    return p;
}

static void* complete_reads(void* arg) {
    const int fd = (int)(intptr_t)arg;
    struct io_uring_sqe sqe;
    while (read(fd, &sqe, sizeof(sqe)) == (ssize_t)sizeof(sqe)) {
        const ssize_t n = pread(sqe.fd, (void*)(uintptr_t)sqe.addr, sqe.len, (off_t)sqe.off);
        const uint32_t tail = atomic_load_explicit(&g_ring[CQ_TAIL], memory_order_relaxed);
        if (tail & 2u) while (atomic_load_explicit(&g_awaited, memory_order_relaxed) != tail + 1u) sched_yield();
        while (tail - atomic_load_explicit(&g_ring[CQ_HEAD], memory_order_acquire) == g_entries) sched_yield();
        struct io_uring_cqe* cqe = (struct io_uring_cqe*)((uint8_t*)g_ring + cqe_offset()) + (tail & (g_entries - 1u));
        cqe->user_data = sqe.user_data;
        cqe->res       = (int32_t)n;
        atomic_store_explicit(&g_ring[CQ_TAIL], tail + 1u, memory_order_release);
    }
    close(fd);
    return NULL;
}

/* The write end of the pipe is the ring descriptor, so closing the ring ends the thread. */
static long ring_setup(uint32_t entries, struct io_uring_params* p) {
    int fds[2];
    pthread_t thread;
    REQUIRE((entries & (entries - 1u)) == 0u && pipe(fds) == 0);
    g_entries     = entries;
    p->sq_entries = p->cq_entries = entries;
    p->features   = IORING_FEAT_SINGLE_MMAP;
    p->sq_off.head      = SQ_HEAD * 4u;
    p->sq_off.tail      = SQ_TAIL * 4u;
    p->sq_off.ring_mask = SQ_MASK * 4u;
    p->sq_off.array     = SQ_ARRAY * 4u;
    p->cq_off.head      = CQ_HEAD * 4u;
    p->cq_off.tail      = CQ_TAIL * 4u;
    p->cq_off.ring_mask = CQ_MASK * 4u;
    p->cq_off.cqes      = cqe_offset();
    REQUIRE(pthread_create(&thread, NULL, complete_reads, (void*)(intptr_t)fds[0]) == 0 && pthread_detach(thread) == 0);
    return fds[1];
}

static long ring_enter(int fd, uint32_t to_submit, uint32_t min_complete) {
    uint32_t head = atomic_load_explicit(&g_ring[SQ_HEAD], memory_order_relaxed);
    const uint32_t tail = atomic_load_explicit(&g_ring[SQ_TAIL], memory_order_acquire);
    uint32_t taken = 0u;
    for (; taken < to_submit && head != tail; ++taken, ++head) {
        const uint32_t at = atomic_load_explicit(&g_ring[SQ_ARRAY + (head & (g_entries - 1u))], memory_order_relaxed);
        REQUIRE(write(fd, &g_sqes[at], sizeof(g_sqes[at])) == (ssize_t)sizeof(g_sqes[at]));
    }
    atomic_store_explicit(&g_ring[SQ_HEAD], head, memory_order_release);
    if (min_complete > 0u) {
        const uint32_t reaped = atomic_load_explicit(&g_ring[CQ_HEAD], memory_order_relaxed);
        atomic_store_explicit(&g_awaited, reaped + min_complete, memory_order_relaxed);
    }
    /* Relaxed: the client must order the CQEs with its own load of the tail. */
    while (atomic_load_explicit(&g_ring[CQ_TAIL], memory_order_relaxed)
           - atomic_load_explicit(&g_ring[CQ_HEAD], memory_order_relaxed) < min_complete) sched_yield();
    return (long)taken;
}

long __wrap_syscall(long number, ...) {
    va_list args;
    va_start(args, number);
    long result;
    if (number == __NR_io_uring_setup) {
        const uint32_t entries = va_arg(args, uint32_t);
        result = ring_setup(entries, va_arg(args, struct io_uring_params*));
    } else {
        REQUIRE(number == __NR_io_uring_enter);
        const int      fd        = va_arg(args, int);
        const uint32_t to_submit = va_arg(args, uint32_t);
        result = ring_enter(fd, to_submit, va_arg(args, uint32_t));
    }
    va_end(args);
    return result;
}
