/* Exercise the exported Player ABI without loading a renderer. */
#define _GNU_SOURCE
#include "malphas_abi.h"
#include <stdio.h>
#include <sys/mman.h>

extern int32_t malphas_init(MalphasHostTable*);
extern int32_t malphas_reload(MalphasHostTable*, uint64_t);
extern void malphas_shutdown(MalphasHostTable*);

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "FAIL Player: %s\n", #expr); return 1; } } while (0)

static uint64_t live_bytes;
static unsigned allocations;

static void* alloc_pages(uint64_t bytes, uint32_t alignment) {
    (void)alignment;
    void* p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return NULL;
    live_bytes += bytes;
    ++allocations;
    return p;
}

static void free_pages(void* p, uint64_t bytes) {
    if (munmap(p, bytes) == 0) live_bytes -= bytes;
}

static int32_t register_schema(const void* schema, uint32_t count) {
    return schema && count == 1u ? 0 : -1;
}

int main(void) {
    MalphasFrameState frame = {0}, other = {0};
    MalphasHostTable host = {
        .abi_version = MALPHAS_ABI_VERSION, .platform_id = MALPHAS_PLATFORM_LINUX,
        .alloc_pages = alloc_pages, .free_pages = free_pages,
        .register_schema = register_schema, .frame_state = &frame
    };
    CHECK(malphas_init(&host) == 0);
    const uint64_t world = frame.world_state_ptr, bytes = live_bytes;
    const unsigned before = allocations;
    CHECK(world && bytes);
    CHECK(malphas_init(&host) == -5 && frame.world_state_ptr == world);
    CHECK(malphas_reload(&host, 0) == -5 && frame.world_state_ptr == world);
    CHECK(malphas_reload(&host, world) == 0);
    CHECK(frame.world_state_ptr == world && live_bytes == bytes && allocations == before);

    host.frame_state = &other;
    CHECK(malphas_reload(&host, 0) == 0);
    const uint64_t second = other.world_state_ptr;
    CHECK(second && second != world);
    CHECK(malphas_reload(&host, world) == -5 && other.world_state_ptr == second);
    malphas_shutdown(&host);
    CHECK(!other.world_state_ptr && live_bytes == bytes);

    host.frame_state = &frame;
    malphas_shutdown(&host);
    CHECK(!frame.world_state_ptr && !live_bytes);
    CHECK(malphas_init(&host) == 0 && frame.world_state_ptr);
    malphas_shutdown(&host);
    CHECK(!frame.world_state_ptr && !live_bytes);
    puts("PASS PLAYER | live world preserved across re-entry, clean restart");
    return 0;
}
