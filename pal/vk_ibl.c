#if defined(__linux__) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#endif
#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif

#include "vk_ibl.h"
#include "vk_internal.h"
#include "pal_jobs.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef MALPHAS_RG_STANDALONE

#define IBL_PREF_W 512u
#define IBL_PREF_H 256u
#define IBL_MAX_W  8192u
#define IBL_PI     3.14159265358979323846f

typedef struct IblPrefilterPush32 {
    uint32_t src_tex_slot;
    uint32_t dst_img_slot;
    uint32_t dst_w;
    uint32_t dst_h;
    float    roughness;
    uint32_t sample_count;
    uint32_t src_w;
    uint32_t src_h;
} IblPrefilterPush32;
MALPHAS_STATIC_ASSERT(sizeof(IblPrefilterPush32) == 32, "IblPrefilterPush32 must be 32 bytes");

struct MalphasVkIbl {
    VkImage          pref_img;
    MalphasVramAlloc pref_alloc;
    VkImageView      pref_view;
    uint32_t         pref_tex_slot;
    uint32_t         mip_count;
    uint32_t         ready;
};

static uint16_t ibl_f32_to_f16(float f) {
    uint32_t x = 0u;
    memcpy(&x, &f, 4u);
    uint32_t sign = (x >> 16u) & 0x8000u;
    int32_t  exp  = (int32_t)((x >> 23u) & 0xFFu) - 127 + 15;
    uint32_t mant = x & 0x7FFFFFu;
    if (exp <= 0) return (uint16_t)sign;
    if (exp >= 31) return (uint16_t)(sign | 0x7BFFu);
    return (uint16_t)(sign | ((uint32_t)exp << 10u) | (mant >> 13u));
}

static void ibl_rgbe_to_rgb(const uint8_t rgbe[4], float out[3]) {
    if (rgbe[3] == 0u) {
        out[0] = 0.0f; out[1] = 0.0f; out[2] = 0.0f;
        return;
    }
    float f = ldexpf(1.0f, (int)rgbe[3] - (128 + 8));
    out[0] = (float)rgbe[0] * f;
    out[1] = (float)rgbe[1] * f;
    out[2] = (float)rgbe[2] * f;
}

/* Decodes one scanline at `src` and returns the bytes it takes, or 0 if it is damaged. Only measures without `scan`. */
static size_t ibl_decode_scanline(const uint8_t* src, size_t size, uint8_t* scan, uint32_t w) {
    if (size < 4u) return 0u;
    if (src[0] != 2u || src[1] != 2u || (((uint32_t)src[2] << 8u) | src[3]) != w) {
        /* Uncompressed scanline */
        const size_t bytes = (size_t)w * 4u;
        if (size < bytes) return 0u;
        if (scan) memcpy(scan, src, bytes);
        return bytes;
    }
    /* New-style adaptive RLE scanline */
    size_t at = 4u;
    for (uint32_t ch = 0u; ch < 4u; ++ch) {
        for (uint32_t x = 0u; x < w;) {
            if (size - at < 2u) return 0u;
            const uint32_t b    = src[at++];
            const uint32_t run  = b > 128u;
            const uint32_t cnt  = run ? b - 128u : b;
            const size_t   take = run ? 1u : cnt;
            if (cnt == 0u || cnt > w - x || take > size - at) return 0u;
            for (uint32_t k = 0u; scan && k < cnt; ++k) scan[(size_t)(x + k) * 4u + ch] = src[at + (run ? 0u : k)];
            at += take;
            x  += cnt;
        }
    }
    return at;
}

typedef struct IblRows {
    uint8_t*  data; /* scanlines of a file, NULL for the studio */
    size_t    size;
    size_t*   at;   /* first byte of each scanline */
    uint16_t* dst;
    uint32_t  w;
    uint32_t  h;
} IblRows;

