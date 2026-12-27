#if defined(__linux__) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#endif
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_tex.h"
#include <stdio.h>
#include <string.h>

/* =========================================================================
 * Part 1: Pure C11 MTEX0001 & KTX2 (RGBA8 / BC7 / ASTC 4x4) Parsers
 * ========================================================================= */

#define VK_FMT_RGBA8_UNORM_C       37u
#define VK_FMT_RGBA8_SRGB_C        43u
#define VK_FMT_BC7_UNORM_BLOCK_C   145u
#define VK_FMT_BC7_SRGB_BLOCK_C    146u
#define VK_FMT_ASTC_4X4_UNORM_C    157u
#define VK_FMT_ASTC_4X4_SRGB_C     158u

static int is_valid_mtex_format(uint32_t fmt) {
    return fmt >= MALPHAS_MTEX_FMT_RGBA8_SRGB && fmt <= MALPHAS_MTEX_FMT_ASTC4X4_UNORM;
}

uint64_t malphas_mtex_mip_bytes(uint32_t fmt, uint32_t w, uint32_t h) {
    if (fmt >= MALPHAS_MTEX_FMT_BC7_SRGB && fmt <= MALPHAS_MTEX_FMT_ASTC4X4_UNORM) {
        uint64_t bw = ((uint64_t)w + 3ULL) >> 2u;
        uint64_t bh = ((uint64_t)h + 3ULL) >> 2u;
        return bw * bh * 16ULL;
    }
    return (uint64_t)w * (uint64_t)h * 4ULL;
}

static uint32_t rd_u32_le(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8u) | ((uint32_t)p[2] << 16u) | ((uint32_t)p[3] << 24u);
}

static uint64_t rd_u64_le(const uint8_t* p) {
    return (uint64_t)rd_u32_le(p) | ((uint64_t)rd_u32_le(p + 4u) << 32u);
}

