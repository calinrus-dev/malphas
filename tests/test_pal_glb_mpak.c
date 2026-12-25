/*
 * GLB to MPAK conversion, read back with the parsers that the renderer uses. Run from the repository root.
 * Inputs are exact heap blocks so that ASan reports any read past the end.
 */
#define MALPHAS_RG_STANDALONE 1
#include "../pal/vk_mesh.c"
#include "../pal/vk_tex.c"
#include "pal_glb_mpak.h"

#include <float.h>

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s (%s)\n", __FILE__, __LINE__, msg, error);            \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

#define KTX2_BYTES 120u /* 2x2 RGBA8, one level */
#define OUT_PATH   "test_pal_glb_mpak.out"
#define IN_PATH    "test_pal_glb_mpak.in"

static char error[256];

typedef struct Bytes {
    uint8_t* data;
    size_t   size;
} Bytes;

static void put(uint8_t* out, uint64_t value, uint32_t bytes) {
    for (uint32_t i = 0u; i < bytes; ++i) out[i] = (uint8_t)(value >> (8u * i));
}

static Bytes make_glb(const char* json, const uint8_t* bin, uint32_t bin_size) {
    const uint32_t json_size = (uint32_t)strlen(json), json_pad = (json_size + 3u) & ~3u;
    Bytes out = {NULL, 28u + (size_t)json_pad + bin_size};
    out.data = (uint8_t*)calloc(out.size, 1u);
    if (!out.data) exit(2);
    const uint32_t head[5] = {0x46546C67u, 2u, (uint32_t)out.size, json_pad, 0x4E4F534Au};
    for (uint32_t i = 0u; i < 5u; ++i) put(out.data + i * 4u, head[i], 4u);
    memset(out.data + 20, ' ', json_pad);
    memcpy(out.data + 20, json, json_size);
    put(out.data + 20u + json_pad, bin_size, 4u);
    put(out.data + 24u + json_pad, 0x004E4942u, 4u);
    memcpy(out.data + 28u + json_pad, bin, bin_size);
    return out;
}

/* A quad in XY with a fifth, unused vertex, placed twice, then a triangle without UVs or material. */
#define QUAD_BIN 232u
static Bytes make_scene(const char* material, const char* uv_name, uint32_t format) {
    static const float vertices[25] = {
        0.0f, 0.0f, 0.0f, 0.0f, 1.0f,  2.0f, 0.0f, 0.0f, 1.0f, 1.0f,  2.0f, 1.0f, 0.0f, 1.0f, 0.0f,
        0.0f, 1.0f, 0.0f, 0.0f, 0.0f,  9.0f, 9.0f, 9.0f, 0.0f, 0.0f
    };
    static const uint8_t indices[12] = {0u, 1u, 2u, 0u, 2u, 3u, 1u, 2u, 3u, 0u, 0u, 0u};
    static const uint8_t ktx2[12] = {0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, '\r', '\n', 0x1A, '\n'};
    uint8_t bin[QUAD_BIN] = {0u};
    char    json[2400];
    memcpy(bin, vertices, sizeof(vertices));
    memcpy(bin + 100, indices, sizeof(indices));
    uint8_t* image = bin + 112;
    memcpy(image, ktx2, sizeof(ktx2));
    put(image + 12, format, 4u);
    put(image + 20, 2u, 4u);
    put(image + 24, 2u, 4u);
    put(image + 36, 1u, 4u);
    put(image + 40, 1u, 4u);
    put(image + 80, 104u, 8u);
    put(image + 88, 16u, 8u);
    memset(image + 104, 0x7F, 16u);
    (void)snprintf(json, sizeof(json),
        "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":232}],\"bufferViews\":["
        "{\"buffer\":0,\"byteLength\":100,\"byteStride\":20},{\"buffer\":0,\"byteOffset\":100,\"byteLength\":12},"
        "{\"buffer\":0,\"byteOffset\":112,\"byteLength\":120}],"
        "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":5,\"type\":\"VEC3\"},"
        "{\"bufferView\":0,\"byteOffset\":12,\"componentType\":5126,\"count\":5,\"type\":\"VEC2\"},"
        "{\"bufferView\":1,\"componentType\":5121,\"count\":6,\"type\":\"SCALAR\"},"
        "{\"bufferView\":1,\"byteOffset\":6,\"componentType\":5121,\"count\":3,\"type\":\"SCALAR\"}],"
        "\"images\":[{\"bufferView\":2,\"mimeType\":\"image/ktx2\"}],\"textures\":[{\"source\":0}],\"materials\":[%s],"
        "\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0},\"indices\":3}]},"
        "{\"primitives\":[{\"attributes\":{\"POSITION\":0,\"%s\":1},\"indices\":2,\"material\":0},"
        "{\"attributes\":{\"POSITION\":0},\"indices\":3}]}],"
        "\"nodes\":[{\"mesh\":1,\"translation\":[10,20,30]},"
        "{\"mesh\":1,\"translation\":[1,2,3],\"rotation\":[0,0,0.70710678118654757,0.70710678118654757],\"scale\":[-2,1,1]},"
        "{\"mesh\":0}],\"scenes\":[{\"nodes\":[0,1]}]}", material, uv_name);
    return make_glb(json, bin, QUAD_BIN);
}

