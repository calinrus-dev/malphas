/* Mesh pool totals: crafted packs must not wrap the 32-bit vertex and index offsets. Distance volumes of meshes. Meshes,
 * materials and textures of an imported .glb. */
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
static int g_buffers_left = INT32_MAX, g_fail_blas, g_lost, g_bad_pack_texture;
static uint32_t g_rebuilds, g_blas_sets;
static uint32_t g_pack_uploads, g_pack_live;
static int g_backed; /* host memory stands in for the GPU buffers */

/* Record the vertex, attribute and index requests, then fail before anything is mapped. */
int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, VkFlags preferred_props,
    VkFlags fallback_props, uint32_t map_it, BdaBuffer* out
) {
    (void)r; (void)usage; (void)preferred_props; (void)fallback_props; (void)map_it;
    if (g_backed) {
        if (g_buffers_left-- <= 0) return -1;
        out->mapped = calloc(1u, (size_t)size);
        out->bda = (uint64_t)(uintptr_t)out->mapped;
        out->size = size;
        return out->mapped ? 0 : -1;
    }
    g_sizes[g_requests++] = size;
    return g_requests < 3u ? 0 : -1;
}
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) { (void)r; free((void*)(uintptr_t)b->bda); memset(b, 0, sizeof(*b)); }
/* Every pack has one texture, on its first material. Upload n gets slot 50 + n. */
int32_t malphas_vk_tex_load_from_mpak(
    MalphasVkRenderer* r, const MalphasMpakView* mpak, uint32_t material_count,
    GpuMaterialTexInfo16* out_tex_info, uint32_t* out_emission
) {
    (void)material_count;
    if (!g_backed || g_bad_pack_texture) return -1;
    if (!mpak) return 0;
    out_tex_info[0].albedo_slot = out_emission[0] = 50u + ++g_pack_uploads;
    r->pbr_tex_count = 1u;
    ++g_pack_live;
    return 0;
}
int32_t malphas_vk_tex_check_mpak(const MalphasMpakView* mpak, uint32_t material_count) {
    (void)mpak; (void)material_count;
    return 0;
}
int32_t malphas_mtex_parse(const uint8_t* data, size_t size, MalphasMtexView* out) { (void)data; (void)size; (void)out; return -1; }
void malphas_vk_tex_destroy_all(MalphasVkRenderer* r) { g_pack_live -= r->pbr_tex_count; r->pbr_tex_count = 0u; }

/* The first two mips of every texture stand in for the GPU images. Texture n gets slot 100 + n. */
static struct { uint8_t texels[2][16]; uint32_t format, width, height, mips; } g_uploads[8];
static uint32_t g_uploaded, g_live, g_uploads_left = 8u;

int32_t malphas_vk_tex_upload(MalphasVkRenderer* r, const MalphasMtexView* views, uint32_t count, PoolTexture* out) {
    (void)r;
    if (count > g_uploads_left) return -1;
    for (uint32_t i = 0u; i < count; ++i, ++g_uploaded, ++g_live) {
        const MalphasMtexView* v = &views[i];
        for (uint32_t m = 0u; m < 2u && m < v->header.mip_count; ++m)
            memcpy(g_uploads[g_uploaded].texels[m], v->mip_data + v->mip_offsets[m], v->mip_sizes[m] < 16u ? (size_t)v->mip_sizes[m] : 16u);
        g_uploads[g_uploaded].format = v->header.format;
        g_uploads[g_uploaded].width  = v->header.width;
        g_uploads[g_uploaded].height = v->header.height;
        g_uploads[g_uploaded].mips   = v->header.mip_count;
        out[i] = (PoolTexture){ .slot = 100u + g_uploaded };
    }
    return 0;
}
void malphas_vk_tex_release(MalphasVkRenderer* r, PoolTexture* texture) { (void)r; g_live -= texture->slot >= 100u; }
int32_t malphas_vk_skin_load_from_mpak(MalphasVkRenderer* r, const MalphasMpakView* mpak) { (void)r; (void)mpak; return -1; }
void malphas_vk_skin_unload(MalphasVkRenderer* r) { (void)r; }
void malphas_vk_sirius_rebuild_emissive_table(MalphasVkRenderer* r) { (void)r; ++g_rebuilds; }
/* One allocation stands in for the structures of a pool. */
void malphas_vk_rt_destroy_blas(MalphasVkRenderer* r) {
    if (r->rt_blas_count) { free((void*)(uintptr_t)r->rt_blas_bda[0]); --g_blas_sets; }
    r->rt_blas_count = 0u;
}
int32_t malphas_vk_rt_rebuild_blas(MalphasVkRenderer* r) {
    malphas_vk_rt_destroy_blas(r);
    if (g_fail_blas) return -3;
    r->rt_blas_bda[0] = (uint64_t)(uintptr_t)malloc(8u);
    r->rt_blas_count  = r->mesh_count;
    ++g_blas_sets;
    return 0;
}
static VkResult VK_CALL wait_idle(VkDevice device) { (void)device; return g_lost ? -4 : VK_SUCCESS; }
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
    meshes[0].bounds.max_p[0] = 40.0f; /* a box that a clip moves: its bounds hold the path, and its volume the shape */
    build_mesh_volumes(&r, meshes, 3u);
    CHECK(assets[0].volume_bda);
    for (size_t i = 0u; i < 3u; ++i) malphas_vk_destroy_bda_buffer(&r, made[i]);
    g_backed = 0;
    return 0;
}

