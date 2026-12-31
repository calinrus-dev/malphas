#ifndef MALPHAS_ECS_H
#define MALPHAS_ECS_H

/*
 * Standalone planar ECS.
 *
 * Threads: a world is not synchronized. Only mecs_cmd_push() with distinct
 * `worker` values may run concurrently.
 * Ownership: the caller owns every buffer it passes. Pointers in a view borrow
 * world storage.
 * Errors: functions returning int32_t give MECS_OK or a negative MECS_ERR_*
 * code. A NULL world or a NULL required pointer is MECS_ERR_INVALID_ARGUMENT, or
 * 0 for functions returning a count or an address.
 */

#include <stddef.h>
#include <stdint.h>

#ifndef MECS_API
#  if defined(_WIN32)
#    define MECS_API __declspec(dllimport)
#  elif defined(__GNUC__)
#    define MECS_API __attribute__((visibility("default")))
#  else
#    define MECS_API
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#define MECS_STATIC_ASSERT(cond) static_assert(cond, #cond)
#else
#define MECS_STATIC_ASSERT(cond) _Static_assert(cond, #cond)
#endif

#define MECS_ABI_VERSION          1u
#define MECS_INVALID_ENTITY       0xFFFFFFFFFFFFFFFFULL

#define MECS_OK                      0
#define MECS_ERR_INVALID_ARGUMENT  (-1)
#define MECS_ERR_STALE_HANDLE      (-2)  /* the entity is not alive */
#define MECS_ERR_CAPACITY          (-3)  /* a world limit or a failed allocation */
#define MECS_ERR_OUT_OF_MEMORY     (-4)
#define MECS_ERR_MISSING_COMPONENT (-20) /* the entity lacks the component or relation */
#define MECS_ERR_NOT_REGISTERED    (-21) /* unknown component or relation id */
#define MECS_ERR_SCHEMA_MISMATCH   (-22) /* same name or snapshot, different layout */
#define MECS_ERR_BAD_SNAPSHOT      (-23)
#define MECS_ERR_HIERARCHY         (-24) /* cycle, too deep, or a parent with children */

/* Built-in component ids (matches packages/ecs/slab.mojo) */
#define MECS_ID_TRANSFORM         0u  /* float[3] local position */
#define MECS_ID_VELOCITY          1u  /* float[3] linear velocity */
#define MECS_ID_WORLD             2u  /* float[3] world position, read only */
#define MECS_ID_RENDER            3u
#define MECS_ID_HIERARCHY         4u
#define MECS_ID_PREFAB            5u
#define MECS_ID_DISABLED          6u
#define MECS_ID_DATA              7u  /* float */

#define MECS_COMP_TRANSFORM       (1ULL << 0)
#define MECS_COMP_VELOCITY        (1ULL << 1)
#define MECS_COMP_WORLD           (1ULL << 2)
#define MECS_COMP_RENDER          (1ULL << 3)
#define MECS_COMP_HIERARCHY       (1ULL << 4)
#define MECS_COMP_PREFAB          (1ULL << 5)
#define MECS_COMP_DISABLED        (1ULL << 6)
#define MECS_COMP_DATA            (1ULL << 7)

typedef struct MecsWorld MecsWorld;

/*
 * Allocator callbacks. align_bytes is a power of two, at least 64, and
 * size_bytes is a multiple of it, so aligned_alloc() accepts both. The memory
 * need not be zeroed. free_fn receives the size that was allocated.
 */
typedef void* (*MecsAllocFn)(uint64_t size_bytes, uint32_t align_bytes);
typedef void  (*MecsFreeFn)(void* ptr, uint64_t size_bytes);

/* ---- World ------------------------------------------------------------- */

MECS_API uint32_t mecs_abi_version(void);

/* Holds at least max_entities live entities (minimum 64). Pass both callbacks or
 * neither; NULL is returned for one alone, or when allocation fails. */
MECS_API MecsWorld* mecs_world_create(uint32_t max_entities, MecsAllocFn alloc_fn, MecsFreeFn free_fn);
MECS_API void       mecs_world_destroy(MecsWorld* world);
/* Despawns every entity and drops queued commands. Registrations are kept and
 * old handles stay stale. */
MECS_API int32_t    mecs_world_clear(MecsWorld* world);

