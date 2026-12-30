/* The TLAS never holds a destroyed structure, and a frame reuses it only while its inputs are unchanged. */
#include "../pal/vk_skin.c"
#include "../pal/vk_skin_instances.c"
#include "../pal/vk_specular.c"
#include "../pal/pal_jobs.h"
#include "../pal/vk_mesh_blas.h"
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

static uint64_t g_handle = 0x1000ULL;
static int g_live_buffers, g_live_as, g_buffers_left = INT32_MAX, g_submits_left = INT32_MAX, g_as_left = INT32_MAX;
static VkFlags g_usages[8]; /* of the last buffers */
static uint32_t g_usage_count;

int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage,
    VkFlags pref, VkFlags req, uint32_t map_cpu, BdaBuffer* out
) {
    (void)r; (void)pref; (void)req;
    memset(out, 0, sizeof(*out));
    if (g_buffers_left-- <= 0) return -1;
    ++g_live_buffers;
    g_usages[g_usage_count++ % 8u] = usage;
    out->buf  = ++g_handle;
    out->bda  = g_handle << 8u;
    out->size = size;
    if (map_cpu) out->mapped = calloc(1u, (size_t)size);
    return (map_cpu && !out->mapped) ? -1 : 0;
}
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) {
    (void)r;
    if (b->buf) --g_live_buffers;
    free(b->mapped);
    memset(b, 0, sizeof(*b));
}
VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file) {
    (void)r; (void)dir; (void)file; return 0;
}