/* Two nodes share one triangle: a plain one, and one that mirrors, stretches and shears it. */
#define LONG_NAME "12345678901234567890123456789012345678901234567890123456789012"
static int check_glb_import(void) {
    static const float positions[9] = { 1.0f, 0.0f, 0.0f, 3.0f, 0.0f, 0.0f, 1.0f, 4.0f, 1.0f };
    char json[1024];
    const int n = snprintf(json, sizeof(json), "%-1020s", "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":36}],"
        "\"bufferViews\":[{\"buffer\":0,\"byteLength\":36}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,"
        "\"type\":\"VEC3\",\"min\":[1,0,0],\"max\":[3,4,1]}],\"materials\":[{\"alphaMode\":\"BLEND\",\"pbrMetallicRoughness\":"
        "{\"baseColorFactor\":[1,0.5,0,0.25]}}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0},\"material\":0}]}],"
        "\"nodes\":[{\"mesh\":0,\"name\":\"Cube\\n\\u007f\"},{\"mesh\":0,\"matrix\":[-2,0,0,0,1,3,0,0,0,0,1,0,5,6,7,1]},{\"mesh\":0,\"translation\":[9,0,0],\"name\":\"" LONG_NAME "\\u00e9\"}]}");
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
    CHECK(malphas_vk_renderer_import_glb(&r, "tests/test_vk_mesh.c", 0u, &got) == -1 && got.message[0] && r.mesh_count == 4u && !r.imports);
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == 0 && got.instance_count == 3u && got.first_mesh_id == 4u && r.mesh_count == 6u);
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &again) == 0 && again.instances_ptr == got.instances_ptr && r.mesh_count == 6u);
    CHECK(malphas_vk_renderer_import_glb(&r, NULL, 3u, &again) == -1 && malphas_vk_renderer_import_glb(&r, NULL, 6u, &again) == -1);
    CHECK(malphas_vk_renderer_import_glb(&r, NULL, 5u, &again) == 0 && again.first_mesh_id == 4u && again.mesh_count == 2u);
    CHECK(got.first_material_id == r.material_count && ((const GpuMaterial32*)r.buf_materials.mapped)[got.first_material_id - 1u].albedo[1] == 1.0f);
    /* A World Cache ray ends its walk at the first mesh that needs its volume, so the tree lists that one last. */
    const GuideNode32* tree = (const GuideNode32*)r.buf_guide_nodes.mapped;
    CHECK(assets[2].volume_bda && !assets[0].volume_bda && !assets[1].volume_bda);
    CHECK(tree && tree[0].escape == 5u && tree[4].slot == 0u);
    const float node[3][12] = { { 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 }, { -2, 0, 0, 1, 3, 0, 0, 0, 1, 5, 6, 7 }, { 1, 0, 0, 0, 1, 0, 0, 0, 1, 9, 0, 0 } };
    static const char* const names[3] = { "Cube__", "", LONG_NAME }; /* the last one is cut before a code point of two bytes */
    for (uint32_t i = 0u; i < 3u; ++i) {
        const MalphasGlbInstance* it = (const MalphasGlbInstance*)(uintptr_t)got.instances_ptr + i;
        CHECK(it->name_length == strlen(names[i]) && memcmp((const char*)(uintptr_t)got.names_ptr + it->name_offset, names[i], it->name_length) == 0);
        const GpuMeshAsset* mesh = &assets[got.first_mesh_id + it->mesh];
        const float *pos = (const float*)(uintptr_t)mesh->vertex_pos_bda, *m = node[i];
        const MalphasGlbMesh* part = (const MalphasGlbMesh*)(uintptr_t)got.meshes_ptr + it->mesh;
        CHECK(part->vertex_count == 3u && part->index_count == 3u && memcmp((const void*)(uintptr_t)part->positions_ptr, pos, 36u) == 0);
        CHECK(it->mesh == i % 2u && it->alpha_mode == 2u && it->base_color[3] == 0.25f && ((const uint32_t*)(uintptr_t)mesh->index_bda)[1] == (i == 1u ? 2u : 1u));
        for (uint32_t k = 0u; k < 9u; ++k) {
            const float* p = positions + k / 3u * 3u;
            const float want = m[k % 3u] * p[0] + m[3u + k % 3u] * p[1] + m[6u + k % 3u] * p[2] + m[9u + k % 3u];
            CHECK(fabsf(pos[k]) <= 0.5f && fabsf(pos[k] * it->size + it->position[k % 3u] - want) < 1e-5f);
        }
    }
    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_imports_free(&r, r.imports);
    g_backed = 0;
    return remove(path);
}

/* Appends an RGB PNG with one stored block and returns its size. The decoder skips checksums, so they stay zero. */
static uint32_t put_png(uint8_t* out, uint32_t width, uint32_t height, const uint8_t* rgb) {
    const uint32_t raw = (width * 3u + 1u) * height;
    const uint8_t head[48] = { 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, (uint8_t)width, 0, 0, 0,
                               (uint8_t)height, 8, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, (uint8_t)(raw + 11u), 'I', 'D', 'A', 'T', 0x78, 0x01, 1,
                               (uint8_t)raw, 0, (uint8_t)~raw, 0xFF };
    uint8_t* at = out;
    memcpy(at, head, 48u);
    for (at += 48u; height > 0u; --height, rgb += width * 3u, at += width * 3u) {
        *at++ = 0u;
        memcpy(at, rgb, width * 3u);
    }
    memset(at, 0, 8u); /* checksums */
    return (uint32_t)(at + 8u - out);
}

static int write_glb(const char* path, char* json, uint8_t* bin, uint32_t bin_size) {
    uint32_t json_size = (uint32_t)strlen(json);
    while (json_size % 4u) json[json_size++] = ' ';
    while (bin_size % 4u) bin[bin_size++] = 0u;
    const uint32_t head[5] = { 0x46546C67u, 2u, 28u + json_size + bin_size, json_size, 0x4E4F534Au }, chunk[2] = { bin_size, 0x004E4942u };
    FILE* f = fopen(path, "wb");
    return f && fwrite(head, 20u, 1u, f) && fwrite(json, json_size, 1u, f) && fwrite(chunk, 8u, 1u, f) && fwrite(bin, bin_size, 1u, f) && fclose(f) == 0;
}

/* A quad with four materials, and a mirror of it. The first two materials look alike to the pool: their maps are the same,
 * one of them through a second copy of the image. The third has a KTX2 image and the last one no maps. */
