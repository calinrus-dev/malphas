/*
 * Binary glTF parser tests: synthetic files built in memory, the checked-in Sanctum scene, a rejection
 * table, truncation at every byte and seeded mutation. Run from the repository root. Inputs are exact
 * heap blocks so that ASan reports any read past the end.
 */
#include "pal_glb.h"

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s (%s)\n", __FILE__, __LINE__, msg, error);            \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

#define BIN_CAP         4096u
#define MUTATIONS       20000u
#define ASSET_MUTATIONS 300u

static char error[256];

typedef struct Bytes {
    uint8_t* data;
    size_t   size;
} Bytes;

typedef struct Bin {
    uint8_t  data[BIN_CAP];
    uint32_t size;
} Bin;

static void put(uint8_t* out, uint32_t value, uint32_t bytes) {
    for (uint32_t i = 0u; i < bytes; ++i) out[i] = (uint8_t)(value >> (8u * i));
}

static void bin_uint(Bin* b, uint32_t value, uint32_t bytes) {
    put(b->data + b->size, value, bytes);
    b->size += bytes;
}

static void bin_floats(Bin* b, const float* values, uint32_t count) {
    for (uint32_t i = 0u; i < count; ++i) {
        uint32_t bits;
        memcpy(&bits, &values[i], sizeof(bits));
        bin_uint(b, bits, 4u);
    }
}

/* Without a payload there is no BIN chunk. */
static Bytes make_glb(const char* json, const uint8_t* bin, uint32_t bin_size) {
    const uint32_t json_size = (uint32_t)strlen(json);
    const uint32_t json_pad  = (json_size + 3u) & ~3u;
    const uint32_t bin_pad   = (bin_size + 3u) & ~3u;
    Bytes out;
    out.size = 20u + (size_t)json_pad + (bin ? 8u + (size_t)bin_pad : 0u);
    out.data = (uint8_t*)calloc(out.size, 1u);
    if (!out.data) exit(2);
    put(out.data, 0x46546C67u, 4u);
    put(out.data + 4, 2u, 4u);
    put(out.data + 8, (uint32_t)out.size, 4u);
    put(out.data + 12, json_pad, 4u);
    put(out.data + 16, 0x4E4F534Au, 4u);
    memset(out.data + 20, ' ', json_pad);
    memcpy(out.data + 20, json, json_size);
    if (bin) {
        put(out.data + 20u + json_pad, bin_pad, 4u);
        put(out.data + 24u + json_pad, 0x004E4942u, 4u);
        memcpy(out.data + 28u + json_pad, bin, bin_size);
    }
    return out;
}

static int parse(Bytes file, PalGlbScene* scene) {
    return pal_glb_parse(file.data, file.size, scene, error, sizeof(error));
}

static int nearly(const float* a, const float* b, uint32_t count) {
    for (uint32_t i = 0u; i < count; ++i) {
        if (!(fabsf(a[i] - b[i]) <= 1e-5f)) return 0;
    }
    return 1;
}

/* ---- Fixtures ---- */

static const char triangle_json[] =
    "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":36}],"
    "\"bufferViews\":[{\"buffer\":0,\"byteLength\":36}],"
    "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}],"
    "\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}],"
    "\"nodes\":[{\"mesh\":0}],\"scenes\":[{\"nodes\":[0]}],\"scene\":0}";

static Bin triangle_bin(void) {
    static const float positions[9] = {0.0f, 0.0f, 0.0f, 2.0f, 0.0f, 0.0f, 0.0f, 3.0f, 0.0f};
    Bin b = {{0u}, 0u};
    bin_floats(&b, positions, 9u);
    return b;
}

/* 24 vertices with interleaved position, normal and uv (32-byte stride), then 36 indices. */
static Bytes make_cube(uint32_t index_bytes, int with_normals) {
    static const uint32_t corners[6] = {0u, 1u, 2u, 0u, 2u, 3u};
    char json[1200];
    Bin  b = {{0u}, 0u};
    for (uint32_t face = 0u; face < 6u; ++face) {
        const uint32_t axis = face / 2u, u = (axis + 1u) % 3u, v = (axis + 2u) % 3u;
        const float    side = face % 2u ? -1.0f : 1.0f;
        for (uint32_t k = 0u; k < 4u; ++k) {
            const float s = k == 1u || k == 2u ? 1.0f : 0.0f, t = k >= 2u ? 1.0f : 0.0f;
            float vertex[8] = {0.0f};
            vertex[axis] = side;
            vertex[u] = (s * 2.0f - 1.0f) * side;
            vertex[v] = t * 2.0f - 1.0f;
            vertex[3u + axis] = side;
            vertex[6] = s;
            vertex[7] = t;
            bin_floats(&b, vertex, 8u);
        }
    }
    for (uint32_t i = 0u; i < 36u; ++i) bin_uint(&b, i / 6u * 4u + corners[i % 6u], index_bytes);
    (void)snprintf(json, sizeof(json),
        "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":%u}],\"bufferViews\":["
        "{\"buffer\":0,\"byteLength\":768,\"byteStride\":32},{\"buffer\":0,\"byteOffset\":768,\"byteLength\":%u}],"
        "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":24,\"type\":\"VEC3\"},"
        "{\"bufferView\":0,\"byteOffset\":12,\"componentType\":5126,\"count\":24,\"type\":\"VEC3\"},"
        "{\"bufferView\":0,\"byteOffset\":24,\"componentType\":5126,\"count\":24,\"type\":\"VEC2\"},"
        "{\"bufferView\":1,\"componentType\":%u,\"count\":36,\"type\":\"SCALAR\"}],"
        "\"meshes\":[{\"name\":\"cube\",\"primitives\":[{\"attributes\":{\"POSITION\":0,%s\"TEXCOORD_0\":2},"
        "\"indices\":3}]}],\"nodes\":[{\"mesh\":0}]}",
        b.size, index_bytes * 36u, index_bytes == 1u ? 5121u : index_bytes == 2u ? 5123u : 5125u,
        with_normals ? "\"NORMAL\":1," : "");
    return make_glb(json, b.data, b.size);
}

