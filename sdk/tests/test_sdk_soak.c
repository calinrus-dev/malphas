/* Repeats whole world lifetimes against both libraries, next to one long-lived ECS world. */
#include "malphas_ecs.h"
#include "malphas_physics.h"
#include "test_sdk_common.h"

enum { ENTITIES = 512, BODIES = 64, STEPS = 8, CHURN = 32, RSS_LIMIT_KIB = 512 };

static const MecsFieldDesc UV_FIELDS[] = { { 0, 4 }, { 4, 4 } };
static const MphysBodyDesc FLOOR = { .shape_kind = MPHYS_SHAPE_PLANE, .half_extents = { 0, 1, 0 }, .friction = 0.5f };

/* Resident set in KiB, or 0 where /proc is missing. */
static long rss_kib(void)
{
    char line[128];
    long kib = 0;
    FILE* f = fopen("/proc/self/status", "r");
    if (!f) return 0;
    while (fgets(line, sizeof line, f) && sscanf(line, "VmRSS: %ld", &kib) != 1) {}
    fclose(f);
    return kib;
}

static uint32_t register_uv(MecsWorld* w)
{
    MecsComponentDesc d = { "uv", UV_FIELDS, 2, 8, 4, MECS_STORAGE_PLANAR };
    int32_t id = mecs_register_component(w, &d);
    CHECK(id >= 8);
    return (uint32_t)id;
}

static void check_dead_entity(MecsWorld* w, uint64_t id)
{
    float p[3] = { 1, 2, 3 };
    CHECK(mecs_is_alive(w, id) == 0);
    CHECK(mecs_get_pos(w, id, p) == MECS_ERR_STALE_HANDLE && p[0] == 1);
    CHECK(mecs_set_pos(w, id, p) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_despawn(w, id) == MECS_ERR_STALE_HANDLE);
}

static void check_dead_body(MphysWorld* w, uint64_t id)
{
    float v[3] = { 1, 2, 3 };
    CHECK(mphys_is_alive(w, id) == 0);
    CHECK(mphys_get_pos(w, id, v) == MPHYS_ERR_STALE_HANDLE && v[0] == 1);
    CHECK(mphys_apply_impulse(w, id, v) == MPHYS_ERR_STALE_HANDLE);
    CHECK(mphys_despawn_body(w, id) == MPHYS_ERR_STALE_HANDLE);
}

static void check_null_arguments(MecsWorld* ecs, MphysWorld* phys, uint64_t entity, uint64_t body)
{
    float v[3] = { 0, 0, 0 };
    CHECK(mecs_get_pos(NULL, entity, v) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_get_pos(ecs, entity, NULL) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_snapshot_load(ecs, NULL, 64) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_spawn(NULL, 0, NULL, NULL) == MECS_INVALID_ENTITY);
    CHECK(mphys_step(NULL, 0.01f) == MPHYS_ERR_INVALID_ARGUMENT);
    CHECK(mphys_get_pos(phys, body, NULL) == MPHYS_ERR_INVALID_ARGUMENT);
    CHECK(mphys_spawn_body(phys, NULL) == MPHYS_INVALID_BODY);
    CHECK(mphys_spawn_body(NULL, &FLOOR) == MPHYS_INVALID_BODY);
    check_dead_entity(ecs, MECS_INVALID_ENTITY);
    check_dead_body(phys, MPHYS_INVALID_BODY);
}

/* Frees and refills one slot; every handle it ever had must stay stale. */
static void churn_handles(MecsWorld* ecs, MphysWorld* phys)
{
    MphysBodyDesc d = { .motion_type = MPHYS_BODY_DYNAMIC, .pos = { 50, 5, 0 }, .half_extents = { 0.5f }, .mass = 1 };
    uint64_t entities[CHURN], bodies[CHURN];
    for (int i = 0; i < CHURN; i++) {
        entities[i] = mecs_spawn(ecs, i & 1 ? MECS_COMP_VELOCITY : 0, NULL, NULL);
        bodies[i] = mphys_spawn_body(phys, &d);
        CHECK(mecs_is_alive(ecs, entities[i]) == 1 && mphys_is_alive(phys, bodies[i]) == 1);
        CHECK((uint32_t)entities[i] == (uint32_t)entities[0] && (uint32_t)bodies[i] == (uint32_t)bodies[0]);
        for (int j = 0; j < i; j++) {
            check_dead_entity(ecs, entities[j]);
            check_dead_body(phys, bodies[j]);
        }
        CHECK(mecs_despawn(ecs, entities[i]) == MECS_OK && mphys_despawn_body(phys, bodies[i]) == MPHYS_OK);
    }
}

