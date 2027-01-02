/* Every mphys_* export, including its error paths. */
#include "malphas_physics.h"
#include "test_sdk_common.h"

#define OK(call) CHECK((call) == MPHYS_OK)
#define BAD(call) CHECK((call) == MPHYS_ERR_INVALID_ARGUMENT)
#define STALE(call) CHECK((call) == MPHYS_ERR_STALE_HANDLE)

static const float ZERO[3] = { 0, 0, 0 }, UP[3] = { 0, 1, 0 }, DOWN[3] = { 0, -1, 0 };

static MphysBodyDesc ball(float x, float y, float z)
{
    MphysBodyDesc d = { .motion_type = MPHYS_BODY_DYNAMIC, .shape_kind = MPHYS_SHAPE_SPHERE, .pos = { x, y, z },
                        .half_extents = { 0.5f, 0.5f, 0.5f }, .mass = 2, .restitution = 0.1f, .friction = 0.5f,
                        .user_entity_id = 77 };
    return d;
}

static MphysBodyDesc plane(float nx, float ny, float nz)
{
    MphysBodyDesc d = { .shape_kind = MPHYS_SHAPE_PLANE, .half_extents = { nx, ny, nz }, .friction = 0.5f };
    return d;
}

static void run_scene(MphysWorld* w, float out[64][3])
{
    MphysBodyDesc floor = plane(0, 1, 0);
    uint64_t ids[64];
    mphys_spawn_body(w, &floor);
    for (int i = 0; i < 64; i++) {
        MphysBodyDesc d = ball((float)(i % 4) * 0.9f, 1.0f + (float)(i / 4) * 0.9f, (float)(i % 3) * 0.2f);
        if (i & 1) d.shape_kind = MPHYS_SHAPE_BOX;
        ids[i] = mphys_spawn_body(w, &d);
        CHECK(ids[i] != MPHYS_INVALID_BODY);
    }
    for (int step = 0; step < 180; step++) OK(mphys_step(w, 1.0f / 60.0f));
    for (int i = 0; i < 64; i++) OK(mphys_get_pos(w, ids[i], out[i]));
}

static void test_world(void)
{
    CHECK(mphys_abi_version() == MPHYS_ABI_VERSION);
    uint64_t need = mphys_world_required_bytes(128);
    CHECK(need > 0 && need % 64 == 0);
    CHECK(mphys_world_create(0xFFFFFFFFu, NULL, 0) == NULL);
    mphys_world_destroy(NULL);

    /* A dirty caller buffer at any alignment behaves like the internal one. */
    uint8_t* raw = malloc(need + 128);
    memset(raw, 0xA5, need + 128);
    CHECK(mphys_world_create(128, raw + 1, need - 1) == NULL);
    MphysWorld* ext = mphys_world_create(128, raw + 1, need);
    MphysWorld* internal = mphys_world_create(128, NULL, 0);
    CHECK(ext && internal);
    static float a[64][3], b[64][3];
    run_scene(ext, a);
    run_scene(internal, b);
    CHECK(memcmp(a, b, sizeof a) == 0);
    mphys_world_destroy(ext);
    CHECK(raw[0] == 0xA5);
    for (uint64_t i = need + 1; i < need + 128; i++) CHECK(raw[i] == 0xA5);
    mphys_world_destroy(internal);
    free(raw);
}

