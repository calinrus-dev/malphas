/* Mesh pool totals: crafted packs must not wrap the 32-bit vertex and index offsets. Distance volumes of meshes. */
#include "../pal/vk_mesh.c"
#include "pal_glb.h"

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, #cond);     \
            return 1;                                                             \
        }                                                                         \
    } while (0)

static VkDeviceSize g_sizes[5];
static uint32_t g_requests;
static int g_backed; /* host memory stands in for the GPU buffers */

/* Record the vertex, attribute and index requests, then fail before anything is mapped. */
int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, VkFlags preferred_props,
    VkFlags fallback_props, uint32_t map_it, BdaBuffer* out
) {
    (void)r; (void)usage; (void)preferred_props; (void)fallback_props; (void)map_it;
    if (g_backed) {
        out->mapped = calloc(1u, (size_t)size);
        out->bda = (uint64_t)(uintptr_t)out->mapped;
        out->size = size;
        return out->mapped ? 0 : -1;
    }
    g_sizes[g_requests++] = size;
    return g_requests < 3u ? 0 : -1;
}
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) { (void)r; free((void*)(uintptr_t)b->bda); memset(b, 0, sizeof(*b)); }
int32_t malphas_vk_tex_load_from_mpak(
    MalphasVkRenderer* r, const MalphasMpakView* mpak, uint32_t material_count,
    GpuMaterialTexInfo16* out_tex_info, uint32_t* out_emission
) {
    (void)r; (void)mpak; (void)material_count; (void)out_tex_info; (void)out_emission;
    return g_backed ? 0 : -1;
}
int32_t malphas_vk_tex_check_mpak(const MalphasMpakView* mpak, uint32_t material_count) {
    (void)mpak; (void)material_count;
    return 0;
}
int32_t malphas_mtex_parse(const uint8_t* data, size_t size, MalphasMtexView* out) { (void)data; (void)size; (void)out; return -1; }
void malphas_vk_tex_destroy_all(MalphasVkRenderer* r) { (void)r; }
int32_t malphas_vk_skin_load_from_mpak(MalphasVkRenderer* r, const MalphasMpakView* mpak) { (void)r; (void)mpak; return -1; }
void malphas_vk_skin_unload(MalphasVkRenderer* r) { (void)r; }
void malphas_vk_sirius_rebuild_emissive_table(MalphasVkRenderer* r) { (void)r; }
int32_t malphas_vk_rt_rebuild_blas(MalphasVkRenderer* r) { (void)r; return -1; }
int32_t stolas_job_pool_init_with_threads(uint32_t threads) { (void)threads; return 0; }
uint32_t stolas_job_pool_worker_count(void) { return 1u; }
void stolas_job_pool_dispatch(void* fn, void* ctx, uint32_t count, uint32_t grain) {
    MalphasJobFn job; memcpy(&job, &fn, sizeof(job));
    job(ctx, 0u, count, grain);
}

/* Two triangles for each face of a box, facing outward or into the room. */
static uint32_t box_shell(const float size[3], int inward, float pos[72], uint32_t idx[36]) {
    for (uint32_t face = 0u; face < 6u; ++face) {
        const uint32_t k = face / 2u, side = face & 1u, flip = side ^ (uint32_t)inward;
        for (uint32_t c = 0u; c < 4u; ++c) {
            float* p = pos + (face * 4u + c) * 3u;
            p[k]             = side ? size[k] : 0.0f;
            p[(k + 1u) % 3u] = (c == 1u || c == 2u) ? size[(k + 1u) % 3u] : 0.0f;
            p[(k + 2u) % 3u] = c >= 2u ? size[(k + 2u) % 3u] : 0.0f;
        }
        const uint32_t corner[6] = { 0u, flip ? 1u : 2u, flip ? 2u : 1u, 0u, flip ? 2u : 3u, flip ? 3u : 2u };
        for (uint32_t i = 0u; i < 6u; ++i) idx[face * 6u + i] = face * 4u + corner[i];
    }
    return 36u;
}