int32_t malphas_ktx2_parse(const uint8_t* data, size_t size, MalphasMtexView* out) {
    static const uint8_t ktx2_id[12] = { 0xABu, 0x4Bu, 0x54u, 0x58u, 0x20u, 0x32u, 0x30u, 0xBBu, 0x0Du, 0x0Au, 0x1Au, 0x0Au };
    if (!data || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (size < 80u) return -4;
    if (memcmp(data, ktx2_id, 12u) != 0) return -2;

    const uint32_t vk_fmt   = rd_u32_le(data + 12u);
    const uint32_t w        = rd_u32_le(data + 20u);
    const uint32_t h        = rd_u32_le(data + 24u);
    const uint32_t depth    = rd_u32_le(data + 28u);
    const uint32_t layers   = rd_u32_le(data + 32u);
    const uint32_t faces    = rd_u32_le(data + 36u);
    uint32_t       mips     = rd_u32_le(data + 40u);
    const uint32_t supercmp = rd_u32_le(data + 44u);
    if (mips == 0u) mips = 1u;
    if (w == 0u || h == 0u || w > MALPHAS_MTEX_MAX_DIM || h > MALPHAS_MTEX_MAX_DIM) return -5;
    if (depth > 1u || layers > 1u || faces > 1u || mips > MALPHAS_MTEX_MAX_MIPS) return -5;
    if (supercmp != 0u) return -7;

    uint32_t mfmt = 0u;
    if (vk_fmt == VK_FMT_RGBA8_SRGB_C)          mfmt = MALPHAS_MTEX_FMT_RGBA8_SRGB;
    else if (vk_fmt == VK_FMT_RGBA8_UNORM_C)    mfmt = MALPHAS_MTEX_FMT_RGBA8_UNORM;
    else if (vk_fmt == VK_FMT_BC7_SRGB_BLOCK_C) mfmt = MALPHAS_MTEX_FMT_BC7_SRGB;
    else if (vk_fmt == VK_FMT_BC7_UNORM_BLOCK_C)mfmt = MALPHAS_MTEX_FMT_BC7_UNORM;
    else if (vk_fmt == VK_FMT_ASTC_4X4_SRGB_C)  mfmt = MALPHAS_MTEX_FMT_ASTC4X4_SRGB;
    else if (vk_fmt == VK_FMT_ASTC_4X4_UNORM_C) mfmt = MALPHAS_MTEX_FMT_ASTC4X4_UNORM;
    else return -6;

    const size_t level_idx_end = 80u + (size_t)mips * 24u;
    if (level_idx_end > size) return -4;

    uint64_t total_mip_bytes = 0ULL;
    uint32_t mw = w, mh = h;
    for (uint32_t m = 0u; m < mips; ++m) {
        const uint8_t* lv = data + 80u + (size_t)m * 24u;
        const uint64_t boff = rd_u64_le(lv + 0u);
        const uint64_t blen = rd_u64_le(lv + 8u);
        const uint64_t expected = malphas_mtex_mip_bytes(mfmt, mw, mh);
        if (blen < expected || boff > (uint64_t)size || blen > (uint64_t)size - boff) return -4;
        out->mip_offsets[m] = boff;
        out->mip_sizes[m]   = expected;
        out->mip_widths[m]  = mw;
        out->mip_heights[m] = mh;
        total_mip_bytes += (expected + 15ULL) & ~15ULL;
        mw = mw > 1u ? (mw >> 1u) : 1u;
        mh = mh > 1u ? (mh >> 1u) : 1u;
    }

    out->header.magic     = MALPHAS_MTEX_MAGIC_U64;
    out->header.version   = MALPHAS_ASSET_VERSION_U32;
    out->header.width     = w;
    out->header.height    = h;
    out->header.mip_count = mips;
    out->header.format    = mfmt;
    out->header.flags     = MALPHAS_MTEX_FLAG_RAW_COLOR;
    out->header.data_size = total_mip_bytes;
    out->mip_data         = data; /* mip_offsets are relative to KTX2 file start */
    return 0;
}

int32_t malphas_mtex_parse(const uint8_t* data, size_t size, MalphasMtexView* out) {
    if (!data || !out) return -1;
    if (size >= 12u && data[0] == 0xABu && data[1] == 0x4Bu && data[2] == 0x54u && data[3] == 0x58u) {
        return malphas_ktx2_parse(data, size, out);
    }
    memset(out, 0, sizeof(*out));
    if (size < sizeof(MtexHeaderC)) return -4;

    MtexHeaderC h;
    memcpy(&h, data, sizeof(h));
    if (h.magic != MALPHAS_MTEX_MAGIC_U64) return -2;
    if (h.version != MALPHAS_ASSET_VERSION_U32) return -3;
    if (h.width == 0u || h.height == 0u || h.width > MALPHAS_MTEX_MAX_DIM || h.height > MALPHAS_MTEX_MAX_DIM) return -5;
    if (h.mip_count == 0u || h.mip_count > MALPHAS_MTEX_MAX_MIPS) return -5;
    if (!is_valid_mtex_format(h.format)) return -6;

    uint64_t off = 0ULL;
    uint32_t mw = h.width;
    uint32_t mh = h.height;
    for (uint32_t m = 0u; m < h.mip_count; ++m) {
        const uint64_t mbytes = malphas_mtex_mip_bytes(h.format, mw, mh);
        out->mip_offsets[m] = off;
        out->mip_sizes[m]   = mbytes;
        out->mip_widths[m]  = mw;
        out->mip_heights[m] = mh;
        off += mbytes;
        mw = mw > 1u ? (mw >> 1u) : 1u;
        mh = mh > 1u ? (mh >> 1u) : 1u;
    }

    if (h.data_size < off || sizeof(MtexHeaderC) + (size_t)off > size) return -4;
    out->header   = h;
    out->mip_data = data + sizeof(MtexHeaderC);
    return 0;
}

/* =========================================================================
 * Part 2: Vulkan 1.3 TLSF Mipmapped Upload + Global Bindless Registration
 * ========================================================================= */

#if !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include "pal_jobs.h"

void malphas_vk_tex_release(MalphasVkRenderer* r, PoolTexture* texture) {
    malphas_vk_bindless_free_texture(r, texture->slot);
    r->destroy_image_view(r->device, texture->view, NULL);
    r->destroy_image(r->device, texture->image, NULL);
    malphas_vram_free(&r->vram, &texture->alloc);
    memset(texture, 0, sizeof(*texture));
}

void malphas_vk_tex_destroy_all(MalphasVkRenderer* r) {
    while (r->pbr_tex_count > 0u) malphas_vk_tex_release(r, &r->pbr_tex[--r->pbr_tex_count]);
}

static int32_t mtex_to_vk_format(uint32_t fmt) {
    if (fmt == MALPHAS_MTEX_FMT_RGBA8_SRGB)    return VK_FORMAT_R8G8B8A8_SRGB;
    if (fmt == MALPHAS_MTEX_FMT_RGBA8_UNORM)   return VK_FORMAT_R8G8B8A8_UNORM;
    if (fmt == MALPHAS_MTEX_FMT_BC7_SRGB)      return (int32_t)VK_FMT_BC7_SRGB_BLOCK_C;
    if (fmt == MALPHAS_MTEX_FMT_BC7_UNORM)     return (int32_t)VK_FMT_BC7_UNORM_BLOCK_C;
    if (fmt == MALPHAS_MTEX_FMT_ASTC4X4_SRGB)  return (int32_t)VK_FMT_ASTC_4X4_SRGB_C;
    if (fmt == MALPHAS_MTEX_FMT_ASTC4X4_UNORM) return (int32_t)VK_FMT_ASTC_4X4_UNORM_C;
    return VK_FORMAT_R8G8B8A8_UNORM;
}

/* Every slot is cleared when it is created, so a larger one costs more than the submits it saves. */
#define MALPHAS_TEX_BATCH_STAGING_BYTES (8ULL * 1024ULL * 1024ULL)

#define MALPHAS_TEX_BATCH_COPIES        512u

typedef struct TexCopy {
    uint8_t*       dst;
    const uint8_t* src;
    size_t         size;
} TexCopy;

/* One slot is filled by the CPU while the GPU copies out of the other. */
typedef struct TexUploadSlot {
    BdaBuffer       staging;
    uint64_t        cap;
    VkCommandBuffer cb;
    VkFence         fence;
    int             submitted;
} TexUploadSlot;

typedef struct TexUploadBatch {
    TexUploadSlot slots[FRAMES_IN_FLIGHT];
    TexCopy       copies[MALPHAS_TEX_BATCH_COPIES];
    uint32_t      copy_count;
    uint32_t      cur;
    uint64_t      used;
    uint32_t      flush_count;
    int           recording;
} TexUploadBatch;

static void tex_copy_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker_id) {
    const TexCopy* copies = (const TexCopy*)ctx;
    (void)worker_id;
    for (uint32_t i = begin; i < end; ++i) memcpy(copies[i].dst, copies[i].src, copies[i].size);
}

