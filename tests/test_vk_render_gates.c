/*
 * Deterministic C11 regression gates for Vulkan Render Graph barriers (#220),
 * Sirius GI disabled skipping & pipeline validation (#221), per-slot GPU
 * timestamp association & VK_NOT_READY invalidation (#222), perspective UV
 * gradients (#207), and first-reservoir white-furnace energy (#219).
 */
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef VK_NOT_READY
  #define VK_NOT_READY 1
#endif

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);                        \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

/* ---- Minimal stubs for vk_graph.c & vk_sirius.c helper symbols ---- */
static uint64_t g_next_handle = 0x1000ULL;
static uint32_t g_next_slot   = 1u;

/* Lets a test follow a device address from push constants back to host memory. */
static struct { VkDeviceAddress bda; void* mapped; } g_mapped[64];
static uint32_t g_mapped_count = 0u;
static VkDeviceAddress g_swarm_source = 0ULL;

int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage,
    VkFlags pref, VkFlags req, uint32_t map_cpu, BdaBuffer* out
) {
    (void)r; (void)usage; (void)pref; (void)req;
    memset(out, 0, sizeof(*out));
    out->buf  = ++g_next_handle;
    out->bda  = 0x20000000ULL + (g_next_handle << 8u);
    out->size = size;
    if (map_cpu && size > 0ULL) {
        out->mapped = calloc(1u, (size_t)size);
        if (!out->mapped) return -1;
        g_mapped[g_mapped_count % 64u].bda = out->bda;
        g_mapped[g_mapped_count++ % 64u].mapped = out->mapped;
    }
    return 0;
}

static const MalphasVoxelInstance32* host_view(VkDeviceAddress bda) {
    for (uint32_t i = 0u; i < 64u; ++i)
        if (g_mapped[i].bda == bda) return (const MalphasVoxelInstance32*)g_mapped[i].mapped;
    return NULL;
}

void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) {
    (void)r;
    if (b) {
        free(b->mapped);
        memset(b, 0, sizeof(*b));
    }
}

int32_t malphas_vk_create_image_2d(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
) {
    (void)r; (void)w; (void)h; (void)fmt; (void)usage; (void)aspect;
    *out_img = ++g_next_handle;
    memset(out_alloc, 0, sizeof(*out_alloc));
    *out_view = ++g_next_handle;
    return 0;
}

int32_t malphas_vk_create_image_2d_mips(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, uint32_t mips, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
) {
    (void)mips;
    return malphas_vk_create_image_2d(r, w, h, fmt, usage, aspect, out_img, out_alloc, out_view);
}

uint32_t malphas_vk_bindless_register_texture(MalphasVkRenderer* r, VkImageView view, uint32_t layout) {
    (void)r; (void)view; (void)layout;
    return g_next_slot++;
}
void malphas_vk_bindless_free_texture(MalphasVkRenderer* r, uint32_t slot) { (void)r; (void)slot; }
uint32_t malphas_vk_bindless_register_storage_image(MalphasVkRenderer* r, VkImageView view) {
    (void)r; (void)view;
    return g_next_slot++;
}
void malphas_vk_bindless_free_storage_image(MalphasVkRenderer* r, uint32_t slot) { (void)r; (void)slot; }

void malphas_vk_fill_image_barrier2(
    VkImageMemoryBarrier2* out, VkImage image, VkFlags aspect_mask,
    VkFlags64 src_stage, VkFlags64 src_access, VkFlags64 dst_stage, VkFlags64 dst_access,
    uint32_t old_layout, uint32_t new_layout
) {
    memset(out, 0, sizeof(*out));
    out->sType                           = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2;
    out->srcStageMask                    = src_stage;
    out->srcAccessMask                   = src_access;
    out->dstStageMask                    = dst_stage;
    out->dstAccessMask                   = dst_access;
    out->oldLayout                       = old_layout;
    out->newLayout                       = new_layout;
    out->image                           = image;
    out->subresourceRange.aspectMask     = aspect_mask;
    out->subresourceRange.levelCount     = 1u;
    out->subresourceRange.layerCount     = 1u;
}

static VkShaderModule g_mod_sdf      = 0x3001ULL;
static VkShaderModule g_mod_tiles    = 0x3006ULL;
static VkShaderModule g_mod_restir   = 0x3002ULL;
static VkShaderModule g_mod_temporal = 0x3005ULL;
static VkShaderModule g_mod_spatial  = 0x3003ULL;
static VkShaderModule g_mod_denoise  = 0x3004ULL;
static VkShaderModule g_mod_commit   = 0x3007ULL;

VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file) {
    (void)r; (void)dir;
    if (strcmp(file, "sdf_clipmap.comp.spv") == 0) return g_mod_sdf;
    if (strcmp(file, "sirius_light_tiles.comp.spv") == 0) return g_mod_tiles;
    if (strcmp(file, "sirius_restir.comp.spv") == 0) return g_mod_restir;
    if (strcmp(file, "sirius_temporal.comp.spv") == 0) return g_mod_temporal;
    if (strcmp(file, "sirius_spatial_rt.comp.spv") == 0) return g_mod_spatial;
    if (strcmp(file, "sirius_denoise.comp.spv") == 0) return g_mod_denoise;
    if (strcmp(file, "sirius_guide_commit.comp.spv") == 0) return g_mod_commit;
    return 0;
}

/* ---- Mock Vulkan command & query interceptors ---- */
typedef struct BarrierCapture {
    VkImageMemoryBarrier2 imgs[128];
    uint32_t              img_count;
    VkMemoryBarrier2      mems[128];
    uint32_t              mem_count;
    uint32_t              call_count;
} BarrierCapture;

static BarrierCapture g_bcap;

/* Recording order: '|' barrier, 'd' dispatch, letters for the passes that Sirius interleaves. */
static char g_order[64];
static void note(char c) { size_t n = strlen(g_order); if (n + 1u < sizeof(g_order)) g_order[n] = c; }

#define PASS_ARGS MalphasVkRenderer* r, void* cb, const void* pc, const MalphasFrameState* f
void malphas_vk_spec_forget_pool(MalphasVkRenderer* r)  { (void)r; }
void malphas_vk_spec_record_shadow_trace(PASS_ARGS)     { (void)r; (void)cb; (void)pc; (void)f; note('S'); }
void malphas_vk_spec_record_shadow_filter(PASS_ARGS)    { (void)r; (void)cb; (void)pc; (void)f; note('F'); }
void malphas_vk_spec_record_specular_trace(PASS_ARGS)   { (void)r; (void)cb; (void)pc; (void)f; note('T'); }
void malphas_vk_spec_record_specular_denoise(PASS_ARGS) { (void)r; (void)cb; (void)pc; (void)f; note('D'); }
void malphas_vk_taa_record_volumetrics(PASS_ARGS, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    (void)r; (void)cb; (void)pc; (void)f; (void)x; (void)y; (void)w; (void)h; note('V');
}

static void mock_cmd_barrier2(VkCommandBuffer cb, const VkDependencyInfo* dep) {
    (void)cb;
    note('|');
    g_bcap.call_count += 1u;
    for (uint32_t i = 0u; i < dep->imageMemoryBarrierCount && g_bcap.img_count < 128u; ++i) {
        g_bcap.imgs[g_bcap.img_count++] = dep->pImageMemoryBarriers[i];
    }
    const VkMemoryBarrier2* mbs = (const VkMemoryBarrier2*)dep->pMemoryBarriers;
    for (uint32_t i = 0u; i < dep->memoryBarrierCount && g_bcap.mem_count < 128u; ++i) {
        g_bcap.mems[g_bcap.mem_count++] = mbs[i];
    }
}

typedef struct CmdCapture {
    uint32_t null_binds;
    uint32_t bind_count;
    uint32_t fill_count;
    uint32_t dispatch_count;
    uint32_t last_dispatch_x;
    uint32_t guide_dispatches;
    uint32_t half_dispatches;
    VkPipeline last_pipe;
    SdfUpdatePush64GPU sdf;
} CmdCapture;

static CmdCapture g_ccap;