static int check_glb_textures(void) {
    static const float quad[32] = { -1, -1, 0, 1, -1, 0, 1, 1, 0, -1, 1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 1, 1, 1, 1, 0, 0, 0 };
    static const uint16_t indices[6] = { 0, 1, 2, 0, 2, 3 };
    static const uint8_t color[12] = { 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 }, normal[3] = { 191, 64, 255 };
    static const uint8_t rough[12] = { 0, 10, 20, 0, 30, 40, 0, 50, 60, 0, 70, 80 };
    static const uint8_t ktx2[12] = { 0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, '\r', '\n', 0x1A, '\n' };
    static uint8_t bin[1024];
    static char json[4096];
    const char* path = "build/test_import.glb";
    uint32_t at[6], size = 140u; /* images 0 to 4 are at[1] to at[5] */
    memcpy(bin, quad, 128u);
    memcpy(bin + 128, indices, 12u);
    for (uint32_t i = 1u; i < 6u; ++i) {
        at[i] = size;
        if (i == 5u) { memcpy(bin + size, ktx2, 12u); size += 12u; }
        else size += put_png(bin + size, i == 3u ? 1u : 2u, i == 3u ? 1u : 2u, i == 3u ? normal : i == 4u ? rough : color);
    }
#define VIEW "{\"buffer\":0,\"byteOffset\":%u,\"byteLength\":%u},"
#define PRIMITIVE(m) "{\"attributes\":{\"POSITION\":0,\"NORMAL\":1,\"TEXCOORD_0\":2},\"indices\":3,\"material\":" m "}"
#define MAPS "\"normalTexture\":{\"index\":2},\"emissiveTexture\":{\"index\":0},\"emissiveFactor\":[1,0.5,0]"
    snprintf(json, sizeof(json) - 4u, "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":%u}],\"bufferViews\":[" VIEW VIEW VIEW VIEW VIEW VIEW VIEW VIEW
        "{\"buffer\":0,\"byteOffset\":%u,\"byteLength\":12}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"},"
        "{\"bufferView\":1,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"},{\"bufferView\":2,\"componentType\":5126,\"count\":4,\"type\":\"VEC2\"},"
        "{\"bufferView\":3,\"componentType\":5123,\"count\":6,\"type\":\"SCALAR\"}],\"images\":[{\"bufferView\":4,\"mimeType\":\"image/png\"},"
        "{\"bufferView\":5,\"mimeType\":\"image/png\"},{\"bufferView\":6,\"mimeType\":\"image/png\"},{\"bufferView\":7,\"mimeType\":\"image/png\"},"
        "{\"bufferView\":8,\"mimeType\":\"image/ktx2\"}],\"textures\":[{\"source\":0},{\"source\":1},{\"source\":2},{\"source\":3},{\"source\":4}],"
        "\"materials\":[{\"pbrMetallicRoughness\":{\"roughnessFactor\":0.5,\"baseColorTexture\":{\"index\":0},\"metallicRoughnessTexture\":{\"index\":3}}," MAPS "},"
        "{\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":1},\"metallicRoughnessTexture\":{\"index\":3}}," MAPS "},"
        "{\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":4}}},{}],\"meshes\":[{\"primitives\":["
        PRIMITIVE("0") "," PRIMITIVE("1") "," PRIMITIVE("2") "," PRIMITIVE("3") "]},{\"primitives\":[" PRIMITIVE("0") "]}],"
        "\"nodes\":[{\"mesh\":0},{\"mesh\":1,\"scale\":[-1,1,1]}]}", size, 0u, 48u, 48u, 48u, 96u, 32u, 128u, 12u, at[1], at[2] - at[1], at[2], at[3] - at[2],
        at[3], at[4] - at[3], at[4], at[5] - at[4], at[5]);
#undef VIEW
#undef PRIMITIVE
#undef MAPS
    CHECK(write_glb(path, json, bin, size));
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets };
    MalphasGlbImport got;
    g_backed = 1;
    CHECK(malphas_vk_mesh_pool_init(&r, "@builtin") == 0 && r.mesh_count == 4u && r.material_count == 10u);

    /* A failure leaves the pool and no texture behind. */
    r.material_count = MALPHAS_MAX_GPU_MATERIALS - 1u;
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == -1 && strstr(got.message, "material table is full") && g_uploaded == 0u);
    r.material_count = 10u;
    MeshImport other = { .bytes = MAX_IMPORT_BYTES - 5u * 200u - 2u * 20u + 1u }; /* five quads and two textures */
    r.imports = &other;
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == -1 && strstr(got.message, "2 GiB") && g_uploaded == 0u && !other.next);
    r.imports = NULL;
    g_uploads_left = 1u;
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == -1 && strstr(got.message, "texture table") && g_live == 0u && r.mesh_count == 4u && !r.imports);
    g_uploads_left = 8u;

    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == 0 && got.instance_count == 5u && r.mesh_count == 9u && g_live == 2u);
    CHECK(strcmp(got.message, "Imported 5 objects, 2 textures (1 skipped: KTX2)") == 0);
    const MalphasGlbInstance* it = (const MalphasGlbInstance*)(uintptr_t)got.instances_ptr;
    CHECK(it[0].material == it[1].material && it[0].material == it[4].material && it[2].material != it[0].material && it[3].material != it[0].material);
    CHECK(it[0].roughness == 0.5f && it[1].roughness == 1.0f && it[0].emissive[1] == 0.5f && got.first_material_id == 11u);

    /* Colors keep their sRGB texels and are averaged as light. The other map packs normal xy, roughness and metallic. */
    CHECK(g_uploads[0].format == MALPHAS_MTEX_FMT_RGBA8_SRGB && g_uploads[0].width == 2u && g_uploads[0].mips == 2u);
    CHECK(memcmp(g_uploads[0].texels[0], (const uint8_t[16]){ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 }, 16u) == 0);
    CHECK(memcmp(g_uploads[0].texels[1], (const uint8_t[4]){ 188, 188, 188, 255 }, 4u) == 0);
    CHECK(g_uploads[1].format == MALPHAS_MTEX_FMT_RGBA8_UNORM && g_uploads[1].height == 2u);
    CHECK(memcmp(g_uploads[1].texels[0], (const uint8_t[16]){ 191, 64, 10, 20, 191, 64, 30, 40, 191, 64, 50, 60, 191, 64, 70, 80 }, 16u) == 0);
    CHECK(memcmp(g_uploads[1].texels[1], (const uint8_t[4]){ 191, 64, 40, 50 }, 4u) == 0);

    /* The textures outlive the pool. */
    CHECK(malphas_vk_mesh_pool_init(&r, "@builtin") == 0 && g_uploaded == 2u && g_live == 2u);
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == 0 && g_uploaded == 2u && r.material_count == 13u);
    const GpuMaterialTexInfo16* maps = (const GpuMaterialTexInfo16*)((const GpuMaterial32*)r.buf_materials.mapped + MALPHAS_MAX_GPU_MATERIALS);
    const uint32_t* emission = (const uint32_t*)(maps + MALPHAS_MAX_GPU_MATERIALS);
    const uint32_t mapped = got.first_material_id - 1u + it[0].material, plain = got.first_material_id - 1u + it[3].material;
    CHECK(maps[mapped].albedo_slot == 100u && maps[mapped].nrm_arm_slot == (101u | MALPHAS_TEX_SLOT_RAW) && emission[mapped] == (100u | MALPHAS_TEX_SLOT_RAW));
    CHECK(maps[mapped].flags == (MALPHAS_MAT_FLAG_HAS_ALBEDO | MALPHAS_MAT_FLAG_HAS_NRM_ARM | MALPHAS_MAT_FLAG_RAW_ALBEDO) && maps[mapped].uv_scale == 1.0f);
    CHECK(maps[plain].flags == 0u && maps[plain].albedo_slot == UINT32_MAX && emission[plain] == UINT32_MAX);

    /* Tangents follow U. V points down here, so the bitangent of a normal map is up, and the mirror turns it around. */
    for (uint32_t i = 0u; i < 5u; i += 4u) {
        const GpuVertexAttr32* a = (const GpuVertexAttr32*)(uintptr_t)assets[got.first_mesh_id + it[i].mesh].vertex_attr_bda;
        for (uint32_t v = 0u; v < 4u; ++v) CHECK(a[v].tangent[0] == (i ? -0.5f : 1.0f) && a[v].tangent[1] == 0.0f && a[v].normal[2] == 1.0f);
    }
    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_imports_free(&r, r.imports);
    CHECK(g_live == 0u);
    g_backed = 0;
    return remove(path);
}

