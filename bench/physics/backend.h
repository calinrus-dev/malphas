#ifndef PHYSICS_BACKEND_H
#define PHYSICS_BACKEND_H

#include <stdint.h>

/* A physics engine behind the few calls the scenes need. Each engine is a shared library that exports them.
 * Metres, kilograms, seconds, y up, rotations as x, y, z, w. A body is known by the order of its creation. */

enum { SHAPE_BOX, SHAPE_BALL, SHAPE_CAPSULE };

typedef struct {
    float position[3], rotation[4], velocity[3], spin[3];
} BodyState;

typedef struct {
    int32_t shape;
    int32_t fixed;
    int32_t fast;  /* Has to stop at thin bodies */
    float size[3]; /* Half extents, or radius and half length of the core along y */
    float mass, friction, restitution;
    BodyState start;
} BodySetup;

typedef struct {
    int32_t bodies, joints;
    int32_t threads;
    int32_t effort; /* Substeps or solver iterations of a step. 0 keeps the default of the engine */
    float gravity, step;
} WorldSetup;

const char *phys_name(void);
void *phys_create(const WorldSetup *setup);
void phys_add_body(void *world, const BodySetup *body);
void phys_add_ball_joint(void *world, int32_t a, int32_t b, const float anchor[3]);
void phys_step(void *world);
void phys_read(void *world, int32_t body, BodyState *state);
void phys_destroy(void *world);

#endif