static void tex_slot_wait(MalphasVkRenderer* r, TexUploadSlot* slot) {
    if (!slot->submitted) return;
    r->wait_fences(r->device, 1u, &slot->fence, VK_TRUE, UINT64_MAX);
    r->reset_fences(r->device, 1u, &slot->fence);
    slot->submitted = 0;
}

static void tex_batch_flush(MalphasVkRenderer* r, TexUploadBatch* batch) {
    if (!batch->recording) return;
    TexUploadSlot* slot = &batch->slots[batch->cur];
    r->end_cmd_buf(slot->cb);
    if (batch->copy_count > 0u) {
        MalphasJobFn job = tex_copy_job;
        void* fn = NULL;
        memcpy(&fn, &job, sizeof(fn));
        malphas_job_pool_dispatch(fn, batch->copies, batch->copy_count, 1u);
        VkSubmitInfo si;
        memset(&si, 0, sizeof(si));
        si.sType              = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1u;
        si.pCommandBuffers    = &slot->cb;
        slot->submitted = r->queue_submit(r->queue, 1u, &si, slot->fence) == VK_SUCCESS;
        batch->flush_count++;
        batch->cur = (batch->cur + 1u) % FRAMES_IN_FLIGHT;
    }
    batch->used       = 0ULL;
    batch->copy_count = 0u;
    batch->recording  = 0;
}

