#ifndef MALPHAS_VK_MESH_MAPS_H
#define MALPHAS_VK_MESH_MAPS_H

/* Textures and pool materials of an imported .glb, included only by pal/vk_mesh_import.c. */
#include "vk_internal.h"
#include "pal_glb.h"
#include "pal_image.h"
#include "pal_jobs.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Textures decoded at once, and the most pixels in their images unless one texture has more. The second limit bounds the
 * memory, because a small file can hold huge images. */
#define IMPORT_MAP_BATCH  8u
#define IMPORT_MAP_PIXELS (PAL_IMAGE_MAX_DIM * PAL_IMAGE_MAX_DIM)
#define IMPORT_OVER_BUDGET "The imported files would take more than 2 GiB" /* MAX_IMPORT_BYTES */

/* One GPU texture: a color image, or a normal and a metallic-roughness image in the channels of nrm_arm_slot. */
typedef struct ImportMap {
    const PalGlbTextureRef* images[2];
    const PalGlbTextureRef* failed;
    const char*             problem; /* why `failed` is left out */
    uint32_t                color;
    uint32_t                flags;
    uint32_t                slot;
    uint8_t*                pixels; /* all mips, until its batch is uploaded */
    MalphasMtexView         view;
} ImportMap;

typedef struct ImportMaps {
    ImportMap*  list; /* without duplicates */
    uint32_t    count;
    uint32_t    skipped;
    const char* reason;        /* for the first one skipped */
    uint16_t    linear[256];   /* from sRGB */
    uint8_t     srgb[65536];   /* from linear */
} ImportMaps;

typedef struct ImportMapBatch {
    const ImportMaps* tables;
    ImportMap*        maps;
} ImportMapBatch;

static int same_image(const PalGlbTextureRef* a, const PalGlbTextureRef* b) {
    if (!a || !b) return a == b;
    return a->scale == b->scale && a->size == b->size && (a->data == b->data || memcmp(a->data, b->data, a->size) == 0);
}

/* Index in the list, or the invalid slot for a material without these images. */
static uint32_t find_map(ImportMaps* im, const PalGlbTextureRef* a, const PalGlbTextureRef* b, uint32_t color, const char* problem) {
    if (!a && !b) return MALPHAS_BINDLESS_INVALID_SLOT;
    uint32_t i = 0u;
    while (i < im->count && (im->list[i].color != color || im->list[i].problem != problem
                             || !same_image(im->list[i].images[0], a) || !same_image(im->list[i].images[1], b))) ++i;
    if (i == im->count) {
        im->list[im->count++] = (ImportMap){ .images = { a, b }, .failed = a, .problem = problem, .color = color,
                                             .slot = MALPHAS_BINDLESS_INVALID_SLOT };
    }
    return i;
}

/* A vertex has room for one UV set. The first map of the material picks it. */
static uint32_t material_uv_set(const PalGlbMaterial* m) {
    const PalGlbTextureRef* const refs[4] = { &m->base_color_texture, &m->normal_texture, &m->metallic_roughness_texture, &m->emissive_texture };
    uint32_t i = 0u;
    while (i < 3u && !refs[i]->data) ++i;
    return refs[i]->uv_set;
}

/* Index of the material in the import. Primitives share one when their maps are the same, whatever their factors are.
 * Until upload_maps, its slots are indices in the list. */
static uint32_t find_material(ImportMaps* im, MeshImport* rec, const PalGlbMaterial* m, const PalGlbPrimitive* prim) {
    static const char* const other_uvs = "second UV set";
    static const char* const no_uvs    = "no UVs";
    const PalGlbTextureRef* refs[4] = { &m->base_color_texture, &m->normal_texture, &m->metallic_roughness_texture, &m->emissive_texture };
    const uint32_t uv_set = material_uv_set(m);
    uint32_t       left_out[4];
    for (uint32_t i = 0u; i < 4u; ++i) {
        left_out[i] = MALPHAS_BINDLESS_INVALID_SLOT;
        if (refs[i]->data && refs[i]->uv_set == uv_set && prim->uvs[uv_set]) continue;
        if (refs[i]->data) left_out[i] = find_map(im, refs[i], NULL, 0u, prim->uvs[uv_set] ? other_uvs : no_uvs);
        refs[i] = NULL;
    }
    ImportMaterial material = { .maps = { .uv_scale = 1.0f, .flags = m->double_sided ? MALPHAS_MAT_FLAG_DOUBLE_SIDED : 0u } };
    material.maps.albedo_slot  = find_map(im, refs[0], NULL, 1u, NULL);
    material.maps.nrm_arm_slot = find_map(im, refs[1], refs[2], 0u, NULL);
    material.emission_slot     = refs[3] ? find_map(im, refs[3], NULL, 1u, NULL) : left_out[3];
    uint32_t i = 0u;
    while (i < rec->material_count && memcmp(&rec->materials[i], &material, sizeof(material)) != 0) ++i;
    if (i == rec->material_count) rec->materials[rec->material_count++] = material;
    return i;
}