static void ibl_hdr_rows(void* ctx, uint32_t begin, uint32_t end, uint32_t worker_id) {
    const IblRows* rows = (const IblRows*)ctx;
    uint8_t scan[IBL_MAX_W * 4u];
    (void)worker_id;
    for (uint32_t y = begin; y < end; ++y) {
        (void)ibl_decode_scanline(rows->data + rows->at[y], rows->size - rows->at[y], scan, rows->w);
        for (uint32_t x = 0u; x < rows->w; ++x) {
            float rgb[3];
            ibl_rgbe_to_rgb(scan + x * 4u, rgb);
            uint16_t* p = rows->dst + ((size_t)y * rows->w + x) * 4u;
            p[0] = ibl_f32_to_f16(rgb[0]);
            p[1] = ibl_f32_to_f16(rgb[1]);
            p[2] = ibl_f32_to_f16(rgb[2]);
            p[3] = 0x3C00u; /* 1.0h */
        }
    }
}

static uint8_t* ibl_read_tail(FILE* fp, size_t* out_size) {
    const long begin = ftell(fp);
    if (begin < 0 || fseek(fp, 0, SEEK_END) != 0) return NULL;
    const long end = ftell(fp);
    if (end <= begin || fseek(fp, begin, SEEK_SET) != 0) return NULL;
    *out_size = (size_t)(end - begin);
    uint8_t* data = (uint8_t*)malloc(*out_size);
    if (data && fread(data, 1u, *out_size, fp) != *out_size) { free(data); return NULL; }
    return data;
}

static int32_t ibl_parse_radiance_hdr(const char* path, IblRows* out) {
    FILE* fp = fopen(path, "rb");
    if (!fp) return -1;

    char line[512];
    int  got_res = 0;
    uint32_t w = 0u, h = 0u;
    while (fgets(line, (int)sizeof(line), fp)) {
        if (line[0] == '\n' || line[0] == '\r') {
            if (fgets(line, (int)sizeof(line), fp)) {
                unsigned int uh = 0u, uw = 0u;
                if (sscanf(line, "-Y %u +X %u", &uh, &uw) == 2 ||
                    sscanf(line, "+Y %u +X %u", &uh, &uw) == 2) {
                    w = (uint32_t)uw; h = (uint32_t)uh; got_res = 1;
                }
            }
            break;
        }
    }
    if (!got_res || w == 0u || h == 0u || w > IBL_MAX_W || h > 4096u) {
        fclose(fp);
        return -2;
    }

    size_t   size = 0u, at = 0u;
    uint8_t* data = ibl_read_tail(fp, &size);
    size_t*  rows = (size_t*)malloc(h * sizeof(*rows));
    int32_t  rc   = data && rows ? 0 : -3;
    fclose(fp);
    for (uint32_t y = 0u; rc == 0 && y < h; ++y) {
        const size_t used = ibl_decode_scanline(data + at, size - at, NULL, w);
        if (used == 0u) rc = -4;
        rows[y] = at;
        at += used;
    }
    if (rc == 0) {
        *out = (IblRows){ data, size, rows, NULL, w, h };
    } else {
        free(rows);
        free(data);
    }
    return rc;
}