/* ---- Entities ---------------------------------------------------------- */

/*
 * Every entity has TRANSFORM; a velocity adds VELOCITY and HIERARCHY adds WORLD.
 * pos3 and vel3 may be NULL. Returns MECS_INVALID_ENTITY when the world is full
 * or a value is not finite.
 */
MECS_API uint64_t mecs_spawn(MecsWorld* world, uint64_t comp_mask, const float* pos3, const float* vel3);
/* Both return the number spawned. out_ids may be NULL, else it holds `count`. */
MECS_API uint32_t mecs_spawn_batch(MecsWorld* world, uint64_t comp_mask, uint32_t count, uint64_t* out_ids);
/* mask4 has one bit per component id (256 bits). Unknown or sparse ids spawn nothing. */
MECS_API uint32_t mecs_spawn_archetype(MecsWorld* world, const uint64_t* mask4, uint32_t count, uint64_t* out_ids);
/* Spawns copies of a source entity, normally a MECS_COMP_PREFAB one: copies its
 * table components without MECS_COMP_PREFAB and adds the is-a relation. Sparse
 * components are not copied. */
MECS_API uint32_t mecs_instantiate(MecsWorld* world, uint64_t prefab, uint32_t count, uint64_t* out_ids);
MECS_API int32_t  mecs_despawn(MecsWorld* world, uint64_t entity_id);
/* Also despawns descendants. Returns how many entities were despawned. */
MECS_API int32_t  mecs_despawn_recursive(MecsWorld* world, uint64_t entity_id);
MECS_API int32_t  mecs_is_alive(const MecsWorld* world, uint64_t entity_id);
MECS_API uint32_t mecs_entity_count(const MecsWorld* world);
MECS_API uint32_t mecs_archetype_count(const MecsWorld* world);
MECS_API int32_t  mecs_set_pos(MecsWorld* world, uint64_t entity_id, const float* pos3);
MECS_API int32_t  mecs_get_pos(const MecsWorld* world, uint64_t entity_id, float* out_pos3);

/* ---- Components -------------------------------------------------------- */

#define MECS_STORAGE_TABLE   0u /* one contiguous column of structs */
#define MECS_STORAGE_PLANAR  1u /* one column per declared field */
#define MECS_STORAGE_SPARSE  2u /* outside archetypes; no slab views or queries */
#define MECS_STORAGE_TAG     3u /* no data */

#define MECS_MAX_COMPONENT_BYTES 4096u
#define MECS_MAX_PLANAR_FIELDS   16u

typedef struct MecsFieldDesc {
    uint32_t offset;     /* from the start of the struct, a multiple of size_bytes */
    uint32_t size_bytes; /* 1, 2, 4 or 8 */
} MecsFieldDesc;

typedef struct MecsComponentDesc {
    const char*          name;        /* 1 to 31 bytes, unique */
    const MecsFieldDesc* fields;      /* PLANAR only, else NULL */
    uint32_t             field_count; /* 1 to MECS_MAX_PLANAR_FIELDS for PLANAR, else 0 */
    uint32_t             size_bytes;  /* 0 for TAG, else up to MECS_MAX_COMPONENT_BYTES */
    uint32_t             align_bytes; /* power of two up to 64 that divides size_bytes */
    uint32_t             storage;     /* MECS_STORAGE_* */
} MecsComponentDesc;

typedef struct MecsComponentInfo {
    uint32_t size_bytes; /* bytes read and written by get/set_component */
    uint32_t align_bytes;
    uint32_t storage;
    uint32_t field_count;
    char     name[32];
} MecsComponentInfo;

/* Returns the new component id. The same name and layout returns the same id. */
MECS_API int32_t mecs_register_component(MecsWorld* world, const MecsComponentDesc* desc);
MECS_API int32_t mecs_find_component(const MecsWorld* world, const char* name);
MECS_API int32_t mecs_get_component_info(const MecsWorld* world, uint32_t component, MecsComponentInfo* out_info);

/* Added components start zeroed. Adding HIERARCHY also adds WORLD. */
MECS_API int32_t mecs_add_component(MecsWorld* world, uint64_t entity_id, uint32_t component);
/* TRANSFORM cannot be removed, nor HIERARCHY from a parent. */
MECS_API int32_t mecs_remove_component(MecsWorld* world, uint64_t entity_id, uint32_t component);
/* 1 or 0, or a negative code. */
MECS_API int32_t mecs_has_component(const MecsWorld* world, uint64_t entity_id, uint32_t component);
/* Copy one value in or out. set adds the component when missing. Built-ins:
 * TRANSFORM, VELOCITY, DATA, and WORLD for reading. */