static int check_mesh_volumes(void) {
    const float size[3] = { 4.0f, 3.0f, 5.0f };
    float pos[72], lo[3], hi[3];
    uint32_t idx[36], open;
    uint32_t n = box_shell(size, 0, pos, idx);
    for (uint32_t face = 0u; face < 6u; ++face) { /* a wall has one side */
        CHECK(mesh_volume_bounds(pos, idx + face * 6u, 6u, lo, hi));
        CHECK(mesh_volume_is_box(pos, idx + face * 6u, 6u, lo, hi, &open) && open == (63u ^ (1u << face)));
    }
    CHECK(mesh_volume_bounds(pos, idx, n, lo, hi) && hi[2] == 5.0f);
    CHECK(mesh_volume_is_box(pos, idx, n, lo, hi, &open) && open == 0u);
    CHECK(!mesh_volume_is_box(pos, idx, n - 3u, lo, hi, &open)); /* half of one face is open */
    n = box_shell(size, 1, pos, idx);
    CHECK(!mesh_volume_is_box(pos, idx, n, lo, hi, &open)); /* a room, seen from inside */

    /* The distance to the walls, from both sides, edges and corners included. */
    MeshVolumeHeader32 h;
    const uint64_t bytes = mesh_volume_layout(lo, hi, 0.125f, 0u, &h) - sizeof(h);
    CHECK(h.cell == 0.125f && h.dim[0] % 4u == 0u && bytes == (uint64_t)h.dim[0] * h.dim[1] * h.dim[2]);
    uint8_t* cells = (uint8_t*)malloc((size_t)bytes);
    CHECK(cells && mesh_volume_fill(pos, idx, n, &h, cells));
    for (uint32_t at = 0u; at < bytes; ++at) {
        const uint32_t cell[3] = { at % h.dim[0], at / h.dim[0] % h.dim[1], at / h.dim[0] / h.dim[1] };
        float inside = -INFINITY, outside = 0.0f;
        for (unsigned k = 0u; k < 3u; ++k) {
            const float p = h.origin[k] + (float)cell[k] * h.cell, q = fabsf(p - 0.5f * size[k]) - 0.5f * size[k];
            inside = fmaxf(inside, q);
            outside += fmaxf(q, 0.0f) * fmaxf(q, 0.0f);
        }
        const float want = (inside > 0.0f ? sqrtf(outside) : -inside) / h.cell, got = (float)cells[at] / 32.0f;
        /* Steps between neighbors overrate a slanted distance, by an eighth at most. A march covers 0.9 of it. */
        CHECK(want >= 7.0f ? got > 6.9f : got > want - 0.05f && got < want * 1.13f + 0.05f);
    }
    free(cells);

    /* With cuts, each axis also tells how far the walls are along it. */
    CHECK(mesh_volume_layout(lo, hi, 0.125f, 1u, &h) == sizeof(h) + 4u * bytes);
    cells = (uint8_t*)malloc((size_t)(4u * bytes));
    CHECK(cells && mesh_volume_fill(pos, idx, n, &h, cells));
    for (uint32_t at = 0u; at < bytes; ++at) {
        const uint32_t cell[3] = { at % h.dim[0], at / h.dim[0] % h.dim[1], at / h.dim[0] / h.dim[1] };
        float p[3];
        for (unsigned k = 0u; k < 3u; ++k) p[k] = h.origin[k] + (float)cell[k] * h.cell;
        for (unsigned k = 0u; k < 3u; ++k) {
            const unsigned a = (k + 1u) % 3u, b = (k + 2u) % 3u;
            const int meets = p[a] >= 0.0f && p[a] <= size[a] && p[b] >= 0.0f && p[b] <= size[b];
            const float want = fminf(fabsf(p[k]), fabsf(p[k] - size[k])) / h.cell, got = (float)cells[4u * at + 1u + k] / 8.0f;
            CHECK(meets ? fabsf(got - want) < 0.07f : got > 31.8f);
        }
    }
    free(cells);

    /* A plain of a kilometre gets larger cells, not more of them. */
    const float plain_lo[3] = { 0.0f, 0.0f, 0.0f }, plain_hi[3] = { 1000.0f, 1.0f, 1000.0f };
    CHECK(mesh_volume_layout(plain_lo, plain_hi, 0.125f, 0u, &h) <= sizeof(h) + MESH_VOLUME_MAX_CELLS && h.cell > 0.5f);
    pos[1] = NAN;
    CHECK(!mesh_volume_bounds(pos, idx, n, lo, hi));
    return 0;
}

