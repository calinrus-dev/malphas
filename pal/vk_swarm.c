#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_swarm.h"
#include "vk_bootstrap.h"

#if !defined(_WIN32) && !defined(__APPLE__) && !defined(__ANDROID__) && !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include <stdio.h>
#include <string.h>

int32_t malphas_vk_swarm_create_pipelines(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r || !r->device || !shader_dir) return -1;

    VkPushConstantRange pcr = {
        VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(SwarmPushConstantsGPU)
    };
    VkPipelineLayoutCreateInfo plci;
    memset(&plci, 0, sizeof(plci));
    plci.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    plci.pushConstantRangeCount = 1u;
    plci.pPushConstantRanges    = &pcr;
    if (r->create_pipe_layout(r->device, &plci, NULL, &r->swarm_layout) != VK_SUCCESS) {
        return -2;
    }

    VkShaderModule init_cs = malphas_vk_load_spv_module(r, shader_dir, "gpu_swarm_init.comp.spv");
    VkShaderModule step_cs = malphas_vk_load_spv_module(r, shader_dir, "gpu_swarm_step.comp.spv");
    int32_t rc = 0;
    if (!init_cs || !step_cs) {
        /* Gracefully allow running without swarm SPIR-V when swarm_count == 0 */
        rc = 0;
    } else {
        VkComputePipelineCreateInfo cpci;
        memset(&cpci, 0, sizeof(cpci));
        cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
        cpci.stage.pName  = "main";
        cpci.layout       = r->swarm_layout;

        cpci.stage.module = init_cs;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->swarm_init_pipe) != VK_SUCCESS) rc = -3;
        cpci.stage.module = step_cs;
        if (rc == 0 && r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->swarm_step_pipe) != VK_SUCCESS) rc = -4;
    }
    if (init_cs) r->destroy_shader_module(r->device, init_cs, NULL);
    if (step_cs) r->destroy_shader_module(r->device, step_cs, NULL);
    return rc;
}

void malphas_vk_swarm_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->swarm_init_pipe) { r->destroy_pipe(r->device, r->swarm_init_pipe, NULL); r->swarm_init_pipe = 0; }
    if (r->swarm_step_pipe) { r->destroy_pipe(r->device, r->swarm_step_pipe, NULL); r->swarm_step_pipe = 0; }
    if (r->swarm_layout)    { r->destroy_pipe_layout(r->device, r->swarm_layout, NULL); r->swarm_layout = 0; }
}

void malphas_vk_swarm_destroy(MalphasVkRenderer* r) {
    if (!r) return;
    malphas_vk_destroy_bda_buffer(r, &r->buf_swarm_pos);
    malphas_vk_destroy_bda_buffer(r, &r->buf_swarm_vel);
    malphas_vk_destroy_bda_buffer(r, &r->buf_swarm_meta);
    r->swarm_count      = 0u;
    r->swarm_needs_init = 0u;
}

static int32_t grow_instance_buffers(MalphasVkRenderer* r, uint32_t new_cap) {
    if (new_cap <= r->instance_capacity) return 0;

    const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const VkFlags ind_usage = ssbo_clr | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;

    BdaBuffer n_xf, n_mt, n_p1, n_p2, n_vf;
    memset(&n_xf, 0, sizeof(n_xf));
    memset(&n_mt, 0, sizeof(n_mt));
    memset(&n_p1, 0, sizeof(n_p1));
    memset(&n_p2, 0, sizeof(n_p2));
    memset(&n_vf, 0, sizeof(n_vf));

    if (malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(GpuInstanceXform), ssbo_clr, dev_local, dev_local, 0u, &n_xf) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(GpuInstanceMeta), ssbo_clr, dev_local, dev_local, 0u, &n_mt) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(VkDrawIndexedIndirectCommand), ind_usage, dev_local, dev_local, 0u, &n_p1) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(VkDrawIndexedIndirectCommand), ind_usage, dev_local, dev_local, 0u, &n_p2) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(uint32_t), ssbo_clr, dev_local, dev_local, 0u, &n_vf) != 0) {
        malphas_vk_destroy_bda_buffer(r, &n_xf);
        malphas_vk_destroy_bda_buffer(r, &n_mt);
        malphas_vk_destroy_bda_buffer(r, &n_p1);
        malphas_vk_destroy_bda_buffer(r, &n_p2);
        malphas_vk_destroy_bda_buffer(r, &n_vf);
        return -3;
    }

    if (r->device && r->device_wait_idle) r->device_wait_idle(r->device);
    malphas_vk_destroy_bda_buffer(r, &r->buf_inst_xform);
    malphas_vk_destroy_bda_buffer(r, &r->buf_inst_meta);
    malphas_vk_destroy_bda_buffer(r, &r->buf_indirect_p1);
    malphas_vk_destroy_bda_buffer(r, &r->buf_indirect_p2);
    malphas_vk_destroy_bda_buffer(r, &r->buf_vis_flags);

    r->buf_inst_xform        = n_xf;
    r->buf_inst_meta         = n_mt;
    r->buf_indirect_p1       = n_p1;
    r->buf_indirect_p2       = n_p2;
    r->buf_vis_flags         = n_vf;
    r->instance_capacity     = new_cap;
    r->scene_buffers_cleared = 0u;
    r->scene_seeded          = 0u;
    return 0;
}