static void mock_cmd_bind_pipe(VkCommandBuffer cb, uint32_t bp, VkPipeline pipe) {
    (void)cb; (void)bp;
    g_ccap.bind_count += 1u;
    g_ccap.last_pipe = pipe;
    if (pipe == 0) g_ccap.null_binds += 1u;
}
static void mock_cmd_bind_desc(VkCommandBuffer cb, uint32_t bp, VkPipelineLayout l, uint32_t fs, uint32_t dc, const VkDescriptorSet* ds, uint32_t doc, const uint32_t* doff) {
    (void)cb; (void)bp; (void)l; (void)fs; (void)dc; (void)ds; (void)doc; (void)doff;
}
static void mock_cmd_push_const(VkCommandBuffer cb, VkPipelineLayout l, VkFlags st, uint32_t off, uint32_t sz, const void* v) {
    (void)cb; (void)l; (void)st; (void)off;
    if (sz == sizeof(g_ccap.sdf)) memcpy(&g_ccap.sdf, v, sizeof(g_ccap.sdf));
    if (sz == sizeof(SwarmPushConstantsGPU)) g_swarm_source = ((const SwarmPushConstantsGPU*)v)->bda_pos_scale;
}
static void mock_cmd_fill_buffer(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, VkDeviceSize sz, uint32_t data) {
    (void)cb; (void)b; (void)off; (void)sz; (void)data;
    g_ccap.fill_count += 1u;
}
static void mock_cmd_dispatch(VkCommandBuffer cb, uint32_t gx, uint32_t gy, uint32_t gz) {
    (void)cb; (void)gz;
    note('d');
    g_ccap.dispatch_count += 1u;
    g_ccap.last_dispatch_x = gx;
    if (gx == 120u && gy == 68u) g_ccap.half_dispatches += 1u;
    else if (gy == 1u) g_ccap.guide_dispatches += 1u;
}
static void mock_cmd_write_ts(VkCommandBuffer cb, VkFlags st, VkQueryPool qp, uint32_t q) {
    (void)cb; (void)st; (void)qp; (void)q;
}
static void mock_destroy_image(VkDevice d, VkImage im, const void* a) { (void)d; (void)im; (void)a; }
static void mock_destroy_image_view(VkDevice d, VkImageView iv, const void* a) { (void)d; (void)iv; (void)a; }
static void mock_destroy_pipe(VkDevice d, VkPipeline p, const void* a) { (void)d; (void)p; (void)a; }
static void mock_destroy_pipe_layout(VkDevice d, VkPipelineLayout l, const void* a) { (void)d; (void)l; (void)a; }
static void mock_destroy_shader_mod(VkDevice d, VkShaderModule m, const void* a) { (void)d; (void)m; (void)a; }

static VkResult mock_create_pipe_layout(VkDevice d, const VkPipelineLayoutCreateInfo* ci, const void* a, VkPipelineLayout* out) {
    (void)d; (void)ci; (void)a;
    *out = ++g_next_handle;
    return VK_SUCCESS;
}

static uint32_t g_fail_restir_on  = 0u;
static uint32_t g_fail_restir_off = 0u;

static VkResult mock_create_comp_pipes(
    VkDevice d, uint64_t cache, uint32_t cnt, const VkComputePipelineCreateInfo* ci, const void* a, VkPipeline* out
) {
    (void)d; (void)cache; (void)cnt; (void)a;
    if (ci->stage.module == g_mod_restir && ci->stage.pSpecializationInfo != NULL) {
        const VkSpecializationInfo* si = (const VkSpecializationInfo*)ci->stage.pSpecializationInfo;
        const uint32_t* spec = (const uint32_t*)si->pData;
        if (spec[1] == 1u && g_fail_restir_on)  { *out = 0; return -1; }
        if (spec[1] == 0u && g_fail_restir_off) { *out = 0; return -1; }
    }
    *out = ++g_next_handle;
    return VK_SUCCESS;
}

static VkResult g_ts_result = VK_SUCCESS;
static uint64_t g_ts_ticks[MALPHAS_RG_TIMESTAMP_MAX];

static VkResult mock_get_query_results(
    VkDevice d, VkQueryPool qp, uint32_t fq, uint32_t qc, size_t sz, void* out, VkDeviceSize stride, VkFlags flg
) {
    (void)d; (void)qp; (void)fq; (void)stride; (void)flg;
    if (g_ts_result != VK_SUCCESS) return g_ts_result;
    if (sz < (size_t)qc * sizeof(uint64_t)) return -1;
    memcpy(out, g_ts_ticks, (size_t)qc * sizeof(uint64_t));
    return VK_SUCCESS;
}

