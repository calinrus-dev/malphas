#include "vk_particles.h"
#include "vk_internal.h"
#include <stdlib.h>
#include <math.h>
#include <string.h>

#define PARTICLE_BYTES    64u   /* Particle64 in particles_vfx.slang */
#define PARTICLE_MAX_STEP 0.05f /* a slow frame must not carry particles through a wall */

typedef struct ParticleDrawGPU {
    VkDrawIndirectCommand cmd;
    uint32_t              draw_count;
} ParticleDrawGPU;

struct MalphasVkParticles {
    VkPipelineLayout       layout;
    VkPipeline             emit_pipe;
    VkPipeline             step_pipe;
    VkPipeline             draw_pipe;
    BdaBuffer              buf_state; /* the particle ring, then the slots of the live ones */
    BdaBuffer              buf_draw[FRAMES_IN_FLIGHT];
    MalphasParticleEmitter queue[MALPHAS_PARTICLE_MAX_EMITS];
    uint32_t               queue_count;
    uint32_t               queued_particles;
    uint32_t               head;
    uint32_t               slots_used;
    uint32_t               seed;
    uint32_t               last_slot;
    float                  live_seconds; /* until the last particle dies */
};

static int32_t particle_table_emit(void* ctx, const void* emitter_80b) {
    return malphas_vk_particles_emit((MalphasVkRenderer*)ctx, (const MalphasParticleEmitter*)emitter_80b);
}

int32_t malphas_vk_particles_create_pipelines(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r->particles) r->particles = (struct MalphasVkParticles*)calloc(1u, sizeof(struct MalphasVkParticles));
    struct MalphasVkParticles* p = r->particles;
    if (!p) return -1;

    const VkPushConstantRange pcr = {
        VK_SHADER_STAGE_COMPUTE_BIT | VK_SHADER_STAGE_VERTEX_BIT, 0u, (uint32_t)sizeof(ParticlePushGPU)
    };
    VkPipelineLayoutCreateInfo plci;
    memset(&plci, 0, sizeof(plci));
    plci.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    plci.pushConstantRangeCount = 1u;
    plci.pPushConstantRanges    = &pcr;
    if (r->create_pipe_layout(r->device, &plci, NULL, &p->layout) != VK_SUCCESS) return -2;

    VkShaderModule emit_cs = malphas_vk_load_spv_module(r, shader_dir, "particles_emit.comp.spv");
    VkShaderModule step_cs = malphas_vk_load_spv_module(r, shader_dir, "particles_step.comp.spv");
    VkShaderModule draw_vs = malphas_vk_load_spv_module(r, shader_dir, "particles.vert.spv");
    VkShaderModule draw_fs = malphas_vk_load_spv_module(r, shader_dir, "particles.frag.spv");
    int32_t rc = -3;
    if (emit_cs && step_cs && draw_vs && draw_fs) {
        VkComputePipelineCreateInfo cpci;
        memset(&cpci, 0, sizeof(cpci));
        cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
        cpci.stage.pName  = "main";
        cpci.stage.module = emit_cs;
        cpci.layout       = p->layout;
        rc = r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &p->emit_pipe) == VK_SUCCESS ? 0 : -4;
        cpci.stage.module = step_cs;
        if (rc == 0 && r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &p->step_pipe) != VK_SUCCESS) rc = -4;
        if (rc == 0 && malphas_vk_build_gfx_pipeline(
                r, draw_vs, draw_fs, p->layout, malphas_vk_post_hdr_format(r), VK_FORMAT_D32_SFLOAT, 2u, 2u, &p->draw_pipe
            ) != 0) rc = -5;
    }
    if (emit_cs) r->destroy_shader_module(r->device, emit_cs, NULL);
    if (step_cs) r->destroy_shader_module(r->device, step_cs, NULL);
    if (draw_vs) r->destroy_shader_module(r->device, draw_vs, NULL);
    if (draw_fs) r->destroy_shader_module(r->device, draw_fs, NULL);

    r->particle_table = (MalphasParticleTable){
        r, particle_table_emit, MALPHAS_PARTICLE_CAPACITY, MALPHAS_PARTICLE_MAX_EMITS
    };
    r->swarm_table.particle_table_offset =
        (uint32_t)(offsetof(MalphasVkRenderer, particle_table) - offsetof(MalphasVkRenderer, swarm_table));
    return rc;
}

void malphas_vk_particles_destroy_pipelines(MalphasVkRenderer* r) {
    struct MalphasVkParticles* p = r->particles;
    if (!p) return;
    if (p->emit_pipe) { r->destroy_pipe(r->device, p->emit_pipe, NULL);     p->emit_pipe = 0; }
    if (p->step_pipe) { r->destroy_pipe(r->device, p->step_pipe, NULL);     p->step_pipe = 0; }
    if (p->draw_pipe) { r->destroy_pipe(r->device, p->draw_pipe, NULL);     p->draw_pipe = 0; }
    if (p->layout)    { r->destroy_pipe_layout(r->device, p->layout, NULL); p->layout = 0; }
}