/* Two meshes and five nodes. Node 4 is outside the default scene. The last name is escaped UTF-8. */
static Bytes make_hierarchy(void) {
    const Bin b = triangle_bin();
    return make_glb(
        "{\"asset\":{\"version\":\"2.0\",\"minVersion\":\"2.0\"},\"buffers\":[{\"byteLength\":36}],"
        "\"bufferViews\":[{\"buffer\":0,\"byteLength\":36}],"
        "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}],"
        "\"meshes\":[{\"name\":\"a\",\"primitives\":[{\"attributes\":{\"POSITION\":0}},{\"attributes\":{\"POSITION\":0}}]},"
        "{\"name\":\"b\",\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}],"
        "\"nodes\":[{\"name\":\"leaf\",\"mesh\":1,\"translation\":[1,0,0]},"
        "{\"name\":\"root\",\"children\":[2,3],\"translation\":[10,20,30],"
        "\"rotation\":[0,0,0.70710678118654757,0.70710678118654757],\"scale\":[2,2,2]},"
        "{\"name\":\"matrix\",\"children\":[0],\"matrix\":[1,0,0,0,0,1,0,0,0,0,1,0,0,5,0,1]},"
        "{\"mesh\":0},{\"name\":\"\\u7acb\\ud83d\\ude00\\n\\u00e9\"}],"
        "\"scenes\":[{\"nodes\":[4]},{\"nodes\":[1]}],\"scene\":1}", b.data, b.size);
}