static void ibl_studio_rows(void* ctx, uint32_t begin, uint32_t end, uint32_t worker_id) {
    const IblRows* rows = (const IblRows*)ctx;
    const uint32_t w = rows->w, h = rows->h;
    (void)worker_id;
    for (uint32_t y = begin; y < end; ++y) {
        float v     = ((float)y + 0.5f) / (float)h;
        float theta = v * IBL_PI;
        float ct    = cosf(theta);
        float st    = sinf(theta);
        for (uint32_t x = 0u; x < w; ++x) {
            float u   = ((float)x + 0.5f) / (float)w;
            float phi = (u - 0.5f) * 2.0f * IBL_PI;
            float dx  = cosf(phi) * st;
            float dy  = ct;
            float dz  = sinf(phi) * st;

            /* Balanced studio gradient: cool-blue zenith, warm horizon, dark floor */
            float up = fmaxf(dy, 0.0f);
            float r = 0.22f * (1.0f - up) + 0.14f * up;
            float g = 0.25f * (1.0f - up) + 0.24f * up;
            float b = 0.30f * (1.0f - up) + 0.42f * up;
            if (dy < 0.0f) {
                float dn = fminf(-dy, 1.0f);
                r *= (1.0f - 0.72f * dn);
                g *= (1.0f - 0.72f * dn);
                b *= (1.0f - 0.72f * dn);
            }
            /* Key warm softbox (upper-right-front) */
            float kdot = dx * 0.55f + dy * 0.65f + dz * 0.52f;
            if (kdot > 0.88f) {
                float s = (kdot - 0.88f) / 0.12f;
                float k = s * s * 14.0f;
                r += 1.00f * k; g += 0.86f * k; b += 0.68f * k;
            }
            /* Cool rim softbox (upper-left-back) */
            float rdot = dx * -0.72f + dy * 0.45f + dz * -0.52f;
            if (rdot > 0.86f) {
                float s = (rdot - 0.86f) / 0.14f;
                float k = s * s * 8.5f;
                r += 0.58f * k; g += 0.78f * k; b += 1.05f * k;
            }
            /* Overhead strip fill */
            if (dy > 0.92f) {
                float k = ((dy - 0.92f) / 0.08f) * 4.5f;
                r += 0.90f * k; g += 0.94f * k; b += 1.00f * k;
            }
            uint16_t* p = rows->dst + ((size_t)y * (size_t)w + (size_t)x) * 4u;
            p[0] = ibl_f32_to_f16(r);
            p[1] = ibl_f32_to_f16(g);
            p[2] = ibl_f32_to_f16(b);
            p[3] = 0x3C00u;
        }
    }
}

