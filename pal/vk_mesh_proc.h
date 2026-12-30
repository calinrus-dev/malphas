#ifndef MALPHAS_VK_MESH_PROC_H
#define MALPHAS_VK_MESH_PROC_H

/* Internal TempMesh upload copies, procedural fallback geometry and import lists, included only by pal/vk_mesh.c. */

static void mesh_copy_stream(void* pool, uint32_t offset, const void* src, uint32_t count, size_t stride) {
    memcpy((uint8_t*)pool + offset * stride, src, count * stride);
}

typedef struct PoolCopy { const TempMesh* meshes; void* verts; void* attrs; void* indices; } PoolCopy;

static void pool_copy_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    const PoolCopy* c = (const PoolCopy*)ctx;
    (void)worker;
    for (const TempMesh* m = c->meshes + begin; m < c->meshes + end; ++m) {
        mesh_copy_stream(c->verts, m->v_offset, m->pos, m->vcount, 12u);
        mesh_copy_stream(c->attrs, m->v_offset, m->attr, m->vcount, sizeof(GpuVertexAttr32));
        mesh_copy_stream(c->indices, m->i_offset, m->idx, m->icount, sizeof(uint32_t));
    }
}

static void free_temp_meshes(TempMesh* arr, uint32_t count) {
    for (uint32_t i = 0u; i < count; ++i) {
        free(arr[i].pos);
        free(arr[i].attr);
        free(arr[i].idx);
    }
}

/* No frame in flight may use the textures. */
void malphas_vk_imports_free(MalphasVkRenderer* r, MeshImport* first) {
    for (MeshImport* next; first; first = next) {
        next = first->next;
        for (uint32_t i = 0u; i < first->mesh_count; ++i) free(first->meshes[i].attr);
        for (uint32_t i = 0u; i < first->texture_count; ++i) malphas_vk_tex_release(r, &first->textures[i]);
        free(first->meshes);
        free(first->materials);
        free(first->textures);
        free((void*)(uintptr_t)first->result.instances_ptr);
        free((void*)(uintptr_t)first->result.meshes_ptr);
        free(first);
    }
}

/* Imported meshes take the slots after the pool's own. Those that no longer fit after a larger pack show mesh 0. */
static uint32_t append_imports(const MalphasVkRenderer* r, TempMesh* meshes, uint32_t count) {
    for (MeshImport* it = r->imports; it && count + it->mesh_count <= FIRST_POSED_MESH; it = it->next) {
        memcpy(meshes + count, it->meshes, it->mesh_count * sizeof(*meshes));
        count += it->mesh_count;
    }
    return count;
}

/* The materials of the imports follow those of the pack. The factors are in the entities, so these are neutral. */
static uint32_t append_import_materials(
    const MalphasVkRenderer* r, uint32_t count, GpuMaterial32* mats, GpuMaterialTexInfo16* maps, uint32_t* emission
) {
    for (MeshImport* it = r->imports; it && count + it->material_count <= MALPHAS_MAX_GPU_MATERIALS; it = it->next) {
        for (uint32_t i = 0u; i < it->material_count; ++i, ++count) {
            mats[count]     = (GpuMaterial32){ { 1.0f, 1.0f, 1.0f }, 1.0f, { 0.0f, 0.0f, 0.0f }, 0.0f };
            maps[count]     = it->materials[i].maps;
            emission[count] = it->materials[i].emission_slot;
        }
    }
    return count;
}

/* The ids change only once the pool that they lead to is live. Imports that append_imports left out get MAX_MESH_ASSETS,
 * which is past every row. Those that append_import_materials left out get material 0, which is none. */
static void number_imports(const MalphasVkRenderer* r, uint32_t meshes, uint32_t mats) {
    MeshImport* it = r->imports;
    for (; it && meshes + it->mesh_count <= FIRST_POSED_MESH; it = it->next) {
        it->result.first_mesh_id = meshes;
        meshes += it->mesh_count;
    }
    for (; it; it = it->next) it->result.first_mesh_id = MAX_MESH_ASSETS;
    for (it = r->imports; it && mats + it->material_count <= MALPHAS_MAX_GPU_MATERIALS; it = it->next) {
        it->result.first_material_id = mats + 1u;
        mats += it->material_count;
    }
    for (; it; it = it->next) it->result.first_material_id = 0u;
}

