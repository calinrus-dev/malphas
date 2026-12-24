/* Box3D behind `backend.h`. */
#include "backend.h"
#include "box3d/box3d.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    b3WorldId world;
    int count, substeps;
    float step;
    b3BodyId bodies[];
} Scene;

const char *phys_name(void) { return "Box3D"; }

void *phys_create(const WorldSetup *setup)
{
    Scene *scene = calloc(1, sizeof *scene + (size_t)setup->bodies * sizeof(b3BodyId));
    b3WorldDef def = b3DefaultWorldDef();
    def.gravity = (b3Vec3){0, -setup->gravity, 0};
    def.enableSleep = false;
    def.workerCount = (uint32_t)setup->threads;
    scene->world = b3CreateWorld(&def);
    scene->substeps = setup->effort > 0 ? setup->effort : 4;
    scene->step = setup->step;
    return scene;
}

void phys_add_body(void *world, const BodySetup *body)
{
    Scene *scene = world;
    const BodyState *s = &body->start;
    const float *size = body->size;
    b3BodyDef def = b3DefaultBodyDef();
    def.type = body->fixed ? b3_staticBody : b3_dynamicBody;
    def.position = (b3Pos){s->position[0], s->position[1], s->position[2]};
    def.rotation.v = (b3Vec3){s->rotation[0], s->rotation[1], s->rotation[2]};
    def.rotation.s = s->rotation[3];
    def.linearVelocity = (b3Vec3){s->velocity[0], s->velocity[1], s->velocity[2]};
    def.angularVelocity = (b3Vec3){s->spin[0], s->spin[1], s->spin[2]};
    def.isBullet = body->fast;
    def.allowFastRotation = fabsf(s->spin[0]) > 50; /* The top would be slowed down */
    b3BodyId id = b3CreateBody(scene->world, &def);

    b3ShapeDef shape = b3DefaultShapeDef();
    shape.baseMaterial.friction = body->friction;
    shape.baseMaterial.restitution = body->restitution;
    float ball = 4.18879f * size[0] * size[0] * size[0];
    if (body->shape == SHAPE_BOX) {
        b3BoxHull hull = b3MakeBoxHull(size[0], size[1], size[2]);
        shape.density = body->mass / (8 * size[0] * size[1] * size[2]);
        b3CreateHullShape(id, &shape, &hull.base);
    } else if (body->shape == SHAPE_BALL) {
        b3Sphere sphere = {{0, 0, 0}, size[0]};
        shape.density = body->mass / ball;
        b3CreateSphereShape(id, &shape, &sphere);
    } else {
        b3Capsule capsule = {{0, -size[1], 0}, {0, size[1], 0}, size[0]};
        shape.density = body->mass / (ball + 6.28319f * size[0] * size[0] * size[1]);
        b3CreateCapsuleShape(id, &shape, &capsule);
    }
    scene->bodies[scene->count++] = id;
}

void phys_add_ball_joint(void *world, int32_t a, int32_t b, const float anchor[3])
{
    Scene *scene = world;
    b3Pos at = {anchor[0], anchor[1], anchor[2]};
    b3SphericalJointDef def = b3DefaultSphericalJointDef();
    def.base.bodyIdA = scene->bodies[a];
    def.base.bodyIdB = scene->bodies[b];
    def.base.localFrameA.p = b3Body_GetLocalPoint(scene->bodies[a], at);
    def.base.localFrameB.p = b3Body_GetLocalPoint(scene->bodies[b], at);
    b3CreateSphericalJoint(scene->world, &def);
}

void phys_step(void *world)
{
    Scene *scene = world;
    b3World_Step(scene->world, scene->step, scene->substeps);
}

void phys_read(void *world, int32_t body, BodyState *state)
{
    b3BodyId id = ((Scene *)world)->bodies[body];
    b3Pos p = b3Body_GetPosition(id);
    b3Quat q = b3Body_GetRotation(id);
    b3Vec3 v = b3Body_GetLinearVelocity(id), w = b3Body_GetAngularVelocity(id);
    *state = (BodyState){{p.x, p.y, p.z}, {q.v.x, q.v.y, q.v.z, q.s}, {v.x, v.y, v.z}, {w.x, w.y, w.z}};
}

void phys_destroy(void *world)
{
    b3DestroyWorld(((Scene *)world)->world);
    free(world);
}