static int convert(Bytes file, PalGlbMpak* out) {
    PalGlbScene scene;
    memset(out, 0, sizeof(*out));
    if (!pal_glb_parse(file.data, file.size, &scene, error, sizeof(error))) return 0;
    const int ok = pal_glb_to_mpak(&scene, out, error, sizeof(error));
    pal_glb_free(&scene);
    return ok;
}

typedef struct Archive {
    MalphasMpakView      view;
    const GpuMaterial32* materials;
    const MinstRecord64* instances;
    uint32_t             material_count;
    uint32_t             instance_count;
} Archive;

static int find(const Archive* a, const char* path, uint32_t kind, MalphasMpakSlice* out) {
    return malphas_mpak_find_path(&a->view, path, out) == 0 && out->kind == kind && (size_t)(out->data - a->view.base) % 8u == 0u;
}

static int find_mesh(const Archive* a, uint32_t id, MalphasMmeshView* out) {
    MalphasMpakSlice slice;
    char path[64];
    (void)snprintf(path, sizeof(path), "mesh/%u.mmesh", id);
    return find(a, path, 1u, &slice) && malphas_mmesh_parse(slice.data, (size_t)slice.size, out) == 0;
}

/* Everything the renderer checks or assumes about a pack. */
static int open_archive(const PalGlbMpak* pack, Archive* a) {
    MalphasMpakSlice slice;
    MbakManifestC    manifest;
    uint32_t vertices = 0u, triangles = 0u;
    CHECK(malphas_mpak_open_mem(pack->data, pack->size, &a->view) == 0 && a->view.total_size == pack->size, "header, table or checksum");
    CHECK(find(a, "manifest.mbak", 3u, &slice) && slice.size == sizeof(manifest), "manifest");
    memcpy(&manifest, slice.data, sizeof(manifest));
    CHECK(manifest.magic == MALPHAS_MBAK_MAGIC_U64 && manifest.version == 1u && manifest.mesh_count == pack->stats.mesh_count
        && manifest.material_count == pack->stats.material_count, "manifest counts");
    CHECK(find(a, "materials.mmat", 2u, &slice)
        && malphas_mmat_parse(slice.data, (size_t)slice.size, &a->materials, &a->material_count) == 0
        && a->material_count == pack->stats.material_count, "materials");
    CHECK(find(a, "instances.minst", 5u, &slice)
        && malphas_minst_parse(slice.data, (size_t)slice.size, &a->instances, &a->instance_count) == 0
        && a->instance_count == pack->stats.instance_count, "instances");
    for (uint32_t i = 0u; i < a->instance_count; ++i) {
        CHECK(a->instances[i].mesh_id < manifest.mesh_count && a->instances[i].material_id - 1u < a->material_count, "instance ids");
    }
    for (uint32_t id = 0u; id < manifest.mesh_count; ++id) {
        MalphasMmeshView m;
        CHECK(find_mesh(a, id, &m) && m.header.material_index - 1u < a->material_count, "mesh");
        float low[3] = {FLT_MAX, FLT_MAX, FLT_MAX}, high[3] = {-FLT_MAX, -FLT_MAX, -FLT_MAX};
        for (uint32_t i = 0u; i < m.header.vertex_count * 3u; ++i) {
            low[i % 3u]  = fminf(low[i % 3u], m.positions[i]);
            high[i % 3u] = fmaxf(high[i % 3u], m.positions[i]);
        }
        CHECK(memcmp(low, m.header.aabb_min, 12u) == 0 && memcmp(high, m.header.aabb_max, 12u) == 0, "bounds");
        for (uint32_t i = 0u; i < m.header.vertex_count; ++i) {
            const float* n = m.attrs[i].normal;
            const float* t = m.attrs[i].tangent;
            const float  length = sqrtf(t[0] * t[0] + t[1] * t[1] + t[2] * t[2]);
            CHECK(fabsf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2] - 1.0f) < 1e-5f, "normal length");
            CHECK(fabsf(length - 1.0f) < 1e-5f || fabsf(length - 0.5f) < 1e-5f, "tangent sign encoding");
        }
        uint32_t next = 0u;
        for (uint32_t i = 0u; i < m.header.meshlet_count; ++i) {
            const uint32_t* c = &m.meshlets[(size_t)i * 4u];
            CHECK(c[1] == next && c[2] <= 64u && c[3] >= 1u && c[3] <= 124u, "meshlet");
            next += c[3];
        }
        CHECK(next * 3u == m.header.index_count, "meshlets do not cover the mesh");
        vertices += m.header.vertex_count;
        triangles += next;
    }
    CHECK(vertices == pack->stats.vertex_count && triangles == pack->stats.triangle_count, "totals");
    return 0;
}

