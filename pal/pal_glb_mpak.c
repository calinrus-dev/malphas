/* Parsed glTF scene to MPAK0001 archive. See pal_glb_mpak.h for what is packed. */
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_glb_mpak.h"
#include "pal_file.h"
#include "vk_tex.h"

#include <float.h>
#include <math.h>
#include <stdarg.h>

/* Limits of the loaders in pal/vk_mesh.c. The index limit also keeps a mesh below their 131072 meshlets,
 * because a meshlet closes with 21 triangles or more. */
#define PACK_MAX_BYTES     0x80000000u
#define PACK_MAX_MESHES    2048u
#define PACK_MAX_INSTANCES 65536u
#define PACK_MAX_VERTICES  1048576u
#define PACK_MAX_INDICES   4194304u

#define MESHLET_MAX_VERTICES  64u
#define MESHLET_MAX_TRIANGLES 124u
#define PACK_UNUSED           UINT32_MAX

/* Entry kinds of scripts/baker/constants.py. */
enum { KIND_MESH = 1, KIND_MATERIALS = 2, KIND_MANIFEST = 3, KIND_TEXTURE = 4, KIND_INSTANCES = 5, KIND_MATERIAL_FLAGS = 6 };

enum { MAP_EMISSION, MAP_ALBEDO, MAP_NRM_ARM, MAP_COUNT };

typedef struct Pack {
    const PalGlbScene* scene;
    uint8_t*           data;
    uint64_t           size;
    uint64_t           capacity;
    MpakTocEntryC*     toc;
    uint32_t           entry_count;
    uint32_t*          mesh_ids;                    /* per primitive, PACK_UNUSED until a node places it */
    uint32_t           primitives[PACK_MAX_MESHES]; /* per mesh id */
    PalGlbMpakStats    stats;
    char*              err_buf;
    size_t             err_cap;
} Pack;

typedef struct SortedTriangle { double cell[3]; uint32_t index; } SortedTriangle;

/* The arrays share one block, which starts at sums. */
typedef struct MeshBuild {
    const PalGlbPrimitive* primitive;
    const float*           uvs;       /* NULL projects the positions onto the XZ plane */
    double*                sums;      /* tangent and bitangent per packed vertex */
    SortedTriangle*        triangles;
    uint32_t*              slots;     /* packed vertex of each source vertex */
    uint32_t*              sources;   /* source vertex of each packed vertex */
    uint32_t*              indices;   /* packed vertices in source order */
    uint32_t*              ordered;   /* packed vertices in meshlet order */
    uint32_t*              meshlets;  /* first vertex, first triangle, vertex count, triangle count */
    uint32_t               vertex_count;
    uint32_t               meshlet_count;
} MeshBuild;

static int pack_fail(Pack* p, const char* format, ...) {
    va_list args;
    va_start(args, format);
    (void)vsnprintf(p->err_buf, p->err_cap, format, args);
    va_end(args);
    return 0;
}

static uint64_t fnv1a_64(const void* data, size_t size) {
    const uint8_t* bytes = (const uint8_t*)data;
    uint64_t hash = 0xCBF29CE484222325ULL;
    for (size_t i = 0u; i < size; ++i) hash = (hash ^ bytes[i]) * 0x00000100000001B3ULL;
    return hash;
}

static uint64_t align_64(uint64_t size) { return (size + 63u) & ~63ULL; }

/* Appends zeroed bytes at the next multiple of 8. The pointer is valid until the next call. */
static uint8_t* pack_append(Pack* p, uint64_t bytes) {
    const uint64_t start = (p->size + 7u) & ~7ULL;
    if (bytes > PACK_MAX_BYTES - start) { (void)pack_fail(p, "archive exceeds %u bytes", PACK_MAX_BYTES); return NULL; }
    const uint64_t end = start + bytes;
    if (end > p->capacity) {
        const uint64_t capacity = end > p->capacity * 2u ? end : p->capacity * 2u;
        uint8_t* data = (uint8_t*)realloc(p->data, (size_t)capacity);
        if (!data) { (void)pack_fail(p, "out of memory"); return NULL; }
        p->data     = data;
        p->capacity = capacity;
    }
    memset(p->data + p->size, 0, (size_t)(end - p->size));
    p->size = end;
    return p->data + start;
}

