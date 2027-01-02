/* Runs the same scenes on several physics engines and prints a table.
 *
 *     scenes [-t threads] [-e effort] [-r rounds] [-l seconds] [-s words of a row] [-c] ENGINE.so ...
 *
 * -c counts the processor time of all threads instead of the time that passes.
 *
 * Every cell runs in a process of its own: an engine that crashes, or takes longer than the limit, loses a cell and
 * leaves no threads behind. */
#define _GNU_SOURCE
#include "backend.h"
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define G 9.81f
#define STEP (1.0f / 60.0f)
#define MAX_BODIES 8192
#define MAX_JOINTS 4096

typedef struct { float x, y, z; } Vec;
typedef struct { int a, b; Vec from_a, from_b; } Joint;

static const char *(*phys_name_)(void);
static void *(*create)(const WorldSetup *);
static void (*add_body)(void *, const BodySetup *);
static void (*add_ball_joint)(void *, int32_t, int32_t, const float *);
static void (*advance)(void *);
static void (*read_state)(void *, int32_t, BodyState *);
static void (*destroy)(void *);

static int threads = 1, effort = 0, limit = 60;
static clockid_t watch = CLOCK_MONOTONIC;
static void *world;
static BodySetup made[MAX_BODIES]; /* As it was created */
static Joint joints[MAX_JOINTS];
static int bodies, joint_count;
static BodySetup next; /* What the next body has besides shape, place and mass */
static float friction, restitution;
static uint32_t seed;