/* A channel at a texel of a w x h grid, interpolated when the image has another size. */
static uint8_t sample_channel(const PalImage* img, uint32_t c, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (img->width == w && img->height == h) return img->rgba[((size_t)y * w + x) * 4u + c];
    const float sx = fmaxf(((float)x + 0.5f) * (float)img->width / (float)w - 0.5f, 0.0f);
    const float sy = fmaxf(((float)y + 0.5f) * (float)img->height / (float)h - 0.5f, 0.0f);
    const uint32_t x0 = (uint32_t)sx, y0 = (uint32_t)sy;
    const uint32_t x1 = x0 + 1u < img->width ? x0 + 1u : x0, y1 = y0 + 1u < img->height ? y0 + 1u : y0;
    const uint8_t *top = img->rgba + (size_t)y0 * img->width * 4u + c, *bottom = img->rgba + (size_t)y1 * img->width * 4u + c;
    const float fx = sx - (float)x0, fy = sy - (float)y0;
    const float a = (float)top[x0 * 4u] * (1.0f - fx) + (float)top[x1 * 4u] * fx;
    const float b = (float)bottom[x0 * 4u] * (1.0f - fx) + (float)bottom[x1 * 4u] * fx;
    return (uint8_t)(a * (1.0f - fy) + b * fy + 0.5f);
}

/* RG = tangent normal, B = roughness and A = metallic, which glTF keeps in green and blue. A missing image is neutral. */
static void pack_nrm_arm(const PalImage* normal, float scale, const PalImage* rough, uint8_t* out, uint32_t w, uint32_t h) {
    for (uint32_t y = 0u; y < h; ++y) {
        for (uint32_t x = 0u; x < w; ++x, out += 4) {
            memcpy(out, (const uint8_t[4]){ 128u, 128u, 255u, 255u }, 4u);
            for (uint32_t c = 0u; normal->rgba && c < 2u; ++c) out[c] = sample_channel(normal, c, x, y, w, h);
            for (uint32_t c = 0u; rough->rgba && c < 2u; ++c) out[2u + c] = sample_channel(rough, 1u + c, x, y, w, h);
            if (!normal->rgba || scale == 1.0f) continue;
            const float nx = (float)out[0] / 127.5f - 1.0f, ny = (float)out[1] / 127.5f - 1.0f, xy = nx * nx + ny * ny;
            const float len = sqrtf(scale * scale * xy + fmaxf(1.0f - xy, 0.0f));
            const float to = len > 1e-6f ? scale / len : 0.0f;
            out[0] = (uint8_t)(fmaxf(fminf(nx * to, 1.0f), -1.0f) * 127.5f + 128.0f);
            out[1] = (uint8_t)(fmaxf(fminf(ny * to, 1.0f), -1.0f) * 127.5f + 128.0f);
        }
    }
}

static uint32_t half_size(uint32_t size) { return size > 1u ? size / 2u : 1u; }

static size_t chain_bytes(uint32_t w, uint32_t h) {
    size_t bytes = (size_t)w * h * 4u;
    while (w > 1u || h > 1u) {
        w = half_size(w);
        h = half_size(h);
        bytes += (size_t)w * h * 4u;
    }
    return bytes;
}