static int32_t tex_batch_ensure(MalphasVkRenderer* r, TexUploadBatch* batch, uint64_t need_bytes, uint32_t need_copies) {
    if (batch->used + need_bytes > batch->slots[batch->cur].cap || batch->copy_count + need_copies > MALPHAS_TEX_BATCH_COPIES) {
        tex_batch_flush(r, batch);
    }
    TexUploadSlot* slot = &batch->slots[batch->cur];
    if (batch->recording) return 0;
    tex_slot_wait(r, slot);
    const VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, 0u, 0u };
    if (!slot->fence && r->create_fence(r->device, &fci, NULL, &slot->fence) != VK_SUCCESS) return -1;
    if (need_bytes > slot->cap) {
        if (slot->staging.buf) malphas_vk_destroy_bda_buffer(r, &slot->staging);
        const uint64_t alloc_sz = need_bytes > MALPHAS_TEX_BATCH_STAGING_BYTES ? need_bytes : MALPHAS_TEX_BATCH_STAGING_BYTES;
        const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        slot->cap = 0ULL;
        if (malphas_vk_create_bda_buffer_ex(
                r, alloc_sz, VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
                host_vis, host_vis, 1u, &slot->staging) != 0) {
            return -1;
        }
        slot->cap = alloc_sz;
    }
    r->reset_cmd_buf(slot->cb, 0u);
    VkCommandBufferBeginInfo cbbi = {
        VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
    };
    r->begin_cmd_buf(slot->cb, &cbbi);
    batch->recording = 1;
    return 0;
}

/* Uploads record into the command buffers of the frames, so the device has to be idle. */
static void tex_batch_open(const MalphasVkRenderer* r, TexUploadBatch* batch) {
    memset(batch, 0, sizeof(*batch));
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) batch->slots[i].cb = r->cmd_buf[i];
}

static void tex_batch_close(MalphasVkRenderer* r, TexUploadBatch* batch) {
    tex_batch_flush(r, batch);
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
        TexUploadSlot* slot = &batch->slots[i];
        tex_slot_wait(r, slot);
        if (slot->staging.buf) malphas_vk_destroy_bda_buffer(r, &slot->staging);
        if (slot->fence) r->destroy_fence(r->device, slot->fence, NULL);
    }
}

static uint32_t upload_mtex_batched(MalphasVkRenderer* r, TexUploadBatch* batch, const MalphasMtexView* tv, PoolTexture* out) {
    uint64_t mip_rel_off[MALPHAS_MTEX_MAX_MIPS];
    uint64_t tex_bytes = 0ULL;
    for (uint32_t m = 0u; m < tv->header.mip_count; ++m) {
        mip_rel_off[m] = tex_bytes;
        const uint64_t sz = tv->mip_sizes[m] > 0ULL
            ? tv->mip_sizes[m] : malphas_mtex_mip_bytes(tv->header.format, tv->mip_widths[m], tv->mip_heights[m]);
        tex_bytes += (sz + 15ULL) & ~15ULL;
    }
    if (tex_bytes == 0ULL) return MALPHAS_BINDLESS_INVALID_SLOT;

    if (tex_batch_ensure(r, batch, tex_bytes, tv->header.mip_count) != 0) return MALPHAS_BINDLESS_INVALID_SLOT;

    const int32_t vk_fmt = mtex_to_vk_format(tv->header.format);
    const VkFlags usage  = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;

    VkImage          img   = 0;
    MalphasVramAlloc alloc;
    memset(&alloc, 0, sizeof(alloc));
    VkImageView      view  = 0;

    if (malphas_vk_create_image_2d_mips(
            r, tv->header.width, tv->header.height, tv->header.mip_count,
            vk_fmt, usage, VK_IMAGE_ASPECT_COLOR_BIT, &img, &alloc, &view) != 0) {
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }

    const uint32_t slot = malphas_vk_bindless_register_texture(r, view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        r->destroy_image_view(r->device, view, NULL);
        r->destroy_image(r->device, img, NULL);
        malphas_vram_free(&r->vram, &alloc);
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }

    const TexUploadSlot* up = &batch->slots[batch->cur];
    const uint64_t base_off = batch->used;
    for (uint32_t m = 0u; m < tv->header.mip_count; ++m) {
        const uint64_t sz = tv->mip_sizes[m] > 0ULL
            ? tv->mip_sizes[m] : malphas_mtex_mip_bytes(tv->header.format, tv->mip_widths[m], tv->mip_heights[m]);
        batch->copies[batch->copy_count++] = (TexCopy){
            (uint8_t*)up->staging.mapped + base_off + mip_rel_off[m], tv->mip_data + tv->mip_offsets[m], (size_t)sz
        };
    }

    VkImageMemoryBarrier2 b;
    malphas_vk_fill_image_barrier2(
        &b, img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
    );
    b.subresourceRange.levelCount = tv->header.mip_count;
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &b };
    r->cmd_barrier2(up->cb, &dep);

    VkBufferImageCopy copies[MALPHAS_MTEX_MAX_MIPS];
    memset(copies, 0, sizeof(copies));
    for (uint32_t m = 0u; m < tv->header.mip_count; ++m) {
        copies[m].bufferOffset                    = base_off + mip_rel_off[m];
        copies[m].imageSubresource.aspectMask     = VK_IMAGE_ASPECT_COLOR_BIT;
        copies[m].imageSubresource.mipLevel       = m;
        copies[m].imageSubresource.layerCount     = 1u;
        copies[m].imageExtent.width               = tv->mip_widths[m];
        copies[m].imageExtent.height              = tv->mip_heights[m];
        copies[m].imageExtent.depth               = 1u;
    }
    r->cmd_copy_buf_to_img(up->cb, up->staging.buf, img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, tv->header.mip_count, copies);

    malphas_vk_fill_image_barrier2(
        &b, img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    b.subresourceRange.levelCount = tv->header.mip_count;
    r->cmd_barrier2(up->cb, &dep);

    batch->used += tex_bytes;
    *out = (PoolTexture){ img, view, alloc, slot };
    return slot;
}