/* Unorm UVs, tangents, one image of each format, and textures that name them through extensions. Images start at byte 156. */
static Bytes make_material(void) {
    static const uint8_t images[28] = {
        0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n', 0xFF, 0xD8, 0xFF, 0xE0,
        0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, '\r', '\n', 0x1A, '\n', 'R', 'I', 'F', 'F'
    };
    static const float normals[9]   = {0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f};
    static const float tangents[12] = {1.0f, 0.0f, 0.0f, -1.0f, 1.0f, 0.0f, 0.0f, -1.0f, 1.0f, 0.0f, 0.0f, -1.0f};
    static const uint32_t uvs[6]    = {0u, 65535u, 13107u, 0u, 65535u, 26214u};
    static const uint8_t  bytes[24] = {0u, 255u, 0u, 0u, 51u, 0u, 0u, 0u, 255u, 102u};
    Bin b = triangle_bin();
    bin_floats(&b, normals, 9u);
    bin_floats(&b, tangents, 12u);
    for (uint32_t i = 0u; i < 6u; ++i) bin_uint(&b, uvs[i], 2u);
    for (uint32_t i = 0u; i < 24u; ++i) bin_uint(&b, bytes[i], 1u);
    for (uint32_t i = 0u; i < 28u; ++i) bin_uint(&b, images[i], 1u);
    return make_glb(
        "{\"asset\":{\"version\":\"2.0\"},\"extensionsRequired\":[\"KHR_texture_basisu\",\"EXT_texture_webp\"],\"buffers\":[{\"byteLength\":184}],"
        "\"bufferViews\":[{\"buffer\":0,\"byteLength\":156},{\"buffer\":0,\"byteOffset\":156,\"byteLength\":8},"
        "{\"buffer\":0,\"byteOffset\":164,\"byteLength\":4},{\"buffer\":0,\"byteOffset\":168,\"byteLength\":12},"
        "{\"buffer\":0,\"byteOffset\":132,\"byteLength\":12,\"byteStride\":4},{\"buffer\":0,\"byteOffset\":180,\"byteLength\":4}],"
        "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"},"
        "{\"bufferView\":0,\"byteOffset\":36,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"},"
        "{\"bufferView\":0,\"byteOffset\":72,\"componentType\":5126,\"count\":3,\"type\":\"VEC4\"},"
        "{\"bufferView\":0,\"byteOffset\":120,\"componentType\":5123,\"normalized\":true,\"count\":3,\"type\":\"VEC2\"},"
        "{\"bufferView\":4,\"componentType\":5121,\"normalized\":true,\"count\":3,\"type\":\"VEC2\"}],"
        "\"images\":[{\"bufferView\":1,\"mimeType\":\"image/png\"},{\"bufferView\":2,\"mimeType\":\"image/jpeg\"},"
        "{\"bufferView\":3,\"mimeType\":\"image/ktx2\"},{\"uri\":\"unused.webp\"},{\"bufferView\":5,\"mimeType\":\"image/webp\"}],"
        "\"textures\":[{\"source\":0},{\"source\":1},{\"extensions\":{\"KHR_texture_basisu\":{\"source\":2}}},"
        "{\"source\":1,\"extensions\":{\"KHR_texture_basisu\":{\"source\":2}}},{\"extensions\":{\"EXT_texture_webp\":{\"source\":4}}}],"
        "\"materials\":[{\"name\":\"paint\",\"pbrMetallicRoughness\":{\"baseColorFactor\":[0.25,0.5,0.75,1e0],"
        "\"metallicFactor\":0.125,\"roughnessFactor\":0.625,\"baseColorTexture\":{\"index\":2},"
        "\"metallicRoughnessTexture\":{\"index\":1}},\"normalTexture\":{\"index\":0,\"scale\":-2,\"texCoord\":1},"
        "\"occlusionTexture\":{\"index\":1,\"strength\":0.5},\"emissiveFactor\":[1,0.5,0],"
        "\"extensions\":{\"KHR_materials_emissive_strength\":{\"emissiveStrength\":8}},"
        "\"alphaMode\":\"MASK\",\"alphaCutoff\":0.25,\"doubleSided\":true},{},"
        "{\"normalTexture\":{\"index\":3},\"emissiveTexture\":{\"index\":4}}],"
        "\"meshes\":[{\"primitives\":[{\"mode\":4,\"material\":0,\"attributes\":{\"POSITION\":0,\"NORMAL\":1,\"TANGENT\":2,"
        "\"TEXCOORD_0\":3,\"TEXCOORD_1\":4}}]}]}", b.data, b.size);
}

/* ---- Valid files ---- */

static int test_triangle(void) {
    static const float up[9] = {0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f};
    const Bin   b    = triangle_bin();
    const Bytes file = make_glb(triangle_json, b.data, b.size);
    PalGlbScene s;
    CHECK(parse(file, &s), "triangle rejected");
    CHECK(s.mesh_count == 1u && s.primitive_count == 1u && s.node_count == 1u && s.material_count == 0u, "counts");
    const PalGlbPrimitive* p = &s.primitives[0];
    CHECK(p->vertex_count == 3u && p->index_count == 3u && p->indices[1] == 1u && p->indices[2] == 2u, "indices");
    CHECK(p->positions[3] == 2.0f && p->positions[7] == 3.0f && p->material_index == -1, "positions");
    CHECK(p->normals_generated && nearly(p->normals, up, 9u) && !p->tangents && !p->uvs[0], "attributes");
    CHECK(s.nodes[0].in_scene && s.nodes[0].parent_index == -1 && !s.nodes[0].name, "node");
    pal_glb_free(&s);
    pal_glb_free(&s);
    free(file.data);
    return 0;
}

static int test_cube(void) {
    for (uint32_t bytes = 1u; bytes <= 4u; bytes *= 2u) {
        for (int authored = 0; authored < 2; ++authored) {
            const Bytes file = make_cube(bytes, authored);
            PalGlbScene s;
            CHECK(parse(file, &s), "cube rejected");
            const PalGlbPrimitive* p = &s.primitives[0];
            CHECK(p->vertex_count == 24u && p->index_count == 36u && p->indices[35] == 23u, "cube counts");
            CHECK(p->normals_generated == (uint32_t)!authored && strcmp(s.meshes[0].name, "cube") == 0, "cube flags");
            for (uint32_t v = 0u; v < 24u; ++v) {
                float expected[3] = {0.0f, 0.0f, 0.0f};
                expected[v / 8u] = v / 4u % 2u ? -1.0f : 1.0f;
                CHECK(nearly(&p->normals[v * 3u], expected, 3u), "cube normal");
                CHECK(p->positions[v * 3u + v / 8u] == expected[v / 8u], "cube position");
                CHECK(p->uvs[0][v * 2u + 1u] == (v % 4u >= 2u ? 1.0f : 0.0f), "cube uv");
            }
            pal_glb_free(&s);
            free(file.data);
        }
    }
    return 0;
}