/* Box filter. Colors are averaged as light. */
static void halve(const ImportMaps* im, uint32_t color, const uint8_t* src, uint32_t w, uint32_t h, uint8_t* out) {
    const size_t stride = (size_t)w * 4u;
    for (size_t y = 0u; y < half_size(h); ++y) {
        const uint8_t *a = src + y * 2u * stride, *b = h > 1u ? a + stride : a;
        for (size_t x = 0u; x < half_size(w); ++x, out += 4) {
            const size_t l = x * 8u, r = w > 1u ? l + 4u : l;
            for (uint32_t c = 0u; c < 4u; ++c) {
                out[c] = color && c < 3u
                    ? im->srgb[((uint32_t)im->linear[a[l + c]] + im->linear[a[r + c]] + im->linear[b[l + c]] + im->linear[b[r + c]] + 2u) / 4u]
                    : (uint8_t)((a[l + c] + a[r + c] + b[l + c] + b[r + c] + 2u) / 4u);
            }
        }
    }
}

/* Fills the levels under the first one. The GPU gets those up to its size limit. */
static void build_mips(const ImportMaps* im, ImportMap* m, uint32_t w, uint32_t h) {
    MalphasMtexView* view = &m->view;
    for (size_t at = 0u;;) {
        if (w <= MALPHAS_MTEX_MAX_DIM && h <= MALPHAS_MTEX_MAX_DIM) {
            const uint32_t i = view->header.mip_count++;
            view->mip_offsets[i] = at;
            view->mip_sizes[i]   = (uint64_t)w * h * 4u;
            view->mip_widths[i]  = w;
            view->mip_heights[i] = h;
        }
        if (w == 1u && h == 1u) break;
        const size_t next = at + (size_t)w * h * 4u;
        halve(im, m->color, m->pixels + at, w, h, m->pixels + next);
        at = next;
        w  = half_size(w);
        h  = half_size(h);
    }
    view->mip_data      = m->pixels;
    view->header.width  = view->mip_widths[0];
    view->header.height = view->mip_heights[0];
    view->header.format = m->color ? MALPHAS_MTEX_FMT_RGBA8_SRGB : MALPHAS_MTEX_FMT_RGBA8_UNORM;
    view->header.flags  = MALPHAS_MTEX_FLAG_RAW_COLOR;
}

static void decode_map_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    const ImportMapBatch* batch = (const ImportMapBatch*)ctx;
    (void)worker;
    for (ImportMap* m = batch->maps + begin; m < batch->maps + end; ++m) {
        PalImage images[2] = { { NULL, 0u, 0u }, { NULL, 0u, 0u } };
        uint32_t w = 0u, h = 0u;
        if (m->problem) continue;
        for (uint32_t i = 0u; i < 2u; ++i) {
            const PalGlbTextureRef* t = m->images[i];
            if (!t) continue;
            const char* problem = t->format == PAL_GLB_IMAGE_PNG  ? pal_png_decode(t->data, t->size, &images[i])
                                : t->format == PAL_GLB_IMAGE_JPEG ? pal_jpeg_decode(t->data, t->size, &images[i])
                                : t->format == PAL_GLB_IMAGE_KTX2 ? "KTX2" : "WebP";
            if (problem) {
                m->problem = problem;
                m->failed  = t;
            }
            w = images[i].width > w ? images[i].width : w;
            h = images[i].height > h ? images[i].height : h;
        }
        if (w == 0u) continue;
        m->pixels = (uint8_t*)malloc(chain_bytes(w, h));
        if (!m->pixels) {
            m->problem = "out of memory";
            m->failed  = m->images[0] ? m->images[0] : m->images[1];
        } else {
            if (m->color) memcpy(m->pixels, images[0].rgba, (size_t)w * h * 4u);
            else pack_nrm_arm(&images[0], m->images[0] ? m->images[0]->scale : 1.0f, &images[1], m->pixels, w, h);
            build_mips(batch->tables, m, w, h);
            m->flags = m->color ? malphas_albedo_flags(&m->view) : MALPHAS_MAT_FLAG_HAS_NRM_ARM;
        }
        free(images[0].rgba);
        free(images[1].rgba);
    }
}

static uint32_t map_pixels(const ImportMap* m) {
    uint32_t pixels = 0u;
    for (uint32_t i = 0u; i < 2u && !m->problem; ++i) {
        const PalGlbTextureRef* t = m->images[i];
        if (t && t->format == PAL_GLB_IMAGE_PNG) pixels += pal_png_pixels(t->data, t->size);
        if (t && t->format == PAL_GLB_IMAGE_JPEG) pixels += pal_jpeg_pixels(t->data, t->size);
    }
    return pixels;
}

