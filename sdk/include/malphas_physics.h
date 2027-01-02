#ifndef MALPHAS_PHYSICS_H
#define MALPHAS_PHYSICS_H

/*
 * Standalone rigid-body physics.
 *
 * Units: meters, seconds, kilograms; +Y is up and gravity defaults to
 * (0, -9.81, 0). Quaternions are x, y, z, w.
 * Threads: a world is not synchronized.
 * Ownership: the caller owns every buffer it passes. Column pointers borrow
 * world storage.
 * Errors: functions returning int32_t give MPHYS_OK or a negative MPHYS_ERR_*
 * code. A NULL world or required pointer, and any non-finite or out-of-range
 * argument, is MPHYS_ERR_INVALID_ARGUMENT, and outputs are left untouched.
 */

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
#define MPHYS_STATIC_ASSERT(cond) static_assert(cond, #cond)
#else
#define MPHYS_STATIC_ASSERT(cond) _Static_assert(cond, #cond)
#endif

#define MPHYS_ABI_VERSION         1u
#define MPHYS_INVALID_BODY        0xFFFFFFFFFFFFFFFFULL

#define MPHYS_OK                     0
#define MPHYS_ERR_INVALID_ARGUMENT (-1)
#define MPHYS_ERR_STALE_HANDLE     (-2)  /* the body is not alive */
#define MPHYS_ERR_CAPACITY         (-3)
#define MPHYS_ERR_NOT_DYNAMIC      (-10) /* impulses and waking need a dynamic body, velocities a dynamic or kinematic one */

#define MPHYS_BODY_STATIC         0u
#define MPHYS_BODY_KINEMATIC      1u
#define MPHYS_BODY_DYNAMIC        2u

#define MPHYS_SHAPE_SPHERE        0u /* half_extents[0] is the radius */
#define MPHYS_SHAPE_BOX           1u /* half widths, all above 0 */
#define MPHYS_SHAPE_CAPSULE       2u /* [0] radius, [1] half height along local Y */
#define MPHYS_SHAPE_PLANE         3u /* half_extents is the normal; pos is a point on it */

/* Raw bits of the MphysBodyColumns flags column. */
#define MPHYS_FLAG_ALIVE          1u
#define MPHYS_FLAG_DYNAMIC        2u
#define MPHYS_FLAG_KINEMATIC      4u
#define MPHYS_FLAG_SLEEPING       8u
#define MPHYS_FLAG_TRIGGER        32u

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

typedef struct MphysBodyInfo {
    uint64_t user_entity_id;
    uint32_t motion_type;
    uint32_t shape_kind;
    uint32_t flags; /* MPHYS_FLAG_SLEEPING and MPHYS_FLAG_TRIGGER */
    float    half_extents[3];
    float    mass;  /* 0 unless dynamic */
    float    restitution;
    float    friction;
    float    linear_damping;
    float    angular_damping;
    uint32_t reserved;
} MphysBodyInfo;

typedef struct MphysStats {
    uint32_t body_count;
    uint32_t awake_count;    /* dynamic bodies */
    uint32_t sleeping_count; /* dynamic bodies */
    uint32_t pair_count;     /* broadphase pairs of the last step */
    uint32_t contact_count;  /* contacts of the last step */
    uint32_t reserved[3];
} MphysStats;

typedef struct MphysCapsuleSweep {
    float    start[3];
    float    end[3];
    float    radius;
    float    half_height;
    uint64_t ignore_body; /* MPHYS_INVALID_BODY to ignore none */
} MphysCapsuleSweep;

/* One 64B-aligned array per field, high_water rows. Test MPHYS_FLAG_ALIVE:
 * despawned rows keep their last values. */
typedef struct MphysBodyColumns {
    float*    pos_x;     float* pos_y;     float* pos_z;
    float*    rot_x;     float* rot_y;     float* rot_z;     float* rot_w;
    float*    vel_x;     float* vel_y;     float* vel_z;
    float*    ang_vel_x; float* ang_vel_y; float* ang_vel_z;
    uint64_t* user_entity_ids;
    uint32_t* generations;
    uint32_t* flags;
    uint32_t  high_water;
    uint32_t  body_count;
} MphysBodyColumns;

#define MPHYS_EVENT_COLLISION     1u
#define MPHYS_EVENT_TRIGGER       2u

typedef struct MphysEvent {
    uint32_t kind;          /* MPHYS_EVENT_* */
    uint32_t began;         /* 1 on a collision whose bodies did not touch in the step before */
    uint64_t user_entity_a; /* of a trigger event, the trigger */
    uint64_t user_entity_b;
    float    pos[3];        /* of a trigger event, the center of body b */
    float    normal[3];
    float    impulse;       /* of the whole step, 0 for a trigger */
    float    penetration;
    uint32_t row_a;         /* rows of MphysBodyColumns */
    uint32_t row_b;
} MphysEvent;