int32_t malphas_vram_alloc(MalphasVramAllocator* a, uint32_t type, uint32_t cls, uint64_t size, uint64_t align, uint32_t flags, MalphasVramAlloc* out) {
    (void)a; (void)type; (void)cls; (void)size; (void)align; (void)flags; (void)out;
    return -1;
}
int32_t malphas_mpak_find_path(const MalphasMpakView* mpak, const char* path, MalphasMpakSlice* out) { (void)mpak; (void)path; (void)out; return -1; }
int32_t malphas_minst_parse(const uint8_t* data, size_t size, const MinstRecord64** out, uint32_t* count) { (void)data; (void)size; (void)out; (void)count; return -1; }
int32_t malphas_mtex_parse(const uint8_t* data, size_t size, MalphasMtexView* out) { (void)data; (void)size; (void)out; return -1; }
int32_t stolas_job_pool_init_with_threads(uint32_t threads) { (void)threads; return 0; }
uint32_t stolas_job_pool_worker_count(void) { return 1u; }
void stolas_job_pool_dispatch(void* fn, void* ctx, uint32_t count, uint32_t grain) { (void)fn; (void)ctx; (void)count; (void)grain; }
void malphas_vram_free(MalphasVramAllocator* a, MalphasVramAlloc* m) { (void)a; (void)m; }
int32_t malphas_vk_create_image_2d(MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt, VkFlags usage, VkFlags aspect,
                                   VkImage* img, MalphasVramAlloc* mem, VkImageView* view) {
    (void)r; (void)w; (void)h; (void)fmt; (void)usage; (void)aspect; (void)img; (void)mem; (void)view; return -1;
}
int32_t malphas_vk_build_gfx_pipeline(MalphasVkRenderer* r, VkShaderModule vs, VkShaderModule fs, VkPipelineLayout layout, int32_t color,
                                      int32_t depth, uint32_t depth_enable, uint32_t blend, VkPipeline* out) {
    (void)r; (void)vs; (void)fs; (void)layout; (void)color; (void)depth; (void)depth_enable; (void)blend; (void)out; return -1;
}
void malphas_vk_fill_image_barrier2(VkImageMemoryBarrier2* out, VkImage image, VkFlags aspect, VkFlags64 src_stage, VkFlags64 src_access,
                                    VkFlags64 dst_stage, VkFlags64 dst_access, uint32_t old_layout, uint32_t new_layout) {
    (void)image; (void)aspect; (void)src_stage; (void)src_access; (void)dst_stage; (void)dst_access; (void)old_layout; (void)new_layout;
    memset(out, 0, sizeof(*out));
}
uint32_t malphas_vk_bindless_register_texture(MalphasVkRenderer* r, VkImageView v, uint32_t l) { (void)r; (void)v; (void)l; return 0u; }
uint32_t malphas_vk_bindless_register_storage_image(MalphasVkRenderer* r, VkImageView v) { (void)r; (void)v; return 0u; }
void malphas_vk_bindless_free_texture(MalphasVkRenderer* r, uint32_t s) { (void)r; (void)s; }
void malphas_vk_bindless_free_storage_image(MalphasVkRenderer* r, uint32_t s) { (void)r; (void)s; }
int32_t malphas_vk_post_hdr_format(const MalphasVkRenderer* r) { (void)r; return 0; }
uint32_t malphas_vk_post_is_ready(const MalphasVkRenderer* r) { (void)r; return 1u; }
VkImage malphas_vk_post_hdr_image(const MalphasVkRenderer* r) { (void)r; return 1u; }
VkImageView malphas_vk_post_hdr_view(const MalphasVkRenderer* r) { (void)r; return 1u; }
uint64_t malphas_vk_sirius_sdf_bda(const MalphasVkRenderer* r) { (void)r; return 0u; }
uint64_t malphas_vk_sirius_light_tiles_bda(const MalphasVkRenderer* r) { (void)r; return 0u; }
uint32_t malphas_vk_taa_history_slot(const MalphasVkRenderer* r, uint64_t f) { (void)r; (void)f; return 0u; }
static VkResult mock_reset_cmd_buf(VkCommandBuffer cb, VkFlags f) { (void)cb; (void)f; return VK_SUCCESS; }
static VkResult mock_begin_cmd_buf(VkCommandBuffer cb, const VkCommandBufferBeginInfo* bi) { (void)cb; (void)bi; return VK_SUCCESS; }
static VkResult mock_end_cmd_buf(VkCommandBuffer cb) { (void)cb; return VK_SUCCESS; }
static VkResult mock_queue_submit(VkQueue q, uint32_t n, const VkSubmitInfo* si, VkFence f) { (void)q; (void)n; (void)si; (void)f; return g_submits_left-- > 0 ? VK_SUCCESS : VK_NOT_READY; }
static VkResult mock_device_wait_idle(VkDevice d) { (void)d; return VK_SUCCESS; }
static void mock_cmd_bind_pipe(VkCommandBuffer cb, uint32_t bp, VkPipeline p) { (void)cb; (void)bp; (void)p; }
static void mock_cmd_dispatch(VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z) { (void)cb; (void)x; (void)y; (void)z; }
static uint32_t g_barriers = 0u, g_build_calls = 0u, g_scratch_size = 256u;
static uint32_t g_blas_fails = 0u, g_as_builds = 0u, g_as_updates = 0u, g_tlas_mesh_count = 0u, g_rows = 0u;
static uint64_t g_max_scratch_end = 0ULL;
static VkMemoryBarrier2 g_barrier; /* the last global one */
static void mock_cmd_barrier2(VkCommandBuffer cb, const VkDependencyInfo* dep) {
    (void)cb;
    ++g_barriers;
    if (dep->memoryBarrierCount) g_barrier = *(const VkMemoryBarrier2*)dep->pMemoryBarriers;
}
static VkResult mock_create_as(VkDevice d, const VkAccelerationStructureCreateInfoKHR* ci, const void* a, VkAccelerationStructureKHR* out) {
    (void)d; (void)a;
    if (ci->type == VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR && (g_blas_fails || g_as_left-- <= 0)) {
        *out = 0xBADULL; /* undefined after an error */
        return VK_NOT_READY;
    }
    ++g_live_as;
    *out = ++g_handle;
    return VK_SUCCESS;
}
static int g_bad_destroys;
static void mock_destroy_as(VkDevice d, VkAccelerationStructureKHR as, const void* a) { (void)d; (void)a; g_bad_destroys += as == 0xBADULL; --g_live_as; }
static void mock_as_sizes(VkDevice d, uint32_t type, const VkAccelerationStructureBuildGeometryInfoKHR* bgi,
                          const uint32_t* count, VkAccelerationStructureBuildSizesInfoKHR* out) {
    (void)d; (void)type; (void)bgi; (void)count;
    out->accelerationStructureSize = out->buildScratchSize = out->updateScratchSize = g_scratch_size;
}
static VkDeviceAddress mock_as_bda(VkDevice d, const VkAccelerationStructureDeviceAddressInfoKHR* info) {
    (void)d; return info->accelerationStructure << 8u;
}
static void mock_cmd_build_as(VkCommandBuffer cb, uint32_t n, const VkAccelerationStructureBuildGeometryInfoKHR* bgi,
                              const VkAccelerationStructureBuildRangeInfoKHR* const* ranges) {
    (void)cb; (void)ranges;
    ++g_build_calls;
    for (uint32_t i = 0u; i < n; ++i) {
        const uint64_t end = bgi[i].scratchData.deviceAddress + g_scratch_size;
        if (end > g_max_scratch_end) g_max_scratch_end = end;
        ++*(bgi[i].mode == VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR ? &g_as_updates : &g_as_builds);
    }
}
static void mock_update_desc_sets(VkDevice d, uint32_t n, const VkWriteDescriptorSet* w, uint32_t nc, const void* c) {
    (void)d; (void)n; (void)w; (void)nc; (void)c;
}
static void mock_cmd_push_tlas(VkCommandBuffer cb, VkPipelineLayout l, VkFlags st, uint32_t off, uint32_t sz, const void* v) {
    (void)cb; (void)l; (void)st; (void)off; (void)sz;
    g_tlas_mesh_count = ((const TlasBuildPushConstantsGPU*)v)->mesh_count;
    g_rows = ((const TlasBuildPushConstantsGPU*)v)->instance_count;
}

