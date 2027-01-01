/* Compare the shipping software guide queries with and without their spatial index. */
#include "vk_internal.h"
#include "vk_guide_bvh.h"
#include "probe_dispatch.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

enum { N = 4097, Rays = 256, ScanSlots = 8192 /* GUIDE_SCAN_SLOTS */, CascadeVoxels = 128*128*128 };
typedef uint32_t Results[Rays][8];
typedef struct {
    SiriusGlobalsGPU globals;
    InstanceSurfaces surfaces;
    GpuInstanceXform xform[ScanSlots+1];
    GpuInstanceMeta meta[ScanSlots+1];
    GpuMeshAsset asset[2];
    GpuMeshBounds32 bounds[2];
    uint32_t clipmap[16]; /* SdfClipmapHeader64. While its flags are zero, marches meet nothing. */
    int8_t distance[3][CascadeVoxels];
    uint16_t nearest[3][CascadeVoxels];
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
    s->globals.pad[3] = N;
    FramePushConstants128GPU push = {.bda_sirius_globals=address, .bda_instances=address+offsetof(Scene,xform),
        .bda_inst_meta=address+offsetof(Scene,meta), .bda_mesh_assets=address+offsetof(Scene,asset),
        .bda_pick_readback=address+offsetof(Scene,results)};

    // Keep the ECS map fixed while ownership of its slot changes.
    enum { Entity = 7, Slot = 140 };
    place(s, Slot, 0, 0, 0, 0);
    s->globals.flags = SCENE_HAS_ENTITY_SLOTS;
    s->globals.active_instance_count = Slot + 1;
    s->surfaces.draws[0].slot = Slot + 1;
    s->surfaces.draws[Entity].slot = Slot;
    push.fb_width = Entity;
    push.pad[0] = Slot + 1;
    for (unsigned owner = Entity; owner <= Entity + 1; ++owner) {
        s->meta[Slot].entity_id = owner;
        dispatch(&push, 1, 1, 1);
        printf("ecs=%u owner=%u mapped=%u\n", push.fb_width, owner, s->results[0][4]);
        if (s->results[0][4] != (owner == Entity ? Slot : UINT32_MAX)) return 1;
    }

    /* Ray 0 starts at z = -2 and goes to +z. Both sides of a wall, a box, and a box around the start. */
    static const struct { float lo, hi, z; uint32_t open_faces, hit; float at, normal; } boxes[] = {
        {0, 0, 0, 63u ^ 16u, 1, 0, -1}, {0, 0, 0, 63u ^ 32u, 1, 0, 1}, {-.5f, .5f, 0, 0, 1, -.35f, -1},
        {-.5f, .5f, 0, 16u, 1, .35f, 1}, {-.5f, .5f, 0, 16u | 32u, 0, 0, 0}, {-.5f, .5f, -2, 0, 1, -1.65f, 1},
        {-.5f, .5f, 0, MALPHAS_MESH_HULL, 1, -.35f, -1}, {-.5f, .5f, -2, MALPHAS_MESH_HULL, 0, 0, 0},
    };
    for (unsigned k = 0; k < sizeof(boxes)/sizeof(boxes[0]); ++k) {
        s->bounds[0] = (GpuMeshBounds32){{-.5f,-.5f,boxes[k].lo},0,{.5f,.5f,boxes[k].hi},boxes[k].open_faces};
        place(s, Slot, 0, 0, 0, boxes[k].z);
        dispatch(&push, 1, 1, 1);
        float at, normal;
        memcpy(&at, &s->results[0][3], sizeof(at));
        memcpy(&normal, &s->results[0][7], sizeof(normal));
        printf("box=%u shadow=%u hit=%u at=%g normal=%g\n", k, s->results[0][0], s->results[0][1], at, normal);
        if (s->results[0][0] != boxes[k].hit || s->results[0][1] != (boxes[k].hit ? Slot : UINT32_MAX)) return 1;
        if (fabsf(at - boxes[k].at) > 1e-5f || fabsf(normal - boxes[k].normal) > 1e-5f) return 1;
    }
    s->bounds[0] = (GpuMeshBounds32){{-.5f,-.5f,-.5f},0,{.5f,.5f,.5f},0};

    /* Without an index, one slot more than ScanSlots turns the scan into a march. The box at z = 40 is past the clipmap. */
    enum { Ball = Slot + 1 }; /* The instance that the second cascade names. A sphere is not exact, so the field decides. */
    static const struct { uint32_t slots; float range; int8_t second; uint16_t closest; uint32_t shadow, hit; } fields[] = {
        {ScanSlots, 4.0f, 127, Ball, 1, Slot},              /* a scan reaches any distance */
        {ScanSlots + 1, 4.0f, 127, Ball, 0, UINT32_MAX},    /* leaves the clipmap */
        {ScanSlots + 1, 4.0f, -127, Ball, 1, Ball},         /* meets the second cascade, which is solid */
        {ScanSlots + 1, 0.5f, -127, Ball, 0, UINT32_MAX},   /* runs out of steps before it */
        {ScanSlots + 1, 4.0f, -127, 0xffff, 1, UINT32_MAX}, /* meets it where no instance is close */
    };
    const float voxel = MALPHAS_SDF_BASE_VOXEL_M;
    place(s, Slot, 0, 0, 0, 40);
    place(s, Ball, 1, 1000, 0, 0);
    memset(s->distance, 127, sizeof(s->distance));
    memset(s->nearest, 0xff, sizeof(s->nearest));
    memcpy(&s->clipmap[3], &voxel, sizeof(voxel));
    s->clipmap[10] = 1; /* flags */
    push.bda_sdf_clipmap = address + offsetof(Scene, clipmap);
    for (unsigned k = 0; k < sizeof(fields)/sizeof(fields[0]); ++k) {
        memcpy(&s->clipmap[6], &fields[k].range, sizeof(float)); /* range_voxels */
        memset(s->distance[1], fields[k].second, CascadeVoxels);
        for (unsigned i = 0; i < CascadeVoxels; ++i) s->nearest[1][i] = fields[k].closest;
        push.pad[0] = fields[k].slots;
        dispatch(&push, 1, 1, 1);
        printf("field=%u slots=%u shadow=%u hit=%u\n", k, push.pad[0], s->results[0][0], s->results[0][1]);
        if (s->results[0][0] != fields[k].shadow || s->results[0][1] != fields[k].hit) return 1;
    }
    memset(s->clipmap, 0, sizeof(s->clipmap));
    push.bda_sdf_clipmap = 0;

    s->globals.flags = 0;
    s->globals.active_instance_count = N;
    static const unsigned slots[] = {47, 48, 140, 4095, 4096, 4096, 4096, 140, 140, 140, 140};
    for (unsigned k = 0; k < sizeof(slots)/sizeof(slots[0]); ++k) {
        unsigned target = slots[k];
        for (unsigned i = 0; i < N; ++i) {
            if (k == 8 || k == 10) place(s, i, i%2, (float)(i%31)-15, (float)((i/31)%31)-15, 5+(float)(i/961));
            else place(s, i, 0, 1000+(float)i, 0, 0);
        }
        place(s, target, k%2, 0, 0, 0);
        if (k == 9) s->meta[target].flags |= 16u; /* INSTANCE_EMPTY_COVERAGE */
        if (k == 7) place(s, 48, 1, 0, 0, 0);
        if (k == 10) { /* Boxes that need a volume end the walk, so they come after the spheres. */
            s->asset[0].volume_bda = address;
            push.bda_sdf_clipmap = address + offsetof(Scene, clipmap);
        }
        if (!malphas_guide_build(s->nodes, s->records, N, s->bounds, 2, k == 10 ? (const uint8_t[]){2, 1} : NULL)) return 1;
        push.pad[0] = k == 5 ? N-1 : N;
        push.cursor_packed_xy = k == 6 ? target : UINT32_MAX;
        push.fb_width = target + 1;
        Results reference;
        for (unsigned indexed = 0; indexed <= 1; ++indexed) {
            uint64_t index = indexed ? address+offsetof(Scene,nodes) : 0;
            memcpy(push.pad+1, &index, sizeof(index));
            memset(s->results, 0xcc, sizeof(Results));
            dispatch(&push, Rays/64, 1, 1);
            if (!indexed) memcpy(reference, s->results, sizeof(Results));
        }
        unsigned expected = k == 5 || k == 6 || k == 9 ? UINT32_MAX : k == 7 ? 48 : k == 10 ? 1441 : target;
        uint32_t *r = s->results[0];
        printf("case=%u target=%u id=%u seeded=%u shadow=%u hit=%u mapped=%u leaves=%u\n",
               k,target,push.fb_width,push.pad[0],r[0],r[1],r[4],r[6]);
        if (r[0] != (expected != UINT32_MAX) || r[1] != expected || r[4] != (k == 5 ? UINT32_MAX : target)) return 1;
        if (r[5] != 256u || reference[0][6] != push.pad[0]) return 1;
        if (k < 7 && r[6] != (k == 5 ? 0u : 1u)) return 1;
        for (unsigned i = 0; i < Rays; ++i) if (memcmp(reference[i],s->results[i],6*sizeof(uint32_t))) {
            fprintf(stderr,"mismatch at ray %u, linear=%u indexed=%u\n",i,reference[i][1],s->results[i][1]);
            return 1;
        }
    }
    // Every slot once, those of the spheres first.
    static unsigned char seen[N];
    unsigned listed = 0;
    for (unsigned i = 0; i < 2*N-1; ++i) {
        unsigned slot = s->nodes[i].slot;
        if (slot == UINT32_MAX) continue;
        if (slot >= N || seen[slot]++ || (s->records[slot].mesh_id == 1) != (listed < N/2)) return 1;
        ++listed;
    }
    if (s->nodes[0].escape != 2*N-1 || listed != N) return 1;
    // A mesh that is not solid leaves the tree, and its slots with it.
    if (!malphas_guide_build(s->nodes, s->records, N, s->bounds, 2, (const uint8_t[]){0, 1})) return 1;
    unsigned leaves = 0, solid = 0;
    for (unsigned i = 0; i < N; ++i) solid += s->records[i].mesh_id == 1;
    for (unsigned i = 0; i < s->nodes[0].escape; ++i) {
        if (s->nodes[i].slot == UINT32_MAX) continue;
        ++leaves;
        if (s->records[s->nodes[i].slot].mesh_id != 1) return 1;
    }
    printf("solid=%u leaves=%u\n", solid, leaves);
    if (!solid || leaves != solid) return 1;
    s->records[N-1].world[0] = NAN;
    if (malphas_guide_build(s->nodes, s->records, N, s->bounds, 2, NULL)) return 1;
    puts("PASS guide BVH vs full scan");
    return 0;
}
