/* Pure C11 external consumer test for libmalphas_ecs and libmalphas_physics.
 * Links ONLY against sdk/include/malphas_*.h and libmalphas_{ecs,physics}.so. */

#include "malphas_ecs.h"
#include "malphas_physics.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg)); \
        return 1; \
    } \
} while (0)

static int test_ecs_c11(void) {
    CHECK(mecs_abi_version() == MECS_ABI_VERSION, "mecs ABI version mismatch");
    CHECK(sizeof(MecsSlabView) == 72u, "MecsSlabView ABI size mismatch");

    MecsWorld* w = mecs_world_create(4096u, NULL, NULL);
    CHECK(w != NULL, "mecs_world_create failed");

    const uint32_t N = 1000u;
    uint64_t ids[1000];
    uint32_t spawned = mecs_spawn_batch(w, MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY, N, ids);
    CHECK(spawned == N, "mecs_spawn_batch count mismatch");
    CHECK(mecs_entity_count(w) == N, "entity_count mismatch");

    /* Zero-copy 64B-aligned Planar SoA slab iteration in pure C11 */
    uint32_t n_slabs = mecs_iter_slabs(w, MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY, NULL, 0u);
    CHECK(n_slabs > 1u && n_slabs <= 64u, "expected multiple slabs for truncation test");
    MecsSlabView views[64] = {0};
    uint32_t total = mecs_iter_slabs(w, MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY, views, 1u);
    CHECK(total == n_slabs && views[0].count > 0u && views[1].count == 0u, "truncated slab view mismatch");
    uint32_t got = mecs_iter_slabs(w, MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY, views, 64u);
    CHECK(got == n_slabs, "slab view fill mismatch");

    uint32_t seen = 0u;
    for (uint32_t s = 0u; s < got; ++s) {
        CHECK((((uintptr_t)views[s].local_x) & 63u) == 0u, "local_x not 64B aligned");
        CHECK(views[s].vel_x != NULL, "vel_x missing");
        for (uint32_t i = 0u; i < views[s].count; ++i) {
            views[s].local_x[i] = (float)(seen + i) * 0.5f;
            views[s].local_y[i] = 2.0f;
            views[s].local_z[i] = -1.0f;
            views[s].vel_x[i]   = 10.0f;
            views[s].local_x[i] += views[s].vel_x[i] * 0.1f;
        }
        seen += views[s].count;
    }
    CHECK(seen == N, "slab iteration missed entities");

    float pos[3] = { 0.0f, 0.0f, 0.0f };
    CHECK(mecs_get_pos(w, ids[42], pos) == 0, "mecs_get_pos failed");
    CHECK(fabsf(pos[0] - (42.0f * 0.5f + 1.0f)) < 1e-4f, "SoA mutation not reflected in entity pos");
    CHECK(fabsf(pos[1] - 2.0f) < 1e-4f, "pos.y mismatch");

    /* Exact-handle binary snapshot save -> mutate -> restore */
    const uint64_t snap_cap = 2u * 1024u * 1024u;
    void* snap_buf = malloc((size_t)snap_cap);
    CHECK(snap_buf != NULL, "snapshot malloc failed");
    uint64_t snap_sz = mecs_snapshot_save(w, snap_buf, snap_cap);
    CHECK(snap_sz > 64u, "mecs_snapshot_save failed");

    const float moved[3] = { 999.0f, -50.0f, 12.0f };
    CHECK(mecs_set_pos(w, ids[42], moved) == 0, "mecs_set_pos failed");
    CHECK(mecs_despawn(w, ids[10]) == 0, "mecs_despawn failed");
    CHECK(mecs_is_alive(w, ids[10]) == 0, "despawned entity still alive");

    CHECK(mecs_snapshot_load(w, snap_buf, snap_sz) == 0, "mecs_snapshot_load failed");
    CHECK(mecs_is_alive(w, ids[10]) == 1, "snapshot did not restore despawned handle");
    CHECK(mecs_get_pos(w, ids[42], pos) == 0, "get_pos after restore failed");
    CHECK(fabsf(pos[0] - (42.0f * 0.5f + 1.0f)) < 1e-4f, "snapshot did not restore exact position");

    free(snap_buf);
    mecs_world_destroy(w);
    return 0;
}