/* Starts an entry with head and returns the zeroed tail_bytes after it, or NULL on failure. */
static uint8_t* pack_entry(Pack* p, const char* path, uint32_t kind, const void* head, size_t head_bytes, uint64_t tail_bytes) {
    uint8_t* payload = pack_append(p, head_bytes + tail_bytes);
    if (!payload) return NULL;
    const uint64_t offset = (uint64_t)(payload - p->data);
    p->toc[p->entry_count++] = (MpakTocEntryC){fnv1a_64(path, strlen(path)), offset, head_bytes + tail_bytes, kind, 0u};
    memcpy(payload, head, head_bytes);
    return payload + head_bytes;
}

static uint32_t read_u32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8u) | ((uint32_t)p[2] << 16u) | ((uint32_t)p[3] << 24u);
}

static uint64_t read_u64(const uint8_t* p) { return (uint64_t)read_u32(p) | ((uint64_t)read_u32(p + 4) << 32u); }

/* VkFormat of an image that malphas_ktx2_parse accepts, or 0. A pack with a bad emission map does not load. */
static uint32_t ktx2_format(const PalGlbTextureRef* image) {
    if (image->format != PAL_GLB_IMAGE_KTX2 || image->size < 80u) return 0u;
    const uint8_t* data   = image->data;
    const uint32_t format = read_u32(data + 12), levels = read_u32(data + 40) ? read_u32(data + 40) : 1u;
    uint32_t       width  = read_u32(data + 20), height = read_u32(data + 24);
    const uint32_t rgba8  = format == 37u || format == 43u;
    if (!rgba8 && format != 145u && format != 146u && format != 157u && format != 158u) return 0u; /* BC7, ASTC 4x4 */
    if (width == 0u || height == 0u || width > MALPHAS_MTEX_MAX_DIM || height > MALPHAS_MTEX_MAX_DIM) return 0u;
    if (read_u32(data + 28) > 1u || read_u32(data + 32) > 1u || read_u32(data + 36) > 1u) return 0u;
    if (read_u32(data + 44) != 0u) return 0u;
    /* The loader passes the level count to vkCreateImage, which requires at most a full chain. */
    if (levels > MALPHAS_MTEX_MAX_MIPS || ((width | height) >> (levels - 1u)) == 0u) return 0u;
    if (image->size < 80u + (size_t)levels * 24u) return 0u;
    for (uint32_t i = 0u; i < levels; ++i) {
        const uint8_t* level  = data + 80 + (size_t)i * 24u;
        const uint64_t offset = read_u64(level), size = read_u64(level + 8);
        const uint64_t need   = rgba8 ? (uint64_t)width * height * 4u : (uint64_t)((width + 3u) / 4u) * ((height + 3u) / 4u) * 16u;
        if (size < need || offset > image->size || size > image->size - offset) return 0u;
        width  = width > 1u ? width / 2u : 1u;
        height = height > 1u ? height / 2u : 1u;
    }
    return format;
}

typedef struct MaterialMaps {
    const PalGlbTextureRef* maps[MAP_COUNT]; /* NULL when not packed */
    uint32_t                uv_set;
    uint32_t                packed;
    uint32_t                skipped;
} MaterialMaps;

/* A vertex holds one UV set. The emission map needs TEXCOORD_0, otherwise the first packed map chooses. */
static MaterialMaps select_maps(const PalGlbMaterial* m) {
    const PalGlbTextureRef* const refs[MAP_COUNT] = {&m->emissive_texture, &m->base_color_texture, &m->normal_texture};
    const PalGlbTextureRef* const arm = &m->metallic_roughness_texture;
    MaterialMaps out = {{NULL, NULL, NULL}, 0u, 0u, 0u};
    for (uint32_t i = 0u; i < MAP_COUNT; ++i) {
        if (!refs[i]->data) continue;
        const uint32_t format = ktx2_format(refs[i]);
        int usable = format != 0u && (out.packed == 0u || refs[i]->uv_set == out.uv_set);
        if (i == MAP_EMISSION) usable = usable && refs[i]->uv_set == 0u && (format == 43u || format == 146u || format == 158u);
        /* The renderer reads normal, roughness and metallic from one image. */
        if (i == MAP_NRM_ARM && arm->data) usable = usable && arm->image_index == refs[i]->image_index && arm->uv_set == refs[i]->uv_set;
        if (!usable) { ++out.skipped; continue; }
        out.maps[i] = refs[i];
        out.uv_set  = refs[i]->uv_set;
        ++out.packed;
    }
    if (arm->data && !out.maps[MAP_NRM_ARM]) ++out.skipped;
    return out;
}