static int nearly(const float* a, const float* b, uint32_t count) {
    for (uint32_t i = 0u; i < count; ++i) if (!(fabsf(a[i] - b[i]) <= 1e-5f)) return 0;
    return 1;
}

static const char textured[] =
    "{\"pbrMetallicRoughness\":{\"baseColorFactor\":[0.25,0.5,0.75,0.5],\"metallicFactor\":0.125,\"roughnessFactor\":0,"
    "\"baseColorTexture\":{\"index\":0}},\"emissiveTexture\":{\"index\":0},\"emissiveFactor\":[1,0.5,0],"
    "\"extensions\":{\"KHR_materials_emissive_strength\":{\"emissiveStrength\":8}},"
    "\"alphaMode\":\"BLEND\",\"doubleSided\":true}";

static int test_scene(void) {
    static const float first[12]  = {1.0f, 0.0f, 0.0f, 10.0f, 0.0f, 1.0f, 0.0f, 20.0f, 0.0f, 0.0f, 1.0f, 30.0f};
    static const float second[12] = {0.0f, -1.0f, 0.0f, 1.0f, -2.0f, 0.0f, 0.0f, 2.0f, 0.0f, 0.0f, 1.0f, 3.0f};
    static const float corner[8]  = {0.0f, 0.0f, 1.0f, 1.0f, 1.0f, 1.0f, 0.0f, 0.0f}; /* V up the quad: sign +1 */
    static const float planar[2]  = {2.5f, 0.5f};
    static const float glow[3]    = {8.0f, 4.0f, 0.0f};
    const Bytes      file = make_scene(textured, "TEXCOORD_0", 43u);
    PalGlbMpak       pack;
    Archive          a;
    MalphasMmeshView quad, triangle;
    MalphasMpakSlice slice;
    MalphasMtexView  texture;
    CHECK(convert(file, &pack), "scene rejected");
    free(file.data); /* the archive owns its textures */
    if (open_archive(&pack, &a)) return 1;
    CHECK(a.instance_count == 4u && pack.stats.mesh_count == 2u && a.material_count == 2u, "sharing");
    CHECK(nearly(a.instances[0].world, first, 12u) && nearly(a.instances[2].world, second, 12u), "row-major placement");
    CHECK(a.instances[2].mesh_id == 0u && a.instances[3].mesh_id == 1u && a.instances[3].material_id == 2u, "instance ids");

    CHECK(find_mesh(&a, 0u, &quad) && quad.header.vertex_count == 4u && quad.header.index_count == 6u, "unused vertex kept");
    CHECK(quad.header.aabb_max[0] == 2.0f && fabsf(quad.header.bound_radius - sqrtf(1.25f)) < 1e-6f, "quad bounds");
    CHECK(nearly(quad.attrs[1].normal, corner, 5u) && nearly(quad.attrs[1].tangent, corner + 5, 3u), "vertex attributes");
    CHECK(find_mesh(&a, 1u, &triangle) && triangle.header.vertex_count == 3u && triangle.header.material_index == 2u, "triangle");
    CHECK(nearly(triangle.attrs[0].uv, planar, 2u), "planar UVs");

    CHECK(a.materials[0].albedo[2] == 0.75f && a.materials[0].roughness == 0.04f && a.materials[0].metallic == 0.125f, "factors");
    CHECK(nearly(a.materials[0].emissive, glow, 3u), "emissive strength");
    CHECK(a.materials[1].albedo[0] == 1.0f && a.materials[1].roughness == 1.0f && a.materials[1].metallic == 1.0f, "default material");
    uint32_t flags = 0u;
    CHECK(find(&a, "materials_flags.bin", 6u, &slice) && slice.size == 8u, "material flags");
    memcpy(&flags, slice.data, sizeof(flags));
    CHECK(flags == (MALPHAS_MAT_FLAG_ALPHA_BLEND | MALPHAS_MAT_FLAG_DOUBLE_SIDED | 128u << 8u | 128u << 16u), "flag bits");
    CHECK(find(&a, "tex/0_albedo.ktx2", 4u, &slice) && malphas_mtex_parse(slice.data, (size_t)slice.size, &texture) == 0, "base color");
    CHECK(find(&a, "tex/0_emission.ktx2", 4u, &slice) && slice.size == KTX2_BYTES && slice.data[119] == 0x7F, "emission");
    pal_glb_mpak_free(&pack);
    return 0;
}

