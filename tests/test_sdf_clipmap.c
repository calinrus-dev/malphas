/* GPU regression test: use the PAL's actual BDA and push-constant layouts. */
#include "vk_internal.h"
#include "probe_dispatch.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

enum { N = 513, Dim = MALPHAS_SDF_CLIPMAP_DIM, Start = 64, Slices = 16, Plane = Dim * Dim };
typedef struct {
    uint32_t header[16];
    int8_t voxels[3][Dim*Plane];
    uint16_t closest[3][Dim*Plane];
    GpuInstanceXform xform[N];
    GpuInstanceMeta meta[N];
    GpuMeshAsset asset[7];
    GpuMeshBounds32 bounds;
    uint32_t vol_header[8];
    uint8_t vol_cells[512];
} Scene;
_Static_assert(offsetof(Scene, xform) == MALPHAS_SDF_CLIPMAP_BYTES, "clipmap layout");
const uint32_t push_bytes = sizeof(SdfUpdatePush64GPU);
const size_t scene_bytes = sizeof(Scene);

static void box(Scene *s, unsigned i, float x) {
    // At (64,84,64), cascade zero samples (1,41,1)/16. Store the affine map by columns.
    s->xform[i] = (GpuInstanceXform){{1,0,0, 0,1,0, 0,0,1, x,2.5625f,.0625f}, {x,2.5625f,.0625f,.65f}};
    s->meta[i] = (GpuInstanceMeta){.entity_id=i+1, .flags=1};
}

