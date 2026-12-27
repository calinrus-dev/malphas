/* Binary glTF 2.0 parser. See pal_glb.h for the supported subset. */
#include "pal_glb.h"
#include "pal_glb_json.h"

#include <math.h>

#define GLB_MAGIC        0x46546C67u
#define GLB_VERSION      2u
#define GLB_CHUNK_JSON   0x4E4F534Au
#define GLB_CHUNK_BIN    0x004E4942u
#define GLB_HEADER_BYTES 12u
#define GLB_CHUNK_BYTES  8u

enum {
    GLB_COMPONENT_I8  = 5120,
    GLB_COMPONENT_U8  = 5121,
    GLB_COMPONENT_I16 = 5122,
    GLB_COMPONENT_U16 = 5123,
    GLB_COMPONENT_U32 = 5125,
    GLB_COMPONENT_F32 = 5126
};

/* Top-level arrays of objects. */
enum {
    GLB_ACCESSORS, GLB_BUFFERS, GLB_VIEWS, GLB_IMAGES, GLB_MATERIALS, GLB_MESHES, GLB_NODES, GLB_SCENES, GLB_TEXTURES,
    GLB_TABLE_COUNT
};

static const char* const glb_table_names[GLB_TABLE_COUNT] = {
    "accessors", "buffers", "bufferViews", "images", "materials", "meshes", "nodes", "scenes", "textures"
};

typedef struct GlbTable {
    uint32_t* tokens;
    uint32_t  count;
} GlbTable;

typedef struct GlbView {
    uint32_t offset;
    uint32_t size;
    uint32_t stride; /* 0 when tightly packed */
} GlbView;

typedef struct GlbAccessor {
    const uint8_t* data; /* NULL without a bufferView */
    uint32_t       count;
    uint32_t       stride;
    uint32_t       component;
    uint32_t       width; /* components per element */
    uint32_t       normalized;
    uint32_t       sparse;
} GlbAccessor;

enum { GLB_POSITION, GLB_NORMAL, GLB_TANGENT, GLB_TEXCOORD_0, GLB_TEXCOORD_1, GLB_ATTRIBUTE_COUNT };

typedef struct GlbBinding {
    int32_t attributes[GLB_ATTRIBUTE_COUNT];
    int32_t indices;
} GlbBinding;

typedef struct GlbLoader {
    GlbJson           json;
    GlbTable          tables[GLB_TABLE_COUNT];
    const uint8_t*    bin;
    uint32_t          bin_size;
    GlbView*          views;
    GlbAccessor*      accessors;
    PalGlbTextureRef* images; /* format stays PAL_GLB_IMAGE_NONE for an image that cannot be used */
    int32_t*          texture_images;
    GlbBinding*       bindings;
    double*           worlds;
    uint32_t*         node_queue;
    PalGlbScene*      scene;
} GlbLoader;

static uint32_t glb_u32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8u) | ((uint32_t)p[2] << 16u) | ((uint32_t)p[3] << 24u);
}

static int glb_read_container(
    GlbLoader* l, const uint8_t* data, size_t size, const uint8_t** json, uint32_t* json_size
) {
    GlbJson* j = &l->json;
    if (size < GLB_HEADER_BYTES || glb_u32(data) != GLB_MAGIC) return glb_fail(j, "not a binary glTF file");
    if (glb_u32(data + 4) != GLB_VERSION) return glb_fail(j, "unsupported container version %u", glb_u32(data + 4));
    const uint32_t length = glb_u32(data + 8);
    if (length < GLB_HEADER_BYTES || length > size) return glb_fail(j, "file is truncated or has an invalid length");
    uint32_t pos = GLB_HEADER_BYTES;
    for (uint32_t chunk = 0u; pos < length; ++chunk) {
        if (length - pos < GLB_CHUNK_BYTES) return glb_fail(j, "chunk %u has a truncated header", chunk);
        const uint32_t chunk_size = glb_u32(data + pos);
        const uint32_t type       = glb_u32(data + pos + 4u);
        pos += GLB_CHUNK_BYTES;
        if (chunk_size > length - pos || chunk_size % 4u != 0u) return glb_fail(j, "chunk %u has an invalid size", chunk);
        if ((type == GLB_CHUNK_JSON) != (chunk == 0u)) return glb_fail(j, "the first chunk must be the only JSON chunk");
        if (type == GLB_CHUNK_BIN && chunk != 1u) return glb_fail(j, "the BIN chunk must be the second chunk");
        if (type == GLB_CHUNK_JSON) {
            *json      = data + pos;
            *json_size = chunk_size;
        } else if (type == GLB_CHUNK_BIN) {
            l->bin      = data + pos;
            l->bin_size = chunk_size;
        }
        pos += chunk_size;
    }
    if (!*json) return glb_fail(j, "missing JSON chunk");
    if (*json_size > PAL_GLB_MAX_JSON_BYTES) return glb_fail(j, "JSON chunk exceeds %u bytes", PAL_GLB_MAX_JSON_BYTES);
    return 1;
}