static uint32_t unorm8(float value) { return (uint32_t)rint(fmin((double)value, 1.0) * 255.0); }

static int pack_materials(Pack* p) {
    const uint32_t count = p->stats.material_count;
    const MmatHeaderC header = {MALPHAS_MMAT_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, count, {0u}};
    uint32_t flags[MALPHAS_MAX_GPU_MATERIALS], any_flags = 0u;
    uint8_t* out = pack_entry(p, "materials.mmat", KIND_MATERIALS, &header, sizeof(header), (uint64_t)count * sizeof(GpuMaterial32));
    if (!out) return 0;
    for (uint32_t i = 0u; i < count; ++i) {
        GpuMaterial32 gpu = {{1.0f, 1.0f, 1.0f}, 1.0f, {0.0f, 0.0f, 0.0f}, 1.0f}; /* glTF default material */
        flags[i] = unorm8(0.5f) << 8u | 255u << 16u;
        if (i < p->scene->material_count) {
            const PalGlbMaterial* m = &p->scene->materials[i];
            const int lit = !m->emissive_texture.data || select_maps(m).maps[MAP_EMISSION];
            for (uint32_t k = 0u; k < 3u; ++k) {
                gpu.albedo[k]   = m->base_color[k];
                gpu.emissive[k] = lit ? (float)((double)m->emissive[k] * (double)m->emissive_strength) : 0.0f;
            }
            gpu.roughness = fmaxf(m->roughness, 0.04f);
            gpu.metallic  = m->metallic;
            flags[i] = unorm8(m->alpha_cutoff) << 8u | unorm8(m->alpha_mode ? m->base_color[3] : 1.0f) << 16u;
            if (m->alpha_mode == PAL_GLB_ALPHA_MASK) flags[i] |= MALPHAS_MAT_FLAG_ALPHA_MASK;
            if (m->alpha_mode == PAL_GLB_ALPHA_BLEND) flags[i] |= MALPHAS_MAT_FLAG_ALPHA_BLEND;
            if (m->double_sided) flags[i] |= MALPHAS_MAT_FLAG_DOUBLE_SIDED;
            any_flags |= m->double_sided | m->alpha_mode;
        }
        memcpy(out + (size_t)i * sizeof(gpu), &gpu, sizeof(gpu));
    }
    return !any_flags || pack_entry(p, "materials_flags.bin", KIND_MATERIAL_FLAGS, flags, count * sizeof(uint32_t), 0u);
}

static int pack_textures(Pack* p) {
    static const char* const names[MAP_COUNT] = {"emission", "albedo", "nrm_arm"};
    for (uint32_t i = 0u; i < p->scene->material_count; ++i) {
        const MaterialMaps maps = select_maps(&p->scene->materials[i]);
        for (uint32_t k = 0u; k < MAP_COUNT; ++k) {
            if (!maps.maps[k]) continue;
            char path[64];
            (void)snprintf(path, sizeof(path), "tex/%u_%s.ktx2", i, names[k]);
            if (!pack_entry(p, path, KIND_TEXTURE, maps.maps[k]->data, maps.maps[k]->size, 0u)) return 0;
        }
        p->stats.texture_count += maps.packed;
        p->stats.skipped_texture_count += maps.skipped;
    }
    return 1;
}

static uint32_t material_slot(const Pack* p, const PalGlbPrimitive* primitive) {
    return primitive->material_index < 0 ? p->scene->material_count : (uint32_t)primitive->material_index;
}