int probe_scene(void *mapped, uint64_t address, ProbeDispatch dispatch) {
    Scene *s = mapped;
    memset(s, 0, sizeof(*s));
    for (int i = 0; i < 7; ++i) s->asset[i].meshlet_bounds_bda = address + offsetof(Scene, bounds);
    s->bounds = (GpuMeshBounds32){{-.375f,-.375f,-.375f},0,{.375f,.375f,.375f},0};
    SdfUpdatePush64GPU push = {.bda_sdf_clipmap=address, .bda_instances=address+offsetof(Scene,xform),
        .bda_inst_meta=address+offsetof(Scene,meta), .bda_mesh_assets=address+offsetof(Scene,asset),
        .base_voxel_size=.125f, .slice_start=Start, .slice_count=Slices, .slice_axis=2};

    enum { Empty, Excluded, Sparse, Dense };
    static const struct { const char *name; int kind, index, samples[3]; } cases[] = {
        {"empty",     Empty,    -1, {127,127,127}},
        {"excluded",  Excluded, -1, {127,127,127}},
        {"sparse-0",  Sparse,    0, {-48,0,48}},
        {"sparse-47", Sparse,   47, {-48,0,48}},
        {"sparse-48", Sparse,   48, {-48,0,48}},
        {"sparse-512",Sparse,  512, {-48,0,48}},
        {"dense-0",   Dense,     0, {-48,0,48}},
        {"dense-512", Dense,   512, {-48,0,48}},
    };
    static int8_t reference[3][Slices*Plane];
    int failures = 0;
    for (size_t t = 0; t < sizeof(cases)/sizeof(cases[0]); ++t) {
        const int kind = cases[t].kind, index = cases[t].index;
        const int baseline = index == 0;
        push.active_instances = kind == Empty ? 0 : kind == Excluded ? 2 : N;
        for (unsigned i = 0; i < push.active_instances; i++)
            box(s, i, kind == Dense ? .3125f : 1000.f);
        if (index >= 0) box(s,index,.0625f);
        if (kind == Excluded) {
            box(s,0,.0625f); s->meta[0].flags = 0;
            box(s,1,.0625f); s->meta[1].entity_id |= 0x40000000u;
        }
        memset(s->header, 0, sizeof(s->header));
        memset(s->voxels, 0x80, sizeof(s->voxels)); // -128 is outside SNORM quantizer output.
        dispatch(&push, 32, 16, 3 * Slices / 8);
        unsigned changed = 0, invalid = 0;
        for (int c = 0; c < 3; c++) {
            const int8_t *bytes = &s->voxels[c][Start*Plane];
            if (kind == Empty) memset(reference[c], 127, sizeof(reference[c]));
            else if (baseline) memcpy(reference[c], bytes, sizeof(reference[c]));
            for (size_t i = 0; i < sizeof(reference[c]); i++) {
                changed += bytes[i] != reference[c][i];
                invalid += bytes[i] == -128;
            }
        }
        const int8_t *p = &s->voxels[0][Start*Plane+84*Dim+64];
        const unsigned slot = s->closest[0][Start*Plane+84*Dim+64];
        int bad = changed || invalid || slot != (index < 0 ? 0xFFFFu : (unsigned)index) || s->header[4] != Dim || s->header[5] != 3 ||
                  s->header[9] != push.active_instances || s->header[10] != 1;
        for (int j = 0; j < 3; ++j) bad |= p[-3*j] != cases[t].samples[j];
        printf("%-11s x64,61,58=%4d,%4d,%4d  slot=%u changed=%u/%zu unwritten=%u %s\n",
               cases[t].name,p[0],p[-3],p[-6],slot,changed,sizeof(reference),invalid,bad?"FAIL":"PASS");
        failures += bad;
    }
    // Identical boxes must keep the same proxy at the former studio thresholds.
    static const struct { unsigned mesh, count, flags; int center; } proxies[] = {
        {6,17,0,-48}, {6,16,0,-48}, {5,17,0,-48}, {5,16,0,-48}, {1,17,0,-48}, {1,16,0,-48},
        {6,17,MALPHAS_MESH_SPHERE_PROXY,-64}, {6,17,MALPHAS_MESH_SKYLIGHT,127},
    };
    for (size_t t = 0; t < sizeof(proxies)/sizeof(proxies[0]); ++t) {
        push.active_instances = proxies[t].count;
        for (unsigned i = 0; i < push.active_instances; i++) box(s,i,i ? 1000.f : .0625f);
        s->meta[0].mesh_asset_id = proxies[t].mesh;
        s->meta[0].flags |= proxies[t].flags;
        memset(s->voxels, 0x80, sizeof(s->voxels));
        dispatch(&push, 32, 16, 3 * Slices / 8);
        int center = s->voxels[0][Start*Plane+84*Dim+64];
        int bad = center != proxies[t].center;
        for (int c = 0; c < 3; c++) {
            const int8_t *bytes = &s->voxels[c][Start*Plane];
            if (t == 0) memcpy(reference[c], bytes, sizeof(reference[c]));
            if (!proxies[t].flags && memcmp(reference[c], bytes, sizeof(reference[c]))) bad = 1;
        }
        printf("mesh=%u count=%u flags=%u center=%d %s\n",proxies[t].mesh,proxies[t].count,
               proxies[t].flags,center,bad?"FAIL":"PASS");
        failures += bad;
    }
    // A box of 6 x 0.375 x 3 m, turned: every voxel holds its distance in metres, or as thick as a voxel if it is thinner.
    s->xform[0] = (GpuInstanceXform){{4.8f,0,-6.4f, 0,.5f,0, 3.2f,0,2.4f, 0,0,0}, {0,0,0,3.4f}};
    s->meta[0] = (GpuInstanceMeta){.entity_id=1, .flags=1};
    push.active_instances = 1; push.slice_start = 0; push.slice_count = Dim;
    dispatch(&push, 32, 16, 3 * Dim / 8);
    unsigned off = 0;
    for (int c = 0; c < 3; c++) for (int i = 0; i < Dim*Plane; i++) {
        const float v = .125f * (float)(1 << c), half[3] = {3, fmaxf(.1875f, .5f * v), 1.5f};
        const float p[3] = {((float)(i % Dim) - 63.5f) * v, ((float)(i / Dim % Dim) - 63.5f) * v, ((float)(i / Plane) - 63.5f) * v};
        const float at[3] = {.6f * p[0] - .8f * p[2], p[1], .8f * p[0] + .6f * p[2]};
        float out = 0, in = -1e9f;
        for (int k = 0; k < 3; k++) {
            const float q = fabsf(at[k]) - half[k];
            out += fmaxf(q, 0) * fmaxf(q, 0);
            in = fmaxf(in, q);
        }
        const float want = fminf(fmaxf((sqrtf(out) + fminf(in, 0)) / (8 * v), -1), 1) * 127;
        off += fabsf((float)s->voxels[c][i] - want) > 1;
    }
    printf("stretched box: %u voxels off by more than a step %s\n", off, off ? "FAIL" : "PASS");
    failures += off != 0;
    push.slice_start = Start; push.slice_count = Slices;
    // Filling the slab that a 2 m move exposes must leave the same bytes as a rebuild around the new center.
    static int8_t moved[3][Dim*Plane];
    static uint16_t moved_closest[3][Dim*Plane];
    push.active_instances = N;
    for (unsigned i = 0; i < N; i++) {
        box(s,i,(float)(i % 17) * 4.f - 32.f);
        s->xform[i].bound_sphere[1] = s->xform[i].world_rel_cam[7] = (float)(i % 7) * 9.f - 27.f;
        s->xform[i].bound_sphere[2] = s->xform[i].world_rel_cam[11] = (float)(i % 11) * 6.f - 30.f;
    }
    for (int m = 0; m < 6; ++m) {
        const int axis = m / 2, forward = m % 2;
        push.slice_axis = 2; push.slice_start = 0; push.slice_count = Dim;
        push.origin[0] = -4.f; push.origin[1] = 6.f; push.origin[2] = 34.f;
        dispatch(&push, 32, 16, 3 * Dim / 8);
        push.origin[axis] += forward ? 2.f : -2.f;
        push.slice_axis = axis; push.slice_start = forward ? Dim - Slices : 0; push.slice_count = Slices;
        unsigned groups[3] = {32, 16, 16};
        groups[axis] = groups[axis] * Slices / Dim;
        dispatch(&push, groups[0], groups[1], 3 * groups[2]);
        memcpy(moved, s->voxels, sizeof(moved));
        memcpy(moved_closest, s->closest, sizeof(moved_closest));
        push.slice_axis = 2; push.slice_start = 0; push.slice_count = Dim;
        dispatch(&push, 32, 16, 3 * Dim / 8);
        unsigned differ = 0, near = 0;
        for (int c = 0; c < 3; c++) for (int i = 0; i < Dim*Plane; i++) {
            differ += moved[c][i] != s->voxels[c][i] || moved_closest[c][i] != s->closest[c][i];
            near += s->voxels[c][i] < 127;
        }
        printf("move axis=%d %+d m: %u voxels differ from a rebuild, %u near geometry %s\n",
               axis, forward ? 2 : -2, differ, near, differ || !near ? "FAIL" : "PASS");
        failures += differ || !near;
    }
    // Mesh volume whose box is farther than a competing box (0.12 m > 0.10 m) still wins after -0.5*max(vsize, cell).
    memset(s->vol_header, 0, sizeof(s->vol_header));
    const float vol_origin[3] = {-1.0f, -1.0f, -1.0f};
    const float vol_cell = 0.25f;
    memcpy(&s->vol_header[0], vol_origin, sizeof(vol_origin));
    memcpy(&s->vol_header[3], &vol_cell, sizeof(vol_cell));
    s->vol_header[4] = 8u; s->vol_header[5] = 8u; s->vol_header[6] = 8u; s->vol_header[7] = 0u;
    memset(s->vol_cells, 16, sizeof(s->vol_cells));
    s->asset[0].volume_bda = 0ULL;
    s->asset[1].volume_bda = address + offsetof(Scene, vol_header);
    // Voxel (64,64,64) at origin 0 is at (0.0625, 0.0625, 0.0625). Box 0 is at d=0.10 m, box 1 at d=0.12 m.
    s->xform[0] = (GpuInstanceXform){{1,0,0, 0,1,0, 0,0,1, 0.5375f,0.0625f,0.0625f}, {0.5375f,0.0625f,0.0625f,0.8f}};
    s->meta[0]  = (GpuInstanceMeta){.mesh_asset_id=0u, .entity_id=1u, .flags=1u};
    s->xform[1] = (GpuInstanceXform){{1,0,0, 0,1,0, 0,0,1, -0.4325f,0.0625f,0.0625f}, {-0.4325f,0.0625f,0.0625f,1.0f}};
    s->meta[1]  = (GpuInstanceMeta){.mesh_asset_id=1u, .entity_id=2u, .flags=1u};
    push.origin[0] = 0.f; push.origin[1] = 0.f; push.origin[2] = 0.f;
    push.active_instances = 2u; push.slice_axis = 2u; push.slice_start = Start; push.slice_count = Slices;
    dispatch(&push, 32, 16, 3 * Slices / 8);
    const int8_t v_q = s->voxels[0][Start*Plane+64*Dim+64];
    const unsigned v_slot = s->closest[0][Start*Plane+64*Dim+64];
    const int vol_bad = (v_slot != 1u || v_q >= 10);
    printf("mesh-vol shift: q=%d slot=%u %s\n", v_q, v_slot, vol_bad ? "FAIL" : "PASS");
    failures += vol_bad;
    return failures != 0;
}
