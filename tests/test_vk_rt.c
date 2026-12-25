/* The TLAS never holds a destroyed structure, and a frame reuses it only while its inputs are unchanged. */
#include "vk_internal.h"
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
static int g_live_buffers;

int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage,
    VkFlags pref, VkFlags req, uint32_t map_cpu, BdaBuffer* out
) {
    (void)r; (void)usage; (void)pref; (void)req;
    memset(out, 0, sizeof(*out));
    ++g_live_buffers;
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

static VkResult mock_reset_cmd_buf(VkCommandBuffer cb, VkFlags f) { (void)cb; (void)f; return VK_SUCCESS; }
static VkResult mock_begin_cmd_buf(VkCommandBuffer cb, const VkCommandBufferBeginInfo* bi) { (void)cb; (void)bi; return VK_SUCCESS; }
static VkResult mock_end_cmd_buf(VkCommandBuffer cb) { (void)cb; return VK_SUCCESS; }
static VkResult mock_queue_submit(VkQueue q, uint32_t n, const VkSubmitInfo* si, VkFence f) { (void)q; (void)n; (void)si; (void)f; return VK_SUCCESS; }
static VkResult mock_device_wait_idle(VkDevice d) { (void)d; return VK_SUCCESS; }
static void mock_cmd_bind_pipe(VkCommandBuffer cb, uint32_t bp, VkPipeline p) { (void)cb; (void)bp; (void)p; }
static void mock_cmd_dispatch(VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z) { (void)cb; (void)x; (void)y; (void)z; }
static void mock_cmd_barrier2(VkCommandBuffer cb, const VkDependencyInfo* dep) { (void)cb; (void)dep; }

static uint32_t g_blas_fails = 0u, g_as_builds = 0u, g_as_updates = 0u, g_tlas_mesh_count = 0u;
static VkResult mock_create_as(VkDevice d, const VkAccelerationStructureCreateInfoKHR* ci, const void* a, VkAccelerationStructureKHR* out) {
    (void)d; (void)a;
    if (g_blas_fails && ci->type == VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR) return VK_NOT_READY;
    *out = ++g_handle;
    return VK_SUCCESS;
}
static void mock_destroy_as(VkDevice d, VkAccelerationStructureKHR as, const void* a) { (void)d; (void)as; (void)a; }
static void mock_as_sizes(VkDevice d, uint32_t type, const VkAccelerationStructureBuildGeometryInfoKHR* bgi,
                          const uint32_t* count, VkAccelerationStructureBuildSizesInfoKHR* out) {
    (void)d; (void)type; (void)bgi; (void)count;
    out->accelerationStructureSize = out->buildScratchSize = out->updateScratchSize = 256u;
}
static VkDeviceAddress mock_as_bda(VkDevice d, const VkAccelerationStructureDeviceAddressInfoKHR* info) {
    (void)d; return info->accelerationStructure << 8u;
}
static void mock_cmd_build_as(VkCommandBuffer cb, uint32_t n, const VkAccelerationStructureBuildGeometryInfoKHR* bgi,
                              const VkAccelerationStructureBuildRangeInfoKHR* const* ranges) {
    (void)cb; (void)n; (void)ranges;
    ++*(bgi->mode == VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR ? &g_as_updates : &g_as_builds);
}
static void mock_update_desc_sets(VkDevice d, uint32_t n, const VkWriteDescriptorSet* w, uint32_t nc, const void* c) {
    (void)d; (void)n; (void)w; (void)nc; (void)c;
}
static void mock_cmd_push_tlas(VkCommandBuffer cb, VkPipelineLayout l, VkFlags st, uint32_t off, uint32_t sz, const void* v) {
    (void)cb; (void)l; (void)st; (void)off; (void)sz;
    g_tlas_mesh_count = ((const TlasBuildPushConstantsGPU*)v)->mesh_count;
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
    g_as_builds = g_as_updates = 0u;
    r->frame_submitted[slot] = 0u;
    malphas_vk_rt_record_tlas_build(r, r->cmd_buf[slot], instances);
    r->frame_submitted[slot] = 1u;
    return g_as_builds == (want == FULL) && g_as_updates == (want == UPDATE) && r->rt_tlas_instances == instances;
}

static int test_tlas_reuse(void) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    CHECK(r != NULL, "alloc rt renderer");
    SiriusGlobalsGPU globals[FRAMES_IN_FLIGHT];
    VkAccelerationStructureKHR blas = 0x10ULL;
    GpuMeshAsset asset;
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

    CHECK(records(r, 0u, 4u, FULL) && records(r, 1u, 4u, SKIP), "a static scene is built once");
    globals[0].dirty_aabb_count = 2u;
    CHECK(records(r, 0u, 4u, FULL) && records(r, 1u, 4u, SKIP), "a dirty packet rebuilds");
    globals[0].dirty_aabb_count = 0u;
    CHECK(records(r, 0u, 5u, FULL) && records(r, 1u, 4u, FULL), "a new instance count rebuilds");

    malphas_vk_rt_refit_blas(r, r->cmd_buf[0], 0u);
    CHECK(records(r, 0u, 4u, UPDATE) && records(r, 1u, 4u, SKIP), "a refitted BLAS updates once");
    malphas_vk_rt_refit_blas(r, r->cmd_buf[0], 0u);
    globals[0].dirty_aabb_count = 2u;
    CHECK(records(r, 0u, 4u, FULL), "a refitted BLAS with a dirty packet rebuilds");
    globals[0].dirty_aabb_count = 0u;
    uint32_t updates = 0u;
    for (uint32_t slot = 1u;; slot ^= 1u, ++updates) {
        malphas_vk_rt_refit_blas(r, r->cmd_buf[slot], 0u);
        if (!records(r, slot, 4u, UPDATE)) break;
    }
    CHECK(g_as_builds == 1u && updates == 64u, "a full build bounds the updates");

    r->swarm_count = 1u; r->swarm_base_slot = 3u;
    CHECK(records(r, 0u, 4u, FULL) && records(r, 1u, 4u, FULL), "a swarm inside the traced slots rebuilds");
    r->swarm_base_slot = 4u;
    CHECK(records(r, 0u, 4u, SKIP), "a swarm above the traced slots does not");

    r->frame_submitted[0] = 0u;
    CHECK(records(r, 1u, 4u, FULL), "a frame that was not submitted built nothing");
    CHECK(records(r, 1u, 4u, FULL) && records(r, 0u, 4u, SKIP), "nor did one whose slot is recorded again");

    r->rt_tlas_inst_pipe = 0u;
    malphas_vk_rt_destroy_pipeline(r);
    r->rt_tlas_inst_pipe = 0x8004ULL;
    CHECK(records(r, 1u, 4u, FULL), "reloaded shaders rebuild");
    malphas_vk_rt_destroy_blas(r);
    CHECK(records(r, 0u, 4u, FULL), "destroyed BLASes rebuild");
    free(r);
    printf("PASS VK_RT TLAS REUSE | skip, update and full build\n");
    return 0;
}

int main(void) {
    return test_failed_blas_rebuild() || test_tlas_reuse();
}