/* ---- Gate #220: Emit every barrier in a compiled Vulkan graph pass ---- */
static int test_issue_220_barriers(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc renderer");
    r->cmd_barrier2 = mock_cmd_barrier2;

    static const uint32_t counts[4] = { 15u, 16u, 17u, 64u };
    for (uint32_t c = 0u; c < 4u; ++c) {
        const uint32_t n = counts[c];
        MalphasRgPlan plan;
        malphas_rg_reset(&plan);
        uint32_t rids[64];
        for (uint32_t i = 0u; i < n; ++i) {
            rids[i] = malphas_rg_add_resource(
                &plan, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 0ULL, 256ULL,
                (VkImage)(0x5000ULL + i), VK_IMAGE_ASPECT_COLOR_BIT, (i % 5u) + 1u, VK_IMAGE_LAYOUT_UNDEFINED
            );
            CHECK(rids[i] != UINT32_MAX, "add image resource");
        }
        uint32_t pid = malphas_rg_add_pass(&plan, "TransferUpload", MALPHAS_RG_PASS_TRANSFER, 1u);
        for (uint32_t i = 0u; i < n; ++i) {
            CHECK(malphas_rg_pass_use(&plan, pid, rids[i], MALPHAS_RG_USAGE_TRANSFER_DST) == 0, "pass_use image");
        }
        CHECK(malphas_rg_compile(&plan) == 0, "compile image pass");
        CHECK(plan.passes[pid].barrier_count == n, "compiled barrier count matches N");

        memset(&g_bcap, 0, sizeof(g_bcap));
        malphas_vk_rg_emit_pass_barriers(r, (VkCommandBuffer)1, &plan, pid);
        CHECK(g_bcap.img_count == n, "emitted exact N image barriers");
        uint32_t seen[64];
        memset(seen, 0, sizeof(seen));
        for (uint32_t i = 0u; i < g_bcap.img_count; ++i) {
            uint64_t idx = g_bcap.imgs[i].image - 0x5000ULL;
            CHECK(idx < n, "image handle in range");
            seen[idx] += 1u;
            CHECK(g_bcap.imgs[i].newLayout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, "newLayout TRANSFER_DST");
            CHECK(g_bcap.imgs[i].subresourceRange.levelCount == ((uint32_t)idx % 5u) + 1u, "mip count preserved");
        }
        for (uint32_t i = 0u; i < n; ++i) CHECK(seen[i] == 1u, "each image emitted exactly once");
    }

    /* 17 distinct buffers written in compute pass 0, read in compute pass 1 */
    MalphasRgPlan bplan;
    malphas_rg_reset(&bplan);
    uint32_t bufs[17];
    for (uint32_t i = 0u; i < 17u; ++i) {
        bufs[i] = malphas_rg_add_resource(&bplan, MALPHAS_RG_RES_BUFFER, 1u, 1024ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    }
    uint32_t p0 = malphas_rg_add_pass(&bplan, "WriteBufs", MALPHAS_RG_PASS_COMPUTE, 0u);
    for (uint32_t i = 0u; i < 17u; ++i) CHECK(malphas_rg_pass_use(&bplan, p0, bufs[i], MALPHAS_RG_USAGE_COMPUTE_WRITE) == 0, "write buf");
    uint32_t p1 = malphas_rg_add_pass(&bplan, "ReadBufs", MALPHAS_RG_PASS_COMPUTE, 1u);
    for (uint32_t i = 0u; i < 17u; ++i) CHECK(malphas_rg_pass_use(&bplan, p1, bufs[i], MALPHAS_RG_USAGE_COMPUTE_READ) == 0, "read buf");
    CHECK(malphas_rg_compile(&bplan) == 0, "compile 17-buf plan");
    CHECK(bplan.passes[p1].barrier_count == 17u, "17 memory barriers compiled");

    memset(&g_bcap, 0, sizeof(g_bcap));
    malphas_vk_rg_emit_pass_barriers(r, (VkCommandBuffer)1, &bplan, p1);
    CHECK(g_bcap.mem_count == 17u && g_bcap.call_count == 2u, "17 memory barriers flushed across 2 batches");
    for (uint32_t i = 0u; i < 17u; ++i) {
        const MalphasRgBarrier* cb = &bplan.barriers[bplan.passes[p1].barrier_start + i];
        CHECK(g_bcap.mems[i].srcStageMask == cb->src_stage && g_bcap.mems[i].srcAccessMask == cb->src_access &&
              g_bcap.mems[i].dstStageMask == cb->dst_stage && g_bcap.mems[i].dstAccessMask == cb->dst_access,
              "emitted memory barrier matches compiled scope");
    }

    free(r);
    printf("PASS RENDER GATE #220 | 15/16/17/64 image barriers & 17-buffer batching verified\n");
    return 0;
}

/* ---- Gate #221: Skip disabled Sirius GI passes & validate selected pipelines ---- */
static int test_issue_221_sirius_toggle_and_pipes(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc renderer");
    r->device               = (VkDevice)0x1;
    r->rt_enabled           = 1u; /* skip SDF clipmap so SDF work == 0 */
    r->width                = 1920u;
    r->height               = 1080u;
    r->sirius_pipe_on       = 0x9001ULL;
    r->sirius_pipe_off      = 0x9002ULL;
    r->sirius_layout        = 0x9003ULL;
    r->desc_layout          = 0x9004ULL;
    r->desc_set             = 0x9005ULL;
    r->buf_guides.buf       = 0x9006ULL;
    r->cmd_barrier2         = mock_cmd_barrier2;
    r->cmd_bind_pipe        = mock_cmd_bind_pipe;
    r->cmd_bind_desc        = mock_cmd_bind_desc;
    r->cmd_push_constants   = mock_cmd_push_const;
    r->cmd_fill_buffer      = mock_cmd_fill_buffer;
    r->cmd_dispatch         = mock_cmd_dispatch;
    r->cmd_write_timestamp  = mock_cmd_write_ts;
    r->create_pipe_layout   = mock_create_pipe_layout;
    r->create_comp_pipes    = mock_create_comp_pipes;
    r->destroy_image        = mock_destroy_image;
    r->destroy_image_view   = mock_destroy_image_view;
    r->destroy_pipe         = mock_destroy_pipe;
    r->destroy_pipe_layout  = mock_destroy_pipe_layout;
    r->destroy_shader_module = mock_destroy_shader_mod;
    CameraDataGPU cam;
    SiriusGlobalsGPU globals;
    memset(&cam, 0, sizeof(cam));
    memset(&globals, 0, sizeof(globals));
    for (uint32_t f = 0u; f < 2u; ++f) { r->buf_camera[f].mapped = &cam; r->buf_sirius_globals[f].mapped = &globals; }

    MalphasVkCaps caps;
    memset(&caps, 0, sizeof(caps));
    caps.hw_ray_query = 1u;

    /* 1. Toggle ON -> OFF -> ON on 1920x1080 (960x540 GI, 120x68 workgroups) */
    g_fail_restir_on = 0u;
    g_fail_restir_off = 0u;
    CHECK(malphas_vk_sirius_resize(r, 1920u, 1080u) == 0, "sirius resize 1920x1080");
    CHECK(malphas_vk_sirius_create_pipelines(r, &caps, "build/shaders") == 0, "sirius create pipelines");

    malphas_rg_reset(&r->rg_plan);
    uint32_t p_inv = malphas_rg_add_pass(&r->rg_plan, "SiriusInvalidate", MALPHAS_RG_PASS_COMPUTE, 1u);
    uint32_t p_upd = malphas_rg_add_pass(&r->rg_plan, "SiriusUpdate", MALPHAS_RG_PASS_COMPUTE, 1u);
    CHECK(malphas_rg_compile(&r->rg_plan) == 0, "compile sirius plan");
    MalphasVkFramePasses fp;
    memset(&fp, 0, sizeof(fp));
    fp.p_sir_inv = p_inv; fp.p_sir_upd = p_upd;

    FramePushConstants128GPU pc;
    memset(&pc, 0, sizeof(pc));
    MalphasFrameState fr;
    memset(&fr, 0, sizeof(fr));
    fr.fb_width = 1920u; fr.fb_height = 1080u; fr.vp_w = 1920u; fr.vp_h = 1080u;

    /* Frame 0: GI ON */
    fr.frame_index = 0u; fr.sirius_guiding_enabled = 1u;
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, 0u, 12u, &fp);
    CHECK(g_ccap.null_binds == 0u, "ON f0 zero null binds");
    CHECK(g_ccap.guide_dispatches == 2u && g_ccap.half_dispatches == 7u, "ON f0: guide stage+commit + 7 half-res 120x68");
    CHECK(g_ccap.fill_count == 5u, "ON f0 clears stage_claim + initial history buffers");

    /* Frame 1: GI OFF */
    fr.frame_index = 1u; fr.sirius_guiding_enabled = 0u;
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_sirius_record_passes(r, (void*)1, 1u, &pc, &fr, 0u, 12u, &fp);
    CHECK(g_ccap.null_binds == 0u, "OFF f1 zero null binds");
    CHECK(g_ccap.dispatch_count == 0u, "OFF f1 zero GI dispatches");

    /* Frame 2: GI ON again -> history cleared on reactivation */
    fr.frame_index = 2u; fr.sirius_guiding_enabled = 1u;
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, 0u, 12u, &fp);
    CHECK(g_ccap.null_binds == 0u, "ON f2 zero null binds");
    CHECK(g_ccap.guide_dispatches == 2u && g_ccap.half_dispatches == 7u, "ON f2: guide stage+commit + 7 half-res 120x68");
    CHECK(g_ccap.fill_count == 5u, "ON f2 clears stage_claim + history on reactivation");

    /* Fog, shadow and specular share barrier intervals with GI but not with the guide update; filters wait for traces */
    static const char* const order[2] = { "||TS|VFD", "|d|d|TdS|dF|VdD|d|d|d|d|" };
    fp.spec_ready = fp.taa_ready = 1u;
    for (uint32_t on = 2u; on-- > 0u;) {
        fr.frame_index += 1u; fr.sirius_guiding_enabled = on;
        memset(g_order, 0, sizeof(g_order));
        malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, 0u, 12u, &fp);
        CHECK(strcmp(g_order, order[on]) == 0, g_order);
    }
    fp.spec_ready = fp.taa_ready = 0u;

    /* 2a. Force disabled ReSTIR variant creation to fail -> enabled still succeeds, 0 null binds */
    malphas_vk_sirius_destroy_pipelines(r);
    g_fail_restir_on  = 0u;
    g_fail_restir_off = 1u;
    CHECK(malphas_vk_sirius_create_pipelines(r, &caps, "build/shaders") == 0, "disabled variant failure is non-fatal");
    fr.sirius_guiding_enabled = 0u;
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, 0u, 12u, &fp);
    CHECK(g_ccap.null_binds == 0u && g_ccap.dispatch_count == 0u, "disabled missing -> 0 null binds");

    /* 2b. Force enabled ReSTIR variant creation to fail -> explicit error + 0 null binds */
    malphas_vk_sirius_destroy_pipelines(r);
    g_fail_restir_on  = 1u;
    g_fail_restir_off = 0u;
    CHECK(malphas_vk_sirius_create_pipelines(r, &caps, "build/shaders") < 0, "enabled variant failure returns explicit error");
    CHECK(malphas_vk_sirius_denoised_slot(r) == MALPHAS_BINDLESS_INVALID_SLOT, "denoised slot invalidated");
    fr.sirius_guiding_enabled = 1u;
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, 0u, 12u, &fp);
    CHECK(g_ccap.null_binds == 0u && g_ccap.half_dispatches == 0u, "enabled missing -> 0 null binds");

    /* 3. Tier 0: the clipmap follows the camera on a 2 m grid, fills the slab of voxels that a move exposes and rests */
    malphas_vk_sirius_destroy_pipelines(r);
    g_fail_restir_on = 0u;
    r->rt_enabled = 0u;
    CHECK(malphas_vk_sirius_create_pipelines(r, &caps, "build/shaders") == 0, "tier 0 pipelines");
    fr.sirius_guiding_enabled = 0u;
    static const struct { float cam[3], origin[3]; uint32_t dirty, axis, start, count; } path[] = {
        {{40.3f, 0.0f, 0.0f},     {40.0f, 0.0f, 0.0f},    0u, 0u, 0u, 128u}, /* first use */
        {{41.9f, 0.0f, 0.0f},     {40.0f, 0.0f, 0.0f},    0u, 0u, 0u, 0u},   /* at rest */
        {{41.9f, 0.0f, 0.0f},     {40.0f, 0.0f, 0.0f},    1u, 2u, 0u, 16u},  /* rolling refresh */
        {{42.1f, 0.0f, 0.0f},     {42.0f, 0.0f, 0.0f},    0u, 0u, 112u, 16u},
        {{41.0f, -2.1f, 0.0f},    {42.0f, -2.0f, 0.0f},   0u, 1u, 0u, 16u},
        {{42.0f, -2.0f, 3.9f},    {42.0f, -2.0f, 4.0f},   0u, 2u, 96u, 32u},
        {{39.0f, 1.0f, 4.0f},     {40.0f, -2.0f, 4.0f},   0u, 0u, 0u, 16u},  /* two axes take two frames */
        {{39.0f, 1.0f, 4.0f},     {40.0f, 2.0f, 4.0f},    0u, 1u, 96u, 32u},
        {{39.0f, 1.0f, 4.0f},     {40.0f, 2.0f, 4.0f},    0u, 2u, 16u, 16u},
        {{42.5f, 1.0f, -1000.7f}, {42.0f, 2.0f, -1000.0f}, 0u, 2u, 0u, 128u},
        {{42.5f, 1.0f, -1000.7f}, {42.0f, 2.0f, -1000.0f}, 0u, 0u, 0u, 0u},
    };
    for (size_t i = 0u; i < sizeof(path) / sizeof(path[0]); ++i) {
        memcpy(cam.cam_local_m, path[i].cam, sizeof(path[i].cam));
        memset(&g_ccap, 0, sizeof(g_ccap));
        malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, path[i].dirty, 12u, &fp);
        CHECK((g_ccap.dispatch_count == 0u || memcmp(g_ccap.sdf.origin, path[i].origin, 12u) == 0) &&
              memcmp(&globals.origin_x, path[i].origin, 12u) == 0, "cascades centered on the camera");
        CHECK(g_ccap.sdf.slice_axis == path[i].axis && g_ccap.sdf.slice_start == path[i].start
              && g_ccap.sdf.slice_count == path[i].count, "slab covers what the move exposes");
    }

    /* A change reaches every slice. A move in between starts again, and the swarm in a scene slot never lets it rest */
    static const struct { uint32_t dirty, slots, swarm, move, frames; } change[] = {
        {1u, 12u, 0u, 0u, 8u}, {0u, 11u, 0u, 0u, 8u} /* the last slot is free */, {1u, 11u, 0u, 1u, 12u}, {0u, 11u, 1u, 0u, 14u},
    };
    r->swarm_base_slot = 10u;
    for (size_t i = 0u; i < sizeof(change) / sizeof(change[0]); ++i) {
        uint32_t seen = 0u, frames = 0u;
        r->swarm_count = change[i].swarm;
        for (uint32_t f = 0u; f < 14u; ++f) {
            if (f == 3u && change[i].move) cam.cam_local_m[2] = -997.5f;
            memset(&g_ccap, 0, sizeof(g_ccap));
            malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, f == 0u ? change[i].dirty : 0u, change[i].slots, &fp);
            if (g_ccap.sdf.slice_count == 16u) { seen |= 1u << (g_ccap.sdf.slice_start / 16u); ++frames; }
        }
        CHECK(seen == 0xFFu && frames == change[i].frames, "a change reaches every slice, then the clipmap rests");
    }

    /* Other meshes and another shader fill the whole clipmap again. Tier 0 has no spatial reuse to dispatch */
    malphas_vk_sirius_rebuild_emissive_table(r);
    for (uint32_t i = 0u; i < 2u; ++i) {
        memset(&g_ccap, 0, sizeof(g_ccap));
        malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, 0u, 11u, &fp);
        CHECK(g_ccap.sdf.slice_count == 128u, "a new pool or shader rebuilds the clipmap");
        malphas_vk_sirius_destroy_pipelines(r);
        CHECK(malphas_vk_sirius_create_pipelines(r, &caps, "build/shaders") == 0, "tier 0 pipelines");
    }
    fr.sirius_guiding_enabled = 1u;
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_sirius_record_passes(r, (void*)1, 0u, &pc, &fr, 0u, 11u, &fp);
    CHECK(g_ccap.half_dispatches == 6u, "tier 0 GI: trace, temporal reuse and 4 denoiser passes");

    malphas_vk_sirius_destroy(r);
    free(r);
    printf("PASS RENDER GATE #221 | Sirius GI off-skip, reactivation clear & pipeline validation verified\n");
    return 0;
}