int32_t malphas_vk_swarm_configure(MalphasVkRenderer* r, uint32_t count, uint32_t mode) {
    if (!r || !r->device) return -1;
    if (count > MALPHAS_SWARM_MAX_ENTITIES) count = MALPHAS_SWARM_MAX_ENTITIES;

    if (r->device_wait_idle) r->device_wait_idle(r->device);
    malphas_vk_swarm_destroy(r);
    if (count == 0u) return 0;
    if (!r->swarm_init_pipe || !r->swarm_step_pipe) return -2;

    const uint32_t base_slot = MALPHAS_SWARM_CPU_RESERVE;
    const uint32_t need_cap  = base_slot + count;
    if (need_cap > r->instance_capacity) {
        if (grow_instance_buffers(r, need_cap) != 0) return -3;
    }

    const VkFlags ssbo      = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkDeviceSize soa_bytes = (VkDeviceSize)count * 16ULL;

    if (malphas_vk_create_bda_buffer_ex(r, soa_bytes, ssbo, dev_local, dev_local, 0u, &r->buf_swarm_pos) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, soa_bytes, ssbo, dev_local, dev_local, 0u, &r->buf_swarm_vel) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, soa_bytes, ssbo, dev_local, dev_local, 0u, &r->buf_swarm_meta) != 0) {
        malphas_vk_swarm_destroy(r);
        return -4;
    }

    r->swarm_count      = count;
    r->swarm_base_slot  = base_slot;
    r->swarm_mode       = mode;
    r->swarm_needs_init = 1u;
    fprintf(stderr, "GPU_SWARM | active=%u mode=%u base_slot=%u inst_cap=%u state_vram=%.2fMiB\n",
            count, mode, base_slot, r->instance_capacity,
            (double)(soa_bytes * 3ULL) / (1024.0 * 1024.0));
    return 0;
}

void malphas_vk_swarm_record_pass(
    MalphasVkRenderer* r,
    void*              cmd_buf,
    float              dt,
    float              sim_time
) {
    if (!r || r->swarm_count == 0u || !r->swarm_step_pipe) return;
    VkCommandBuffer cb = (VkCommandBuffer)cmd_buf;

    SwarmPushConstantsGPU spc;
    memset(&spc, 0, sizeof(spc));
    spc.bda_pos_scale   = r->buf_swarm_pos.bda;
    spc.bda_vel_phase   = r->buf_swarm_vel.bda;
    spc.bda_orbit_meta  = r->buf_swarm_meta.bda;
    spc.bda_inst_xform  = r->buf_inst_xform.bda;
    spc.bda_inst_meta   = r->buf_inst_meta.bda;
    spc.bda_mesh_bounds = r->buf_mesh_bounds.bda;
    spc.swarm_count     = r->swarm_count;
    spc.inst_base_slot  = r->swarm_base_slot;
    spc.mesh_count      = r->mesh_count > 0u ? r->mesh_count : 1u;
    spc.material_count  = r->material_count > 0u ? r->material_count : 10u;
    spc.dt              = dt;
    spc.sim_time        = sim_time;
    spc.seed            = 0x51A7F00Du;
    spc.mode            = r->swarm_mode;

    const uint32_t wg = (r->swarm_count + 63u) / 64u;
    if (r->swarm_needs_init) {
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->swarm_init_pipe);
        r->cmd_push_constants(cb, r->swarm_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(spc), &spc);
        r->cmd_dispatch(cb, wg, 1u, 1u);
        VkMemoryBarrier2 mb = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
        };
        VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep);
        r->swarm_needs_init = 0u;
    }

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->swarm_step_pipe);
    r->cmd_push_constants(cb, r->swarm_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(spc), &spc);
    r->cmd_dispatch(cb, wg, 1u, 1u);
}

int32_t malphas_vk_renderer_set_swarm(void* renderer, uint32_t count, uint32_t mode) {
    return malphas_vk_swarm_configure((MalphasVkRenderer*)renderer, count, mode);
}

#else

int32_t malphas_vk_renderer_set_swarm(void* renderer, uint32_t count, uint32_t mode) {
    (void)renderer; (void)count; (void)mode;
    return -1;
}

#endif /* !_WIN32 && !__APPLE__ && !__ANDROID__ && !MALPHAS_RG_STANDALONE */