static void test_settings(void)
{
    MphysWorld* w = mphys_world_create(64, NULL, 0);
    float g[3], s[3], dt = 0, nan3[3] = { NAN, 0, 0 };
    uint32_t sub = 0;
    OK(mphys_get_gravity(w, g));
    CHECK(g[0] == 0 && fabsf(g[1] + 9.81f) < 1e-5f);
    BAD(mphys_set_gravity(w, nan3));
    BAD(mphys_set_gravity(w, NULL));
    BAD(mphys_get_gravity(w, NULL));
    OK(mphys_set_sleep_thresholds(w, 0.25f, 0.5f, 1.5f));
    OK(mphys_get_sleep_thresholds(w, s));
    CHECK(s[0] == 0.25f && s[1] == 0.5f && s[2] == 1.5f);
    BAD(mphys_set_sleep_thresholds(w, -1, 0, 0));
    BAD(mphys_set_sleep_thresholds(w, 0, INFINITY, 0));
    BAD(mphys_get_sleep_thresholds(w, NULL));
    OK(mphys_get_fixed_step(w, &dt, &sub));
    CHECK(dt == 1.0f / 60.0f && sub == 4);
    BAD(mphys_set_fixed_step(w, 0.1f, 4));
    BAD(mphys_set_fixed_step(w, NAN, 4));
    BAD(mphys_set_fixed_step(w, 0.01f, 0));
    OK(mphys_set_fixed_step(w, 0.01f, 3));
    OK(mphys_get_fixed_step(w, &dt, &sub));
    CHECK(dt == 0.01f && sub == 3);
    BAD(mphys_get_fixed_step(w, &dt, NULL));
    BAD(mphys_step(w, 0));
    BAD(mphys_step(w, NAN));
    BAD(mphys_step(NULL, 0.01f));
    BAD(mphys_advance(w, -1, NULL));
    BAD(mphys_advance(w, INFINITY, NULL));
    BAD(mphys_world_clear(NULL));
    BAD(mphys_get_stats(w, NULL));
    mphys_world_destroy(w);
}

