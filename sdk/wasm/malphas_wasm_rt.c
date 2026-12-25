/* Everything the retargeted Mojo objects need besides WebAssembly itself: an allocator over
 * linear memory, the libm calls LLVM leaves behind, and capacity checks on the constructors. */
#include <stddef.h>
#include <stdint.h>

#define PAGE_BYTES 65536u
#define ALIGN 64u

/* ---- Allocator --------------------------------------------------------- */

/* Sits in the 64 bytes before each payload. Free blocks form a list sorted by address. */
typedef struct Block {
    uint32_t size; /* header included, a multiple of ALIGN */
    struct Block *next;
} Block;

extern unsigned char __heap_base;
static Block *free_list;
static int heap_ready;

static void insert_block(Block *block)
{
    Block *prev = NULL, *next = free_list;
    while (next && next < block) {
        prev = next;
        next = next->next;
    }
    block->next = next;
    if (next && (uintptr_t)block + block->size == (uintptr_t)next) {
        block->size += next->size;
        block->next = next->next;
    }
    if (!prev) {
        free_list = block;
    } else if ((uintptr_t)prev + prev->size == (uintptr_t)block) {
        prev->size += block->size;
        prev->next = block->next;
    } else {
        prev->next = block;
    }
}

static void add_region(uintptr_t begin, uint32_t bytes)
{
    Block *block = (Block *)begin;
    block->size = bytes;
    insert_block(block);
}

static void *take_block(uint32_t need)
{
    for (Block **link = &free_list; *link; link = &(*link)->next) {
        Block *block = *link;
        if (block->size < need) continue;
        if (block->size - need > ALIGN) {
            Block *rest = (Block *)((uintptr_t)block + need);
            rest->size = block->size - need;
            rest->next = block->next;
            block->size = need;
            *link = rest;
        } else {
            *link = block->next;
        }
        return (unsigned char *)block + ALIGN;
    }
    return NULL;
}

/* 64-byte aligned, not zeroed. NULL when linear memory cannot grow. */
void *malphas_alloc(uint64_t bytes)
{
    if (bytes > UINT32_MAX - 2 * PAGE_BYTES) return NULL;
    uint32_t need = (((uint32_t)bytes + ALIGN - 1) & ~(ALIGN - 1)) + ALIGN;
    if (!heap_ready) {
        uintptr_t base = ((uintptr_t)&__heap_base + ALIGN - 1) & ~(uintptr_t)(ALIGN - 1);
        uint32_t left = (uint32_t)(__builtin_wasm_memory_size(0) * PAGE_BYTES - base);
        if (left > ALIGN) add_region(base, left);
        heap_ready = 1;
    }
    void *ptr = take_block(need);
    if (ptr) return ptr;
    uint32_t pages = (need + PAGE_BYTES - 1) / PAGE_BYTES;
    size_t old = __builtin_wasm_memory_grow(0, pages);
    if (old == SIZE_MAX) return NULL;
    /* The last page of a 4 GiB memory stays unused, so a block end never wraps to 0. */
    if (old + pages == PAGE_BYTES) pages--;
    if (pages) add_region(old * PAGE_BYTES, pages * PAGE_BYTES);
    return take_block(need);
}

void malphas_free(void *ptr)
{
    if (ptr) insert_block((Block *)((unsigned char *)ptr - ALIGN));
}

/* `Int` in the callers. Every caller asks for 64-byte alignment. */
void *KGEN_CompilerRT_AlignedAlloc(uint32_t align, uint32_t bytes)
{
    return align <= ALIGN ? malphas_alloc(bytes) : NULL;
}

void KGEN_CompilerRT_AlignedFree(void *ptr)
{
    malphas_free(ptr);
}

/* ---- Constructors ------------------------------------------------------ */

/* Mojo sizes a world in `Int`, which has 32 bits here, so a large capacity would wrap to a
 * short allocation. The build renames the Mojo entry points to `*_unchecked`. */
#define MAX_ENTITIES (1u << 24)
#define MAX_BODIES (1u << 18)

