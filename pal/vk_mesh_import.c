/* Adds the meshes and textures of a .glb to the live pool, and lists the objects that show them. */
#include "vk_mesh_maps.h"

/* Nodes that differ only in their translation share a mesh. */
typedef struct ImportSource {
    const PalGlbPrimitive* prim;
    const float*           world;
    const float*           uvs; /* of the set that the material reads, or NULL */
    float                  center[3];
    float                  size;
} ImportSource;

static float dot(const float a[3], const float b[3]) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }

static void cross(const float a[3], const float b[3], float out[3]) {
    for (unsigned k = 0u; k < 3u; ++k) out[k] = a[(k + 1u) % 3u] * b[(k + 2u) % 3u] - a[(k + 2u) % 3u] * b[(k + 1u) % 3u];
}

static void transform(const float* m, const float v[3], float out[3]) {
    for (unsigned k = 0u; k < 3u; ++k) out[k] = m[k] * v[0] + m[4u + k] * v[1] + m[8u + k] * v[2];
}

static int normalize(float v[3]) {
    const float len = sqrtf(dot(v, v));
    if (!(len > 1e-20f) || !isfinite(len)) return 0;
    for (unsigned k = 0u; k < 3u; ++k) v[k] /= len;
    return 1;
}

/* Turns the tangents along U. A vertex between triangles without a direction in common keeps the one it has. */
static int align_tangents(const TempMesh* mesh) {
    float* sums = (float*)calloc((size_t)mesh->vcount * 6u, sizeof(float)); /* dP/dU and dP/dV */
    if (!sums) return 0;
    for (const uint32_t* i = mesh->idx; i < mesh->idx + mesh->icount; i += 3) {
        const float *p0 = mesh->pos + i[0] * (size_t)3u, *p1 = mesh->pos + i[1] * (size_t)3u, *p2 = mesh->pos + i[2] * (size_t)3u;
        const float *uv0 = mesh->attr[i[0]].uv, *uv1 = mesh->attr[i[1]].uv, *uv2 = mesh->attr[i[2]].uv;
        const float u1 = uv1[0] - uv0[0], v1 = uv1[1] - uv0[1], u2 = uv2[0] - uv0[0], v2 = uv2[1] - uv0[1];
        const float det = u1 * v2 - u2 * v1;
        if (!(fabsf(det) > 1e-12f)) continue;
        for (unsigned k = 0u; k < 3u; ++k) {
            const float e1 = p1[k] - p0[k], e2 = p2[k] - p0[k];
            for (unsigned c = 0u; c < 3u; ++c) {
                sums[i[c] * (size_t)6u + k]      += (e1 * v2 - e2 * v1) / det;
                sums[i[c] * (size_t)6u + 3u + k] += (e2 * u1 - e1 * u2) / det;
            }
        }
    }
    for (size_t i = 0u; i < mesh->vcount; ++i) {
        GpuVertexAttr32* a = &mesh->attr[i];
        const float* along = sums + i * 6u;
        const float  lift  = dot(along, a->normal);
        float t[3], b[3];
        for (unsigned k = 0u; k < 3u; ++k) t[k] = along[k] - a->normal[k] * lift;
        if (!normalize(t)) continue;
        cross(a->normal, t, b);
        /* V points down and the green of a normal map up, so its bitangent is -dP/dV. Half the length mirrors it. */
        const float length = dot(b, along + 3) > 0.0f ? 0.5f : 1.0f;
        for (unsigned k = 0u; k < 3u; ++k) a->tangent[k] = t[k] * length;
    }
    free(sums);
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
        if (src->uvs) memcpy(a.uv, src->uvs + i * 2u, sizeof(a.uv));
        if (p->tangents) transform(m, p->tangents + i * 4u, a.tangent);
        const int authored = normalize(a.tangent);
        /* Without UVs no map shows, and any tangent that lies in the surface will do. */
        if (!authored) cross(fabsf(a.normal[1]) > 0.92f ? (const float[3]){ 1.0f, 0.0f, 0.0f } : (const float[3]){ 0.0f, 1.0f, 0.0f }, a.normal, a.tangent);
        if (!authored) (void)normalize(a.tangent);
        for (unsigned k = 0u; authored && p->tangents[i * 4u + 3u] * side < 0.0f && k < 3u; ++k) a.tangent[k] *= 0.5f;
        attr[i] = a;
    }
    for (uint32_t i = 0u; i < p->index_count; ++i) /* a mirror turns the triangles inside out */
        idx[i] = p->indices[side < 0.0f && i % 3u ? i / 3u * 3u + 3u - i % 3u : i];
    if (src->uvs && !p->tangents && !align_tangents(out)) { free(attr); return -1; }
    return 1;
}