static int glb_read_document(GlbLoader* l) {
    GlbJson* j = &l->json;
    uint32_t asset = 0u, version = 0u, minimum = 0u, required = 0u, count = 0u;
    if (j->tokens[0].type != GLB_JSON_OBJECT) return glb_fail(j, "the JSON root is not an object");
    if (!glb_property(j, 0u, "asset", GLB_JSON_OBJECT, &asset)) return 0;
    if (asset == 0u) return glb_fail(j, "missing 'asset'");
    if (!glb_property(j, asset, "version", GLB_JSON_STRING, &version)) return 0;
    if (!glb_property(j, asset, "minVersion", GLB_JSON_STRING, &minimum)) return 0;
    if (version == 0u || j->tokens[version].end - j->tokens[version].start < 3u
        || memcmp(j->text + j->tokens[version].start, "2.", 2u) != 0
        || (minimum != 0u && !glb_json_equals(j, minimum, "2.0"))) {
        return glb_fail(j, "unsupported glTF asset version");
    }
    if (!glb_array(j, 0u, "extensionsRequired", GLB_JSON_STRING, &required, &count)) return 0;
    for (uint32_t i = 0u; i < count; ++i) {
        const uint32_t name = required + 1u + i;
        if (!glb_json_equals(j, name, "KHR_texture_basisu") && !glb_json_equals(j, name, "EXT_texture_webp")
            && !glb_json_equals(j, name, "KHR_materials_emissive_strength")) {
            return glb_fail(j, "unsupported required extension at JSON byte %u", j->tokens[name].start);
        }
    }
    for (uint32_t i = 0u; i < GLB_TABLE_COUNT; ++i) {
        GlbTable* table = &l->tables[i];
        uint32_t  token = 0u;
        if (!glb_array(j, 0u, glb_table_names[i], GLB_JSON_OBJECT, &token, &table->count)) return 0;
        table->tokens = (uint32_t*)glb_alloc(j, table->count, sizeof(uint32_t));
        if (!table->tokens) return 0;
        for (uint32_t k = 0u, t = token + 1u; k < table->count; ++k, t = j->tokens[t].next) table->tokens[k] = t;
    }
    return 1;
}

static int glb_read_views(GlbLoader* l) {
    GlbJson* j = &l->json;
    const GlbTable* buffers = &l->tables[GLB_BUFFERS];
    const GlbTable* table   = &l->tables[GLB_VIEWS];
    uint32_t buffer_size = 0u;
    if (buffers->count > 1u || (buffers->count == 1u && glb_json_get(j, buffers->tokens[0], "uri") != 0u)) {
        return glb_fail(j, "external buffers are unsupported");
    }
    if (buffers->count == 1u) {
        if (!glb_uint(j, buffers->tokens[0], "byteLength", &buffer_size)) return 0;
        if (buffer_size == 0u || buffer_size > l->bin_size) return glb_fail(j, "the buffer does not fit the BIN chunk");
    }
    l->views = (GlbView*)glb_alloc(j, table->count, sizeof(GlbView));
    if (!l->views) return 0;
    for (uint32_t i = 0u; i < table->count; ++i) {
        GlbView* view   = &l->views[i];
        int32_t  buffer = -1;
        view->stride = 4u;
        if (!glb_index(j, table->tokens[i], "buffer", buffers->count, &buffer)
            || !glb_uint(j, table->tokens[i], "byteOffset", &view->offset)
            || !glb_uint(j, table->tokens[i], "byteLength", &view->size)
            || !glb_uint(j, table->tokens[i], "byteStride", &view->stride)) return 0;
        if (view->stride < 4u || view->stride > 252u || view->stride % 4u != 0u) {
            return glb_fail(j, "bufferView %u has an invalid byteStride", i);
        }
        if (glb_json_get(j, table->tokens[i], "byteStride") == 0u) view->stride = 0u;
        if (buffer < 0 || view->size == 0u || view->offset > buffer_size || view->size > buffer_size - view->offset) {
            return glb_fail(j, "bufferView %u is outside its buffer", i);
        }
    }
    return 1;
}

static uint32_t glb_component_bytes(uint32_t component) {
    if (component == GLB_COMPONENT_I8 || component == GLB_COMPONENT_U8) return 1u;
    if (component == GLB_COMPONENT_I16 || component == GLB_COMPONENT_U16) return 2u;
    return component == GLB_COMPONENT_U32 || component == GLB_COMPONENT_F32 ? 4u : 0u;
}

