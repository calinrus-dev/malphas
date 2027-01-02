#ifndef MALPHAS_VK_SWARM_H
#define MALPHAS_VK_SWARM_H

/*
 * Opt-in Hybrid GPU-Resident ECS (RESIDENCY_GPU_SWARM) Vulkan 1.3 compute backend.
 * Zero VRAM allocated and zero dispatches emitted when swarm_count == 0 (0.0% CPU_HOT tax).
 * Dynamic swarm state: O(1) alive_bitset, atomic GPU free-list, incremental compaction,
 * and coherent N+1 GpuToCpuEventRing (zero WC BAR reads).
 */
#include "malphas_abi.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_SWARM_MAX_ENTITIES    1048576u
#define MALPHAS_SWARM_CPU_RESERVE     65536u
#define MALPHAS_SWARM_EVENT_RING_CAP  1024u

#define MALPHAS_SWARM_EVT_BOUNDARY    1u
#define MALPHAS_SWARM_EVT_DESPAWN     2u
#define MALPHAS_SWARM_EVT_RESPAWN     3u

/* MalphasVoxelInstance32 (32B POD) & MALPHAS_SWARM_MODE_EXTERNAL_VOXEL (2u) live in malphas_abi.h. */
MALPHAS_STATIC_ASSERT(sizeof(MalphasVoxelInstance32) == 32, "MalphasVoxelInstance32 must remain 32 bytes");

typedef struct GpuSwarmEvent32 {
    uint32_t entity_id;
    uint32_t event_kind;
    uint32_t frame_index;
    uint32_t payload_u32;
    float    pos[3];
    float    scalar;
} GpuSwarmEvent32;
MALPHAS_STATIC_ASSERT(sizeof(GpuSwarmEvent32) == 32, "GpuSwarmEvent32 must be 32 bytes");

typedef struct GpuSwarmControl64 {
    uint32_t alive_count;
    uint32_t free_head;
    uint32_t compaction_cursor;
    uint32_t event_write_head;
    uint32_t event_dropped;
    uint32_t despawn_count;
    uint32_t respawn_count;
    uint32_t frame_index;
    uint32_t pad[8];
} GpuSwarmControl64;
MALPHAS_STATIC_ASSERT(sizeof(GpuSwarmControl64) == 64, "GpuSwarmControl64 must be 64 bytes");

typedef struct SwarmPushConstantsGPU {
    uint64_t bda_pos_scale;
    uint64_t bda_vel_phase;
    uint64_t bda_orbit_meta;
    uint64_t bda_inst_xform;
    uint64_t bda_inst_meta;
    uint64_t bda_mesh_bounds;
    uint64_t bda_alive_bitset;
    uint64_t bda_free_stack;
    uint64_t bda_control;
    uint64_t bda_event_ring;
    uint32_t swarm_count;
    uint32_t inst_base_slot;
    uint32_t mesh_count;
    uint32_t material_count;
    float    dt;
    float    sim_time;
    uint32_t seed;
    uint32_t mode;
    uint32_t dirty_first;
    uint32_t dirty_count;
} SwarmPushConstantsGPU;
MALPHAS_STATIC_ASSERT(sizeof(SwarmPushConstantsGPU) == 120, "SwarmPushConstantsGPU must be 120 bytes <= 128B");

/* Cells that the external voxels occupy around the camera, for shadow and GI rays. See shaders/voxel_grid.slang. */
#define MALPHAS_VOXEL_GRID_DIM   128u
#define MALPHAS_VOXEL_GRID_CELLS (64u + 4096u * 4u) /* offset of the cells, after the header and the brick flags */
#define MALPHAS_VOXEL_GRID_LAMPS (MALPHAS_VOXEL_GRID_CELLS + MALPHAS_VOXEL_GRID_DIM * MALPHAS_VOXEL_GRID_DIM * MALPHAS_VOXEL_GRID_DIM * 8u)
#define MALPHAS_VOXEL_MAX_LAMPS  1024u /* emissive voxels that GI samples. With more in the window, only bounces find them */
#define MALPHAS_VOXEL_GRID_BYTES (MALPHAS_VOXEL_GRID_LAMPS + MALPHAS_VOXEL_MAX_LAMPS * 4u)

typedef struct VoxelGridPushGPU {
    uint64_t bda_grid;
    uint64_t bda_xforms; /* instance rows of the first voxel */
    uint64_t bda_metas;
    float    origin[3];  /* world position of the corner of the first cell */
    float    cell;       /* edge in metres */
    uint32_t count;
    uint32_t pad;
} VoxelGridPushGPU;
MALPHAS_STATIC_ASSERT(sizeof(VoxelGridPushGPU) == 48, "VoxelGridPushGPU must be 48 bytes");

struct MalphasVkRenderer;

int32_t  malphas_vk_swarm_create_pipelines(struct MalphasVkRenderer* r, const char* shader_dir);
void     malphas_vk_swarm_destroy_pipelines(struct MalphasVkRenderer* r);
int32_t  malphas_vk_swarm_configure(struct MalphasVkRenderer* r, uint32_t count, uint32_t mode);
int32_t  malphas_vk_swarm_write_voxels(
    struct MalphasVkRenderer*     r,
    uint32_t                      first_slot,
    const MalphasVoxelInstance32* voxels_ptr,
    uint32_t                      count
);
void     malphas_vk_swarm_destroy(struct MalphasVkRenderer* r);
void     malphas_vk_swarm_record_pass(
    struct MalphasVkRenderer* r,
    void*                     cmd_buf,
    uint32_t                  frame_slot,
    uint32_t                  frame_index,
    float                     dt,
    float                     sim_time
);
/* Moves the voxel grid with the camera. Returns its address, or 0 without visible external voxels. Call it before the
 * frame graph is built: it decides whether this frame needs the grid pass. */
uint64_t malphas_vk_swarm_follow_grid(struct MalphasVkRenderer* r, const float camera[3]);
uint32_t malphas_vk_swarm_grid_stale(const struct MalphasVkRenderer* r);
void     malphas_vk_swarm_record_grid(struct MalphasVkRenderer* r, void* cmd_buf);
/* Number of boxes around the cubes that changed since the last call, more than DIRTY_AABB_CAPACITY if some are missing.
 * record_boxes copies them behind the first `first` boxes of the scene. */
uint32_t malphas_vk_swarm_take_boxes(struct MalphasVkRenderer* r, uint32_t frame_slot, uint32_t first);
void     malphas_vk_swarm_record_boxes(struct MalphasVkRenderer* r, void* cmd_buf, uint32_t frame_slot, uint32_t first, uint32_t count);
uint32_t malphas_vk_swarm_drain_events(
    struct MalphasVkRenderer* r,
    uint32_t                  completed_slot,
    GpuSwarmEvent32*          out_events,
    uint32_t                  max_events,
    uint32_t*                 out_alive_count
);
uint32_t malphas_vk_swarm_last_event_count(const struct MalphasVkRenderer* r);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_SWARM_H */