static int test_failed_blas_rebuild(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc rt renderer");
    r->device = (VkDevice)0x1; r->rt_enabled = 1u; r->rt_tlas_inst_pipe = 0x8004ULL;
    r->create_as = mock_create_as; r->destroy_as = mock_destroy_as; r->get_as_sizes = mock_as_sizes;
    r->get_as_bda = mock_as_bda; r->cmd_build_as = mock_cmd_build_as; r->update_desc_sets = mock_update_desc_sets;
    r->reset_cmd_buf = mock_reset_cmd_buf; r->begin_cmd_buf = mock_begin_cmd_buf; r->end_cmd_buf = mock_end_cmd_buf;
    r->queue_submit = mock_queue_submit; r->device_wait_idle = mock_device_wait_idle;
    r->cmd_bind_pipe = mock_cmd_bind_pipe; r->cmd_push_constants = mock_cmd_push_tlas;
    r->cmd_dispatch = mock_cmd_dispatch; r->cmd_barrier2 = mock_cmd_barrier2;
    VkAccelerationStructureKHR blas[MALPHAS_RT_MAX_BLAS] = {0};
    VkDeviceAddress blas_bda[MALPHAS_RT_MAX_BLAS] = {0};
    BdaBuffer blas_buf[MALPHAS_RT_MAX_BLAS];
    uint32_t vcounts[1] = { 3u };
    GpuMeshAsset asset;
    memset(blas_buf, 0, sizeof(blas_buf));
    memset(&asset, 0, sizeof(asset));
    asset.index_count = 3u;
    r->rt_blas = blas; r->rt_blas_bda = blas_bda; r->buf_rt_blas = blas_buf; r->mesh_vcounts = vcounts;
    r->mesh_count = 1u; r->buf_mesh_assets.mapped = &asset;

    g_blas_fails = 1u;
    CHECK(malphas_vk_rt_rebuild_blas(r) != 0, "the failure is reported");
    CHECK(r->rt_tlas != 0, "the shaders keep a TLAS when the first build fails");
    g_blas_fails = 0u;
    CHECK(malphas_vk_rt_rebuild_blas(r) == 0, "rebuild");
    g_blas_fails = 1u;
    CHECK(malphas_vk_rt_rebuild_blas(r) != 0, "the second failure is reported");
    CHECK(g_live_buffers == 3, "failed builds keep only the TLAS buffers");
    g_as_builds = 0u; g_tlas_mesh_count = 1u;
    malphas_vk_rt_record_tlas_build(r, (VkCommandBuffer)0x2, 4u);
    CHECK(g_as_builds == 1u && g_tlas_mesh_count == 0u, "the TLAS is rebuilt without mesh geometry");

    r->buf_mesh_assets.mapped = NULL;
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_scratch);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_instances);
    free(r);
    printf("PASS VK_RT BLAS FAILURE | no TLAS keeps destroyed structures\n");
    return 0;
}

enum { FULL, UPDATE, SKIP };

static int records(MalphasVkRenderer* r, uint32_t slot, uint32_t instances, uint32_t want) {
    g_as_builds = g_as_updates = g_rows = 0u;
    r->frame_submitted[slot] = 0u;
    malphas_vk_rt_record_tlas_build(r, r->cmd_buf[slot], instances);
    r->frame_submitted[slot] = 1u;
    return g_as_builds == (want == FULL ? 1u : 0u) && g_as_updates == (want == UPDATE ? 1u : 0u) && r->rt_tlas_instances == instances;
}

static int test_tlas_reuse(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc rt renderer");
    SiriusGlobalsGPU globals[FRAMES_IN_FLIGHT];
    VkAccelerationStructureKHR blas = 0x10ULL;
    GpuMeshAsset asset;
    const uint32_t mesh0 = 0u;
    memset(globals, 0, sizeof(globals));
    memset(&asset, 0, sizeof(asset));
    asset.index_count = 3u; asset.vertex_pos_bda = asset.index_bda = 0x100ULL;
    r->device = (VkDevice)0x1; r->rt_enabled = 1u; r->rt_tlas_inst_pipe = 0x8004ULL;
    r->rt_tlas = 0x20ULL; r->rt_tlas_capacity = 64u;
    r->rt_blas = &blas; r->rt_blas_count = 1u; r->buf_mesh_assets.mapped = &asset;
    r->buf_rt_tlas_scratch.bda = 0x200ULL; r->buf_rt_tlas_scratch.size = 256u;
    r->get_as_sizes = mock_as_sizes; r->cmd_build_as = mock_cmd_build_as; r->cmd_bind_pipe = mock_cmd_bind_pipe;
    r->cmd_push_constants = mock_cmd_push_tlas; r->cmd_dispatch = mock_cmd_dispatch; r->cmd_barrier2 = mock_cmd_barrier2;
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
        r->cmd_buf[i] = (VkCommandBuffer)(uintptr_t)(i + 2u);
        r->buf_sirius_globals[i].mapped = &globals[i];
    }

    CHECK(records(r, 0u, 64u, FULL) && records(r, 1u, 64u, SKIP), "a static scene is built once");
    globals[0].dirty_aabb_count = 2u;
    CHECK(records(r, 0u, 64u, UPDATE) && g_rows == 64u, "a dirty packet rewrites the rows and updates");
    CHECK(records(r, 1u, 64u, SKIP), "the frame after it does not");
    globals[0].dirty_aabb_count = globals[1].dirty_aabb_count = 6u;
    CHECK(records(r, 0u, 64u, UPDATE), "slots that keep moving update");
    globals[1].dirty_aabb_count = 12u;
    CHECK(records(r, 1u, 64u, FULL), "many slots that start to move at once rebuild");
    globals[1].dirty_aabb_count = 0u;
    CHECK(records(r, 0u, 63u, FULL) && g_rows == 63u, "a new instance count rebuilds");
    globals[0].dirty_aabb_count = 0u;
    CHECK(records(r, 1u, 64u, FULL), "and so does the old one");

    malphas_vk_rt_refit_blases(r, r->cmd_buf[0], &mesh0, 1u);
    CHECK(records(r, 0u, 64u, UPDATE) && g_rows == 0u && records(r, 1u, 64u, SKIP), "a refitted BLAS updates once");
    uint32_t frames = 2u;
    for (uint32_t slot = 0u; records(r, slot, 64u, SKIP); slot ^= 1u) ++frames;
    CHECK(g_as_builds == 1u && g_rows == 0u && frames == 64u, "a tree at rest is rebuilt after its last update");
    CHECK(records(r, 1u, 64u, SKIP) && records(r, 0u, 64u, SKIP), "once");
    r->rt_tlas_slot = 1u;
    uint32_t updates = 0u;
    globals[0].dirty_aabb_count = globals[1].dirty_aabb_count = 2u;
    for (uint32_t slot = 0u; records(r, slot, 64u, UPDATE); slot ^= 1u) ++updates;
    CHECK(g_as_builds == 1u && updates == 64u, "a full build bounds the updates");
    globals[0].dirty_aabb_count = globals[1].dirty_aabb_count = 0u;

    const uint32_t slot = r->rt_tlas_slot ^ 1u;
    r->swarm_count = 1u; r->swarm_base_slot = 63u;
    CHECK(records(r, slot, 64u, UPDATE) && g_rows == 64u, "a swarm inside the traced slots rewrites the rows");
    r->swarm_base_slot = 64u;
    CHECK(records(r, slot ^ 1u, 64u, SKIP), "a swarm above the traced slots does not");
    r->rt_tlas_slot = 0u;

    r->frame_submitted[0] = 0u;
    CHECK(records(r, 1u, 64u, FULL), "a frame that was not submitted built nothing");
    CHECK(records(r, 1u, 64u, FULL) && records(r, 0u, 64u, SKIP), "nor did one whose slot is recorded again");

    r->rt_tlas_inst_pipe = 0u;
    malphas_vk_rt_destroy_pipeline(r);
    r->rt_tlas_inst_pipe = 0x8004ULL;
    CHECK(records(r, 1u, 64u, FULL), "reloaded shaders rebuild");
    malphas_vk_rt_destroy_blas(r);
    CHECK(records(r, 0u, 64u, FULL), "destroyed BLASes rebuild");
    free(r);
    printf("PASS VK_RT TLAS REUSE | skip, update and full build\n");
    return 0;
}