/* A triangle whose nodes differ in their scale up to `sizes`, so each size takes a mesh of 144 bytes. `z` tells files apart. */
static int write_triangles(const char* path, float z, uint32_t nodes, uint32_t sizes) {
    static char json[1u << 21];
    uint8_t bin[40];
    memcpy(bin, (const float[9]){ 0, 0, 0, 1, 0, 0, 0, 1, z }, 36u);
    int at = snprintf(json, sizeof(json), "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":36}],\"bufferViews\":[{\"buffer\":0,"
        "\"byteLength\":36}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}],"
        "\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}],\"nodes\":[");
    for (uint32_t i = 1u; i <= nodes; ++i) at += snprintf(json + at, sizeof(json) - (size_t)at, "%s{\"mesh\":0,\"scale\":[%u,1,1]}", i > 1u ? "," : "", i < sizes ? i : sizes);
    snprintf(json + at, sizeof(json) - (size_t)at, "]}");
    return write_glb(path, json, bin, 36u);
}

static int write_triangle(const char* path, float z, uint32_t nodes) { return write_triangles(path, z, nodes, nodes); }

/* A file may have as many objects as a world has entities, 65,535. */
static int check_object_limit(void) {
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static GpuMeshBounds32 bounds[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets, .mesh_bounds = bounds };
    const char* path = "build/test_objects.glb";
    MalphasGlbImport got;
    g_backed = 1;
    CHECK(malphas_vk_mesh_pool_init(&r, "@builtin") == 0);
    CHECK(write_triangles(path, 0.0f, 65536u, 1u));
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == -1 && strstr(got.message, "more than 65535 objects") && !r.imports);
    CHECK(write_triangles(path, 0.0f, 4097u, 1u));
    CHECK(malphas_vk_renderer_import_glb(&r, path, 0u, &got) == 0 && got.instance_count == 4097u && r.mesh_count == 5u);
    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_imports_free(&r, r.imports);
    g_backed = 0;
    return remove(path);
}