static int test_physics_c11(void) {
    CHECK(mphys_abi_version() == MPHYS_ABI_VERSION, "mphys ABI version mismatch");
    CHECK(sizeof(MphysBodyDesc) == 72u, "MphysBodyDesc ABI size mismatch");
    CHECK(sizeof(MphysHit) == 40u, "MphysHit ABI size mismatch");
    CHECK(sizeof(MphysCharMoveDesc) == 48u, "MphysCharMoveDesc ABI size mismatch");
    CHECK(sizeof(MphysCharMoveResult) == 40u, "MphysCharMoveResult ABI size mismatch");
    CHECK(sizeof(MphysSoaView) == 56u, "MphysSoaView ABI size mismatch");

    MphysWorld* pw = mphys_world_create(256u, NULL, 0u);
    CHECK(pw != NULL, "mphys_world_create failed");

    /* Static ground plane y = 0 */
    MphysBodyDesc ground;
    memset(&ground, 0, sizeof(ground));
    ground.motion_type = MPHYS_BODY_STATIC;
    ground.shape_kind = MPHYS_SHAPE_PLANE;
    ground.half_extents[1] = 1.0f;
    ground.restitution = 0.2f;
    ground.friction = 0.6f;
    uint64_t h_ground = mphys_spawn_body(pw, &ground);
    CHECK(h_ground != MPHYS_INVALID_BODY, "ground spawn failed");

    /* Static wall box at x = 3.0 */
    MphysBodyDesc wall;
    memset(&wall, 0, sizeof(wall));
    wall.motion_type = MPHYS_BODY_STATIC;
    wall.shape_kind = MPHYS_SHAPE_BOX;
    wall.pos[0] = 3.0f; wall.pos[1] = 1.0f; wall.pos[2] = 0.0f;
    wall.half_extents[0] = 0.5f; wall.half_extents[1] = 1.0f; wall.half_extents[2] = 2.0f;
    uint64_t h_wall = mphys_spawn_body(pw, &wall);
    CHECK(h_wall != MPHYS_INVALID_BODY, "wall spawn failed");

    /* Dynamic sphere falling from (-3.0, 4.0, 0.0) */
    MphysBodyDesc ball;
    memset(&ball, 0, sizeof(ball));
    ball.motion_type = MPHYS_BODY_DYNAMIC;
    ball.shape_kind = MPHYS_SHAPE_SPHERE;
    ball.pos[0] = -3.0f; ball.pos[1] = 4.0f;
    ball.half_extents[0] = 0.5f; ball.half_extents[1] = 0.5f; ball.half_extents[2] = 0.5f;
    ball.mass = 1.0f; ball.restitution = 0.3f; ball.friction = 0.5f;
    uint64_t h_ball = mphys_spawn_body(pw, &ball);
    CHECK(h_ball != MPHYS_INVALID_BODY, "ball spawn failed");

    for (int f = 0; f < 90; ++f) {
        CHECK(mphys_step(pw, 1.0f / 60.0f) == 0, "mphys_step failed");
    }
    float bpos[3] = { 0.0f, 0.0f, 0.0f };
    CHECK(mphys_get_pos(pw, h_ball, bpos) == 0, "mphys_get_pos failed");
    CHECK(bpos[1] >= 0.45f && bpos[1] <= 1.5f, "falling ball did not rest near ground plane");

    /* Zero-copy SoA view */
    MphysSoaView view;
    CHECK(mphys_soa_view(pw, &view) == 0, "mphys_soa_view failed");
    CHECK(view.body_count == 3u && view.pos_y != NULL, "invalid SoA view");
    CHECK((((uintptr_t)view.pos_y) & 63u) == 0u, "physics pos_y not 64B aligned");

    /* Raycast & CCD sphere sweep against wall at x = 2.5 face */
    const float ray_o[3] = { 0.0f, 1.0f, 0.0f };
    const float ray_d[3] = { 1.0f, 0.0f, 0.0f };
    MphysHit rhit;
    CHECK(mphys_raycast(pw, ray_o, ray_d, 10.0f, &rhit) == 1, "raycast missed wall");
    CHECK(rhit.body_handle == h_wall && fabsf(rhit.distance_or_toi - 2.5f) < 0.05f, "raycast distance mismatch");

    const float sw_s[3] = { 0.0f, 1.0f, 0.0f };
    const float sw_e[3] = { 5.0f, 1.0f, 0.0f };
    MphysHit shit;
    CHECK(mphys_sweep_sphere(pw, sw_s, sw_e, 0.5f, &shit) == 1, "CCD sweep missed wall");
    CHECK(shit.body_handle == h_wall && shit.distance_or_toi > 0.35f && shit.distance_or_toi < 0.45f, "CCD TOI mismatch");

    /* Kinematic 3D character collide-and-slide against wall */
    MphysCharMoveDesc cd;
    memset(&cd, 0, sizeof(cd));
    cd.pos[0] = 1.8f; cd.pos[1] = 0.91f; cd.pos[2] = 0.0f;
    cd.desired_move[0] = 1.5f; cd.desired_move[1] = 0.0f; cd.desired_move[2] = 0.5f;
    cd.radius = 0.35f; cd.half_height = 0.55f; cd.step_height = 0.35f;
    cd.max_slope_cos = 0.7071f; cd.skin_width = 0.015f; cd.grounded_in = 1u;
    MphysCharMoveResult cres;
    CHECK(mphys_move_character(pw, &cd, &cres) == 0, "mphys_move_character failed");
    CHECK(cres.pos[0] <= 2.20f && cres.pos[2] > 0.35f, "character did not stop at wall and slide along Z");

    /* C11 ABI validation: reject NaN/Inf and invalid shape_kind without poisoning state */
    MphysBodyDesc bad_desc = ball;
    bad_desc.shape_kind = 99u;
    CHECK(mphys_spawn_body(pw, &bad_desc) == MPHYS_INVALID_BODY, "shape_kind=99 must be rejected");
    bad_desc = ball;
    bad_desc.pos[0] = NAN;
    CHECK(mphys_spawn_body(pw, &bad_desc) == MPHYS_INVALID_BODY, "NaN body pos must be rejected");
    CHECK(mphys_step(pw, NAN) == -1, "mphys_step(NaN) must fail");
    const float bad_vel[3] = { NAN, 0.0f, 0.0f };
    CHECK(mphys_set_vel(pw, h_ball, bad_vel) == -1, "mphys_set_vel(NaN) must fail");
    CHECK(mphys_soa_view(pw, &view) == 0 && view.body_count == 3u, "rejected spawns must not leak body slots");

    mphys_world_destroy(pw);

    /* A caller owns both the handle and the SoA storage, even at unaligned addresses. */
    const size_t need = (size_t)mphys_world_required_bytes(64u);
    CHECK((need & 63u) == 0u, "physics buffer size must support aligned_alloc");
    uint8_t* mem = malloc(need + 65u);
    CHECK(mem != NULL, "physics buffer allocation failed");
    for (size_t offset = 1u; offset <= 64u; ++offset) {
        uint8_t* buf = mem + offset;
        buf[-1] = buf[need] = 0xA5u;
        CHECK(!mphys_world_create(64u, buf, need - 1u), "short physics buffer accepted");
        pw = mphys_world_create(64u, buf, need);
        CHECK(pw && (uintptr_t)pw - (uintptr_t)buf < need, "world handle outside buffer");
        CHECK(mphys_spawn_body(pw, &ball) != MPHYS_INVALID_BODY, "external body spawn failed");
        CHECK(mphys_step(pw, 1.0f / 60.0f) == 0, "external step failed");
        CHECK(mphys_soa_view(pw, &view) == 0 && view.body_count == 1u, "external view failed");
        CHECK((uintptr_t)view.pos_y - (uintptr_t)buf < need && ((uintptr_t)view.pos_y & 63u) == 0u,
              "external position column outside buffer or misaligned");
        mphys_world_destroy(pw);
        CHECK(buf[-1] == 0xA5u && buf[need] == 0xA5u, "physics buffer guard changed");
    }
    free(mem);
    return 0;
}

int main(void) {
    if (test_ecs_c11() != 0) return 1;
    if (test_physics_c11() != 0) return 1;
    printf("PASS SDK C11 | libmalphas_ecs (1000 ents SoA + snapshot) & libmalphas_physics (step+raycast+CCD+char) OK\n");
    return 0;
}