/* Without records, counts the placements and numbers each primitive at its first one. */
static int place_mesh(Pack* p, uint32_t mesh_index, const float* world, uint8_t* records) {
    const PalGlbMesh* mesh = &p->scene->meshes[mesh_index];
    for (uint32_t i = 0u; i < mesh->primitive_count; ++i) {
        const uint32_t primitive = mesh->first_primitive + i;
        const uint32_t slot      = material_slot(p, &p->scene->primitives[primitive]);
        if (records) {
            MinstRecord64 record = {{0.0f}, p->mesh_ids[primitive], slot + 1u, 1u, 0u};
            for (uint32_t k = 0u; k < 12u; ++k) record.world[k] = world[k % 4u * 4u + k / 4u];
            memcpy(records + (size_t)p->stats.instance_count * sizeof(record), &record, sizeof(record));
        } else if (p->mesh_ids[primitive] == PACK_UNUSED) {
            if (p->stats.mesh_count == PACK_MAX_MESHES) return pack_fail(p, "scene places more than %u meshes", PACK_MAX_MESHES);
            p->primitives[p->stats.mesh_count] = primitive;
            p->mesh_ids[primitive] = p->stats.mesh_count++;
            if (slot >= p->stats.material_count) p->stats.material_count = slot + 1u;
        }
        if (p->stats.instance_count == PACK_MAX_INSTANCES) return pack_fail(p, "scene exceeds %u placements", PACK_MAX_INSTANCES);
        ++p->stats.instance_count;
    }
    return 1;
}

static int place_scene(Pack* p, uint8_t* records) {
    static const float identity[16] = {1.0f, 0.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f, 1.0f};
    const PalGlbScene* s = p->scene;
    p->stats.instance_count = 0u;
    for (uint32_t i = 0u; i < s->node_count; ++i) {
        const PalGlbNode* node = &s->nodes[i];
        if (node->in_scene && node->mesh_index >= 0 && !place_mesh(p, (uint32_t)node->mesh_index, node->world, records)) return 0;
    }
    /* A file without nodes is a mesh library. */
    for (uint32_t i = 0u; s->node_count == 0u && i < s->mesh_count; ++i) {
        if (!place_mesh(p, i, identity, records)) return 0;
    }
    return 1;
}

static double dot(const double* a, const double* b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }

static void cross(const double* a, const double* b, double* out) {
    out[0] = a[1] * b[2] - a[2] * b[1];
    out[1] = a[2] * b[0] - a[0] * b[2];
    out[2] = a[0] * b[1] - a[1] * b[0];
}

static void normalize(double* v) {
    const double square = dot(v, v);
    if (square <= 1e-20) { v[0] = v[2] = 0.0; v[1] = 1.0; return; }
    for (uint32_t k = 0u; k < 3u; ++k) v[k] *= 1.0 / sqrt(square);
}

static void vertex_uv(const MeshBuild* b, uint32_t source, double out[2]) {
    const float* position = &b->primitive->positions[(size_t)source * 3u];
    out[0] = b->uvs ? (double)b->uvs[(size_t)source * 2u] : (double)position[0] + 0.5;
    out[1] = b->uvs ? (double)b->uvs[(size_t)source * 2u + 1u] : (double)position[2] + 0.5;
}

static void sum_tangents(MeshBuild* b) {
    for (uint32_t t = 0u; t < b->primitive->index_count; t += 3u) {
        double p[3][3], uv[3][2];
        for (uint32_t c = 0u; c < 3u; ++c) {
            const uint32_t source = b->sources[b->indices[t + c]];
            for (uint32_t k = 0u; k < 3u; ++k) p[c][k] = (double)b->primitive->positions[(size_t)source * 3u + k];
            vertex_uv(b, source, uv[c]);
        }
        const double du1 = uv[1][0] - uv[0][0], dv1 = uv[1][1] - uv[0][1];
        const double du2 = uv[2][0] - uv[0][0], dv2 = uv[2][1] - uv[0][1];
        const double determinant = du1 * dv2 - du2 * dv1;
        if (fabs(determinant) <= 1e-12) continue;
        const double inverse = 1.0 / determinant;
        for (uint32_t k = 0u; k < 3u; ++k) {
            const double e1 = p[1][k] - p[0][k], e2 = p[2][k] - p[0][k];
            const double tangent = (e1 * dv2 - e2 * dv1) * inverse, bitangent = (e2 * du1 - e1 * du2) * inverse;
            for (uint32_t c = 0u; c < 3u; ++c) {
                double* sum = &b->sums[(size_t)b->indices[t + c] * 6u];
                sum[k] += tangent;
                sum[3u + k] += bitangent;
            }
        }
    }
}

