/* Every mecs_* export, including its error paths. */
#include "malphas_ecs.h"
#include "test_sdk_common.h"

typedef struct Health { float hp; float armor; uint32_t team; uint32_t pad; } Health;
typedef struct Kin { float speed; uint16_t state; uint8_t flags; uint8_t pad; double time; } Kin;

static const MecsFieldDesc KIN_FIELDS[] = {
    { offsetof(Kin, speed), 4 }, { offsetof(Kin, state), 2 },
    { offsetof(Kin, flags), 1 }, { offsetof(Kin, time), 8 },
};

static int32_t health_id, kin_id, buff_id, frozen_id;

static MecsWorld* new_world(uint32_t max_entities)
{
    MecsWorld* w = mecs_world_create(max_entities, test_alloc, test_free);
    CHECK(w != NULL);
    return w;
}

static void register_all(MecsWorld* w)
{
    MecsComponentDesc d = { "health", NULL, 0, sizeof(Health), 4, MECS_STORAGE_TABLE };
    health_id = mecs_register_component(w, &d);
    d = (MecsComponentDesc){ "kin", KIN_FIELDS, 4, sizeof(Kin), 8, MECS_STORAGE_PLANAR };
    kin_id = mecs_register_component(w, &d);
    d = (MecsComponentDesc){ "buff", NULL, 0, 12, 4, MECS_STORAGE_SPARSE };
    buff_id = mecs_register_component(w, &d);
    d = (MecsComponentDesc){ "frozen", NULL, 0, 0, 0, MECS_STORAGE_TAG };
    frozen_id = mecs_register_component(w, &d);
}

static uint64_t spawn_at(MecsWorld* w, uint64_t mask, float x, float y, float z)
{
    float p[3] = { x, y, z };
    return mecs_spawn(w, mask, p, NULL);
}