/* Files join in one rebuild, a file past a limit is refused, and a failed rebuild leaves the pool as it was. */
static int check_import_batch(void) {
    static const char* const paths[4] = { "build/batch0.glb", "build/batch1.glb", "build/batch2.glb", "build/batch3.glb" };
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static uint8_t alpha[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static GpuMeshBounds32 bounds[MAX_MESH_ASSETS];
    static MeshRows live;
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .mesh_alpha_mask = alpha, .buf_mesh_assets.mapped = assets, .mesh_bounds = bounds,
                                   .rt_enabled = 1u, .device = (VkDevice)1, .device_wait_idle = wait_idle };
    r.rt_blas = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r.rt_blas));
    r.rt_blas_bda = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r.rt_blas_bda));
    r.buf_rt_blas = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r.buf_rt_blas));
    MalphasGlbImport got[4], again;
    for (uint32_t i = 0u; i < 4u; ++i) CHECK(write_triangle(paths[i], (float)i, i + 1u));
    g_backed = 1;
    CHECK(malphas_vk_mesh_pool_init(&r, "@builtin") == 0);
    r.buf_verts.buf = (VkBuffer)1;
    /* Unused rows repeat mesh 0, whose coverage then differs from that of an import. */
    ((GpuMaterialTexInfo16*)((GpuMaterial32*)r.buf_materials.mapped + MALPHAS_MAX_GPU_MATERIALS))->flags = MALPHAS_MAT_FLAG_ALPHA_MASK;

    const uint32_t rebuilds = g_rebuilds;
    for (uint32_t i = 0u; i < 3u; ++i) CHECK(malphas_vk_renderer_import_glb(&r, paths[i], 1u, &got[i]) == 0);
    CHECK(malphas_vk_renderer_import_glb(&r, "tests/test_vk_mesh.c", 1u, &again) == -1 && again.message[0]); /* not a .glb */
    CHECK(malphas_vk_renderer_import_glb(&r, paths[1], 1u, &again) == 0 && again.first_mesh_id == got[1].first_mesh_id);
    CHECK(g_rebuilds == rebuilds && r.mesh_count == 4u && !r.imports);
    CHECK(malphas_vk_renderer_import_glb(&r, NULL, got[2].first_mesh_id, &again) == 0 && again.instances_ptr == got[2].instances_ptr);
    CHECK(g_rebuilds == rebuilds + 1u && r.mesh_count == 10u && again.first_mesh_id == 7u && again.first_material_id == got[2].first_material_id && !r.staged);
    CHECK(malphas_vk_renderer_import_glb(&r, NULL, 5u, &again) == 0 && again.instances_ptr == got[1].instances_ptr && g_rebuilds == rebuilds + 1u);

    /* Each buffer of the pool, the BLASes and the device can fail. The rows of a skinned instance stay too. */
    assets[FIRST_POSED_MESH].vertex_pos_bda = 1u; vcounts[FIRST_POSED_MESH] = 77u;
    bounds[FIRST_POSED_MESH].max_p[0] = 7.0f; alpha[FIRST_POSED_MESH] = 3u;
    memcpy(live.assets, assets, sizeof(assets));
    memcpy(live.vcounts, vcounts, sizeof(vcounts));
    memcpy(live.bounds, bounds, sizeof(bounds));
    memcpy(live.alpha_mask, alpha, sizeof(alpha));
    const uint32_t materials = r.material_count;
    const BdaBuffer indices = r.buf_indices;
    const uint64_t blas = r.rt_blas_bda[0];
    for (int step = 0; step < 7; ++step) {
        g_buffers_left = step < 5 ? step : INT32_MAX;
        g_fail_blas = step == 5;
        g_lost = step == 6;
        r.buf_verts.buf = (VkBuffer)1;
        CHECK(malphas_vk_renderer_import_glb(&r, paths[3], step % 2 ? 1u : 0u, &again) == (step % 2 ? 0 : -1));
        CHECK(malphas_vk_renderer_import_glb(&r, NULL, 5u, &again) == (step % 2 ? -1 : 0)); /* the first call after a staged file fails */
        CHECK(malphas_vk_renderer_import_glb(&r, NULL, 5u, &again) == 0 && again.first_mesh_id == 5u && !r.staged);
        CHECK(memcmp(live.assets, assets, sizeof(assets)) == 0 && memcmp(live.vcounts, vcounts, sizeof(vcounts)) == 0);
        CHECK(memcmp(live.bounds, bounds, sizeof(bounds)) == 0 && memcmp(live.alpha_mask, alpha, sizeof(alpha)) == 0);
        CHECK(r.material_count == materials && memcmp(&indices, &r.buf_indices, sizeof(indices)) == 0);
        CHECK(r.mesh_count == 10u && r.rt_blas_bda[0] == blas && r.rt_blas_count == 10u && g_blas_sets == 1u);
    }
    g_buffers_left = INT32_MAX;
    g_fail_blas = g_lost = 0;

    /* The budget and the rows count staged files. Each limit is reached and passed by one. */
    MeshImport* const first = r.imports;
    const uint64_t used = 10u * 0u + 144u * 6u, own = first->bytes;
    CHECK(own == 144u);
    first->bytes = MAX_IMPORT_BYTES - (used - own) - 4u * 144u + 1u;
    CHECK(malphas_vk_renderer_import_glb(&r, paths[3], 1u, &again) == -1 && strstr(again.message, "2 GiB") && !r.staged);
    first->bytes -= 1u;
    CHECK(malphas_vk_renderer_import_glb(&r, paths[3], 1u, &again) == 0 && r.staged);
    CHECK(write_triangle(paths[0], 9.0f, 1u) && malphas_vk_renderer_import_glb(&r, paths[0], 1u, &again) == -1 && strstr(again.message, "2 GiB"));
    first->bytes = own;
    for (uint32_t extra = 0u; extra < 2u; ++extra) {
        CHECK(write_triangle(paths[0], 9.0f, FIRST_POSED_MESH - 14u + 1u - extra));
        CHECK(malphas_vk_renderer_import_glb(&r, paths[0], 0u, &again) == (extra ? 0 : -1) && (extra || strstr(again.message, "mesh pool is full")));
    }
    CHECK(r.mesh_count == FIRST_POSED_MESH && again.first_mesh_id == 14u);

    /* A reload of the pack that fails after the count changed leaves the ids of the live pool. */
    static TempMesh rows[MAX_MESH_ASSETS];
    r.buf_verts.buf = 0;
    append_imports(&r, rows, 7u);
    CHECK(first->result.first_mesh_id == 4u);

    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_rt_destroy_blas(&r);
    malphas_vk_imports_free(&r, r.imports);
    CHECK(g_blas_sets == 0u);
    free(r.rt_blas); free(r.rt_blas_bda); free(r.buf_rt_blas);
    g_backed = 0;
    for (uint32_t i = 0u; i < 4u; ++i) CHECK(remove(paths[i]) == 0);
    return 0;
}

/* Sums GPU bytes retained by a live import list. */
static uint64_t live_import_bytes(const MeshImport* it) {
    uint64_t bytes = 0u;
    for (; it; it = it->next) bytes += it->bytes;
    return bytes;
}

/* A new version takes the slots of the last one, whose memory and rows are free again, or leaves everything as it was. */
static int check_import_replacement(void) {
    static const char* const paths[3] = { "build/swap0.glb", "build/swap1.glb", "build/swap2.glb" };
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static uint8_t alpha[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static GpuMeshBounds32 bounds[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .mesh_alpha_mask = alpha, .buf_mesh_assets.mapped = assets, .mesh_bounds = bounds,
                                   .rt_enabled = 1u, .device = (VkDevice)1, .device_wait_idle = wait_idle };
    r.rt_blas = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r.rt_blas));
    r.rt_blas_bda = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r.rt_blas_bda));
    r.buf_rt_blas = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r.buf_rt_blas));
    MalphasGlbImport got, now;
    g_backed = 1;
    CHECK(malphas_vk_mesh_pool_init(&r, "@builtin") == 0);
    for (uint32_t i = 0u; i < 3u; ++i) {
        CHECK(write_triangle(paths[i], (float)i, i + 1u) && malphas_vk_renderer_import_glb(&r, paths[i], 0u, &got) == 0);
    }
    const uint32_t mats = r.material_count;
    for (uint32_t round = 1u; round <= 100u; ++round) { /* the middle file, with one mesh more in odd rounds */
        const uint32_t nodes = 2u + round % 2u, before = r.mesh_count;
        r.buf_verts.buf = (VkBuffer)1;
        CHECK(write_triangle(paths[1], 10.0f + (float)round, nodes));
        CHECK(malphas_vk_renderer_import_glb(&r, paths[1], 5u, &got) == 0 && got.first_mesh_id == 5u && r.mesh_count == before);
        CHECK(malphas_vk_renderer_import_glb(&r, NULL, 5u, &now) == 0 && now.instances_ptr == got.instances_ptr && now.mesh_count == nodes);
        CHECK(r.mesh_count == 8u + nodes && r.material_count == mats && live_import_bytes(r.imports) == 144u * (4u + nodes) && !r.staged);
        CHECK(malphas_vk_renderer_import_glb(&r, NULL, 5u + nodes, &now) == 0 && now.mesh_count == 3u && now.first_mesh_id == 5u + nodes);
    }
    CHECK(malphas_vk_renderer_import_glb(&r, paths[1], 5u, &now) == 0 && now.instances_ptr == got.instances_ptr && !r.staged); /* same bytes */

    CHECK(write_triangle(paths[1], 200.0f, 3u));
    for (int step = 0; step < 7; ++step) { /* each buffer, the BLASes and the device */
        g_buffers_left = step < 5 ? step : INT32_MAX;
        g_fail_blas = step == 5;
        g_lost = step == 6;
        r.buf_verts.buf = (VkBuffer)1;
        CHECK(malphas_vk_renderer_import_glb(&r, paths[1], 6u, &now) == 0 && malphas_vk_renderer_import_glb(&r, NULL, 5u, &now) == -1);
        CHECK(malphas_vk_renderer_import_glb(&r, NULL, 5u, &now) == 0 && now.instances_ptr == got.instances_ptr && now.mesh_count == 2u);
        CHECK(malphas_vk_renderer_import_glb(&r, NULL, 7u, &now) == 0 && now.mesh_count == 3u && r.mesh_count == 10u && !r.staged);
    }
    g_buffers_left = INT32_MAX;
    g_fail_blas = g_lost = 0;

    for (uint32_t round = 0u; round < 2u; ++round) { /* both versions would not fit in the pool together */
        CHECK(write_triangle(paths[1], 300.0f + (float)round, 1000u));
        CHECK(malphas_vk_renderer_import_glb(&r, paths[1], 5u, &got) == 0 && malphas_vk_renderer_import_glb(&r, NULL, 5u, &now) == 0);
        CHECK(now.instances_ptr == got.instances_ptr && r.mesh_count == 1008u);
    }

    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_rt_destroy_blas(&r);
    malphas_vk_imports_free(&r, r.imports);
    free(r.rt_blas); free(r.rt_blas_bda); free(r.buf_rt_blas);
    g_backed = 0;
    for (uint32_t i = 0u; i < 3u; ++i) CHECK(remove(paths[i]) == 0);
    return 0;
}