MECS_API int32_t mecs_set_component(MecsWorld* world, uint64_t entity_id, uint32_t component, const void* data);
MECS_API int32_t mecs_get_component(const MecsWorld* world, uint64_t entity_id, uint32_t component, void* out_data);

/* ---- Slabs, queries and change tracking -------------------------------- */

/*
 * Columns of one slab, `count` rows each, 64-byte aligned. A column the slab
 * lacks is NULL. Views borrow world storage: query again after anything that
 * spawns, despawns, adds or removes components, or loads a snapshot. All views
 * expire when the world is destroyed.
 */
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

/* Returns the number of matching nonempty slabs, even on truncation. NULL
 * queries the count. Otherwise only min(total, max_views) entries are written. */
MECS_API uint32_t mecs_iter_slabs(
    const MecsWorld* world,
    uint64_t         required_mask,
    MecsSlabView*    out_views,
    uint32_t         max_views
);

typedef struct MecsQuery {
    uint64_t all[4];  /* every listed component */
    uint64_t any[4];  /* at least one, when not empty */
    uint64_t none[4]; /* none of these */
    uint32_t changed_component;
    uint32_t changed_since; /* 0 disables the change filter */
} MecsQuery;

/* mecs_iter_slabs() with a full query. Sparse component ids are invalid here. */
MECS_API int32_t mecs_query_slabs(const MecsWorld* world, const MecsQuery* query, MecsSlabView* out_views, uint32_t max_views);
/* Column of `component` in a current view: the array of structs (TABLE, field 0),
 * one field array (PLANAR), or one float array (built-ins). NULL when absent. */
MECS_API void*   mecs_slab_column(const MecsWorld* world, const MecsSlabView* view, uint32_t component, uint32_t field);

typedef struct MecsSparseView {
    const uint64_t* entity_ids;
    void*           data;   /* count values of stride_bytes each */
    const uint32_t* epochs; /* epoch of the last write of each value */
    uint32_t        count;
    uint32_t        stride_bytes;
} MecsSparseView;

MECS_API int32_t mecs_sparse_view(const MecsWorld* world, uint32_t component, MecsSparseView* out_view);

/*
 * Writes through these calls are stamped with the current epoch. To see what
 * changes from now on: seen = mecs_epoch(w); mecs_advance_epoch(w); and later
 * query with changed_since = seen. Writes through view pointers are not stamped
 * until mecs_slab_mark_changed() is called.
 */
MECS_API uint32_t mecs_epoch(const MecsWorld* world);
MECS_API uint32_t mecs_advance_epoch(MecsWorld* world);
/* Bit i covers rows 8i to 8i+7. Built-in components share one epoch per row. */
MECS_API uint64_t mecs_slab_changed_tiles(const MecsWorld* world, const MecsSlabView* view, uint32_t component, uint32_t since_epoch);
MECS_API int32_t  mecs_slab_mark_changed(MecsWorld* world, const MecsSlabView* view, uint32_t component);

/* ---- Deferred commands ------------------------------------------------- */

#define MECS_CMD_DESPAWN           1u
#define MECS_CMD_DESPAWN_RECURSIVE 2u
#define MECS_CMD_ADD_COMPONENT     3u
#define MECS_CMD_REMOVE_COMPONENT  4u
#define MECS_CMD_SET_COMPONENT     5u /* data is copied at push time */
#define MECS_CMD_SET_PARENT        6u /* target is the parent */
#define MECS_CMD_ADD_RELATION      7u /* component is the relation id */
#define MECS_CMD_REMOVE_RELATION   8u
#define MECS_MAX_WORKERS           64u

typedef struct MecsCommand {
    uint32_t    op;
    uint32_t    component;
    uint64_t    entity;
    uint64_t    target;
    const void* data;
} MecsCommand;