static void test_bodies(void)
{
    MphysWorld* w = mphys_world_create(64, NULL, 0);
    MphysBodyDesc d = ball(1, 2, 3);
    uint64_t b = mphys_spawn_body(w, &d);
    MphysBodyDesc ds = ball(10, 0, 0);
    ds.motion_type = MPHYS_BODY_STATIC;
    uint64_t still = mphys_spawn_body(w, &ds);
    CHECK(mphys_is_alive(w, b) == 1 && mphys_is_alive(w, MPHYS_INVALID_BODY) == 0 && mphys_is_alive(NULL, b) == 0);

    MphysBodyDesc bad = d;
    bad.pos[0] = NAN;
    CHECK(mphys_spawn_body(w, &bad) == MPHYS_INVALID_BODY);
    bad = plane(0, 0, 0);
    CHECK(mphys_spawn_body(w, &bad) == MPHYS_INVALID_BODY);
    bad = plane(INFINITY, 0, 0);
    CHECK(mphys_spawn_body(w, &bad) == MPHYS_INVALID_BODY);
    CHECK(mphys_spawn_body(w, NULL) == MPHYS_INVALID_BODY);

    MphysBodyInfo info;
    OK(mphys_get_body_info(w, b, &info));
    CHECK(info.user_entity_id == 77 && info.motion_type == MPHYS_BODY_DYNAMIC && info.shape_kind == MPHYS_SHAPE_SPHERE);
    CHECK(info.mass == 2 && info.half_extents[0] == 0.5f && info.friction == 0.5f && info.flags == 0);
    OK(mphys_get_body_info(w, still, &info));
    CHECK(info.motion_type == MPHYS_BODY_STATIC && info.mass == 0);
    BAD(mphys_get_body_info(w, b, NULL));

    float p[3], q[4], v[3], nan3[3] = { NAN, 0, 0 }, one[3] = { 1, 0, 0 }, far[3] = { 2e6f, 0, 0 }, qz[4] = { 0, 0, 2, 2 }, q0[4] = { 0 };
    OK(mphys_get_pos(w, b, p));
    CHECK(p[0] == 1 && p[1] == 2 && p[2] == 3);
    OK(mphys_set_pos(w, b, UP));
    OK(mphys_get_pos(w, b, p));
    CHECK(p[1] == 1);
    BAD(mphys_set_pos(w, b, nan3));
    BAD(mphys_set_pos(w, b, far));
    OK(mphys_set_pose(w, b, one, qz));
    OK(mphys_get_pose(w, b, p, q));
    CHECK(p[0] == 1 && fabsf(q[2] - 0.70710678f) < 1e-6f && fabsf(q[3] - 0.70710678f) < 1e-6f);
    OK(mphys_get_interpolated_pose(w, b, p, q));
    CHECK(p[0] == 1 && fabsf(q[3] - 0.70710678f) < 1e-5f);
    BAD(mphys_set_pose(w, b, one, q0));
    BAD(mphys_set_pose(w, b, far, qz));
    BAD(mphys_set_pose(w, b, one, NULL));
    BAD(mphys_get_pose(w, b, p, NULL));
    BAD(mphys_get_interpolated_pose(w, b, NULL, q));

    OK(mphys_set_vel(w, b, one));
    OK(mphys_get_vel(w, b, v));
    CHECK(v[0] == 1);
    OK(mphys_apply_impulse(w, b, one)); /* mass 2 */
    OK(mphys_get_vel(w, b, v));
    CHECK(v[0] == 1.5f);
    OK(mphys_set_ang_vel(w, b, UP));
    OK(mphys_get_ang_vel(w, b, v));
    CHECK(v[1] == 1);
    OK(mphys_apply_angular_impulse(w, b, UP));
    OK(mphys_get_ang_vel(w, b, v));
    CHECK(v[1] > 1);
    OK(mphys_apply_impulse_at_point(w, b, UP, ZERO));
    OK(mphys_get_vel(w, b, v));
    CHECK(v[1] == 0.5f);
    BAD(mphys_set_vel(w, b, nan3));
    BAD(mphys_set_ang_vel(w, b, nan3));
    BAD(mphys_apply_impulse(w, b, nan3));
    BAD(mphys_apply_impulse_at_point(w, b, one, nan3));
    BAD(mphys_apply_angular_impulse(w, b, nan3));
    CHECK(mphys_apply_impulse(w, still, one) == MPHYS_ERR_NOT_DYNAMIC);
    CHECK(mphys_apply_impulse_at_point(w, still, one, ZERO) == MPHYS_ERR_NOT_DYNAMIC);
    CHECK(mphys_apply_angular_impulse(w, still, one) == MPHYS_ERR_NOT_DYNAMIC);
    CHECK(mphys_wake_body(w, still) == MPHYS_ERR_NOT_DYNAMIC);
    CHECK(mphys_set_vel(w, still, one) == MPHYS_ERR_NOT_DYNAMIC);
    CHECK(mphys_set_ang_vel(w, still, one) == MPHYS_ERR_NOT_DYNAMIC);
    OK(mphys_wake_body(w, b));
    CHECK(mphys_is_sleeping(w, b) == 0);

    OK(mphys_set_damping(w, b, 0.5f, 0.25f));
    OK(mphys_set_material(w, b, 1, 2));
    OK(mphys_set_trigger(w, b, 1));
    OK(mphys_get_body_info(w, b, &info));
    CHECK(info.linear_damping == 0.5f && info.angular_damping == 0.25f && info.restitution == 1 && info.friction == 2);
    CHECK(info.flags == MPHYS_FLAG_TRIGGER);
    OK(mphys_set_trigger(w, b, 0));
    OK(mphys_get_body_info(w, b, &info));
    CHECK(info.flags == 0);
    BAD(mphys_set_damping(w, b, -1, 0));
    BAD(mphys_set_material(w, b, 2, 0));
    BAD(mphys_set_material(w, b, 0, NAN));

    OK(mphys_despawn_body(w, b));
    STALE(mphys_despawn_body(w, b));
    STALE(mphys_get_pos(w, b, p));
    STALE(mphys_set_pos(w, b, one));
    STALE(mphys_set_pose(w, b, one, qz));
    STALE(mphys_get_pose(w, b, p, q));
    STALE(mphys_get_interpolated_pose(w, b, p, q));
    STALE(mphys_get_body_info(w, b, &info));
    STALE(mphys_set_vel(w, b, one));
    STALE(mphys_get_vel(w, b, v));
    STALE(mphys_set_ang_vel(w, b, one));
    STALE(mphys_get_ang_vel(w, b, v));
    STALE(mphys_apply_impulse(w, b, one));
    STALE(mphys_apply_impulse_at_point(w, b, one, one));
    STALE(mphys_apply_angular_impulse(w, b, one));
    STALE(mphys_set_damping(w, b, 0, 0));
    STALE(mphys_set_material(w, b, 0, 0));
    STALE(mphys_set_trigger(w, b, 1));
    STALE(mphys_wake_body(w, b));
    STALE(mphys_is_sleeping(w, b));

    OK(mphys_world_clear(w));
    CHECK(mphys_is_alive(w, still) == 0);
    uint64_t again = mphys_spawn_body(w, &d);
    CHECK(again != b && again != still && mphys_is_alive(w, b) == 0 && mphys_is_alive(w, still) == 0);
    mphys_world_destroy(w);
}