static uint32_t upload_pack_texture(MalphasVkRenderer* r, TexUploadBatch* batch, const MalphasMtexView* tv) {
    if (!r->pbr_tex || r->pbr_tex_count >= MALPHAS_MAX_PBR_TEXTURES) return MALPHAS_BINDLESS_INVALID_SLOT;
    const uint32_t slot = upload_mtex_batched(r, batch, tv, &r->pbr_tex[r->pbr_tex_count]);
    r->pbr_tex_count += slot != MALPHAS_BINDLESS_INVALID_SLOT;
    return slot;
}

int32_t malphas_vk_tex_upload(MalphasVkRenderer* r, const MalphasMtexView* views, uint32_t count, PoolTexture* out) {
    TexUploadBatch batch;
    uint32_t done = 0u;
    r->device_wait_idle(r->device);
    tex_batch_open(r, &batch);
    while (done < count && upload_mtex_batched(r, &batch, &views[done], &out[done]) != MALPHAS_BINDLESS_INVALID_SLOT) ++done;
    tex_batch_close(r, &batch);
    if (done == count) return 0;
    while (done > 0u) malphas_vk_tex_release(r, &out[--done]);
    return -1;
}

static int emission_slice_parse(const MalphasMpakSlice* sl, MalphasMtexView* tv) {
    return malphas_ktx2_parse(sl->data, (size_t)sl->size, tv) == 0 &&
           (tv->header.format == MALPHAS_MTEX_FMT_RGBA8_SRGB || tv->header.format == MALPHAS_MTEX_FMT_BC7_SRGB ||
            tv->header.format == MALPHAS_MTEX_FMT_ASTC4X4_SRGB);
}

int32_t malphas_vk_tex_check_mpak(const MalphasMpakView* mpak, uint32_t material_count) {
    for (uint32_t m = 0u; mpak && m < material_count && m < MALPHAS_MAX_GPU_MATERIALS; ++m) {
        char path[64];
        MalphasMpakSlice sl;
        MalphasMtexView tv;
        snprintf(path, sizeof(path), "tex/%u_emission.ktx2", m);
        if (malphas_mpak_find_path(mpak, path, &sl) == 0 && !emission_slice_parse(&sl, &tv)) {
            fprintf(stderr, "Cannot load sRGB emission texture %s\n", path);
            return -1;
        }
    }
    return 0;
}