static void fill_unit_bounds(GpuMeshBounds32* b, const float* pos, uint32_t vcount) {
    b->min_p[0] = b->min_p[1] = b->min_p[2] =  1e30f;
    b->max_p[0] = b->max_p[1] = b->max_p[2] = -1e30f;
    b->proxy_flags = 0u; b->open_faces = 0u;
    for (uint32_t i = 0u; i < vcount; ++i) {
        for (int k = 0; k < 3; ++k) {
            float v = pos[i * 3u + (uint32_t)k];
            if (v < b->min_p[k]) b->min_p[k] = v;
            if (v > b->max_p[k]) b->max_p[k] = v;
        }
    }
}

static int32_t build_proc_cube(TempMesh* m) {
    static const float fn[6][3] = {
        { 0, 0, 1 }, { 0, 0,-1 }, { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0,-1, 0 }
    };
    static const float fu[6][3] = {
        { 1, 0, 0 }, {-1, 0, 0 }, { 0, 0,-1 }, {  0, 0, 1 }, { 1, 0, 0 }, { 1, 0, 0 }
    };
    static const float fv[6][3] = {
        { 0, 1, 0 }, { 0, 1, 0 }, { 0, 1, 0 }, {  0, 1, 0 }, { 0, 0,-1 }, { 0, 0, 1 }
    };
    static const float c[4][2] = { { -0.5f, -0.5f }, { 0.5f, -0.5f }, { 0.5f, 0.5f }, { -0.5f, 0.5f } };

    m->vcount = 24u;
    m->icount = 36u;
    m->meshlet_count = 1u;
    m->pos  = (float*)malloc(24u * 3u * sizeof(float));
    m->attr = (GpuVertexAttr32*)malloc(24u * sizeof(GpuVertexAttr32));
    m->idx  = (uint32_t*)malloc(36u * sizeof(uint32_t));
    if (!m->pos || !m->attr || !m->idx) return -1;

    for (uint32_t f = 0u; f < 6u; ++f) {
        const uint32_t vb = f * 4u;
        for (uint32_t k = 0u; k < 4u; ++k) {
            const uint32_t vi = vb + k;
            for (int a = 0; a < 3; ++a) {
                m->pos[vi * 3u + (uint32_t)a] = fn[f][a] * 0.5f + fu[f][a] * c[k][0] + fv[f][a] * c[k][1];
                m->attr[vi].normal[a]  = fn[f][a];
                m->attr[vi].tangent[a] = fu[f][a] * 0.5f; /* Half length: V runs along +cross(N, T). */
            }
            m->attr[vi].uv[0] = c[k][0] + 0.5f;
            m->attr[vi].uv[1] = c[k][1] + 0.5f;
        }
        const uint32_t ib = f * 6u;
        m->idx[ib + 0u] = vb + 0u; m->idx[ib + 1u] = vb + 1u; m->idx[ib + 2u] = vb + 2u;
        m->idx[ib + 3u] = vb + 0u; m->idx[ib + 4u] = vb + 2u; m->idx[ib + 5u] = vb + 3u;
    }
    fill_unit_bounds(&m->bounds, m->pos, m->vcount);
    return 0;
}