/* An image is packed exactly when the renderer's own parser takes it. */
static int test_textures(void) {
    static const struct { uint32_t offset; uint32_t value; } edits[] = {
        {12u, 43u}, {12u, 37u}, {12u, 0u}, {12u, 146u}, {12u, 158u}, {20u, 0u}, {20u, 3u}, {20u, 4097u}, {24u, 0xFFFFFFFFu},
        {28u, 2u}, {32u, 2u}, {36u, 6u}, {40u, 0u}, {40u, 2u}, {40u, 14u}, {40u, 0xFFFFFFFFu}, {44u, 1u}, {80u, 105u},
        {84u, 0xFFFFFFFFu}, {88u, 15u}, {92u, 0xFFFFFFFFu}
    };
    for (uint32_t i = 0u; i < sizeof(edits) / sizeof(edits[0]); ++i) {
        const Bytes file = make_scene(textured, "TEXCOORD_0", 43u);
        uint8_t*    image = file.data + file.size - KTX2_BYTES;
        PalGlbMpak      pack;
        Archive         a;
        MalphasMtexView texture;
        put(image + edits[i].offset, edits[i].value, 4u);
        const uint32_t loads = malphas_ktx2_parse(image, KTX2_BYTES, &texture) == 0;
        const uint32_t srgb  = loads && edits[i].value != 37u;
        CHECK(convert(file, &pack), "texture stopped the import");
        if (open_archive(&pack, &a)) return 1;
        CHECK(pack.stats.texture_count == loads + srgb && pack.stats.skipped_texture_count == 2u - loads - srgb, "texture choice");
        CHECK(a.materials[0].emissive[0] == (srgb ? 8.0f : 0.0f), "emission without its map");
        pal_glb_mpak_free(&pack);
        free(file.data);
    }

    static const struct { const char* material; uint32_t packed, skipped; } cases[] = {
        {"{\"normalTexture\":{\"index\":0}}", 1u, 0u},
        {"{\"normalTexture\":{\"index\":0},\"pbrMetallicRoughness\":{\"metallicRoughnessTexture\":{\"index\":0}}}", 1u, 0u},
        {"{\"pbrMetallicRoughness\":{\"metallicRoughnessTexture\":{\"index\":0}}}", 0u, 1u},
        {"{\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0}},\"normalTexture\":{\"index\":0,\"texCoord\":1}}", 1u, 1u},
        {"{\"emissiveTexture\":{\"index\":0,\"texCoord\":1}}", 0u, 1u},
        {"{\"occlusionTexture\":{\"index\":0}}", 0u, 0u}
    };
    for (uint32_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        const Bytes file = make_scene(cases[i].material, "TEXCOORD_0", 43u);
        PalGlbMpak  pack;
        CHECK(convert(file, &pack) && pack.stats.texture_count == cases[i].packed
            && pack.stats.skipped_texture_count == cases[i].skipped, cases[i].material);
        pal_glb_mpak_free(&pack);
        free(file.data);
    }
    return 0;
}

