/* Run the shipping cs_sirius_invalidate on both sides of the dirty-box limit. */
#include "vk_internal.h"
#include "probe_dispatch.h"
#include <stdio.h>
#include <string.h>

enum { Cells = 128, Samples = 100, Cap = 4, Age = 7 };
typedef struct {
    SiriusGlobalsGPU globals;
    DirtyWorldAabb boxes[DIRTY_AABB_CAPACITY];
    MalphasLightGuideCell cells[Cells];
} Scene;
const size_t scene_bytes = sizeof(Scene);
const uint32_t push_bytes = sizeof(FramePushConstants128GPU);

int probe_scene(void *mapped, uint64_t address, ProbeDispatch dispatch) {
    Scene *s = mapped;
    memset(s, 0, sizeof(*s));
    s->globals.bda_dirty_aabbs = address + offsetof(Scene, boxes);
    s->globals.base_cell_size = 1.0f;
    s->globals.total_cell_count = Cells;
    s->globals.invalidation_sample_cap = Cap;
    /* All the boxes are far away but the last one that fits. It ends at x = 0.5, and the shader widens it by 1.5 m. */
    for (unsigned i = 0; i < DIRTY_AABB_CAPACITY; ++i) {
        const float x = i == DIRTY_AABB_CAPACITY - 1u ? 0.0f : 1e6f;
        s->boxes[i] = (DirtyWorldAabb){x, 0, 0, i, x + 0.5f, 0.5f, 0.5f, 1};
    }
    const FramePushConstants128GPU push = {.bda_sirius_globals=address, .bda_light_guides=address+offsetof(Scene,cells),
        .light_guide_bucket_mask=Cells/4 - 1};

    static const struct { uint32_t boxes; unsigned decayed; } cases[] = {
        {DIRTY_AABB_CAPACITY, 3},             /* the cells that start at x = 0, 1 and 2 */
        {DIRTY_AABB_CAPACITY + 1u, Cells - 1} /* one box is missing, so every cell in use */
    };
    for (unsigned k = 0; k < sizeof(cases)/sizeof(cases[0]); ++k) {
        for (unsigned i = 0; i < Cells; ++i) { /* One cell per metre along x. The last one is empty. */
            const uint64_t key = i == Cells - 1 ? 0 : (uint64_t)i << 46 | 1u;
            s->cells[i] = (MalphasLightGuideCell){.key=key, .sample_count=Samples, .frame_age=Age};
        }
        s->globals.dirty_aabb_count = cases[k].boxes;
        dispatch(&push, Cells/64, 1, 1);
        unsigned decayed = 0;
        for (unsigned i = 0; i < Cells; ++i) {
            const uint32_t want = i < cases[k].decayed ? Cap : Samples;
            if (s->cells[i].sample_count != want || s->cells[i].frame_age != Age) {
                fprintf(stderr, "boxes=%u cell=%u samples=%u age=%u, expected %u and %u\n", cases[k].boxes, i,
                        s->cells[i].sample_count, s->cells[i].frame_age, want, (unsigned)Age);
                return 1;
            }
            decayed += s->cells[i].sample_count == Cap;
        }
        printf("boxes=%u decayed=%u of %u\n", cases[k].boxes, decayed, (unsigned)Cells);
    }
    puts("PASS dirty-box limit of the guide");
    return 0;
}