/* The shaders take the bitangent sign from the length: 1 for +1 and 0.5 for -1. */
static void vertex_tangent(const MeshBuild* b, uint32_t vertex, const double normal[3], double out[3]) {
    double scale = 1.0;
    if (b->primitive->tangents) {
        const float* authored = &b->primitive->tangents[(size_t)b->sources[vertex] * 4u];
        for (uint32_t k = 0u; k < 3u; ++k) out[k] = (double)authored[k];
        if (authored[3] < 0.0f) scale = 0.5;
        normalize(out);
    } else {
        const double* sum = &b->sums[(size_t)vertex * 6u];
        const double  along = dot(sum, normal);
        for (uint32_t k = 0u; k < 3u; ++k) out[k] = sum[k] - normal[k] * along;
        if (dot(out, out) <= 1e-12) {
            const int steep = fabs(normal[1]) > 0.92;
            const double up[3] = {steep ? 1.0 : 0.0, steep ? 0.0 : 1.0, 0.0};
            cross(up, normal, out);
            normalize(out);
        } else {
            double bitangent[3];
            normalize(out);
            cross(normal, out, bitangent);
            /* glTF V points down and green points up, so the encoded bitangent is -dP/dv. */
            if (dot(bitangent, sum + 3) > 0.0) scale = 0.5;
        }
    }
    for (uint32_t k = 0u; k < 3u; ++k) out[k] *= scale;
}

static int compare_triangles(const void* left, const void* right) {
    const SortedTriangle* a = (const SortedTriangle*)left;
    const SortedTriangle* b = (const SortedTriangle*)right;
    for (uint32_t k = 0u; k < 3u; ++k) {
        if (a->cell[k] != b->cell[k]) return a->cell[k] < b->cell[k] ? -1 : 1;
    }
    return a->index < b->index ? -1 : a->index > b->index;
}

/* Sorts the triangles by quarter-unit centroid cell (Y, X, Z), then cuts them into meshlets. */
static void build_meshlets(MeshBuild* b) {
    static const uint32_t axes[3] = {1u, 0u, 2u};
    const PalGlbPrimitive* m = b->primitive;
    const uint32_t count = m->index_count / 3u;
    for (uint32_t t = 0u; t < count; ++t) {
        b->triangles[t].index = t;
        for (uint32_t k = 0u; k < 3u; ++k) {
            double sum = 0.0;
            for (uint32_t c = 0u; c < 3u; ++c) sum += (double)m->positions[(size_t)m->indices[t * 3u + c] * 3u + axes[k]];
            b->triangles[t].cell[k] = rint(sum / 3.0 * 4.0);
        }
    }
    qsort(b->triangles, count, sizeof(*b->triangles), compare_triangles);

    uint32_t* owners = b->slots; /* no longer needed as a remap: the last meshlet of each vertex */
    uint32_t* meshlet = NULL;
    memset(owners, 0, (size_t)m->vertex_count * sizeof(*owners));
    for (uint32_t t = 0u; t < count; ++t) {
        const uint32_t* corners = &b->indices[(size_t)b->triangles[t].index * 3u];
        uint32_t added = 0u;
        for (uint32_t c = 0u; c < 3u; ++c) {
            const int repeated = (c > 0u && corners[c] == corners[0]) || (c > 1u && corners[c] == corners[1]);
            added += !repeated && owners[corners[c]] != b->meshlet_count;
        }
        if (!meshlet || meshlet[3] == MESHLET_MAX_TRIANGLES || meshlet[2] + added > MESHLET_MAX_VERTICES) {
            meshlet = &b->meshlets[(size_t)b->meshlet_count++ * 4u];
            meshlet[0] = PACK_UNUSED;
            meshlet[1] = t;
        }
        for (uint32_t c = 0u; c < 3u; ++c) {
            if (owners[corners[c]] != b->meshlet_count) ++meshlet[2];
            if (corners[c] < meshlet[0]) meshlet[0] = corners[c];
            owners[corners[c]] = b->meshlet_count;
            b->ordered[t * 3u + c] = corners[c];
        }
        ++meshlet[3];
    }
}

