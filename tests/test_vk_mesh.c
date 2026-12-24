/* Mesh pool totals: crafted packs must not wrap the 32-bit vertex and index offsets. Distance volumes of meshes. */
#include "../pal/vk_mesh.c"

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, #cond);     \
            return 1;                                                             \
        }                                                                         \
    } while (0)

static VkDeviceSize g_sizes[5];
static uint32_t g_requests;

/* Record the vertex, attribute and index requests, then fail before anything is mapped. */
int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, VkFlags preferred_props,
    VkFlags fallback_props, uint32_t map_it, BdaBuffer* out
) {
    (void)r; (void)usage; (void)preferred_props; (void)fallback_props; (void)map_it; (void)out;
    g_sizes[g_requests++] = size;
    return g_requests < 3u ? 0 : -1;
}
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) { (void)r; (void)b; }
int32_t malphas_vk_tex_load_from_mpak(
    MalphasVkRenderer* r, const MalphasMpakView* mpak, uint32_t material_count,
    GpuMaterialTexInfo16* out_tex_info, uint32_t* out_emission
) {
    (void)r; (void)mpak; (void)material_count; (void)out_tex_info; (void)out_emission;
    return -1;
}
int32_t malphas_vk_tex_check_mpak(const MalphasMpakView* mpak, uint32_t material_count) {
    (void)mpak; (void)material_count;
    return 0;
}
void malphas_vk_tex_destroy_all(MalphasVkRenderer* r) { (void)r; }
int32_t malphas_vk_skin_load_from_mpak(MalphasVkRenderer* r, const MalphasMpakView* mpak) { (void)r; (void)mpak; return -1; }
void malphas_vk_skin_unload(MalphasVkRenderer* r) { (void)r; }
void malphas_vk_sirius_rebuild_emissive_table(MalphasVkRenderer* r) { (void)r; }
int32_t malphas_vk_rt_rebuild_blas(MalphasVkRenderer* r) { (void)r; return -1; }
int32_t stolas_job_pool_init_with_threads(uint32_t threads) { (void)threads; return 0; }
uint32_t stolas_job_pool_worker_count(void) { return 1u; }
void stolas_job_pool_dispatch(void* fn, void* ctx, uint32_t count, uint32_t grain) { (void)fn; (void)ctx; (void)count; (void)grain; }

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

int main(void) {
    CHECK(check_mesh_volumes() == 0);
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
    puts("PASS VK MESH | 32-bit pool totals rejected before allocation");
    return 0;
}
