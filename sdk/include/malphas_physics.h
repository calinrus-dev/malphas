#ifndef MALPHAS_PHYSICS_H
#define MALPHAS_PHYSICS_H

#include <stddef.h>
#include <stdint.h>

#ifndef MPHYS_API
#  if defined(_WIN32)
#    define MPHYS_API __declspec(dllimport)
#  elif defined(__GNUC__)
#    define MPHYS_API __attribute__((visibility("default")))
#  else
#    define MPHYS_API
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define MPHYS_ABI_VERSION         1u
#define MPHYS_INVALID_BODY        0xFFFFFFFFFFFFFFFFULL

#define MPHYS_BODY_STATIC         0u
#define MPHYS_BODY_KINEMATIC      1u
#define MPHYS_BODY_DYNAMIC        2u

#define MPHYS_SHAPE_SPHERE        0u
#define MPHYS_SHAPE_BOX           1u
#define MPHYS_SHAPE_CAPSULE       2u
#define MPHYS_SHAPE_PLANE         3u

typedef struct MphysWorld MphysWorld;

typedef struct MphysBodyDesc {
    uint32_t motion_type;
    uint32_t shape_kind;
    float    pos[3];
    float    vel[3];
    float    half_extents[3];
    float    mass;
    float    restitution;
    float    friction;
    uint32_t pad0;
    uint64_t user_entity_id;
} MphysBodyDesc;

typedef struct MphysHit {
    uint64_t body_handle;
    float    distance_or_toi;
    float    pos[3];
    float    normal[3];
    uint32_t hit;
} MphysHit;

typedef struct MphysCharMoveDesc {
    float    pos[3];
    float    desired_move[3];
    float    radius;
    float    half_height;
    float    step_height;
    float    max_slope_cos;
    float    skin_width;
    uint32_t grounded_in;
} MphysCharMoveDesc;

typedef struct MphysCharMoveResult {
    float    pos[3];
    float    ground_normal[3];
    uint64_t ground_body;
    uint32_t grounded;
    uint32_t pad0;
} MphysCharMoveResult;

/* Zero-copy 64B-aligned Planar SoA body arrays exposed directly to C/C++/Rust/Python. */
typedef struct MphysSoaView {
    float*   pos_x;
    float*   pos_y;
    float*   pos_z;
    float*   vel_x;
    float*   vel_y;
    float*   vel_z;
    uint32_t high_water;
    uint32_t body_count;
} MphysSoaView;

MPHYS_API uint32_t    mphys_abi_version(void);
/* Query the loaded library for the buffer size, including handle and padding (multiple of 64). */
MPHYS_API uint64_t    mphys_world_required_bytes(uint32_t max_bodies);
/* NULL requests one internal allocation. A writable buffer of the queried size at any
 * alignment requires no allocation. Keep it exclusively available until destroy.
 * Creation returns NULL for short buffers. Destroy never frees caller-owned storage. */
MPHYS_API MphysWorld* mphys_world_create(uint32_t max_bodies, void* ext_buf, uint64_t ext_bytes);
MPHYS_API void        mphys_world_destroy(MphysWorld* world);

MPHYS_API uint64_t    mphys_spawn_body(MphysWorld* world, const MphysBodyDesc* desc);
MPHYS_API int32_t     mphys_despawn_body(MphysWorld* world, uint64_t handle);
MPHYS_API int32_t     mphys_step(MphysWorld* world, float dt_seconds);
MPHYS_API int32_t     mphys_get_pos(const MphysWorld* world, uint64_t handle, float* out_pos3);
MPHYS_API int32_t     mphys_set_vel(MphysWorld* world, uint64_t handle, const float* vel3);

MPHYS_API int32_t     mphys_raycast(const MphysWorld* world, const float* origin3, const float* dir3, float max_dist, MphysHit* out_hit);
MPHYS_API int32_t     mphys_sweep_sphere(const MphysWorld* world, const float* start3, const float* end3, float radius, MphysHit* out_hit);
MPHYS_API int32_t     mphys_move_character(const MphysWorld* world, const MphysCharMoveDesc* desc, MphysCharMoveResult* out_res);
MPHYS_API int32_t     mphys_soa_view(const MphysWorld* world, MphysSoaView* out_view);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PHYSICS_H */
