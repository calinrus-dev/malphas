"""XPBD cloth (Macklin et al. 2016) with small substeps (Macklin et al. 2019) and no scratch memory.

A substep runs contacts, constraints in order, constraints in reverse, contacts. A single one-way sweep per substep
is cheaper, but it is not symmetric: with velocity carried between substeps some modes grow, and a sheet that
hits a collider can blow up. More substeps do not prevent it.

Every correction `dx` is added to the position and `dx / h` to the velocity as it is applied. That gives the usual
`v = (x - x_prev) / h` without storing `x_prev` or losing precision far from the origin, and it lets a
collider that moved into the cloth push it out without throwing it."""

from std.math import sqrt
from math.vec import Vec3f

comptime CLOTH_VALUE_LIMIT: Float32 = 1e9
"""Largest magnitude accepted for any input, so squares stay finite in Float32."""
comptime CLOTH_MIN_SUBSTEP_S: Float32 = 1e-6
comptime CLOTH_MAX_STEP_S: Float32 = 1.0


@fieldwise_init
struct ClothParticle(Copyable, Movable, TrivialRegisterPassable):
    """28-byte point mass. `inv_mass == 0` pins it: forces and constraints leave it alone."""
    var pos: Vec3f
    var vel: Vec3f
    var inv_mass: Float32

    @staticmethod
    @always_inline
    def at_rest(pos: Vec3f, inv_mass: Float32) -> Self:
        return Self(pos, Vec3f(0.0, 0.0, 0.0), inv_mass)

    @always_inline
    def drive_to(mut self, target: Vec3f, dt_s: Float32):
        """Move a pinned particle to `target` over the next step of `dt_s`, spread across its substeps.
        Writing `pos` instead gives the whole move to the first substep and jerks the cloth."""
        self.vel = (target - self.pos) / dt_s


@fieldwise_init
struct ClothConstraint(Copyable, Movable, TrivialRegisterPassable):
    """
    16-byte distance constraint between two particles. An edge of the mesh resists stretch, and a pair two
    edges apart resists bending. `compliance` is the inverse stiffness in m/N; 0 is rigid.
    """
    var a: UInt32
    var b: UInt32
    var rest_length: Float32
    var compliance: Float32


@fieldwise_init
struct ClothCollider(Copyable, Movable, TrivialRegisterPassable):
    """28-byte capsule from `a` to `b`, or a sphere when they are equal. Particles have no radius of their
    own: add the cloth thickness, and some of the edge length on small colliders, to `radius`."""
    var a: Vec3f
    var b: Vec3f
    var radius: Float32

    @staticmethod
    @always_inline
    def sphere(center: Vec3f, radius: Float32) -> Self:
        return Self(center, center, radius)


struct ClothConfig(Copyable, Movable, TrivialRegisterPassable):
    """Forces and substeps. With rigid edges the leftover stretch falls with the square of the substep."""
    var gravity: Vec3f
    var wind: Vec3f
    """Air velocity in m/s. It acts through `drag`, so a drag of 0 means no wind."""
    var drag: Float32
    """Air drag per particle in kg/s."""
    var damping: Float32
    """Rate in 1/s at which velocity decays, whatever the mass."""
    var substeps: Int

    def __init__(
        out self,
        gravity: Vec3f = Vec3f(0.0, -9.81, 0.0),
        wind: Vec3f = Vec3f(0.0, 0.0, 0.0),
        drag: Float32 = 0.0,
        damping: Float32 = 0.5,
        substeps: Int = 16,
    ):
        self.gravity = gravity
        self.wind = wind
        self.drag = drag
        self.damping = damping
        self.substeps = substeps


@fieldwise_init
struct ClothMesh[po: MutOrigin, co: ImmOrigin](Copyable, Movable):
    """View of caller-owned particles and constraints."""
    var particles: Span[ClothParticle, Self.po]
    var constraints: Span[ClothConstraint, Self.co]


@always_inline
def _bounded(x: Float32) -> Bool:
    """False for NaN too."""
    return abs(x) <= CLOTH_VALUE_LIMIT


@always_inline
def _bounded(v: Vec3f) -> Bool:
    return _bounded(v.x) and _bounded(v.y) and _bounded(v.z)


@always_inline
def _non_negative(x: Float32) -> Bool:
    return x >= Float32(0.0) and x <= CLOTH_VALUE_LIMIT


def _inputs_valid[po: MutOrigin, co: ImmOrigin, ko: ImmOrigin](
    mesh: ClothMesh[po, co], colliders: Span[ClothCollider, ko], config: ClothConfig, dt_s: Float32
) -> Bool:
    if config.substeps < 1 or not (dt_s <= CLOTH_MAX_STEP_S):
        return False
    if not (dt_s / Float32(config.substeps) >= CLOTH_MIN_SUBSTEP_S):
        return False
    if not (_bounded(config.gravity) and _bounded(config.wind)):
        return False
    if not (_non_negative(config.drag) and _non_negative(config.damping)):
        return False
    for p in mesh.particles:
        if not (_bounded(p.pos) and _bounded(p.vel) and _non_negative(p.inv_mass)):
            return False
    var n = len(mesh.particles)
    for c in mesh.constraints:
        if Int(c.a) >= n or Int(c.b) >= n or not (_non_negative(c.rest_length) and _non_negative(c.compliance)):
            return False
    for k in colliders:
        if not (_bounded(k.a) and _bounded(k.b) and _non_negative(k.radius)):
            return False
    return True