static void test_lifecycle(void)
{
    CHECK(mecs_abi_version() == MECS_ABI_VERSION);
    CHECK(mecs_world_create(64, test_alloc, NULL) == NULL);
    CHECK(mecs_world_create(64, NULL, test_free) == NULL);
    CHECK(mecs_world_create(0xFFFFFFFFu, NULL, NULL) == NULL);
    mecs_world_destroy(NULL);
    for (int budget = 0; budget < 4; budget++) {
        alloc_budget = budget;
        MecsWorld* w = mecs_world_create(128, test_alloc, test_free);
        alloc_budget = -1;
        mecs_world_destroy(w);
        CHECK(live_blocks == 0);
    }
    MecsWorld* internal = mecs_world_create(64, NULL, NULL);
    CHECK(internal != NULL && mecs_spawn(internal, 0, NULL, NULL) != MECS_INVALID_ENTITY);
    mecs_world_destroy(internal);

    MecsWorld* w = new_world(4096);
    uint64_t* ids = malloc(5000 * sizeof(*ids));
    uint32_t full = mecs_spawn_batch(w, MECS_COMP_VELOCITY, 5000, ids);
    CHECK(full >= 4096 && full < 5000);
    CHECK(mecs_entity_count(w) == full);
    CHECK(mecs_spawn(w, 0, NULL, NULL) == MECS_INVALID_ENTITY);
    uint32_t archetypes = mecs_archetype_count(w);
    CHECK(mecs_spawn_batch(w, MECS_COMP_DATA, 2, NULL) == 0 && mecs_archetype_count(w) == archetypes);

    /* Every view of a chain resolves, and the released tail does not. */
    MecsSlabView views[64];
    uint32_t slabs = mecs_iter_slabs(w, MECS_COMP_VELOCITY, views, 64);
    CHECK(slabs > 2 && slabs <= 64);
    for (uint32_t i = 0; i < slabs; i++) {
        CHECK(views[i].slab_index == i && views[i].vel_z == mecs_slab_column(w, &views[i], MECS_ID_VELOCITY, 2));
    }
    MecsSlabView tail = views[slabs - 1], moved = views[1];
    moved.slab_index = 2;
    CHECK(mecs_slab_column(w, &moved, MECS_ID_VELOCITY, 0) == NULL);
    for (uint32_t i = full - tail.count; i < full; i++) CHECK(mecs_despawn(w, ids[i]) == MECS_OK);
    CHECK(mecs_slab_column(w, &tail, MECS_ID_VELOCITY, 0) == NULL);
    CHECK(mecs_spawn_batch(w, MECS_COMP_VELOCITY, tail.count, ids + full - tail.count) == tail.count);
    CHECK(mecs_despawn(w, ids[7]) == MECS_OK);
    CHECK(mecs_despawn(w, ids[7]) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_is_alive(w, ids[7]) == 0);
    CHECK(mecs_spawn(w, 0, NULL, NULL) != MECS_INVALID_ENTITY);
    CHECK(mecs_is_alive(w, ids[7]) == 0);
    CHECK(mecs_world_clear(w) == MECS_OK);
    CHECK(mecs_entity_count(w) == 0);
    CHECK(mecs_spawn_batch(w, 0, full, NULL) == full);
    for (uint32_t i = 0; i < full; i++) CHECK(mecs_is_alive(w, ids[i]) == 0);
    free(ids);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_transform(void)
{
    MecsWorld* w = new_world(64);
    float p[3] = { 1, 2, 3 }, out[3] = { 0 }, bad[3] = { NAN, 0, 0 }, inf[3] = { 0, INFINITY, 0 };
    CHECK(mecs_spawn(w, 0, bad, NULL) == MECS_INVALID_ENTITY);
    CHECK(mecs_spawn(w, 0, p, inf) == MECS_INVALID_ENTITY);
    CHECK(mecs_entity_count(w) == 0);
    uint64_t e = mecs_spawn(w, 0, p, p);
    CHECK(e != MECS_INVALID_ENTITY && mecs_is_alive(w, e) == 1);
    CHECK(mecs_archetype_count(w) >= 1);
    CHECK(mecs_set_pos(w, e, bad) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_get_pos(w, e, out) == MECS_OK && out[0] == 1 && out[1] == 2 && out[2] == 3);
    p[0] = 9;
    CHECK(mecs_set_pos(w, e, p) == MECS_OK);
    CHECK(mecs_get_pos(w, e, out) == MECS_OK && out[0] == 9);
    CHECK(mecs_get_pos(w, MECS_INVALID_ENTITY, out) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_set_pos(w, 0, p) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_get_pos(w, e, NULL) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_despawn(NULL, e) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_spawn(NULL, 0, NULL, NULL) == MECS_INVALID_ENTITY);
    CHECK(mecs_spawn_batch(NULL, 0, 1, NULL) == 0);
    CHECK(mecs_world_clear(NULL) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_entity_count(NULL) == 0 && mecs_archetype_count(NULL) == 0 && mecs_is_alive(NULL, e) == 0);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_components(void)
{
    MecsWorld* w = new_world(2048);
    register_all(w);
    CHECK(health_id >= 8 && kin_id >= 8 && buff_id >= 8 && frozen_id >= 8);
    CHECK(mecs_find_component(w, "kin") == kin_id);
    CHECK(mecs_find_component(w, "absent") == MECS_ERR_NOT_REGISTERED);
    CHECK(mecs_find_component(w, "") == MECS_ERR_INVALID_ARGUMENT);

    MecsComponentDesc d = { "health", NULL, 0, sizeof(Health), 4, MECS_STORAGE_TABLE };
    CHECK(mecs_register_component(w, &d) == health_id);
    d.align_bytes = 1;
    CHECK(mecs_register_component(w, &d) == MECS_ERR_SCHEMA_MISMATCH);
    d.align_bytes = 4;
    d.size_bytes = 8;
    CHECK(mecs_register_component(w, &d) == MECS_ERR_SCHEMA_MISMATCH);
    d = (MecsComponentDesc){ "a name that is far too long to fit", NULL, 0, 4, 4, MECS_STORAGE_TABLE };
    CHECK(mecs_register_component(w, &d) == MECS_ERR_INVALID_ARGUMENT);
    d = (MecsComponentDesc){ "bad", NULL, 0, 6, 4, MECS_STORAGE_TABLE };
    CHECK(mecs_register_component(w, &d) == MECS_ERR_INVALID_ARGUMENT);
    d = (MecsComponentDesc){ "bad", NULL, 0, MECS_MAX_COMPONENT_BYTES + 4, 4, MECS_STORAGE_TABLE };
    CHECK(mecs_register_component(w, &d) == MECS_ERR_INVALID_ARGUMENT);
    d = (MecsComponentDesc){ "bad", NULL, 0, 4, 4, MECS_STORAGE_TAG };
    CHECK(mecs_register_component(w, &d) == MECS_ERR_INVALID_ARGUMENT);
    d = (MecsComponentDesc){ "bad", NULL, 1, 4, 4, MECS_STORAGE_PLANAR };
    CHECK(mecs_register_component(w, &d) == MECS_ERR_INVALID_ARGUMENT);
    const MecsFieldDesc overlap[] = { { 0, 4 }, { 2, 2 } };
    d = (MecsComponentDesc){ "bad", overlap, 2, 8, 4, MECS_STORAGE_PLANAR };
    CHECK(mecs_register_component(w, &d) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_register_component(w, NULL) == MECS_ERR_INVALID_ARGUMENT);

    MecsComponentInfo info;
    CHECK(mecs_get_component_info(w, (uint32_t)kin_id, &info) == MECS_OK);
    CHECK(info.size_bytes == sizeof(Kin) && info.field_count == 4 && info.storage == MECS_STORAGE_PLANAR);
    CHECK(strcmp(info.name, "kin") == 0);
    CHECK(mecs_get_component_info(w, 200, &info) == MECS_ERR_NOT_REGISTERED);
    CHECK(mecs_get_component_info(w, 256, &info) == MECS_ERR_INVALID_ARGUMENT);

    uint64_t e = spawn_at(w, 0, 0, 0, 0);
    const uint32_t ids[4] = { (uint32_t)health_id, (uint32_t)kin_id, (uint32_t)buff_id, (uint32_t)frozen_id };
    Health h = { 10, 2, 3, 0 }, h_out;
    Kin k = { 1.5f, 7, 3, 0, 12.25 }, k_out;
    float buff[3] = { 4, 5, 6 }, buff_out[3];
    for (int i = 0; i < 4; i++) {
        CHECK(mecs_has_component(w, e, ids[i]) == 0);
        CHECK(mecs_remove_component(w, e, ids[i]) == MECS_ERR_MISSING_COMPONENT);
        CHECK(mecs_add_component(w, e, ids[i]) == MECS_OK);
        CHECK(mecs_add_component(w, e, ids[i]) == MECS_OK);
        CHECK(mecs_has_component(w, e, ids[i]) == 1);
    }
    CHECK(mecs_get_component(w, e, (uint32_t)health_id, &h_out) == MECS_OK && h_out.hp == 0 && h_out.team == 0);
    CHECK(mecs_get_component(w, e, (uint32_t)kin_id, &k_out) == MECS_OK && k_out.time == 0 && k_out.state == 0);
    CHECK(mecs_get_component(w, e, (uint32_t)buff_id, buff_out) == MECS_OK && buff_out[2] == 0);
    CHECK(mecs_set_component(w, e, (uint32_t)health_id, &h) == MECS_OK);
    CHECK(mecs_set_component(w, e, (uint32_t)kin_id, &k) == MECS_OK);
    CHECK(mecs_set_component(w, e, (uint32_t)buff_id, buff) == MECS_OK);
    CHECK(mecs_set_component(w, e, (uint32_t)frozen_id, &h) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_get_component(w, e, (uint32_t)frozen_id, &h_out) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_get_component(w, e, (uint32_t)health_id, &h_out) == MECS_OK && !memcmp(&h, &h_out, sizeof h));
    CHECK(mecs_get_component(w, e, (uint32_t)kin_id, &k_out) == MECS_OK && !memcmp(&k, &k_out, sizeof k));
    CHECK(mecs_get_component(w, e, (uint32_t)buff_id, buff_out) == MECS_OK && !memcmp(buff, buff_out, sizeof buff));

    float v[3] = { 1, 2, 3 }, v_out[3] = { 0 }, data = 8, data_out = 0, nan3[3] = { NAN, NAN, NAN };
    CHECK(mecs_get_component(w, e, MECS_ID_VELOCITY, v_out) == MECS_ERR_MISSING_COMPONENT);
    CHECK(mecs_set_component(w, e, MECS_ID_VELOCITY, v) == MECS_OK);
    CHECK(mecs_set_component(w, e, MECS_ID_DATA, &data) == MECS_OK);
    CHECK(mecs_get_component(w, e, MECS_ID_VELOCITY, v_out) == MECS_OK && !memcmp(v, v_out, sizeof v));
    CHECK(mecs_get_component(w, e, MECS_ID_DATA, &data_out) == MECS_OK && data_out == 8);
    CHECK(mecs_set_component(w, e, MECS_ID_TRANSFORM, v) == MECS_OK);
    CHECK(mecs_get_component(w, e, MECS_ID_TRANSFORM, v_out) == MECS_OK && v_out[2] == 3);
    CHECK(mecs_set_component(w, e, MECS_ID_VELOCITY, nan3) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_set_component(w, e, MECS_ID_WORLD, v) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_remove_component(w, e, MECS_ID_TRANSFORM) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_add_component(w, e, 200) == MECS_ERR_NOT_REGISTERED);
    CHECK(mecs_add_component(w, e, 999) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_set_component(w, MECS_INVALID_ENTITY, (uint32_t)health_id, &h) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_has_component(w, 0, (uint32_t)health_id) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_set_component(w, e, (uint32_t)health_id, NULL) == MECS_ERR_INVALID_ARGUMENT);

    for (int i = 0; i < 4; i++) {
        CHECK(mecs_remove_component(w, e, ids[i]) == MECS_OK);
        CHECK(mecs_has_component(w, e, ids[i]) == 0);
    }
    /* A re-added component starts zeroed. */
    CHECK(mecs_add_component(w, e, (uint32_t)health_id) == MECS_OK);
    CHECK(mecs_get_component(w, e, (uint32_t)health_id, &h_out) == MECS_OK && h_out.hp == 0);
    CHECK(mecs_add_component(w, e, (uint32_t)buff_id) == MECS_OK);
    CHECK(mecs_get_component(w, e, (uint32_t)buff_id, buff_out) == MECS_OK && buff_out[0] == 0);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_slabs_and_changes(void)
{
    MecsWorld* w = new_world(4096);
    register_all(w);
    uint64_t mask[4] = { MECS_COMP_VELOCITY, 0, 0, 0 };
    mask[health_id / 64] |= 1ULL << (health_id % 64);
    mask[kin_id / 64] |= 1ULL << (kin_id % 64);
    uint64_t* ids = malloc(1000 * sizeof(*ids));
    CHECK(mecs_spawn_archetype(w, mask, 1000, ids) == 1000);
    uint64_t sparse[4] = { 0 };
    sparse[buff_id / 64] |= 1ULL << (buff_id % 64);
    CHECK(mecs_spawn_archetype(w, sparse, 1, NULL) == 0);
    uint64_t unknown[4] = { 0, 0, 0, 1ULL << 63 };
    CHECK(mecs_spawn_archetype(w, unknown, 1, NULL) == 0);
    CHECK(mecs_spawn_archetype(w, NULL, 1, NULL) == 0);

    Kin k = { 2.0f, 5, 1, 0, 3.0 };
    CHECK(mecs_set_component(w, ids[0], (uint32_t)kin_id, &k) == MECS_OK);

    MecsSlabView views[128];
    uint32_t total = mecs_iter_slabs(w, MECS_COMP_VELOCITY, NULL, 0);
    CHECK(total >= 1 && total <= 128);
    CHECK(mecs_iter_slabs(w, MECS_COMP_VELOCITY, views, 128) == total);
    MecsQuery q = { .all = { MECS_COMP_VELOCITY } };
    CHECK(mecs_query_slabs(w, &q, NULL, 0) == (int32_t)total);
    CHECK(mecs_query_slabs(w, &q, views, 1) == (int32_t)total);
    CHECK(mecs_query_slabs(w, &q, views, 128) == (int32_t)total);

    uint32_t rows = 0;
    for (uint32_t s = 0; s < total; s++) {
        const MecsSlabView* v = &views[s];
        Health* h = mecs_slab_column(w, v, (uint32_t)health_id, 0);
        float* speed = mecs_slab_column(w, v, (uint32_t)kin_id, 0);
        uint16_t* state = mecs_slab_column(w, v, (uint32_t)kin_id, 1);
        uint8_t* flags = mecs_slab_column(w, v, (uint32_t)kin_id, 2);
        double* time = mecs_slab_column(w, v, (uint32_t)kin_id, 3);
        float* lx = mecs_slab_column(w, v, MECS_ID_TRANSFORM, 0);
        CHECK(h && speed && state && flags && time && lx == v->local_x);
        CHECK(((uintptr_t)speed % 64) == 0 && ((uintptr_t)time % 64) == 0);
        CHECK(mecs_slab_column(w, v, (uint32_t)kin_id, 4) == NULL);
        CHECK(mecs_slab_column(w, v, (uint32_t)buff_id, 0) == NULL);
        CHECK(mecs_slab_column(w, v, MECS_ID_WORLD, 0) == NULL);
        for (uint32_t r = 0; r < v->count; r++) {
            if (v->entity_ids[r] == ids[0]) CHECK(speed[r] == 2.0f && state[r] == 5 && flags[r] == 1 && time[r] == 3.0);
        }
        rows += v->count;
    }
    CHECK(rows == 1000);
    MecsSlabView forged = views[0];
    forged.entity_ids++;
    CHECK(mecs_slab_column(w, &forged, (uint32_t)health_id, 0) == NULL);
    forged = views[0];
    forged.arch_index = 1000;
    CHECK(mecs_slab_column(w, &forged, (uint32_t)health_id, 0) == NULL);

    MecsQuery none = { .all = { MECS_COMP_VELOCITY }, .none = { MECS_COMP_VELOCITY } };
    CHECK(mecs_query_slabs(w, &none, NULL, 0) == 0);
    MecsQuery any = { .any = { MECS_COMP_VELOCITY } };
    CHECK(mecs_query_slabs(w, &any, NULL, 0) == (int32_t)total);
    MecsQuery bad = { 0 };
    bad.all[buff_id / 64] = 1ULL << (buff_id % 64);
    CHECK(mecs_query_slabs(w, &bad, NULL, 0) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_query_slabs(w, NULL, NULL, 0) == MECS_ERR_INVALID_ARGUMENT);

    /* Changes since `seen`. */
    uint32_t seen = mecs_epoch(w);
    CHECK(mecs_advance_epoch(w) > seen);
    MecsQuery changed = { .all = { MECS_COMP_VELOCITY }, .changed_component = (uint32_t)health_id, .changed_since = seen };
    CHECK(mecs_query_slabs(w, &changed, NULL, 0) == 0);
    Health hv = { 1, 1, 1, 0 };
    CHECK(mecs_set_component(w, ids[0], (uint32_t)health_id, &hv) == MECS_OK);
    MecsSlabView dirty[4];
    CHECK(mecs_query_slabs(w, &changed, dirty, 4) == 1);
    CHECK(mecs_slab_changed_tiles(w, &dirty[0], (uint32_t)health_id, seen) == 1);
    CHECK(mecs_slab_changed_tiles(w, &dirty[0], (uint32_t)kin_id, seen) == 0);
    CHECK(mecs_slab_mark_changed(w, &dirty[0], (uint32_t)kin_id) == MECS_OK);
    CHECK(mecs_slab_changed_tiles(w, &dirty[0], (uint32_t)kin_id, seen) != 0);
    CHECK(mecs_slab_mark_changed(w, &dirty[0], (uint32_t)buff_id) == MECS_ERR_MISSING_COMPONENT);
    CHECK(mecs_slab_mark_changed(w, &dirty[0], 200) == MECS_ERR_NOT_REGISTERED);
    CHECK(mecs_slab_mark_changed(w, &forged, (uint32_t)kin_id) == MECS_ERR_INVALID_ARGUMENT);
    changed.changed_component = 200;
    CHECK(mecs_query_slabs(w, &changed, NULL, 0) == MECS_ERR_NOT_REGISTERED);

    MecsSparseView sv;
    float buff[3] = { 1, 2, 3 };
    CHECK(mecs_sparse_view(w, (uint32_t)buff_id, &sv) == MECS_OK && sv.count == 0);
    CHECK(mecs_set_component(w, ids[1], (uint32_t)buff_id, buff) == MECS_OK);
    CHECK(mecs_set_component(w, ids[2], (uint32_t)buff_id, buff) == MECS_OK);
    CHECK(mecs_sparse_view(w, (uint32_t)buff_id, &sv) == MECS_OK);
    CHECK(sv.count == 2 && sv.stride_bytes >= 12 && sv.entity_ids[0] == ids[1] && sv.epochs[0] == mecs_epoch(w));
    CHECK(((float*)sv.data)[2] == 3);
    CHECK(mecs_despawn(w, ids[1]) == MECS_OK);
    CHECK(mecs_sparse_view(w, (uint32_t)buff_id, &sv) == MECS_OK && sv.count == 1 && sv.entity_ids[0] == ids[2]);
    CHECK(mecs_sparse_view(w, (uint32_t)health_id, &sv) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_sparse_view(w, 200, &sv) == MECS_ERR_NOT_REGISTERED);

    free(ids);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_commands(void)
{
    MecsWorld* w = new_world(256);
    register_all(w);
    uint64_t a = spawn_at(w, 0, 0, 0, 0), b = spawn_at(w, 0, 0, 0, 0), c = spawn_at(w, 0, 0, 0, 0);
    MecsCommand cmd = { MECS_CMD_DESPAWN, 0, a, 0, NULL };
    CHECK(mecs_cmd_flush(w) == 0);
    CHECK(mecs_cmd_push(w, 0, &cmd) == MECS_ERR_INVALID_ARGUMENT); /* not reserved */
    CHECK(mecs_cmd_reserve(w) == MECS_OK);
    CHECK(mecs_cmd_reserve(w) == MECS_OK);

    Health h = { 5, 6, 7, 0 };
    float v[3] = { 1, 2, 3 };
    int32_t likes = mecs_register_relation(w, "likes", 0);
    const MecsCommand ok[] = {
        { MECS_CMD_ADD_COMPONENT, (uint32_t)frozen_id, a, 0, NULL },
        { MECS_CMD_SET_COMPONENT, (uint32_t)health_id, a, 0, &h },
        { MECS_CMD_SET_COMPONENT, MECS_ID_VELOCITY, a, 0, v },
        { MECS_CMD_SET_PARENT, 0, a, b, NULL },
        { MECS_CMD_ADD_RELATION, (uint32_t)likes, a, c, NULL },
        { MECS_CMD_REMOVE_RELATION, (uint32_t)likes, a, c, NULL },
        { MECS_CMD_REMOVE_COMPONENT, (uint32_t)frozen_id, a, 0, NULL },
    };
    for (size_t i = 0; i < sizeof ok / sizeof ok[0]; i++) CHECK(mecs_cmd_push(w, 1, &ok[i]) == MECS_OK);
    h.hp = 99; /* the value was copied at push time */
    CHECK(mecs_cmd_flush(w) == 7);
    Health out;
    CHECK(mecs_get_component(w, a, (uint32_t)health_id, &out) == MECS_OK && out.hp == 5);
    uint64_t parent = 0;
    CHECK(mecs_get_parent(w, a, &parent) == MECS_OK && parent == b);
    CHECK(mecs_has_component(w, a, (uint32_t)frozen_id) == 0);

    cmd = (MecsCommand){ MECS_CMD_DESPAWN_RECURSIVE, 0, b, 0, NULL };
    CHECK(mecs_cmd_push(w, 0, &cmd) == MECS_OK);
    cmd = (MecsCommand){ MECS_CMD_DESPAWN, 0, c, 0, NULL };
    CHECK(mecs_cmd_push(w, 63, &cmd) == MECS_OK);
    CHECK(mecs_cmd_push(w, 63, &cmd) == MECS_OK); /* stale by then, skipped */
    CHECK(mecs_cmd_flush(w) == 2);
    CHECK(mecs_entity_count(w) == 0);

    CHECK(mecs_cmd_push(w, 64, &cmd) == MECS_ERR_INVALID_ARGUMENT);
    cmd.op = 99;
    CHECK(mecs_cmd_push(w, 0, &cmd) == MECS_ERR_INVALID_ARGUMENT);
    cmd = (MecsCommand){ MECS_CMD_SET_COMPONENT, 200, a, 0, &h };
    CHECK(mecs_cmd_push(w, 0, &cmd) == MECS_ERR_NOT_REGISTERED);
    cmd = (MecsCommand){ MECS_CMD_SET_COMPONENT, (uint32_t)health_id, a, 0, NULL };
    CHECK(mecs_cmd_push(w, 0, &cmd) == MECS_ERR_INVALID_ARGUMENT);
    cmd = (MecsCommand){ MECS_CMD_DESPAWN, 0, a, 0, NULL };
    int pushed = 0;
    while (mecs_cmd_push(w, 2, &cmd) == MECS_OK && pushed < 5000) pushed++;
    CHECK(pushed == 2048);
    CHECK(mecs_cmd_push(w, 2, &cmd) == MECS_ERR_CAPACITY);
    CHECK(mecs_world_clear(w) == MECS_OK);
    CHECK(mecs_cmd_flush(w) == 0);

    MecsComponentDesc big = { "big", NULL, 0, 4096, 64, MECS_STORAGE_SPARSE };
    int32_t big_id = mecs_register_component(w, &big);
    static uint8_t blob[4096];
    cmd = (MecsCommand){ MECS_CMD_SET_COMPONENT, (uint32_t)big_id, a, 0, blob };
    pushed = 0;
    while (mecs_cmd_push(w, 3, &cmd) == MECS_OK && pushed < 100) pushed++;
    CHECK(pushed == 16);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_relations(void)
{
    MecsWorld* w = new_world(256);
    int32_t likes = mecs_register_relation(w, "likes", 0);
    int32_t owns = mecs_register_relation(w, "owns", MECS_REL_EXCLUSIVE);
    CHECK(likes >= 3 && owns >= 3 && likes != owns);
    CHECK(mecs_register_relation(w, "likes", 0) == likes);
    CHECK(mecs_register_relation(w, "likes", MECS_REL_EXCLUSIVE) == MECS_ERR_SCHEMA_MISMATCH);
    CHECK(mecs_register_relation(w, "", 0) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_register_relation(w, "x", 8) == MECS_ERR_INVALID_ARGUMENT);

    uint64_t e[4];
    for (int i = 0; i < 4; i++) e[i] = spawn_at(w, 0, 0, 0, 0);
    for (int i = 1; i < 4; i++) CHECK(mecs_add_relation(w, e[0], (uint32_t)likes, e[i]) == MECS_OK);
    CHECK(mecs_add_relation(w, e[0], (uint32_t)likes, e[1]) == MECS_OK);
    CHECK(mecs_has_relation(w, e[0], (uint32_t)likes, e[2]) == 1);
    CHECK(mecs_has_relation(w, e[2], (uint32_t)likes, e[0]) == 0);

    uint64_t out[8] = { 0 };
    MecsRelationQuery q = { e[0], 0, (uint32_t)likes, 0 };
    CHECK(mecs_query_relation(w, &q, NULL, 0) == 3);
    CHECK(mecs_query_relation(w, &q, out, 2) == 3 && out[2] == 0);
    q = (MecsRelationQuery){ 0, e[2], 0, 0 };
    CHECK(mecs_query_relation(w, &q, out, 8) == 1 && out[0] == e[0]);
    q = (MecsRelationQuery){ 0, 0, 0, 0 };
    CHECK(mecs_query_relation(w, &q, out, 8) == MECS_ERR_INVALID_ARGUMENT);
    q = (MecsRelationQuery){ e[0], 0, 99, 0 };
    CHECK(mecs_query_relation(w, &q, out, 8) == MECS_ERR_NOT_REGISTERED);

    CHECK(mecs_add_relation(w, e[1], (uint32_t)owns, e[2]) == MECS_OK);
    CHECK(mecs_add_relation(w, e[1], (uint32_t)owns, e[3]) == MECS_OK);
    CHECK(mecs_has_relation(w, e[1], (uint32_t)owns, e[2]) == 0);

    CHECK(mecs_remove_relation(w, e[0], (uint32_t)likes, e[1]) == MECS_OK);
    CHECK(mecs_remove_relation(w, e[0], (uint32_t)likes, e[1]) == MECS_ERR_MISSING_COMPONENT);
    CHECK(mecs_add_relation(w, e[0], MECS_REL_CHILD_OF, e[1]) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_remove_relation(w, e[0], MECS_REL_IS_A, e[1]) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_add_relation(w, e[0], 99, e[1]) == MECS_ERR_NOT_REGISTERED);
    CHECK(mecs_despawn(w, e[2]) == MECS_OK);
    CHECK(mecs_add_relation(w, e[0], (uint32_t)likes, e[2]) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_has_relation(w, e[0], (uint32_t)likes, e[2]) == MECS_ERR_STALE_HANDLE);
    q = (MecsRelationQuery){ e[0], 0, (uint32_t)likes, 0 };
    CHECK(mecs_query_relation(w, &q, out, 8) == 1 && out[0] == e[3]);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_hierarchy(void)
{
    MecsWorld* w = new_world(256);
    uint64_t root = spawn_at(w, 0, 1, 0, 0), mid = spawn_at(w, 0, 10, 0, 0), leaf = spawn_at(w, 0, 100, 0, 0);
    uint64_t parent = 0;
    float out[3];
    CHECK(mecs_get_parent(w, root, &parent) == MECS_OK && parent == MECS_INVALID_ENTITY);
    CHECK(mecs_set_parent(w, mid, root) == MECS_OK);
    CHECK(mecs_set_parent(w, leaf, mid) == MECS_OK);
    CHECK(mecs_set_parent(w, root, leaf) == MECS_ERR_HIERARCHY);
    CHECK(mecs_set_parent(w, root, root) == MECS_ERR_HIERARCHY);
    CHECK(mecs_update_world_positions(w) == MECS_OK);
    CHECK(mecs_get_component(w, leaf, MECS_ID_WORLD, out) == MECS_OK && out[0] == 111);
    CHECK(mecs_remove_component(w, mid, MECS_ID_HIERARCHY) == MECS_ERR_HIERARCHY);
    CHECK(mecs_remove_component(w, leaf, MECS_ID_WORLD) == MECS_ERR_HIERARCHY);
    CHECK(mecs_set_parent(w, mid, 0) == MECS_OK);
    CHECK(mecs_update_world_positions(w) == MECS_OK);
    CHECK(mecs_get_component(w, leaf, MECS_ID_WORLD, out) == MECS_OK && out[0] == 110);
    CHECK(mecs_set_parent(w, mid, root) == MECS_OK);
    CHECK(mecs_despawn_recursive(w, root) == 3);
    CHECK(mecs_despawn_recursive(w, root) == MECS_ERR_STALE_HANDLE);
    CHECK(mecs_set_parent(w, root, 0) == MECS_ERR_STALE_HANDLE);

    /* Writes through a view reach world positions, and HIERARCHY brings WORLD. */
    uint64_t flat = spawn_at(w, MECS_COMP_WORLD, 1, 1, 1);
    CHECK(mecs_update_world_positions(w) == MECS_OK);
    MecsSlabView v[8];
    uint32_t n = mecs_iter_slabs(w, MECS_COMP_WORLD, v, 8);
    CHECK(n >= 1);
    for (uint32_t s = 0; s < n && s < 8; s++)
        for (uint32_t r = 0; r < v[s].count; r++)
            if (v[s].entity_ids[r] == flat) v[s].local_x[r] = 42;
    CHECK(mecs_update_world_positions(w) == MECS_OK);
    CHECK(mecs_get_component(w, flat, MECS_ID_WORLD, out) == MECS_OK && out[0] == 42);
    uint64_t h = spawn_at(w, MECS_COMP_HIERARCHY, 5, 6, 7);
    CHECK(mecs_has_component(w, h, MECS_ID_WORLD) == 1);
    CHECK(mecs_update_world_positions(w) == MECS_OK);
    CHECK(mecs_get_component(w, h, MECS_ID_WORLD, out) == MECS_OK && out[1] == 6);
    uint64_t late = spawn_at(w, 0, 3, 3, 3);
    CHECK(mecs_add_component(w, late, MECS_ID_HIERARCHY) == MECS_OK);
    CHECK(mecs_update_world_positions(w) == MECS_OK);
    CHECK(mecs_get_component(w, late, MECS_ID_WORLD, out) == MECS_OK && out[2] == 3);
    uint64_t batch[3];
    CHECK(mecs_spawn_batch(w, MECS_COMP_HIERARCHY, 3, batch) == 3);
    uint64_t mask[4] = { MECS_COMP_HIERARCHY };
    CHECK(mecs_spawn_archetype(w, mask, 1, batch) == 1);
    CHECK(mecs_set_pos(w, batch[0], (float[3]){ 2, 0, 0 }) == MECS_OK);
    CHECK(mecs_update_world_positions(w) == MECS_OK);
    CHECK(mecs_get_component(w, batch[0], MECS_ID_WORLD, out) == MECS_OK && out[0] == 2);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

/* Random edits against a brute-force model of parents and positions. */
#define MODEL 64
static void test_hierarchy_random(uint32_t seed)
{
    MecsWorld* w = new_world(256);
    uint64_t id[MODEL];
    int parent[MODEL], alive[MODEL];
    float pos[MODEL];
    for (int i = 0; i < MODEL; i++) alive[i] = 0;
    srand(seed);
    for (int step = 0; step < 3000; step++) {
        int i = rand() % MODEL, j = rand() % MODEL, op = rand() % 6;
        if (!alive[i]) {
            pos[i] = (float)(rand() % 100);
            id[i] = spawn_at(w, (rand() & 1) ? MECS_COMP_HIERARCHY : 0, pos[i], 0, 0);
            alive[i] = id[i] != MECS_INVALID_ENTITY;
            parent[i] = -1;
        } else if (op == 0) {
            int cycle = 0;
            for (int k = j; k >= 0 && alive[j]; k = parent[k])
                if (k == i) cycle = 1;
            if (alive[j]) {
                int32_t rc = mecs_set_parent(w, id[i], id[j]);
                CHECK(rc == (cycle ? MECS_ERR_HIERARCHY : MECS_OK));
                if (rc == MECS_OK) parent[i] = j;
            }
        } else if (op == 1) {
            CHECK(mecs_set_parent(w, id[i], 0) == MECS_OK);
            parent[i] = -1;
        } else if (op == 2) {
            pos[i] = (float)(rand() % 100);
            CHECK(mecs_set_pos(w, id[i], (float[3]){ pos[i], 0, 0 }) == MECS_OK);
        } else if (op == 3) {
            CHECK(mecs_despawn(w, id[i]) == MECS_OK);
            alive[i] = 0;
            for (int k = 0; k < MODEL; k++)
                if (alive[k] && parent[k] == i) parent[k] = -1;
        } else if (op == 4) {
            CHECK(mecs_add_component(w, id[i], MECS_ID_DATA) == MECS_OK); /* moves the row */
        } else {
            (void)mecs_remove_component(w, id[i], MECS_ID_DATA);
        }
        if (step % 16 != 15) continue;
        CHECK(mecs_update_world_positions(w) == MECS_OK);
        for (int k = 0; k < MODEL; k++) {
            if (!alive[k]) continue;
            float out[3], sum = 0;
            uint64_t p = 0;
            CHECK(mecs_get_parent(w, id[k], &p) == MECS_OK);
            CHECK(p == (parent[k] < 0 ? MECS_INVALID_ENTITY : id[parent[k]]));
            if (mecs_has_component(w, id[k], MECS_ID_WORLD) != 1) continue;
            for (int a = k; a >= 0; a = parent[a]) sum += pos[a];
            CHECK(mecs_get_component(w, id[k], MECS_ID_WORLD, out) == MECS_OK);
            if (out[0] != sum) {
                fprintf(stderr, "seed %u step %d slot %d: world %g, expected %g\n", seed, step, k, out[0], sum);
                failures++;
                step = 3000;
                break;
            }
        }
    }
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_prefab(void)
{
    MecsWorld* w = new_world(256);
    register_all(w);
    Health h = { 7, 0, 1, 0 }, out;
    uint64_t prefab = spawn_at(w, MECS_COMP_PREFAB, 4, 5, 6);
    CHECK(mecs_set_component(w, prefab, (uint32_t)health_id, &h) == MECS_OK);
    uint64_t ids[3];
    CHECK(mecs_instantiate(w, prefab, 3, ids) == 3);
    CHECK(mecs_get_component(w, ids[2], (uint32_t)health_id, &out) == MECS_OK && out.hp == 7);
    CHECK(mecs_has_component(w, ids[2], MECS_ID_PREFAB) != 1);
    CHECK(mecs_has_relation(w, ids[0], MECS_REL_IS_A, prefab) == 1);
    CHECK(mecs_instantiate(w, MECS_INVALID_ENTITY, 1, NULL) == 0);
    CHECK(mecs_instantiate(NULL, prefab, 1, NULL) == 0);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

static void test_snapshot(void)
{
    MecsWorld* w = new_world(2048);
    register_all(w);
    int32_t likes = mecs_register_relation(w, "likes", 0);
    Health h = { 3, 4, 5, 0 }, h_out;
    Kin k = { 1, 2, 3, 0, 4 }, k_out;
    float buff[3] = { 7, 8, 9 }, buff_out[3], out[3];
    uint64_t a = spawn_at(w, MECS_COMP_RENDER, 1, 2, 3), b = spawn_at(w, MECS_COMP_RENDER, 0, 0, 0);
    uint64_t dead = spawn_at(w, 0, 0, 0, 0);
    CHECK(mecs_set_component(w, a, (uint32_t)health_id, &h) == MECS_OK);
    CHECK(mecs_set_component(w, a, (uint32_t)kin_id, &k) == MECS_OK);
    CHECK(mecs_set_component(w, a, (uint32_t)buff_id, buff) == MECS_OK);
    CHECK(mecs_add_relation(w, a, (uint32_t)likes, b) == MECS_OK);
    CHECK(mecs_set_parent(w, b, a) == MECS_OK);
    CHECK(mecs_despawn(w, dead) == MECS_OK);

    uint64_t need = mecs_snapshot_bytes(w);
    CHECK(need > 0 && mecs_snapshot_bytes(NULL) == 0);
    uint8_t* buf = malloc(need + 64);
    memset(buf, 0xAB, need + 64);
    CHECK(mecs_snapshot_save(w, buf, need - 1) == 0);
    for (int i = 0; i < 64; i++) CHECK(buf[need + i] == 0xAB);
    CHECK(mecs_snapshot_save(w, buf, need) == need);
    for (int i = 0; i < 64; i++) CHECK(buf[need + i] == 0xAB);
    CHECK(mecs_snapshot_save(w, NULL, need) == 0);
    CHECK(mecs_snapshot_save(w, buf, 0) == 0);

    CHECK(mecs_world_clear(w) == MECS_OK);
    CHECK(mecs_snapshot_load(w, buf, need) == MECS_OK);
    CHECK(mecs_entity_count(w) == 2 && mecs_is_alive(w, a) && mecs_is_alive(w, b) && !mecs_is_alive(w, dead));
    CHECK(mecs_get_pos(w, a, out) == MECS_OK && out[2] == 3);
    CHECK(mecs_get_component(w, a, (uint32_t)health_id, &h_out) == MECS_OK && !memcmp(&h, &h_out, sizeof h));
    CHECK(mecs_get_component(w, a, (uint32_t)kin_id, &k_out) == MECS_OK && !memcmp(&k, &k_out, sizeof k));
    CHECK(mecs_get_component(w, a, (uint32_t)buff_id, buff_out) == MECS_OK && !memcmp(buff, buff_out, sizeof buff));
    CHECK(mecs_has_relation(w, a, (uint32_t)likes, b) == 1);
    uint64_t parent = 0;
    CHECK(mecs_get_parent(w, b, &parent) == MECS_OK && parent == a);
    CHECK(mecs_find_component(w, "kin") == kin_id);

    CHECK(mecs_snapshot_load(w, buf, need - 1) == MECS_ERR_BAD_SNAPSHOT);
    CHECK(mecs_snapshot_load(w, buf, 3) == MECS_ERR_BAD_SNAPSHOT);
    buf[0] ^= 0xFF;
    CHECK(mecs_snapshot_load(w, buf, need) == MECS_ERR_BAD_SNAPSHOT);
    buf[0] ^= 0xFF;
    CHECK(mecs_snapshot_load(w, NULL, need) == MECS_ERR_INVALID_ARGUMENT);
    CHECK(mecs_entity_count(w) == 2);

    MecsWorld* other = new_world(2048);
    MecsComponentDesc d = { "health", NULL, 0, 4, 4, MECS_STORAGE_TABLE };
    (void)mecs_register_component(other, &d);
    CHECK(mecs_snapshot_load(other, buf, need) == MECS_ERR_SCHEMA_MISMATCH);
    CHECK(mecs_entity_count(other) == 0);
    mecs_world_destroy(other);

    /* A recycled slot round-trips. */
    for (int round = 0; round < 3; round++) {
        uint64_t e = spawn_at(w, 0, 0, 0, 0);
        CHECK(mecs_despawn(w, e) == MECS_OK);
    }
    uint64_t recycled = spawn_at(w, 0, 0, 0, 0);
    uint64_t n2 = mecs_snapshot_bytes(w);
    uint8_t* buf2 = malloc(n2);
    CHECK(mecs_snapshot_save(w, buf2, n2) == n2);
    CHECK(mecs_snapshot_load(w, buf2, n2) == MECS_OK);
    CHECK(mecs_is_alive(w, recycled) == 1);
    free(buf2);
    free(buf);
    mecs_world_destroy(w);
    CHECK(live_blocks == 0);
}

int main(void)
{
    test_lifecycle();
    test_transform();
    test_components();
    test_slabs_and_changes();
    test_commands();
    test_relations();
    test_hierarchy();
    for (uint32_t seed = 1; seed <= 20; seed++) test_hierarchy_random(seed);
    test_prefab();
    test_snapshot();
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    printf("PASS SDK C11 | mecs exports, error paths and a strict allocator\n");
    return 0;
}