static int test_refit_batches_visibility_toggle_and_tlas_reset(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc rt renderer");
    SiriusGlobalsGPU globals[FRAMES_IN_FLIGHT];
    GpuInstanceMeta metas[64];
    VkAccelerationStructureKHR blas[17];
    uint32_t vcounts[17], ids[17];
    GpuMeshAsset assets[17];
    memset(globals, 0, sizeof(globals));
    memset(metas, 0, sizeof(metas));
    memset(assets, 0, sizeof(assets));
    for (uint32_t i = 0u; i < 17u; ++i) {
        blas[i] = 0x100ULL + i;
        vcounts[i] = 3u;
        ids[i] = i;
        assets[i].index_count = 3u;
        assets[i].vertex_pos_bda = 0x1000ULL + i * 64ULL;
        assets[i].index_bda = 0x2000ULL + i * 64ULL;
    }
    r->device = (VkDevice)0x1; r->rt_enabled = 1u; r->rt_tlas_inst_pipe = 0x8004ULL;
    r->rt_tlas = 0x20ULL; r->rt_tlas_capacity = 64u;
    r->rt_blas = blas; r->rt_blas_count = 17u; r->mesh_vcounts = vcounts;
    r->buf_mesh_assets.mapped = assets; r->buf_inst_meta.mapped = metas;
    r->buf_rt_tlas_scratch.bda = 0x40000ULL; r->buf_rt_tlas_scratch.size = 16u * 256u;
    r->create_as = mock_create_as; r->destroy_as = mock_destroy_as; r->get_as_sizes = mock_as_sizes;
    r->get_as_bda = mock_as_bda; r->cmd_build_as = mock_cmd_build_as; r->update_desc_sets = mock_update_desc_sets;
    r->device_wait_idle = mock_device_wait_idle; r->cmd_bind_pipe = mock_cmd_bind_pipe;
    r->cmd_push_constants = mock_cmd_push_tlas; r->cmd_dispatch = mock_cmd_dispatch; r->cmd_barrier2 = mock_cmd_barrier2;
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
        r->cmd_buf[i] = (VkCommandBuffer)(uintptr_t)(i + 2u);
        r->buf_sirius_globals[i].mapped = &globals[i];
    }

    CHECK(records(r, 0u, 64u, FULL), "initial full TLAS build");
    for (uint32_t f = 0u; f < 4u; ++f) {
        const uint32_t slot = (f + 1u) & 1u;
        metas[0].flags = (f & 1u) ? 1u : 0u;
        globals[slot].dirty_aabb_count = 1u;
        CHECK(records(r, slot, 64u, UPDATE) && g_rows == 64u, "hidden/visible toggle updates rows");
    }

    g_scratch_size = 256u; g_build_calls = g_as_updates = g_barriers = 0u; g_max_scratch_end = 0ULL;
    r->rt_blas_refitted = 0u;
    malphas_vk_rt_refit_blases(r, r->cmd_buf[0], ids, 17u);
    CHECK(g_build_calls == 2u && g_as_updates == 17u && g_barriers == 2u && r->rt_blas_refitted == 1u, "17-mesh refit flushes at 16");
    CHECK(g_max_scratch_end <= r->buf_rt_tlas_scratch.bda + r->buf_rt_tlas_scratch.size, "17-mesh scratch in bounds");

    r->buf_rt_tlas_scratch.size = 384u;
    g_build_calls = g_as_updates = g_barriers = 0u; g_max_scratch_end = 0ULL;
    malphas_vk_rt_refit_blases(r, r->cmd_buf[0], ids, 2u);
    CHECK(g_build_calls == 2u && g_as_updates == 2u && g_barriers == 2u, "combined-scratch overflow flushes mid-batch");
    CHECK(g_max_scratch_end <= r->buf_rt_tlas_scratch.bda + 384u, "mid-batch scratch stays in bounds");

    g_scratch_size = 512u; g_build_calls = g_as_updates = g_barriers = 0u;
    malphas_vk_rt_refit_blases(r, r->cmd_buf[0], ids, 2u);
    CHECK(g_build_calls == 0u && g_as_updates == 0u && g_barriers == 0u, "single oversized scratch skipped");

    g_scratch_size = 256u;
    r->rt_tlas = 0; r->rt_tlas_built = 64u; r->rt_tlas_updates = 7u;
    r->buf_rt_tlas_scratch.bda = 0ULL; r->buf_rt_tlas_scratch.size = 0u;
    CHECK(malphas_vk_rt_ensure_tlas(r, 128u) == 0, "grow TLAS");
    CHECK(r->rt_tlas_built == 0u && r->rt_tlas_updates == 0u && r->rt_tlas_capacity >= 128u, "ensure_tlas resets stale counters");
    if (r->rt_tlas) r->destroy_as(r->device, r->rt_tlas, NULL);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_scratch);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_instances);
    free(r);
    printf("PASS VK_RT ADVERSARIAL | toggle update, 17-mesh flush, scratch split, counter reset\n");
    return 0;
}

