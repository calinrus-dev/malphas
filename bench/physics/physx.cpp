// PhysX behind `backend.h`, with its substepped solver.
#include <PxPhysicsAPI.h>

#include <vector>

extern "C" {
#include "backend.h"
}

using namespace physx;

namespace {

PxDefaultAllocator allocator;
PxDefaultErrorCallback errors;
PxPhysics *physics;

struct Scene {
    PxScene *scene;
    PxDefaultCpuDispatcher *threads;
    std::vector<PxRigidActor *> bodies;
    int effort;
    float step;
};

PxVec3 vec(const float *p) { return PxVec3(p[0], p[1], p[2]); }

PxFilterFlags filter(PxFilterObjectAttributes, PxFilterData a, PxFilterObjectAttributes, PxFilterData b, PxPairFlags &pair, const void *, PxU32)
{
    pair = PxPairFlag::eCONTACT_DEFAULT;
    if (a.word0 | b.word0) pair |= PxPairFlag::eDETECT_CCD_CONTACT;
    return PxFilterFlag::eDEFAULT;
}

} // namespace

extern "C" {

const char *phys_name(void) { return "PhysX"; }

void *phys_create(const WorldSetup *setup)
{
    if (!physics) {
        physics = PxCreatePhysics(PX_PHYSICS_VERSION, *PxCreateFoundation(PX_PHYSICS_VERSION, allocator, errors), PxTolerancesScale());
        PxInitExtensions(*physics, nullptr);
    }
    Scene *scene = new Scene;
    scene->threads = PxDefaultCpuDispatcherCreate(setup->threads > 1 ? setup->threads : 0);
    scene->effort = setup->effort > 0 ? setup->effort : 4;
    scene->step = setup->step;
    PxSceneDesc desc(physics->getTolerancesScale());
    desc.gravity = PxVec3(0, -setup->gravity, 0);
    desc.cpuDispatcher = scene->threads;
    desc.filterShader = filter;
    desc.solverType = PxSolverType::eTGS;
    desc.flags |= PxSceneFlag::eENABLE_CCD;
    scene->scene = physics->createScene(desc);
    return scene;
}

void phys_add_body(void *world, const BodySetup *body)
{
    Scene *scene = static_cast<Scene *>(world);
    const float *q = body->start.rotation, *size = body->size;
    PxTransform pose(vec(body->start.position), PxQuat(q[0], q[1], q[2], q[3]).getNormalized());
    PxMaterial *material = physics->createMaterial(body->friction, body->friction, body->restitution);
    PxShape *shape;
    if (body->shape == SHAPE_BOX) {
        shape = physics->createShape(PxBoxGeometry(vec(size)), *material, true);
    } else if (body->shape == SHAPE_BALL) {
        shape = physics->createShape(PxSphereGeometry(size[0]), *material, true);
    } else {
        shape = physics->createShape(PxCapsuleGeometry(size[0], size[1]), *material, true);
        shape->setLocalPose(PxTransform(PxQuat(PxHalfPi, PxVec3(0, 0, 1))));
    }
    shape->setSimulationFilterData(PxFilterData(body->fast, 0, 0, 0));
    PxRigidActor *actor;
    if (body->fixed) {
        actor = physics->createRigidStatic(pose);
        actor->attachShape(*shape);
    } else {
        PxRigidDynamic *moving = physics->createRigidDynamic(pose);
        moving->attachShape(*shape);
        PxRigidBodyExt::setMassAndUpdateInertia(*moving, body->mass);
        moving->setLinearVelocity(vec(body->start.velocity));
        moving->setMaxAngularVelocity(1000);
        moving->setAngularVelocity(vec(body->start.spin));
        moving->setAngularDamping(0);
        moving->setSleepThreshold(0);
        moving->setSolverIterationCounts(scene->effort, 1);
        moving->setRigidBodyFlag(PxRigidBodyFlag::eENABLE_GYROSCOPIC_FORCES, true);
        moving->setRigidBodyFlag(PxRigidBodyFlag::eENABLE_CCD, body->fast != 0);
        actor = moving;
    }
    shape->release();
    scene->scene->addActor(*actor);
    scene->bodies.push_back(actor);
}

// The scenes join bodies that have not turned yet.
void phys_add_ball_joint(void *world, int32_t a, int32_t b, const float anchor[3])
{
    Scene *scene = static_cast<Scene *>(world);
    PxRigidActor *one = scene->bodies[a], *other = scene->bodies[b];
    PxSphericalJointCreate(*physics, one, PxTransform(vec(anchor) - one->getGlobalPose().p), other,
                           PxTransform(vec(anchor) - other->getGlobalPose().p));
}

void phys_step(void *world)
{
    Scene *scene = static_cast<Scene *>(world);
    scene->scene->simulate(scene->step);
    scene->scene->fetchResults(true);
}

void phys_read(void *world, int32_t index, BodyState *state)
{
    const PxRigidActor *actor = static_cast<Scene *>(world)->bodies[index];
    const PxRigidDynamic *moving = actor->is<PxRigidDynamic>();
    PxTransform pose = actor->getGlobalPose();
    PxVec3 v = moving ? moving->getLinearVelocity() : PxVec3(0), w = moving ? moving->getAngularVelocity() : PxVec3(0);
    *state = {{pose.p.x, pose.p.y, pose.p.z}, {pose.q.x, pose.q.y, pose.q.z, pose.q.w}, {v.x, v.y, v.z}, {w.x, w.y, w.z}};
}

void phys_destroy(void *world)
{
    Scene *scene = static_cast<Scene *>(world);
    for (PxRigidActor *actor : scene->bodies) actor->release();
    scene->scene->release();
    scene->threads->release();
    delete scene;
}
}