/* Strict: the checking ECS allocator. Otherwise: a dirty caller buffer for physics. */
static void run_lifetime(int strict, float positions[BODIES][3])
{
    MecsAllocFn alloc_fn = strict ? test_alloc : NULL;
    MecsFreeFn free_fn = strict ? test_free : NULL;
    uint64_t phys_bytes = strict ? 0 : mphys_world_required_bytes(BODIES + 8);
    void* phys_buf = strict ? NULL : malloc(phys_bytes);
    if (phys_buf) memset(phys_buf, 0xA5, phys_bytes);
    int blocks_before = live_blocks;
    MecsWorld* ecs = mecs_world_create(ENTITIES + 64, alloc_fn, free_fn);
    MphysWorld* phys = mphys_world_create(BODIES + 8, phys_buf, phys_bytes);
    CHECK(ecs && phys);
    if (!ecs || !phys) exit(1);

    uint32_t uv = register_uv(ecs);
    uint64_t entities[ENTITIES], bodies[BODIES];
    CHECK(mecs_spawn_batch(ecs, MECS_COMP_VELOCITY, ENTITIES, entities) == ENTITIES);
    CHECK(mphys_spawn_body(phys, &FLOOR) != MPHYS_INVALID_BODY);
    for (int i = 0; i < BODIES; i++) {
        MphysBodyDesc d = { .motion_type = MPHYS_BODY_DYNAMIC, .shape_kind = i & 1 ? MPHYS_SHAPE_BOX : MPHYS_SHAPE_SPHERE,
                            .pos = { (float)(i % 8) * 0.9f, 0.4f + (float)(i / 8) * 0.9f, 0 },
                            .half_extents = { 0.5f, 0.5f, 0.5f }, .mass = 1, .friction = 0.5f, .user_entity_id = entities[i] };
        bodies[i] = mphys_spawn_body(phys, &d);
        CHECK(bodies[i] != MPHYS_INVALID_BODY);
    }
    churn_handles(ecs, phys);
    check_null_arguments(ecs, phys, entities[0], bodies[0]);

    for (int step = 0; step < STEPS; step++) CHECK(mphys_step(phys, 1.0f / 60.0f) == MPHYS_OK);
    for (int i = 0; i < BODIES; i++) {
        float value[2] = { (float)i, -(float)i };
        CHECK(mphys_get_pos(phys, bodies[i], positions[i]) == MPHYS_OK);
        CHECK(mecs_set_pos(ecs, entities[i], positions[i]) == MECS_OK);
        CHECK(mecs_set_component(ecs, entities[i], uv, value) == MECS_OK);
    }

    /* The snapshot restores the same handles and values in a world that never saw them. */
    uint64_t bytes = mecs_snapshot_bytes(ecs);
    void* snapshot = malloc(bytes);
    CHECK(mecs_snapshot_save(ecs, snapshot, bytes) == bytes);
    mecs_world_destroy(ecs);
    ecs = mecs_world_create(ENTITIES + 64, alloc_fn, free_fn);
    CHECK(ecs && register_uv(ecs) == uv);
    CHECK(mecs_snapshot_load(ecs, snapshot, bytes - 1) == MECS_ERR_BAD_SNAPSHOT && mecs_entity_count(ecs) == 0);
    CHECK(mecs_snapshot_load(ecs, snapshot, bytes) == MECS_OK && mecs_entity_count(ecs) == ENTITIES);
    for (int i = 0; i < BODIES; i++) {
        float p[3], value[2];
        CHECK(mecs_get_pos(ecs, entities[i], p) == MECS_OK && !memcmp(p, positions[i], sizeof p));
        CHECK(mecs_get_component(ecs, entities[i], uv, value) == MECS_OK && value[1] == -(float)i);
    }
    free(snapshot);
    mecs_world_destroy(ecs);
    mphys_world_destroy(phys);
    free(phys_buf);
    CHECK(live_blocks == blocks_before);
}

/* Moves entities across archetypes and empties the world again. */
static void churn_long_lived(MecsWorld* w, uint32_t uv)
{
    static uint64_t ids[ENTITIES];
    CHECK(mecs_spawn_batch(w, MECS_COMP_RENDER, ENTITIES, ids) == ENTITIES);
    for (int i = 0; i < ENTITIES; i += 2) CHECK(mecs_add_component(w, ids[i], uv) == MECS_OK);
    for (int i = 0; i < ENTITIES; i += 4) CHECK(mecs_remove_component(w, ids[i], uv) == MECS_OK);
    for (int i = 0; i < ENTITIES; i += 3) CHECK(mecs_despawn(w, ids[i]) == MECS_OK);
    CHECK(mecs_world_clear(w) == MECS_OK && mecs_entity_count(w) == 0);
    check_dead_entity(w, ids[1]);
}

int main(int argc, char** argv)
{
    int cycles = argc > 1 ? atoi(argv[1]) : 0;
    if (cycles < 10) {
        fprintf(stderr, "usage: test_sdk_soak CYCLES (at least 10)\n");
        return 2;
    }
    static float first[BODIES][3], positions[BODIES][3];
    MecsWorld* shared = mecs_world_create(ENTITIES + 64, test_alloc, test_free);
    CHECK(shared != NULL);
    uint32_t uv = register_uv(shared);
    int warm_up = cycles / 5, warm_blocks = 0;
    long warm_rss = 0;
    for (int cycle = 0; cycle < cycles && !failures; cycle++) {
        if (cycle == warm_up) {
            warm_rss = rss_kib();
            warm_blocks = live_blocks;
        }
        run_lifetime(1, cycle ? positions : first);
        CHECK(cycle == 0 || !memcmp(first, positions, sizeof first));
        run_lifetime(0, positions);
        CHECK(!memcmp(first, positions, sizeof first));
        churn_long_lived(shared, uv);
    }
    long growth = rss_kib() - warm_rss;
    if (!failures) CHECK(live_blocks == warm_blocks && growth <= RSS_LIMIT_KIB);
    mecs_world_destroy(shared);
    CHECK(live_blocks == 0);
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    if (warm_rss) printf("PASS SDK SOAK C11 | %d cycles, RSS %ld KiB %+ld KiB after warm-up\n", cycles, warm_rss, growth);
    else printf("PASS SDK SOAK C11 | %d cycles, RSS not measured\n", cycles);
    return 0;
}