static SkinPush128 g_pushes[SKIN_POSES];
static uint32_t g_dispatches, g_idles;
static VkResult mock_no_buffer(VkDevice d, const VkBufferCreateInfo* ci, const void* a, VkBuffer* out) { (void)d; (void)ci; (void)a; (void)out; return VK_NOT_READY; }
static void mock_cmd_push_skin(VkCommandBuffer cb, VkPipelineLayout l, VkFlags st, uint32_t off, uint32_t sz, const void* v) {
    (void)cb; (void)l; (void)st; (void)off;
    memcpy(&g_pushes[g_dispatches++ % SKIN_POSES], v, sz);
}
static VkResult mock_counted_idle(VkDevice d) { (void)d; ++g_idles; return VK_SUCCESS; }

/* A failed build of the static BLASes takes their table away, with ray query still on. */
static int check_instances_without_blas(MalphasVkRenderer* r, MalphasHostRenderTable* table) {
    const uint32_t pair[2] = { 0u, 0u };
    const GpuMeshAsset* posed = (const GpuMeshAsset*)r->buf_mesh_assets.mapped + FIRST_POSED_MESH;
    uint32_t first = 7u;
    CHECK(!table->skin_set_instances(r, NULL, 0u, &first), "an empty list");
    g_blas_fails = 1u;
    CHECK(malphas_vk_rt_rebuild_blas(r) != 0 && r->rt_blas_count == 0u && !r->buf_rt_blas_table.mapped, "no static BLAS");
    const int live = g_live_buffers, live_as = g_live_as;
    g_build_calls = g_as_updates = g_dispatches = 0u;
    CHECK(!table->skin_set_instances(r, pair, 2u, &first) && first == FIRST_POSED_MESH, "a list without static BLASes");
    CHECK(posed[0].vertex_pos_bda != posed[1].vertex_pos_bda && g_live_buffers == live + 8 && g_live_as == live_as, "has vertices and palettes only");
    malphas_vk_skin_record(r, r, 0u, 0.0f);
    CHECK(g_dispatches == 4u && g_build_calls == 0u && g_as_updates == 0u, "poses its meshes and refits nothing");
    CHECK(!table->skin_set_instances(r, NULL, 0u, &first) && g_live_buffers == live, "and goes away");
    g_blas_fails = 0u;
    CHECK(malphas_vk_rt_rebuild_blas(r) == 0, "static BLASes again");
    return 0;
}

/* An import that cannot build its BLASes leaves those of the live pool and of its instances. */
static int check_failed_mesh_blas(MalphasVkRenderer* r, MalphasHostRenderTable* table) {
    const uint32_t list[3] = { 0u, 0u, 1u }, count = r->rt_blas_count;
    const int static_as = g_live_as;
    VkAccelerationStructureKHR was[MALPHAS_RT_MAX_BLAS];
    uint64_t addresses[MALPHAS_RT_MAX_BLAS];
    float rows[24] = { 3.0f };
    uint32_t first = 7u;
    CHECK(!table->skin_set_instances(r, list, 3u, &first), "three instances");
    memcpy(was, r->rt_blas, sizeof(was));
    memcpy(addresses, r->buf_rt_blas_table.mapped, sizeof(addresses));
    const int live = g_live_buffers, live_as = g_live_as;
    for (int step = 0; step < 8; ++step) { /* each structure, then each buffer: three of BLASes, the scratch and the table */
        if (step < 3) g_as_left = step;
        else g_buffers_left = step - 3;
        r->rt_tlas_built = 4u;
        CHECK(replace_mesh_blas(r, NULL, NULL, NULL) != 0, "the failure is reported");
        g_as_left = g_buffers_left = INT32_MAX;
        CHECK(g_live_buffers == live && g_live_as == live_as && !g_bad_destroys, "the partial set is gone");
        CHECK(r->rt_blas_count == count && !memcmp(was, r->rt_blas, sizeof(was))
              && !memcmp(addresses, r->buf_rt_blas_table.mapped, sizeof(addresses)) && r->rt_tlas_built == 0u, "the live set is back");
    }
    for (uint32_t i = 0u; i < 3u; ++i) CHECK(!table->skin_set_palette(r, MALPHAS_SKIN_MAX_SLOTS + i, rows, 2u), "a new pose");
    g_as_updates = 0u;
    malphas_vk_skin_record(r, r, 1u, 0.0f);
    CHECK(g_as_updates == 3u, "and refits with the instances that moved");
    CHECK(replace_mesh_blas(r, NULL, NULL, NULL) == 0 && g_live_as == static_as && !r->rt_blas[FIRST_POSED_MESH], "a new pool drops their BLASes");
    return 0;
}