static int write_mesh(Pack* p, const MeshBuild* b, uint32_t mesh_id) {
    const PalGlbPrimitive* primitive = b->primitive;
    MmeshHeaderC header = {
        MALPHAS_MMSH_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, 0u, b->vertex_count, primitive->index_count, b->meshlet_count,
        material_slot(p, primitive) + 1u, {FLT_MAX, FLT_MAX, FLT_MAX}, 0.0f, {-FLT_MAX, -FLT_MAX, -FLT_MAX}, 0u
    };
    for (uint32_t i = 0u; i < b->vertex_count * 3u; ++i) {
        const float value = primitive->positions[(size_t)b->sources[i / 3u] * 3u + i % 3u];
        header.aabb_min[i % 3u] = fminf(header.aabb_min[i % 3u], value);
        header.aabb_max[i % 3u] = fmaxf(header.aabb_max[i % 3u], value);
    }
    double radius = 0.05, offset[3];
    for (uint32_t i = 0u; i < b->vertex_count * 3u; ++i) {
        const double center = ((double)header.aabb_min[i % 3u] + (double)header.aabb_max[i % 3u]) * 0.5;
        offset[i % 3u] = (double)primitive->positions[(size_t)b->sources[i / 3u] * 3u + i % 3u] - center;
        if (i % 3u == 2u) radius = fmax(radius, sqrt(dot(offset, offset)));
    }
    if (radius > (double)FLT_MAX) return pack_fail(p, "mesh %u has bounds out of range", mesh_id);
    header.bound_radius = (float)radius;

    const uint64_t attributes = align_64((uint64_t)b->vertex_count * 12u);
    const uint64_t indices    = attributes + align_64((uint64_t)b->vertex_count * sizeof(GpuVertexAttr32));
    const uint64_t meshlets   = indices + align_64((uint64_t)primitive->index_count * sizeof(uint32_t));
    char path[64];
    (void)snprintf(path, sizeof(path), "mesh/%u.mmesh", mesh_id);
    uint8_t* out = pack_entry(p, path, KIND_MESH, &header, sizeof(header), meshlets + align_64((uint64_t)b->meshlet_count * 16u));
    if (!out) return 0;
    for (uint32_t i = 0u; i < b->vertex_count; ++i) {
        const uint32_t source = b->sources[i];
        double normal[3], uv[2], tangent[3];
        for (uint32_t k = 0u; k < 3u; ++k) normal[k] = (double)primitive->normals[(size_t)source * 3u + k];
        normalize(normal);
        vertex_uv(b, source, uv);
        vertex_tangent(b, i, normal, tangent);
        const GpuVertexAttr32 attribute = {
            {(float)normal[0], (float)normal[1], (float)normal[2]}, {(float)uv[0], (float)uv[1]},
            {(float)tangent[0], (float)tangent[1], (float)tangent[2]}
        };
        memcpy(out + (size_t)i * 12u, &primitive->positions[(size_t)source * 3u], 12u);
        memcpy(out + attributes + (size_t)i * sizeof(attribute), &attribute, sizeof(attribute));
    }
    memcpy(out + indices, b->ordered, (size_t)primitive->index_count * sizeof(uint32_t));
    memcpy(out + meshlets, b->meshlets, (size_t)b->meshlet_count * 16u);
    p->stats.vertex_count += b->vertex_count;
    p->stats.triangle_count += primitive->index_count / 3u;
    return 1;
}