static int glb_read_accessors(GlbLoader* l) {
    GlbJson* j = &l->json;
    static const struct { const char* name; uint32_t width; } shapes[7] = {
        {"SCALAR", 1u}, {"VEC2", 2u}, {"VEC3", 3u}, {"VEC4", 4u}, {"MAT2", 4u}, {"MAT3", 9u}, {"MAT4", 16u}
    };
    const GlbTable* table = &l->tables[GLB_ACCESSORS];
    l->accessors = (GlbAccessor*)glb_alloc(j, table->count, sizeof(GlbAccessor));
    if (!l->accessors) return 0;
    for (uint32_t i = 0u; i < table->count; ++i) {
        GlbAccessor*   a      = &l->accessors[i];
        const uint32_t object = table->tokens[i];
        uint32_t offset = 0u, type = 0u;
        int32_t  view   = -1;
        if (!glb_index(j, object, "bufferView", l->tables[GLB_VIEWS].count, &view)
            || !glb_uint(j, object, "byteOffset", &offset)
            || !glb_uint(j, object, "componentType", &a->component)
            || !glb_uint(j, object, "count", &a->count)
            || !glb_flag(j, object, "normalized", &a->normalized)
            || !glb_property(j, object, "type", GLB_JSON_STRING, &type)) return 0;
        a->sparse = glb_json_get(j, object, "sparse") != 0u;
        for (uint32_t k = 0u; type != 0u && k < 7u; ++k) {
            if (glb_json_equals(j, type, shapes[k].name)) a->width = shapes[k].width;
        }
        const uint32_t element = a->width * glb_component_bytes(a->component);
        if (element == 0u || a->count == 0u) return glb_fail(j, "accessor %u has an invalid type or count", i);
        if (view < 0) continue;
        const GlbView* v = &l->views[view];
        a->stride = v->stride ? v->stride : element;
        const uint64_t end = (uint64_t)offset + (uint64_t)a->stride * (a->count - 1u) + element;
        if (a->stride < element || end > v->size) return glb_fail(j, "accessor %u is outside its bufferView", i);
        a->data = l->bin + v->offset + offset;
    }
    return 1;
}

static int glb_read_textures(GlbLoader* l) {
    GlbJson* j = &l->json;
    static const struct { const char* mime; const char* signature; uint32_t length; uint32_t format; } formats[4] = {
        {"image/png",  "\x89PNG\r\n\x1a\n",              8u, PAL_GLB_IMAGE_PNG},
        {"image/jpeg", "\xff\xd8\xff",                   3u, PAL_GLB_IMAGE_JPEG},
        {"image/ktx2", "\xabKTX 20\xbb\r\n\x1a\n",      12u, PAL_GLB_IMAGE_KTX2},
        {"image/webp", "RIFF",                           4u, PAL_GLB_IMAGE_WEBP}
    };
    static const char* const extensions[2] = {"KHR_texture_basisu", "EXT_texture_webp"};
    const GlbTable* images   = &l->tables[GLB_IMAGES];
    const GlbTable* textures = &l->tables[GLB_TEXTURES];
    l->images = (PalGlbTextureRef*)glb_alloc(j, images->count, sizeof(PalGlbTextureRef));
    if (!l->images) return 0;
    for (uint32_t i = 0u; i < images->count; ++i) {
        uint32_t mime = 0u;
        int32_t  view = -1;
        if (!glb_index(j, images->tokens[i], "bufferView", l->tables[GLB_VIEWS].count, &view)
            || !glb_property(j, images->tokens[i], "mimeType", GLB_JSON_STRING, &mime)) return 0;
        if (view < 0 || mime == 0u) continue;
        const GlbView* v = &l->views[view];
        for (uint32_t k = 0u; k < 4u; ++k) {
            if (!glb_json_equals(j, mime, formats[k].mime)) continue;
            if (v->size < formats[k].length
                || memcmp(l->bin + v->offset, formats[k].signature, formats[k].length) != 0) {
                return glb_fail(j, "image %u does not match its mimeType", i);
            }
            l->images[i] = (PalGlbTextureRef){l->bin + v->offset, v->size, (int32_t)i, formats[k].format, 0u, 1.0f};
        }
    }
    l->texture_images = (int32_t*)glb_alloc(j, textures->count, sizeof(int32_t));
    if (!l->texture_images) return 0;
    for (uint32_t i = 0u; i < textures->count; ++i) {
        int32_t* image = &l->texture_images[i];
        if (!glb_index(j, textures->tokens[i], "source", images->count, image)) return 0;
        for (uint32_t k = 0u; k < 2u; ++k) {
            uint32_t extension = 0u;
            int32_t  source    = -1;
            if (!glb_extension(j, textures->tokens[i], extensions[k], &extension)
                || (extension != 0u && !glb_index(j, extension, "source", images->count, &source))) return 0;
            if (*image < 0) *image = source;
        }
    }
    return 1;
}

static int glb_read_texture_ref(
    GlbLoader* l, uint32_t object, const char* key, const char* scale_key, float low, float high, PalGlbTextureRef* out
) {
    GlbJson* j = &l->json;
    uint32_t info    = 0u;
    uint32_t uv_set  = 0u;
    float    scale   = 1.0f;
    int32_t  texture = -1;
    if (!glb_property(j, object, key, GLB_JSON_OBJECT, &info)) return 0;
    if (info == 0u) return 1;
    if (!glb_index(j, info, "index", l->tables[GLB_TEXTURES].count, &texture)
        || !glb_uint(j, info, "texCoord", &uv_set)
        || (scale_key && !glb_float(j, info, scale_key, low, high, &scale))) return 0;
    if (texture < 0) return glb_fail(j, "'%s' has no texture index", key);
    if (uv_set >= PAL_GLB_MAX_UV_SETS) return glb_fail(j, "'%s' uses unsupported TEXCOORD_%u", key, uv_set);
    const int32_t image = l->texture_images[texture];
    if (image < 0 || l->images[image].format == PAL_GLB_IMAGE_NONE) {
        return glb_fail(j, "texture %d has no embedded PNG, JPEG, KTX2 or WebP image", texture);
    }
    *out        = l->images[image];
    out->uv_set = uv_set;
    out->scale  = scale;
    return 1;
}