static int test_posed_instances(void) {
    enum { P = FIRST_POSED_MESH };
    static GpuMeshAsset assets[MAX_MESH_ASSETS], before[MAX_MESH_ASSETS];
    static GpuMeshBounds32 bounds[MAX_MESH_ASSETS];
    static uint32_t vcounts[MAX_MESH_ASSETS];
    static uint8_t alpha[MAX_MESH_ASSETS];
    static float inv_bind[24], bind_trs[20];
    static int32_t parents[2] = { -1, 0 };
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc renderer");
    r->device = (VkDevice)0x1; r->rt_enabled = 1u; r->rt_tlas_inst_pipe = 0x8004ULL; r->mesh_count = 3u;
    r->create_as = mock_create_as; r->destroy_as = mock_destroy_as; r->get_as_sizes = mock_as_sizes; r->get_as_bda = mock_as_bda;
    r->cmd_build_as = mock_cmd_build_as; r->update_desc_sets = mock_update_desc_sets; r->reset_cmd_buf = mock_reset_cmd_buf;
    r->begin_cmd_buf = mock_begin_cmd_buf; r->end_cmd_buf = mock_end_cmd_buf; r->queue_submit = mock_queue_submit;
    r->device_wait_idle = mock_counted_idle; r->cmd_bind_pipe = mock_cmd_bind_pipe; r->cmd_push_constants = mock_cmd_push_skin;
    r->cmd_dispatch = mock_cmd_dispatch; r->cmd_barrier2 = mock_cmd_barrier2; r->create_buffer = mock_no_buffer;
    r->rt_blas = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r->rt_blas));
    r->rt_blas_bda = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r->rt_blas_bda));
    r->buf_rt_blas = calloc(MALPHAS_RT_MAX_BLAS, sizeof(*r->buf_rt_blas));
    r->mesh_vcounts = vcounts; r->mesh_bounds = bounds; r->mesh_alpha_mask = alpha; r->buf_mesh_assets.mapped = assets;
    for (uint32_t i = 0u; i < 3u; ++i) {
        assets[i] = (GpuMeshAsset){ .vertex_pos_bda = 64u + i, .vertex_attr_bda = 128u + i, .index_bda = 256u + i, .volume_bda = 512u + i, .index_count = 3u };
        vcounts[i] = 3u + i; bounds[i].max_p[0] = (float)(i + 1u); alpha[i] = (uint8_t)i;
    }
    const int none = g_live_buffers, none_as = g_live_as;
    CHECK(malphas_vk_rt_rebuild_blas(r) == 0, "static BLASes");
    r->skin = calloc(1u, sizeof(*r->skin));
    r->skin->pipe = 1u; r->skin->mesh_count = 2u;
    for (uint32_t s = 0u; s < 2u; ++s) { /* meshes 1 and 2 have two joints */
        SkinnedMeshSlot* m = &r->skin->meshes[s];
        m->mesh_index = s + 1u; m->vertex_count = vcounts[s + 1u]; m->joint_count = 2u; m->pose_changed = 1u;
        m->parents = memcpy(malloc(sizeof(parents)), parents, sizeof(parents));
        m->inv_bind = memcpy(malloc(sizeof(inv_bind)), inv_bind, sizeof(inv_bind));
        m->bind_trs = memcpy(malloc(sizeof(bind_trs)), bind_trs, sizeof(bind_trs));
        for (uint32_t f = 0u; f < 2u; ++f) CHECK(malphas_vk_skin_create_buffer(r, 96u, &m->buf_palette[f]) == 0, "slot palette");
        CHECK(malphas_vk_skin_create_buffer(r, 12u * m->vertex_count, &m->buf_rest_pos) == 0, "rest pose");
    }
    r->skin->meshes[2].vertex_count = 9u; /* what a mesh that failed to load leaves */
    MalphasHostRenderTable* table = malphas_vk_renderer_render_table_ptr(r, NULL);
    const int slots_only = g_live_buffers, static_as = g_live_as;
    const uint32_t pair[3] = { 0u, 0u, 1u }, hole[3] = { 0u, MALPHAS_SKIN_NO_SLOT, 1u }, bad[2] = { 1u, 2u };
    uint32_t many[65] = { 0u }, first = 7u;

    r->rt_tlas_built = 4u;
    g_barriers = 0u; g_usage_count = 0u;
    CHECK(table->skin_set_instances(r, pair, 3u, &first) == 0 && first == P, "two instances of a skin and one of another");
    CHECK((g_usages[0] & VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR) && (g_usages[0] & VK_BUFFER_USAGE_STORAGE_BUFFER_BIT), "a BLAS reads the positions");
    CHECK(g_barriers >= 1u && (g_barrier.srcAccessMask & VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT)
          && (g_barrier.dstStageMask & VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR), "after the pass that writes them");
    CHECK(assets[P].vertex_pos_bda != assets[P + 1].vertex_pos_bda && assets[P].vertex_attr_bda != assets[P + 1].vertex_attr_bda
          && assets[P].vertex_pos_bda != assets[1].vertex_pos_bda, "vertices of their own");
    CHECK(assets[P].index_bda == assets[1].index_bda && assets[P + 2].volume_bda == assets[2].volume_bda && vcounts[P + 2] == 5u
          && bounds[P + 2].max_p[0] == 3.0f && alpha[P + 2] == 2u, "the rest is that of the slot");
    const uint64_t* blas = (const uint64_t*)r->buf_rt_blas_table.mapped;
    CHECK(blas[P] && blas[P] != blas[P + 1] && blas[P] != blas[1] && blas[P + 3] == blas[0], "BLASes of their own");
    CHECK(r->rt_tlas_built == 0u && g_live_as == static_as + 3, "the TLAS is built again");

    float rows[2][24] = { { 1.0f }, { 2.0f } };
    CHECK(!table->skin_set_palette(r, 16u, rows[0], 2u) && !table->skin_set_palette(r, 17u, rows[1], 2u), "poses 16 and 17");
    CHECK(table->skin_set_palette(r, 2u, rows[0], 2u) == -1 && table->skin_set_palette(r, 19u, rows[0], 2u) == -1
          && table->skin_set_palette(r, 80u, rows[0], 2u) == -1 && table->skin_set_morph_weights(r, 19u, rows[0], 1u) == -1, "no such pose");
    g_dispatches = 0u;
    r->frame_submitted[0] = 1u;
    malphas_vk_skin_record(r, r, 1u, 0.0f);
    CHECK(g_dispatches == 5u && g_pushes[2].bda_dst_pos == assets[P].vertex_pos_bda && g_pushes[3].bda_dst_pos == assets[P + 1].vertex_pos_bda
          && g_pushes[2].bda_bone_palette != g_pushes[3].bda_bone_palette && g_pushes[2].bda_rest_pos && g_pushes[2].bda_rest_pos == g_pushes[0].bda_rest_pos, "a dispatch each");
    CHECK(((float*)r->skin->meshes[16].buf_palette[1].mapped)[0] == 1.0f && ((float*)r->skin->meshes[17].buf_palette[1].mapped)[0] == 2.0f, "palettes");
    r->frame_submitted[1] = 1u; g_dispatches = 0u;
    malphas_vk_skin_record(r, r, 0u, 0.0f);
    CHECK(g_dispatches == 0u, "poses at rest cost nothing");

    /* The same list, also with a longer tail of holes, touches nothing. */
    memcpy(before, assets, sizeof(before));
    const uint32_t tail[4] = { 0u, 0u, 1u, MALPHAS_SKIN_NO_SLOT };
    const uint64_t handle = g_handle; const uint32_t idles = g_idles;
    CHECK(!table->skin_set_instances(r, pair, 3u, &first) && !table->skin_set_instances(r, tail, 4u, &first), "the same list");
    CHECK(g_handle == handle && g_idles == idles && g_dispatches == 0u, "costs no GPU work");
    first = 7u;
    CHECK(table->skin_set_instances(r, many, 65u, &first) == -1 && table->skin_set_instances(r, bad, 2u, &first) == -1, "refused lists");
    const int live = g_live_buffers, live_as = g_live_as;
    memset(many, 0, sizeof(many)); many[0] = 1u; /* replaces entry 0 and adds 61 */
    int fails = 0;
    for (g_buffers_left = 0; table->skin_set_instances(r, many, 64u, &first) != 0; g_buffers_left = ++fails) {
        CHECK(first == 7u && g_live_buffers == live && g_live_as == live_as && !memcmp(before, assets, sizeof(before)), "a full memory keeps the list");
    }
    CHECK(fails == 63 * 4 + 63 + 1 && first == P, "every allocation failed once");
    g_buffers_left = INT32_MAX;
    CHECK(!table->skin_set_instances(r, pair, 3u, &first) && g_live_buffers == live && g_live_as == live_as, "back to three");
    memcpy(before, assets, sizeof(before));
    g_submits_left = 0;
    CHECK(table->skin_set_instances(r, many, 64u, &first) == -2 && !memcmp(before, assets, sizeof(before)) && g_live_as == live_as, "a lost device too");
    g_submits_left = INT32_MAX;
    for (g_as_left = 0; g_as_left < 2; ++g_as_left) {
        const int left = g_as_left;
        CHECK(table->skin_set_instances(r, many, 64u, &first) != 0 && !memcmp(before, assets, sizeof(before))
              && g_live_buffers == live && g_live_as == live_as && !g_bad_destroys, "a BLAS that was not created is not destroyed");
        g_as_left = left;
    }
    g_as_left = INT32_MAX;
    r->mesh_count = FIRST_POSED_MESH + 1u;
    CHECK(table->skin_set_instances(r, hole, 3u, &first) == -2, "a pack in the last rows");
    r->mesh_count = 3u;

    CHECK(!table->skin_set_palette(r, 16u, rows[0], 2u), "a palette for entry 0");
    CHECK(!table->skin_set_instances(r, hole, 3u, &first) && !memcmp(&before[P], &assets[P], sizeof(*assets))
          && !memcmp(&before[P + 2], &assets[P + 2], sizeof(*assets)) && !memcmp(&assets[P + 1], &assets[0], sizeof(*assets)), "a hole moves no sibling");
    CHECK(r->skin->meshes[16].ext_palette_bones == 2u && table->skin_set_palette(r, 17u, rows[0], 2u) == -1 && blas[P + 1] == blas[0], "nor its pose");

    /* Without ray query there is no BLAS to build. */
    CHECK(!table->skin_set_instances(r, NULL, 0u, &first) && g_live_buffers == slots_only && g_live_as == static_as, "an empty list");
    const uint32_t blas_count = r->rt_blas_count;
    r->rt_enabled = r->rt_blas_count = g_build_calls = g_usage_count = 0u;
    CHECK(!table->skin_set_instances(r, pair, 3u, &first) && assets[P].vertex_pos_bda != assets[P + 1].vertex_pos_bda, "a list without RT");
    CHECK(g_build_calls == 0u && g_live_as == static_as && g_usages[0] == VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, "costs no BLAS");
    r->rt_enabled = 1u; r->rt_blas_count = blas_count;
    if (check_instances_without_blas(r, table) || check_failed_mesh_blas(r, table)) return 1;

    const uint64_t generation = table->skin_generation;
    malphas_vk_rt_destroy_blas(r);
    malphas_vk_skin_unload(r);
    CHECK(table->skin_generation == generation + 1u && table->skin_set_palette(r, 16u, rows[0], 2u) == -1, "a reload drops the list");
    free(r->skin);
    r->rt_tlas_inst_pipe = 0u;
    malphas_vk_rt_destroy(r);
    CHECK(g_live_buffers == none && g_live_as == none_as && slots_only > none, "nothing is left");
    free(r->rt_blas); free(r->rt_blas_bda); free(r->buf_rt_blas); free(r);
    printf("PASS VK_SKIN INSTANCES | own vertices, palettes and BLAS, holes, same list, %d failures\n", fails);
    return 0;
}

