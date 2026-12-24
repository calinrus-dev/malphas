/* MuJoCo behind `backend.h`. It has no coefficient of restitution: a scene that needs one ends here. */
#include "backend.h"
#include <mujoco/mujoco.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    mjSpec *spec;
    mjModel *model;
    mjData *data;
    int count, substeps, threads;
    float step;
    BodySetup bodies[];
} Scene;

const char *phys_name(void) { return "MuJoCo"; }

void *phys_create(const WorldSetup *setup)
{
    Scene *scene = calloc(1, sizeof *scene + (size_t)setup->bodies * sizeof(BodySetup));
    scene->substeps = setup->effort > 0 ? setup->effort : 8; /* 2.08 ms. Its default is 2 */
    scene->step = setup->step;
    scene->threads = setup->threads;
    scene->spec = mj_makeSpec();
    scene->spec->memory = (mjtSize)2 << 30;
    scene->spec->option.timestep = setup->step / scene->substeps;
    memcpy(scene->spec->option.gravity, (mjtNum[]){0, -setup->gravity, 0}, 3 * sizeof(mjtNum));
    return scene;
}

static char *name(int body)
{
    static char text[16];
    snprintf(text, sizeof text, "b%d", body);
    return text;
}

void phys_add_body(void *world, const BodySetup *body)
{
    Scene *scene = world;
    if (body->restitution > 0) exit(1);
    const float *size = body->size, *q = body->start.rotation;
    mjsBody *made = mjs_addBody(mjs_findBody(scene->spec, "world"), NULL);
    mjs_setName(made->element, name(scene->count));
    for (int i = 0; i < 3; i++) made->pos[i] = body->start.position[i];
    memcpy(made->quat, (double[]){q[3], q[0], q[1], q[2]}, sizeof made->quat);
    if (!body->fixed) mjs_addFreeJoint(made);
    mjsGeom *geom = mjs_addGeom(made, NULL);
    geom->friction[0] = body->friction;
    if (body->mass > 0) geom->mass = body->mass;
    memcpy(geom->size, (double[]){size[0], size[1], size[2]}, sizeof geom->size);
    geom->type = body->shape == SHAPE_BOX ? mjGEOM_BOX : body->shape == SHAPE_BALL ? mjGEOM_SPHERE : mjGEOM_CAPSULE;
    if (body->shape == SHAPE_CAPSULE) memcpy(geom->quat, (double[]){0.70710678, 0.70710678, 0, 0}, sizeof geom->quat);
    scene->bodies[scene->count++] = *body;
}

/* The scenes join bodies that have not turned yet. */
void phys_add_ball_joint(void *world, int32_t a, int32_t b, const float anchor[3])
{
    Scene *scene = world;
    mjsEquality *joint = mjs_addEquality(scene->spec, NULL);
    joint->type = mjEQ_CONNECT;
    joint->objtype = mjOBJ_BODY;
    mjs_setString(joint->name1, name(a));
    mjs_setString(joint->name2, name(b));
    for (int i = 0; i < 3; i++) joint->data[i] = anchor[i] - scene->bodies[a].start.position[i];
}

static void build(Scene *scene)
{
    if (scene->data) return;
    scene->model = mj_compile(scene->spec, NULL);
    if (!scene->model) {
        fprintf(stderr, "%s\n", mjs_getError(scene->spec));
        exit(1);
    }
    scene->data = mj_makeData(scene->model);
    if (scene->threads > 1) mju_threadpool(scene->data, scene->threads);
    for (int i = 0; i < scene->count; i++) {
        const BodyState *s = &scene->bodies[i].start;
        if (scene->bodies[i].fixed) continue;
        mjtNum *v = scene->data->qvel + scene->model->body_dofadr[i + 1], back[4], spin[3] = {s->spin[0], s->spin[1], s->spin[2]};
        for (int k = 0; k < 3; k++) v[k] = s->velocity[k];
        mju_negQuat(back, (mjtNum[]){s->rotation[3], s->rotation[0], s->rotation[1], s->rotation[2]});
        mju_rotVecQuat(v + 3, spin, back); /* In the axes of the body */
    }
}

void phys_step(void *world)
{
    Scene *scene = world;
    build(scene);
    for (int i = 0; i < scene->substeps; i++) mj_step(scene->model, scene->data);
}

void phys_read(void *world, int32_t body, BodyState *state)
{
    Scene *scene = world;
    build(scene);
    *state = scene->bodies[body].start;
    if (scene->bodies[body].fixed) return;
    const mjtNum *p = scene->data->qpos + scene->model->jnt_qposadr[scene->model->body_jntadr[body + 1]];
    const mjtNum *v = scene->data->qvel + scene->model->body_dofadr[body + 1];
    mjtNum spin[3];
    mju_rotVecQuat(spin, v + 3, p + 3);
    for (int i = 0; i < 3; i++) {
        state->position[i] = (float)p[i];
        state->rotation[i] = (float)p[4 + i];
        state->velocity[i] = (float)v[i];
        state->spin[i] = (float)spin[i];
    }
    state->rotation[3] = (float)p[3];
}

void phys_destroy(void *world)
{
    Scene *scene = world;
    if (scene->data) {
        mj_deleteData(scene->data);
        mj_deleteModel(scene->model);
    }
    mj_deleteSpec(scene->spec);
    free(scene);
}