#define GLB_NO_TEXTURE {NULL, 0u, -1, PAL_GLB_IMAGE_NONE, 0u, 1.0f}

static const PalGlbMaterial glb_default_material = {
    NULL, {1.0f, 1.0f, 1.0f, 1.0f}, {0.0f, 0.0f, 0.0f}, 1.0f, 1.0f, 1.0f, 0.5f, PAL_GLB_ALPHA_OPAQUE, 0u,
    GLB_NO_TEXTURE, GLB_NO_TEXTURE, GLB_NO_TEXTURE, GLB_NO_TEXTURE, GLB_NO_TEXTURE
};

static int glb_read_material(GlbLoader* l, uint32_t object, PalGlbMaterial* m) {
    GlbJson* j = &l->json;
    static const char* const alpha_modes[3] = {"OPAQUE", "MASK", "BLEND"};
    uint32_t pbr = 0u, alpha = 0u, strength = 0u;
    *m = glb_default_material;
    if (!glb_name(j, object, &m->name)
        || !glb_property(j, object, "pbrMetallicRoughness", GLB_JSON_OBJECT, &pbr)
        || !glb_property(j, object, "alphaMode", GLB_JSON_STRING, &alpha)
        || !glb_extension(j, object, "KHR_materials_emissive_strength", &strength)
        || !glb_floats(j, object, "emissiveFactor", 3u, 0.0f, 1.0f, m->emissive)
        || !glb_float(j, object, "alphaCutoff", 0.0f, FLT_MAX, &m->alpha_cutoff)
        || !glb_flag(j, object, "doubleSided", &m->double_sided)) return 0;
    if (strength && !glb_float(j, strength, "emissiveStrength", 0.0f, FLT_MAX, &m->emissive_strength)) return 0;
    if (alpha != 0u) {
        while (m->alpha_mode < 3u && !glb_json_equals(j, alpha, alpha_modes[m->alpha_mode])) ++m->alpha_mode;
        if (m->alpha_mode == 3u) return glb_fail(j, "unknown alphaMode at JSON byte %u", j->tokens[alpha].start);
    }
    if (pbr && (!glb_floats(j, pbr, "baseColorFactor", 4u, 0.0f, 1.0f, m->base_color)
        || !glb_float(j, pbr, "metallicFactor", 0.0f, 1.0f, &m->metallic)
        || !glb_float(j, pbr, "roughnessFactor", 0.0f, 1.0f, &m->roughness)
        || !glb_read_texture_ref(l, pbr, "baseColorTexture", NULL, 0.0f, 0.0f, &m->base_color_texture)
        || !glb_read_texture_ref(l, pbr, "metallicRoughnessTexture", NULL, 0.0f, 0.0f, &m->metallic_roughness_texture)
        )) return 0;
    return glb_read_texture_ref(l, object, "normalTexture", "scale", -FLT_MAX, FLT_MAX, &m->normal_texture)
        && glb_read_texture_ref(l, object, "occlusionTexture", "strength", 0.0f, 1.0f, &m->occlusion_texture)
        && glb_read_texture_ref(l, object, "emissiveTexture", NULL, 0.0f, 0.0f, &m->emissive_texture);
}

static int glb_bind_primitive(GlbLoader* l, uint32_t object, GlbBinding* b, PalGlbPrimitive* p) {
    GlbJson* j = &l->json;
    static const struct { const char* name; uint32_t width; } specs[GLB_ATTRIBUTE_COUNT] = {
        {"POSITION", 3u}, {"NORMAL", 3u}, {"TANGENT", 4u}, {"TEXCOORD_0", 2u}, {"TEXCOORD_1", 2u}
    };
    float** const targets[GLB_ATTRIBUTE_COUNT] = {&p->positions, &p->normals, &p->tangents, &p->uvs[0], &p->uvs[1]};
    uint32_t attributes = 0u, mode = 4u;
    if (!glb_property(j, object, "attributes", GLB_JSON_OBJECT, &attributes)
        || !glb_uint(j, object, "mode", &mode)
        || !glb_index(j, object, "material", l->tables[GLB_MATERIALS].count, &p->material_index)
        || !glb_index(j, object, "indices", l->tables[GLB_ACCESSORS].count, &b->indices)) return 0;
    if (mode != 4u) return glb_fail(j, "unsupported primitive mode %u, export TRIANGLES", mode);
    if (attributes == 0u || glb_json_get(j, attributes, "POSITION") == 0u) {
        return glb_fail(j, "primitive at JSON byte %u has no POSITION", j->tokens[object].start);
    }
    for (uint32_t i = 0u; i < GLB_ATTRIBUTE_COUNT; ++i) {
        if (!glb_index(j, attributes, specs[i].name, l->tables[GLB_ACCESSORS].count, &b->attributes[i])) return 0;
    }
    /* glTF ignores authored tangents when the normals are implicit. */
    p->normals_generated = b->attributes[GLB_NORMAL] < 0;
    if (p->normals_generated) b->attributes[GLB_TANGENT] = -1;
    p->vertex_count = l->accessors[b->attributes[GLB_POSITION]].count;
    p->index_count  = b->indices < 0 ? p->vertex_count : l->accessors[b->indices].count;
    for (uint32_t i = 0u; i < GLB_ATTRIBUTE_COUNT; ++i) {
        if (b->attributes[i] >= 0) {
            const GlbAccessor* a = &l->accessors[b->attributes[i]];
            const int unorm_uv = i >= GLB_TEXCOORD_0 && a->normalized
                && (a->component == GLB_COMPONENT_U8 || a->component == GLB_COMPONENT_U16);
            if (!a->data || a->sparse || a->width != specs[i].width || a->count != p->vertex_count
                || (a->component != GLB_COMPONENT_F32 && !unorm_uv)) {
                return glb_fail(j, "accessor %d is not usable as %s", b->attributes[i], specs[i].name);
            }
        } else if (i != GLB_NORMAL) {
            continue;
        }
        *targets[i] = (float*)glb_alloc_uninitialized(j, p->vertex_count, specs[i].width * sizeof(float));
        if (!*targets[i]) return 0;
    }
    if (b->indices >= 0) {
        const GlbAccessor* a = &l->accessors[b->indices];
        if (!a->data || a->sparse || a->width != 1u || a->normalized || (a->component != GLB_COMPONENT_U8
            && a->component != GLB_COMPONENT_U16 && a->component != GLB_COMPONENT_U32)) {
            return glb_fail(j, "accessor %d is not usable as indices", b->indices);
        }
    }
    if (p->index_count % 3u != 0u) return glb_fail(j, "%u indices do not form whole triangles", p->index_count);
    p->indices = (uint32_t*)glb_alloc_uninitialized(j, p->index_count, sizeof(uint32_t));
    return p->indices != NULL;
}

