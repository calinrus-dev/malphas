#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_sirius.h"

#if !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef VK_FORMAT_R16G16B16A16_SFLOAT
  #define VK_FORMAT_R16G16B16A16_SFLOAT 97
#endif

struct MalphasVkSirius {
    VkPipelineLayout sdf_layout;
    VkPipelineLayout restir_layout;
    VkPipelineLayout denoise_layout;
    VkPipeline       sdf_pipe;
    VkPipeline       light_tiles_pipe;
    VkPipeline       restir_pipe_on;
    VkPipeline       restir_pipe_off;
    VkPipeline       temporal_pipe;
    VkPipeline       spatial_pipe;
    VkPipeline       denoise_pipe;

    BdaBuffer        buf_sdf_clipmap;
    uint32_t         sdf_initialized;
    uint32_t         sdf_slice_cursor;
    float            origin[3];

    BdaBuffer        buf_emissive_tris;
    uint32_t         emissive_tri_count;
    BdaBuffer        buf_light_tiles;

    BdaBuffer        buf_reservoirs[2];
    BdaBuffer        buf_moments[2];
    VkImage          gi_img[2];
    MalphasVramAlloc gi_alloc[2];
    VkImageView      gi_view[2];
    uint32_t         gi_storage_slot[2];
    uint32_t         gi_sampled_slot;
    uint32_t         gi_initialized;
    uint32_t         half_w;
    uint32_t         half_h;
};

static struct MalphasVkSirius* sirius_ensure(MalphasVkRenderer* r) {
    if (!r) return NULL;
    if (!r->sirius) {
        r->sirius = (struct MalphasVkSirius*)calloc(1u, sizeof(struct MalphasVkSirius));
        if (r->sirius) {
            r->sirius->gi_storage_slot[0] = MALPHAS_BINDLESS_INVALID_SLOT;
            r->sirius->gi_storage_slot[1] = MALPHAS_BINDLESS_INVALID_SLOT;
            r->sirius->gi_sampled_slot    = MALPHAS_BINDLESS_INVALID_SLOT;
        }
    }
    return r->sirius;
}