/* Cuts a name at 63 bytes, at the end of a code point. */
static uint32_t copy_name(char* out, const char* name) {
    size_t n = name ? strlen(name) : 0u;
    if (n > 63u) for (n = 63u; ((uint8_t)name[n] & 0xC0u) == 0x80u; ) --n;
    for (size_t i = 0u; i < n; ++i) out[i] = (uint8_t)name[i] < 32u || name[i] == 127 ? '_' : name[i];
    return (uint32_t)n;
}

static const char* build_objects(const PalGlbScene* s, uint32_t free_meshes, uint64_t free_bytes, MeshImport* rec, ImportSource* src, ImportMaps* maps) {
    static const PalGlbMaterial standard = { .base_color = { 1.0f, 1.0f, 1.0f, 1.0f }, .emissive_strength = 1.0f,
                                             .metallic = 1.0f, .roughness = 1.0f, .alpha_cutoff = 0.5f };
    MalphasGlbInstance* out = (MalphasGlbInstance*)(uintptr_t)rec->result.instances_ptr;
    char* const names = (char*)(uintptr_t)rec->result.names_ptr;
    uint32_t names_size = 0u;
    for (const PalGlbNode* node = s->nodes; node < s->nodes + s->node_count; ++node) {
        if (!node->in_scene || node->mesh_index < 0) continue;
        const uint32_t name_length = copy_name(names + names_size, node->name);
        const PalGlbMesh* mesh = &s->meshes[node->mesh_index];
        for (uint32_t i = 0u; i < mesh->primitive_count; ++i) {
            const PalGlbPrimitive* prim = &s->primitives[mesh->first_primitive + i];
            const PalGlbMaterial* m = prim->material_index < 0 ? &standard : &s->materials[prim->material_index];
            uint32_t slot = 0u;
            while (slot < rec->mesh_count && (src[slot].prim != prim || memcmp(src[slot].world, node->world, 48u) != 0)) ++slot;
            if (slot == rec->mesh_count) {
                if (slot == free_meshes) return "The mesh pool is full";
                const uint64_t bytes = (uint64_t)prim->vertex_count * (12u + sizeof(GpuVertexAttr32)) + (uint64_t)prim->index_count * 4u;
                if (bytes > free_bytes - rec->bytes) return IMPORT_OVER_BUDGET;
                src[slot] = (ImportSource){ .prim = prim, .world = node->world, .uvs = prim->uvs[material_uv_set(m)] };
                const int built = build_mesh(&src[slot], &rec->meshes[slot]);
                if (built < 0) return "Out of memory";
                if (built == 0) continue;
                rec->mesh_count++;
                rec->bytes += bytes;
            }
            *out = (MalphasGlbInstance){ .size = src[slot].size, .mesh = slot, .material = find_material(maps, rec, m, prim),
                                         .emissive_strength = m->emissive_strength, .roughness = m->roughness, .metallic = m->metallic,
                                         .alpha_mode = m->alpha_mode, .alpha_cutoff = m->alpha_cutoff,
                                         .name_offset = names_size, .name_length = name_length };
            memcpy(out->base_color, m->base_color, sizeof(out->base_color));
            memcpy(out->emissive, m->emissive, sizeof(out->emissive));
            for (unsigned k = 0u; k < 3u; ++k)
                if (!(fabsf(out->position[k] = src[slot].center[k] + node->world[12u + k]) < 1e9f)) return "An object is out of range";
            ++out;
            rec->result.instance_count++;
        }
        names_size += name_length;
    }
    return rec->result.instance_count ? NULL : "The file has no visible meshes";
}

