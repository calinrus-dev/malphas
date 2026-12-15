#ifndef MALPHAS_VK_SWARM_H
#define MALPHAS_VK_SWARM_H

/*
 * Opt-in Hybrid GPU-Resident ECS (RESIDENCY_GPU_SWARM) Vulkan 1.3 compute backend.
 * Zero VRAM allocated and zero dispatches emitted when swarm_count == 0 (0.0% CPU_HOT tax).
 */
#include "malphas_abi.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_SWARM_MAX_ENTITIES 1048576u
#define MALPHAS_SWARM_CPU_RESERVE  4096u

typedef struct SwarmPushConstantsGPU {
    uint64_t bda_pos_scale;
    uint64_t bda_vel_phase;
    uint64_t bda_orbit_meta;
    uint64_t bda_inst_xform;
    uint64_t bda_inst_meta;
    uint64_t bda_mesh_bounds;
    uint32_t swarm_count;
    uint32_t inst_base_slot;
    uint32_t mesh_count;
    uint32_t material_count;
    float    dt;
    float    sim_time;
    uint32_t seed;
    uint32_t mode;
} SwarmPushConstantsGPU;
MALPHAS_STATIC_ASSERT(sizeof(SwarmPushConstantsGPU) == 80, "SwarmPushConstantsGPU must be 80 bytes <= 128B");

struct MalphasVkRenderer;

int32_t malphas_vk_swarm_create_pipelines(struct MalphasVkRenderer* r, const char* shader_dir);
void    malphas_vk_swarm_destroy_pipelines(struct MalphasVkRenderer* r);
int32_t malphas_vk_swarm_configure(struct MalphasVkRenderer* r, uint32_t count, uint32_t mode);
void    malphas_vk_swarm_destroy(struct MalphasVkRenderer* r);
void    malphas_vk_swarm_record_pass(
    struct MalphasVkRenderer* r,
    void*                     cmd_buf,
    float                     dt,
    float                     sim_time
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_SWARM_H */