/* Builds O(N) Vose Alias Table of world-space emissive triangles (32B EmissiveTri32GPU each). */
void malphas_vk_sirius_rebuild_emissive_table(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    struct MalphasVkSirius* s = sirius_ensure(r);
    if (!s) return;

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

void malphas_vk_sirius_destroy_screen(MalphasVkRenderer* r) {
    if (!r || !r->sirius || !r->device) return;
    struct MalphasVkSirius* s = r->sirius;
    for (uint32_t k = 0u; k < 2u; ++k) {
        if (s->gi_storage_slot[k] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_storage_image(r, s->gi_storage_slot[k]);
            s->gi_storage_slot[k] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (s->gi_view[k]) { r->destroy_image_view(r->device, s->gi_view[k], NULL); s->gi_view[k] = 0; }
        if (s->gi_img[k])  { r->destroy_image(r->device, s->gi_img[k], NULL); s->gi_img[k] = 0; }
        if (s->gi_alloc[k].size > 0ULL) {
            malphas_vram_free(&r->vram, &s->gi_alloc[k]);
            memset(&s->gi_alloc[k], 0, sizeof(s->gi_alloc[k]));
        }
        malphas_vk_destroy_bda_buffer(r, &s->buf_reservoirs[k]);
        malphas_vk_destroy_bda_buffer(r, &s->buf_moments[k]);
    }
    if (s->gi_sampled_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, s->gi_sampled_slot);
        s->gi_sampled_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    s->gi_initialized = 0u;
    s->half_w = 0u;
    s->half_h = 0u;
}

int32_t malphas_vk_sirius_resize(MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) {
    if (!r || !r->device || fb_w == 0u || fb_h == 0u) return -1;
    struct MalphasVkSirius* s = sirius_ensure(r);
    if (!s) return -2;

    malphas_vk_sirius_destroy_screen(r);

    const uint32_t hw = (fb_w + 1u) >> 1u;
    const uint32_t hh = (fb_h + 1u) >> 1u;
    const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkDeviceSize res_bytes = (VkDeviceSize)hw * (VkDeviceSize)hh * 32ULL;
    const VkDeviceSize mom_bytes = (VkDeviceSize)hw * (VkDeviceSize)hh * 8ULL;

    for (uint32_t k = 0u; k < 2u; ++k) {
        if (malphas_vk_create_bda_buffer_ex(r, res_bytes, ssbo_clr, dev_local, dev_local, 0u, &s->buf_reservoirs[k]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, mom_bytes, ssbo_clr, dev_local, dev_local, 0u, &s->buf_moments[k]) != 0) {
            malphas_vk_sirius_destroy_screen(r);
            return -3;
        }
        const VkFlags img_usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
        if (malphas_vk_create_image_2d(
                r, hw, hh, VK_FORMAT_R16G16B16A16_SFLOAT, img_usage, VK_IMAGE_ASPECT_COLOR_BIT,
                &s->gi_img[k], &s->gi_alloc[k], &s->gi_view[k]) != 0) {
            malphas_vk_sirius_destroy_screen(r);
            return -4;
        }
        s->gi_storage_slot[k] = malphas_vk_bindless_register_storage_image(r, s->gi_view[k]);
        if (s->gi_storage_slot[k] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_sirius_destroy_screen(r);
            return -5;
        }
    }

    s->gi_sampled_slot = malphas_vk_bindless_register_texture(r, s->gi_view[0], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (s->gi_sampled_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_sirius_destroy_screen(r);
        return -5;
    }
    s->half_w = hw;
    s->half_h = hh;
    s->gi_initialized = 0u;
    return 0;
}

int32_t malphas_vk_sirius_create_pipelines(MalphasVkRenderer* r, const MalphasVkCaps* caps, const char* shader_dir) {
    if (!r || !r->device || !shader_dir) return -1;
    struct MalphasVkSirius* s = sirius_ensure(r);
    if (!s) return -2;

    if ((r->rt_enabled == 0u || getenv("MALPHAS_FORCE_SDF_CLIPMAP") != NULL) && s->buf_sdf_clipmap.buf == 0) {
        const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        (void)malphas_vk_create_bda_buffer_ex(
            r, MALPHAS_SDF_CLIPMAP_BYTES, ssbo_clr, dev_local, dev_local, 0u, &s->buf_sdf_clipmap
        );
        s->sdf_initialized  = 0u;
        s->sdf_slice_cursor = 0u;
    }

    VkPushConstantRange pcr64  = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 64u };
    VkPushConstantRange pcr128 = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u };

    VkPipelineLayoutCreateInfo pl_sdf;
    memset(&pl_sdf, 0, sizeof(pl_sdf));
    pl_sdf.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_sdf.pushConstantRangeCount = 1u;
    pl_sdf.pPushConstantRanges    = &pcr64;

    VkPipelineLayoutCreateInfo pl_res;
    memset(&pl_res, 0, sizeof(pl_res));
    pl_res.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_res.setLayoutCount         = 1u;
    pl_res.pSetLayouts            = &r->desc_layout;
    pl_res.pushConstantRangeCount = 1u;
    pl_res.pPushConstantRanges    = &pcr128;

    VkPipelineLayoutCreateInfo pl_den = pl_res;
    pl_den.pPushConstantRanges = &pcr64;

    if (r->create_pipe_layout(r->device, &pl_sdf, NULL, &s->sdf_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_res, NULL, &s->restir_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_den, NULL, &s->denoise_layout) != VK_SUCCESS) {
        return -3;
    }

    VkShaderModule sdf_cs = malphas_vk_load_spv_module(r, shader_dir, "sdf_clipmap.comp.spv");
    VkShaderModule ltl_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_light_tiles.comp.spv");
    VkShaderModule rst_cs = r->rt_enabled ? malphas_vk_load_spv_module(r, shader_dir, "sirius_restir_rt.comp.spv") : 0;
    if (!rst_cs) rst_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_restir.comp.spv");
    VkShaderModule tmp_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_temporal.comp.spv");
    VkShaderModule spa_cs = r->rt_enabled ? malphas_vk_load_spv_module(r, shader_dir, "sirius_spatial_rt.comp.spv") : 0;
    if (!spa_cs) spa_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_spatial.comp.spv");
    VkShaderModule den_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_denoise.comp.spv");

    const VkSpecializationMapEntry spec_entries[2] = {
        { 0u, 0u, sizeof(uint32_t) },
        { 1u, sizeof(uint32_t), sizeof(uint32_t) },
    };
    const uint32_t spec_on[2]  = { caps ? caps->hw_ray_query : 0u, 1u };
    const uint32_t spec_off[2] = { caps ? caps->hw_ray_query : 0u, 0u };
    VkSpecializationInfo si_on  = { 2u, 0u, spec_entries, sizeof(spec_on),  spec_on };
    VkSpecializationInfo si_off = { 2u, 0u, spec_entries, sizeof(spec_off), spec_off };

    VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType       = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    cpci.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    cpci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    cpci.stage.pName = "main";

    int32_t pipe_err = 0;
    if (sdf_cs) {
        cpci.stage.module = sdf_cs; cpci.layout = s->sdf_layout; cpci.stage.pSpecializationInfo = NULL;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->sdf_pipe) != VK_SUCCESS) {
            s->sdf_pipe = 0;
        }
    }
    if (ltl_cs) {
        cpci.stage.module = ltl_cs; cpci.layout = s->denoise_layout; cpci.stage.pSpecializationInfo = NULL;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->light_tiles_pipe) != VK_SUCCESS) {
            s->light_tiles_pipe = 0;
        }
    }
    if (rst_cs) {
        cpci.stage.module = rst_cs; cpci.layout = s->restir_layout;
        cpci.stage.pSpecializationInfo = &si_on;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->restir_pipe_on) != VK_SUCCESS) {
            s->restir_pipe_on = 0;
            fprintf(stderr, "malphas_vk_sirius: failed to create enabled ReSTIR pipeline\n");
            pipe_err = -4;
        }
        cpci.stage.pSpecializationInfo = &si_off;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->restir_pipe_off) != VK_SUCCESS) {
            s->restir_pipe_off = 0;
            fprintf(stderr, "malphas_vk_sirius: disabled ReSTIR variant unavailable (skipped when GI is off)\n");
        }
    }
    if (tmp_cs) {
        cpci.stage.module = tmp_cs; cpci.layout = s->restir_layout; cpci.stage.pSpecializationInfo = NULL;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->temporal_pipe) != VK_SUCCESS) {
            s->temporal_pipe = 0;
        }
    }
    if (spa_cs) {
        cpci.stage.module = spa_cs; cpci.layout = s->restir_layout; cpci.stage.pSpecializationInfo = NULL;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->spatial_pipe) != VK_SUCCESS) {
            s->spatial_pipe = 0;
        }
    }
    if (den_cs) {
        cpci.stage.module = den_cs; cpci.layout = s->denoise_layout; cpci.stage.pSpecializationInfo = NULL;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->denoise_pipe) != VK_SUCCESS) {
            s->denoise_pipe = 0;
            fprintf(stderr, "malphas_vk_sirius: failed to create SVGF denoise pipeline\n");
            pipe_err = -5;
        }
    }

    if (sdf_cs) r->destroy_shader_module(r->device, sdf_cs, NULL);
    if (ltl_cs) r->destroy_shader_module(r->device, ltl_cs, NULL);
    if (rst_cs) r->destroy_shader_module(r->device, rst_cs, NULL);
    if (tmp_cs) r->destroy_shader_module(r->device, tmp_cs, NULL);
    if (spa_cs) r->destroy_shader_module(r->device, spa_cs, NULL);
    if (den_cs) r->destroy_shader_module(r->device, den_cs, NULL);
    return pipe_err;
}