void *mecs_world_create_unchecked(uint32_t max_entities, uint64_t alloc_fn, uint64_t free_fn);
uint64_t mphys_world_required_bytes_unchecked(uint32_t max_bodies);
void *mphys_world_create_unchecked(uint32_t max_bodies, void *buffer, uint64_t bytes);

void *mecs_world_create(uint32_t max_entities, uint64_t alloc_fn, uint64_t free_fn)
{
    return max_entities <= MAX_ENTITIES ? mecs_world_create_unchecked(max_entities, alloc_fn, free_fn) : NULL;
}

/* 4 GiB, which no buffer in this address space can hold, above the limit. */
uint64_t mphys_world_required_bytes(uint32_t max_bodies)
{
    return max_bodies <= MAX_BODIES ? mphys_world_required_bytes_unchecked(max_bodies) : 1ull << 32;
}

void *mphys_world_create(uint32_t max_bodies, void *buffer, uint64_t bytes)
{
    return max_bodies <= MAX_BODIES ? mphys_world_create_unchecked(max_bodies, buffer, bytes) : NULL;
}

/* ---- libm -------------------------------------------------------------- */

float fmaxf(float a, float b) { return a > b || b != b ? a : b; }
float fminf(float a, float b) { return a < b || b != b ? a : b; }
double fmax(double a, double b) { return a > b || b != b ? a : b; }
double fmin(double a, double b) { return a < b || b != b ? a : b; }

/* a + b == *sum + *err exactly. */
static void two_sum(double a, double b, double *sum, double *err)
{
    double s = a + b, bb = s - a;
    *sum = s;
    *err = (a - (s - bb)) + (b - bb);
}

/* a + b rounded to odd, so that rounding the result once more is still correct. */
static double add_to_odd(double a, double b)
{
    double sum, err;
    two_sum(a, b, &sum, &err);
    union { double f; uint64_t u; } bits = { sum };
    if (err != 0 && __builtin_isfinite(sum) && !(bits.u & 1)) {
        bits.u += (err > 0) == (sum > 0) ? 1 : -1ull;
    }
    return bits.f;
}

static void split(double x, double *high, double *low)
{
    double t = x * 134217729.0; /* 2^27 + 1 */
    *high = t - (t - x);
    *low = x - *high;
}

/* Boldo and Melquiond, "Emulation of FMA and correctly rounded sums". Correct while the
 * product neither overflows nor underflows; the range reduction in packages/math stays inside. */
double fma(double a, double b, double c)
{
    double ah, al, bh, bl, th, tl, vh, vl, uh = a * b;
    split(a, &ah, &al);
    split(b, &bh, &bl);
    double ul = al * bl - (((uh - ah * bh) - al * bh) - ah * bl);
    two_sum(c, ul, &th, &tl);
    two_sum(uh, th, &vh, &vl);
    return vh + add_to_odd(tl, vl);
}

/* Taylor series on [-pi/4, pi/4], truncated below 1e-13. */
static double sin_kernel(double x)
{
    double z = x * x;
    return x + x * z * (-1.0 / 6 + z * (1.0 / 120 + z * (-1.0 / 5040 + z * (1.0 / 362880
        + z * (-1.0 / 39916800 + z * (1.0 / 6227020800.0))))));
}

static double cos_kernel(double x)
{
    double z = x * x;
    return 1 + z * (-1.0 / 2 + z * (1.0 / 24 + z * (-1.0 / 720 + z * (1.0 / 40320
        + z * (-1.0 / 3628800 + z * (1.0 / 479001600))))));
}

/* sin(x + quadrant * pi / 2) */
static float sin_shifted(float x, double quadrant)
{
    if (!__builtin_isfinite(x)) return x - x;
    double n = __builtin_rint(x * 0.63661977236758134308);
    double r = (x - n * 1.57079632673412561417) - n * 6.07710050650619224932e-11;
    n += quadrant;
    int q = (int)(n - 4 * __builtin_floor(n / 4));
    double y = q & 1 ? cos_kernel(r) : sin_kernel(r);
    return (float)(q & 2 ? -y : y);
}

float sinf(float x) { return sin_shifted(x, 0); }
float cosf(float x) { return sin_shifted(x, 1); }