static void test_capacity_and_stats(void)
{
    MphysWorld* w = mphys_world_create(64, NULL, 0);
    MphysBodyDesc d = ball(0, 0, 0), floor = plane(0, 1, 0);
    for (int i = 0; i < 32; i++) CHECK(mphys_spawn_body(w, &floor) != MPHYS_INVALID_BODY);
    CHECK(mphys_spawn_body(w, &floor) == MPHYS_INVALID_BODY);
    for (int i = 32; i < 64; i++) CHECK(mphys_spawn_body(w, &d) != MPHYS_INVALID_BODY);
    CHECK(mphys_spawn_body(w, &d) == MPHYS_INVALID_BODY);
    OK(mphys_step(w, 1.0f / 60.0f));
    MphysStats st;
    OK(mphys_get_stats(w, &st));
    CHECK(st.body_count == 64 && st.awake_count == 32 && st.sleeping_count == 0 && st.contact_count > 0);
    mphys_world_destroy(w);
}

static void test_sleep_and_gravity(void)
{
    MphysWorld* w = mphys_world_create(64, NULL, 0);
    OK(mphys_set_gravity(w, ZERO));
    OK(mphys_set_sleep_thresholds(w, 0.5f, 0.5f, 0.1f));
    MphysBodyDesc d = ball(0, 0, 0);
    uint64_t b = mphys_spawn_body(w, &d);
    for (int i = 0; i < 30; i++) OK(mphys_step(w, 1.0f / 60.0f));
    CHECK(mphys_is_sleeping(w, b) == 1);
    OK(mphys_set_material(w, b, d.restitution, d.friction)); /* same values: nothing to wake */
    CHECK(mphys_is_sleeping(w, b) == 1);
    OK(mphys_set_material(w, b, d.restitution, 0.0f));
    CHECK(mphys_is_sleeping(w, b) == 0);
    for (int i = 0; i < 30; i++) OK(mphys_step(w, 1.0f / 60.0f));
    CHECK(mphys_is_sleeping(w, b) == 1);
    MphysStats st;
    OK(mphys_get_stats(w, &st));
    CHECK(st.sleeping_count == 1 && st.awake_count == 0);
    float g[3] = { 0, -3, 0 }, p[3];
    OK(mphys_set_gravity(w, g));
    CHECK(mphys_is_sleeping(w, b) == 0);
    OK(mphys_set_sleep_thresholds(w, 0.01f, 0.01f, 0.5f));
    for (int i = 0; i < 30; i++) OK(mphys_step(w, 1.0f / 60.0f));
    OK(mphys_get_pos(w, b, p));
    CHECK(p[1] < -0.1f);
    mphys_world_destroy(w);
}