void malphas_vk_sirius_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->sirius || !r->device) return;
    struct MalphasVkSirius* s = r->sirius;
    if (s->sdf_pipe)         { r->destroy_pipe(r->device, s->sdf_pipe, NULL);         s->sdf_pipe = 0; }
    if (s->light_tiles_pipe) { r->destroy_pipe(r->device, s->light_tiles_pipe, NULL); s->light_tiles_pipe = 0; }
    if (s->restir_pipe_on)  { r->destroy_pipe(r->device, s->restir_pipe_on, NULL);  s->restir_pipe_on = 0; }
    if (s->restir_pipe_off) { r->destroy_pipe(r->device, s->restir_pipe_off, NULL); s->restir_pipe_off = 0; }
    if (s->temporal_pipe)   { r->destroy_pipe(r->device, s->temporal_pipe, NULL);   s->temporal_pipe = 0; }
    if (s->spatial_pipe)    { r->destroy_pipe(r->device, s->spatial_pipe, NULL);    s->spatial_pipe = 0; }
    if (s->denoise_pipe)    { r->destroy_pipe(r->device, s->denoise_pipe, NULL);    s->denoise_pipe = 0; }
    if (s->sdf_layout)      { r->destroy_pipe_layout(r->device, s->sdf_layout, NULL);     s->sdf_layout = 0; }
    if (s->restir_layout)   { r->destroy_pipe_layout(r->device, s->restir_layout, NULL);  s->restir_layout = 0; }
    if (s->denoise_layout)  { r->destroy_pipe_layout(r->device, s->denoise_layout, NULL); s->denoise_layout = 0; }
}