/* A pack with one triangle. The loader adds the five meshes of the studio stage. */
static int write_pack(const char* path) {
    struct { MpakHeaderC head; MpakTocEntryC entry; uint8_t pad[32]; MmeshHeaderC mesh; float pos[16]; GpuVertexAttr32 attr[4]; uint32_t idx[16]; } pack = {
        .head  = { .magic = MALPHAS_MPAK_MAGIC_U64, .version = 1u, .entry_count = 1u, .toc_offset = 64u, .data_offset = 128u, .total_size = sizeof(pack) },
        .entry = { .path_hash = malphas_fnv1a_64("mesh/0.mmesh", 12u), .data_offset = 128u, .data_size = sizeof(pack) - 128u },
        .mesh  = { .magic = MALPHAS_MMSH_MAGIC_U64, .version = 1u, .vertex_count = 3u, .index_count = 3u, .aabb_max = { 1.0f, 1.0f, 0.0f } },
        .pos   = { 0, 0, 0, 1, 0, 0, 0, 1, 0 }, .idx = { 0u, 1u, 2u },
    };
    pack.head.toc_checksum = malphas_fnv1a_64(&pack.entry, sizeof(pack.entry));
    FILE* f = fopen(path, "wb");
    return f && fwrite(&pack, sizeof(pack), 1u, f) && fclose(f) == 0;
}

static int by_path_hash(const void* a, const void* b) {
    const uint64_t x = ((const MpakTocEntryC*)a)->path_hash, y = ((const MpakTocEntryC*)b)->path_hash;
    return (x > y) - (x < y);
}

typedef struct FullPack {
    MpakHeaderC head; MpakTocEntryC toc[MAX_MESH_ASSETS + 1u]; MmeshHeaderC mesh; float pos[16]; GpuVertexAttr32 attr[4]; uint32_t idx[16];
    MmatHeaderC mats; GpuMaterial32 materials[MALPHAS_MAX_GPU_MATERIALS];
} FullPack;

/* A pack whose `count` meshes are the same triangle. As sphere proxies they need no distance volume, which would take minutes. */
static int write_full_pack(const char* path, uint32_t count, uint32_t mats) {
    static FullPack pack;
    const uint64_t at = offsetof(FullPack, mesh);
    memset(&pack, 0, sizeof(pack));
    pack.head = (MpakHeaderC){ .magic = MALPHAS_MPAK_MAGIC_U64, .version = 1u, .entry_count = count + 1u,
                               .toc_offset = offsetof(FullPack, toc), .data_offset = at, .total_size = sizeof(pack) };
    for (uint32_t i = 0u; i < count; ++i) {
        char name[32];
        const int length = snprintf(name, sizeof(name), "mesh/%u.mmesh", i);
        pack.toc[i] = (MpakTocEntryC){ .path_hash = malphas_fnv1a_64(name, (size_t)length), .data_offset = at, .data_size = sizeof(pack) - at };
    }
    pack.toc[count] = (MpakTocEntryC){ .path_hash = malphas_fnv1a_64("materials.mmat", 14u), .data_offset = offsetof(FullPack, mats),
                                       .data_size = sizeof(pack) - offsetof(FullPack, mats) };
    qsort(pack.toc, count + 1u, sizeof(pack.toc[0]), by_path_hash);
    pack.head.toc_checksum = malphas_fnv1a_64(pack.toc, (count + 1u) * sizeof(pack.toc[0]));
    pack.mats = (MmatHeaderC){ .magic = MALPHAS_MMAT_MAGIC_U64, .version = 1u, .material_count = mats };
    pack.mesh = (MmeshHeaderC){ .magic = MALPHAS_MMSH_MAGIC_U64, .version = 1u, .vertex_count = 3u, .index_count = 3u, .aabb_max = { 1.0f, 1.0f, 0.0f },
                                .flags = MALPHAS_MESH_SPHERE_PROXY };
    pack.pos[3] = pack.pos[7] = 1.0f;
    pack.idx[1] = 1u; pack.idx[2] = 2u;
    FILE* f = fopen(path, "wb");
    return f && fwrite(&pack, sizeof(pack), 1u, f) && fclose(f) == 0;
}