static Bytes read_file(const char* path) {
    Bytes out = {NULL, 0u};
    FILE* file = fopen(path, "rb");
    if (!file) return out;
    out.data = (uint8_t*)malloc(4u << 20u);
    if (out.data) out.size = fread(out.data, 1u, 4u << 20u, file);
    (void)fclose(file);
    return out;
}

static int write_file(const char* path, Bytes bytes) {
    FILE* file = fopen(path, "wb");
    if (!file) return 0;
    const int ok = fwrite(bytes.data, 1u, bytes.size, file) == bytes.size;
    return fclose(file) == 0 && ok;
}

static int test_sanctum(void) {
    const Bytes     file = read_file("assets/malphas_sanctum.glb");
    PalGlbMpakStats stats;
    PalGlbScene     scene;
    PalGlbMpak      pack;
    Archive         a;
    CHECK(file.data, "assets/malphas_sanctum.glb is missing, run from the repository root");
    CHECK(pal_glb_parse(file.data, file.size, &scene, error, sizeof(error)), "Sanctum rejected");
    CHECK(pal_glb_to_mpak(&scene, &pack, error, sizeof(error)), "Sanctum not converted");
    if (open_archive(&pack, &a)) return 1;
    CHECK(a.view.entry_count == 15u && pack.stats.mesh_count == 11u && a.instance_count == 11u && a.material_count == 10u, "counts");
    CHECK(pack.stats.vertex_count == 23859u && pack.stats.triangle_count == 26884u, "geometry totals");
    for (uint32_t i = 0u; i < pack.stats.mesh_count; ++i) {
        const PalGlbPrimitive* p = &scene.primitives[i];
        MalphasMmeshView m;
        CHECK(find_mesh(&a, i, &m) && m.header.vertex_count == p->vertex_count && m.header.index_count == p->index_count
            && m.header.material_index == (uint32_t)p->material_index + 1u, "mesh header");
        CHECK(memcmp(m.positions, p->positions, (size_t)p->vertex_count * 12u) == 0, "positions");
        uint64_t packed = 0u, source = 0u;
        for (uint32_t k = 0u; k < p->index_count; k += 3u) {
            packed += malphas_fnv1a_64(&m.indices[k], 12u);
            source += malphas_fnv1a_64(&p->indices[k], 12u);
        }
        CHECK(packed == source, "triangles changed");
    }
    pal_glb_free(&scene);

    CHECK(pal_glb_file_to_mpak_file("assets/malphas_sanctum.glb", OUT_PATH, &stats, error, sizeof(error)), "file conversion");
    const Bytes written = read_file(OUT_PATH);
    CHECK(written.size == pack.size && memcmp(written.data, pack.data, pack.size) == 0
        && memcmp(&stats, &pack.stats, sizeof(stats)) == 0, "file differs from memory");
    printf("sanctum: %u entries, %u meshes, %u vertices, %u triangles, %u materials, %llu bytes\n", a.view.entry_count,
        stats.mesh_count, stats.vertex_count, stats.triangle_count, stats.material_count, (unsigned long long)pack.size);

    /* A failed import leaves the previous archive alone. */
    const Bytes truncated = {file.data, file.size - 1u};
    static const char* const outputs[2] = {OUT_PATH, "no_such_directory/" OUT_PATH};
    CHECK(write_file(IN_PATH, truncated), "cannot write the truncated input");
    CHECK(!pal_glb_file_to_mpak_file(IN_PATH, outputs[0], &stats, error, sizeof(error)) && strstr(error, "truncated"), "truncated file");
    CHECK(!pal_glb_file_to_mpak_file("no_such_file.glb", outputs[0], &stats, error, sizeof(error)) && strstr(error, "read"), "no input");
    CHECK(!pal_glb_file_to_mpak_file("assets/malphas_sanctum.glb", outputs[1], &stats, error, sizeof(error))
        && strstr(error, "write") && stats.mesh_count == 0u, "unwritable output");
    const Bytes kept = read_file(OUT_PATH);
    CHECK(kept.size == written.size && memcmp(kept.data, written.data, kept.size) == 0, "archive changed by a failed import");
    CHECK(remove(OUT_PATH) == 0 && !pal_glb_file_to_mpak_file(IN_PATH, OUT_PATH, &stats, error, sizeof(error)), "truncated file");
    CHECK(!read_file(OUT_PATH).data && remove(IN_PATH) == 0, "partial output");
    free(kept.data);
    free(written.data);
    free(file.data);
    pal_glb_mpak_free(&pack);
    return 0;
}