static void test_fixed_step(void)
{
    MphysWorld* w = mphys_world_create(64, NULL, 0);
    OK(mphys_set_fixed_step(w, 0.01f, 3));
    MphysBodyDesc d = ball(0, 10, 0);
    d.vel[0] = 1;
    uint64_t b = mphys_spawn_body(w, &d);
    float alpha = -1, p[3], q[4], now[3], before[3];
    CHECK(mphys_advance(w, 0.005f, &alpha) == 0 && fabsf(alpha - 0.5f) < 1e-5f);
    OK(mphys_get_interpolated_pose(w, b, p, q));
    CHECK(p[0] == 0 && p[1] == 10);
    CHECK(mphys_advance(w, 0.01f, &alpha) == 1 && fabsf(alpha - 0.5f) < 1e-4f);
    OK(mphys_get_pos(w, b, now));
    OK(mphys_get_interpolated_pose(w, b, p, q));
    CHECK(fabsf(p[0] - 0.5f * now[0]) < 1e-6f && p[0] > 0);
    memcpy(before, now, sizeof now);
    CHECK(mphys_advance(w, 1.0f, &alpha) == 3 && alpha == 0);
    OK(mphys_get_pos(w, b, now));
    CHECK(now[0] > before[0]);
    CHECK(mphys_advance(w, 0.005f, NULL) == 0);
    OK(mphys_step(w, 0.01f));
    OK(mphys_get_pos(w, b, now));
    OK(mphys_get_interpolated_pose(w, b, p, q));
    CHECK(memcmp(p, now, sizeof p) == 0);
    mphys_world_destroy(w);
}

static void test_interpolation_after_substeps(void)
{
    /* Eleven bodies end inside a tile of eight. `one` takes the same two steps one at a time. */
    enum { BODIES = 11 };
    MphysWorld *two = mphys_world_create(64, NULL, 0), *one = mphys_world_create(64, NULL, 0);
    uint64_t b[BODIES];
    float before[BODIES][3], after[3], p[3], q[4];
    OK(mphys_set_fixed_step(two, 0.01f, 4));
    OK(mphys_set_fixed_step(one, 0.01f, 4));
    for (int i = 0; i < BODIES; i++) {
        MphysBodyDesc d = ball(3.0f * (float)i, 10, (float)i);
        d.vel[0] = 1.0f + (float)i;
        b[i] = mphys_spawn_body(two, &d);
        CHECK(mphys_spawn_body(one, &d) == b[i]);
    }
    CHECK(mphys_advance(one, 0.0101f, NULL) == 1);
    for (int i = 0; i < BODIES; i++) OK(mphys_get_pos(one, b[i], before[i]));
    CHECK(mphys_advance(one, 0.0101f, NULL) == 1);
    CHECK(mphys_advance(two, 0.025f, NULL) == 2);
    for (int i = 0; i < BODIES; i++) {
        OK(mphys_get_pos(one, b[i], after));
        OK(mphys_get_interpolated_pose(two, b[i], p, q));
        for (int k = 0; k < 3; k++) CHECK(fabsf(p[k] - 0.5f * (before[i][k] + after[k])) < 1e-4f);
        CHECK(fabsf(q[3] - 1) < 1e-5f);
    }
    mphys_world_destroy(two);
    mphys_world_destroy(one);
}