@always_inline
def _push_out(p: Vec3f, k: ClothCollider) -> Vec3f:
    """Shortest move that takes `p` to the surface of `k`, or zero outside it."""
    var axis = k.b - k.a
    var len_sq = axis.length_sq()
    var t = Float32(0.0)
    if len_sq > Float32(0.0):
        t = min(max((p - k.a).dot(axis) / len_sq, Float32(0.0)), Float32(1.0))
    var d = p - (k.a + axis * t)
    var dist_sq = d.length_sq()
    if dist_sq >= k.radius * k.radius:
        return Vec3f(0.0, 0.0, 0.0)
    var dist = sqrt(dist_sq)
    if dist > Float32(1e-6):
        return d * ((k.radius - dist) / dist)
    # On the axis every direction across it is equally short.
    var side = Vec3f(-axis.y, axis.x, 0.0)
    if side.length_sq() <= Float32(1e-12) * len_sq:
        side = Vec3f(1.0, 0.0, 0.0)
    return side.normalized() * k.radius


@always_inline
def _solve_constraint[po: MutOrigin](particles: Span[ClothParticle, po], c: ClothConstraint, inv_h: Float32):
    ref a = particles.unsafe_get(Int(c.a))
    ref b = particles.unsafe_get(Int(c.b))
    var w = a.inv_mass + b.inv_mass
    var d = b.pos - a.pos
    var dist = d.length()
    if w <= Float32(0.0) or dist <= Float32(1e-9):
        return
    # XPBD leaves `soft / (w + soft)` of the error. Evaluate in Float64 so high compliance at min substep cannot overflow.
    var inv_h64 = Float64(inv_h)
    var soft = Float64(c.compliance) * inv_h64 * inv_h64
    var ratio = Float32(1.0 - sqrt(soft / (Float64(w) + soft)))
    var push = d * ((dist - c.rest_length) / dist * ratio)
    var da = push * (a.inv_mass / w)
    var db = push * (b.inv_mass / w)
    a.pos = a.pos + da
    b.pos = b.pos - db
    a.vel = a.vel + da * inv_h
    b.vel = b.vel - db * inv_h


@always_inline
def _solve_contacts[po: MutOrigin, ko: ImmOrigin](
    particles: Span[ClothParticle, po], colliders: Span[ClothCollider, ko], inv_h: Float32
):
    for ref p in particles:
        if p.inv_mass > Float32(0.0):
            for k in colliders:
                var push = _push_out(p.pos, k)
                p.pos = p.pos + push
                p.vel = p.vel + push * inv_h


def step_cloth_xpbd[po: MutOrigin, co: ImmOrigin, ko: ImmOrigin](
    mesh: ClothMesh[po, co],
    colliders: Span[ClothCollider, ko],
    config: ClothConfig,
    dt_s: Float32,
) -> Bool:
    """
    Advance the cloth by `dt_s`. Returns False and changes nothing if the step is above `CLOTH_MAX_STEP_S` or its
    substeps below `CLOTH_MIN_SUBSTEP_S`, an index is out of range, or a value is NaN, negative where it cannot be,
    or beyond `CLOTH_VALUE_LIMIT`.

    Colliders stay fixed during the step. A free particle ends outside the last collider that touched it, so
    where two overlap it can be left inside the first. Pinned particles ignore colliders.
    """
    if not _inputs_valid(mesh, colliders, config, dt_s):
        return False
    var particles = mesh.particles
    var h = dt_s / Float32(config.substeps)
    var inv_h = Float32(1.0) / h
    var count = len(mesh.constraints)

    # Colliders moved since the last step. Leave them by position only, or the push would become velocity.
    for ref p in particles:
        if p.inv_mass > Float32(0.0):
            for k in colliders:
                p.pos = p.pos + _push_out(p.pos, k)

    for _ in range(config.substeps):
        for ref p in particles:
            if p.inv_mass > Float32(0.0):
                # Implicit in the velocity, so no amount of drag or damping can overshoot.
                var air = config.drag * p.inv_mass
                p.vel = (p.vel + (config.gravity + config.wind * air) * h) / (
                    Float32(1.0) + (config.damping + air) * h
                )
            p.pos = p.pos + p.vel * h

        _solve_contacts(particles, colliders, inv_h)
        for i in range(count):
            _solve_constraint(particles, mesh.constraints.unsafe_get(i), inv_h)
        for i in range(count - 1, -1, -1):
            _solve_constraint(particles, mesh.constraints.unsafe_get(i), inv_h)
        _solve_contacts(particles, colliders, inv_h)

    # A pin moves only in the steps that ask for it with `drive_to`.
    for ref p in particles:
        if p.inv_mass <= Float32(0.0):
            p.vel = Vec3f(0.0, 0.0, 0.0)
    return True