static uint32_t g_draws, g_draw[3]; /* index count, first index and slot of the last draw */
static void mock_begin_rendering(VkCommandBuffer cb, const VkRenderingInfo* info) { (void)cb; (void)info; }
static void mock_end_rendering(VkCommandBuffer cb) { (void)cb; }
static void mock_set_viewport(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkViewport* v) { (void)cb; (void)first; (void)n; (void)v; }
static void mock_set_scissor(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkRect2D* s) { (void)cb; (void)first; (void)n; (void)s; }
static void mock_bind_desc(VkCommandBuffer cb, uint32_t bp, VkPipelineLayout l, uint32_t first, uint32_t n, const VkDescriptorSet* s, uint32_t nd, const uint32_t* d) {
    (void)cb; (void)bp; (void)l; (void)first; (void)n; (void)s; (void)nd; (void)d;
}
static void mock_push_nothing(VkCommandBuffer cb, VkPipelineLayout l, VkFlags st, uint32_t off, uint32_t sz, const void* v) {
    (void)cb; (void)l; (void)st; (void)off; (void)sz; (void)v;
}
static void mock_bind_index_buf(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, uint32_t type) { (void)cb; (void)b; (void)off; (void)type; }
static void mock_draw_indexed(VkCommandBuffer cb, uint32_t count, uint32_t instances, uint32_t first, int32_t vertex, uint32_t slot) {
    (void)cb; (void)instances; (void)vertex;
    ++g_draws;
    g_draw[0] = count; g_draw[1] = first; g_draw[2] = slot;
}