/* A file without nodes places each mesh once. Authored tangents keep their sign. */
static int test_library(void) {
    static float     positions[9] = {0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f};
    static float     normals[9]   = {0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f};
    static float     tangents[12] = {0.0f, 2.0f, 0.0f, -1.0f, 0.0f, 2.0f, 0.0f, 1.0f, 0.0f, 2.0f, 0.0f, 1.0f};
    static uint32_t  indices[3]   = {0u, 1u, 2u};
    PalGlbMesh       meshes[2]    = {{NULL, 0u, 1u}, {NULL, 0u, 1u}};
    PalGlbPrimitive  primitive    = {positions, normals, tangents, {NULL, NULL}, indices, 3u, 3u, -1, 0u};
    PalGlbScene      s            = {meshes, &primitive, NULL, NULL, 2u, 1u, 0u, 0u};
    PalGlbMpak       pack;
    Archive          a;
    MalphasMmeshView m;
    CHECK(pal_glb_to_mpak(&s, &pack, error, sizeof(error)), "mesh library rejected");
    if (open_archive(&pack, &a)) return 1;
    CHECK(a.instance_count == 2u && pack.stats.mesh_count == 1u && a.instances[1].world[5] == 1.0f, "library placement");
    CHECK(find_mesh(&a, 0u, &m) && m.attrs[0].tangent[1] == 0.5f && m.attrs[1].tangent[1] == 1.0f, "authored tangents");
    pal_glb_mpak_free(&pack);
    return 0;
}

static int expect_rejected(const PalGlbScene* scene, const char* message) {
    PalGlbMpak pack, zero;
    memset(&pack, 0xA5, sizeof(pack));
    memset(&zero, 0, sizeof(zero));
    CHECK(!pal_glb_to_mpak(scene, &pack, error, sizeof(error)) && strstr(error, message), message);
    CHECK(memcmp(&pack, &zero, sizeof(pack)) == 0, "output not zeroed after a failure");
    return 0;
}