/* ---- World ------------------------------------------------------------- */

MPHYS_API uint32_t mphys_abi_version(void);
/* Query the loaded library for the buffer size, including handle and padding (multiple of 64). */
MPHYS_API uint64_t mphys_world_required_bytes(uint32_t max_bodies);
/* max_bodies is at least 64 and at most 2^28, rounded up to a multiple of 8.
 * NULL requests one internal allocation. A writable buffer of the queried size at any
 * alignment requires no allocation. Keep it exclusively available until destroy.
 * Creation returns NULL for short buffers. Destroy never frees caller-owned storage. */
MPHYS_API MphysWorld* mphys_world_create(uint32_t max_bodies, void* ext_buf, uint64_t ext_bytes);
MPHYS_API void        mphys_world_destroy(MphysWorld* world);
/* Despawns every body. Settings are kept and old handles stay stale. */
MPHYS_API int32_t     mphys_world_clear(MphysWorld* world);
MPHYS_API int32_t     mphys_get_stats(const MphysWorld* world, MphysStats* out_stats);
/* Setting gravity wakes sleeping bodies. */
MPHYS_API int32_t     mphys_set_gravity(MphysWorld* world, const float* gravity3);
MPHYS_API int32_t     mphys_get_gravity(const MphysWorld* world, float* out_gravity3);
/* A body slower than both speeds for delay_seconds falls asleep. */
MPHYS_API int32_t     mphys_set_sleep_thresholds(MphysWorld* world, float linear_speed, float angular_speed, float delay_seconds);
MPHYS_API int32_t     mphys_get_sleep_thresholds(const MphysWorld* world, float* out_linear_angular_delay3);

/* ---- Stepping ---------------------------------------------------------- */

/* One step of dt_seconds, clamped by the solver to [0.0001, 0.05]. */
MPHYS_API int32_t mphys_step(MphysWorld* world, float dt_seconds);
/* Defaults are 1/60 and 4. fixed_dt in [0.0001, 0.05], max_substeps in [1, 1000]. */
MPHYS_API int32_t mphys_set_fixed_step(MphysWorld* world, float fixed_dt, uint32_t max_substeps);
MPHYS_API int32_t mphys_get_fixed_step(const MphysWorld* world, float* out_fixed_dt, uint32_t* out_max_substeps);
/* Accumulates frame_dt and returns the number of fixed steps run. Time beyond
 * max_substeps steps is dropped. out_alpha may be NULL, else it receives the
 * leftover fraction of a step in [0, 1). */
MPHYS_API int32_t mphys_advance(MphysWorld* world, float frame_dt, float* out_alpha);
/* Returns how many events were written, at most max_events. Bodies that overlap a trigger come
 * first, one event per pair, then one event per contact point. Contacts are those of the last
 * step. Overlaps are tested against the poses at the time of the call. */
MPHYS_API int32_t mphys_events(const MphysWorld* world, MphysEvent* out_events, uint32_t max_events);

/* ---- Bodies ------------------------------------------------------------ */

/* Returns MPHYS_INVALID_BODY for an invalid description or a full world, which
 * holds at most 32 planes. Plane normals are normalized. */
MPHYS_API uint64_t mphys_spawn_body(MphysWorld* world, const MphysBodyDesc* desc);
MPHYS_API int32_t  mphys_despawn_body(MphysWorld* world, uint64_t handle);
/* 1 or 0. */
MPHYS_API int32_t  mphys_is_alive(const MphysWorld* world, uint64_t handle);
MPHYS_API int32_t  mphys_get_body_info(const MphysWorld* world, uint64_t handle, MphysBodyInfo* out_info);
MPHYS_API int32_t  mphys_get_pos(const MphysWorld* world, uint64_t handle, float* out_pos3);
/* Setting a pose or velocity wakes the body and does not interpolate from the old pose.
 * Coordinates are at most 1e6 m from the origin. */
MPHYS_API int32_t  mphys_set_pos(MphysWorld* world, uint64_t handle, const float* pos3);
MPHYS_API int32_t  mphys_set_pose(MphysWorld* world, uint64_t handle, const float* pos3, const float* rot4);
MPHYS_API int32_t  mphys_get_pose(const MphysWorld* world, uint64_t handle, float* out_pos3, float* out_rot4);
/* Pose between the last two fixed steps at the current alpha; the current pose
 * after mphys_step(). */