int32_t malphas_vk_ibl_load(MalphasVkRenderer* r, const char* shader_dir, const char* hdri_path) {
    if (!r || !shader_dir || !hdri_path || !hdri_path[0]) return -1;
    malphas_vk_ibl_destroy(r);

    IblRows rows = { NULL, 0u, NULL, NULL, IBL_PREF_W, IBL_PREF_H };
    int32_t rc = 0;
    if (strcmp(hdri_path, "studio") != 0 && strcmp(hdri_path, "procedural") != 0) {
        rc = ibl_parse_radiance_hdr(hdri_path, &rows);
    }
    if (rc != 0) {
        fprintf(stderr, "malphas-ibl: failed to load HDRI '%s' (rc=%d)\n", hdri_path, rc);
        return -2;
    }

    struct MalphasVkIbl* ibl = (struct MalphasVkIbl*)calloc(1u, sizeof(*ibl));
    if (!ibl) { free(rows.at); free(rows.data); return -3; }
    ibl->mip_count = MALPHAS_IBL_MIP_COUNT;

    /* Create staging buffer, source image, and prefiltered mipmapped image */
    const uint32_t src_w = rows.w, src_h = rows.h;
    const VkDeviceSize src_bytes = (VkDeviceSize)src_w * (VkDeviceSize)src_h * 8ULL;
    BdaBuffer staging;
    memset(&staging, 0, sizeof(staging));
    if (malphas_vk_create_bda_buffer_ex(
            r, src_bytes, VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
            1u, &staging) != 0) {
        free(rows.at); free(rows.data); free(ibl); return -4;
    }
    rows.dst = (uint16_t*)staging.mapped;
    MalphasJobFn job = rows.data ? ibl_hdr_rows : ibl_studio_rows;
    void* fn = NULL;
    memcpy(&fn, &job, sizeof(fn));
    malphas_job_pool_dispatch(fn, &rows, rows.h, 16u);
    free(rows.at);
    free(rows.data);

    VkImage src_img = 0;
    MalphasVramAlloc src_alloc;
    VkImageView src_view = 0;
    memset(&src_alloc, 0, sizeof(src_alloc));
    if (malphas_vk_create_image_2d_mips(
            r, src_w, src_h, 1u, VK_FORMAT_R16G16B16A16_SFLOAT,
            VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT, &src_img, &src_alloc, &src_view) != 0) {
        malphas_vk_destroy_bda_buffer(r, &staging); free(ibl); return -5;
    }

    if (malphas_vk_create_image_2d_mips(
            r, IBL_PREF_W, IBL_PREF_H, ibl->mip_count, VK_FORMAT_R16G16B16A16_SFLOAT,
            VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT, &ibl->pref_img, &ibl->pref_alloc, &ibl->pref_view) != 0) {
        r->destroy_image_view(r->device, src_view, NULL);
        r->destroy_image(r->device, src_img, NULL);
        malphas_vram_free(&r->vram, &src_alloc);
        malphas_vk_destroy_bda_buffer(r, &staging);
        free(ibl); return -7;
    }

    VkImageView mip_views[MALPHAS_IBL_MIP_COUNT] = { 0 };
    uint32_t    mip_slots[MALPHAS_IBL_MIP_COUNT] = { 0 };
    uint32_t    src_slot = malphas_vk_bindless_register_texture(r, src_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);

    for (uint32_t m = 0u; m < ibl->mip_count; ++m) {
        VkImageViewCreateInfo mvi;
        memset(&mvi, 0, sizeof(mvi));
        mvi.sType                       = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        mvi.image                       = ibl->pref_img;
        mvi.viewType                    = VK_IMAGE_VIEW_TYPE_2D;
        mvi.format                      = VK_FORMAT_R16G16B16A16_SFLOAT;
        mvi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        mvi.subresourceRange.baseMipLevel = m;
        mvi.subresourceRange.levelCount = 1u;
        mvi.subresourceRange.layerCount = 1u;
        r->create_image_view(r->device, &mvi, NULL, &mip_views[m]);
        mip_slots[m] = malphas_vk_bindless_register_storage_image(r, mip_views[m]);
    }

    /* Compile one-shot prefilter compute pipeline */
    VkShaderModule sm = malphas_vk_load_spv_module(r, shader_dir, "ibl_prefilter.comp.spv");
    VkPushConstantRange pcr = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, sizeof(IblPrefilterPush32) };
    VkPipelineLayoutCreateInfo plci = {
        VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, NULL, 0u, 1u, &r->desc_layout, 1u, &pcr
    };
    VkPipelineLayout pipe_layout = 0;
    VkPipeline       pipe = 0;
    if (sm && r->create_pipe_layout(r->device, &plci, NULL, &pipe_layout) == VK_SUCCESS) {
        VkComputePipelineCreateInfo cpci;
        memset(&cpci, 0, sizeof(cpci));
        cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
        cpci.stage.module = sm;
        cpci.stage.pName  = "main";
        cpci.layout       = pipe_layout;
        r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &pipe);
    }

    if (pipe) {
        VkCommandBuffer cb = r->cmd_buf[0];
        r->reset_cmd_buf(cb, 0u);
        VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
        r->begin_cmd_buf(cb, &bi);

        VkImageMemoryBarrier2 ib[2];
        malphas_vk_fill_image_barrier2(&ib[0], src_img, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
        malphas_vk_fill_image_barrier2(&ib[1], ibl->pref_img, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_GENERAL);
        ib[1].subresourceRange.levelCount = ibl->mip_count;
        VkDependencyInfo dep0 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 2u, ib };
        r->cmd_barrier2(cb, &dep0);

        VkBufferImageCopy bic;
        memset(&bic, 0, sizeof(bic));
        bic.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        bic.imageSubresource.layerCount = 1u;
        bic.imageExtent.width = src_w; bic.imageExtent.height = src_h; bic.imageExtent.depth = 1u;
        r->cmd_copy_buf_to_img(cb, staging.buf, src_img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1u, &bic);

        VkImageMemoryBarrier2 ib_src;
        malphas_vk_fill_image_barrier2(&ib_src, src_img, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
        VkDependencyInfo dep1 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &ib_src };
        r->cmd_barrier2(cb, &dep1);

        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        for (uint32_t m = 0u; m < ibl->mip_count; ++m) {
            uint32_t mw = (IBL_PREF_W >> m) > 0u ? (IBL_PREF_W >> m) : 1u;
            uint32_t mh = (IBL_PREF_H >> m) > 0u ? (IBL_PREF_H >> m) : 1u;
            IblPrefilterPush32 push = {
                src_slot, mip_slots[m], mw, mh,
                (float)m / (float)(ibl->mip_count - 1u),
                (m == 0u) ? 1u : 64u, src_w, src_h
            };
            r->cmd_push_constants(cb, pipe_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, sizeof(push), &push);
            r->cmd_dispatch(cb, (mw + 7u) / 8u, (mh + 7u) / 8u, 1u);
        }

        VkImageMemoryBarrier2 ib_fin;
        malphas_vk_fill_image_barrier2(&ib_fin, ibl->pref_img, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
            VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
        ib_fin.subresourceRange.levelCount = ibl->mip_count;
        VkDependencyInfo dep2 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &ib_fin };
        r->cmd_barrier2(cb, &dep2);

        r->end_cmd_buf(cb);
        VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0u, NULL, NULL, 1u, &cb, 0u, NULL };
        r->queue_submit(r->queue, 1u, &si, 0);
        r->device_wait_idle(r->device);
    }

    /* Clean up one-shot resources & expose final mipmapped IBL view */
    if (pipe) r->destroy_pipe(r->device, pipe, NULL);
    if (pipe_layout) r->destroy_pipe_layout(r->device, pipe_layout, NULL);
    if (sm) r->destroy_shader_module(r->device, sm, NULL);
    for (uint32_t m = 0u; m < ibl->mip_count; ++m) {
        if (mip_views[m]) r->destroy_image_view(r->device, mip_views[m], NULL);
        malphas_vk_bindless_free_storage_image(r, mip_slots[m]);
    }
    malphas_vk_bindless_free_texture(r, src_slot);
    r->destroy_image_view(r->device, src_view, NULL);
    r->destroy_image(r->device, src_img, NULL);
    malphas_vram_free(&r->vram, &src_alloc);
    malphas_vk_destroy_bda_buffer(r, &staging);

    if (!pipe) {
        r->destroy_image_view(r->device, ibl->pref_view, NULL);
        r->destroy_image(r->device, ibl->pref_img, NULL);
        malphas_vram_free(&r->vram, &ibl->pref_alloc);
        free(ibl);
        return -8;
    }
    ibl->pref_tex_slot = malphas_vk_bindless_register_texture(r, ibl->pref_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    ibl->ready = 1u;
    r->ibl = ibl;
    fprintf(stderr, "malphas-ibl: loaded & GGX-prefiltered '%s' (%ux%u -> %ux%u %u mips, slot=%u)\n",
            hdri_path, src_w, src_h, IBL_PREF_W, IBL_PREF_H, ibl->mip_count, ibl->pref_tex_slot);
    return 0;
}

void malphas_vk_ibl_destroy(MalphasVkRenderer* r) {
    if (!r || !r->ibl) return;
    struct MalphasVkIbl* ibl = r->ibl;
    if (ibl->pref_tex_slot && ibl->pref_tex_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, ibl->pref_tex_slot);
    }
    if (ibl->pref_view) r->destroy_image_view(r->device, ibl->pref_view, NULL);
    if (ibl->pref_img) {
        r->destroy_image(r->device, ibl->pref_img, NULL);
        malphas_vram_free(&r->vram, &ibl->pref_alloc);
    }
    free(ibl);
    r->ibl = NULL;
}

uint32_t malphas_vk_ibl_tex_slot(const MalphasVkRenderer* r) {
    return (r && r->ibl && r->ibl->ready) ? r->ibl->pref_tex_slot : MALPHAS_BINDLESS_INVALID_SLOT;
}

uint32_t malphas_vk_ibl_mip_count(const MalphasVkRenderer* r) {
    return (r && r->ibl && r->ibl->ready) ? r->ibl->mip_count : 0u;
}

#else

typedef int malphas_vk_ibl_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