/* Blocks give the loops the constant trip count that GCC -O2 needs to vectorize them. */
#define GLB_COPY_BLOCK 256u

static inline uint32_t glb_is_non_finite(uint32_t bits) {
    return (uint32_t)((bits & 0x7F800000u) == 0x7F800000u);
}

/* Both float copies return 0 on a NaN or Inf. */
static int glb_copy_packed_floats(const uint8_t* data, size_t count, float* out) {
    uint32_t bits[GLB_COPY_BLOCK] = {0u};
    uint32_t invalid = 0u;
    for (size_t i = 0u; i < count; i += GLB_COPY_BLOCK) {
        const size_t bytes = (count - i < GLB_COPY_BLOCK ? count - i : GLB_COPY_BLOCK) * 4u;
        memcpy(bits, data + i * 4u, bytes);
        memcpy(out + i, bits, bytes);
        for (uint32_t k = 0u; k < GLB_COPY_BLOCK; ++k) invalid |= glb_is_non_finite(bits[k]);
    }
    return invalid == 0u;
}

/* Inlined with a constant width. */
static inline int glb_copy_floats(const uint8_t* data, uint32_t count, uint32_t stride, uint32_t width, float* out) {
    uint32_t invalid = 0u;
    for (size_t i = 0u; i < count; ++i) {
        for (uint32_t k = 0u; k < width; ++k) {
            uint32_t bits;
            memcpy(&bits, data + i * stride + k * 4u, sizeof(bits));
            memcpy(&out[i * width + k], &bits, sizeof(bits));
            invalid |= glb_is_non_finite(bits);
        }
    }
    return invalid == 0u;
}

static int glb_decode_floats(GlbLoader* l, int32_t accessor, float* out) {
    const GlbAccessor* a = &l->accessors[accessor];
    if (a->component == GLB_COMPONENT_F32) {
        const int finite = a->stride == a->width * 4u ? glb_copy_packed_floats(a->data, (size_t)a->count * a->width, out)
            : a->width == 2u ? glb_copy_floats(a->data, a->count, a->stride, 2u, out)
            : a->width == 3u ? glb_copy_floats(a->data, a->count, a->stride, 3u, out)
                             : glb_copy_floats(a->data, a->count, a->stride, 4u, out);
        return finite ? 1 : glb_fail(&l->json, "accessor %d has a NaN or Inf", accessor);
    }
    for (uint32_t i = 0u; i < a->count; ++i) {
        const uint8_t* element = a->data + (size_t)i * a->stride;
        for (uint32_t k = 0u; k < a->width; ++k, ++out) {
            if (a->component == GLB_COMPONENT_U16) {
                *out = (float)((uint32_t)element[k * 2u] | ((uint32_t)element[k * 2u + 1u] << 8u)) / 65535.0f;
            } else {
                *out = (float)element[k] / 255.0f;
            }
        }
    }
    return 1;
}

/* Returns the largest index. bytes is the size of one little-endian index. */
static inline uint32_t glb_copy_indices(
    const uint8_t* restrict data, size_t count, uint32_t stride, uint32_t bytes, uint32_t* restrict out
) {
    uint32_t largest = 0u;
    for (size_t i = 0u; i < count; ++i) {
        const uint8_t* element = data + i * stride;
        uint32_t       value   = element[0];
        if (bytes == 2u) {
            uint16_t half;
            memcpy(&half, element, sizeof(half));
            value = half;
        }
        if (bytes == 4u) memcpy(&value, element, sizeof(value));
        out[i]  = value;
        largest = value > largest ? value : largest;
    }
    return largest;
}