static void test_queries(void)
{
    MphysWorld* w = mphys_world_create(64, NULL, 0);
    MphysBodyDesc floor = plane(0, 2, 0), d = ball(0, 3, 0);
    d.motion_type = MPHYS_BODY_STATIC;
    uint64_t f = mphys_spawn_body(w, &floor), b = mphys_spawn_body(w, &d);
    MphysBodyInfo info;
    OK(mphys_get_body_info(w, f, &info));
    CHECK(info.half_extents[0] == 0 && info.half_extents[1] == 1 && info.half_extents[2] == 0);

    MphysHit hit, keep;
    float from[3] = { 0, 10, 0 }, far[3] = { 0, -10, 0 }, side[3] = { 5, 10, 0 }, nan3[3] = { NAN, 0, 0 };
    CHECK(mphys_raycast(w, from, DOWN, 100, &hit) == 1 && hit.body_handle == b && fabsf(hit.distance_or_toi - 6.5f) < 1e-3f);
    CHECK(mphys_raycast(w, side, DOWN, 100, &hit) == 1 && hit.body_handle == f && hit.normal[1] == 1);
    CHECK(mphys_raycast(w, from, UP, 100, &hit) == 0 && hit.hit == 0);
    memset(&hit, 0x5A, sizeof hit);
    keep = hit;
    BAD(mphys_raycast(w, nan3, DOWN, 100, &hit));
    BAD(mphys_raycast(w, from, nan3, 100, &hit));
    BAD(mphys_raycast(w, from, ZERO, 100, &hit));
    BAD(mphys_raycast(w, from, DOWN, INFINITY, &hit));
    BAD(mphys_raycast(w, from, DOWN, 0, &hit));
    BAD(mphys_raycast(w, from, DOWN, 1, NULL));
    BAD(mphys_sweep_sphere(w, nan3, far, 0.5f, &hit));
    BAD(mphys_sweep_sphere(w, from, far, -1, &hit));
    BAD(mphys_sweep_sphere(w, from, far, 0.5f, NULL));
    CHECK(memcmp(&hit, &keep, sizeof hit) == 0);
    CHECK(mphys_sweep_sphere(w, from, far, 0.5f, &hit) == 1 && hit.body_handle == b);

    MphysCapsuleSweep cs = { .start = { 0, 10, 0 }, .end = { 0, -10, 0 }, .radius = 0.3f, .half_height = 0.5f,
                             .ignore_body = MPHYS_INVALID_BODY };
    CHECK(mphys_sweep_capsule(w, &cs, &hit) == 1 && hit.body_handle == b);
    cs.ignore_body = b;
    CHECK(mphys_sweep_capsule(w, &cs, &hit) == 1 && hit.body_handle == f);
    cs.radius = NAN;
    BAD(mphys_sweep_capsule(w, &cs, &hit));
    BAD(mphys_sweep_capsule(w, NULL, &hit));

    uint64_t found[4] = { 0 };
    float at[3] = { 0, 3, 0 };
    CHECK(mphys_overlap_sphere(w, at, 0.5f, found, 4) == 1 && found[0] == b);
    CHECK(mphys_overlap_sphere(w, at, 5, found, 4) == 1); /* planes are not reported */
    CHECK(mphys_overlap_sphere(w, at, 5, found, 0) == 0);
    BAD(mphys_overlap_sphere(w, nan3, 1, found, 4));
    BAD(mphys_overlap_sphere(w, at, -1, found, 4));
    BAD(mphys_overlap_sphere(w, at, 1, NULL, 4));

    MphysCharMoveDesc move = { .pos = { 3, 2, 0 }, .desired_move = { -6, 0, 0 }, .radius = 0.3f, .half_height = 0.5f,
                               .step_height = 0.3f, .max_slope_cos = 0.7f, .skin_width = 0.02f };
    MphysCharMoveResult blocked, through;
    move.pos[1] = 3;
    OK(mphys_move_character(w, &move, &blocked));
    OK(mphys_move_character_ignoring(w, &move, b, &through));
    CHECK(blocked.pos[0] > 0 && through.pos[0] < -2.9f);
    move.radius = NAN;
    BAD(mphys_move_character(w, &move, &blocked));
    BAD(mphys_move_character_ignoring(w, &move, b, &through));
    BAD(mphys_move_character(w, NULL, &blocked));

    /* A trigger is reported by rays and overlaps, and skipped by sweeps. */
    OK(mphys_set_trigger(w, b, 1));
    CHECK(mphys_raycast(w, from, DOWN, 100, &hit) == 1 && hit.body_handle == b);
    CHECK(mphys_overlap_sphere(w, at, 0.5f, found, 4) == 1);
    CHECK(mphys_sweep_sphere(w, from, far, 0.5f, &hit) == 1 && hit.body_handle == f);

    MphysSoaView soa;
    MphysBodyColumns col;
    OK(mphys_soa_view(w, &soa));
    OK(mphys_body_columns(w, &col));
    CHECK(soa.high_water == 2 && soa.body_count == 2 && col.high_water == 2 && col.body_count == 2);
    CHECK(soa.pos_y == col.pos_y && soa.vel_x == col.vel_x && col.pos_y[1] == 3 && col.user_entity_ids[1] == 77);
    CHECK(col.rot_w[1] == 1 && col.rot_x[1] == 0 && col.rot_y[1] == 0 && col.rot_z[1] == 0);
    CHECK(col.pos_x[1] == 0 && col.pos_z[1] == 0 && col.vel_y[1] == 0 && col.vel_z[1] == 0);
    CHECK(col.ang_vel_x[1] == 0 && col.ang_vel_y[1] == 0 && col.ang_vel_z[1] == 0);
    CHECK(col.generations[1] == (uint32_t)(b >> 32));
    CHECK(col.flags[1] == (MPHYS_FLAG_ALIVE | MPHYS_FLAG_TRIGGER));
    BAD(mphys_soa_view(w, NULL));
    BAD(mphys_body_columns(w, NULL));
    d.pos[0] = 1;
    mphys_spawn_body(w, &d);
    CHECK(mphys_overlap_sphere(w, at, 5, found, 4) == 2);
    found[1] = 0;
    CHECK(mphys_overlap_sphere(w, at, 5, found, 1) == 1 && found[1] == 0);
    mphys_world_destroy(w);
}