/* Past the clipmap only the solid tree blocks light. It holds what has no volume: a box, and a mesh too large for one. */
static int check_solid_tree(void) {
    static const float sizes[3][3] = { { 4.0f, 3.0f, 5.0f }, { 4.0f, 3.0f, 5.0f }, { 200.0f, 60.0f, 200.0f } };
    static float pos[3][72];
    static uint32_t idx[3][36];
    static GpuMeshAsset assets[3];
    static GpuMeshBounds32 bounds[3];
    static MinstRecord64 insts[3];
    static TempMesh meshes[3];
    static MalphasVkRenderer r = { .buf_mesh_assets.mapped = assets, .buf_mesh_bounds.mapped = bounds, .mesh_bounds = bounds,
                                   .mesh_count = 3u, .pak_insts = insts, .pak_inst_count = 3u };
    for (uint32_t i = 0u; i < 3u; ++i) { /* the last two are rooms */
        meshes[i] = (TempMesh){ .pos = pos[i], .idx = idx[i], .vcount = 24u, .icount = box_shell(sizes[i], i > 0u, pos[i], idx[i]) };
        memcpy(bounds[i].max_p, sizes[i], sizeof(sizes[i]));
        insts[i] = (MinstRecord64){ .world = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 }, .mesh_id = i };
    }
    g_backed = 1;
    build_mesh_volumes(&r, meshes, 3u);
    const GuideNode32* tree = (const GuideNode32*)r.buf_solid_nodes.mapped;
    CHECK(tree && tree[0].escape == 3u && tree[1].slot + tree[2].slot == 2u && tree[1].slot != 1u);
    CHECK(assets[1].volume_bda && !assets[2].volume_bda);
    CHECK(bounds[0].open_faces == 0u && bounds[1].open_faces == 0u && bounds[2].open_faces == MALPHAS_MESH_HULL);
    BdaBuffer* const made[] = { &r.buf_solid_nodes, &r.buf_guide_nodes, &r.buf_mesh_volumes };
    for (size_t i = 0u; i < 3u; ++i) malphas_vk_destroy_bda_buffer(&r, made[i]);
    g_backed = 0;
    return 0;
}