void malphas_vk_sirius_destroy(MalphasVkRenderer* r) {
    if (!r || !r->sirius) return;
    malphas_vk_sirius_destroy_screen(r);
    malphas_vk_sirius_destroy_pipelines(r);
    malphas_vk_destroy_bda_buffer(r, &r->sirius->buf_sdf_clipmap);
    malphas_vk_destroy_bda_buffer(r, &r->sirius->buf_emissive_tris);
    malphas_vk_destroy_bda_buffer(r, &r->sirius->buf_light_tiles);
    free(r->sirius);
    r->sirius = NULL;
}

uint64_t malphas_vk_sirius_sdf_bda(const MalphasVkRenderer* r) {
    return (r && r->sirius) ? r->sirius->buf_sdf_clipmap.bda : 0ULL;
}

uint32_t malphas_vk_sirius_denoised_slot(const MalphasVkRenderer* r) {
    if (!r || !r->sirius || !r->sirius->restir_pipe_on || !r->sirius->denoise_pipe) {
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }
    return r->sirius->gi_sampled_slot;
}

static void emit_compute_mem_barrier(MalphasVkRenderer* r, VkCommandBuffer cb) {
    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_TRANSFER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT | VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
    };
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);
}

/* The SDF clipmap and the World Cache cascades share this center. It moves on a 2 m grid, a whole number of voxels in
 * every cascade, once the camera is more than 2 m away. One axis moves per frame, so that one slab of voxels covers
 * what the move exposes; a jump of a whole window rebuilds everything and does not wait. Returns the move in cascade 0
 * voxels, at most one window. */
#define SIRIUS_ORIGIN_STEP_M 2.0f
static int32_t sirius_follow_camera(struct MalphasVkSirius* s, const float cam[3], uint32_t* out_axis) {
    const float window = (float)MALPHAS_SDF_CLIPMAP_DIM;
    int32_t moved = 0;
    for (uint32_t a = 0u; a < 3u; ++a) {
        if (!(fabsf(cam[a] - s->origin[a]) > SIRIUS_ORIGIN_STEP_M)) continue;
        const float target = roundf(cam[a] / SIRIUS_ORIGIN_STEP_M) * SIRIUS_ORIGIN_STEP_M;
        const float voxels = (target - s->origin[a]) / MALPHAS_SDF_BASE_VOXEL_M;
        if (moved != 0 && fabsf(voxels) < window) continue;
        s->origin[a] = target;
        *out_axis = a;
        moved = (int32_t)fmaxf(-window, fminf(voxels, window));
    }
    return moved;
}