int32_t malphas_vk_tex_load_from_mpak(
    MalphasVkRenderer*    r,
    const MalphasMpakView* mpak,
    uint32_t              material_count,
    GpuMaterialTexInfo16* out_tex_info,
    uint32_t*             emission_slots
) {
    if (!out_tex_info || !emission_slots) return -1;
    memset(emission_slots, 0xff, MALPHAS_MAX_GPU_MATERIALS * sizeof(uint32_t));
    for (uint32_t i = 0u; i < MALPHAS_MAX_GPU_MATERIALS; ++i) {
        out_tex_info[i].albedo_slot  = MALPHAS_BINDLESS_INVALID_SLOT;
        out_tex_info[i].nrm_arm_slot = MALPHAS_BINDLESS_INVALID_SLOT;
        out_tex_info[i].uv_scale     = 2.0f;
        out_tex_info[i].flags        = 0u;
    }
    if (!r || !mpak || !r->device) return 0;

    if (r->device_wait_idle) r->device_wait_idle(r->device);
    malphas_vk_tex_destroy_all(r);

    TexUploadBatch batch;
    tex_batch_open(r, &batch);

    uint32_t loaded_cnt = 0u;
    int bad_emission = 0;
    const uint32_t n = material_count < MALPHAS_MAX_GPU_MATERIALS ? material_count : MALPHAS_MAX_GPU_MATERIALS;
    for (uint32_t m = 0u; m < n; ++m) {
        char path[64];
        MalphasMpakSlice sl;
        MalphasMtexView  tv;

        snprintf(path, sizeof(path), "tex/%u_emission.ktx2", m);
        if (malphas_mpak_find_path(mpak, path, &sl) == 0) {
            if (emission_slice_parse(&sl, &tv)) {
                emission_slots[m] = upload_pack_texture(r, &batch, &tv);
            }
            if (emission_slots[m] == MALPHAS_BINDLESS_INVALID_SLOT) {
                fprintf(stderr, "Cannot load sRGB emission texture %s\n", path);
                bad_emission = 1;
                break;
            }
            loaded_cnt++;
        }

        snprintf(path, sizeof(path), "tex/%u_albedo.ktx2", m);
        int found_alb = (malphas_mpak_find_path(mpak, path, &sl) == 0);
        if (!found_alb) {
            snprintf(path, sizeof(path), "tex/%u_albedo.mtex", m);
            found_alb = (malphas_mpak_find_path(mpak, path, &sl) == 0);
        }
        if (found_alb && malphas_mtex_parse(sl.data, (size_t)sl.size, &tv) == 0) {
            uint32_t slot = upload_pack_texture(r, &batch, &tv);
            if (slot != MALPHAS_BINDLESS_INVALID_SLOT) {
                out_tex_info[m].albedo_slot = slot;
                out_tex_info[m].uv_scale    = (tv.header.flags & 1u) ? 2.0f : 1.0f;
                out_tex_info[m].flags |= malphas_albedo_flags(&tv);
                loaded_cnt++;
            }
        }

        snprintf(path, sizeof(path), "tex/%u_nrm_arm.ktx2", m);
        int found_nrm = (malphas_mpak_find_path(mpak, path, &sl) == 0);
        if (!found_nrm) {
            snprintf(path, sizeof(path), "tex/%u_nrm_arm.mtex", m);
            found_nrm = (malphas_mpak_find_path(mpak, path, &sl) == 0);
        }
        if (found_nrm && malphas_mtex_parse(sl.data, (size_t)sl.size, &tv) == 0) {
            uint32_t slot = upload_pack_texture(r, &batch, &tv);
            if (slot != MALPHAS_BINDLESS_INVALID_SLOT) {
                out_tex_info[m].nrm_arm_slot = slot;
                if ((out_tex_info[m].flags & 1u) == 0u) {
                    out_tex_info[m].uv_scale = (tv.header.flags & 1u) ? 2.0f : 1.0f;
                }
                out_tex_info[m].flags |= 2u;
                loaded_cnt++;
            }
        }
    }
    tex_batch_close(r, &batch);

    if (bad_emission) return -1;

    /* Optional per-material alpha-mask / double-sided / cutoff metadata (uint32_t per material) */
    MalphasMpakSlice fsl;
    if (malphas_mpak_find_path(mpak, "materials_flags.bin", &fsl) == 0 && fsl.size >= 4ULL) {
        const uint32_t fn = (uint32_t)(fsl.size / 4ULL);
        const uint32_t lim = fn < n ? fn : n;
        for (uint32_t m = 0u; m < lim; ++m) {
            uint32_t mf = 0u;
            memcpy(&mf, fsl.data + (size_t)m * 4u, 4u);
            out_tex_info[m].flags |= (mf & ~(3u | MALPHAS_MAT_FLAG_RAW_ALBEDO | MALPHAS_MAT_FLAG_EMPTY_ALPHA));
        }
    }
    if (n >= 6u) {
        for (uint32_t m = n; m < MALPHAS_MAX_GPU_MATERIALS; ++m) {
            out_tex_info[m] = out_tex_info[m % n];
            emission_slots[m] = emission_slots[m % n];
        }
    }
    if (loaded_cnt > 0u) {
        fprintf(stderr, "BINDLESS PBR | uploaded %u mipmapped textures across %u materials (%u GPU submits)\n",
                loaded_cnt, n, batch.flush_count);
    }
    return (int32_t)loaded_cnt;
}