static void destroy_buffers(MalphasVkRenderer* r, struct MalphasVkParticles* p) {
    malphas_vk_destroy_bda_buffer(r, &p->buf_state);
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) malphas_vk_destroy_bda_buffer(r, &p->buf_draw[i]);
}

void malphas_vk_particles_destroy(MalphasVkRenderer* r) {
    if (!r->particles) return;
    destroy_buffers(r, r->particles);
    malphas_vk_particles_destroy_pipelines(r);
    free(r->particles);
    r->particles = NULL;
}

static int32_t create_buffers(MalphasVkRenderer* r, struct MalphasVkParticles* p) {
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags host_coh  = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    int32_t rc = malphas_vk_create_bda_buffer_ex(
        r, (VkDeviceSize)MALPHAS_PARTICLE_CAPACITY * (PARTICLE_BYTES + sizeof(uint32_t)),
        VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, dev_local, dev_local, 0u, &p->buf_state
    );
    for (uint32_t i = 0u; rc == 0 && i < FRAMES_IN_FLIGHT; ++i) {
        rc = malphas_vk_create_bda_buffer_ex(
            r, sizeof(ParticleDrawGPU), VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
            dev_local | host_coh, host_coh, 1u, &p->buf_draw[i]
        );
    }
    if (rc != 0) destroy_buffers(r, p);
    return rc;
}

int32_t malphas_vk_particles_emit(MalphasVkRenderer* r, const MalphasParticleEmitter* e) {
    struct MalphasVkParticles* p = r->particles;
    if (!p || !p->draw_pipe) return -1;
    if (!e || e->count == 0u || !isfinite(e->lifetime) || !(e->lifetime > 0.0f)) return -2;
    if (p->queue_count == MALPHAS_PARTICLE_MAX_EMITS || e->count > MALPHAS_PARTICLE_CAPACITY - p->queued_particles) return -3;
    if (!p->buf_state.buf && create_buffers(r, p) != 0) return -4;
    if (!malphas_vk_particles_active(r)) p->head = p->slots_used = 0u;
    p->queue[p->queue_count++] = *e;
    p->queued_particles += e->count;
    if (e->lifetime > p->live_seconds) p->live_seconds = e->lifetime;
    return 0;
}

uint32_t malphas_vk_particles_active(const MalphasVkRenderer* r) {
    return r->particles && r->particles->live_seconds > 0.0f && r->particles->draw_pipe ? 1u : 0u;
}

uint32_t malphas_vk_particles_alive(const MalphasVkRenderer* r) {
    const struct MalphasVkParticles* p = r->particles;
    if (!malphas_vk_particles_active(r)) return 0u;
    return ((const ParticleDrawGPU*)p->buf_draw[p->last_slot].mapped)->cmd.instanceCount;
}

static ParticlePushGPU particle_push(const struct MalphasVkParticles* p, uint32_t frame_slot, uint64_t bda_scene) {
    ParticlePushGPU push;
    memset(&push, 0, sizeof(push));
    push.bda_particles = p->buf_state.bda;
    push.bda_alive     = p->buf_state.bda + (uint64_t)MALPHAS_PARTICLE_CAPACITY * PARTICLE_BYTES;
    push.bda_draw      = p->buf_draw[frame_slot].bda;
    push.bda_scene     = bda_scene;
    return push;
}

static void push_and_dispatch(
    MalphasVkRenderer* r, VkCommandBuffer cb, const ParticlePushGPU* push, uint32_t count
) {
    r->cmd_push_constants(
        cb, r->particles->layout, VK_SHADER_STAGE_COMPUTE_BIT | VK_SHADER_STAGE_VERTEX_BIT, 0u, (uint32_t)sizeof(*push), push
    );
    r->cmd_dispatch(cb, (count + 63u) / 64u, 1u, 1u);
}

