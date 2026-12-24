/* Rapier behind `backend.h`, through its own C API. */
#include "backend.h"
#include "rapier_helpers.h"
#include "rapier_math.h"
#include <math.h>
#include <stdlib.h>

typedef struct {
    R3World *world;
    int count;
    R3RigidBodyHandle bodies[];
} Scene;

const char *phys_name(void) { return "Rapier"; }

void *phys_create(const WorldSetup *setup)
{
    Scene *scene = calloc(1, sizeof *scene + (size_t)setup->bodies * sizeof(R3RigidBodyHandle));
    scene->world = r3NewWorld();
    r3SetGravity(scene->world, r3Vector(0, -setup->gravity, 0));
    r3SetNumThreads(scene->world, (size_t)setup->threads);
    R3IntegrationParameters settings = r3IntegrationParameters(scene->world);
    settings.dt = setup->step;
    if (setup->effort > 0) settings.numSolverIterations = (size_t)setup->effort;
    r3SetIntegrationParameters(scene->world, &settings);
    return scene;
}

void phys_add_body(void *world, const BodySetup *body)
{
    Scene *scene = world;
    const BodyState *s = &body->start;
    R3RigidBodyDesc def = r3DynamicRigidBodyDesc();
    def.bodyType = body->fixed ? R3_FIXED : R3_DYNAMIC;
    def.position.translation = r3Vector(s->position[0], s->position[1], s->position[2]);
    def.position.rotation = (R3Rotation){s->rotation[0], s->rotation[1], s->rotation[2], s->rotation[3]};
    def.linvel = r3Vector(s->velocity[0], s->velocity[1], s->velocity[2]);
    def.angvel = r3Vector(s->spin[0], s->spin[1], s->spin[2]);
    def.canSleep = 0;
    def.ccdEnabled = body->fast != 0;
    def.allowFastRotation = fabsf(s->spin[0]) > 50; /* The top would be slowed down */
    def.gyroscopicForcesEnabled = 1;
    R3ColliderDesc shape;
    if (body->shape == SHAPE_BOX) shape = r3CuboidColliderDesc(r3Vector(body->size[0], body->size[1], body->size[2]));
    else if (body->shape == SHAPE_BALL) shape = r3BallColliderDesc(body->size[0]);
    else shape = r3CapsuleYColliderDesc(body->size[1], body->size[0]);
    shape.massMode = R3_MASS_TOTAL;
    shape.mass = body->mass;
    shape.friction = body->friction;
    shape.restitution = body->restitution;
    scene->bodies[scene->count] = r3InsertRigidBody(scene->world, &def);
    r3InsertCollider(scene->bodies[scene->count++], &shape);
}

/* The scenes join bodies that have not turned yet. */
static R3Vector arm(R3RigidBodyHandle body, const float at[3])
{
    R3Vector p = r3RigidBody_Position(body).translation;
    return r3Vector(at[0] - p.x, at[1] - p.y, at[2] - p.z);
}

void phys_add_ball_joint(void *world, int32_t a, int32_t b, const float anchor[3])
{
    Scene *scene = world;
    R3JointDesc joint = r3DefaultJointDesc();
    joint.lockedAxes = R3_JOINT_SPHERICAL_AXES;
    joint.localFrame1.translation = arm(scene->bodies[a], anchor);
    joint.localFrame2.translation = arm(scene->bodies[b], anchor);
    r3InsertImpulseJoint(scene->bodies[a], scene->bodies[b], &joint);
}

void phys_step(void *world) { r3Step(((Scene *)world)->world, NULL, NULL); }

void phys_read(void *world, int32_t body, BodyState *state)
{
    R3RigidBodyHandle id = ((Scene *)world)->bodies[body];
    R3Pose p = r3RigidBody_Position(id);
    R3Vector v = r3RigidBody_Linvel(id), w = r3RigidBody_Angvel(id);
    *state = (BodyState){{p.translation.x, p.translation.y, p.translation.z},
                         {p.rotation.x, p.rotation.y, p.rotation.z, p.rotation.w}, {v.x, v.y, v.z}, {w.x, w.y, w.z}};
}

void phys_destroy(void *world)
{
    r3FreeWorld(((Scene *)world)->world);
    free(world);
}