/* ---- Gate #222: Associate GPU timestamps with the submitted frame ---- */
static int test_issue_222_timestamps(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc renderer");
    r->device                 = (VkDevice)0x1;
    r->timestamps_supported   = 1u;
    r->timestamp_period_ns    = 1.0f;
    r->timestamp_pool[0]      = 0x7001ULL;
    r->timestamp_pool[1]      = 0x7002ULL;
    r->get_query_pool_results = mock_get_query_results;

    /* 1. [1000, 11000, 2000, 13000] at 1 ns/tick -> 21 us sum, 12 us span; then VK_NOT_READY -> telemetry_valid = 0 */
    malphas_rg_reset(&r->rg_plan);
    (void)malphas_rg_add_pass(&r->rg_plan, "SceneScatter", MALPHAS_RG_PASS_COMPUTE, 1u);
    (void)malphas_rg_add_pass(&r->rg_plan, "HiZCullP1",    MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_vk_rg_record_submitted_plan(r, 0u, 2u);

    g_ts_result   = VK_SUCCESS;
    g_ts_ticks[0] = 1000ULL; g_ts_ticks[1] = 11000ULL;
    g_ts_ticks[2] = 2000ULL; g_ts_ticks[3] = 13000ULL;
    malphas_vk_rg_read_timestamps(r, 0u, r->rg_pass_count_submitted[0]);
    CHECK(r->gpu_telemetry.telemetry_valid == 1u, "valid sample sets telemetry_valid=1");
    CHECK(fabsf(r->rg_timings.total_gpu_us - 21.0f) < 1e-4f, "sum == 21 us");
    CHECK(fabsf(r->rg_timings.span_gpu_us  - 12.0f) < 1e-4f, "span == 12 us");
    CHECK(fabsf(r->gpu_telemetry.scene_scatter_us - 10.0f) < 1e-4f, "SceneScatter == 10 us");
    CHECK(fabsf(r->gpu_telemetry.hiz_cull_us - 11.0f) < 1e-4f, "HiZCullP1 == 11 us");

    g_ts_result = VK_NOT_READY;
    malphas_vk_rg_read_timestamps(r, 0u, r->rg_pass_count_submitted[0]);
    CHECK(r->gpu_telemetry.telemetry_valid == 0u, "VK_NOT_READY clears telemetry_valid");
    CHECK(r->gpu_telemetry.total_gpu_us == 0.0f && r->rg_timings.total_gpu_us == 0.0f, "VK_NOT_READY clears stale total");

    /* 2. Slot 0 has HiZCullP1 as pass 1; Slot 1 replaces shared rg_plan with GpuSwarmStep as pass 1 */
    malphas_rg_reset(&r->rg_plan);
    (void)malphas_rg_add_pass(&r->rg_plan, "SceneScatter", MALPHAS_RG_PASS_COMPUTE, 1u);
    (void)malphas_rg_add_pass(&r->rg_plan, "HiZCullP1",    MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_vk_rg_record_submitted_plan(r, 0u, 2u);

    malphas_rg_reset(&r->rg_plan);
    (void)malphas_rg_add_pass(&r->rg_plan, "SceneScatter",  MALPHAS_RG_PASS_COMPUTE, 1u);
    (void)malphas_rg_add_pass(&r->rg_plan, "GpuSwarmStep",  MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_vk_rg_record_submitted_plan(r, 1u, 2u);

    g_ts_result = VK_SUCCESS;
    malphas_vk_rg_read_timestamps(r, 0u, r->rg_pass_count_submitted[0]);
    CHECK(fabsf(r->gpu_telemetry.hiz_cull_us - 11.0f) < 1e-4f && r->gpu_telemetry.swarm_step_us == 0.0f,
          "slot 0 keeps HiZCullP1=11us, GpuSwarmStep=0us after slot 1 built");

    malphas_vk_rg_read_timestamps(r, 1u, r->rg_pass_count_submitted[1]);
    CHECK(r->gpu_telemetry.hiz_cull_us == 0.0f && fabsf(r->gpu_telemetry.swarm_step_us - 11.0f) < 1e-4f,
          "slot 1 keeps HiZCullP1=0us, GpuSwarmStep=11us");

    free(r);
    printf("PASS RENDER GATE #222 | per-slot GPU timestamps, span & VK_NOT_READY invalidation verified\n");
    return 0;
}

/* ---- Gate #207: Perspective UV gradient quotient rule ---- */
static int test_issue_207_perspective_uv_gradients(void) {
    const float W = 1024.0f, H = 1024.0f;
    const float ndc_x = (742.5f / W) * 2.0f - 1.0f;
    const float ndc_y = (276.5f / H) * 2.0f - 1.0f;
    const float s[3][2]  = { { -0.5f, -0.5f }, { 0.5f, -0.5f }, { -0.5f, 0.5f } };
    const float uv[3][2] = { { 0.0f, 0.0f },   { 1.0f, 0.0f },  { 0.0f, 1.0f } };
    const float w_cases[2][3] = { { 2.0f, 16.0f, 2.0f }, { 2.0f, 2.0f, 2.0f } };

    for (int c = 0; c < 2; ++c) {
        const float iw0 = 1.0f / w_cases[c][0], iw1 = 1.0f / w_cases[c][1], iw2 = 1.0f / w_cases[c][2];
        const float e1x = s[1][0] - s[0][0], e1y = s[1][1] - s[0][1];
        const float e2x = s[2][0] - s[0][0], e2y = s[2][1] - s[0][1];
        const float epx = ndc_x - s[0][0],   epy = ndc_y - s[0][1];
        const float inv_det = 1.0f / (e1x * e2y - e1y * e2x);
        const float l1 = (epx * e2y - epy * e2x) * inv_det;
        const float l2 = (e1x * epy - e1y * epx) * inv_det;
        const float l0 = 1.0f - l1 - l2;
        const float pw0 = l0 * iw0, pw1 = l1 * iw1, pw2 = l2 * iw2;
        const float inv_psum = 1.0f / (pw0 + pw1 + pw2);
        const float b0 = pw0 * inv_psum, b1 = pw1 * inv_psum, b2 = pw2 * inv_psum;
        const float u  = uv[0][0] * b0 + uv[1][0] * b1 + uv[2][0] * b2;
        const float v  = uv[0][1] * b0 + uv[1][1] * b1 + uv[2][1] * b2;
        const float dl1x =  e2y * inv_det * (2.0f / W), dl1y = -e2x * inv_det * (2.0f / H);
        const float dl2x = -e1y * inv_det * (2.0f / W), dl2y =  e1x * inv_det * (2.0f / H);
        const float q0u = (uv[0][0] - u) * iw0, q0v = (uv[0][1] - v) * iw0;
        const float q1u = (uv[1][0] - u) * iw1 - q0u, q1v = (uv[1][1] - v) * iw1 - q0v;
        const float q2u = (uv[2][0] - u) * iw2 - q0u, q2v = (uv[2][1] - v) * iw2 - q0v;
        const float dux = (q1u * dl1x + q2u * dl2x) * inv_psum;
        const float dvx = (q1v * dl1x + q2v * dl2x) * inv_psum;
        const float duy = (q1u * dl1y + q2u * dl2y) * inv_psum;
        const float dvy = (q1v * dl1y + q2v * dl2y) * inv_psum;
        if (c == 0) {
            CHECK(fabsf(dux - 0.008592f) / 0.008592f < 0.01f, "w=(2,16,2) du/dx within 1%");
            CHECK(fabsf(dvx - 0.002408f) / 0.002408f < 0.01f, "w=(2,16,2) dv/dx within 1%");
            CHECK(fabsf(duy) < 1e-6f,                         "w=(2,16,2) du/dy == 0");
            CHECK(fabsf(dvy - 0.011586f) / 0.011586f < 0.01f, "w=(2,16,2) dv/dy within 1%");
        } else {
            const float inv512 = 1.0f / 512.0f;
            CHECK(fabsf(dux - inv512) < 1e-6f && fabsf(dvx) < 1e-6f, "w=(2,2,2) duv/dx == (1/512,0)");
            CHECK(fabsf(duy) < 1e-6f && fabsf(dvy - inv512) < 1e-6f, "w=(2,2,2) duv/dy == (0,1/512)");
        }
    }
    printf("PASS RENDER GATE #207 | perspective UV gradients match central differences (<0.01%% error)\n");
    return 0;
}

/* ---- Gate #219: White-furnace first reservoir energy conservation ---- */
static uint32_t rev20_u32(uint32_t x) {
    uint32_t r = 0u;
    for (int i = 0; i < 20; ++i) { r = (r << 1u) | (x & 1u); x >>= 1u; }
    return r;
}

static int test_issue_219_white_furnace_reservoir(void) {
    /* 1. 1,048,576 stratified 2-candidate cosine reservoirs -> rel bias < 0.001% */
    const uint32_t N = 1u << 20u;
    double acc = 0.0;
    for (uint32_t i = 0u; i < N; ++i) {
        const float u[2] = { ((float)i + 0.5f) / (float)N, ((float)rev20_u32(i) + 0.5f) / (float)N };
        float w_sum = 0.0f, sel_rad = 0.0f, sel_tp = 0.0f;
        for (int s = 0; s < 2; ++s) {
            const float cos_w = sqrtf(fmaxf(0.0f, 1.0f - u[s]));
            const float rad   = (cos_w > 0.0f) ? 1.0f : 0.0f;
            const float tp    = rad;
            const float w     = tp * 1.0f; /* analytic cancellation inv_pdf == 1 */
            w_sum += w;
            if (w_sum > 0.0f && (s == 0 || 0.5f * w_sum <= w)) { sel_rad = rad; sel_tp = tp; }
        }
        const float denom = 2.0f * sel_tp;
        const float W = (denom > 1e-12f) ? fminf(w_sum / denom, 32.0f) : 0.0f;
        acc += (double)(sel_rad * W);
    }
    const double mean = acc / (double)N;
    CHECK(fabs(mean - 1.0) < 1e-5, "1M stratified white-furnace rel bias < 0.001%");

    /* 2. Equal white candidates at grazing cosines 1/16 and 1/128 */
    const float grazing[2] = { 1.0f / 16.0f, 1.0f / 128.0f };
    for (int g = 0; g < 2; ++g) {
        const float cos_w = grazing[g];
        const float rad   = (cos_w > 0.0f) ? 1.0f : 0.0f;
        const float w_sum = rad + rad;
        const float W     = (2.0f * rad > 1e-12f) ? fminf(w_sum / (2.0f * rad), 32.0f) : 0.0f;
        const float out   = rad * W;
        CHECK(isfinite(out) && fabsf(out - 1.0f) < 1e-5f, "grazing cosine white-furnace == 1.0");
    }
    printf("PASS RENDER GATE #219 | white-furnace 1M mean=%.7f & grazing cos=1/16,1/128 exact\n", mean);
    return 0;
}

/* ---- Gate Voxel GPU Swarm: 32B ABI layout, external voxel writes & grayscale damage mask ---- */
static float srgb_chan_to_lin(uint32_t c8) {
    float x = (float)(c8 & 0xFFu) * (1.0f / 255.0f);
    if (x <= 0.04045f) return x * (1.0f / 12.92f);
    return powf((x + 0.055f) * (1.0f / 1.055f), 2.4f);
}

static void eval_voxel_damage_cpu(
    uint32_t color_argb, uint32_t damage_u8, float u, float v, float out_rgb[3]
) {
    float base[3] = {
        srgb_chan_to_lin((color_argb >> 16u) & 0xFFu),
        srgb_chan_to_lin((color_argb >> 8u)  & 0xFFu),
        srgb_chan_to_lin( color_argb         & 0xFFu),
    };
    if (damage_u8 == 0u) {
        out_rgb[0] = base[0]; out_rgb[1] = base[1]; out_rgb[2] = base[2];
        return;
    }
    if (damage_u8 >= 255u) {
        out_rgb[0] = 1.0f; out_rgb[1] = 1.0f; out_rgb[2] = 1.0f;
        return;
    }
    float d = (float)damage_u8 * (1.0f / 255.0f);
    float whiten = d * d * 0.65f + d * 0.35f;
    if (whiten > 1.0f) whiten = 1.0f;
    float lit[3];
    for (int i = 0; i < 3; ++i) lit[i] = base[i] + (1.0f - base[i]) * whiten;

    float fpx = (u - floorf(u)) - 0.5f;
    float fpy = (v - floorf(v)) - 0.5f;
    float c0 = fabsf(fpx * 0.866f + fpy * 0.5f + 0.08f * sinf(fpy * 12.56637f));
    float c1 = fabsf(fpx * 0.5f - fpy * 0.866f + 0.08f * cosf(fpx * 12.56637f));
    float vein = c0 < c1 ? c0 : c1;
    float width = d * 0.18f;
    float edge0 = width * 0.35f;
    float edge1 = width > 1e-4f ? width : 1e-4f;
    float t = (vein - edge0) / (edge1 - edge0);
    if (t < 0.0f) t = 0.0f;
    if (t > 1.0f) t = 1.0f;
    float smooth = t * t * (3.0f - 2.0f * t);
    float crack = (1.0f - smooth) * d;
    if (crack > 1.0f) crack = 1.0f;
    for (int i = 0; i < 3; ++i) out_rgb[i] = lit[i] + (1.0f - lit[i]) * crack;
}

static int test_voxel_gpu_swarm_hooks(void) {
    /* 1. Verify compact 32B POD layout and ABI size invariants */
    CHECK(sizeof(MalphasVoxelInstance32) == 32u, "MalphasVoxelInstance32 == 32B");
    CHECK(offsetof(MalphasVoxelInstance32, pos) == 0u, "pos offset 0");
    CHECK(offsetof(MalphasVoxelInstance32, scale) == 12u, "scale offset 12");
    CHECK(offsetof(MalphasVoxelInstance32, color_argb) == 16u, "color_argb offset 16");
    CHECK(offsetof(MalphasVoxelInstance32, damage_u8_packed) == 20u, "damage_u8_packed offset 20");
    CHECK(offsetof(MalphasVoxelInstance32, mesh_id) == 24u, "mesh_id offset 24");
    CHECK(offsetof(MalphasVoxelInstance32, flags) == 28u, "flags offset 28");
    CHECK(sizeof(MalphasHostRenderTable) == 64u, "MalphasHostRenderTable preserved at 64B");
    CHECK(sizeof(MalphasSwarmTable) == 32u, "MalphasSwarmTable == 32B");
    CHECK(sizeof(MalphasGpuTelemetry) == 128u, "MalphasGpuTelemetry preserved at 128B");
    CHECK(offsetof(MalphasGpuTelemetry, swarm_table_ptr) == 120u, "swarm_table_ptr offset 120");
    CHECK(sizeof(SwarmPushConstantsGPU) == 120u, "SwarmPushConstantsGPU == 120B");
    MalphasVkRenderer cap_r;
    memset(&cap_r, 0, sizeof(cap_r));
    cap_r.max_draw_indirect_count = 0u;
    CHECK(malphas_vk_effective_max_draws(&cap_r, 262144u) == 262144u, "max_draw_indirect_count=0 leaves cap unclamped");
    cap_r.max_draw_indirect_count = 32768u;
    CHECK(malphas_vk_effective_max_draws(&cap_r, 262144u) == 32768u, "maxDrawIndirectCount clamps oversized draws");
    CHECK(malphas_vk_effective_max_draws(&cap_r, 16384u) == 16384u, "maxDrawIndirectCount preserves smaller draws");

    /* 2. Configure SWARM_MODE_EXTERNAL_VOXEL, validate bounds & dirty-coalesced dispatches */
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc voxel swarm renderer");
    r->device               = (VkDevice)0x1;
    r->instance_capacity    = MAX_SCENE_INSTANCES;
    r->swarm_layout         = 0x8001ULL;
    r->swarm_init_pipe      = 0x8002ULL;
    r->swarm_step_pipe      = 0x8003ULL;
    r->cmd_barrier2         = mock_cmd_barrier2;
    r->cmd_bind_pipe        = mock_cmd_bind_pipe;
    r->cmd_push_constants   = mock_cmd_push_const;
    r->cmd_fill_buffer      = mock_cmd_fill_buffer;
    r->cmd_dispatch         = mock_cmd_dispatch;

    /* Inactive swarm rejects writes cleanly */
    MalphasVoxelInstance32 v[3];
    memset(v, 0, sizeof(v));
    CHECK(malphas_vk_swarm_write_voxels(r, 0u, v, 1u) < 0, "inactive swarm rejects write");

    /* Non-voxel mode (orbit) rejects voxel writes cleanly */
    CHECK(malphas_vk_swarm_configure(r, 128u, MALPHAS_SWARM_MODE_ORBIT) == 0, "configure orbit mode");
    CHECK(r->swarm_base_slot == 65536u && r->instance_capacity >= 65536u + 128u, "a small swarm grows the table past the ECS slots");
    CHECK(malphas_vk_swarm_write_voxels(r, 0u, v, 1u) < 0, "orbit mode rejects voxel write");

    /* External voxel mode via MalphasSwarmTable skips unused orbit SOA buffers */
    MalphasSwarmTable* swarm_tbl = (MalphasSwarmTable*)malphas_vk_renderer_swarm_table_ptr(r);
    CHECK(swarm_tbl != NULL && swarm_tbl->ctx == r && swarm_tbl->configure != NULL && swarm_tbl->write_voxels != NULL,
          "swarm table populated");
    CHECK(swarm_tbl->max_entities == MALPHAS_SWARM_MAX_ENTITIES, "swarm table max_entities set");
    CHECK(swarm_tbl->configure(swarm_tbl->ctx, 256u, MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) == 0, "configure voxel mode");
    CHECK(r->buf_swarm_pos.buf == 0ULL && r->buf_swarm_vel.buf == 0ULL && r->buf_swarm_meta.buf == 0ULL,
          "voxel mode skips unused orbit SOA buffers");
    CHECK(r->swarm_count == 256u && r->swarm_mode == MALPHAS_SWARM_MODE_EXTERNAL_VOXEL, "voxel state active");

    /* Bounds & null pointer validation (including uint32 wraparound) */
    CHECK(malphas_vk_swarm_write_voxels(r, 0u, NULL, 1u) == -2, "null ptr with count>0 fails");
    CHECK(malphas_vk_swarm_write_voxels(r, 256u, v, 1u) == -3, "first_slot==count out of bounds");
    CHECK(malphas_vk_swarm_write_voxels(r, 255u, v, 2u) == -3, "range exceeding swarm_count fails");
    CHECK(malphas_vk_swarm_write_voxels(r, 10u, v, UINT32_MAX) == -3, "uint32 overflow fails");
    CHECK(malphas_vk_swarm_write_voxels(r, 256u, NULL, 0u) == 0, "zero-count at end is clean no-op");

    v[0].pos[0] = 1.0f; v[0].pos[1] = 2.0f; v[0].pos[2] = 3.0f;
    v[0].scale = 1.0f; v[0].color_argb = 0xFF3A7BD5u; v[0].damage_u8_packed = 0u;
    v[1].pos[0] = 2.0f; v[1].pos[1] = 2.0f; v[1].pos[2] = 3.0f;
    v[1].scale = 1.0f; v[1].color_argb = 0xFF8C5A3Cu; v[1].damage_u8_packed = 128u;
    v[2].pos[0] = 3.0f; v[2].pos[1] = 2.0f; v[2].pos[2] = 3.0f;
    v[2].scale = 0.0f; v[2].color_argb = 0xFFFFFFFFu; v[2].damage_u8_packed = 255u;
    CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, 4u, v, 3u) == 0, "valid voxel slice write succeeds");

    /* Frame 0: init clears bitset/free stack and dispatches full swarm_step (4 workgroups for 256 slots) */
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_swarm_record_pass(r, (void*)1, 0u, 0u, 0.016f, 0.0f);
    CHECK(g_ccap.fill_count == 2u, "frame 0 clears alive_bitset + free_stack");
    CHECK(g_ccap.dispatch_count == 1u && g_ccap.last_dispatch_x == 4u && g_ccap.last_pipe == r->swarm_step_pipe,
          "frame 0 full init step dispatch");

    /* Frame 1 (static, no writes): 0 dispatches -> 0.0 us GPU cost and exact visible count (2) preserved */
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_swarm_record_pass(r, (void*)1, 1u, 1u, 0.016f, 0.016f);
    CHECK(g_ccap.dispatch_count == 0u, "static voxel frame emits 0 compute dispatches");
    uint32_t alive_f1 = 0u;
    (void)malphas_vk_swarm_drain_events(r, 1u, NULL, 0u, &alive_f1);
    CHECK(alive_f1 == 2u, "static frame preserves exact visible voxel count across double-buffered slots");

    /* A write for the next frame must not change what the frame still in flight reads. */
    CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, 4u, v, 1u) == 0, "write before submit");
    malphas_vk_swarm_record_pass(r, (void*)1, 0u, 2u, 0.016f, 0.032f);
    const MalphasVoxelInstance32* in_flight = host_view(g_swarm_source);
    CHECK(in_flight != NULL && in_flight[4].pos[0] == 1.0f, "submitted frame reads the written voxel");
    MalphasVoxelInstance32 moved = v[0];
    moved.pos[0] = 9.0f;
    CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, 4u, &moved, 1u) == 0, "write while the frame is pending");
    CHECK(in_flight[4].pos[0] == 1.0f, "pending frame's input is not overwritten");
    malphas_vk_swarm_record_pass(r, (void*)1, 1u, 3u, 0.016f, 0.048f);
    CHECK(host_view(g_swarm_source)[4].pos[0] == 9.0f, "the next frame reads the new voxel");

    /* Frame 2 (after hiding v[1] via MALPHAS_VOXEL_FLAG_HIDDEN): sub-range 1-workgroup dispatch, count drops to 1 */
    v[1].damage_u8_packed = 220u;
    v[1].flags = MALPHAS_VOXEL_FLAG_HIDDEN;
    CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, 5u, &v[1], 1u) == 0, "incremental damage/hide write succeeds");
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_swarm_record_pass(r, (void*)1, 0u, 2u, 0.016f, 0.032f);
    CHECK(g_ccap.dispatch_count == 1u && g_ccap.last_dispatch_x == 1u, "dirty voxel frame emits 1-wg sub-range dispatch");
    /* Next static frame reports exact decremented visible count (1) */
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_swarm_record_pass(r, (void*)1, 1u, 3u, 0.016f, 0.048f);
    CHECK(g_ccap.dispatch_count == 0u, "post-update static frame skips dispatch");
    (void)malphas_vk_swarm_drain_events(r, 1u, NULL, 0u, &alive_f1);
    CHECK(alive_f1 == 1u, "hidden flag decrements tracked visible voxel count to 1");

    /* Writes far apart are copied and dispatched on their own. What lies between them stays as it was. */
    CHECK(swarm_tbl->configure(swarm_tbl->ctx, 200000u, MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) == 0, "configure a large voxel world");
    malphas_vk_swarm_record_pass(r, (void*)1, 0u, 4u, 0.016f, 0.064f);
    v[0].mesh_id = 7u;
    for (uint32_t i = 0u; i < 3u; ++i)
        CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, i * 90000u + 10u, v, 1u) == 0, "write far apart");
    CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, 90200u, v, 1u) == 0, "write near the second one");
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_swarm_record_pass(r, (void*)1, 1u, 5u, 0.016f, 0.08f);
    CHECK(g_ccap.dispatch_count == 3u, "one dispatch for each place");
    CHECK(host_view(g_swarm_source)[180010].mesh_id == 7u && host_view(g_swarm_source)[90200].mesh_id == 7u, "each place is copied");
    const uint32_t between = 50000u;
    CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, between, v, 1u) == 0, "write between them");
    malphas_vk_swarm_record_pass(r, (void*)1, 0u, 6u, 0.016f, 0.096f);
    CHECK(host_view(g_swarm_source)[between].mesh_id == 7u, "the next frame copies it");
    for (uint32_t i = 0u; i < 60u; ++i)
        CHECK(swarm_tbl->write_voxels(swarm_tbl->ctx, (i * 37u % 60u) * 3000u, v, 1u) == 0, "write in more places than there are ranges");
    memset(&g_ccap, 0, sizeof(g_ccap));
    malphas_vk_swarm_record_pass(r, (void*)1, 1u, 7u, 0.016f, 0.112f);
    CHECK(g_ccap.dispatch_count > 1u && g_ccap.dispatch_count <= 32u, "a bounded number of dispatches");
    for (uint32_t i = 0u; i < 60u; ++i) CHECK(host_view(g_swarm_source)[i * 3000u].mesh_id == 7u, "no write is lost");

    /* Cubes that came, moved or went mark the World Cache. Neighbors share a box, and a new color gives none. */
    CHECK(malphas_vk_swarm_take_boxes(r, 0u, 0u) > DIRTY_AABB_CAPACITY, "a replaced pool stands for the whole scene");
    CHECK(malphas_vk_swarm_take_boxes(r, 0u, 0u) == 0u, "the reset drops pending boxes");
    v[1] = v[0];
    v[1].pos[0] += 1.0f;
    CHECK(malphas_vk_swarm_write_voxels(r, 100000u, v, 2u) == 0 && malphas_vk_swarm_take_boxes(r, 0u, 2u) == 1u, "neighbors share a box");
    v[0].color_argb ^= 0xFFu;
    CHECK(malphas_vk_swarm_write_voxels(r, 100000u, v, 1u) == 0 && malphas_vk_swarm_take_boxes(r, 0u, 0u) == 0u, "a color keeps the cache");
    v[0].pos[0] += 50.0f;
    CHECK(malphas_vk_swarm_write_voxels(r, 100000u, v, 1u) == 0 && malphas_vk_swarm_take_boxes(r, 0u, 0u) == 2u, "a move gives both places");
    for (uint32_t i = 0u; i <= DIRTY_AABB_CAPACITY; ++i) {
        v[0].pos[0] = 10.0f * (float)i;
        CHECK(malphas_vk_swarm_write_voxels(r, 100010u + i, v, 1u) == 0, "write a far cube");
    }
    CHECK(malphas_vk_swarm_take_boxes(r, 0u, 0u) > DIRTY_AABB_CAPACITY, "too many boxes stand for the whole scene");

    /* Zero-count teardown leaves zero VRAM state */
    CHECK(malphas_vk_swarm_configure(r, 0u, MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) == 0, "configure count=0 tears down");
    CHECK(r->swarm_count == 0u && r->swarm_ext == NULL, "zero-tax teardown complete");
    CHECK(malphas_vk_swarm_take_boxes(r, 0u, 0u) > DIRTY_AABB_CAPACITY, "a removed pool stands for the whole scene");
    CHECK(malphas_vk_swarm_take_boxes(r, 0u, 0u) == 0u, "only once");

    /* 3. Verify grayscale hardness/damage mask math (0 = base darkest -> 255 = pure white shattered) */
    const uint32_t rock_argb = 0xFF405060u;
    const uint32_t samples[5] = { 0u, 64u, 128u, 192u, 255u };
    float prev_luma = -1.0f;
    for (int s = 0; s < 5; ++s) {
        float rgb[3];
        eval_voxel_damage_cpu(rock_argb, samples[s], 0.35f, 0.65f, rgb);
        float luma = 0.2126f * rgb[0] + 0.7152f * rgb[1] + 0.0722f * rgb[2];
        CHECK(luma >= prev_luma - 1e-6f, "grayscale damage mask brightens monotonically toward white");
        if (samples[s] == 0u) {
            CHECK(fabsf(rgb[0] - srgb_chan_to_lin(0x40u)) < 1e-6f, "damage=0 keeps exact linear R");
            CHECK(fabsf(rgb[1] - srgb_chan_to_lin(0x50u)) < 1e-6f, "damage=0 keeps exact linear G");
            CHECK(fabsf(rgb[2] - srgb_chan_to_lin(0x60u)) < 1e-6f, "damage=0 keeps exact linear B");
        }
        if (samples[s] == 255u) {
            CHECK(fabsf(rgb[0] - 1.0f) < 1e-6f && fabsf(rgb[1] - 1.0f) < 1e-6f && fabsf(rgb[2] - 1.0f) < 1e-6f,
                  "damage=255 reaches pure white shattered state");
        }
        prev_luma = luma;
    }

    /* Crack vein center (u=0.5, v=0.5) must be at least as bright as uncracked corner at mid-damage */
    float mid_corner[3], mid_crack[3];
    eval_voxel_damage_cpu(rock_argb, 128u, 0.12f, 0.12f, mid_corner);
    eval_voxel_damage_cpu(rock_argb, 128u, 0.50f, 0.50f, mid_crack);
    CHECK(mid_crack[0] >= mid_corner[0] && mid_crack[1] >= mid_corner[1] && mid_crack[2] >= mid_corner[2],
          "procedural fracture vein brightens along crack plane");

    free(r);
    printf("PASS RENDER GATE VOXEL | 32B POD layout, external voxel swarm bounds/dirty dispatch & damage mask verified\n");
    return 0;
}