static int test_hierarchy(void) {
    static const float root[16] = {0, 2, 0, 0, -2, 0, 0, 0, 0, 0, 2, 0, 10, 20, 30, 1};
    static const float leaf[16] = {0, 2, 0, 0, -2, 0, 0, 0, 0, 0, 2, 0, 0, 22, 30, 1};
    const Bytes file = make_hierarchy();
    PalGlbScene s;
    CHECK(parse(file, &s), "hierarchy rejected");
    CHECK(s.mesh_count == 2u && s.primitive_count == 3u && s.meshes[1].first_primitive == 2u, "mesh ranges");
    CHECK(s.nodes[0].parent_index == 2 && s.nodes[2].parent_index == 1 && s.nodes[1].parent_index == -1, "parents");
    CHECK(s.nodes[0].mesh_index == 1 && s.nodes[3].mesh_index == 0 && s.nodes[1].mesh_index == -1, "node meshes");
    CHECK(nearly(s.nodes[1].world, root, 16u) && nearly(s.nodes[3].world, root, 16u), "root transform");
    CHECK(nearly(s.nodes[0].world, leaf, 16u) && s.nodes[0].local[12] == 1.0f, "leaf transform");
    CHECK(s.nodes[0].in_scene && s.nodes[3].in_scene && !s.nodes[4].in_scene, "scene membership");
    CHECK(strcmp(s.nodes[4].name, "\xE7\xAB\x8B\xF0\x9F\x98\x80\n\xC3\xA9") == 0, "escaped name");
    pal_glb_free(&s);
    free(file.data);
    return 0;
}

static int test_material(void) {
    static const float color[4] = {0.25f, 0.5f, 0.75f, 1.0f};
    static const float uv0[6]   = {0.0f, 1.0f, 0.2f, 0.0f, 1.0f, 0.4f};
    static const float uv1[6]   = {0.0f, 1.0f, 0.2f, 0.0f, 1.0f, 0.4f};
    const Bytes    file = make_material();
    const uint8_t* bin  = file.data + file.size - 184u;
    PalGlbScene    s;
    CHECK(parse(file, &s), "material rejected");
    const PalGlbMaterial* m = &s.materials[0];
    CHECK(nearly(m->base_color, color, 4u) && m->metallic == 0.125f && m->roughness == 0.625f, "metallic-roughness");
    CHECK(m->emissive[1] == 0.5f && m->emissive_strength == 8.0f && m->double_sided, "emission");
    CHECK(m->alpha_mode == PAL_GLB_ALPHA_MASK && m->alpha_cutoff == 0.25f && strcmp(m->name, "paint") == 0, "alpha");
    CHECK(m->base_color_texture.format == PAL_GLB_IMAGE_KTX2 && m->base_color_texture.data == bin + 168
        && m->base_color_texture.size == 12u && m->base_color_texture.image_index == 2, "KTX2 slice");
    CHECK(m->normal_texture.format == PAL_GLB_IMAGE_PNG && m->normal_texture.data == bin + 156
        && m->normal_texture.scale == -2.0f && m->normal_texture.uv_set == 1u, "PNG slice");
    CHECK(m->occlusion_texture.format == PAL_GLB_IMAGE_JPEG && m->occlusion_texture.scale == 0.5f, "JPEG slice");
    CHECK(m->emissive_texture.image_index == -1 && !m->emissive_texture.data, "absent texture");
    CHECK(s.materials[1].metallic == 1.0f && s.materials[1].base_color[3] == 1.0f
        && s.materials[1].alpha_cutoff == 0.5f && s.materials[1].normal_texture.image_index == -1, "defaults");
    CHECK(s.materials[2].normal_texture.format == PAL_GLB_IMAGE_JPEG, "the JPEG wins over its KTX2 copy");
    CHECK(s.materials[2].emissive_texture.format == PAL_GLB_IMAGE_WEBP && s.materials[2].emissive_texture.data == bin + 180, "WebP slice");
    const PalGlbPrimitive* p = &s.primitives[0];
    CHECK(nearly(p->uvs[0], uv0, 6u) && nearly(p->uvs[1], uv1, 6u), "unorm uvs");
    CHECK(p->tangents[3] == -1.0f && !p->normals_generated && p->normals[8] == 1.0f, "tangents");
    pal_glb_free(&s);
    free(file.data);
    return 0;
}

static int test_numbers(void) {
    static const char* const accepted[] = {
        "0", "-0", "1e2", "1E+2", "0.1", "-12.5e-3", "3.4028234e38", "1e-45", "1e-400", "0.20999999344348907",
        "123456789012345678901234567890", "0.000000000000000000000000000012345678901234567890123", "16777217"
    };
    static const char* const rejected[] = {
        "NaN", "Infinity", "-Infinity", "nan", "01", "-", "+1", ".5", "1.", "1e", "1e+", "0x10", "1e999", "-1e999", "3.5e38"
    };
    char json[256];
    PalGlbScene s;
    for (uint32_t i = 0u; i < (sizeof(accepted) + sizeof(rejected)) / sizeof(accepted[0]); ++i) {
        const uint32_t valid = sizeof(accepted) / sizeof(accepted[0]);
        const char*    text  = i < valid ? accepted[i] : rejected[i - valid];
        (void)snprintf(json, sizeof(json), "{\"asset\":{\"version\":\"2.0\"},\"nodes\":[{\"translation\":[%s,0,0]}]}", text);
        const Bytes file = make_glb(json, NULL, 0u);
        const int   ok   = parse(file, &s);
        CHECK(ok == (i < valid), text);
        if (ok) CHECK(s.nodes[0].world[12] == strtof(text, NULL), text);
        pal_glb_free(&s);
        free(file.data);
    }
    return 0;
}

