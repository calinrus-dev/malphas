/* Compare the shipping software guide queries with and without their spatial index. */
#include "vk_internal.h"
#include "vk_guide_bvh.h"
#include "probe_dispatch.h"
#include <stdio.h>
#include <string.h>

enum { N = 4097, Rays = 256 };
typedef uint32_t Results[Rays][7];
typedef struct {
    GpuInstanceXform xform[N];
    GpuInstanceMeta meta[N];
    GpuMeshAsset asset[2];
    GpuMeshBounds32 bounds[2];
    GuideNode32 nodes[2*N-1];
    MinstRecord64 records[N];
    Results results;
} Scene;
const size_t scene_bytes = sizeof(Scene);
const uint32_t push_bytes = sizeof(FramePushConstants128GPU);

static void place(Scene *s, unsigned i, unsigned mesh, float x, float y, float z) {
    // Rotated, non-uniformly scaled proxy. MINST stores rows and the GPU stores columns.
    s->records[i] = (MinstRecord64){.world={0,-1,0,x, 1.5f,0,0,y, 0,0,.7f,z}, .mesh_id=mesh};
    s->xform[i] = (GpuInstanceXform){{0,1.5f,0, -1,0,0, 0,0,.7f, x,y,z}, {x,y,z,1.5f}};
    s->meta[i] = (GpuInstanceMeta){mesh, i+7, i+1, 1u | s->bounds[mesh].proxy_flags};
}

int probe_scene(void *mapped, uint64_t address, ProbeDispatch dispatch) {
    Scene *s = mapped;
    memset(s, 0, sizeof(*s));
    s->bounds[0] = (GpuMeshBounds32){{-.5f,-.5f,-.5f},0,{.5f,.5f,.5f},0};
    s->bounds[1] = s->bounds[0];
    s->bounds[1].proxy_flags = MALPHAS_MESH_SPHERE_PROXY;
    for (unsigned i = 0; i < 2; ++i)
        s->asset[i].meshlet_bounds_bda = address + offsetof(Scene, bounds) + i * sizeof(GpuMeshBounds32);
    FramePushConstants128GPU push = {.bda_instances=address+offsetof(Scene,xform),
        .bda_inst_meta=address+offsetof(Scene,meta), .bda_mesh_assets=address+offsetof(Scene,asset),
        .bda_pick_readback=address+offsetof(Scene,results)};
    static const unsigned slots[] = {47, 48, 140, 4095, 4096, 4096, 4096, 140, 140, 140};
    for (unsigned k = 0; k < sizeof(slots)/sizeof(slots[0]); ++k) {
        unsigned target = slots[k];
        for (unsigned i = 0; i < N; ++i) {
            if (k == 8) place(s, i, i%2, (float)(i%31)-15, (float)((i/31)%31)-15, 5+(float)(i/961));
            else place(s, i, 0, 1000+(float)i, 0, 0);
        }
        place(s, target, k%2, 0, 0, 0);
        s->meta[target].entity_id = 123456;
        if (k == 9) s->meta[target].flags |= 16u; /* INSTANCE_EMPTY_COVERAGE */
        if (k == 7) place(s, 48, 1, 0, 0, 0);
        if (!malphas_guide_build(s->nodes, s->records, N, s->bounds, 2)) return 1;
        push.pad[0] = k == 5 ? N-1 : N;
        push.cursor_packed_xy = k == 6 ? target : UINT32_MAX;
        push.fb_width = 123456;
        Results reference;
        for (unsigned indexed = 0; indexed <= 1; ++indexed) {
            uint64_t index = indexed ? address+offsetof(Scene,nodes) : 0;
            memcpy(push.pad+1, &index, sizeof(index));
            memset(s->results, 0xcc, sizeof(Results));
            dispatch(&push, Rays/64, 1, 1);
            if (!indexed) memcpy(reference, s->results, sizeof(Results));
        }
        unsigned expected = k == 5 || k == 6 || k == 9 ? UINT32_MAX : k == 7 ? 48 : target;
        uint32_t *r = s->results[0];
        printf("case=%u target=%u seeded=%u shadow=%u hit=%u mapped=%u leaves=%u\n",
               k,target,push.pad[0],r[0],r[1],r[4],r[6]);
        if (r[0] != (expected != UINT32_MAX) || r[1] != expected || r[4] != (k == 5 ? UINT32_MAX : target)) return 1;
        if (r[5] != (k == 5 ? 0u : 4096u) || reference[0][6] != push.pad[0]) return 1;
        if (k < 7 && r[6] != (k == 5 ? 0u : 1u)) return 1;
        for (unsigned i = 0; i < Rays; ++i) if (memcmp(reference[i],s->results[i],6*sizeof(uint32_t))) {
            fprintf(stderr,"mismatch at ray %u, linear=%u indexed=%u\n",i,reference[i][1],s->results[i][1]);
            return 1;
        }
    }
    s->records[N-1].world[0] = NAN;
    if (malphas_guide_build(s->nodes, s->records, N, s->bounds, 2)) return 1;
    puts("PASS guide BVH vs full scan");
    return 0;
}
