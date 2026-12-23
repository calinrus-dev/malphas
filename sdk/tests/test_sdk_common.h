/* Checks and a strict allocator shared by the SDK C tests. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static int failures;

#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);  \
            failures++;                                                      \
        }                                                                    \
    } while (0)

/* Poisons every block, and checks sizes, alignment and that nothing leaks. */
#define MAX_BLOCKS 4096
static struct { void* ptr; uint64_t size; } blocks[MAX_BLOCKS];
static int live_blocks;
static int alloc_budget = -1; /* -1: never fail */

static void* test_alloc(uint64_t size, uint32_t align)
{
    CHECK(align >= 64 && (align & (align - 1)) == 0);
    CHECK(size > 0 && size % align == 0);
    if (alloc_budget == 0) return NULL;
    if (alloc_budget > 0) alloc_budget--;
    void* p = aligned_alloc(align, size);
    if (!p) return NULL;
    memset(p, 0xCD, size);
    for (int i = 0; i < MAX_BLOCKS; i++) {
        if (!blocks[i].ptr) {
            blocks[i].ptr = p;
            blocks[i].size = size;
            live_blocks++;
            return p;
        }
    }
    CHECK(!"allocation table full");
    return p;
}

static void test_free(void* ptr, uint64_t size)
{
    for (int i = 0; i < MAX_BLOCKS; i++) {
        if (blocks[i].ptr == ptr) {
            CHECK(blocks[i].size == size);
            blocks[i].ptr = NULL;
            live_blocks--;
            free(ptr);
            return;
        }
    }
    CHECK(!"free of an unknown block");
}