static void describe(const ImportMaps* maps, MeshImport* rec) {
    char* const  text = rec->result.message;
    const size_t cap  = sizeof(rec->result.message);
    int at = snprintf(text, cap, "Imported %u objects", rec->result.instance_count);
    if (maps->count > 0u) at += snprintf(text + at, cap - (size_t)at, ", %u textures", rec->texture_count);
    if (maps->skipped > 0u) snprintf(text + at, cap - (size_t)at, " (%u skipped: %s)", maps->skipped, maps->reason);
}

/* The core builds colliders from these. */
static void publish_meshes(MeshImport* rec) {
    MalphasGlbMesh* out = (MalphasGlbMesh*)(uintptr_t)rec->result.meshes_ptr;
    for (const TempMesh* m = rec->meshes; m < rec->meshes + rec->mesh_count; ++m) {
        *out++ = (MalphasGlbMesh){ (uint64_t)(uintptr_t)m->pos, (uint64_t)(uintptr_t)m->idx, m->vcount, m->icount };
    }
    rec->result.mesh_count = rec->mesh_count;
}

/* A version that is about to leave does not count. */
static uint64_t import_bytes(const MeshImport* it) {
    uint64_t bytes = 0u;
    for (; it; it = it->next) bytes += it->bytes - (it->replaces ? it->replaces->bytes : 0u);
    return bytes;
}

/* Stages the file. Its ids hold if the next rebuild succeeds. */
static const char* add_import(MalphasVkRenderer* r, const PalGlbScene* s, MeshImport** link, MeshImport* rec) {
    uint64_t total = 0u;
    for (uint32_t n = 0u; n < s->node_count; ++n)
        if (s->nodes[n].in_scene && s->nodes[n].mesh_index >= 0) total += s->meshes[s->nodes[n].mesh_index].primitive_count;
    if (total > 65535u) return "The file has more than 65535 objects"; /* entities that fit in the Workbench world */
    ImportSource* src  = (ImportSource*)calloc((size_t)total + 1u, sizeof(*src));
    ImportMaps*   maps = (ImportMaps*)calloc(1u, sizeof(*maps));
    ImportMap*    list = (ImportMap*)calloc((size_t)total * 4u + 1u, sizeof(*list)); /* a material has up to four */
    rec->meshes    = (TempMesh*)calloc((size_t)total + 1u, sizeof(*rec->meshes));
    rec->materials = (ImportMaterial*)calloc((size_t)total + 1u, sizeof(*rec->materials));
    MalphasGlbInstance* const objects = (MalphasGlbInstance*)calloc((size_t)total + 1u, sizeof(*objects) + 63u); /* names last */
    rec->result.instances_ptr = (uint64_t)(uintptr_t)objects;
    rec->result.names_ptr = (uint64_t)(uintptr_t)(objects + total + 1u);
    rec->result.meshes_ptr = (uint64_t)(uintptr_t)calloc((size_t)total + 1u, sizeof(MalphasGlbMesh));
    const char* problem = "Out of memory";
    if (src && maps && list && rec->meshes && rec->materials && rec->result.instances_ptr && rec->result.meshes_ptr) {
        maps->list = list;
        static const MeshImport none = {0};
        const MeshImport* const old = rec->replaces ? rec->replaces : &none;
        uint32_t meshes = r->mesh_count - old->mesh_count, mats = r->material_count - old->material_count;
        for (const MeshImport* it = r->staged; it; it = it->next) {
            meshes += it->mesh_count - (it->replaces ? it->replaces->mesh_count : 0u);
            mats   += it->material_count - (it->replaces ? it->replaces->material_count : 0u);
        }
        const uint64_t free_bytes = MAX_IMPORT_BYTES - import_bytes(r->imports) - import_bytes(r->staged) + old->bytes;
        rec->result.first_mesh_id     = rec->replaces ? old->result.first_mesh_id : meshes;
        rec->result.first_material_id = rec->replaces ? old->result.first_material_id : mats + 1u;
        problem = build_objects(s, meshes < FIRST_POSED_MESH ? FIRST_POSED_MESH - meshes : 0u, free_bytes, rec, src, maps);
        if (!problem && mats + rec->material_count > MALPHAS_MAX_GPU_MATERIALS) problem = "The material table is full";
        if (!problem) problem = upload_maps(r, maps, rec, free_bytes);
        if (!problem) describe(maps, rec);
    }
    free(src);
    free(list);
    free(maps);
    if (problem) return problem;
    publish_meshes(rec);
    *link = rec;
    return NULL;
}