typedef struct UiBlurPushGPU {
    uint32_t src_slot;
    uint32_t dst_slot;
    uint32_t width;
    uint32_t height;
    float    radius_px;
    uint32_t pad0;
} UiBlurPushGPU;
MALPHAS_STATIC_ASSERT(sizeof(UiBlurPushGPU) == 24, "UiBlurPushGPU must be 24 bytes");

void malphas_vk_ui_backdrop_destroy(struct MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->ui_blur_src_slot != MALPHAS_BINDLESS_INVALID_SLOT && r->ui_blur_src_view) {
        malphas_vk_bindless_free_texture(r, r->ui_blur_src_slot);
    }
    if (r->ui_blur_dst_tex_slot != MALPHAS_BINDLESS_INVALID_SLOT && r->ui_blur_dst_view) {
        malphas_vk_bindless_free_texture(r, r->ui_blur_dst_tex_slot);
    }
    if (r->ui_blur_dst_img_slot != MALPHAS_BINDLESS_INVALID_SLOT && r->ui_blur_dst_view) {
        malphas_vk_bindless_free_storage_image(r, r->ui_blur_dst_img_slot);
    }
    r->ui_blur_src_slot     = MALPHAS_BINDLESS_INVALID_SLOT;
    r->ui_blur_dst_tex_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    r->ui_blur_dst_img_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    if (r->ui_blur_src_view) { r->destroy_image_view(r->device, r->ui_blur_src_view, NULL); r->ui_blur_src_view = 0; }
    if (r->ui_blur_src_img)  { r->destroy_image(r->device, r->ui_blur_src_img, NULL); r->ui_blur_src_img = 0; }
    malphas_vram_free(&r->vram, &r->ui_blur_src_alloc);
    if (r->ui_blur_dst_view) { r->destroy_image_view(r->device, r->ui_blur_dst_view, NULL); r->ui_blur_dst_view = 0; }
    if (r->ui_blur_dst_img)  { r->destroy_image(r->device, r->ui_blur_dst_img, NULL); r->ui_blur_dst_img = 0; }
    malphas_vram_free(&r->vram, &r->ui_blur_dst_alloc);
    r->ui_blur_w = 0u;
    r->ui_blur_h = 0u;
}