/* The packed copies work in blocks, so every element of a longer accessor is corrupted in turn. */
static int test_packed_accessors(void) {
    enum { VERTICES = 300, FLOATS = VERTICES * 3 };
    uint8_t bin[(FLOATS + VERTICES) * 4];
    for (uint32_t i = 0u; i < FLOATS; ++i) {
        const float value = (float)i;
        memcpy(bin + i * 4u, &value, sizeof(value));
    }
    for (uint32_t i = 0u; i < VERTICES; ++i) put(bin + (FLOATS + i) * 4u, VERTICES - 1u - i, 4u);
    Bytes file = make_glb(
        "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":4800}],"
        "\"bufferViews\":[{\"buffer\":0,\"byteLength\":3600},{\"buffer\":0,\"byteOffset\":3600,\"byteLength\":1200}],"
        "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":300,\"type\":\"VEC3\"},"
        "{\"bufferView\":1,\"componentType\":5125,\"count\":300,\"type\":\"SCALAR\"}],"
        "\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0},\"indices\":1}]}]}",
        bin, sizeof(bin)
    );
    uint8_t*    payload = file.data + file.size - sizeof(bin);
    PalGlbScene scene;
    CHECK(parse(file, &scene), "long accessors parse");
    CHECK(memcmp(scene.primitives[0].positions, bin, FLOATS * 4u) == 0, "every position is copied");
    CHECK(memcmp(scene.primitives[0].indices, bin + FLOATS * 4u, VERTICES * 4u) == 0, "every index is copied");
    pal_glb_free(&scene);
    for (uint32_t i = 0u; i < FLOATS + VERTICES; ++i) {
        put(payload + i * 4u, i < FLOATS ? 0x7FC00000u : VERTICES, 4u);
        CHECK(!parse(file, &scene), "an invalid element is rejected at any position");
        memcpy(payload + i * 4u, bin + i * 4u, 4u);
    }
    free(file.data);
    return 0;
}

static int test_sanctum(Bytes* out) {
    Bytes       file = {NULL, 935792u};
    FILE*       f    = fopen("assets/malphas_sanctum.glb", "rb");
    PalGlbScene s;
    CHECK(f != NULL, "assets/malphas_sanctum.glb is missing, run from the repository root");
    file.data = (uint8_t*)malloc(file.size);
    CHECK(file.data && fread(file.data, 1u, file.size, f) == file.size && fgetc(f) == EOF, "asset size changed");
    fclose(f);
    CHECK(parse(file, &s), "Sanctum rejected");
    CHECK(s.mesh_count == 11u && s.primitive_count == 11u && s.node_count == 11u && s.material_count == 10u, "counts");
    CHECK(strcmp(s.nodes[0].name, "00_raven_monolith") == 0 && s.primitives[0].vertex_count == 1220u, "monolith");
    CHECK(s.materials[1].base_color[1] == 0.65f && s.materials[1].roughness == 0.14f, "brass");
    for (uint32_t i = 0u; i < s.primitive_count; ++i) {
        const PalGlbPrimitive* p = &s.primitives[i];
        for (uint32_t v = 0u; v < p->vertex_count * 3u; v += 3u) {
            const float* n = &p->normals[v];
            CHECK(fabsf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2] - 1.0f) < 1e-3f, "normal length");
        }
    }
    pal_glb_free(&s);
    *out = file;
    return 0;
}

/* ---- Rejection ---- */

/* Replaces the first occurrence of find in the triangle document. */
static Bytes edit_triangle(const char* find, const char* replacement) {
    static char json[1024];
    const Bin   b  = triangle_bin();
    const char* at = strstr(triangle_json, find);
    if (!at) exit(2);
    (void)snprintf(json, sizeof(json), "%.*s%s%s", (int)(at - triangle_json), triangle_json, replacement, at + strlen(find));
    return make_glb(json, b.data, b.size);
}

static int expect_rejected(Bytes file, const char* message, const char* what) {
    PalGlbScene s, zero;
    memset(&s, 0xA5, sizeof(s));
    memset(&zero, 0, sizeof(zero));
    CHECK(!parse(file, &s), what);
    CHECK(memcmp(&s, &zero, sizeof(s)) == 0, "scene not zeroed after a failure");
    CHECK(strstr(error, message) != NULL, what);
    free(file.data);
    return 0;
}