static int test_rejected_scenes(void) {
    enum { MANY = 65537 };
    static float    positions[9] = {0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f};
    static float    normals[9]   = {0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f};
    static uint32_t indices[3]   = {0u, 1u, 2u};
    PalGlbMesh       mesh       = {NULL, 0u, 1u};
    PalGlbPrimitive* primitives = (PalGlbPrimitive*)calloc(2049u, sizeof(PalGlbPrimitive));
    PalGlbNode*      nodes      = (PalGlbNode*)calloc(MANY, sizeof(PalGlbNode));
    PalGlbMaterial*  materials  = (PalGlbMaterial*)calloc(513u, sizeof(PalGlbMaterial));
    uint32_t*        long_list  = (uint32_t*)calloc(4194306u, sizeof(uint32_t));
    CHECK(primitives && nodes && materials && long_list, "out of memory");
    const PalGlbPrimitive triangle = {positions, normals, NULL, {NULL, NULL}, indices, 3u, 3u, -1, 0u};
    for (uint32_t i = 0u; i < 2049u; ++i) primitives[i] = triangle;
    for (uint32_t i = 0u; i < MANY; ++i) nodes[i].in_scene = 1u;
    PalGlbScene s = {&mesh, primitives, materials, nodes, 1u, 2049u, 0u, 1u};
    PalGlbMpak  pack;

    s.material_count = 511u;
    CHECK(pal_glb_to_mpak(&s, &pack, error, sizeof(error)) && pack.stats.material_count == 512u, "512 materials rejected");
    pal_glb_mpak_free(&pack);
    s.material_count = 512u;
    if (expect_rejected(&s, "513 materials")) return 1;
    s.material_count = 0u;
    mesh.primitive_count = 2048u;
    CHECK(pal_glb_to_mpak(&s, &pack, error, sizeof(error)) && pack.stats.mesh_count == 2048u, "2048 meshes rejected");
    pal_glb_mpak_free(&pack);
    mesh.primitive_count = 2049u;
    if (expect_rejected(&s, "more than 2048 meshes")) return 1;
    mesh.primitive_count = 1u;
    s.node_count = MANY - 1u;
    CHECK(pal_glb_to_mpak(&s, &pack, error, sizeof(error)) && pack.stats.instance_count == 65536u, "65536 placements rejected");
    pal_glb_mpak_free(&pack);
    s.node_count = MANY;
    if (expect_rejected(&s, "65536 placements")) return 1;
    s.node_count = 1u;
    nodes[0].in_scene = 0u;
    if (expect_rejected(&s, "places no mesh")) return 1;
    nodes[0].in_scene = 1u;
    primitives[0].indices     = long_list;
    primitives[0].index_count = 4194306u;
    if (expect_rejected(&s, "4194304 indices")) return 1;
    primitives[0] = triangle;
    positions[0] = positions[1] = -FLT_MAX;
    positions[3] = positions[4] = FLT_MAX;
    if (expect_rejected(&s, "bounds out of range")) return 1;
    free(primitives);
    free(nodes);
    free(materials);
    free(long_list);

    const Bytes file = make_scene(textured, "UNUSED", 43u);
    CHECK(!convert(file, &pack) && strstr(error, "lacks TEXCOORD_0"), "textured mesh without UVs");
    free(file.data);
    return 0;
}

/* Whatever the parser accepts either converts to a pack that opens or fails with a message. */
static int test_mutations(void) {
    const Bytes seed = make_scene(textured, "TEXCOORD_0", 43u);
    uint32_t    state = 0x9E3779B9u, converted = 0u;
    for (uint32_t round = 0u; round < 20000u; ++round) {
        Bytes      file = {(uint8_t*)malloc(seed.size), seed.size};
        PalGlbMpak pack;
        Archive    a;
        CHECK(file.data, "out of memory");
        memcpy(file.data, seed.data, seed.size);
        for (uint32_t i = 0u; i < 2u; ++i) {
            state ^= state << 13u;
            state ^= state >> 17u;
            state ^= state << 5u;
            /* Most edits hit the binary chunk, which the parser accepts more often than broken JSON. */
            const size_t range = state % 8u ? QUAD_BIN : seed.size;
            file.data[seed.size - 1u - (state >> 8u) % range] = (uint8_t)(state >> 3u);
        }
        if (convert(file, &pack)) {
            if (open_archive(&pack, &a)) return 1;
            ++converted;
        } else {
            CHECK(error[0] != '\0' && !pack.data, "failure without a message");
        }
        pal_glb_mpak_free(&pack);
        free(file.data);
    }
    free(seed.data);
    printf("mutations: 20000 inputs, %u converted\n", converted);
    return 0;
}

int main(void) {
    if (test_scene() || test_textures() || test_sanctum() || test_library() || test_rejected_scenes() || test_mutations()) return 1;
    printf("PASS pal_glb_mpak\n");
    return 0;
}
