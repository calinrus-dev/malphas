/* Mesh pool totals: crafted packs must not wrap the 32-bit vertex and index offsets. */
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

int main(void) {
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