static int build_mesh(Pack* p, MeshBuild* b, uint32_t mesh_id) {
    const PalGlbPrimitive* primitive = b->primitive;
    const uint32_t count = primitive->index_count;
    /* Primitives often share one vertex buffer. Each mesh gets only the vertices it uses, and so its own bounds. */
    for (uint32_t i = 0u; i < count; ++i) b->slots[primitive->indices[i]] = 1u;
    for (uint32_t i = 0u; i < primitive->vertex_count; ++i) {
        if (!b->slots[i]) continue;
        b->slots[i] = b->vertex_count;
        b->sources[b->vertex_count++] = i;
    }
    if (b->vertex_count > PACK_MAX_VERTICES) return pack_fail(p, "mesh %u exceeds %u vertices", mesh_id, PACK_MAX_VERTICES);
    for (uint32_t i = 0u; i < count; ++i) b->indices[i] = b->slots[primitive->indices[i]];
    if (!primitive->tangents) sum_tangents(b);
    build_meshlets(b);
    return write_mesh(p, b, mesh_id);
}

static int pack_mesh(Pack* p, const PalGlbPrimitive* primitive, uint32_t mesh_id) {
    const uint32_t slot     = material_slot(p, primitive);
    const size_t   vertices = primitive->vertex_count, count = primitive->index_count;
    MeshBuild b;
    memset(&b, 0, sizeof(b));
    b.primitive = primitive;
    b.uvs       = primitive->uvs[0];
    if (slot < p->scene->material_count) {
        const MaterialMaps maps = select_maps(&p->scene->materials[slot]);
        b.uvs = primitive->uvs[maps.uv_set];
        if (maps.packed && !b.uvs) return pack_fail(p, "mesh %u lacks TEXCOORD_%u for material %u", mesh_id, maps.uv_set, slot);
    }
    if (count > PACK_MAX_INDICES) return pack_fail(p, "mesh %u exceeds %u indices", mesh_id, PACK_MAX_INDICES);
    b.sums = (double*)calloc(vertices * (6u * sizeof(double) + 2u * sizeof(uint32_t))
        + count / 3u * (sizeof(SortedTriangle) + 10u * sizeof(uint32_t)), 1u);
    if (!b.sums) return pack_fail(p, "out of memory");
    b.triangles = (SortedTriangle*)(void*)(b.sums + vertices * 6u);
    b.slots     = (uint32_t*)(void*)(b.triangles + count / 3u);
    b.sources   = b.slots + vertices;
    b.indices   = b.sources + vertices;
    b.ordered   = b.indices + count;
    b.meshlets  = b.ordered + count;
    const int ok = build_mesh(p, &b, mesh_id);
    free(b.sums);
    return ok;
}

static int compare_entries(const void* left, const void* right) {
    const uint64_t a = ((const MpakTocEntryC*)left)->path_hash, b = ((const MpakTocEntryC*)right)->path_hash;
    return a < b ? -1 : a > b;
}