static int draws(MalphasVkRenderer* r, uint32_t count, uint32_t first) {
    const FramePushConstants128GPU pc = { .frame_index = 0u };
    g_draws = 0u;
    malphas_vk_spec_record_forward_alpha(r, (VkCommandBuffer)0x2, &pc, 0u, 0u, 8u, 8u);
    return g_draws == 1u && g_draw[0] == count && g_draw[1] == first && g_draw[2] == 9u;
}

static int test_translucent_posed_mesh(void) {
    static GpuMeshAsset assets[MAX_MESH_ASSETS];
    static struct { SiriusGlobalsGPU scene; InstanceSurfaces surfaces; } upload;
    static struct MalphasVkSpecular specular;
    static MalphasVkRenderer renderer;
    MalphasVkRenderer* r = &renderer;
    r->specular = &specular; specular.alpha_pipe = 1u;
    r->depth_view = r->depth_image = r->buf_indices.buf = 1u;
    r->mesh_count = 1u; r->buf_indices.bda = 0x1000u;
    r->buf_mesh_assets.mapped = assets; r->buf_materials.mapped = assets; /* only packed instances read the materials */
    r->buf_sirius_globals[0].mapped = &upload;
    r->cmd_barrier2 = mock_cmd_barrier2; r->cmd_bind_pipe = mock_cmd_bind_pipe; r->cmd_push_constants = mock_push_nothing;
    r->cmd_begin_rendering = mock_begin_rendering; r->cmd_end_rendering = mock_end_rendering;
    r->cmd_set_viewport = mock_set_viewport; r->cmd_set_scissor = mock_set_scissor; r->cmd_bind_desc = mock_bind_desc;
    r->cmd_bind_index_buf = mock_bind_index_buf; r->cmd_draw_indexed = mock_draw_indexed;
    upload.scene.flags = SCENE_HAS_SURFACES; upload.scene.pad[3] = 16u;
    upload.surfaces.mask[0] = 1u;
    assets[0] = (GpuMeshAsset){ .index_bda = 0x1000u, .index_count = 3u };
    const uint32_t posed[2] = { FIRST_POSED_MESH, MAX_MESH_ASSETS - 1u };
    for (uint32_t i = 0u; i < 2u; ++i) {
        upload.surfaces.draws[0] = (SurfaceDraw){ .flags = MALPHAS_MAT_FLAG_ALPHA_BLEND, .slot = 9u, .mesh = posed[i] };
        assets[posed[i]] = (GpuMeshAsset){ .index_bda = 0x1000u + 4u * 30u, .index_count = 6u };
        CHECK(draws(r, 6u, 30u), "a posed mesh past mesh_count draws its own triangles");
        assets[posed[i]] = (GpuMeshAsset){ .index_bda = 0x1000u + 4u * 60u, .index_count = 12u };
        CHECK(draws(r, 12u, 60u), "and those of another skin once the list changes");
    }
    printf("PASS VK_SPECULAR POSED MESH | translucent draws follow the list of instances\n");
    return 0;
}

int main(void) {
    return test_translucent_posed_mesh() || test_posed_instances() || test_failed_blas_rebuild() || test_tlas_reuse() || test_refit_batches_visibility_toggle_and_tlas_reset();
}
