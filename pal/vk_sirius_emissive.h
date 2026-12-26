#ifndef MALPHAS_VK_SIRIUS_EMISSIVE_H
#define MALPHAS_VK_SIRIUS_EMISSIVE_H

/* Internal emissive triangle alias table and light tile accessors included only by pal/vk_sirius.c. */

/* Builds O(N) Vose Alias Table of world-space emissive triangles (32B EmissiveTri32GPU each). */
void malphas_vk_sirius_rebuild_emissive_table(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    malphas_vk_spec_forget_pool(r); /* Every load and unload of the pool comes through here. */
    struct MalphasVkSirius* s = sirius_ensure(r);
    if (!s) return;

    s->sdf_initialized = 0u; /* The clipmap shows the meshes of the pool. */
    malphas_vk_destroy_bda_buffer(r, &s->buf_emissive_tris);
    s->emissive_tri_count = 0u;

    if (!r->buf_verts.mapped || !r->buf_indices.mapped || !r->buf_materials.mapped ||
        !r->buf_mesh_assets.mapped || !r->pak_insts || r->pak_inst_count == 0u || r->material_count == 0u) {
        return;
    }

    const float*         verts  = (const float*)r->buf_verts.mapped;
    const uint32_t*      idxs   = (const uint32_t*)r->buf_indices.mapped;
    const GpuMaterial32* mats   = (const GpuMaterial32*)r->buf_materials.mapped;
    const GpuMeshAsset*  assets = (const GpuMeshAsset*)r->buf_mesh_assets.mapped;

    uint32_t cap = 1024u;
    uint32_t cnt = 0u;
    EmissiveTri32GPU* tris = (EmissiveTri32GPU*)malloc((size_t)cap * sizeof(EmissiveTri32GPU));
    if (!tris) return;

    double total_power = 0.0;
    for (uint32_t ii = 0u; ii < r->pak_inst_count && cnt < MALPHAS_MAX_EMISSIVE_TRIS; ++ii) {
        const MinstRecord64* rec = &r->pak_insts[ii];
        const uint32_t mid = (rec->mesh_id < r->mesh_count) ? rec->mesh_id : 0u;
        const uint32_t mi  = rec->material_id > 0u ? ((rec->material_id - 1u) % r->material_count) : 0u;
        const GpuMaterial32* mat = &mats[mi];
        const float em_lum = 0.2126f * mat->emissive[0] + 0.7152f * mat->emissive[1] + 0.0722f * mat->emissive[2];
        if (em_lum <= 0.02f) continue;

        const GpuMeshAsset* ma = &assets[mid];
        if (ma->index_count < 3u || ma->vertex_pos_bda < r->buf_verts.bda || ma->index_bda < r->buf_indices.bda) continue;
        const uint32_t vbase = (uint32_t)((ma->vertex_pos_bda - r->buf_verts.bda) / 12ULL);
        const uint32_t ibase = (uint32_t)((ma->index_bda - r->buf_indices.bda) / 4ULL);
        const uint32_t ntris = ma->index_count / 3u;
        const float* w = rec->world;

        for (uint32_t t = 0u; t < ntris && cnt < MALPHAS_MAX_EMISSIVE_TRIS; ++t) {
            const uint32_t i0 = idxs[ibase + t * 3u + 0u];
            const uint32_t i1 = idxs[ibase + t * 3u + 1u];
            const uint32_t i2 = idxs[ibase + t * 3u + 2u];
            const float* lp0 = &verts[(vbase + i0) * 3u];
            const float* lp1 = &verts[(vbase + i1) * 3u];
            const float* lp2 = &verts[(vbase + i2) * 3u];

            float p0[3] = {
                w[0]*lp0[0] + w[1]*lp0[1] + w[2]*lp0[2] + w[3],
                w[4]*lp0[0] + w[5]*lp0[1] + w[6]*lp0[2] + w[7],
                w[8]*lp0[0] + w[9]*lp0[1] + w[10]*lp0[2] + w[11]
            };
            float e1[3] = {
                (w[0]*lp1[0] + w[1]*lp1[1] + w[2]*lp1[2] + w[3]) - p0[0],
                (w[4]*lp1[0] + w[5]*lp1[1] + w[6]*lp1[2] + w[7]) - p0[1],
                (w[8]*lp1[0] + w[9]*lp1[1] + w[10]*lp1[2] + w[11]) - p0[2]
            };
            float e2[3] = {
                (w[0]*lp2[0] + w[1]*lp2[1] + w[2]*lp2[2] + w[3]) - p0[0],
                (w[4]*lp2[0] + w[5]*lp2[1] + w[6]*lp2[2] + w[7]) - p0[1],
                (w[8]*lp2[0] + w[9]*lp2[1] + w[10]*lp2[2] + w[11]) - p0[2]
            };
            float cx = e1[1]*e2[2] - e1[2]*e2[1];
            float cy = e1[2]*e2[0] - e1[0]*e2[2];
            float cz = e1[0]*e2[1] - e1[1]*e2[0];
            float area = 0.5f * sqrtf(cx*cx + cy*cy + cz*cz);
            if (area <= 1e-7f) continue;

            if (cnt >= cap) {
                uint32_t ncap = cap * 2u;
                if (ncap > MALPHAS_MAX_EMISSIVE_TRIS) ncap = MALPHAS_MAX_EMISSIVE_TRIS;
                EmissiveTri32GPU* nptr = (EmissiveTri32GPU*)realloc(tris, (size_t)ncap * sizeof(EmissiveTri32GPU));
                if (!nptr) break;
                tris = nptr;
                cap  = ncap;
            }
            const float power = area * em_lum;
            tris[cnt].inst_idx        = ii;
            tris[cnt].prim_id         = t;
            tris[cnt].mat_idx         = mi;
            tris[cnt].alias_idx       = cnt;
            tris[cnt].prob            = 1.0f;
            tris[cnt].area            = area;
            tris[cnt].power           = power;
            tris[cnt].inv_total_power = 0.0f;
            total_power += (double)power;
            cnt++;
        }
    }

    if (cnt == 0u || total_power <= 1e-12) {
        free(tris);
        return;
    }

    /* Vose Alias Method O(N) table construction */
    double*   scaled = (double*)malloc((size_t)cnt * sizeof(double));
    uint32_t* small  = (uint32_t*)malloc((size_t)cnt * sizeof(uint32_t));
    uint32_t* large  = (uint32_t*)malloc((size_t)cnt * sizeof(uint32_t));
    if (scaled && small && large) {
        uint32_t ns = 0u, nl = 0u;
        const double inv_tot = 1.0 / total_power;
        const double scale_n = (double)cnt * inv_tot;
        for (uint32_t i = 0u; i < cnt; ++i) {
            tris[i].inv_total_power = (float)inv_tot;
            scaled[i] = (double)tris[i].power * scale_n;
            if (scaled[i] < 1.0) small[ns++] = i;
            else                 large[nl++] = i;
        }
        while (ns > 0u && nl > 0u) {
            const uint32_t lo = small[--ns];
            const uint32_t hi = large[--nl];
            tris[lo].prob      = (float)scaled[lo];
            tris[lo].alias_idx = hi;
            scaled[hi] = (scaled[hi] + scaled[lo]) - 1.0;
            if (scaled[hi] < 1.0) small[ns++] = hi;
            else                  large[nl++] = hi;
        }
        while (nl > 0u) { const uint32_t hi = large[--nl]; tris[hi].prob = 1.0f; tris[hi].alias_idx = hi; }
        while (ns > 0u) { const uint32_t lo = small[--ns]; tris[lo].prob = 1.0f; tris[lo].alias_idx = lo; }

        const VkDeviceSize bytes = (VkDeviceSize)cnt * (VkDeviceSize)sizeof(EmissiveTri32GPU);
        const VkFlags host_vis   = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const VkFlags host_rebar = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | host_vis;
        if (malphas_vk_create_bda_buffer_ex(r, bytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                                            host_rebar, host_vis, 1u, &s->buf_emissive_tris) == 0) {
            memcpy(s->buf_emissive_tris.mapped, tris, (size_t)bytes);
            s->emissive_tri_count = cnt;
            if (s->buf_light_tiles.buf == 0) {
                const VkDeviceSize tile_bytes = (VkDeviceSize)MALPHAS_SIRIUS_LIGHT_SAMPLES * (VkDeviceSize)sizeof(SiriusLightSample32GPU);
                const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
                (void)malphas_vk_create_bda_buffer_ex(
                    r, tile_bytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, dev_local, dev_local, 0u, &s->buf_light_tiles
                );
            }
            fprintf(stderr, "SIRIUS VOSE | indexed %u emissive triangles (%.1f KiB VRAM, total_power=%.1f)\n",
                    cnt, (double)bytes / 1024.0, total_power);
        }
    }
    free(scaled);
    free(small);
    free(large);
    free(tris);
}

uint64_t malphas_vk_sirius_emissive_bda(const MalphasVkRenderer* r) {
    return (r && r->sirius && r->sirius->emissive_tri_count > 0u) ? r->sirius->buf_emissive_tris.bda : 0ULL;
}

uint32_t malphas_vk_sirius_emissive_count(const MalphasVkRenderer* r) {
    return (r && r->sirius) ? r->sirius->emissive_tri_count : 0u;
}

uint64_t malphas_vk_sirius_light_tiles_bda(const MalphasVkRenderer* r) {
    return (r && r->sirius && r->sirius->emissive_tri_count > 0u) ? r->sirius->buf_light_tiles.bda : 0ULL;
}

#endif /* MALPHAS_VK_SIRIUS_EMISSIVE_H */