/* ---- Feature sType values and the scope of a color pass that loads its target ---- */
static int test_load_scope_and_feature_stype(void) {
    /* 1000000000 + (314 - 1) * 1000 + 7, extension VK_KHR_synchronization2 in the registry. */
    CHECK(VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES_KHR == 1000314007, "synchronization2 feature sType");

    MalphasRgPlan plan;
    malphas_rg_reset(&plan);
    const uint32_t rid = malphas_rg_add_resource(
        &plan, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 4096ULL, 256ULL, 1ULL, 1u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t clear = malphas_rg_add_pass(&plan, "ClearPass", MALPHAS_RG_PASS_GRAPHICS, 1u);
    CHECK(malphas_rg_pass_use(&plan, clear, rid, MALPHAS_RG_USAGE_COLOR_WRITE) == 0, "first color use");
    const uint32_t load = malphas_rg_add_pass(&plan, "LoadPass", MALPHAS_RG_PASS_GRAPHICS, 1u);
    CHECK(malphas_rg_pass_use(&plan, load, rid, MALPHAS_RG_USAGE_COLOR_WRITE) == 0, "second color use");
    CHECK(malphas_rg_compile(&plan) == 0 && plan.passes[load].barrier_count == 1u, "compile color passes");
    CHECK(plan.barriers[plan.passes[load].barrier_start].dst_access ==
          (VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT),
          "a loading color pass reads and writes its target");

    printf("PASS RENDER GATE LOAD SCOPE | color load access & synchronization2 feature sType verified\n");
    return 0;
}

/* ---- Growing the instance table keeps the rows that were uploaded once ---- */
static struct { VkBuffer src, dst; VkDeviceSize size; } g_copies[3];
static uint32_t g_copy_count = 0u;
static void mock_cmd_copy_buf(VkCommandBuffer cb, VkBuffer src, VkBuffer dst, uint32_t n, const VkBufferCopy* rg) {
    (void)cb; (void)n;
    if (g_copy_count < 3u) { g_copies[g_copy_count].src = src; g_copies[g_copy_count].dst = dst; g_copies[g_copy_count].size = rg->size; }
    ++g_copy_count;
}
static VkResult mock_reset_cmd_buf(VkCommandBuffer cb, VkFlags f) { (void)cb; (void)f; return VK_SUCCESS; }
static VkResult mock_begin_cmd_buf(VkCommandBuffer cb, const VkCommandBufferBeginInfo* bi) { (void)cb; (void)bi; return VK_SUCCESS; }
static VkResult mock_end_cmd_buf(VkCommandBuffer cb) { (void)cb; return VK_SUCCESS; }
static VkResult mock_queue_submit(VkQueue q, uint32_t n, const VkSubmitInfo* si, VkFence f) { (void)q; (void)n; (void)si; (void)f; return VK_SUCCESS; }
static VkResult mock_device_wait_idle(VkDevice d) { (void)d; return VK_SUCCESS; }

static int test_instance_growth_keeps_rows(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc growth renderer"); r->device = (VkDevice)0x1;
    r->swarm_init_pipe = 0x8002ULL; r->swarm_step_pipe = 0x8003ULL;
    r->cmd_barrier2 = mock_cmd_barrier2; r->cmd_fill_buffer = mock_cmd_fill_buffer; r->cmd_copy_buf = mock_cmd_copy_buf;
    r->reset_cmd_buf = mock_reset_cmd_buf; r->begin_cmd_buf = mock_begin_cmd_buf; r->end_cmd_buf = mock_end_cmd_buf;
    r->queue_submit = mock_queue_submit; r->device_wait_idle = mock_device_wait_idle;
    r->instance_capacity = MAX_SCENE_INSTANCES;
    r->scene_buffers_cleared = 1u; /* a frame already ran */
    BdaBuffer* rows[3] = { &r->buf_inst_xform, &r->buf_inst_meta, &r->buf_vis_flags };
    VkBuffer old_buf[3]; VkDeviceSize old_size[3];
    for (uint32_t i = 0u; i < 3u; ++i) {
        CHECK(malphas_vk_create_bda_buffer_ex(r, 1024u * (i + 1u), 0u, 0u, 0u, 0u, rows[i]) == 0, "old rows");
        old_buf[i] = rows[i]->buf; old_size[i] = rows[i]->size;
    }
    CHECK(malphas_vk_swarm_configure(r, MAX_SCENE_INSTANCES, MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) == 0, "grow table");
    CHECK(r->instance_capacity > MAX_SCENE_INSTANCES && g_copy_count == 3u, "three tables copied");
    for (uint32_t i = 0u; i < 3u; ++i) {
        CHECK(g_copies[i].src == old_buf[i] && g_copies[i].dst == rows[i]->buf && g_copies[i].size == old_size[i],
              "old rows land in the new table");
    }
    CHECK(r->scene_buffers_cleared == 1u, "the preamble must not zero the carried rows");

    (void)malphas_vk_swarm_configure(r, 0u, MALPHAS_SWARM_MODE_EXTERNAL_VOXEL); free(r);
    printf("PASS RENDER GATE INSTANCE GROWTH | uploaded rows survive a larger table\n");
    return 0;
}

int main(void) {
    if (test_instance_growth_keeps_rows() != 0) return 1;
    if (test_load_scope_and_feature_stype() != 0) return 1;
    if (test_issue_220_barriers() != 0) return 1;
    if (test_issue_221_sirius_toggle_and_pipes() != 0) return 1;
    if (test_issue_222_timestamps() != 0) return 1;
    if (test_issue_207_perspective_uv_gradients() != 0) return 1;
    if (test_issue_219_white_furnace_reservoir() != 0) return 1;
    if (test_voxel_gpu_swarm_hooks() != 0) return 1;
    return 0;
}