/* Two nodes share one triangle: a plain one, and one that mirrors, stretches and shears it. */
static int check_glb_import(void) {
    static const float positions[9] = { 1.0f, 0.0f, 0.0f, 3.0f, 0.0f, 0.0f, 1.0f, 4.0f, 1.0f };
    char json[1024];
    const int n = snprintf(json, sizeof(json), "%-1020s", "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":36}],"
        "\"bufferViews\":[{\"buffer\":0,\"byteLength\":36}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,"
        "\"type\":\"VEC3\",\"min\":[1,0,0],\"max\":[3,4,1]}],\"materials\":[{\"alphaMode\":\"BLEND\",\"pbrMetallicRoughness\":"
        "{\"baseColorFactor\":[1,0.5,0,0.25]}}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0},\"material\":0}]}],"
        "\"nodes\":[{\"mesh\":0},{\"mesh\":0,\"matrix\":[-2,0,0,0,1,3,0,0,0,0,1,0,5,6,7,1]},{\"mesh\":0,\"translation\":[9,0,0]}]}");
    const uint32_t head[5] = { 0x46546C67u, 2u, 20u + 1020u + 8u + 36u, 1020u, 0x4E4F534Au }, bin[2] = { 36u, 0x004E4942u };
    const char* path = "build/test_import.glb";
    FILE* f = fopen(path, "wb");
    CHECK(n == 1020 && f && fwrite(head, 20u, 1u, f) && fwrite(json, 1020u, 1u, f) && fwrite(bin, 8u, 1u, f) && fwrite(positions, 36u, 1u, f)
          && fclose(f) == 0);
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static GpuMeshBounds32 bounds[MAX_MESH_ASSETS];
    static MinstRecord64 insts[3] = { { .world = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 }, .mesh_id = 2u }, /* the torus */
                                      { .world = { 1, 0, 0, 2, 0, 1, 0, 0, 0, 0, 1, 0 }, .mesh_id = 0u },
                                      { .world = { 1, 0, 0, 4, 0, 1, 0, 0, 0, 0, 1, 0 }, .mesh_id = 1u } };
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets, .mesh_bounds = bounds,
                                   .pak_insts = insts, .pak_inst_count = 3u };
    g_backed = 1;
    MalphasGlbImport got, again;
    CHECK(malphas_vk_mesh_pool_init(&r, "@builtin") == 0 && r.mesh_count == 4u);
    CHECK(malphas_vk_renderer_import_glb(&r, "tests/test_vk_mesh.c", &got) == -1 && got.message[0] && r.mesh_count == 4u && !r.imports);
    CHECK(malphas_vk_renderer_import_glb(&r, path, &got) == 0 && got.instance_count == 3u && got.first_mesh_id == 4u && r.mesh_count == 6u);
    CHECK(malphas_vk_renderer_import_glb(&r, path, &again) == 0 && again.instances_ptr == got.instances_ptr && r.mesh_count == 6u);
    CHECK(((const GpuMaterial32*)r.buf_materials.mapped)[got.material_id - 1u].albedo[1] == 1.0f);
    /* A World Cache ray ends its walk at the first mesh that needs its volume, so the tree lists that one last. */
    const GuideNode32* tree = (const GuideNode32*)r.buf_guide_nodes.mapped;
    CHECK(assets[2].volume_bda && !assets[0].volume_bda && !assets[1].volume_bda);
    CHECK(tree && tree[0].escape == 5u && tree[4].slot == 0u);
    const float node[3][12] = { { 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 }, { -2, 0, 0, 1, 3, 0, 0, 0, 1, 5, 6, 7 }, { 1, 0, 0, 0, 1, 0, 0, 0, 1, 9, 0, 0 } };
    for (uint32_t i = 0u; i < 3u; ++i) {
        const MalphasGlbInstance* it = (const MalphasGlbInstance*)(uintptr_t)got.instances_ptr + i;
        const GpuMeshAsset* mesh = &assets[got.first_mesh_id + it->mesh];
        const float *pos = (const float*)(uintptr_t)mesh->vertex_pos_bda, *m = node[i];
        CHECK(it->mesh == i % 2u && it->alpha_mode == 2u && it->base_color[3] == 0.25f && ((const uint32_t*)(uintptr_t)mesh->index_bda)[1] == (i == 1u ? 2u : 1u));
        for (uint32_t k = 0u; k < 9u; ++k) {
            const float* p = positions + k / 3u * 3u;
            const float want = m[k % 3u] * p[0] + m[3u + k % 3u] * p[1] + m[6u + k % 3u] * p[2] + m[9u + k % 3u];
            CHECK(fabsf(pos[k]) <= 0.5f && fabsf(pos[k] * it->size + it->position[k % 3u] - want) < 1e-5f);
        }
    }
    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_imports_free(r.imports);
    g_backed = 0;
    return remove(path);
}

int main(void) {
    CHECK(check_mesh_volumes() == 0);
    CHECK(check_solid_tree() == 0);
    CHECK(check_glb_import() == 0);
    static MalphasVkRenderer r;
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static TempMesh meshes[MAX_MESH_ASSETS];
    r.mesh_vcounts = vcounts;

    /* 2^22 elements per mesh: 1024 meshes total 2^32, 1025 wrap past it. */
    const struct { uint32_t meshes, vcount, icount; int32_t rc; uint32_t requests; } cases[] = {
        { 1023u, 3u,       4194303u,   -2, 3u }, /* fits: reaches allocation with 64-bit byte sizes */
        { 1024u, 3u,       4194303u,   -5, 0u },
        { 1025u, 3u,       4194303u,   -5, 0u },
        { 1025u, 4194303u, 3u,         -5, 0u },
        { 1u,    3u,       UINT32_MAX, -5, 0u }, /* the 16-element alignment itself wraps */
    };
    for (size_t c = 0u; c < sizeof(cases) / sizeof(cases[0]); ++c) {
        for (uint32_t i = 0u; i < cases[c].meshes; ++i) {
            meshes[i].vcount = cases[c].vcount;
            meshes[i].icount = cases[c].icount;
        }
        g_requests = 0u;
        CHECK(upload_mesh_pool(&r, meshes, cases[c].meshes, NULL, 0u, NULL) == cases[c].rc);
        CHECK(g_requests == cases[c].requests);
        if (g_requests) CHECK(g_sizes[2] == 1023ULL * 4194304ULL * sizeof(uint32_t));
    }
    puts("PASS VK MESH | 32-bit pool totals rejected before allocation, .glb imports match their nodes");
    return 0;
}
