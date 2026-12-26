#ifndef MALPHAS_NAV_H
#define MALPHAS_NAV_H

/*
 * Standalone navigation: walkable grid, path search and crowd steering.
 *
 * Units: meters and seconds on the XZ plane; +Y is up. Grids and agents lie within 1e6 m of the origin.
 * Threads: a grid and a crowd are not synchronized. A path search writes to its grid.
 * Ownership: the library never allocates. A grid or crowd lives in the buffer
 * given to its create call; release it by freeing that buffer.
 * Errors: functions returning int32_t give 0 or more, or a negative MNAV_ERR_*
 * code. A NULL object or required pointer, and any non-finite or out-of-range
 * argument, is MNAV_ERR_INVALID_ARGUMENT or a NULL object. Outputs are left untouched.
 */

#include <stddef.h>
#include <stdint.h>

#ifndef MNAV_API
#  if defined(_WIN32)
#    define MNAV_API __declspec(dllimport)
#  elif defined(__GNUC__)
#    define MNAV_API __attribute__((visibility("default")))
#  else
#    define MNAV_API
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#define MNAV_STATIC_ASSERT(cond) static_assert(cond, #cond)
#else
#define MNAV_STATIC_ASSERT(cond) _Static_assert(cond, #cond)
#endif

#define MNAV_ABI_VERSION            1u
#define MNAV_MAX_SIDE               4095u
#define MNAV_MAX_AGENTS             (1u << 20)
#define MNAV_MAX_PATH_POINTS        (1u << 16)
#define MNAV_OK                     0
#define MNAV_ERR_INVALID_ARGUMENT (-1)
#define MNAV_ERR_CAPACITY         (-3)
#define MNAV_ERR_NOT_BUILT        (-30) /* the grid changed after its last mnav_grid_build */
#define MNAV_PATH_FOUND           0
#define MNAV_PATH_TRUNCATED       1 /* the points are a usable prefix of the path */
#define MNAV_PATH_UNREACHABLE     2
#define MNAV_PATH_START_BLOCKED   3 /* blocked or outside the grid */
#define MNAV_PATH_GOAL_BLOCKED    4

typedef struct MnavGrid MnavGrid;
typedef struct MnavCrowd MnavCrowd;

/* The agent an obstacle is rasterized for. Boxes no higher than step_height do not block it. */
typedef struct MnavAgentShape { float radius, height, step_height; } MnavAgentShape;

/* Columns with one row per agent. They keep their address for the life of the crowd. */
typedef struct MnavCrowdView {
    const float   *pos_xz, *vel_xz; /* x, z pairs */
    const int32_t *path_count, *path_cursor; /* equal once the agent has arrived */
    uint32_t       count, max_agents;
} MnavCrowdView;

MNAV_API uint32_t  mnav_abi_version(void);
/* Size of the buffer of a grid, search memory included, or 0 for a side out of range. */
MNAV_API uint64_t  mnav_grid_required_bytes(uint32_t cols, uint32_t rows);
/* cols cells along X and rows along Z from min_corner3, whose y is the height of the ground.
 * Cells start open. buf may hold anything, at any address. NULL for a short buffer, or cells under 2^-21 of the largest coordinate. */
MNAV_API MnavGrid* mnav_grid_create(uint32_t cols, uint32_t rows, const float* min_corner3, float cell_size, void* buf, uint64_t buf_bytes);
/* Blocks the cells that overlap the box grown by the agent radius. */
MNAV_API int32_t   mnav_grid_block_aabb(MnavGrid* grid, const float* min3, const float* max3, const MnavAgentShape* agent);
/* Links the open cells. Call it after the last obstacle, before any search or crowd step. */
MNAV_API int32_t   mnav_grid_build(MnavGrid* grid);
/* cells[z * cols + x]: links to open neighbors in the low 8 bits, region in the
 * high 24. A blocked cell is 0xFFFFFF00. NULL for a NULL grid. */
MNAV_API const uint32_t* mnav_grid_cells(const MnavGrid* grid);
/* Writes up to max_points turns (x, y, z), the last one at the goal, and returns MNAV_PATH_*. */
MNAV_API int32_t   mnav_find_path(MnavGrid* grid, const float* start3, const float* goal3, float* out_points3, uint32_t max_points, uint32_t* out_count);

/* Size of the buffer of a crowd, or 0 for a count out of range. path_points is per agent. */
MNAV_API uint64_t   mnav_crowd_required_bytes(uint32_t max_agents, uint32_t path_points);
/* neighbor_range covers the largest agent diameter plus a few steps of travel. horizon is
 * the time in seconds in which a collision matters; 2 is a good start. Both are at most 1000. */
MNAV_API MnavCrowd* mnav_crowd_create(uint32_t max_agents, uint32_t path_points, float neighbor_range, float horizon, void* buf, uint64_t buf_bytes);
/* Returns the index of the new agent, which idles until it gets a goal. max_speed is at most 1000. */
MNAV_API int32_t    mnav_crowd_add(MnavCrowd* crowd, const float* pos3, float radius, float max_speed);
/* Searches a path from the agent to the goal, follows it and returns MNAV_PATH_*. Without a path
 * the agent idles. Call it again for an agent that the others pushed off its path. */
MNAV_API int32_t    mnav_crowd_set_goal(MnavCrowd* crowd, MnavGrid* grid, uint32_t agent, const float* goal3);
/* dt_seconds in [0.0001, 1]. No agent moves faster than max_speed, not even to part from one that it overlaps. */
MNAV_API int32_t    mnav_crowd_step(MnavCrowd* crowd, const MnavGrid* grid, float dt_seconds);
MNAV_API int32_t    mnav_crowd_view(const MnavCrowd* crowd, MnavCrowdView* out_view);

MNAV_STATIC_ASSERT(sizeof(void*) == 8 && sizeof(MnavAgentShape) == 12);
MNAV_STATIC_ASSERT(sizeof(MnavCrowdView) == 40 && offsetof(MnavCrowdView, count) == 32);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_NAV_H */