/* Events of one kind with the body of entity 77. */
static int ball_events(const MphysEvent* e, int n, uint32_t kind)
{
    int found = 0;
    for (int i = 0; i < n; i++) found += e[i].kind == kind && (e[i].user_entity_a == 77 || e[i].user_entity_b == 77);
    return found;
}

static void test_events(void)
{
    /* A ball rests on the floor inside a trigger, which spawned last. */
    MphysWorld* w = mphys_world_create(64, NULL, 0);
    MphysBodyDesc floor = plane(0, 1, 0), d = ball(0, 0.5f, 0), zone = ball(0.2f, 0.5f, 0);
    zone.motion_type = MPHYS_BODY_STATIC;
    zone.user_entity_id = 88;
    mphys_spawn_body(w, &floor);
    uint64_t mover = mphys_spawn_body(w, &d);
    OK(mphys_set_trigger(w, mphys_spawn_body(w, &zone), 1));
    MphysEvent e[8];
    CHECK(mphys_events(w, e, 8) >= 0);
    OK(mphys_step(w, 1.0f / 60.0f));
    int n = mphys_events(w, e, 8), contacts = 0;
    for (int i = 0; i < n; i++) {
        if (e[i].kind != MPHYS_EVENT_COLLISION) continue;
        contacts++;
        CHECK(e[i].began == 1 && e[i].impulse > 0 && e[i].user_entity_a + e[i].user_entity_b == 77);
    }
    CHECK(contacts == 1 && n > contacts && e[0].kind == MPHYS_EVENT_TRIGGER && e[n - 1].kind == MPHYS_EVENT_COLLISION);

    /* A buffer without room for all of them keeps the triggers. */
    memset(e, 0x5A, sizeof e);
    MphysEvent untouched = e[1];
    CHECK(mphys_events(w, e, 1) == 1 && e[0].kind == MPHYS_EVENT_TRIGGER && e[0].user_entity_a == 88);
    CHECK(memcmp(&e[1], &untouched, sizeof untouched) == 0);
    CHECK(mphys_events(w, e, 0) == 0);
    OK(mphys_step(w, 1.0f / 60.0f));
    n = mphys_events(w, e, 8);
    CHECK(n > 0 && e[n - 1].kind == MPHYS_EVENT_COLLISION && e[n - 1].began == 0);
    /* Triggers look at the poses of now, contacts at those of the last step. */
    CHECK(ball_events(e, n, MPHYS_EVENT_TRIGGER) == 1);
    OK(mphys_set_pos(w, mover, (float[]){20, 5, 0}));
    n = mphys_events(w, e, 8);
    CHECK(ball_events(e, n, MPHYS_EVENT_TRIGGER) == 0 && ball_events(e, n, MPHYS_EVENT_COLLISION) == 1);
    BAD(mphys_events(NULL, e, 8));
    BAD(mphys_events(w, NULL, 8));
    mphys_world_destroy(w);
}

int main(void)
{
    test_world();
    test_settings();
    test_bodies();
    test_capacity_and_stats();
    test_sleep_and_gravity();
    test_fixed_step();
    test_interpolation_after_substeps();
    test_queries();
    test_events();
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    printf("PASS SDK C11 | mphys exports and error paths\n");
    return 0;
}
