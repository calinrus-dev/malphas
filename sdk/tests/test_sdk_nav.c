/* Every mnav_* export, including its error paths. */
#include "malphas_nav.h"
#include "test_sdk_common.h"

#define OK(call) CHECK((call) == MNAV_OK)
#define BAD(call) CHECK((call) == MNAV_ERR_INVALID_ARGUMENT)

enum { SIDE = 64, AGENTS = 16, POINTS = 16 };
static const MnavAgentShape SHAPE = { 0.3f, 1.8f, 0.3f };
static const float CORNER[3] = { -16, 0, -16 }, START[3] = { -8, 0, 0 }, GOAL[3] = { 8, 0, 0 }, OUTSIDE[3] = { 99, 0, 0 };

/* A dirty buffer with a guard byte on each side, so objects get an odd address. */
static uint8_t* dirty(uint64_t bytes) { return memset(malloc(bytes + 2), 0xA5, bytes + 2); }

static void test_grid(void)
{
    CHECK(mnav_abi_version() == MNAV_ABI_VERSION && mnav_grid_cells(NULL) == NULL);
    CHECK(mnav_grid_required_bytes(0, 4) == 0 && mnav_grid_required_bytes(4, MNAV_MAX_SIDE + 1) == 0);
    CHECK(mnav_grid_required_bytes(MNAV_MAX_SIDE, MNAV_MAX_SIDE) > 36ull * MNAV_MAX_SIDE * MNAV_MAX_SIDE);
    uint64_t need = mnav_grid_required_bytes(SIDE, SIDE);
    uint8_t* raw = dirty(need);
    CHECK(!mnav_grid_create(SIDE, SIDE, CORNER, 0.5f, NULL, need) && !mnav_grid_create(SIDE, SIDE, CORNER, 0.5f, raw, need - 1));
    CHECK(!mnav_grid_create(SIDE, SIDE, CORNER, NAN, raw, need) && !mnav_grid_create(SIDE, SIDE, CORNER, 1e37f, raw, need));
    MnavGrid* g = mnav_grid_create(SIDE, SIDE, CORNER, 0.5f, raw + 1, need);
    float points[POINTS][3];
    uint32_t count = 9;
    const float lo[3] = { -1, 0, -16 }, hi[3] = { 1, 2, 8 }, end[3] = { 1, 2, 16 }, open_end[3] = { 1, 2, INFINITY };
    OK(mnav_grid_block_aabb(g, lo, hi, &SHAPE));
    CHECK(mnav_grid_block_aabb(g, hi, lo, &SHAPE) == -1 && mnav_grid_block_aabb(g, lo, open_end, &SHAPE) == -1);
    CHECK(mnav_find_path(g, START, GOAL, points[0], POINTS, &count) == MNAV_ERR_NOT_BUILT && count == 9);
    CHECK(mnav_grid_build(g) == MNAV_OK && mnav_grid_build(NULL) == MNAV_ERR_INVALID_ARGUMENT);
    CHECK((mnav_grid_cells(g)[32 * SIDE + 16] & 0xFF) == 0xFF && mnav_grid_cells(g)[32 * SIDE + 32] == 0xFFFFFF00u);
    CHECK(mnav_find_path(g, START, GOAL, points[0], POINTS, &count) == MNAV_PATH_FOUND && count >= 2 && count < POINTS);
    CHECK(points[0][2] > 8 && !memcmp(points[count - 1], GOAL, sizeof GOAL));
    points[1][0] = 77;
    CHECK(mnav_find_path(g, START, GOAL, points[0], 1, &count) == MNAV_PATH_TRUNCATED && count == 1 && points[1][0] == 77);
    CHECK(mnav_find_path(g, OUTSIDE, GOAL, points[0], POINTS, &count) == MNAV_PATH_START_BLOCKED && count == 0);
    CHECK(mnav_find_path(g, START, lo, points[0], POINTS, &count) == MNAV_PATH_GOAL_BLOCKED);
    BAD(mnav_find_path(g, open_end, GOAL, points[0], POINTS, &count));
    CHECK(mnav_grid_block_aabb(g, lo, end, &SHAPE) == MNAV_OK && mnav_grid_build(g) == MNAV_OK);
    CHECK(mnav_find_path(g, START, GOAL, points[0], POINTS, &count) == MNAV_PATH_UNREACHABLE && raw[0] == 0xA5 && raw[need + 1] == 0xA5);
    free(raw);
}

static void test_crowd(void)
{
    CHECK(mnav_crowd_required_bytes(0, 1) == 0 && mnav_crowd_required_bytes(UINT32_MAX, UINT32_MAX) == 0);
    CHECK(mnav_crowd_required_bytes(MNAV_MAX_AGENTS, MNAV_MAX_PATH_POINTS) > 12ull << 36);
    uint64_t grid_bytes = mnav_grid_required_bytes(SIDE, SIDE), need = mnav_crowd_required_bytes(AGENTS, POINTS);
    uint8_t *grid_raw = dirty(grid_bytes), *raw = dirty(need);
    MnavGrid* g = mnav_grid_create(SIDE, SIDE, CORNER, 0.5f, grid_raw + 1, grid_bytes);
    CHECK(!mnav_crowd_create(AGENTS, POINTS, 2.5f, 0, raw, need) && !mnav_crowd_create(AGENTS, POINTS, 2.5f, 2, raw, need - 1));
    MnavCrowd* c = mnav_crowd_create(AGENTS, POINTS, 2.5f, 2, raw + 1, need);
    MnavCrowdView view;
    float goals[AGENTS][3];
    for (int i = 0; i < AGENTS; i++) {
        const float at[3] = { i % 2 ? 10.0f : -10.0f, 0, (float)(i - 8) };
        CHECK(mnav_crowd_add(c, at, 0.3f, 2) == i);
        goals[i][0] = -at[0], goals[i][1] = 0, goals[i][2] = at[2];
    }
    CHECK(mnav_crowd_add(c, START, 0.3f, 2) == MNAV_ERR_CAPACITY);
    CHECK(mnav_crowd_add(c, NULL, 0.3f, 2) == -1 && mnav_crowd_add(c, START, NAN, 2) == -1);
    CHECK(mnav_crowd_set_goal(c, g, 0, GOAL) == MNAV_ERR_NOT_BUILT && mnav_crowd_step(c, g, 0.1f) == MNAV_ERR_NOT_BUILT);
    OK(mnav_grid_build(g));
    for (uint32_t i = 0; i < AGENTS; i++) CHECK(mnav_crowd_set_goal(c, g, i, goals[i]) == MNAV_PATH_FOUND);
    BAD(mnav_crowd_set_goal(c, g, AGENTS, GOAL));
    CHECK(mnav_crowd_step(c, g, NAN) == -1 && mnav_crowd_step(c, g, 1e-39f) == -1);
    OK(mnav_crowd_view(c, &view));
    for (int step = 0; step < 1200; step++) OK(mnav_crowd_step(c, g, 1.0f / 60.0f));
    for (int i = 0; i < AGENTS; i++)
        CHECK(view.path_cursor[i] == view.path_count[i] && fabsf(view.pos_xz[2 * i] - goals[i][0]) < 1);
    CHECK(raw[0] == 0xA5 && raw[need + 1] == 0xA5 && grid_raw[0] == 0xA5 && grid_raw[grid_bytes + 1] == 0xA5);
    free(raw);
    free(grid_raw);
}

int main(void)
{
    test_grid();
    test_crowd();
    if (!failures) printf("PASS SDK C11 | mnav exports and error paths\n");
    return failures != 0;
}