static inline uint32_t glb_copy_packed_indices(const uint8_t* data, size_t count, uint32_t bytes, uint32_t* out) {
    uint32_t largest = 0u;
    size_t   i       = 0u;
    for (; count - i >= GLB_COPY_BLOCK; i += GLB_COPY_BLOCK) {
        const uint32_t value = glb_copy_indices(data + i * bytes, GLB_COPY_BLOCK, bytes, bytes, out + i);
        largest = value > largest ? value : largest;
    }
    const uint32_t value = glb_copy_indices(data + i * bytes, count - i, bytes, bytes, out + i);
    return value > largest ? value : largest;
}

static int glb_decode_indices(GlbLoader* l, int32_t accessor, PalGlbPrimitive* p) {
    if (accessor < 0) {
        for (uint32_t i = 0u; i < p->index_count; ++i) p->indices[i] = i;
        return 1;
    }
    const GlbAccessor* a = &l->accessors[accessor];
    uint32_t largest;
    if (a->component == GLB_COMPONENT_U32 && a->stride == 4u) {
        largest = glb_copy_packed_indices(a->data, a->count, 4u, p->indices);
    } else if (a->component == GLB_COMPONENT_U16 && a->stride == 2u) {
        largest = glb_copy_packed_indices(a->data, a->count, 2u, p->indices);
    } else {
        largest = glb_copy_indices(a->data, a->count, a->stride, glb_component_bytes(a->component), p->indices);
    }
    if (largest >= p->vertex_count) return glb_fail(&l->json, "accessor %d has an index past the last vertex", accessor);
    return 1;
}

/* Area-weighted sums. Doubles keep the products of any finite float finite. */
static int glb_generate_normals(GlbLoader* l, PalGlbPrimitive* p) {
    double* sums = (double*)glb_alloc(&l->json, p->vertex_count, 3u * sizeof(double));
    if (!sums) return 0;
    for (uint32_t t = 0u; t < p->index_count; t += 3u) {
        const float* a = &p->positions[(size_t)p->indices[t] * 3u];
        const float* b = &p->positions[(size_t)p->indices[t + 1u] * 3u];
        const float* c = &p->positions[(size_t)p->indices[t + 2u] * 3u];
        double u[3], v[3];
        for (uint32_t k = 0u; k < 3u; ++k) {
            u[k] = (double)b[k] - (double)a[k];
            v[k] = (double)c[k] - (double)a[k];
        }
        const double x = u[1] * v[2] - u[2] * v[1];
        const double y = u[2] * v[0] - u[0] * v[2];
        const double z = u[0] * v[1] - u[1] * v[0];
        for (uint32_t corner = 0u; corner < 3u; ++corner) {
            double* sum = &sums[(size_t)p->indices[t + corner] * 3u];
            sum[0] += x;
            sum[1] += y;
            sum[2] += z;
        }
    }
    for (size_t i = 0u; i < p->vertex_count; ++i) {
        const double* sum    = &sums[i * 3u];
        const double  length = sqrt(sum[0] * sum[0] + sum[1] * sum[1] + sum[2] * sum[2]);
        for (uint32_t k = 0u; k < 3u; ++k) {
            p->normals[i * 3u + k] = length > 0.0 ? (float)(sum[k] / length) : (k == 1u ? 1.0f : 0.0f);
        }
    }
    free(sums);
    l->json.allocated -= (uint64_t)p->vertex_count * 3u * sizeof(double);
    return 1;
}

static int glb_read_meshes(GlbLoader* l) {
    GlbJson* j = &l->json;
    const GlbTable* table = &l->tables[GLB_MESHES];
    PalGlbScene*    s     = l->scene;
    uint32_t        total = 0u;
    s->meshes = (PalGlbMesh*)glb_alloc(j, table->count, sizeof(PalGlbMesh));
    if (!s->meshes) return 0;
    s->mesh_count = table->count;
    for (uint32_t i = 0u; i < table->count; ++i) {
        PalGlbMesh* mesh  = &s->meshes[i];
        uint32_t    array = 0u;
        if (!glb_name(j, table->tokens[i], &mesh->name)
            || !glb_array(j, table->tokens[i], "primitives", GLB_JSON_OBJECT, &array, &mesh->primitive_count)) return 0;
        if (mesh->primitive_count == 0u) return glb_fail(j, "mesh %u has no primitives", i);
        mesh->first_primitive = total;
        total += mesh->primitive_count;
    }
    s->primitives = (PalGlbPrimitive*)glb_alloc(j, total, sizeof(PalGlbPrimitive));
    if (!s->primitives) return 0;
    s->primitive_count = total;
    l->bindings = (GlbBinding*)glb_alloc(j, total, sizeof(GlbBinding));
    if (!l->bindings) return 0;
    /* Binding every primitive first rejects a file over the allocation limit before any vertex is decoded. */
    for (uint32_t i = 0u, n = 0u; i < table->count; ++i) {
        uint32_t t = glb_json_get(j, table->tokens[i], "primitives") + 1u;
        for (uint32_t k = 0u; k < s->meshes[i].primitive_count; ++k, ++n, t = j->tokens[t].next) {
            if (!glb_bind_primitive(l, t, &l->bindings[n], &s->primitives[n])) return 0;
        }
    }
    for (uint32_t i = 0u; i < total; ++i) {
        const GlbBinding* b = &l->bindings[i];
        PalGlbPrimitive*  p = &s->primitives[i];
        if (!glb_decode_floats(l, b->attributes[GLB_POSITION], p->positions)
            || (p->tangents && !glb_decode_floats(l, b->attributes[GLB_TANGENT], p->tangents))
            || (p->uvs[0] && !glb_decode_floats(l, b->attributes[GLB_TEXCOORD_0], p->uvs[0]))
            || (p->uvs[1] && !glb_decode_floats(l, b->attributes[GLB_TEXCOORD_1], p->uvs[1]))
            || !glb_decode_indices(l, b->indices, p)
            || !(p->normals_generated ? glb_generate_normals(l, p)
                                      : glb_decode_floats(l, b->attributes[GLB_NORMAL], p->normals))) return 0;
    }
    return 1;
}