static Vec vec(const float *p) { return (Vec){p[0], p[1], p[2]}; }
static Vec add(Vec a, Vec b) { return (Vec){a.x + b.x, a.y + b.y, a.z + b.z}; }
static Vec sub(Vec a, Vec b) { return (Vec){a.x - b.x, a.y - b.y, a.z - b.z}; }
static Vec scale(Vec a, float s) { return (Vec){a.x * s, a.y * s, a.z * s}; }
static Vec cross(Vec a, Vec b) { return (Vec){a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
static float dot(Vec a, Vec b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static float length(Vec a) { return sqrtf(dot(a, a)); }

static Vec turn(const float *q, Vec v)
{
    Vec u = {q[0], q[1], q[2]}, t = scale(cross(u, v), 2);
    return add(v, add(scale(t, q[3]), cross(u, t)));
}

static float noise(float from, float to)
{
    seed = seed * 1664525u + 1013904223u;
    return from + (to - from) * (float)(seed >> 8) / 16777216.0f;
}

static void open_world(float gravity, float mu, float e)
{
    WorldSetup setup = {MAX_BODIES, MAX_JOINTS, threads, effort, gravity, STEP};
    world = create(&setup);
    bodies = joint_count = 0;
    friction = mu;
    restitution = e;
    seed = 7;
    next = (BodySetup){.start.rotation = {0, 0, 0, 1}};
}

/* A body without mass is fixed. */
static int put(int shape, float x, float y, float z, float a, float b, float c, float mass)
{
    BodySetup body = next;
    body.shape = shape;
    body.fixed = mass == 0;
    memcpy(body.size, (float[]){a, b, c}, sizeof body.size);
    memcpy(body.start.position, (float[]){x, y, z}, sizeof body.start.position);
    body.mass = mass;
    body.friction = friction;
    body.restitution = restitution;
    made[bodies] = body;
    add_body(world, &body);
    next = (BodySetup){.start.rotation = {0, 0, 0, 1}};
    return bodies++;
}

static int box(float x, float y, float z, float half, float mass) { return put(SHAPE_BOX, x, y, z, half, half, half, mass); }
static int ball(float x, float y, float z, float radius, float mass) { return put(SHAPE_BALL, x, y, z, radius, 0, 0, mass); }
static void ground(void) { put(SHAPE_BOX, 0, -1, 0, 100, 1, 100, 0); }

static void tilt_next(float radians) { memcpy(next.start.rotation, (float[]){0, 0, sinf(radians / 2), cosf(radians / 2)}, 16); }

static void join(int a, int b, float x, float y, float z)
{
    Vec at = {x, y, z};
    joints[joint_count++] = (Joint){a, b, sub(at, vec(made[a].start.position)), sub(at, vec(made[b].start.position))};
    add_ball_joint(world, a, b, (float[]){x, y, z});
}

static void run(int steps)
{
    while (steps-- > 0) advance(world);
}

static BodyState state(int body)
{
    BodyState s;
    read_state(world, body, &s);
    return s;
}

static Vec place(int body) { return vec(state(body).position); }

static float drift_mm(void)
{
    float most = 0;
    for (int i = 0; i < bodies; i++) most = fmaxf(most, length(sub(place(i), vec(made[i].start.position))));
    return most * 1000;
}

static float joint_error_mm(void)
{
    float most = 0;
    for (int i = 0; i < joint_count; i++) {
        BodyState a = state(joints[i].a), b = state(joints[i].b);
        Vec pa = add(vec(a.position), turn(a.rotation, joints[i].from_a));
        Vec pb = add(vec(b.position), turn(b.rotation, joints[i].from_b));
        most = fmaxf(most, length(sub(pa, pb)));
    }
    return most * 1000;
}

/* Angular momentum of a box, and the kinetic energy of the body. */
static Vec momentum(int body, double *energy)
{
    BodyState s = state(body);
    const float *h = made[body].size, back[4] = {-s.rotation[0], -s.rotation[1], -s.rotation[2], s.rotation[3]};
    float m = made[body].mass / 3;
    Vec w = turn(back, vec(s.spin)), v = vec(s.velocity);
    Vec l = {m * (h[1] * h[1] + h[2] * h[2]) * w.x, m * (h[0] * h[0] + h[2] * h[2]) * w.y, m * (h[0] * h[0] + h[1] * h[1]) * w.z};
    *energy = 0.5 * (dot(l, w) + made[body].mass * dot(v, v));
    return turn(s.rotation, l);
}

static double now_ms(void)
{
    struct timespec t;
    clock_gettime(watch, &t);
    return t.tv_sec * 1e3 + t.tv_nsec * 1e-6;
}

static double step_ms(int warm, int count)
{
    run(warm);
    double t = now_ms();
    run(count);
    return (now_ms() - t) / count;
}

/* Scenes that cost */

static void build_block(void)
{
    open_world(G, 0.6f, 0);
    ground();
    for (int i = 0; i < 1000; i++) box(0.5f * (i % 10), 0.25f + 0.5f * (i / 100), 0.5f * (i / 10 % 10), 0.25f, 1);
}

static void build_pyramid(void)
{
    open_world(G, 0.6f, 0);
    ground();
    for (int row = 0; row < 30; row++)
        for (int i = 0; i < 30 - row; i++) box(i + 0.5f * row - 15, 0.5f + row, 0, 0.5f, 1);
}

static void build_pile(void)
{
    open_world(G, 0.6f, 0);
    ground();
    for (int i = 0; i < 4096; i++)
        ball(1.02f * (i % 16) + noise(0, 0.01f), 0.5f + 1.02f * (i / 256), 1.02f * (i / 16 % 16) + noise(0, 0.01f), 0.5f, 1);
}

static void build_pit(void)
{
    open_world(G, 0.6f, 0);
    ground();
    for (int side = -1; side <= 1; side += 2) {
        put(SHAPE_BOX, side * 6, 10, 0, 0.5f, 10, 6.5f, 0);
        put(SHAPE_BOX, 0, 10, side * 6, 5.5f, 10, 0.5f, 0);
    }
    for (int i = 0; i < 2000; i++) {
        float a = noise(0.15f, 0.35f), b = noise(0.15f, 0.35f), c = noise(0.15f, 0.35f);
        float x = i % 10 - 4.5f + noise(-0.1f, 0.1f), y = 0.6f + i / 100, z = i / 10 % 10 - 4.5f + noise(-0.1f, 0.1f);
        Vec axis = {noise(-1, 1), noise(-1, 1), noise(-1, 1)};
        float angle = noise(0, 3), k = sinf(angle / 2) / fmaxf(length(axis), 1e-3f);
        memcpy(next.start.rotation, (float[]){axis.x * k, axis.y * k, axis.z * k, cosf(angle / 2)}, 16);
        put(i % 3, x, y, z, a, b, c, 1);
    }
}

static void build_net(void)
{
    open_world(G, 0.6f, 0);
    for (int i = 0; i < 900; i++) {
        int row = i / 30, column = i % 30;
        ball(column, 0, row, 0.25f, row == 0 ? 0 : 1);
        if (row > 0) join(i - 30, i, column, 0, row - 0.5f);
        if (row > 0 && column > 0) join(i - 1, i, column - 0.5f, 0, row);
    }
}

/* Chains on end that fall over each other */
static void build_heap(void)
{
    open_world(G, 0.6f, 0);
    ground();
    for (int k = 0; k < 100; k++)
        for (int i = 0; i < 6; i++) {
            float x = 0.7f * (k % 10) + 0.02f * (i % 2), z = 0.7f * (k / 10);
            int link = put(SHAPE_CAPSULE, x, 0.3f + 0.5f * i, z, 0.1f, 0.13f, 0, 1);
            if (i > 0) join(link - 1, link, x, 0.05f + 0.5f * i, z);
        }
}

static void build_apart(void)
{
    open_world(0, 0.6f, 0);
    for (int i = 0; i < 4096; i++) {
        memcpy(next.start.spin, (float[]){1, 2, 3}, 12);
        box(3 * (i % 16), 3 * (i / 256), 3 * (i / 16 % 16), 0.5f, 1);
    }
}

static double block_ms(void) { build_block(); return step_ms(60, 60); }
static double pyramid_ms(void) { build_pyramid(); return step_ms(60, 60); }
static double pile_ms(void) { build_pile(); return step_ms(120, 40); }
static double pit_ms(void) { build_pit(); return step_ms(300, 60); }
static double net_ms(void) { build_net(); return step_ms(60, 60); }
static double heap_ms(void) { build_heap(); return step_ms(60, 60); }
static double apart_ms(void) { build_apart(); return step_ms(10, 60); }
static double block_drift(void) { build_block(); run(300); return drift_mm(); }
static double pyramid_drift(void) { build_pyramid(); run(300); return drift_mm(); }
static double net_error(void) { build_net(); run(300); return joint_error_mm(); }

static double pit_worst_ms(void)
{
    build_pit();
    double worst = 0;
    for (int i = 0; i < 300; i++) worst = fmax(worst, step_ms(0, 1));
    return worst;
}

static void build_column(int count)
{
    open_world(G, 0.6f, 0);
    ground();
    for (int i = 0; i < count; i++) box(0, 0.25f + 0.5f * i, 0, 0.25f, 1);
}

static void build_column_40(void) { build_column(40); }

static double same_bits(void (*build)(void))
{
    uint64_t hash[2] = {0, 0};
    for (int k = 0; k < 2; k++) {
        threads = k == 0 ? 1 : 8;
        build();
        run(120);
        for (int i = 0; i < bodies; i++) {
            BodyState s = state(i);
            for (size_t j = 0; j < sizeof s / 4; j++) hash[k] = (hash[k] ^ ((uint32_t *)&s)[j]) * 0x100000001B3u;
        }
        destroy(world);
    }
    return hash[0] == hash[1];
}

static double pit_same_bits(void) { return same_bits(build_pit); }
static double net_same_bits(void) { return same_bits(build_net); }
static double heap_same_bits(void) { return same_bits(build_heap); }
static double block_same_bits(void) { return same_bits(build_block); }
static double pyramid_same_bits(void) { return same_bits(build_pyramid); }
static double column_same_bits(void) { return same_bits(build_column_40); }

/* Scenes with a known answer */

static double slide(void)
{
    open_world(G, 0.5f, 0);
    ground();
    next.start.velocity[0] = 10;
    int b = put(SHAPE_BOX, 0, 0.25f, 0, 0.5f, 0.25f, 0.5f, 1);
    run(180);
    return place(b).x;
}

static double creep(void)
{
    open_world(G, 0.6f, 0);
    float angle = 25 * (float)M_PI / 180;
    tilt_next(angle);
    put(SHAPE_BOX, 0, 0, 0, 10, 1, 10, 0);
    tilt_next(angle);
    int b = box(-1.25f * sinf(angle), 1.25f * cosf(angle), 0, 0.25f, 1);
    run(60);
    Vec from = place(b);
    run(600);
    return length(sub(place(b), from)) * 1000;
}

static double roll(void)
{
    open_world(G, 0.6f, 0);
    float angle = 20 * (float)M_PI / 180;
    tilt_next(angle);
    put(SHAPE_BOX, 0, 0, 0, 50, 1, 50, 0);
    int b = ball(-1.5f * sinf(angle), 1.5f * cosf(angle), 0, 0.5f, 1);
    run(180);
    BodyState s = state(b);
    return length(vec(s.velocity)) / (5.0f / 7 * G * sinf(angle) * 3);
}

static double rebound(void)
{
    open_world(G, 0, 0.8f);
    ground();
    int b = ball(0, 2.1f, 0, 0.1f, 1);
    float top = 0;
    for (int i = 0; i < 90; i++) {
        run(1);
        if (i > 45) top = fmaxf(top, place(b).y - 0.1f);
    }
    return top;
}

static double cradle(void)
{
    open_world(0, 0, 1);
    for (int i = 0; i < 5; i++) ball(i, 0, 0, 0.5f, 1);
    next.start.velocity[0] = 5;
    ball(-3, 0, 0, 0.5f, 1);
    run(60);
    return state(4).velocity[0];
}

static double crowd_energy(void)
{
    open_world(0, 0, 1);
    for (int axis = 0; axis < 3; axis++)
        for (int side = -1; side <= 1; side += 2) {
            float at[3] = {0, 0, 0}, half[3] = {3, 3, 3};
            at[axis] = side * 2.0f;
            half[axis] = 0.5f;
            put(SHAPE_BOX, at[0], at[1], at[2], half[0], half[1], half[2], 0);
        }
    double before = 0, after = 0, e;
    int first = bodies;
    for (int i = 0; i < 27; i++) {
        for (int k = 0; k < 3; k++) next.start.velocity[k] = noise(-3, 3);
        box(i % 3 - 1, i / 3 % 3 - 1, i / 9 - 1, 0.25f, 1);
    }
    for (int i = first; i < bodies; i++) momentum(i, &e), before += e;
    run(300);
    for (int i = first; i < bodies; i++) momentum(i, &e), after += e;
    return after / before;
}

/* A plate that turns around its middle axis flips over and over, with the same angular momentum. */
static double flip_error(void)
{
    open_world(0, 0, 0);
    double e;
    memcpy(next.start.spin, (float[]){0.01f, 10, 0}, 12);
    int b = put(SHAPE_BOX, 0, 0, 0, 0.5f, 0.25f, 0.05f, 1);
    Vec before = momentum(b, &e);
    run(1200);
    return 100 * length(sub(momentum(b, &e), before)) / length(before);
}

/* A fast disc held at one end of its axis turns level around that point, at m g l / (I w). */
static double top_sink(void)
{
    open_world(G, 0, 0);
    int pivot = ball(0, 0, 0, 0.02f, 0);
    float rate = G * 0.3f / (0.08f / 3 * 200);
    memcpy(next.start.spin, (float[]){200, rate, 0}, 12);
    next.start.velocity[2] = -rate * 0.3f;
    int disc = put(SHAPE_BOX, 0.3f, 0, 0, 0.05f, 0.2f, 0.2f, 1);
    join(pivot, disc, 0, 0, 0);
    run(600);
    return fabsf(place(disc).y) * 1000;
}

static double heavy_sink(void)
{
    open_world(G, 0.6f, 0);
    ground();
    box(0, 0.25f, 0, 0.25f, 1);
    int load = box(0, 0.75f, 0, 0.25f, 100);
    run(300);
    return (0.75f - place(load).y) * 1000;
}

static double chain_stretch(float load)
{
    open_world(G, 0.6f, 0);
    int last = ball(0, 0, 0, 0.02f, 0);
    for (int i = 0; i < 10; i++) {
        int link = put(SHAPE_CAPSULE, 0, -0.1f - 0.2f * i, 0, 0.02f, 0.06f, 0, 0.1f);
        join(last, link, 0, -0.2f * i, 0);
        last = link;
    }
    int weight = ball(0, -2.3f, 0, 0.2f, load);
    join(last, weight, 0, -2, 0);
    run(300);
    return (-2.3f - place(weight).y) * 1000;
}

static double chain_100(void) { return chain_stretch(10); }
static double chain_1000(void) { return chain_stretch(100); }

static double column_drift(int count)
{
    build_column(count);
    run(1200);
    return drift_mm();
}

/* 40 boxes of two kinds in turn, given by their half sizes and their mass */
static double uneven_column_drift(Vec even, float even_mass, Vec odd, float odd_mass)
{
    open_world(G, 0.6f, 0);
    ground();
    float y = 0;
    for (int i = 0; i < 40; i++) {
        Vec half = i % 2 ? odd : even;
        put(SHAPE_BOX, 0, y + half.y, 0, half.x, half.y, half.z, i % 2 ? odd_mass : even_mass);
        y += 2 * half.y;
    }
    run(1200);
    return drift_mm();
}

static const Vec cube = {0.25f, 0.25f, 0.25f}, slab = {0.4f, 0.1f, 0.25f}, pillar = {0.2f, 0.4f, 0.15f};

static double column_20(void) { return column_drift(20); }
static double column_40(void) { return column_drift(40); }
static double column_slabs(void) { return uneven_column_drift(slab, 1, slab, 1); }
static double column_pillars(void) { return uneven_column_drift(pillar, 1, pillar, 1); }
static double column_masses(void) { return uneven_column_drift(cube, 5, cube, 1); }

static double bullets_through(void)
{
    open_world(0, 0.6f, 0);
    int first = bodies;
    for (int i = 0; i < 100; i++) {
        next.fast = 1;
        next.start.velocity[0] = 200;
        ball(-5 - 0.0333f * i, 2 * (i / 10), 2 * (i % 10), 0.05f, 1);
    }
    for (int i = 0; i < 100; i++) put(SHAPE_BOX, 0, 2 * (i / 10), 2 * (i % 10), 0.01f, 0.9f, 0.9f, 0);
    run(30);
    int through = 0;
    for (int i = 0; i < 100; i++) through += place(first + i).x > 0;
    return through;
}

typedef struct {
    const char *name, *best;
    double (*run)(void);
    int timed;
} Row;

static const Row rows[] = {
    {"Block of 1000 boxes, ms", "", block_ms, 1},
    {"Pyramid of 465 boxes, ms", "", pyramid_ms, 1},
    {"Pile of 4096 balls, ms", "", pile_ms, 1},
    {"2000 mixed bodies in a pit, ms", "", pit_ms, 1},
    {"Their worst step as they fall in, ms", "", pit_worst_ms, 1},
    {"Net of 870 balls and 1711 joints, ms", "", net_ms, 1},
    {"Heap of 100 chains of 6 capsules, ms", "", heap_ms, 1},
    {"4096 boxes that touch nothing, ms", "", apart_ms, 1},
    {"Drift of the block in 5 s, mm", "0", block_drift, 0},
    {"Drift of the pyramid in 5 s, mm", "0", pyramid_drift, 0},
    {"Worst joint of the net after 5 s, mm", "0", net_error, 0},
    {"Same bits in the pit with 1 and 8 threads", "1", pit_same_bits, 0},
    {"Same bits in the net with 1 and 8 threads", "1", net_same_bits, 0},
    {"Same bits in the heap of chains with 1 and 8 threads", "1", heap_same_bits, 0},
    {"Same bits in the block with 1 and 8 threads", "1", block_same_bits, 0},
    {"Same bits in the pyramid with 1 and 8 threads", "1", pyramid_same_bits, 0},
    {"Same bits in a column of 40 boxes with 1 and 8 threads", "1", column_same_bits, 0},
    {"Box at 10 m/s, mu 0.5, stops after, m", "10.19", slide, 0},
    {"Creep of a box on a 25 degree ramp in 10 s, mm", "0", creep, 0},
    {"Ball that rolls down a ramp, share of its speed", "1", roll, 0},
    {"Rebound of a drop of 2 m, e 0.8, m", "1.28", rebound, 0},
    {"Last ball of a row hit at 5 m/s, e 1, m/s", "5", cradle, 0},
    {"Energy of 27 elastic boxes after 5 s", "1", crowd_energy, 0},
    {"Angular momentum lost by a flipping plate in 20 s, %", "0", flip_error, 0},
    {"Sink of a top at 200 rad/s in 10 s, mm", "0", top_sink, 0},
    {"Sink of 100 kg on 1 kg, mm", "0", heavy_sink, 0},
    {"Stretch of 10 links with 100 times their weight, mm", "0", chain_100, 0},
    {"The same with 1000 times, mm", "0", chain_1000, 0},
    {"Drift of a column of 20 boxes in 20 s, mm", "0", column_20, 0},
    {"The same with 40 boxes, mm", "0", column_40, 0},
    {"With 40 slabs of 0.8 x 0.2 x 0.5 m, mm", "0", column_slabs, 0},
    {"With 40 pillars of 0.4 x 0.8 x 0.3 m, mm", "0", column_pillars, 0},
    {"With 40 boxes of 5 kg and 1 kg in turn, mm", "0", column_masses, 0},
    {"Balls at 200 m/s that cross a 2 cm wall, %", "0", bullets_through, 0},
};

static void load(const char *path)
{
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        fprintf(stderr, "%s\n", dlerror());
        _exit(1);
    }
    *(void **)&phys_name_ = dlsym(lib, "phys_name");
    *(void **)&create = dlsym(lib, "phys_create");
    *(void **)&add_body = dlsym(lib, "phys_add_body");
    *(void **)&add_ball_joint = dlsym(lib, "phys_add_ball_joint");
    *(void **)&advance = dlsym(lib, "phys_step");
    *(void **)&read_state = dlsym(lib, "phys_read");
    *(void **)&destroy = dlsym(lib, "phys_destroy");
}

/* Runs one cell, or asks for the name of the engine without a row. */
static double cell(const char *engine, const Row *row, char *name)
{
    int link[2];
    double value = NAN;
    if (pipe(link) != 0) return value;
    pid_t child = fork();
    if (child == 0) {
        load(engine);
        alarm((unsigned)limit);
        if (row) {
            value = row->run();
            if (write(link[1], &value, sizeof value) < 0) _exit(1);
        } else if (write(link[1], phys_name_(), strlen(phys_name_())) < 0) {
            _exit(1);
        }
        _exit(0);
    }
    close(link[1]);
    if (row) {
        if (read(link[0], &value, sizeof value) != sizeof value) value = NAN;
    } else {
        ssize_t n = read(link[0], name, 63);
        name[n > 0 ? n : 0] = 0;
    }
    close(link[0]);
    waitpid(child, NULL, 0);
    return value;
}

int main(int argc, char **argv)
{
    int rounds = 5, option;
    const char *only = "";
    while ((option = getopt(argc, argv, "t:e:r:l:s:c")) != -1) {
        if (option == 't') threads = atoi(optarg);
        else if (option == 'e') effort = atoi(optarg);
        else if (option == 'r') rounds = atoi(optarg);
        else if (option == 'l') limit = atoi(optarg);
        else if (option == 's') only = optarg;
        else if (option == 'c') watch = CLOCK_PROCESS_CPUTIME_ID;
        else return 2;
    }
    int engines = argc - optind;
    char **engine = argv + optind;
    printf("| | Exact |");
    for (int i = 0; i < engines; i++) {
        char name[64];
        cell(engine[i], NULL, name);
        printf(" %s |", name);
    }
    printf("\n| --- | ---: |");
    for (int i = 0; i < engines; i++) printf(" ---: |");
    printf("\n");
    for (size_t r = 0; r < sizeof rows / sizeof *rows; r++) {
        if (!strstr(rows[r].name, only)) continue;
        double best[32];
        for (int i = 0; i < engines; i++) best[i] = NAN;
        for (int round = 0; round < (rows[r].timed ? rounds : 1); round++)
            for (int k = 0; k < engines; k++) {
                int i = round % 2 ? engines - 1 - k : k; /* The first one of a round finds the processor cooler */
                best[i] = fmin(best[i], cell(engine[i], &rows[r], NULL));
            }
        printf("| %s | %s |", rows[r].name, rows[r].best);
        for (int i = 0; i < engines; i++) printf(isnan(best[i]) ? " - |" : " %.*f |", fabs(best[i]) < 10 ? 3 : fabs(best[i]) < 1000 ? 1 : 0, best[i]);
        printf("\n");
        fflush(stdout);
    }
    return 0;
}
