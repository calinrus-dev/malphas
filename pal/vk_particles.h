#ifndef MALPHAS_VK_PARTICLES_H
#define MALPHAS_VK_PARTICLES_H

/*
 * GPU particles: compute emission and integration, then an indirect billboard draw into the HDR target.
 * The first burst allocates the buffers. Without live particles a frame records no pass.
 */
#include "malphas_abi.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_PARTICLE_CAPACITY  131072u
#define MALPHAS_PARTICLE_MAX_EMITS 32u

typedef struct ParticlePushGPU {
    uint64_t               bda_particles;
    uint64_t               bda_alive;
    uint64_t               bda_draw;
    uint64_t               bda_scene; /* step: SDF clipmap or 0. draw: camera. */
    MalphasParticleEmitter emitter;
    uint32_t               first_slot;
    uint32_t               slot_count;
    uint32_t               seed;
    float                  dt;
} ParticlePushGPU;
MALPHAS_STATIC_ASSERT(sizeof(ParticlePushGPU) == 128, "ParticlePushGPU must be 128 bytes");

struct MalphasVkRenderer;

int32_t  malphas_vk_particles_create_pipelines(struct MalphasVkRenderer* r, const char* shader_dir);
void     malphas_vk_particles_destroy_pipelines(struct MalphasVkRenderer* r);
void     malphas_vk_particles_destroy(struct MalphasVkRenderer* r);
int32_t  malphas_vk_particles_emit(struct MalphasVkRenderer* r, const MalphasParticleEmitter* emitter);
uint32_t malphas_vk_particles_active(const struct MalphasVkRenderer* r);
/* Particles that the last recorded frame drew. The device must be idle. */
uint32_t malphas_vk_particles_alive(const struct MalphasVkRenderer* r);
void     malphas_vk_particles_record_step(struct MalphasVkRenderer* r, void* cmd_buf, uint32_t frame_slot, float dt);
void     malphas_vk_particles_record_draw(
    struct MalphasVkRenderer* r, void* cmd_buf, uint32_t frame_slot,
    uint32_t vp_x, uint32_t vp_y, uint32_t vp_w, uint32_t vp_h
);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_PARTICLES_H */
