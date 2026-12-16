/* GPU regression test: use the PAL's actual BDA and push-constant layouts. */
#include "vk_internal.h"
#include "probe_dispatch.h"
#include <stdio.h>
#include <string.h>

enum { N = 513, Dim = MALPHAS_SDF_CLIPMAP_DIM, Start = 64, Slices = 16, Plane = Dim * Dim };
typedef struct {
    uint32_t header[16];
    int8_t voxels[3][Dim*Plane];
    GpuInstanceXform xform[N];
    GpuInstanceMeta meta[N];
    GpuMeshAsset asset[7];
    GpuMeshBounds32 bounds;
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
        .base_voxel_size=.125f, .slice_start=Start, .slice_count=Slices, .frame_index=7};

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
        dispatch(&push, 4, 16, 3 * push.slice_count);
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
        int bad = changed || invalid || s->header[4] != Dim || s->header[5] != 3 ||
                  s->header[9] != push.active_instances || s->header[10] != 1;
        for (int j = 0; j < 3; ++j) bad |= p[-3*j] != cases[t].samples[j];
        printf("%-11s x64,61,58=%4d,%4d,%4d  changed=%u/%zu unwritten=%u %s\n",
               cases[t].name,p[0],p[-3],p[-6],changed,sizeof(reference),invalid,bad?"FAIL":"PASS");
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
        dispatch(&push, 4, 16, 3 * push.slice_count);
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
    return failures != 0;
}