static void fill_color_tables(ImportMaps* im) {
    uint32_t next = 0u;
    for (uint32_t code = 0u; code < 256u; ++code) {
        const float c = (float)code / 255.0f, end = ((float)code + 0.5f) / 255.0f;
        im->linear[code] = (uint16_t)((c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f)) * 65535.0f + 0.5f);
        const float limit = code == 255u ? 1.0f : end <= 0.04045f ? end / 12.92f : powf((end + 0.055f) / 1.055f, 2.4f);
        while (next < 65536u && (float)next <= limit * 65535.0f) im->srgb[next++] = (uint8_t)code;
    }
}

/* Decodes and uploads the list, and gives the materials their bindless slots. */
static const char* upload_maps(MalphasVkRenderer* r, ImportMaps* im, MeshImport* rec, uint64_t free_bytes) {
    const MalphasJobFn job = decode_map_job;
    void* fn = NULL;
    memcpy(&fn, &job, sizeof(fn));
    fill_color_tables(im);
    rec->textures = (PoolTexture*)calloc((size_t)im->count + 1u, sizeof(*rec->textures));
    if (!rec->textures) return "Out of memory";
    for (uint32_t first = 0u, count = 0u; first < im->count; first += count) {
        ImportMapBatch  batch = { im, im->list + first };
        MalphasMtexView views[IMPORT_MAP_BATCH];
        ImportMap*      used[IMPORT_MAP_BATCH];
        uint32_t        n = 0u, pixels = map_pixels(batch.maps);
        for (count = 1u; count < IMPORT_MAP_BATCH && first + count < im->count; ++count) {
            pixels += map_pixels(&batch.maps[count]);
            if (pixels > IMPORT_MAP_PIXELS) break;
        }
        malphas_job_pool_dispatch(fn, &batch, count, 1u);
        for (ImportMap* m = batch.maps; m < batch.maps + count; ++m) {
            if (m->problem) {
                fprintf(stderr, "warn: image %d of the .glb is skipped: %s\n", m->failed->image_index, m->problem);
                if (im->skipped++ == 0u) im->reason = m->problem;
            }
            if (!m->pixels) continue;
            for (uint32_t i = 0u; i < m->view.header.mip_count; ++i) rec->bytes += m->view.mip_sizes[i];
            views[n]  = m->view;
            used[n++] = m;
        }
        PoolTexture* const textures = rec->textures + rec->texture_count;
        const int fits     = rec->bytes <= free_bytes;
        const int uploaded = fits && (n == 0u || malphas_vk_tex_upload(r, views, n, textures) == 0);
        for (uint32_t i = 0u; i < n; ++i) {
            if (uploaded) used[i]->slot = textures[i].slot;
            free(used[i]->pixels);
        }
        if (!uploaded) return fits ? "The texture table or the GPU memory is full" : IMPORT_OVER_BUDGET;
        rec->texture_count += n;
    }
    MalphasGlbInstance* const objects = (MalphasGlbInstance*)(uintptr_t)rec->result.instances_ptr;
    for (uint32_t i = 0u; i < rec->material_count; ++i) {
        ImportMaterial* const material = &rec->materials[i];
        uint32_t* const slots[3] = { &material->maps.albedo_slot, &material->maps.nrm_arm_slot, &material->emission_slot };
        for (uint32_t k = 0u; k < 3u; ++k) {
            if (*slots[k] == MALPHAS_BINDLESS_INVALID_SLOT) continue;
            const ImportMap* m = &im->list[*slots[k]];
            const int lost = m->slot == MALPHAS_BINDLESS_INVALID_SLOT;
            *slots[k] = lost || k == 0u ? m->slot : m->slot | MALPHAS_TEX_SLOT_RAW;
            if (k < 2u) material->maps.flags |= m->flags;
            /* Without its map, the emission would cover the whole object. */
            for (uint32_t o = 0u; lost && k == 2u && o < rec->result.instance_count; ++o) {
                if (objects[o].material == i) objects[o].emissive_strength = 0.0f;
            }
        }
    }
    return NULL;
}

#endif /* MALPHAS_VK_MESH_MAPS_H */