/* A manifest that is damaged or newer does not limit the meshes of its pack. A pack with a flag set does not open. */
static int check_pack_versions_and_flags(void) {
    static FullPack pack;
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets };
    static const struct { uint64_t magic; uint32_t version, meshes; } manifests[] = {
        { MALPHAS_MBAK_MAGIC_U64,      MALPHAS_ASSET_VERSION_U32,      6u },
        { MALPHAS_MBAK_MAGIC_U64,      MALPHAS_ASSET_VERSION_U32 + 1u, 8u },
        { MALPHAS_MBAK_MAGIC_U64 ^ 1u, MALPHAS_ASSET_VERSION_U32,      8u },
    };
    static const struct { uint32_t head, entry; int32_t rc; } flags[] = {
        { 0u, 0u, 0 }, { 1u, 0u, -8 }, { 1u << 31, 0u, -8 }, { 0u, 1u, -8 } /* MPAK_ENTRY_FLAG_COMPRESSED */, { 0u, 2u, -8 },
    };
    const char* path = "build/test_versions.mpak";
    CHECK(write_full_pack(path, 8u, 0u));
    FILE* f = fopen(path, "rb");
    CHECK(f && fread(&pack, sizeof(pack), 1u, f) == 1u && fclose(f) == 0);
    /* The manifest takes the place of the materials. */
    for (uint32_t i = 0u; i < 9u; ++i)
        if (pack.toc[i].path_hash == malphas_fnv1a_64("materials.mmat", 14u)) pack.toc[i].path_hash = malphas_fnv1a_64("manifest.mbak", 13u);
    qsort(pack.toc, 9u, sizeof(pack.toc[0]), by_path_hash);
    pack.head.toc_checksum = malphas_fnv1a_64(pack.toc, 9u * sizeof(pack.toc[0]));

    g_backed = 1;
    for (uint32_t i = 0u; i < sizeof(manifests) / sizeof(manifests[0]); ++i) {
        const MbakManifestC man = { .magic = manifests[i].magic, .version = manifests[i].version, .mesh_count = 6u };
        memcpy((uint8_t*)&pack + offsetof(FullPack, mats), &man, sizeof(man));
        f = fopen(path, "wb");
        CHECK(f && fwrite(&pack, sizeof(pack), 1u, f) == 1u && fclose(f) == 0);
        CHECK(malphas_vk_renderer_load_pak(&r, path) == 0 && r.mesh_count == manifests[i].meshes);
    }
    malphas_vk_mesh_pool_destroy(&r);
    g_backed = 0;

    for (uint32_t i = 0u; i < sizeof(flags) / sizeof(flags[0]); ++i) {
        MalphasMpakView view;
        pack.head.flags = flags[i].head;
        pack.toc[8].flags = flags[i].entry;
        pack.head.toc_checksum = malphas_fnv1a_64(pack.toc, 9u * sizeof(pack.toc[0]));
        CHECK(malphas_mpak_open_mem((const uint8_t*)&pack, sizeof(pack), &view) == flags[i].rc);
    }
    return remove(path);
}

/* A pack may fill the rows of skinned instances. An import may not, and the pack stays whole. */
static int check_full_pack_import(void) {
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS], before[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets };
    const char *pack = "build/test_full.mpak", *glb = "build/full.glb";
    const uint32_t counts[] = { FIRST_POSED_MESH - 1u, FIRST_POSED_MESH, FIRST_POSED_MESH + 1u, MAX_MESH_ASSETS };
    MalphasGlbImport got;
    CHECK(write_triangle(glb, 0.0f, 1u));
    g_backed = 1;
    for (uint32_t i = 0u; i < 4u; ++i) {
        CHECK(write_full_pack(pack, counts[i], 0u) && malphas_vk_renderer_load_pak(&r, pack) == 0 && r.mesh_count == counts[i]);
        memcpy(before, assets, sizeof(before));
        const int32_t rc = malphas_vk_renderer_import_glb(&r, glb, 0u, &got);
        if (i == 0u) {
            CHECK(rc == 0 && got.first_mesh_id == counts[0] && r.mesh_count == FIRST_POSED_MESH);
            malphas_vk_imports_free(&r, r.imports);
            r.imports = NULL;
        } else {
            CHECK(rc == -1 && strstr(got.message, "mesh pool is full") && !r.staged && !r.imports);
            CHECK(r.mesh_count == counts[i] && memcmp(before, assets, sizeof(before)) == 0);
        }
    }
    malphas_vk_mesh_pool_destroy(&r);
    g_backed = 0;
    return remove(glb) | remove(pack);
}

/* An import that a larger pack leaves without rows is an error, not the ids of meshes of the pack. A smaller pack brings it back. */
static int check_import_left_out(void) {
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets };
    const char *pack = "build/test_left_out.mpak", *two = "build/left_out2.glb", *one = "build/left_out1.glb";
    MalphasGlbImport got;

    MeshImport last = { .mesh_count = 1u }, row = { .next = &last, .mesh_count = 1u };
    r.imports = &row;
    number_imports(&r, FIRST_POSED_MESH - 2u, 0u);
    CHECK(row.result.first_mesh_id == FIRST_POSED_MESH - 2u && last.result.first_mesh_id == FIRST_POSED_MESH - 1u);
    number_imports(&r, FIRST_POSED_MESH - 1u, 0u);
    CHECK(row.result.first_mesh_id == FIRST_POSED_MESH - 1u && last.result.first_mesh_id == MAX_MESH_ASSETS);
    r.imports = NULL;

    CHECK(write_triangle(two, 0.0f, 2u) && write_triangle(one, 1.0f, 1u));
    g_backed = 1;
    CHECK(write_full_pack(pack, FIRST_POSED_MESH - 2u, 0u) && malphas_vk_renderer_load_pak(&r, pack) == 0);
    CHECK(malphas_vk_renderer_import_glb(&r, two, 0u, &got) == 0 && got.first_mesh_id == FIRST_POSED_MESH - 2u);

    CHECK(write_full_pack(pack, MAX_MESH_ASSETS, 0u) && malphas_vk_renderer_load_pak(&r, pack) == 0 && r.mesh_count == MAX_MESH_ASSETS);
    for (uint32_t wait = 0u; wait < 2u; ++wait)
        CHECK(malphas_vk_renderer_import_glb(&r, two, wait, &got) == -1 && strstr(got.message, "mesh pool is full") && !got.instances_ptr);
    CHECK(malphas_vk_renderer_import_glb(&r, NULL, FIRST_POSED_MESH - 1u, &got) == -1);

    /* One row is free, but imports keep their order. */
    CHECK(write_full_pack(pack, FIRST_POSED_MESH - 1u, 0u) && malphas_vk_renderer_load_pak(&r, pack) == 0);
    CHECK(malphas_vk_renderer_import_glb(&r, one, 0u, &got) == -1 && strstr(got.message, "mesh pool is full") && r.mesh_count == FIRST_POSED_MESH - 1u);

    CHECK(write_full_pack(pack, FIRST_POSED_MESH - 2u, 0u) && malphas_vk_renderer_load_pak(&r, pack) == 0);
    CHECK(malphas_vk_renderer_import_glb(&r, two, 0u, &got) == 0 && got.first_mesh_id == FIRST_POSED_MESH - 2u && r.mesh_count == FIRST_POSED_MESH);
    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_imports_free(&r, r.imports);
    g_backed = 0;
    return remove(two) | remove(one) | remove(pack);
}

