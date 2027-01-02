/* Build the shipping voxel grid and compare its rays with a test of every cube. */
#include "vk_internal.h"
#include "probe_dispatch.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

enum { Side = 48, Ground = 2*Side*Side, Things = Side/4*(Side/4), N = Ground + 2*Things, Rays = 4096 };
typedef struct { uint32_t slot, occluded; float t, normal[3]; } Hit;
typedef struct {
    SiriusGlobalsGPU globals;
    uint64_t ext[48]; /* FrameExt320GPU, then LutBankHeaderGPU, whose last word is the address of the grid */
    uint32_t grid[MALPHAS_VOXEL_GRID_BYTES/4];
    GpuInstanceXform xform[N];
    GpuInstanceMeta meta[N];
    float rays[Rays][2][4];
    Hit hits[Rays];
} Scene;
typedef struct {
    VoxelGridPushGPU build;
    uint64_t globals, rays, hits;
    uint32_t trace, pad;
} Push;
const size_t scene_bytes = sizeof(Scene);
const uint32_t push_bytes = sizeof(Push);

static uint32_t seed;
static float rnd(void) {
    seed = seed * 747796405u + 2891336453u;
    return (float)(seed >> 8) / 16777216.0f;
}

/* The words of a row that the grid reads are the scale and the center, as gpu_swarm.slang stores them. */
static void put(Scene *s, unsigned i, float scale, float x, float y, float z) {
    const float cube[4] = {scale, x, y, z};
    memcpy(&s->xform[i].world_rel_cam[8], cube, sizeof(cube));
}

/* Two layers of ground, and cubes of 1.1 and 0.3 at any place above it, all times `cell`. */
static void fill(Scene *s, float cell, float lift) {
    for (unsigned i = 0; i < Ground; ++i) {
        const unsigned column = i/2, x = column % Side, z = column / Side, height = (x*7 + z*13 + x*z) % 4;
        put(s, i, cell, ((float)x - 23.5f)*cell, ((float)height + 0.5f + lift - (float)(i%2))*cell, ((float)z - 23.5f)*cell);
    }
    for (unsigned i = 0; i < 2*Things; ++i) {
        const float x = (float)(i/2 % (Side/4))*4 - 24, z = (float)(i/2 / (Side/4))*4 - 24, y = 6.05f + 0.9f*rnd();
        if (i % 2) put(s, Ground + i, 0.3f*cell, (x + 3.2f + 0.6f*rnd())*cell, y*cell, (z + 3.2f + 0.6f*rnd())*cell);
        else       put(s, Ground + i, 1.1f*cell, (x + 1 + rnd())*cell, y*cell, (z + 1 + rnd())*cell);
    }
}

/* Where a ray enters a cube that is `grow` wider on each side. Infinity if it does not, and zero from inside. */
static float cube_t(const GpuInstanceXform *row, float grow, const float *from, const float *dir) {
    const float *cube = &row->world_rel_cam[8];
    float enter = 0, leave = INFINITY;
    if (!(cube[0] > 0)) return INFINITY;
    for (unsigned a = 0; a < 3; ++a) {
        const float half = 0.5f*cube[0] + grow, rel = cube[1+a] - from[a];
        if (fabsf(dir[a]) < 1e-6f) {
            if (fabsf(rel) > half) return INFINITY;
            continue;
        }
        const float p = (rel - half)/dir[a], q = (rel + half)/dir[a];
        enter = fmaxf(enter, fminf(p, q));
        leave = fminf(leave, fmaxf(p, q));
    }
    return enter <= leave ? enter : INFINITY;
}

static int in_window(const Scene *s, const VoxelGridPushGPU *b, unsigned i) {
    for (unsigned a = 0; a < 3; ++a) {
        const float at = (s->xform[i].world_rel_cam[9+a] - b->origin[a])/b->cell;
        if (at < 0 || at > (float)MALPHAS_VOXEL_GRID_DIM) return 0;
    }
    return 1;
}

static float closest(const Scene *s, const VoxelGridPushGPU *b, float grow, const float *from, const float *dir) {
    float best = INFINITY;
    for (unsigned i = 0; i < N; ++i) if (in_window(s, b, i)) best = fminf(best, cube_t(&s->xform[i], grow, from, dir));
    return best;
}