void malphas_vk_particles_record_step(MalphasVkRenderer* r, void* cmd_buf, uint32_t frame_slot, float dt) {
    struct MalphasVkParticles* p = r->particles;
    VkCommandBuffer cb = (VkCommandBuffer)cmd_buf;
    if (!(dt > 0.0f)) dt = 0.0f;
    if (dt > PARTICLE_MAX_STEP) dt = PARTICLE_MAX_STEP;

    /* The fence of this slot has signaled, so the GPU no longer reads its command. */
    *(ParticleDrawGPU*)p->buf_draw[frame_slot].mapped = (ParticleDrawGPU){ { 6u, 0u, 0u, 0u }, 1u };
    p->last_slot = frame_slot;

    /* Order prior-frame vertex reads and compute writes on shared buf_state before emit/step. */
    const VkMemoryBarrier2 prior_mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
    };
    const VkDependencyInfo prior_dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &prior_mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &prior_dep);

    ParticlePushGPU push = particle_push(p, frame_slot, malphas_vk_sirius_sdf_bda(r));
    push.dt = dt;
    if (p->queue_count > 0u) {
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, p->emit_pipe);
        push.slot_count = MALPHAS_PARTICLE_CAPACITY;
        for (uint32_t i = 0u; i < p->queue_count; ++i) {
            push.emitter    = p->queue[i];
            push.first_slot = p->head;
            push.seed       = ++p->seed;
            push_and_dispatch(r, cb, &push, push.emitter.count);
            p->head = (p->head + push.emitter.count) % MALPHAS_PARTICLE_CAPACITY;
        }
        p->slots_used += p->queued_particles;
        if (p->slots_used > MALPHAS_PARTICLE_CAPACITY) p->slots_used = MALPHAS_PARTICLE_CAPACITY;
        p->queue_count = p->queued_particles = 0u;
        const VkMemoryBarrier2 mb = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
        };
        const VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep);
    }

    push.slot_count = p->slots_used;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, p->step_pipe);
    push_and_dispatch(r, cb, &push, push.slot_count);
    p->live_seconds -= dt;
}

/* Keeps the HDR writes of the opaque and alpha draws ahead of this one, and moves depth between sampling and testing. */
static void depth_barrier(MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t to_test) {
    const VkFlags64 test_stages = VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
    const VkFlags64 read_stages = VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT;
    const uint32_t  test_layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL;
    const uint32_t  read_layout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    VkImageMemoryBarrier2 depth;
    malphas_vk_fill_image_barrier2(
        &depth, r->depth_image, VK_IMAGE_ASPECT_DEPTH_BIT,
        to_test ? read_stages : test_stages,
        to_test ? VK_ACCESS_2_SHADER_SAMPLED_READ_BIT : VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT,
        to_test ? test_stages : read_stages,
        to_test ? VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT : VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        to_test ? read_layout : test_layout, to_test ? test_layout : read_layout
    );
    const VkMemoryBarrier2 color = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
        VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT
    };
    const VkDependencyInfo dep = {
        VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, to_test, &color, 0u, NULL, 1u, &depth
    };
    r->cmd_barrier2(cb, &dep);
}

void malphas_vk_particles_record_draw(
    MalphasVkRenderer* r, void* cmd_buf, uint32_t frame_slot,
    uint32_t vp_x, uint32_t vp_y, uint32_t vp_w, uint32_t vp_h
) {
    struct MalphasVkParticles* p = r->particles;
    VkCommandBuffer cb = (VkCommandBuffer)cmd_buf;
    depth_barrier(r, cb, 1u);

    VkRenderingAttachmentInfo att[2];
    memset(att, 0, sizeof(att));
    att[0].sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    att[0].imageView   = malphas_vk_post_hdr_view(r);
    att[0].imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    att[0].loadOp      = VK_ATTACHMENT_LOAD_OP_LOAD;
    att[0].storeOp     = VK_ATTACHMENT_STORE_OP_STORE;
    att[1].sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    att[1].imageView   = r->depth_view;
    att[1].imageLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL;
    att[1].loadOp      = VK_ATTACHMENT_LOAD_OP_LOAD;
    att[1].storeOp     = VK_ATTACHMENT_STORE_OP_NONE;

    const VkViewport vp = { (float)vp_x, (float)vp_y, (float)vp_w, (float)vp_h, 0.0f, 1.0f };
    const VkRect2D   sc = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };
    VkRenderingInfo ri;
    memset(&ri, 0, sizeof(ri));
    ri.sType                = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri.renderArea           = sc;
    ri.layerCount           = 1u;
    ri.colorAttachmentCount = 1u;
    ri.pColorAttachments    = &att[0];
    ri.pDepthAttachment     = &att[1];

    const ParticlePushGPU push = particle_push(p, frame_slot, r->buf_camera[frame_slot].bda);
    r->cmd_begin_rendering(cb, &ri);
    r->cmd_set_viewport(cb, 0u, 1u, &vp);
    r->cmd_set_scissor(cb, 0u, 1u, &sc);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->draw_pipe);
    r->cmd_push_constants(
        cb, p->layout, VK_SHADER_STAGE_COMPUTE_BIT | VK_SHADER_STAGE_VERTEX_BIT, 0u, (uint32_t)sizeof(push), &push
    );
    /* Lavapipe (LLVM 20.1.2) draws nothing with vkCmdDrawIndirect after the counted draws of the visibility pass. */
    const VkBuffer draw = p->buf_draw[frame_slot].buf;
    r->cmd_draw_indirect_count(
        cb, draw, 0ULL, draw, offsetof(ParticleDrawGPU, draw_count), 1u, (uint32_t)sizeof(VkDrawIndirectCommand)
    );
    r->cmd_end_rendering(cb);
    depth_barrier(r, cb, 0u);
}