/* The same for a pack that leaves an import with rows for its mesh but none for its material. */
static int check_import_materials_left_out(void) {
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets };
    const char *pack = "build/test_materials_left_out.mpak", *paths[2] = { "build/material0.glb", "build/material1.glb" };
    MalphasGlbImport got;

    MeshImport last = { .material_count = 1u }, row = { .next = &last, .material_count = 1u };
    r.imports = &row;
    number_imports(&r, 0u, MALPHAS_MAX_GPU_MATERIALS - 2u);
    CHECK(row.result.first_material_id == MALPHAS_MAX_GPU_MATERIALS - 1u && last.result.first_material_id == MALPHAS_MAX_GPU_MATERIALS);
    number_imports(&r, 0u, MALPHAS_MAX_GPU_MATERIALS - 1u);
    CHECK(row.result.first_material_id == MALPHAS_MAX_GPU_MATERIALS && last.result.first_material_id == 0u);
    r.imports = NULL;

    CHECK(write_triangle(paths[0], 0.0f, 1u) && write_triangle(paths[1], 1.0f, 1u));
    g_backed = 1;
    /* The pack leaves room for both materials, for one, for none and for both again. */
    static const uint32_t room[] = { 2u, 1u, 0u, 2u };
    for (uint32_t step = 0u; step < 4u; ++step) {
        const uint32_t mats = MALPHAS_MAX_GPU_MATERIALS - room[step];
        CHECK(write_full_pack(pack, 6u, mats) && malphas_vk_renderer_load_pak(&r, pack) == 0);
        for (uint32_t i = 0u; i < 2u; ++i) {
            const int32_t want = i < room[step] ? 0 : -1;
            for (uint32_t wait = 0u; wait < 2u; ++wait) {
                CHECK(malphas_vk_renderer_import_glb(&r, paths[i], wait, &got) == want);
                CHECK(want ? strstr(got.message, "material table is full") && !got.instances_ptr : got.first_material_id == mats + 1u + i);
            }
            CHECK(malphas_vk_renderer_import_glb(&r, NULL, 6u + i, &got) == want && (want ? !got.instances_ptr : got.first_mesh_id == 6u + i));
        }
        CHECK(r.mesh_count == 8u && r.material_count == mats + room[step]);
    }
    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_imports_free(&r, r.imports);
    g_backed = 0;
    return remove(paths[0]) | remove(paths[1]) | remove(pack);
}

/* An import leaves the textures of the live pack alone, and brings the pack back after a reload that lost it. */
static int check_pack_import(void) {
    static const char* const paths[3] = { "build/pack0.glb", "build/pack1.glb", "build/pack2.glb" };
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static MalphasVkRenderer r = { .mesh_vcounts = vcounts, .buf_mesh_assets.mapped = assets };
    const char* pack = "build/test_import.mpak";
    MalphasGlbImport got;
    CHECK(write_pack(pack));
    for (uint32_t i = 0u; i < 3u; ++i) CHECK(write_triangle(paths[i], (float)i, i + 1u));
    g_backed = 1;
    CHECK(malphas_vk_mesh_pool_init(&r, "@builtin") == 0);
    CHECK(malphas_vk_renderer_import_glb(&r, paths[0], 0u, &got) == 0 && got.first_mesh_id == 4u);

    /* The pack has two meshes more than the built-in pool, so the import moves. */
    CHECK(malphas_vk_renderer_load_pak(&r, pack) == 0 && r.mesh_count == 7u && g_pack_uploads == 1u);
    CHECK(malphas_vk_renderer_import_glb(&r, paths[0], 0u, &got) == 0 && got.first_mesh_id == 6u);

    for (uint32_t i = 1u; i < 3u; ++i) { /* the second import follows a failed reload */
        g_bad_pack_texture = i == 2u;
        if (i == 2u) CHECK(malphas_vk_renderer_load_pak(&r, pack) == -5 && r.mesh_count == 0u && g_pack_live == 0u);
        g_bad_pack_texture = 0;
        CHECK(malphas_vk_renderer_import_glb(&r, paths[i], 0u, &got) == 0);
        CHECK(got.first_mesh_id == 6u + i * (i + 1u) / 2u && r.mesh_count == got.first_mesh_id + i + 1u);
        CHECK(g_pack_uploads == i && g_pack_live == 1u && r.pbr_tex_count == 1u);
        const GpuMaterialTexInfo16* maps = (const GpuMaterialTexInfo16*)((const GpuMaterial32*)r.buf_materials.mapped + MALPHAS_MAX_GPU_MATERIALS);
        CHECK(maps[0].albedo_slot == 50u + i && *(const uint32_t*)(maps + MALPHAS_MAX_GPU_MATERIALS) == 50u + i);
    }
    malphas_vk_mesh_pool_destroy(&r);
    malphas_vk_imports_free(&r, r.imports);
    CHECK(g_pack_live == 0u);
    g_backed = 0;
    for (uint32_t i = 0u; i < 3u; ++i) CHECK(remove(paths[i]) == 0);
    return remove(pack);
}

int main(void) {
    CHECK(check_mesh_volumes() == 0);
    CHECK(check_solid_tree() == 0);
    CHECK(check_glb_import() == 0);
    CHECK(check_glb_textures() == 0);
    CHECK(check_object_limit() == 0);
    CHECK(check_import_batch() == 0);
    CHECK(check_import_replacement() == 0);
    CHECK(check_pack_import() == 0);
    CHECK(check_pack_versions_and_flags() == 0);
    CHECK(check_full_pack_import() == 0);
    CHECK(check_import_left_out() == 0);
    CHECK(check_import_materials_left_out() == 0);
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
        CHECK(upload_mesh_pool(&r, meshes, cases[c].meshes, cases[c].meshes, NULL, 0u, NULL, 0) == cases[c].rc);
        CHECK(g_requests == cases[c].requests);
        if (g_requests) CHECK(g_sizes[2] == 1023ULL * 4194304ULL * sizeof(uint32_t));
    }
    puts("PASS VK MESH | 32-bit pool totals rejected before allocation, .glb imports match their nodes and materials");
    return 0;
}