static int glb_read_node(GlbLoader* l, uint32_t index) {
    GlbJson* j = &l->json;
    const uint32_t object = l->tables[GLB_NODES].tokens[index];
    PalGlbNode*    node   = &l->scene->nodes[index];
    float*         m      = node->local;
    float t[3] = {0.0f, 0.0f, 0.0f}, q[4] = {0.0f, 0.0f, 0.0f, 1.0f}, s[3] = {1.0f, 1.0f, 1.0f};
    if (!glb_name(j, object, &node->name)
        || !glb_index(j, object, "mesh", l->scene->mesh_count, &node->mesh_index)
        || !glb_floats(j, object, "matrix", 16u, -FLT_MAX, FLT_MAX, m)
        || !glb_floats(j, object, "translation", 3u, -FLT_MAX, FLT_MAX, t)
        || !glb_floats(j, object, "rotation", 4u, -1.0f, 1.0f, q)
        || !glb_floats(j, object, "scale", 3u, -FLT_MAX, FLT_MAX, s)) return 0;
    if (glb_json_get(j, object, "matrix") != 0u) {
        if (m[3] != 0.0f || m[7] != 0.0f || m[11] != 0.0f || m[15] != 1.0f) {
            return glb_fail(j, "node %u has a matrix that is not affine", index);
        }
        return 1;
    }
    const double x = q[0], y = q[1], z = q[2], w = q[3];
    if (fabs(x * x + y * y + z * z + w * w - 1.0) > 0.01) return glb_fail(j, "node %u has a non-unit rotation", index);
    const double rotation[9] = {
        1.0 - 2.0 * (y * y + z * z), 2.0 * (x * y + w * z),       2.0 * (x * z - w * y),
        2.0 * (x * y - w * z),       1.0 - 2.0 * (x * x + z * z), 2.0 * (y * z + w * x),
        2.0 * (x * z + w * y),       2.0 * (y * z - w * x),       1.0 - 2.0 * (x * x + y * y)
    };
    for (uint32_t c = 0u; c < 3u; ++c) {
        for (uint32_t r = 0u; r < 3u; ++r) {
            const double value = rotation[c * 3u + r] * (double)s[c];
            if (fabs(value) > (double)FLT_MAX) return glb_fail(j, "node %u has a transform out of range", index);
            m[c * 4u + r] = (float)value;
        }
        m[12u + c] = t[c];
    }
    m[15] = 1.0f;
    return 1;
}

static int glb_link_scene(GlbLoader* l) {
    GlbJson* j = &l->json;
    const GlbTable* scenes = &l->tables[GLB_SCENES];
    PalGlbNode*     nodes  = l->scene->nodes;
    const uint32_t  count  = l->scene->node_count;
    int32_t  active = -1;
    uint32_t array  = 0u, roots = 0u;
    if (!glb_index(j, 0u, "scene", scenes->count, &active)) return 0;
    if (scenes->count == 0u) {
        for (uint32_t i = 0u; i < count; ++i) nodes[i].in_scene = 1u;
        return 1;
    }
    if (!glb_array(j, scenes->tokens[active < 0 ? 0 : active], "nodes", GLB_JSON_NUMBER, &array, &roots)) return 0;
    for (uint32_t i = 0u; i < roots; ++i) {
        int32_t root = -1;
        if (!glb_reference(j, array + 1u + i, "nodes", count, &root)) return 0;
        if (nodes[root].parent_index >= 0) return glb_fail(j, "scene root %d has a parent", root);
        nodes[root].in_scene = 1u;
    }
    return 1;
}

