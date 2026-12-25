/* Adds the meshes of a .glb to the live pool, and lists the objects that show them. */
#include "vk_internal.h"
#include "pal_glb.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Nodes that differ only in their translation share a mesh. */
typedef struct ImportSource {
    const PalGlbPrimitive* prim;
    const float*           world;
    float                  center[3];
    float                  size;
} ImportSource;

static void cross(const float a[3], const float b[3], float out[3]) {
    for (unsigned k = 0u; k < 3u; ++k) out[k] = a[(k + 1u) % 3u] * b[(k + 2u) % 3u] - a[(k + 2u) % 3u] * b[(k + 1u) % 3u];
}

static void transform(const float* m, const float v[3], float out[3]) {
    for (unsigned k = 0u; k < 3u; ++k) out[k] = m[k] * v[0] + m[4u + k] * v[1] + m[8u + k] * v[2];
}

static int normalize(float v[3]) {
    const float len = sqrtf(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (!(len > 1e-20f) || !isfinite(len)) return 0;
    for (unsigned k = 0u; k < 3u; ++k) v[k] /= len;
    return 1;
}

/* Applies the node matrix, which can mirror and shear, and fits the result in a unit cube: culling and colliders take
 * every mesh for one. Returns 0 for a mesh without a finite extent and -1 without memory. */
static int build_mesh(ImportSource* src, TempMesh* out) {
    const PalGlbPrimitive* p = src->prim;
    const float* m = src->world;
    const size_t count = p->vertex_count;
    GpuVertexAttr32* attr = (GpuVertexAttr32*)malloc(count * (sizeof(*attr) + 12u) + (size_t)p->index_count * 4u);
    if (!attr) return -1;
    float*    pos = (float*)(attr + count);
    uint32_t* idx = (uint32_t*)(pos + count * 3u);
    float lo[3] = { INFINITY, INFINITY, INFINITY }, hi[3] = { -INFINITY, -INFINITY, -INFINITY };
    int finite = p->index_count != 0u;
    for (size_t i = 0u; i < count * 3u; ++i) {
        if (i % 3u == 0u) transform(m, p->positions + i, pos + i);
        finite &= isfinite(pos[i]) != 0;
        lo[i % 3u] = fminf(lo[i % 3u], pos[i]);
        hi[i % 3u] = fmaxf(hi[i % 3u], pos[i]);
    }
    src->size = fmaxf(hi[0] - lo[0], fmaxf(hi[1] - lo[1], hi[2] - lo[2]));
    if (!finite || !(src->size > 1e-9f) || src->size > 1e9f) { free(attr); return 0; }

    *out = (TempMesh){ .pos = pos, .attr = attr, .idx = idx, .vcount = p->vertex_count, .icount = p->index_count,
                       .meshlet_count = 1u, .mat_index = UINT32_MAX };
    for (unsigned k = 0u; k < 3u; ++k) {
        src->center[k] = 0.5f * (lo[k] + hi[k]);
        out->bounds.max_p[k] = 0.5f * (hi[k] - lo[k]) / src->size;
        out->bounds.min_p[k] = -out->bounds.max_p[k];
    }
    float cof[12] = {0}; /* the cofactors take normals through any matrix */
    for (unsigned k = 0u; k < 3u; ++k) cross(m + 4u * ((k + 1u) % 3u), m + 4u * ((k + 2u) % 3u), cof + 4u * k);
    const float side = m[0] * cof[0] + m[1] * cof[1] + m[2] * cof[2] < 0.0f ? -1.0f : 1.0f;
    for (size_t i = 0u; i < count; ++i) {
        for (unsigned k = 0u; k < 3u; ++k) pos[i * 3u + k] = (pos[i * 3u + k] - src->center[k]) / src->size;
        GpuVertexAttr32 a = {0};
        const float n[3] = { side * p->normals[i * 3u], side * p->normals[i * 3u + 1u], side * p->normals[i * 3u + 2u] };
        transform(cof, n, a.normal);
        if (!normalize(a.normal)) memcpy(a.normal, n, sizeof(n));
        if (p->uvs[0]) memcpy(a.uv, p->uvs[0] + i * 2u, sizeof(a.uv));
        /* Normal maps are not imported, so any tangent that lies in the surface will do. */
        cross(fabsf(a.normal[1]) > 0.92f ? (const float[3]){ 1.0f, 0.0f, 0.0f } : (const float[3]){ 0.0f, 1.0f, 0.0f }, a.normal, a.tangent);
        (void)normalize(a.tangent);
        attr[i] = a;
    }
    for (uint32_t i = 0u; i < p->index_count; ++i) /* a mirror turns the triangles inside out */
        idx[i] = p->indices[side < 0.0f && i % 3u ? i / 3u * 3u + 3u - i % 3u : i];
    return 1;
}

static const char* build_objects(const PalGlbScene* s, uint32_t free_meshes, MeshImport* rec, ImportSource* src) {
    static const PalGlbMaterial standard = { .base_color = { 1.0f, 1.0f, 1.0f, 1.0f }, .emissive_strength = 1.0f,
                                             .metallic = 1.0f, .roughness = 1.0f, .alpha_cutoff = 0.5f };
    MalphasGlbInstance* out = (MalphasGlbInstance*)(uintptr_t)rec->result.instances_ptr;
    for (const PalGlbNode* node = s->nodes; node < s->nodes + s->node_count; ++node) {
        if (!node->in_scene || node->mesh_index < 0) continue;
        const PalGlbMesh* mesh = &s->meshes[node->mesh_index];
        for (uint32_t i = 0u; i < mesh->primitive_count; ++i) {
            const PalGlbPrimitive* prim = &s->primitives[mesh->first_primitive + i];
            uint32_t slot = 0u;
            while (slot < rec->mesh_count && (src[slot].prim != prim || memcmp(src[slot].world, node->world, 48u) != 0)) ++slot;
            if (slot == rec->mesh_count) {
                if (slot == free_meshes) return "The mesh pool is full";
                src[slot] = (ImportSource){ .prim = prim, .world = node->world };
                const int built = build_mesh(&src[slot], &rec->meshes[slot]);
                if (built < 0) return "Out of memory";
                if (built == 0) continue;
                rec->mesh_count++;
            }
            const PalGlbMaterial* m = prim->material_index < 0 ? &standard : &s->materials[prim->material_index];
            *out = (MalphasGlbInstance){ .size = src[slot].size, .mesh = slot, .emissive_strength = m->emissive_strength,
                                         .roughness = m->roughness, .metallic = m->metallic,
                                         .alpha_mode = m->alpha_mode, .alpha_cutoff = m->alpha_cutoff };
            memcpy(out->base_color, m->base_color, sizeof(out->base_color));
            memcpy(out->emissive, m->emissive, sizeof(out->emissive));
            for (unsigned k = 0u; k < 3u; ++k)
                if (!(fabsf(out->position[k] = src[slot].center[k] + node->world[12u + k]) < 1e9f)) return "An object is out of range";
            ++out;
            rec->result.instance_count++;
        }
    }
    return rec->result.instance_count ? NULL : "The file has no visible meshes";
}

static const char* add_import(MalphasVkRenderer* r, const PalGlbScene* s, MeshImport** link, MeshImport* rec) {
    if (!r->imports && r->material_count == MALPHAS_MAX_GPU_MATERIALS) return "The material table is full";
    uint64_t total = 0u;
    for (uint32_t n = 0u; n < s->node_count; ++n)
        if (s->nodes[n].in_scene && s->nodes[n].mesh_index >= 0) total += s->meshes[s->nodes[n].mesh_index].primitive_count;
    if (total > 4096u) return "The file has more than 4096 objects"; /* entity capacity of the Workbench world */
    ImportSource* src = (ImportSource*)calloc((size_t)total + 1u, sizeof(*src));
    rec->meshes = (TempMesh*)calloc((size_t)total + 1u, sizeof(*rec->meshes));
    rec->result.instances_ptr = (uint64_t)(uintptr_t)calloc((size_t)total + 1u, sizeof(MalphasGlbInstance));
    const char* problem = src && rec->meshes && rec->result.instances_ptr
        ? build_objects(s, MAX_MESH_ASSETS - r->mesh_count, rec, src) : "Out of memory";
    free(src);
    if (problem) return problem;
    int maps = 0;
    for (const PalGlbMaterial* m = s->materials; m < s->materials + s->material_count; ++m)
        maps |= m->base_color_texture.data || m->metallic_roughness_texture.data || m->normal_texture.data || m->emissive_texture.data;
    snprintf(rec->result.message, sizeof(rec->result.message), "Imported %u objects%s. A saved scene does not keep their meshes",
             rec->result.instance_count, maps ? " without textures" : "");
    *link = rec;
    if ((r->pack_path[0] ? malphas_vk_renderer_load_pak(r, r->pack_path) : malphas_vk_mesh_pool_init(r, "@builtin")) == 0) return NULL;
    *link = NULL;
    return "The mesh pool could not be rebuilt";
}

int32_t malphas_vk_renderer_import_glb(void* renderer, const char* path, MalphasGlbImport* out) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    memset(out, 0, sizeof(*out));
    size_t size = 0u;
    uint8_t* data = malphas_vk_read_file(path, &size);
    const uint64_t hash = data ? malphas_fnv1a_64(data, size) : 0u;
    MeshImport** link = &r->imports;
    while (*link && (*link)->content_hash != hash) link = &(*link)->next;
    const char* problem = data ? NULL : "The file cannot be read";
    if (data && !*link) { /* the meshes of a known file are in the pool already */
        PalGlbScene scene = {0};
        MeshImport* rec = (MeshImport*)calloc(1u, sizeof(*rec));
        if (!rec) problem = "Out of memory";
        else if (!pal_glb_parse(data, size, &scene, out->message, sizeof(out->message))) problem = out->message;
        else problem = add_import(r, &scene, link, rec);
        if (problem) malphas_vk_imports_free(rec);
        else rec->content_hash = hash;
        pal_glb_free(&scene);
    }
    free(data);
    if (problem && problem != out->message) snprintf(out->message, sizeof(out->message), "%s", problem);
    if (problem) return -1;
    *out = (*link)->result;
    out->material_id = r->material_count;
    return 0;
}