static void put_in_place(MalphasVkRenderer* r, MeshImport* out, MeshImport* in) {
    MeshImport** link = &r->imports;
    while (*link != out) link = &(*link)->next;
    in->next  = out->next;
    out->next = NULL;
    *link     = in;
}

/* Rebuilds the pool with the staged imports and frees those they replace. After a failure the staged ones are gone and
 * the pool is as it was. */
static int32_t commit_imports(MalphasVkRenderer* r) {
    MeshImport*  added = NULL;
    MeshImport** link  = &added;
    if (!r->staged) return 0;
    for (MeshImport *it = r->staged, *next; it; it = next) {
        next = it->next;
        if (it->replaces) put_in_place(r, it->replaces, it);
        else { it->next = NULL; *link = it; link = &it->next; }
    }
    r->staged = NULL;
    for (link = &r->imports; *link; ) link = &(*link)->next;
    *link = added;
    const int32_t rc = r->pack_path[0] ? malphas_vk_renderer_load_pak(r, r->pack_path) : malphas_vk_mesh_pool_init(r, "@builtin");
    if (rc != 0) { *link = NULL; malphas_vk_imports_free(r, added); }
    for (MeshImport *it = r->imports, *next; it; it = next) {
        MeshImport* const old = it->replaces;
        next = it->next;
        if (old && rc != 0) put_in_place(r, it, old);
        it->replaces = NULL;
        if (old) malphas_vk_imports_free(r, rc != 0 ? it : old); /* a rebuild that succeeded has waited for the GPU */
    }
    return rc != 0 ? -1 : 0;
}

/* The live import that a mesh of the pool belongs to, or NULL. */
static MeshImport* import_of(const MalphasVkRenderer* r, uint32_t mesh_id) {
    MeshImport* it = r->imports;
    while (it && mesh_id - it->result.first_mesh_id >= it->mesh_count) it = it->next;
    return it;
}

static MeshImport** find_import(MeshImport** link, uint64_t hash) {
    while (*link && (*link)->content_hash != hash) link = &(*link)->next;
    return link;
}

int32_t malphas_vk_renderer_import_glb(void* renderer, const char* path, uint32_t mesh_id, void* out_import_136b) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    MalphasGlbImport* out = (MalphasGlbImport*)out_import_136b;
    memset(out, 0, sizeof(*out));
    if (!path) {
        if (commit_imports(r) != 0) return -1;
        const MeshImport* it = import_of(r, mesh_id);
        if (!it || it->result.first_material_id == 0u) return -1;
        *out = it->result;
        return 0;
    }
    size_t size = 0u;
    uint8_t* data = malphas_vk_read_file(path, &size);
    const uint64_t hash = data ? malphas_fnv1a_64(data, size) : 0u;
    MeshImport** link = find_import(&r->imports, hash);
    if (!*link) link = find_import(&r->staged, hash);
    const char* problem = data ? NULL : "The file cannot be read";
    if (data && !*link) { /* a known file is in the pool or staged already */
        PalGlbScene scene = {0};
        MeshImport* rec = (MeshImport*)calloc(1u, sizeof(*rec));
        if (rec) rec->replaces = import_of(r, mesh_id);
        if (!rec) problem = "Out of memory";
        else if (!pal_glb_parse(data, size, &scene, out->message, sizeof(out->message))) problem = out->message;
        else problem = add_import(r, &scene, link, rec);
        if (problem) malphas_vk_imports_free(r, rec);
        else rec->content_hash = hash;
        pal_glb_free(&scene);
    }
    free(data);
    const MeshImport* it = problem ? NULL : *link;
    if (it && mesh_id == 0u && commit_imports(r) != 0) problem = "The mesh pool could not be rebuilt";
    else if (it && it->result.first_mesh_id == MAX_MESH_ASSETS) problem = "The mesh pool is full";
    else if (it && it->result.first_material_id == 0u) problem = "The material table is full";
    if (problem && problem != out->message) snprintf(out->message, sizeof(out->message), "%s", problem);
    if (problem) {
        fprintf(stderr, "error: cannot import '%s': %s\n", path, out->message);
        return -1;
    }
    *out = it->result;
    return 0;
}
