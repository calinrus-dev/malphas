// Jolt behind `backend.h`.
#include <Jolt/Jolt.h>

#include <Jolt/Core/Factory.h>
#include <Jolt/Core/JobSystemSingleThreaded.h>
#include <Jolt/Core/JobSystemThreadPool.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseLayerInterfaceTable.h>
#include <Jolt/Physics/Collision/BroadPhase/ObjectVsBroadPhaseLayerFilterTable.h>
#include <Jolt/Physics/Collision/ObjectLayerPairFilterTable.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/CapsuleShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Constraints/PointConstraint.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/RegisterTypes.h>

#include <algorithm>
#include <vector>

extern "C" {
#include "backend.h"
}

using namespace JPH;

namespace {

constexpr ObjectLayer FIXED = 0, MOVING = 1;

struct Scene {
    TempAllocatorImpl memory{256 << 20};
    JobSystem *jobs;
    BroadPhaseLayerInterfaceTable layers{2, 2};
    ObjectLayerPairFilterTable pairs{2};
    ObjectVsBroadPhaseLayerFilterTable *against;
    PhysicsSystem system;
    std::vector<Body *> bodies;
    float step;
    bool ready = false;
};

Vec3 vec(const float *p) { return Vec3(p[0], p[1], p[2]); }

} // namespace

extern "C" {

const char *phys_name(void) { return "Jolt"; }

void *phys_create(const WorldSetup *setup)
{
    RegisterDefaultAllocator();
    if (!Factory::sInstance) {
        Factory::sInstance = new Factory();
        RegisterTypes();
    }
    Scene *scene = new Scene;
    if (setup->threads > 1)
        scene->jobs = new JobSystemThreadPool(cMaxPhysicsJobs, cMaxPhysicsBarriers, setup->threads - 1);
    else
        scene->jobs = new JobSystemSingleThreaded(cMaxPhysicsJobs);
    scene->pairs.EnableCollision(FIXED, MOVING);
    scene->pairs.EnableCollision(MOVING, MOVING);
    scene->layers.MapObjectToBroadPhaseLayer(FIXED, BroadPhaseLayer(0));
    scene->layers.MapObjectToBroadPhaseLayer(MOVING, BroadPhaseLayer(1));
    scene->against = new ObjectVsBroadPhaseLayerFilterTable(scene->layers, 2, scene->pairs, 2);
    scene->system.Init(setup->bodies, 0, 8 * setup->bodies, 8 * setup->bodies, scene->layers, *scene->against, scene->pairs);
    scene->system.SetGravity(Vec3(0, -setup->gravity, 0));
    PhysicsSettings settings;
    settings.mAllowSleeping = false;
    if (setup->effort > 0) settings.mNumVelocitySteps = setup->effort;
    scene->system.SetPhysicsSettings(settings);
    scene->step = setup->step;
    return scene;
}

void phys_add_body(void *world, const BodySetup *body)
{
    Scene *scene = static_cast<Scene *>(world);
    const float *size = body->size;
    const Shape *shape;
    if (body->shape == SHAPE_BOX) // Rounded by 5 cm at most, its default, but never away
        shape = new BoxShape(vec(size), std::min(cDefaultConvexRadius, 0.5f * std::min({size[0], size[1], size[2]})));
    else if (body->shape == SHAPE_BALL)
        shape = new SphereShape(size[0]);
    else
        shape = new CapsuleShape(size[1], size[0]);
    const float *q = body->start.rotation;
    BodyCreationSettings settings(
        shape, RVec3(vec(body->start.position)), Quat(q[0], q[1], q[2], q[3]).Normalized(),
        body->fixed ? EMotionType::Static : EMotionType::Dynamic, body->fixed ? FIXED : MOVING);
    settings.mFriction = body->friction;
    settings.mRestitution = body->restitution;
    settings.mLinearVelocity = vec(body->start.velocity);
    settings.mAngularVelocity = vec(body->start.spin);
    settings.mLinearDamping = settings.mAngularDamping = 0;
    settings.mMaxAngularVelocity = 1000;
    settings.mApplyGyroscopicForce = true; // Off by default
    settings.mMotionQuality = body->fast ? EMotionQuality::LinearCast : EMotionQuality::Discrete;
    settings.mOverrideMassProperties = EOverrideMassProperties::CalculateInertia;
    settings.mMassPropertiesOverride.mMass = body->fixed ? 1 : body->mass;
    BodyInterface &bodies = scene->system.GetBodyInterfaceNoLock();
    Body *made = bodies.CreateBody(settings);
    bodies.AddBody(made->GetID(), EActivation::Activate);
    scene->bodies.push_back(made);
}

void phys_add_ball_joint(void *world, int32_t a, int32_t b, const float anchor[3])
{
    Scene *scene = static_cast<Scene *>(world);
    PointConstraintSettings settings;
    settings.mPoint1 = settings.mPoint2 = RVec3(vec(anchor));
    scene->system.AddConstraint(settings.Create(*scene->bodies[a], *scene->bodies[b]));
}

void phys_step(void *world)
{
    Scene *scene = static_cast<Scene *>(world);
    if (!scene->ready) scene->system.OptimizeBroadPhase();
    scene->ready = true;
    scene->system.Update(scene->step, 1, &scene->memory, scene->jobs);
}

void phys_read(void *world, int32_t index, BodyState *state)
{
    const Body &body = *static_cast<Scene *>(world)->bodies[index];
    Vec3 p(body.GetCenterOfMassPosition()), v = body.IsStatic() ? Vec3::sZero() : body.GetLinearVelocity();
    Vec3 w = body.IsStatic() ? Vec3::sZero() : body.GetAngularVelocity();
    Quat q = body.GetRotation();
    *state = {{p.GetX(), p.GetY(), p.GetZ()}, {q.GetX(), q.GetY(), q.GetZ(), q.GetW()},
              {v.GetX(), v.GetY(), v.GetZ()}, {w.GetX(), w.GetY(), w.GetZ()}};
}

void phys_destroy(void *world)
{
    Scene *scene = static_cast<Scene *>(world);
    for (Body *body : scene->bodies) {
        scene->system.GetBodyInterfaceNoLock().RemoveBody(body->GetID());
        scene->system.GetBodyInterfaceNoLock().DestroyBody(body->GetID());
    }
    delete scene;
}
}