int32_t malphas_vk_ui_backdrop_create(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) {
    if (!r || fb_w == 0u || fb_h == 0u) return -1;
    malphas_vk_ui_backdrop_destroy(r);
    uint32_t bw = fb_w / 4u; if (bw < 64u) bw = 64u;
    uint32_t bh = fb_h / 4u; if (bh < 64u) bh = 64u;
    if (malphas_vk_create_image_2d(
            r, bw, bh, VK_FORMAT_R8G8B8A8_UNORM,
            VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->ui_blur_src_img, &r->ui_blur_src_alloc, &r->ui_blur_src_view) != 0) {
        return -1;
    }
    if (malphas_vk_create_image_2d(
            r, bw, bh, VK_FORMAT_R8G8B8A8_UNORM,
            VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->ui_blur_dst_img, &r->ui_blur_dst_alloc, &r->ui_blur_dst_view) != 0) {
        malphas_vk_ui_backdrop_destroy(r);
        return -2;
    }
    r->ui_blur_src_slot     = malphas_vk_bindless_register_texture(r, r->ui_blur_src_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    r->ui_blur_dst_tex_slot = malphas_vk_bindless_register_texture(r, r->ui_blur_dst_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    r->ui_blur_dst_img_slot = malphas_vk_bindless_register_storage_image(r, r->ui_blur_dst_view);
    if (r->ui_blur_src_slot == MALPHAS_BINDLESS_INVALID_SLOT ||
        r->ui_blur_dst_tex_slot == MALPHAS_BINDLESS_INVALID_SLOT ||
        r->ui_blur_dst_img_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_ui_backdrop_destroy(r);
        return -3;
    }
    r->ui_blur_w = bw;
    r->ui_blur_h = bh;
    return 0;
}

uint32_t malphas_vk_ui_backdrop_record(struct MalphasVkRenderer* r, void* cb_ptr, uint64_t swap_image) {
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    if (!r || !cb || !swap_image || !r->swap_can_transfer_src || !r->cmd_blit_img ||
        !r->ui_blur_pipe || !r->ui_blur_src_img || !r->ui_blur_dst_img ||
        r->ui_blur_w == 0u || r->ui_blur_h == 0u) {
        return UINT32_MAX;
    }

    VkImageMemoryBarrier2 b0[2];
    malphas_vk_fill_image_barrier2(
        &b0[0], (VkImage)swap_image, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
        VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b0[1], r->ui_blur_src_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
    );
    VkDependencyInfo d0 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 2u, b0 };
    r->cmd_barrier2(cb, &d0);

    VkImageBlit bl;
    memset(&bl, 0, sizeof(bl));
    bl.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    bl.srcSubresource.layerCount = 1u;
    bl.srcOffsets[1].x = (int32_t)r->width;
    bl.srcOffsets[1].y = (int32_t)r->height;
    bl.srcOffsets[1].z = 1;
    bl.dstSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    bl.dstSubresource.layerCount = 1u;
    bl.dstOffsets[1].x = (int32_t)r->ui_blur_w;
    bl.dstOffsets[1].y = (int32_t)r->ui_blur_h;
    bl.dstOffsets[1].z = 1;
    r->cmd_blit_img(cb, (VkImage)swap_image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                    r->ui_blur_src_img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1u, &bl, VK_FILTER_LINEAR);

    VkImageMemoryBarrier2 b1[3];
    malphas_vk_fill_image_barrier2(
        &b1[0], (VkImage)swap_image, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
        VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b1[1], r->ui_blur_src_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b1[2], r->ui_blur_dst_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_GENERAL
    );
    VkDependencyInfo d1 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 3u, b1 };
    r->cmd_barrier2(cb, &d1);

    UiBlurPushGPU bpc = { r->ui_blur_src_slot, r->ui_blur_dst_img_slot, r->ui_blur_w, r->ui_blur_h, 2.2f, 0u };
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->ui_blur_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->ui_blur_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->ui_blur_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(bpc), &bpc);
    r->cmd_dispatch(cb, (r->ui_blur_w + 7u) / 8u, (r->ui_blur_h + 7u) / 8u, 1u);

    VkImageMemoryBarrier2 b2;
    malphas_vk_fill_image_barrier2(
        &b2, r->ui_blur_dst_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    VkDependencyInfo d2 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &b2 };
    r->cmd_barrier2(cb, &d2);
    return r->ui_blur_dst_tex_slot;
}

#else

int32_t malphas_vk_tex_load_from_mpak(
    struct MalphasVkRenderer* r,
    const MalphasMpakView*    mpak,
    uint32_t                  material_count,
    GpuMaterialTexInfo16*     out_tex_info,
    uint32_t*                 emission_slots
) {
    (void)r; (void)mpak; (void)material_count;
    if (!emission_slots) return -1;
    memset(emission_slots, 0xff, MALPHAS_MAX_GPU_MATERIALS * sizeof(uint32_t));
    if (out_tex_info) {
        for (uint32_t i = 0u; i < MALPHAS_MAX_GPU_MATERIALS; ++i) {
            out_tex_info[i].albedo_slot  = UINT32_MAX;
            out_tex_info[i].nrm_arm_slot = UINT32_MAX;
            out_tex_info[i].uv_scale     = 2.0f;
            out_tex_info[i].flags        = 0u;
        }
    }
    return 0;
}

void malphas_vk_tex_destroy_all(struct MalphasVkRenderer* r) { (void)r; }
int32_t  malphas_vk_ui_backdrop_create(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) { (void)r; (void)fb_w; (void)fb_h; return 0; }
void     malphas_vk_ui_backdrop_destroy(struct MalphasVkRenderer* r) { (void)r; }
uint32_t malphas_vk_ui_backdrop_record(struct MalphasVkRenderer* r, void* cb_ptr, uint64_t swap_image) { (void)r; (void)cb_ptr; (void)swap_image; return UINT32_MAX; }

#endif /* !MALPHAS_RG_STANDALONE */