static int test_rejected_documents(void) {
    static const struct { const char* find; const char* replacement; const char* message; } cases[] = {
        {"\"2.0\"", "\"1.0\"", "asset version"},
        {"\"2.0\"", "\"2.1\",\"minVersion\":\"2.1\"", "asset version"},
        {"\"asset\"", "\"other\"", "missing 'asset'"},
        {"{\"asset\"", "[{\"asset\"", "expected ','"},
        {"\"scene\":0}", "\"scene\":0", "closing bracket"},
        {"\"scene\":0}", "\"scene\":0}}", "trailing characters"},
        {"\"scene\":0}", "\"scene\":0,}", "object key"},
        {"\"scene\":0}", "\"scene\":1}", "'scene' 1 is out of range"},
        {"\"scene\":0}", "\"x\":\"\\ud800\"}", "invalid string"},
        {"\"scene\":0}", "\"x\":\"\xC0\x80\"}", "invalid string"},
        {"\"scene\":0}", "\"x\":\"\xED\xA0\x80\"}", "invalid string"},
        {"\"scene\":0}", "\"x\":\"\t\"}", "invalid string"},
        {"\"scene\":0}", "\"x\":\"", "unterminated string"},
        {"\"scene\":0}", "\"x\":tru}", "unexpected character"},
        {"\"scene\":0}", "\"extensionsRequired\":[\"KHR_draco_mesh_compression\"]}", "required extension"},
        {"\"byteLength\":36", "\"byteLength\":37", "BIN chunk"},
        {"\"byteLength\":36", "\"byteLength\":36,\"uri\":\"a.bin\"", "external buffers"},
        {"\"buffer\":0", "\"byteOffset\":4,\"buffer\":0", "outside its buffer"},
        {"\"buffer\":0", "\"byteOffset\":4294967295,\"buffer\":0", "outside its buffer"},
        {"\"buffer\":0", "\"byteOffset\":4294967296,\"buffer\":0", "32-bit integer"},
        {"\"buffer\":0", "\"byteStride\":8,\"buffer\":0", "outside its bufferView"},
        {"\"buffer\":0", "\"byteStride\":0,\"buffer\":0", "invalid byteStride"},
        {"\"buffer\":0", "\"buffer\":1", "'buffer' 1 is out of range"},
        {"\"count\":3", "\"count\":4", "outside its bufferView"},
        {"\"count\":3", "\"count\":4294967295", "outside its bufferView"},
        {"\"count\":3", "\"count\":1e30", "32-bit integer"},
        {"\"count\":3", "\"count\":-3", "32-bit integer"},
        {"\"count\":3", "\"count\":2.5", "32-bit integer"},
        {"\"count\":3", "\"count\":0", "invalid type or count"},
        {"\"count\":3", "\"count\":2", "whole triangles"},
        {"\"count\":3", "\"count\":\"3\"", "wrong type"},
        {"\"count\":3", "\"count\":3,\"byteOffset\":4294967295", "outside its bufferView"},
        {"\"count\":3", "\"count\":3,\"sparse\":{}", "not usable as POSITION"},
        {"\"bufferView\":0,", "", "not usable as POSITION"},
        {"\"bufferView\":0", "\"bufferView\":1", "'bufferView' 1 is out of range"},
        {"5126", "5124", "invalid type or count"},
        {"5126", "5123", "not usable as POSITION"},
        {"VEC3", "VEC2", "not usable as POSITION"},
        {"\"POSITION\":0", "\"POSITION\":7", "'POSITION' 7 is out of range"},
        {"\"POSITION\":0", "\"NORMAL\":0", "no POSITION"},
        {"\"POSITION\":0}", "\"POSITION\":0},\"mode\":5", "primitive mode 5"},
        {"\"POSITION\":0}", "\"POSITION\":0},\"indices\":0", "not usable as indices"},
        {"\"POSITION\":0}", "\"POSITION\":0},\"material\":0", "'material' 0 is out of range"},
        {"{\"attributes\":{\"POSITION\":0}}", "", "no primitives"},
        {"{\"mesh\":0}", "{\"mesh\":1}", "'mesh' 1 is out of range"},
        {"{\"mesh\":0}", "{\"children\":[0]}", "scene root 0 has a parent"},
        {"{\"mesh\":0}", "{},{\"children\":[2]},{\"children\":[1]}", "cycle"},
        {"{\"mesh\":0}", "{\"children\":[1,1]},{}", "more than one parent"},
        {"{\"mesh\":0}", "{\"children\":[1]}", "'children' 1 is out of range"},
        {"{\"mesh\":0}", "{\"rotation\":[0,0,0,0]}", "non-unit rotation"},
        {"{\"mesh\":0}", "{\"scale\":[1,1]}", "2 numbers instead of 3"},
        {"{\"mesh\":0}", "{\"scale\":[1e39,1,1]}", "'scale' is out of range"},
        {"{\"mesh\":0}", "{\"scale\":[1e30,1,1],\"children\":[1]},{\"scale\":[1e30,1,1]}", "transform out of range"},
        {"{\"mesh\":0}", "{\"matrix\":[1,0,0,1,0,1,0,0,0,0,1,0,0,0,0,1]}", "not affine"},
        {"\"meshes\"", "\"materials\":[{\"alphaMode\":\"mask\"}],\"meshes\"", "unknown alphaMode"},
        {"\"meshes\"", "\"materials\":[{\"emissiveFactor\":[2,0,0]}],\"meshes\"", "'emissiveFactor' is out of range"},
        {"\"meshes\"", "\"materials\":[{\"normalTexture\":{}}],\"meshes\"", "no texture index"},
        {"\"meshes\"", "\"textures\":[{}],\"materials\":[{\"normalTexture\":{\"index\":0}}],\"meshes\"", "no embedded"},
        {"\"meshes\"", "\"images\":[{\"bufferView\":0,\"mimeType\":\"image/png\"}],\"meshes\"", "does not match"}
    };
    for (uint32_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        if (expect_rejected(edit_triangle(cases[i].find, cases[i].replacement), cases[i].message, cases[i].replacement)) return 1;
    }
    return 0;
}