int probe_scene(void *mapped, uint64_t address, ProbeDispatch dispatch) {
    Scene *s = mapped;
    memset(s, 0, sizeof(*s));
    s->globals.bda_radiance_staging = address + offsetof(Scene, ext);
    s->ext[47] = address + offsetof(Scene, grid);
    Push push = {.build={.bda_grid=s->ext[47], .bda_xforms=address+offsetof(Scene,xform),
        .bda_metas=address+offsetof(Scene,meta)}, .globals=address, .rays=address+offsetof(Scene,rays), .hits=address+offsetof(Scene,hits)};

    static const struct { const char *name; float cell, lift, move; int edit; } cases[] = {
        {"on the cells", 1, 0, 0, 0}, {"between two cells", 1, 0.5f, 0, 0}, {"cells of 0.3", 0.3f, 0, 0, 0},
        {"after an edit", 1, 0, 0, 1}, {"in a moved window", 1, 0.5f, 52, 0},
    };
    for (unsigned k = 0; k < sizeof(cases)/sizeof(cases[0]); ++k) {
        const float cell = cases[k].cell, edge = 3e-3f*cell;
        seed = k + 1;
        fill(s, cell, cases[k].lift);
        for (unsigned i = 0; cases[k].edit && i < N; i += 3) {
            if (i < Ground) put(s, i, 0, 0, 0, 0); /* dug out */
            else s->xform[i].world_rel_cam[10] += 2*cell;
        }
        push.build.cell = cell;
        push.build.count = N;
        for (unsigned a = 0; a < 3; ++a) push.build.origin[a] = -64*cell;
        push.build.origin[0] += cases[k].move*cell;
        push.build.origin[2] -= cases[k].move*cell;
        memset(s->grid, 0, sizeof(s->grid));
        push.trace = 0;
        dispatch(&push, (N + 63)/64, 1, 1);
        if (s->grid[6] != 0) { fprintf(stderr, "%s: %u entries lost\n", cases[k].name, s->grid[6]); return 1; }

        for (unsigned i = 0; i < Rays;) {
            float *from = s->rays[i][0], *dir = s->rays[i][1], length = 0;
            for (unsigned a = 0; a < 3; ++a) {
                from[a] = (a == 1 ? 15*rnd() - 3 : 56*rnd() - 28)*cell;
                dir[a] = i % 16 ? 2*rnd() - 1 : (float)(a == i/16 % 3)*(i & 64 ? 1.0f : -1.0f);
                length += dir[a]*dir[a];
            }
            if (length < 0.01f || closest(s, &push.build, 0.05f*cell, from, dir) == 0) continue; /* starts in a cube */
            for (unsigned a = 0; a < 3; ++a) dir[a] /= sqrtf(length);
            from[3] = 40*cell;
            ++i;
        }
        push.trace = 1;
        dispatch(&push, Rays/64, 1, 1);
        unsigned met = 0;
        for (unsigned i = 0; i < Rays; ++i) {
            const float *from = s->rays[i][0], *dir = s->rays[i][1];
            const Hit h = s->hits[i];
            const int hit = h.slot != UINT32_MAX;
            /* A ray along an edge may go either way, so cubes a little wider and narrower bound the answer. */
            const float first = closest(s, &push.build, edge, from, dir), last = closest(s, &push.build, -edge, from, dir);
            const float t = hit ? h.t : INFINITY, slack = 1e-3f*cell;
            int ok = h.occluded == (uint32_t)hit && (hit ? t >= first - slack && t <= last + slack : last > from[3] - slack);
            if (hit && ok) {
                const unsigned voxel = h.slot - MALPHAS_SWARM_CPU_RESERVE;
                const float facing = h.normal[0]*dir[0] + h.normal[1]*dir[1] + h.normal[2]*dir[2];
                ok = voxel < N && facing < 0 && fabsf(cube_t(&s->xform[voxel], 0, from, dir) - t) < slack;
            }
            if (!ok) {
                fprintf(stderr, "%s: ray %u from %g %g %g to %g %g %g slot=%u occluded=%u t=%g, expected %g to %g\n", cases[k].name, i,
                        from[0], from[1], from[2], dir[0], dir[1], dir[2], h.slot, h.occluded, t, first, last);
                return 1;
            }
            met += (unsigned)hit;
        }
        printf("%s: %u of %u rays meet a voxel\n", cases[k].name, met, (unsigned)Rays);
        if (met < Rays/16 || met == Rays) return 1;
    }

    /* A cell holds two voxels. Of three, the ones that fill most of it stay. The fourth is out of the window. */
    put(s, 0, 0.5f, 0.5f, 0.5f, 0.5f);
    put(s, 1, 0.9f, 0.5f, 0.5f, 0.5f);
    put(s, 2, 0.7f, 0.5f, 0.5f, 0.5f);
    put(s, 3, 1.0f, -9.5f, 0.5f, 0.5f);
    s->meta[1].flags = s->meta[3].flags = MALPHAS_VOXEL_META_FLAG_EMISSIVE;
    push.build.cell = 1;
    push.build.count = 4;
    memset(push.build.origin, 0, sizeof(push.build.origin));
    memset(s->grid, 0, sizeof(s->grid));
    push.trace = 0;
    dispatch(&push, 1, 1, 1);
    const uint32_t *pair = s->grid + MALPHAS_VOXEL_GRID_CELLS/4;
    printf("crowded cell: voxels %u and %u, lost=%u\n", pair[0] & 0x1FFFFF, pair[1] & 0x1FFFFF, s->grid[6]);
    if ((pair[0] & 0x1FFFFF) != 2 || (pair[1] & 0x1FFFFF) != 3 || s->grid[6] != 1) return 1;
    printf("lamps=%u, the first is voxel %u\n", s->grid[7], s->grid[MALPHAS_VOXEL_GRID_LAMPS/4]);
    if (s->grid[7] != 1 || s->grid[MALPHAS_VOXEL_GRID_LAMPS/4] != 1) return 1;

    s->ext[47] = 0; /* No voxel pool. */
    push.trace = 1;
    dispatch(&push, Rays/64, 1, 1);
    for (unsigned i = 0; i < Rays; ++i) if (s->hits[i].slot != UINT32_MAX || s->hits[i].occluded) return 1;
    puts("PASS voxel grid vs every cube");
    return 0;
}