MPHYS_API int32_t  mphys_get_interpolated_pose(const MphysWorld* world, uint64_t handle, float* out_pos3, float* out_rot4);
MPHYS_API int32_t  mphys_set_vel(MphysWorld* world, uint64_t handle, const float* vel3);
MPHYS_API int32_t  mphys_get_vel(const MphysWorld* world, uint64_t handle, float* out_vel3);
MPHYS_API int32_t  mphys_set_ang_vel(MphysWorld* world, uint64_t handle, const float* ang_vel3);
MPHYS_API int32_t  mphys_get_ang_vel(const MphysWorld* world, uint64_t handle, float* out_ang_vel3);
MPHYS_API int32_t  mphys_apply_impulse(MphysWorld* world, uint64_t handle, const float* impulse3);
MPHYS_API int32_t  mphys_apply_impulse_at_point(MphysWorld* world, uint64_t handle, const float* impulse3, const float* world_point3);
MPHYS_API int32_t  mphys_apply_angular_impulse(MphysWorld* world, uint64_t handle, const float* impulse3);
MPHYS_API int32_t  mphys_set_damping(MphysWorld* world, uint64_t handle, float linear, float angular);
/* restitution in [0, 1], friction 0 or more. */
MPHYS_API int32_t  mphys_set_material(MphysWorld* world, uint64_t handle, float restitution, float friction);
/* A trigger is reported by rays and overlaps, and skipped by sweeps. */
MPHYS_API int32_t  mphys_set_trigger(MphysWorld* world, uint64_t handle, uint32_t is_trigger);
MPHYS_API int32_t  mphys_wake_body(MphysWorld* world, uint64_t handle);
/* 1 or 0, or a negative code. */
MPHYS_API int32_t  mphys_is_sleeping(const MphysWorld* world, uint64_t handle);

/* ---- Queries ----------------------------------------------------------- */

/* Return 1 on a hit and 0 on a miss. direction3 must be nonzero, max_dist above 0. */
MPHYS_API int32_t mphys_raycast(const MphysWorld* world, const float* origin3, const float* direction3, float max_dist, MphysHit* out_hit);
MPHYS_API int32_t mphys_sweep_sphere(const MphysWorld* world, const float* start3, const float* end3, float radius, MphysHit* out_hit);
MPHYS_API int32_t mphys_sweep_capsule(const MphysWorld* world, const MphysCapsuleSweep* sweep, MphysHit* out_hit);
/* Returns how many handles were written, at most max_bodies. Planes are not reported. */
MPHYS_API int32_t mphys_overlap_sphere(const MphysWorld* world, const float* center3, float radius, uint64_t* out_bodies, uint32_t max_bodies);
MPHYS_API int32_t mphys_move_character(const MphysWorld* world, const MphysCharMoveDesc* desc, MphysCharMoveResult* out_res);
/* ignore_body is usually the character's own body. */
MPHYS_API int32_t mphys_move_character_ignoring(const MphysWorld* world, const MphysCharMoveDesc* desc, uint64_t ignore_body, MphysCharMoveResult* out_res);

/* ---- Bulk access ------------------------------------------------------- */

/* Column pointers stay valid until the world is destroyed. Writes through them
 * bypass wake-up and bounds updates; prefer the setters. */
MPHYS_API int32_t mphys_soa_view(const MphysWorld* world, MphysSoaView* out_view);
MPHYS_API int32_t mphys_body_columns(const MphysWorld* world, MphysBodyColumns* out_columns);

MPHYS_STATIC_ASSERT(sizeof(void*) == 8);
MPHYS_STATIC_ASSERT(sizeof(MphysBodyDesc) == 72 && offsetof(MphysBodyDesc, user_entity_id) == 64);
MPHYS_STATIC_ASSERT(sizeof(MphysHit) == 40 && offsetof(MphysHit, hit) == 36);
MPHYS_STATIC_ASSERT(sizeof(MphysCharMoveDesc) == 48 && offsetof(MphysCharMoveDesc, grounded_in) == 44);
MPHYS_STATIC_ASSERT(sizeof(MphysCharMoveResult) == 40 && offsetof(MphysCharMoveResult, ground_body) == 24);
MPHYS_STATIC_ASSERT(sizeof(MphysSoaView) == 56 && offsetof(MphysSoaView, high_water) == 48);
MPHYS_STATIC_ASSERT(sizeof(MphysBodyInfo) == 56 && offsetof(MphysBodyInfo, half_extents) == 20);
MPHYS_STATIC_ASSERT(sizeof(MphysStats) == 32);
MPHYS_STATIC_ASSERT(sizeof(MphysCapsuleSweep) == 40 && offsetof(MphysCapsuleSweep, ignore_body) == 32);
MPHYS_STATIC_ASSERT(sizeof(MphysBodyColumns) == 136 && offsetof(MphysBodyColumns, high_water) == 128);
MPHYS_STATIC_ASSERT(sizeof(MphysEvent) == 64 && offsetof(MphysEvent, pos) == 24 && offsetof(MphysEvent, row_a) == 56);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PHYSICS_H */