void malphas_vk_sirius_record_passes(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    uint32_t                 fi,
    const void*              pc_128,
    const MalphasFrameState* frame,
    uint32_t                 dirty_count,
    uint32_t                 scene_instances,
    const struct MalphasVkFramePasses* fp
) {
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    MalphasRgPlan* rg  = &r->rg_plan;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;
    struct MalphasVkSirius* s = r->sirius;
    const uint32_t p_sir_inv = fp->p_sir_inv, p_sir_upd = fp->p_sir_upd;
    uint32_t axis = 2u;
    int32_t  moved = 0;
    if (s) {
        SiriusGlobalsGPU* sg = (SiriusGlobalsGPU*)r->buf_sirius_globals[fi].mapped;
        moved = sirius_follow_camera(s, ((const CameraDataGPU*)r->buf_camera[fi].mapped)->cam_local_m, &axis);
        sg->origin_x = s->origin[0]; sg->origin_y = s->origin[1]; sg->origin_z = s->origin[2];
    }

    /* Pass 7: Sirius Soft Invalidation + Optional Tier 0 SDF Clipmap */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_sir_inv);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_inv].ts_begin, 0u);
    if (dirty_count > 0u && frame->sirius_guiding_enabled != 0u && r->sirius_invalidate_pipe != 0) {
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->sirius_invalidate_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->sirius_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, r->sirius_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, pc);
        r->cmd_dispatch(cb, (GUIDE_BUFFER_CAP + 63u) / 64u, 1u, 1u);
    }
    if (s && s->sdf_pipe && s->buf_sdf_clipmap.bda != 0ULL) {
        /* Fill the slab that a move exposes, or refresh the next 16 slices. Another batch of packed geometry rebuilds
         * the whole clipmap. */
        const uint32_t dim = MALPHAS_SDF_CLIPMAP_DIM;
        if (!s->sdf_initialized || (r->pak_inst_count && r->sdf_instances != scene_instances)) moved = (int32_t)dim;
        uint32_t slices = 16u, start = s->sdf_slice_cursor;
        if (moved != 0) {
            slices = (uint32_t)abs(moved);
            start  = moved > 0 ? dim - slices : 0u;
        } else {
            s->sdf_slice_cursor = (start + slices) % dim;
        }
        uint32_t groups[3] = { dim / 4u, dim / 8u, dim / 8u };
        groups[axis] = groups[axis] * slices / dim;
        SdfUpdatePush64GPU sp;
        memset(&sp, 0, sizeof(sp));
        sp.bda_sdf_clipmap  = s->buf_sdf_clipmap.bda;
        sp.bda_instances    = r->buf_inst_xform.bda;
        sp.bda_inst_meta    = r->buf_inst_meta.bda;
        sp.bda_mesh_assets  = r->buf_mesh_assets.bda;
        memcpy(sp.origin, s->origin, sizeof(sp.origin));
        sp.base_voxel_size  = MALPHAS_SDF_BASE_VOXEL_M;
        sp.active_instances = scene_instances;
        sp.slice_start      = start;
        sp.slice_count      = slices;
        sp.slice_axis       = axis;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->sdf_pipe);
        r->cmd_push_constants(cb, s->sdf_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(sp), &sp);
        r->cmd_dispatch(cb, groups[0], groups[1], groups[2] * 3u);
        s->sdf_initialized  = 1u;
        r->sdf_instances = sp.active_instances;
        emit_compute_mem_barrier(r, cb);
    } else {
        r->sdf_instances = 0u;
    }
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_inv].ts_end, 1u);

    /* Pass 8: Sirius World Cache + Guided ReSTIR GI + Spatial Reuse + 3-Pass SVGF À-Trous. Fog, shadow/AO and specular
     * share only inputs with that chain, so each runs beside one of its steps. A timestamp between them would wait for
     * the first to finish, so SiriusUpdate times them all. */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_sir_upd);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_upd].ts_begin, 0u);

    const uint32_t guiding = frame->sirius_guiding_enabled;
    const uint32_t vp_x = frame->vp_w > 0u ? frame->vp_x : 0u;
    const uint32_t vp_y = frame->vp_h > 0u ? frame->vp_y : 0u;
    const uint32_t vp_w = frame->vp_w > 0u ? frame->vp_w : r->width;
    const uint32_t vp_h = frame->vp_h > 0u ? frame->vp_h : r->height;
    if (s && guiding == 0u) s->gi_initialized = 0u;
    if (fp->taa_ready) malphas_vk_taa_record_volumetrics(r, cb, pc, frame, vp_x, vp_y, vp_w, vp_h);
    if (fp->spec_ready) malphas_vk_spec_record_shadow_trace(r, cb, pc, frame);

    if (guiding && s && s->light_tiles_pipe != 0 && s->emissive_tri_count > 0u && s->buf_light_tiles.bda != 0ULL) {
        SiriusLightTilePush64GPU ltp;
        memset(&ltp, 0, sizeof(ltp));
        ltp.bda_instances      = pc->bda_instances;
        ltp.bda_inst_meta      = pc->bda_inst_meta;
        ltp.bda_mesh_assets    = pc->bda_mesh_assets;
        ltp.bda_sirius_globals = pc->bda_sirius_globals;
        ltp.bda_emissive_tris  = s->buf_emissive_tris.bda;
        ltp.bda_light_tiles    = s->buf_light_tiles.bda;
        ltp.emissive_tri_count = s->emissive_tri_count;
        ltp.total_samples      = MALPHAS_SIRIUS_LIGHT_SAMPLES;
        ltp.frame_index        = (uint32_t)frame->frame_index;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->light_tiles_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->denoise_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, s->denoise_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(ltp), &ltp);
        r->cmd_dispatch(cb, (MALPHAS_SIRIUS_LIGHT_SAMPLES + 63u) / 64u, 1u, 1u);
    }
    emit_compute_mem_barrier(r, cb);

    /* The guide update runs alone. Probes race for cache slots, and a dispatch beside it shifts which ones win. */
    VkPipeline sir_pipe = r->sirius_pipe_on;
    if (guiding && sir_pipe != 0) {
        /* On Tier-1 RT pass Light Tiles BDA in pad[1..2] for cache NEE; on Tier-0 keep guide BVH nodes. */
        FramePushConstants128GPU guide = *pc;
        guide.pad[0] = scene_instances;
        guide.bda_sdf_clipmap = malphas_vk_sirius_sdf_bda(r);
        const uint64_t guide_aux = r->rt_enabled ? malphas_vk_sirius_light_tiles_bda(r) : r->buf_guide_nodes.bda;
        memcpy(guide.pad + 1, &guide_aux, sizeof(guide_aux));
        /* 16-lane cooperative update: 4 probe cells per 64-thread workgroup (rolling 256 anchors + 2304 probes from the screen). */
        uint32_t probe_inst = scene_instances > 256u ? 256u : scene_instances;
        uint32_t guide_wg   = (probe_inst * 6u + 2304u + 3u) / 4u;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sir_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->sirius_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, r->sirius_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &guide);
        r->cmd_dispatch(cb, guide_wg, 1u, 1u);
    }

    VkPipeline rp_pipe = s ? s->restir_pipe_on : 0;
    const uint32_t restir = guiding && s && rp_pipe != 0 && s->denoise_pipe != 0 && s->gi_img[0] && s->gi_img[1] &&
                            s->half_w > 0u && s->half_h > 0u;
    if (restir && !s->gi_initialized) {
        r->cmd_fill_buffer(cb, s->buf_reservoirs[0].buf, 0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, s->buf_reservoirs[1].buf, 0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, s->buf_moments[0].buf,    0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, s->buf_moments[1].buf,    0ULL, VK_WHOLE_SIZE, 0u);
    }
    emit_compute_mem_barrier(r, cb);
    if (fp->spec_ready) {
        malphas_vk_spec_record_shadow_filter(r, cb, pc, frame);
        malphas_vk_spec_record_specular_trace(r, cb, pc, frame);
    }
    if (restir) {
        const uint32_t wg_x = (s->half_w + 7u) / 8u;
        const uint32_t wg_y = (s->half_h + 7u) / 8u;
        const uint32_t use_spatial = s->spatial_pipe != 0 ? 1u : 0u;
        const uint32_t curr_slot   = use_spatial ? 0u : (uint32_t)(frame->frame_index & 1ULL);
        const uint32_t prev_slot   = use_spatial ? 1u : (curr_slot ^ 1u);

        SiriusRestirPush128GPU rp;
        memset(&rp, 0, sizeof(rp));
        rp.bda_camera         = pc->bda_camera;
        rp.bda_instances      = pc->bda_instances;
        rp.bda_inst_meta      = pc->bda_inst_meta;
        rp.bda_light_guides   = pc->bda_light_guides;
        rp.bda_mesh_assets    = pc->bda_mesh_assets;
        rp.bda_sdf_clipmap    = s->buf_sdf_clipmap.bda;
        rp.bda_sirius_globals = pc->bda_sirius_globals;
        rp.bda_res_curr       = s->buf_reservoirs[curr_slot].bda;
        /* Keep prev reservoir address valid on frame 0 (zero-filled above); frame_index=0 disables temporal reuse. */
        rp.bda_res_prev       = s->buf_reservoirs[prev_slot].bda;
        rp.vp_xy_packed       = (vp_x & 0xFFFFu) | ((vp_y & 0xFFFFu) << 16u);
        rp.vp_wh_packed       = (vp_w & 0xFFFFu) | ((vp_h & 0xFFFFu) << 16u);
        rp.half_wh_packed     = (s->half_w & 0xFFFFu) | ((s->half_h & 0xFFFFu) << 16u);
        rp.frame_index        = s->gi_initialized ? (uint32_t)frame->frame_index : 0u;
        rp.bucket_mask        = pc->light_guide_bucket_mask;
        rp.sun_dir[0]         = pc->sun_dir[0];
        rp.sun_dir[1]         = pc->sun_dir[1];
        rp.sun_dir[2]         = pc->sun_dir[2];
        rp.flags              = frame->sirius_guiding_enabled ? 1u : 0u;
        const uint64_t tiles_bda = (s->emissive_tri_count > 0u) ? s->buf_light_tiles.bda : 0ULL;
        rp.fb_width           = r->width;
        rp.fb_height          = r->height;
        rp.light_tiles_lo     = (uint32_t)(tiles_bda & 0xFFFFFFFFULL);
        rp.light_tiles_hi     = (uint32_t)(tiles_bda >> 32u);
        rp.light_tile_cfg     = tiles_bda
            ? ((MALPHAS_SIRIUS_LIGHT_TILES & 0xFFFFu) | ((MALPHAS_SIRIUS_LIGHT_TILE_SIZE & 0xFFFFu) << 16u))
            : 0u;

        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, rp_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->restir_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, s->restir_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(rp), &rp);
        r->cmd_dispatch(cb, wg_x, wg_y, 1u);

        emit_compute_mem_barrier(r, cb);
        if (s->temporal_pipe != 0) {
            /* Separate temporal reuse updates buf[curr_slot] in-place against read-only buf[prev_slot] */
            r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->temporal_pipe);
            r->cmd_push_constants(cb, s->restir_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(rp), &rp);
            r->cmd_dispatch(cb, wg_x, wg_y, 1u);
        }

        /* After the temporal dispatch, so that its layout transition meets the next barrier. */
        if (fp->spec_ready) malphas_vk_spec_record_specular_denoise(r, cb, pc, frame);

        uint64_t denoise_res_bda = s->buf_reservoirs[curr_slot].bda;
        if (use_spatial) {
            emit_compute_mem_barrier(r, cb);
            /* Spatial reuse reads buf[0] (bda_res_prev) and writes spatially-boosted buf[1] (bda_res_curr) */
            rp.bda_res_prev = s->buf_reservoirs[0].bda;
            rp.bda_res_curr = s->buf_reservoirs[1].bda;
            r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->spatial_pipe);
            r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->restir_layout, 0u, 1u, &r->desc_set, 0u, NULL);
            r->cmd_push_constants(cb, s->restir_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(rp), &rp);
            r->cmd_dispatch(cb, wg_x, wg_y, 1u);
            denoise_res_bda = s->buf_reservoirs[1].bda;
        }

        /* Transition gi_img[0] & gi_img[1] -> GENERAL + wait for reservoir writes */
        VkImageMemoryBarrier2 ib_gen[2];
        malphas_vk_fill_image_barrier2(
            &ib_gen[0], s->gi_img[0], VK_IMAGE_ASPECT_COLOR_BIT,
            s->gi_initialized ? VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT : VK_PIPELINE_STAGE_2_NONE,
            s->gi_initialized ? VK_ACCESS_2_SHADER_SAMPLED_READ_BIT : VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT | VK_ACCESS_2_SHADER_STORAGE_READ_BIT,
            s->gi_initialized ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED,
            VK_IMAGE_LAYOUT_GENERAL
        );
        malphas_vk_fill_image_barrier2(
            &ib_gen[1], s->gi_img[1], VK_IMAGE_ASPECT_COLOR_BIT,
            s->gi_initialized ? VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT : VK_PIPELINE_STAGE_2_NONE,
            s->gi_initialized ? VK_ACCESS_2_SHADER_STORAGE_READ_BIT : VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT | VK_ACCESS_2_SHADER_STORAGE_READ_BIT,
            s->gi_initialized ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_UNDEFINED,
            VK_IMAGE_LAYOUT_GENERAL
        );
        VkMemoryBarrier2 mb_rd = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT
        };
        VkDependencyInfo dep_d = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_rd, 0u, NULL, 2u, ib_gen };
        r->cmd_barrier2(cb, &dep_d);

        /* 4-pass SVGF denoiser: Pass 0 temporal RGB+moments (gi[0]->gi[1]), then À-Trous step 1/2/4 -> gi[0] */
        const uint32_t mom_curr = (uint32_t)(frame->frame_index & 1ULL);
        const uint32_t mom_prev = mom_curr ^ 1u;
        const uint32_t steps[4]   = { 1u, 1u, 2u, 4u };
        const uint32_t src_idx[4] = { 0u, 1u, 0u, 1u };
        const uint32_t dst_idx[4] = { 1u, 0u, 1u, 0u };

        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->denoise_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->denoise_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        for (uint32_t pass = 0u; pass < 4u; ++pass) {
            SiriusDenoisePush64GPU dp;
            memset(&dp, 0, sizeof(dp));
            dp.bda_res_curr       = denoise_res_bda;
            dp.bda_moments_curr   = s->buf_moments[mom_curr].bda;
            dp.bda_moments_prev   = s->buf_moments[mom_prev].bda;
            dp.bda_sirius_globals = pc->bda_sirius_globals;
            dp.half_w             = s->half_w;
            dp.half_h             = s->half_h;
            dp.frame_index        = s->gi_initialized ? (uint32_t)frame->frame_index : 0u;
            dp.src_img_slot       = s->gi_storage_slot[src_idx[pass]];
            dp.dst_img_slot       = s->gi_storage_slot[dst_idx[pass]];
            dp.step_size          = steps[pass];
            dp.pass_idx           = pass;
            dp.flags              = frame->sirius_guiding_enabled ? 1u : 0u;
            r->cmd_push_constants(cb, s->denoise_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(dp), &dp);
            r->cmd_dispatch(cb, wg_x, wg_y, 1u);
            if (pass < 3u) emit_compute_mem_barrier(r, cb);
        }

        /* Transition final denoised gi_img[0] -> SHADER_READ_ONLY_OPTIMAL for fs_resolve */
        VkImageMemoryBarrier2 ib_ro;
        malphas_vk_fill_image_barrier2(
            &ib_ro, s->gi_img[0], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        VkDependencyInfo dep_ro = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &ib_ro };
        r->cmd_barrier2(cb, &dep_ro);
        s->gi_initialized = 1u;
    } else if (fp->spec_ready) {
        emit_compute_mem_barrier(r, cb);
        malphas_vk_spec_record_specular_denoise(r, cb, pc, frame);
    }

    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_upd].ts_end, 1u);
}

#else

typedef int malphas_vk_sirius_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