static int glb_read_nodes(GlbLoader* l) {
    GlbJson* j = &l->json;
    const GlbTable* table = &l->tables[GLB_NODES];
    PalGlbNode*     nodes = (PalGlbNode*)glb_alloc(j, table->count, sizeof(PalGlbNode));
    if (!nodes) return 0;
    l->scene->nodes      = nodes;
    l->scene->node_count = table->count;
    l->worlds     = (double*)glb_alloc_uninitialized(j, table->count, 16u * sizeof(double));
    l->node_queue = (uint32_t*)glb_alloc(j, table->count, sizeof(uint32_t));
    if (!l->worlds || !l->node_queue) return 0;
    for (uint32_t i = 0u; i < table->count; ++i) nodes[i].parent_index = -1;
    for (uint32_t i = 0u; i < table->count; ++i) {
        uint32_t array = 0u, children = 0u;
        if (!glb_read_node(l, i)
            || !glb_array(j, table->tokens[i], "children", GLB_JSON_NUMBER, &array, &children)) return 0;
        for (uint32_t k = 0u; k < children; ++k) {
            int32_t child = -1;
            if (!glb_reference(j, array + 1u + k, "children", table->count, &child)) return 0;
            if (nodes[child].parent_index >= 0) return glb_fail(j, "node %d has more than one parent", child);
            nodes[child].parent_index = (int32_t)i;
        }
    }
    if (!glb_link_scene(l)) return 0;

    /* Parents enter the queue before their children, and a cycle never enters it. */
    uint32_t queued = 0u;
    for (uint32_t i = 0u; i < table->count; ++i) {
        if (nodes[i].parent_index < 0) l->node_queue[queued++] = i;
    }
    for (uint32_t head = 0u; head < queued; ++head) {
        const uint32_t index  = l->node_queue[head];
        PalGlbNode*    node   = &nodes[index];
        const double*  parent = node->parent_index < 0 ? NULL : &l->worlds[(size_t)node->parent_index * 16u];
        double*        world  = &l->worlds[(size_t)index * 16u];
        for (uint32_t c = 0u; c < 16u; c += 4u) {
            for (uint32_t r = 0u; r < 4u; ++r) {
                const float* m = &node->local[c];
                world[c + r] = parent ? parent[r] * (double)m[0] + parent[4u + r] * (double)m[1]
                    + parent[8u + r] * (double)m[2] + parent[12u + r] * (double)m[3] : (double)m[r];
                if (!(fabs(world[c + r]) <= (double)FLT_MAX)) return glb_fail(j, "node %u has a transform out of range", index);
                node->world[c + r] = (float)world[c + r];
            }
        }
        if (parent) node->in_scene = nodes[node->parent_index].in_scene;
        const uint32_t array = glb_json_get(j, table->tokens[index], "children");
        for (uint32_t t = array + 1u; array != 0u && t < j->tokens[array].next; ++t) {
            l->node_queue[queued++] = (uint32_t)j->tokens[t].number;
        }
    }
    return queued == table->count ? 1 : glb_fail(j, "the node hierarchy has a cycle");
}

static int glb_load(GlbLoader* l, const uint8_t* data, size_t size) {
    const uint8_t* text      = NULL;
    uint32_t       text_size = 0u;
    PalGlbScene*   s         = l->scene;
    if (!glb_read_container(l, data, size, &text, &text_size)) return 0;
    if (!glb_json_parse(&l->json, text, text_size)) return 0;
    if (!glb_read_document(l) || !glb_read_views(l) || !glb_read_accessors(l) || !glb_read_textures(l)) return 0;
    s->materials = (PalGlbMaterial*)glb_alloc(&l->json, l->tables[GLB_MATERIALS].count, sizeof(PalGlbMaterial));
    if (!s->materials) return 0;
    s->material_count = l->tables[GLB_MATERIALS].count;
    for (uint32_t i = 0u; i < s->material_count; ++i) {
        if (!glb_read_material(l, l->tables[GLB_MATERIALS].tokens[i], &s->materials[i])) return 0;
    }
    return glb_read_meshes(l) && glb_read_nodes(l);
}

int32_t pal_glb_parse(const uint8_t* data, size_t size, PalGlbScene* out, char* err_buf, size_t err_cap) {
    GlbLoader l;
    memset(&l, 0, sizeof(l));
    memset(out, 0, sizeof(*out));
    l.scene        = out;
    l.json.err_buf = err_buf;
    l.json.err_cap = err_cap;
    if (err_cap > 0u) err_buf[0] = '\0';
    const int ok = glb_load(&l, data, size);
    if (!ok) pal_glb_free(out);
    for (uint32_t i = 0u; i < GLB_TABLE_COUNT; ++i) free(l.tables[i].tokens);
    free(l.json.tokens);
    free(l.views);
    free(l.accessors);
    free(l.images);
    free(l.texture_images);
    free(l.bindings);
    free(l.worlds);
    free(l.node_queue);
    return ok;
}

void pal_glb_free(PalGlbScene* scene) {
    for (uint32_t i = 0u; i < scene->mesh_count; ++i) free(scene->meshes[i].name);
    for (uint32_t i = 0u; i < scene->material_count; ++i) free(scene->materials[i].name);
    for (uint32_t i = 0u; i < scene->node_count; ++i) free(scene->nodes[i].name);
    for (uint32_t i = 0u; i < scene->primitive_count; ++i) {
        PalGlbPrimitive* p = &scene->primitives[i];
        free(p->positions);
        free(p->normals);
        free(p->tangents);
        for (uint32_t k = 0u; k < PAL_GLB_MAX_UV_SETS; ++k) free(p->uvs[k]);
        free(p->indices);
    }
    free(scene->meshes);
    free(scene->materials);
    free(scene->nodes);
    free(scene->primitives);
    memset(scene, 0, sizeof(*scene));
}