/* Allocates the queues. Call once before pushing from any thread. */
MECS_API int32_t mecs_cmd_reserve(MecsWorld* world);
/* MECS_ERR_CAPACITY when the worker's queue (2048 commands, 64 KiB) is full. */
MECS_API int32_t mecs_cmd_push(MecsWorld* world, uint32_t worker, const MecsCommand* command);
/* Applies in worker, then push order, and empties the queues. Returns how many
 * succeeded; the rest follow the rules of the direct calls and are skipped. */
MECS_API int32_t mecs_cmd_flush(MecsWorld* world);

/* ---- Relations and hierarchy ------------------------------------------- */

#define MECS_REL_IS_A               1u
#define MECS_REL_CHILD_OF           2u
#define MECS_REL_EXCLUSIVE          1u /* one target per source */
#define MECS_REL_ON_DELETE_REMOVE   2u
#define MECS_REL_ON_DELETE_CASCADE  4u

/* Returns the relation id. Ids 1 and 2 are maintained by mecs_instantiate() and
 * mecs_set_parent() and cannot be edited directly. */
MECS_API int32_t mecs_register_relation(MecsWorld* world, const char* name, uint32_t flags);
MECS_API int32_t mecs_add_relation(MecsWorld* world, uint64_t source, uint32_t relation, uint64_t target);
MECS_API int32_t mecs_remove_relation(MecsWorld* world, uint64_t source, uint32_t relation, uint64_t target);
MECS_API int32_t mecs_has_relation(const MecsWorld* world, uint64_t source, uint32_t relation, uint64_t target);

typedef struct MecsRelationQuery {
    uint64_t source;   /* 0 matches any */
    uint64_t target;   /* 0 matches any; source and target cannot both be 0 */
    uint32_t relation; /* 0 matches any */
    uint32_t reserved; /* 0 */
} MecsRelationQuery;

/* Writes the other end of each matching edge: targets when source is set, else
 * sources. Returns the total number of matches, even on truncation. */
MECS_API int32_t mecs_query_relation(const MecsWorld* world, const MecsRelationQuery* query, uint64_t* out_entities, uint32_t max_entities);

/* parent 0 or MECS_INVALID_ENTITY detaches. */
MECS_API int32_t mecs_set_parent(MecsWorld* world, uint64_t child, uint64_t parent);
MECS_API int32_t mecs_get_parent(const MecsWorld* world, uint64_t child, uint64_t* out_parent);
/* Writes every WORLD position as the sum of local positions up the parent chain. */
MECS_API int32_t mecs_update_world_positions(MecsWorld* world);

/* ---- Snapshots --------------------------------------------------------- */

/* Exact-handle binary snapshots. save returns the bytes written, or 0 when the
 * buffer is too small or the scratch block that orders relation edges cannot be
 * allocated (4 bytes per edge slot ever used, freed ones included, rounded up to
 * 4 KiB). load leaves the world unchanged on failure, and needs the same
 * component registrations. Queued commands are dropped. */
MECS_API uint64_t mecs_snapshot_bytes(MecsWorld* world);
MECS_API uint64_t mecs_snapshot_save(const MecsWorld* world, void* out_buf, uint64_t buf_bytes);
MECS_API int32_t  mecs_snapshot_load(MecsWorld* world, const void* in_buf, uint64_t buf_bytes);

MECS_STATIC_ASSERT(sizeof(void*) == 8);
MECS_STATIC_ASSERT(sizeof(MecsSlabView) == 72 && offsetof(MecsSlabView, count) == 56);
MECS_STATIC_ASSERT(sizeof(MecsFieldDesc) == 8);
MECS_STATIC_ASSERT(sizeof(MecsComponentDesc) == 32 && offsetof(MecsComponentDesc, field_count) == 16);
MECS_STATIC_ASSERT(sizeof(MecsComponentInfo) == 48 && offsetof(MecsComponentInfo, name) == 16);
MECS_STATIC_ASSERT(sizeof(MecsQuery) == 104 && offsetof(MecsQuery, changed_component) == 96);
MECS_STATIC_ASSERT(sizeof(MecsSparseView) == 32 && offsetof(MecsSparseView, count) == 24);
MECS_STATIC_ASSERT(sizeof(MecsCommand) == 32 && offsetof(MecsCommand, data) == 24);
MECS_STATIC_ASSERT(sizeof(MecsRelationQuery) == 24 && offsetof(MecsRelationQuery, relation) == 16);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_ECS_H */
