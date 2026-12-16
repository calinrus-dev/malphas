#ifndef MALPHAS_ECS_H
#define MALPHAS_ECS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MECS_ABI_VERSION          1u
#define MECS_INVALID_ENTITY       0xFFFFFFFFFFFFFFFFULL

/* Core built-in component mask bits (matches packages/ecs/slab.mojo) */
#define MECS_COMP_TRANSFORM       (1ULL << 0)
#define MECS_COMP_VELOCITY        (1ULL << 1)
#define MECS_COMP_WORLD           (1ULL << 2)
#define MECS_COMP_RENDER          (1ULL << 3)
#define MECS_COMP_HIERARCHY       (1ULL << 4)
#define MECS_COMP_DATA            (1ULL << 7)

typedef struct MecsWorld MecsWorld;

typedef void* (*MecsAllocFn)(uint64_t size_bytes, uint32_t align_bytes);
typedef void  (*MecsFreeFn)(void* ptr, uint64_t size_bytes);

/* Zero-copy 64B-aligned Planar SoA slab view exposed directly to C/C++/Rust/Python. */
typedef struct MecsSlabView {
    uint64_t* entity_ids;
    float*    local_x;
    float*    local_y;
    float*    local_z;
    float*    vel_x;
    float*    vel_y;
    float*    vel_z;
    uint32_t  count;
    uint32_t  arch_index;
    uint32_t  slab_index;
    uint32_t  reserved;
} MecsSlabView;

/* World lifecycle (pass alloc_fn == NULL / free_fn == NULL for built-in 64B aligned allocator). */
uint32_t   mecs_abi_version(void);
MecsWorld* mecs_world_create(uint32_t max_entities, MecsAllocFn alloc_fn, MecsFreeFn free_fn);
void       mecs_world_destroy(MecsWorld* world);

/* Entity lifecycle & transform access */
uint64_t   mecs_spawn(MecsWorld* world, uint64_t comp_mask, const float* pos3, const float* vel3);
uint32_t   mecs_spawn_batch(MecsWorld* world, uint64_t comp_mask, uint32_t count, uint64_t* out_ids);
int32_t    mecs_despawn(MecsWorld* world, uint64_t entity_id);
int32_t    mecs_is_alive(const MecsWorld* world, uint64_t entity_id);
uint32_t   mecs_entity_count(const MecsWorld* world);
uint32_t   mecs_archetype_count(const MecsWorld* world);
int32_t    mecs_set_pos(MecsWorld* world, uint64_t entity_id, const float* pos3);
int32_t    mecs_get_pos(const MecsWorld* world, uint64_t entity_id, float* out_pos3);

/* Returns the total number of matching nonempty slabs, even on truncation.
 * NULL queries the count. Otherwise only min(total, max_views) entries are written.
 * Views borrow world storage. Requery after spawning, despawning or loading a
 * snapshot. All views expire when the world is destroyed. */
uint32_t   mecs_iter_slabs(
    const MecsWorld* world,
    uint64_t         required_mask,
    MecsSlabView*    out_views,
    uint32_t         max_views
);

/* Deterministic exact-handle binary snapshots (returns bytes written, or 0 on overflow). */
uint64_t   mecs_snapshot_save(const MecsWorld* world, void* out_buf, uint64_t buf_bytes);
int32_t    mecs_snapshot_load(MecsWorld* world, const void* in_buf, uint64_t buf_bytes);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_ECS_H */