static int test_limits(void) {
    PalGlbScene s;
    /* The root object is the first of the 64 permitted levels. */
    for (uint32_t levels = 63u; levels <= 64u; ++levels) {
        char nested[160] = "\"extras\":";
        memset(nested + 9, '[', levels);
        memset(nested + 9 + levels, ']', levels);
        nested[9u + 2u * levels] = '}';
        const Bytes file = edit_triangle("\"scene\":0}", nested);
        if (levels == 64u) {
            if (expect_rejected(file, "nesting exceeds", "65 levels")) return 1;
            break;
        }
        CHECK(parse(file, &s), "64 levels rejected");
        pal_glb_free(&s);
        free(file.data);
    }

    /* 600 primitives share one 1 MB index view and would decode to 2.4 GB. */
    const uint32_t bin_size = 1000000u, json_cap = 65536u;
    uint8_t* bin  = (uint8_t*)calloc(bin_size, 1u);
    char*    json = (char*)malloc(json_cap);
    CHECK(bin && json, "out of memory");
    int used = snprintf(json, json_cap,
        "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":1000000}],"
        "\"bufferViews\":[{\"buffer\":0,\"byteLength\":1000000}],"
        "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"},"
        "{\"bufferView\":0,\"componentType\":5121,\"count\":999999,\"type\":\"SCALAR\"}],\"meshes\":[{\"primitives\":[");
    for (uint32_t i = 0u; i < 600u; ++i) {
        used += snprintf(json + used, json_cap - (uint32_t)used, "%s{\"attributes\":{\"POSITION\":0},\"indices\":1}", i ? "," : "");
    }
    (void)snprintf(json + used, json_cap - (uint32_t)used, "]}]}");
    const Bytes shared = make_glb(json, bin, bin_size);
    free(bin);
    free(json);
    return expect_rejected(shared, "exceeds 2147483648 bytes", "allocation limit");
}

static int test_containers(void) {
    static const struct { uint32_t offset; uint32_t value; const char* message; } cases[] = {
        {0u, 0x46546C68u, "not a binary glTF"}, {4u, 1u, "container version"}, {8u, 0xFFFFFFFFu, "invalid length"},
        {8u, 11u, "invalid length"}, {8u, 12u, "missing JSON"}, {8u, 16u, "truncated header"},
        {12u, 0xFFFFFFFCu, "invalid size"}, {12u, 3u, "invalid size"}, {16u, 0x004E4942u, "only JSON chunk"}
    };
    const Bin b = triangle_bin();
    PalGlbScene s;
    for (uint32_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        const Bytes file = make_glb(triangle_json, b.data, b.size);
        put(file.data + cases[i].offset, cases[i].value, 4u);
        if (expect_rejected(file, cases[i].message, cases[i].message)) return 1;
    }
    for (uint32_t i = 0u; i < 2u; ++i) {
        const Bytes file = make_glb(triangle_json, b.data, b.size);
        put(file.data + file.size - 4u, i ? 0x7F800000u : 0x7FC00000u, 4u);
        if (expect_rejected(file, "NaN or Inf", "non-finite position")) return 1;
    }
    const Bytes cube = make_cube(1u, 1);
    cube.data[cube.size - 1u] = 24u;
    if (expect_rejected(cube, "past the last vertex", "index out of range")) return 1;

    /* Every proper prefix fails, with the original length field and with one that matches the prefix. */
    const Bytes whole = make_material();
    for (size_t size = 0u; size < whole.size; ++size) {
        for (uint32_t patch = 0u; patch < 2u; ++patch) {
            Bytes prefix = {(uint8_t*)malloc(size ? size : 1u), size};
            CHECK(prefix.data != NULL, "out of memory");
            memcpy(prefix.data, whole.data, size);
            if (patch && size >= 12u) put(prefix.data + 8, (uint32_t)size, 4u);
            CHECK(!parse(prefix, &s) && error[0] != '\0', "truncated file accepted");
            free(prefix.data);
        }
    }
    free(whole.data);
    return 0;
}