static int32_t build_proc_sphere(TempMesh* m, uint32_t slices, uint32_t stacks) {
    const uint32_t stride = slices + 1u;
    m->vcount = (stacks + 1u) * stride;
    m->icount = stacks * slices * 6u;
    m->meshlet_count = (m->icount / 3u + 123u) / 124u;
    m->pos  = (float*)malloc((size_t)m->vcount * 3u * sizeof(float));
    m->attr = (GpuVertexAttr32*)malloc((size_t)m->vcount * sizeof(GpuVertexAttr32));
    m->idx  = (uint32_t*)malloc((size_t)m->icount * sizeof(uint32_t));
    if (!m->pos || !m->attr || !m->idx) return -1;

    for (uint32_t iy = 0u; iy <= stacks; ++iy) {
        const float v = (float)iy / (float)stacks;
        const float phi = v * MALPHAS_PI_F;
        const float sp = sinf(phi), cp = cosf(phi);
        for (uint32_t ix = 0u; ix <= slices; ++ix) {
            const float u = (float)ix / (float)slices;
            const float th = u * 2.0f * MALPHAS_PI_F;
            const float st = sinf(th), ct = cosf(th);
            const uint32_t vi = iy * stride + ix;
            const float nx = sp * ct, ny = cp, nz = sp * st;
            m->pos[vi * 3u + 0u] = nx * 0.5f;
            m->pos[vi * 3u + 1u] = ny * 0.5f;
            m->pos[vi * 3u + 2u] = nz * 0.5f;
            m->attr[vi].normal[0] = nx; m->attr[vi].normal[1] = ny; m->attr[vi].normal[2] = nz;
            m->attr[vi].uv[0] = u; m->attr[vi].uv[1] = v;
            m->attr[vi].tangent[0] = -st * 0.5f; m->attr[vi].tangent[1] = 0.0f; m->attr[vi].tangent[2] = ct * 0.5f;
        }
    }
    uint32_t io = 0u;
    for (uint32_t iy = 0u; iy < stacks; ++iy) {
        for (uint32_t ix = 0u; ix < slices; ++ix) {
            const uint32_t v0 = iy * stride + ix;
            const uint32_t v1 = v0 + 1u;
            const uint32_t v2 = v0 + stride + 1u;
            const uint32_t v3 = v0 + stride;
            m->idx[io++] = v0; m->idx[io++] = v1; m->idx[io++] = v2;
            m->idx[io++] = v0; m->idx[io++] = v2; m->idx[io++] = v3;
        }
    }
    fill_unit_bounds(&m->bounds, m->pos, m->vcount);
    m->bounds.proxy_flags = MALPHAS_MESH_SPHERE_PROXY;
    return 0;
}

static int32_t build_proc_torus(TempMesh* m, uint32_t maj_s, uint32_t min_s) {
    const uint32_t stride = min_s + 1u;
    const float R = 0.34f, r = 0.14f;
    m->vcount = (maj_s + 1u) * stride;
    m->icount = maj_s * min_s * 6u;
    m->meshlet_count = (m->icount / 3u + 123u) / 124u;
    m->pos  = (float*)malloc((size_t)m->vcount * 3u * sizeof(float));
    m->attr = (GpuVertexAttr32*)malloc((size_t)m->vcount * sizeof(GpuVertexAttr32));
    m->idx  = (uint32_t*)malloc((size_t)m->icount * sizeof(uint32_t));
    if (!m->pos || !m->attr || !m->idx) return -1;

    for (uint32_t i = 0u; i <= maj_s; ++i) {
        const float u = (float)i / (float)maj_s;
        const float a = u * 2.0f * MALPHAS_PI_F;
        const float ca = cosf(a), sa = sinf(a);
        for (uint32_t j = 0u; j <= min_s; ++j) {
            const float v = (float)j / (float)min_s;
            const float b = v * 2.0f * MALPHAS_PI_F;
            const float cb = cosf(b), sb = sinf(b);
            const float rr = R + r * cb;
            const uint32_t vi = i * stride + j;
            m->pos[vi * 3u + 0u] = rr * ca;
            m->pos[vi * 3u + 1u] = rr * sa;
            m->pos[vi * 3u + 2u] = r * sb;
            m->attr[vi].normal[0] = cb * ca; m->attr[vi].normal[1] = cb * sa; m->attr[vi].normal[2] = sb;
            m->attr[vi].uv[0] = u; m->attr[vi].uv[1] = v;
            m->attr[vi].tangent[0] = -sa * 0.5f; m->attr[vi].tangent[1] = ca * 0.5f; m->attr[vi].tangent[2] = 0.0f;
        }
    }
    uint32_t io = 0u;
    for (uint32_t i = 0u; i < maj_s; ++i) {
        for (uint32_t j = 0u; j < min_s; ++j) {
            const uint32_t v0 = i * stride + j;
            const uint32_t v1 = v0 + 1u;
            const uint32_t v2 = v0 + stride + 1u;
            const uint32_t v3 = v0 + stride;
            m->idx[io++] = v0; m->idx[io++] = v2; m->idx[io++] = v1;
            m->idx[io++] = v0; m->idx[io++] = v3; m->idx[io++] = v2;
        }
    }
    fill_unit_bounds(&m->bounds, m->pos, m->vcount);
    return 0;
}

#endif /* MALPHAS_VK_MESH_PROC_H */