static int pack_scene(Pack* p) {
    const PalGlbScene* s = p->scene;
    p->mesh_ids = (uint32_t*)malloc(((size_t)s->primitive_count + 1u) * sizeof(uint32_t));
    if (!p->mesh_ids) return pack_fail(p, "out of memory");
    memset(p->mesh_ids, 0xFF, (size_t)s->primitive_count * sizeof(uint32_t));
    p->stats.material_count = s->material_count;
    if (!place_scene(p, NULL)) return 0;
    if (p->stats.mesh_count == 0u) return pack_fail(p, "the scene places no mesh");
    if (p->stats.material_count > MALPHAS_MAX_GPU_MATERIALS) {
        return pack_fail(p, "scene needs %u materials, over the limit of %u", p->stats.material_count, MALPHAS_MAX_GPU_MATERIALS);
    }
    /* Manifest, materials, flags and instances, then the meshes and the maps of each material. */
    p->toc = (MpakTocEntryC*)calloc(4u + (size_t)p->stats.mesh_count + (size_t)s->material_count * MAP_COUNT, sizeof(MpakTocEntryC));
    if (!p->toc) return pack_fail(p, "out of memory");

    const MbakManifestC manifest = {
        MALPHAS_MBAK_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, p->stats.mesh_count, p->stats.material_count, 0u, {0u}
    };
    const MinstHeaderC instances = {MALPHAS_MINST_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, p->stats.instance_count, {0u}};
    if (!pack_append(p, sizeof(MpakHeaderC))
        || !pack_entry(p, "manifest.mbak", KIND_MANIFEST, &manifest, sizeof(manifest), 0u) || !pack_materials(p)) return 0;
    uint8_t* out = pack_entry(p, "instances.minst", KIND_INSTANCES, &instances, sizeof(instances),
                              (uint64_t)p->stats.instance_count * sizeof(MinstRecord64));
    if (!out || !place_scene(p, out)) return 0;
    for (uint32_t i = 0u; i < p->stats.mesh_count; ++i) {
        if (!pack_mesh(p, &s->primitives[p->primitives[i]], i)) return 0;
    }
    if (!pack_textures(p)) return 0;

    const uint64_t toc_bytes = (uint64_t)p->entry_count * sizeof(MpakTocEntryC);
    qsort(p->toc, p->entry_count, sizeof(MpakTocEntryC), compare_entries);
    out = pack_append(p, toc_bytes);
    if (!out) return 0;
    memcpy(out, p->toc, (size_t)toc_bytes);
    const MpakHeaderC header = {
        MALPHAS_MPAK_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, 0u, p->entry_count, 0u, p->size - toc_bytes, sizeof(MpakHeaderC),
        p->size, fnv1a_64(p->toc, (size_t)toc_bytes), 0u
    };
    memcpy(p->data, &header, sizeof(header));
    return 1;
}

int32_t pal_glb_to_mpak(const PalGlbScene* scene, PalGlbMpak* out, char* err_buf, size_t err_cap) {
    Pack p;
    memset(&p, 0, sizeof(p));
    memset(out, 0, sizeof(*out));
    p.scene   = scene;
    p.err_buf = err_buf;
    p.err_cap = err_cap;
    if (err_cap > 0u) err_buf[0] = '\0';
    const int ok = pack_scene(&p);
    if (ok) *out = (PalGlbMpak){p.data, (size_t)p.size, p.stats};
    else free(p.data);
    free(p.toc);
    free(p.mesh_ids);
    return ok;
}

void pal_glb_mpak_free(PalGlbMpak* mpak) {
    free(mpak->data);
    memset(mpak, 0, sizeof(*mpak));
}

/* A GLB stores its length in 32 bits, so nothing longer can be valid. */
static uint8_t* read_glb(const char* path, size_t* size) {
    FILE*    file     = fopen(path, "rb");
    uint8_t* data     = NULL;
    uint64_t capacity = 65536u, used = 0u;
    int      ok       = 0;
    while (file && !ok && capacity <= (uint64_t)UINT32_MAX + 1u) {
        uint8_t* grown = (uint8_t*)realloc(data, (size_t)capacity);
        if (!grown) break;
        data = grown;
        used += fread(data + used, 1u, (size_t)(capacity - used), file);
        if (ferror(file)) break;
        ok = used < capacity;
        capacity *= 2u;
    }
    if (file) (void)fclose(file);
    if (!ok) { free(data); return NULL; }
    *size = (size_t)used;
    return data;
}

int32_t pal_glb_file_to_mpak_file(
    const char* glb_path, const char* mpak_path, PalGlbMpakStats* stats, char* err_buf, size_t err_cap
) {
    PalGlbScene scene;
    PalGlbMpak  mpak;
    size_t      size = 0u;
    memset(stats, 0, sizeof(*stats));
    uint8_t* data = read_glb(glb_path, &size);
    if (!data) { (void)snprintf(err_buf, err_cap, "cannot read %s", glb_path); return 0; }
    int ok = pal_glb_parse(data, size, &scene, err_buf, err_cap);
    if (ok) {
        ok = pal_glb_to_mpak(&scene, &mpak, err_buf, err_cap);
        pal_glb_free(&scene);
    }
    free(data);
    if (!ok) return 0;
    ok = malphas_write_file(mpak_path, mpak.data, mpak.size, 0u) == 0;
    if (ok) *stats = mpak.stats;
    else (void)snprintf(err_buf, err_cap, "cannot write %s", mpak_path);
    pal_glb_mpak_free(&mpak);
    return ok;
}