/* ---- Mutation ---- */

static uint32_t random_state = 0x9E3779B9u;

static uint32_t random_below(uint32_t bound) {
    random_state ^= random_state << 13u;
    random_state ^= random_state >> 17u;
    random_state ^= random_state << 5u;
    return random_state % bound;
}

/* The guarantees that pal_glb.h gives for an accepted file. */
static int scene_is_valid(const PalGlbScene* s, Bytes file) {
    for (uint32_t i = 0u; i < s->primitive_count; ++i) {
        const PalGlbPrimitive* p = &s->primitives[i];
        if (!p->positions || !p->normals || p->index_count % 3u != 0u) return 0;
        if (p->material_index >= (int32_t)s->material_count) return 0;
        for (uint32_t k = 0u; k < p->index_count; ++k) if (p->indices[k] >= p->vertex_count) return 0;
        for (uint32_t k = 0u; k < p->vertex_count * 3u; ++k) {
            if (!isfinite(p->positions[k]) || !isfinite(p->normals[k])) return 0;
        }
    }
    for (uint32_t i = 0u; i < s->material_count; ++i) {
        const PalGlbTextureRef* t = &s->materials[i].base_color_texture;
        if (t->data && (t->data < file.data || t->size > (size_t)(file.data + file.size - t->data))) return 0;
    }
    for (uint32_t i = 0u; i < s->node_count; ++i) {
        if (s->nodes[i].parent_index >= (int32_t)s->node_count || s->nodes[i].mesh_index >= (int32_t)s->mesh_count) return 0;
        for (uint32_t k = 0u; k < 16u; ++k) if (!isfinite(s->nodes[i].world[k])) return 0;
    }
    return 1;
}

static int mutate(Bytes seed, uint32_t rounds, uint32_t* accepted) {
    static const char syntax[] = "0123456789-+.eE{}[]:,\"\\ntu ";
    const uint32_t json_size = (uint32_t)seed.data[12] | (uint32_t)seed.data[13] << 8u;
    PalGlbScene s;
    for (uint32_t round = 0u; round < rounds; ++round) {
        Bytes file = {NULL, seed.size};
        const uint32_t edits = 1u + random_below(4u);
        if (random_below(8u) == 0u) file.size = 1u + random_below((uint32_t)seed.size);
        file.data = (uint8_t*)malloc(file.size);
        CHECK(file.data != NULL, "out of memory");
        memcpy(file.data, seed.data, file.size);
        for (uint32_t i = 0u; i < edits; ++i) {
            /* Half of the edits write JSON syntax into the document, the rest write any byte anywhere. */
            const uint32_t in_json = random_below(2u);
            const uint32_t at      = in_json ? 20u + random_below(json_size) : random_below((uint32_t)seed.size);
            const uint32_t value   = in_json ? (uint32_t)syntax[random_below((uint32_t)sizeof(syntax) - 1u)] : random_below(256u);
            if (at < file.size) file.data[at] = (uint8_t)value;
        }
        if (file.size >= 12u && file.size < seed.size) put(file.data + 8, (uint32_t)file.size, 4u);
        if (parse(file, &s)) {
            CHECK(scene_is_valid(&s, file), "accepted file breaks the scene contract");
            ++*accepted;
        } else {
            CHECK(error[0] != '\0' && !s.nodes && !s.primitives, "failure without a message");
        }
        pal_glb_free(&s);
        free(file.data);
    }
    return 0;
}

static int test_mutations(Bytes asset) {
    const Bin   b        = triangle_bin();
    const Bytes seeds[4] = {make_glb(triangle_json, b.data, b.size), make_cube(2u, 1), make_hierarchy(), make_material()};
    uint32_t    accepted = 0u;
    for (uint32_t i = 0u; i < 4u; ++i) {
        if (mutate(seeds[i], MUTATIONS / 4u, &accepted)) return 1;
        free(seeds[i].data);
    }
    if (mutate(asset, ASSET_MUTATIONS, &accepted)) return 1;
    free(asset.data);
    printf("mutations: %u inputs, %u accepted\n", MUTATIONS + ASSET_MUTATIONS, accepted);
    return 0;
}

int main(void) {
    Bytes asset = {NULL, 0u};
    if (test_triangle() || test_cube() || test_hierarchy() || test_material() || test_numbers()
        || test_packed_accessors() || test_sanctum(&asset)
        || test_rejected_documents() || test_limits() || test_containers() || test_mutations(asset)) return 1;
    printf("PASS pal_glb\n");
    return 0;
}
