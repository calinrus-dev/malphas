"""Production physics constraints: Joints (Fixed/Distance/Hinge), Trigger & Collision Events,
Fixed-Timestep Accumulator with Smooth Interpolation, SphereCast, and TriMesh Colliders."""
from std.memory import OpaquePointer

from std.math import sqrt
from std.sys import size_of
from math.vec import Vec3f
from .types import (
    BODY_FLAG_ALIVE,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_SLEEPING,
    BODY_FLAG_TRIGGER,
    INVALID_BODY,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    ContactManifold,
    PhysicsAllocFn,
    PhysicsFreeFn,
    RaycastHit,
    body_handle_index,
    body_handle_make,
)
from .world import PhysicsWorld, physics_is_alive, physics_wake_body
from .solver import _aabb_overlap, _plane_contact, physics_step
from .geometry import ray_vs_rounded_box, ray_vs_sphere, ray_vs_vertical_capsule

comptime JOINT_FIXED: UInt32 = 0
comptime JOINT_DISTANCE: UInt32 = 1
comptime JOINT_HINGE: UInt32 = 2

comptime PHYS_EVENT_COLLISION: UInt32 = 1
comptime PHYS_EVENT_TRIGGER: UInt32 = 2


@fieldwise_init
struct PhysicsJoint(Copyable, Movable, TrivialRegisterPassable):
    """72-byte freestanding joint constraint (Fixed, Distance, or Revolute/Hinge with 3D axis)."""
    var kind: UInt32
    var flags: UInt32
    var body_a: UInt64
    var body_b: UInt64
    var anchor_ax: Float32
    var anchor_ay: Float32
    var anchor_az: Float32
    var anchor_bx: Float32
    var anchor_by: Float32
    var anchor_bz: Float32
    var rest_length: Float32
    var stiffness: Float32
    var damping: Float32
    var axis_x: Float32
    var axis_y: Float32
    var axis_z: Float32


@fieldwise_init
struct PhysicsEvent(Copyable, Movable, TrivialRegisterPassable):
    """64-byte (1 cache line) collision or trigger event record ready for ECS consumption."""
    var kind: UInt32
    var pad0: UInt32
    var entity_a: UInt64
    var entity_b: UInt64
    var point_x: Float32
    var point_y: Float32
    var point_z: Float32
    var normal_x: Float32
    var normal_y: Float32
    var normal_z: Float32
    var impulse: Float32
    var penetration: Float32
    var body_a_idx: UInt32
    var body_b_idx: UInt32


@fieldwise_init
struct TriMeshTriangle(Copyable, Movable, TrivialRegisterPassable):
    """36-byte static triangle collider (v0, v1, v2)."""
    var v0: Vec3f
    var v1: Vec3f
    var v2: Vec3f


struct PhysicsJointBank(Copyable, Movable):
    """PAL-backed freestanding pool of joints + collision/trigger events (0 heap allocs/step)."""
    var joints_ptr: Int
    var joints_bytes: UInt64
    var joint_cap: Int
    var joint_count: Int
    var events_ptr: Int
    var events_bytes: UInt64
    var event_cap: Int
    var event_count: Int

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0)

    def __init__(
        out self,
        joints_ptr: Int,
        joints_bytes: UInt64,
        joint_cap: Int,
        joint_count: Int,
        events_ptr: Int,
        events_bytes: UInt64,
        event_cap: Int,
        event_count: Int,
    ):
        self.joints_ptr = joints_ptr
        self.joints_bytes = joints_bytes
        self.joint_cap = joint_cap
        self.joint_count = joint_count
        self.events_ptr = events_ptr
        self.events_bytes = events_bytes
        self.event_cap = event_cap
        self.event_count = event_count

    @always_inline
    def joints(self) -> Pointer[PhysicsJoint, MutUntrackedOrigin]:
        return Pointer[PhysicsJoint, MutUntrackedOrigin](unsafe_from_address=self.joints_ptr)

    @always_inline
    def events(self) -> Pointer[PhysicsEvent, MutUntrackedOrigin]:
        return Pointer[PhysicsEvent, MutUntrackedOrigin](unsafe_from_address=self.events_ptr)


struct PhysicsFixedStepper(Copyable, Movable):
    """Deterministic fixed-timestep physics accumulator with smooth visual interpolation."""
    var fixed_dt: Float32
    var accumulator: Float32
    var alpha: Float32
    var max_substeps: Int
    var prev_ptr: Int
    var prev_bytes: UInt64
    var capacity: Int

    @staticmethod
    def empty() -> Self:
        return Self(Float32(1.0 / 60.0), 0.0, 1.0, 4, 0, 0, 0)

    def __init__(
        out self,
        fixed_dt: Float32,
        accumulator: Float32,
        alpha: Float32,
        max_substeps: Int,
        prev_ptr: Int,
        prev_bytes: UInt64,
        capacity: Int,
    ):
        self.fixed_dt = fixed_dt
        self.accumulator = accumulator
        self.alpha = alpha
        self.max_substeps = max_substeps
        self.prev_ptr = prev_ptr
        self.prev_bytes = prev_bytes
        self.capacity = capacity


def physics_set_trigger(mut world: PhysicsWorld, handle: UInt64, is_trigger: Bool) -> Bool:
    """Marks or clears BODY_FLAG_TRIGGER on a live body (trigger volumes emit events without solid bounce)."""
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    var fl = world.u32_col(world.off_flags)
    if is_trigger:
        fl[unsafe_offset=idx] |= BODY_FLAG_TRIGGER
    else:
        fl[unsafe_offset=idx] &= ~BODY_FLAG_TRIGGER
    return True


def physics_joint_bank_init(
    mut bank: PhysicsJointBank,
    alloc_fn: PhysicsAllocFn,
    joint_cap: Int = 256,
    event_cap: Int = 512,
) -> Int32:
    var jc = max(joint_cap, 16)
    var ec = max(event_cap, 16)
    var jb = UInt64(((jc * size_of[PhysicsJoint]()) + 4095) & ~4095)
    var eb = UInt64(((ec * size_of[PhysicsEvent]()) + 4095) & ~4095)
    var jm = alloc_fn(jb, 64)
    if not jm:
        return -1
    var em = alloc_fn(eb, 64)
    if not em:
        return -2
    bank = PhysicsJointBank(Int(jm.value()), jb, jc, 0, Int(em.value()), eb, ec, 0)
    return 0


def physics_joint_bank_destroy(mut bank: PhysicsJointBank, free_fn: PhysicsFreeFn):
    if bank.joints_ptr != 0 and bank.joints_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=bank.joints_ptr), bank.joints_bytes)
    if bank.events_ptr != 0 and bank.events_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=bank.events_ptr), bank.events_bytes)
    bank = PhysicsJointBank.empty()


def physics_joint_add(
    mut bank: PhysicsJointBank,
    kind: UInt32,
    body_a: UInt64,
    body_b: UInt64,
    anchor_a: Vec3f,
    anchor_b: Vec3f,
    rest_length: Float32 = 0.0,
    stiffness: Float32 = 0.85,
    damping: Float32 = 0.25,
    axis: Vec3f = Vec3f(0.0, 0.0, 1.0),
) -> Int32:
    """Adds a Fixed, Distance, or Hinge joint constraint; returns joint index or -1 if full.

    For `JOINT_HINGE`, `axis` defines the unit rotation axis (defaulting to +Z if zero-length).
    """
    if bank.joints_ptr == 0 or bank.joint_count >= bank.joint_cap:
        return -1
    var u = axis.normalized() if axis.length_sq() > Float32(1e-12) else Vec3f(0.0, 0.0, 1.0)
    var idx = bank.joint_count
    bank.joints()[unsafe_offset=idx] = PhysicsJoint(
        kind, 1, body_a, body_b,
        anchor_a.x, anchor_a.y, anchor_a.z,
        anchor_b.x, anchor_b.y, anchor_b.z,
        max(rest_length, Float32(0.0)),
        min(max(stiffness, Float32(0.01)), Float32(1.0)),
        min(max(damping, Float32(0.0)), Float32(1.0)),
        u.x, u.y, u.z,
    )
    bank.joint_count += 1
    return Int32(idx)


def physics_solve_joints(mut world: PhysicsWorld, bank: PhysicsJointBank, dt: Float32, iterations: Int = 4):
    """Gauss-Seidel positional & velocity solver for Fixed, Distance, and Hinge joints."""
    if world.storage_ptr == 0 or bank.joints_ptr == 0 or bank.joint_count == 0 or dt <= 0.0:
        return
    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
    var vx = world.f32_col(world.off_vx)
    var vy = world.f32_col(world.off_vy)
    var vz = world.f32_col(world.off_vz)
    var inv_m = world.f32_col(world.off_inv_mass)
    var inv_dt = Float32(1.0) / max(dt, Float32(1e-4))
    var js = bank.joints()

    for _ in range(max(iterations, 1)):
        for ji in range(bank.joint_count):
            var j = js[unsafe_offset=ji]
            if j.flags == 0:
                continue
            if not physics_is_alive(world, j.body_a) or not physics_is_alive(world, j.body_b):
                continue
            var a = body_handle_index(j.body_a)
            var b = body_handle_index(j.body_b)
            var wa = inv_m[unsafe_offset=a]
            var wb = inv_m[unsafe_offset=b]
            var wsum = wa + wb
            if wsum <= Float32(1e-8):
                continue
            var fa = wa / wsum
            var fb = wb / wsum

            if j.kind == JOINT_HINGE:
                # Revolute hinge around explicit unit axis `u` passing through pivot P = pos_a + anchor_a.
                # Constrains axial offset along `u` and radial distance in the plane perpendicular to `u`,
                # while keeping tangential motion around `u` completely free.
                var raw_u = Vec3f(j.axis_x, j.axis_y, j.axis_z)
                var u = raw_u.normalized() if raw_u.length_sq() > Float32(1e-12) else Vec3f(0.0, 0.0, 1.0)
                var pivot = Vec3f(
                    px[unsafe_offset=a] + j.anchor_ax,
                    py[unsafe_offset=a] + j.anchor_ay,
                    pz[unsafe_offset=a] + j.anchor_az,
                )
                var rel = Vec3f(
                    px[unsafe_offset=b] - pivot.x,
                    py[unsafe_offset=b] - pivot.y,
                    pz[unsafe_offset=b] - pivot.z,
                )
                var r0 = Vec3f(-j.anchor_bx, -j.anchor_by, -j.anchor_bz)
                var h_rest = r0.dot(u)
                var r0_perp = r0 - u * h_rest
                var r_rest = sqrt(r0_perp.length_sq())
                if r_rest <= Float32(1e-6) and j.rest_length > Float32(0.0):
                    r_rest = j.rest_length

                var h = rel.dot(u)
                var ax_err = h - h_rest
                var r_perp = rel - u * h
                var r_len = sqrt(r_perp.length_sq())
                var r_dir = Vec3f(0.0, 0.0, 0.0)
                var corr = u * (ax_err * j.stiffness)
                if r_len > Float32(1e-6):
                    r_dir = r_perp * (Float32(1.0) / r_len)
                    corr = corr + r_dir * ((r_len - r_rest) * j.stiffness)
                else:
                    corr = corr + r_perp * j.stiffness

                px[unsafe_offset=a] += corr.x * fa; py[unsafe_offset=a] += corr.y * fa; pz[unsafe_offset=a] += corr.z * fa
                px[unsafe_offset=b] -= corr.x * fb; py[unsafe_offset=b] -= corr.y * fb; pz[unsafe_offset=b] -= corr.z * fb

                var va = Vec3f(vx[unsafe_offset=a], vy[unsafe_offset=a], vz[unsafe_offset=a]) + corr * (fa * inv_dt)
                var vb = Vec3f(vx[unsafe_offset=b], vy[unsafe_offset=b], vz[unsafe_offset=b]) - corr * (fb * inv_dt)
                # Damp only constrained relative velocity (axial + radial), preserving tangential rotation
                var v_rel = vb - va
                var dv = u * (v_rel.dot(u) * j.damping) + r_dir * (v_rel.dot(r_dir) * j.damping)
                va = va + dv * fa
                vb = vb - dv * fb
                vx[unsafe_offset=a] = va.x; vy[unsafe_offset=a] = va.y; vz[unsafe_offset=a] = va.z
                vx[unsafe_offset=b] = vb.x; vy[unsafe_offset=b] = vb.y; vz[unsafe_offset=b] = vb.z
                physics_wake_body(world, j.body_a)
                physics_wake_body(world, j.body_b)
                continue

            var ax = px[unsafe_offset=a] + j.anchor_ax
            var ay = py[unsafe_offset=a] + j.anchor_ay
            var az = pz[unsafe_offset=a] + j.anchor_az
            var bx = px[unsafe_offset=b] + j.anchor_bx
            var by = py[unsafe_offset=b] + j.anchor_by
            var bz = pz[unsafe_offset=b] + j.anchor_bz
            var dx = bx - ax; var dy = by - ay; var dz = bz - az

            var corr_x: Float32 = 0.0; var corr_y: Float32 = 0.0; var corr_z: Float32 = 0.0
            if j.kind == JOINT_FIXED:
                corr_x = dx * j.stiffness
                corr_y = dy * j.stiffness
                corr_z = dz * j.stiffness
            else:
                var dist = sqrt(dx * dx + dy * dy + dz * dz)
                if dist > Float32(1e-6):
                    var err = (dist - j.rest_length) * j.stiffness
                    var inv_d = err / dist
                    corr_x = dx * inv_d; corr_y = dy * inv_d; corr_z = dz * inv_d

            px[unsafe_offset=a] += corr_x * fa; py[unsafe_offset=a] += corr_y * fa; pz[unsafe_offset=a] += corr_z * fa
            px[unsafe_offset=b] -= corr_x * fb; py[unsafe_offset=b] -= corr_y * fb; pz[unsafe_offset=b] -= corr_z * fb
            var vdamp = Float32(1.0) - j.damping * Float32(0.15)
            vx[unsafe_offset=a] = (vx[unsafe_offset=a] + corr_x * fa * inv_dt) * vdamp
            vy[unsafe_offset=a] = (vy[unsafe_offset=a] + corr_y * fa * inv_dt) * vdamp
            vz[unsafe_offset=a] = (vz[unsafe_offset=a] + corr_z * fa * inv_dt) * vdamp
            vx[unsafe_offset=b] = (vx[unsafe_offset=b] - corr_x * fb * inv_dt) * vdamp
            vy[unsafe_offset=b] = (vy[unsafe_offset=b] - corr_y * fb * inv_dt) * vdamp
            vz[unsafe_offset=b] = (vz[unsafe_offset=b] - corr_z * fb * inv_dt) * vdamp
            physics_wake_body(world, j.body_a)
            physics_wake_body(world, j.body_b)


def physics_collect_events(world: PhysicsWorld, mut bank: PhysicsJointBank) -> Int:
    """Collects solid collision manifolds and one event per overlapping trigger pair."""
    bank.event_count = 0
    return _append_events(world, bank)


def _append_events(world: PhysicsWorld, mut bank: PhysicsJointBank) -> Int:
    if world.storage_ptr == 0 or bank.events_ptr == 0 or bank.event_count >= bank.event_cap:
        return bank.event_count
    var fl = world.u32_col(world.off_flags)
    var ent = world.u64_col(world.off_entity)
    var out = bank.events()
    var contacts = Pointer[ContactManifold, ImmAnyOrigin](unsafe_from_address=world.storage_ptr + world.off_contacts)
    var nc = min(Int(world.stats.contact_count), world.contact_cap)
    for i in range(nc):
        if bank.event_count >= bank.event_cap:
            break
        var c = contacts[unsafe_offset=i]
        var a = Int(c.body_a); var b = Int(c.body_b)
        if ((fl[unsafe_offset=a] | fl[unsafe_offset=b]) & BODY_FLAG_TRIGGER) != 0:
            continue
        out[unsafe_offset=bank.event_count] = PhysicsEvent(
            PHYS_EVENT_COLLISION, 0,
            ent[unsafe_offset=a], ent[unsafe_offset=b],
            c.px, c.py, c.pz, c.nx, c.ny, c.nz, c.normal_impulse, c.penetration,
            UInt32(a), UInt32(b),
        )
        bank.event_count += 1

    # Triggers never enter the solver. For two triggers only the lower index emits.
    var shape = world.u32_col(world.off_shape)
    var px = world.f32_col(world.off_px); var py = world.f32_col(world.off_py); var pz = world.f32_col(world.off_pz)
    var hw = world.high_water
    for t in range(hw):
        if (fl[unsafe_offset=t] & (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER)) != (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER):
            continue
        for o in range(hw):
            if bank.event_count >= bank.event_cap:
                return bank.event_count
            var other = fl[unsafe_offset=o]
            if (other & BODY_FLAG_ALIVE) == 0 or (o <= t and (other & BODY_FLAG_TRIGGER) != 0):
                continue
            if shape[unsafe_offset=t] == SHAPE_PLANE:
                if shape[unsafe_offset=o] == SHAPE_PLANE or _plane_contact(world, o, t)[0] <= 0:
                    continue
            elif shape[unsafe_offset=o] == SHAPE_PLANE:
                if _plane_contact(world, t, o)[0] <= 0:
                    continue
            elif not _aabb_overlap(world, t, o):
                continue
            out[unsafe_offset=bank.event_count] = PhysicsEvent(
                PHYS_EVENT_TRIGGER, 0, ent[unsafe_offset=t], ent[unsafe_offset=o],
                px[unsafe_offset=o], py[unsafe_offset=o], pz[unsafe_offset=o],
                0.0, 1.0, 0.0, 0.0, 0.0, UInt32(t), UInt32(o),
            )
            bank.event_count += 1
    return bank.event_count


def physics_stepper_init(
    mut stepper: PhysicsFixedStepper,
    alloc_fn: PhysicsAllocFn,
    capacity: Int,
    fixed_dt: Float32 = Float32(1.0 / 60.0),
    max_substeps: Int = 4,
) -> Int32:
    var cap = max(capacity, 16)
    var nbytes = UInt64(((cap * 12) + 4095) & ~4095)
    var mem = alloc_fn(nbytes, 64)
    if not mem:
        return -1
    stepper = PhysicsFixedStepper(max(fixed_dt, Float32(1e-4)), 0.0, 1.0, max(max_substeps, 1), Int(mem.value()), nbytes, cap)
    return 0


def physics_stepper_destroy(mut stepper: PhysicsFixedStepper, free_fn: PhysicsFreeFn):
    if stepper.prev_ptr != 0 and stepper.prev_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=stepper.prev_ptr), stepper.prev_bytes)
    stepper = PhysicsFixedStepper.empty()


def physics_step_fixed(
    mut world: PhysicsWorld,
    mut stepper: PhysicsFixedStepper,
    mut bank: PhysicsJointBank,
    frame_dt: Float32,
) -> Int:
    """Run fixed substeps and update interpolation alpha.

    Direct collection replaces prior events. Each fixed update also starts
    with an empty event bank, even when no substep runs.
    Keep the first event_cap events in substep order and discard later events.
    """
    bank.event_count = 0
    if world.storage_ptr == 0 or stepper.prev_ptr == 0:
        return 0
    stepper.accumulator += min(max(frame_dt, Float32(0.0)), Float32(0.1))
    var substeps = 0
    var lim = min(world.high_water, stepper.capacity)
    var prev = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=stepper.prev_ptr)
    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)

    while stepper.accumulator >= stepper.fixed_dt and substeps < stepper.max_substeps:
        for i in range(lim):
            prev[unsafe_offset=i * 3 + 0] = px[unsafe_offset=i]
            prev[unsafe_offset=i * 3 + 1] = py[unsafe_offset=i]
            prev[unsafe_offset=i * 3 + 2] = pz[unsafe_offset=i]
        physics_step(world, stepper.fixed_dt)
        physics_solve_joints(world, bank, stepper.fixed_dt, 4)
        _ = _append_events(world, bank)
        stepper.accumulator -= stepper.fixed_dt
        substeps += 1
    if stepper.accumulator > stepper.fixed_dt * Float32(stepper.max_substeps):
        stepper.accumulator = 0.0
    stepper.alpha = min(max(stepper.accumulator / stepper.fixed_dt, Float32(0.0)), Float32(1.0))
    return substeps


def physics_stepper_interp_pos(world: PhysicsWorld, stepper: PhysicsFixedStepper, body_idx: Int) -> Vec3f:
    """Returns smoothly interpolated visual position lerp(prev_pos, curr_pos, alpha) for render sync."""
    if world.storage_ptr == 0 or body_idx < 0 or body_idx >= world.high_water:
        return Vec3f(0.0, 0.0, 0.0)
    var cx = world.f32_col(world.off_px)[unsafe_offset=body_idx]
    var cy = world.f32_col(world.off_py)[unsafe_offset=body_idx]
    var cz = world.f32_col(world.off_pz)[unsafe_offset=body_idx]
    if stepper.prev_ptr == 0 or body_idx >= stepper.capacity:
        return Vec3f(cx, cy, cz)
    var prev = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=stepper.prev_ptr)
    var a = stepper.alpha
    var om = Float32(1.0) - a
    return Vec3f(
        prev[unsafe_offset=body_idx * 3 + 0] * om + cx * a,
        prev[unsafe_offset=body_idx * 3 + 1] * om + cy * a,
        prev[unsafe_offset=body_idx * 3 + 2] * om + cz * a,
    )


def physics_spherecast(
    world: PhysicsWorld,
    origin: Vec3f,
    direction: Vec3f,
    radius: Float32,
    max_dist: Float32,
) -> RaycastHit:
    """Swept sphere-cast against all alive bodies (expanded Minkowski sum ray-vs-AABB/Sphere)."""
    var best = RaycastHit.miss()
    if world.storage_ptr == 0 or max_dist <= 0.0:
        return best
    var d = direction.normalized()
    var r = max(radius, Float32(0.0))
    var best_t = max_dist
    var fl = world.u32_col(world.off_flags)
    var shp = world.u32_col(world.off_shape)
    var gen = world.u32_col(world.off_gen)
    var ent = world.u64_col(world.off_entity)
    var px = world.f32_col(world.off_px); var py = world.f32_col(world.off_py); var pz = world.f32_col(world.off_pz)
    var hx = world.f32_col(world.off_hx); var hy = world.f32_col(world.off_hy); var hz = world.f32_col(world.off_hz)

    for i in range(world.high_water):
        if (fl[unsafe_offset=i] & BODY_FLAG_ALIVE) == 0:
            continue
        var sk = shp[unsafe_offset=i]
        var bp = Vec3f(px[unsafe_offset=i], py[unsafe_offset=i], pz[unsafe_offset=i])
        var t_hit = Float32(0.0)
        var n_hit = Vec3f(0.0, 1.0, 0.0)
        var ok = False
        if sk == SHAPE_PLANE:
            var pn = Vec3f(hx[unsafe_offset=i], hy[unsafe_offset=i], hz[unsafe_offset=i]).normalized()
            var denom = d.dot(pn)
            if abs(denom) > Float32(1e-6):
                var d0 = (origin - bp).dot(pn) - r
                if d0 >= Float32(-1e-4) and denom < Float32(0.0):
                    var t = max(Float32(0.0), -d0 / denom)
                    if t < best_t:
                        t_hit = t; n_hit = pn; ok = True
        elif sk == SHAPE_SPHERE:
            ok = ray_vs_sphere(origin, d, best_t, bp, hx[unsafe_offset=i] + r, False, t_hit, n_hit)
        elif sk == SHAPE_CAPSULE:
            ok = ray_vs_vertical_capsule(origin, d, best_t, bp, hx[unsafe_offset=i] + r, hy[unsafe_offset=i], False, t_hit, n_hit)
        elif sk == SHAPE_BOX:
            ok = ray_vs_rounded_box(origin, d, best_t, bp, hx[unsafe_offset=i], hy[unsafe_offset=i], hz[unsafe_offset=i], r, False, t_hit, n_hit)
        if ok and t_hit >= Float32(0.0) and t_hit < best_t:
            best_t = t_hit
            var hp = Vec3f(origin.x + d.x * t_hit, origin.y + d.y * t_hit, origin.z + d.z * t_hit)
            best = RaycastHit(body_handle_make(UInt32(i), gen[unsafe_offset=i]), ent[unsafe_offset=i], hp, n_hit, t_hit, 1)
    return best


@always_inline
def _vsub(a: Vec3f, b: Vec3f) -> Vec3f:
    return Vec3f(a.x - b.x, a.y - b.y, a.z - b.z)


@always_inline
def _vcross(a: Vec3f, b: Vec3f) -> Vec3f:
    return Vec3f(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)


def physics_trimesh_raycast(
    tris: Pointer[TriMeshTriangle, ImmAnyOrigin],
    tri_count: Int,
    origin: Vec3f,
    direction: Vec3f,
    max_dist: Float32,
) -> RaycastHit:
    """Watertight Möller-Trumbore ray-vs-TriMesh intersection for static level geometry."""
    var best = RaycastHit.miss()
    if tri_count <= 0 or max_dist <= 0.0:
        return best
    var d = direction.normalized()
    var best_t = max_dist
    for i in range(tri_count):
        var tri = tris[unsafe_offset=i]
        var e1 = _vsub(tri.v1, tri.v0)
        var e2 = _vsub(tri.v2, tri.v0)
        var h = _vcross(d, e2)
        var a = e1.dot(h)
        if abs(a) < Float32(1e-7):
            continue
        var f = Float32(1.0) / a
        var s = _vsub(origin, tri.v0)
        var u = f * s.dot(h)
        if u < 0.0 or u > 1.0:
            continue
        var q = _vcross(s, e1)
        var v = f * d.dot(q)
        if v < 0.0 or u + v > 1.0:
            continue
        var t = f * e2.dot(q)
        if t > Float32(1e-5) and t < best_t:
            best_t = t
            var n = _vcross(e1, e2).normalized()
            if n.dot(d) > 0.0:
                n = Vec3f(-n.x, -n.y, -n.z)
            best = RaycastHit(UInt64(i), UInt64(i), Vec3f(origin.x + d.x * t, origin.y + d.y * t, origin.z + d.z * t), n, t, 1)
    return best


def _closest_point_on_tri(p: Vec3f, a: Vec3f, b: Vec3f, c: Vec3f) -> Vec3f:
    var ab = _vsub(b, a); var ac = _vsub(c, a); var ap = _vsub(p, a)
    var d1 = ab.dot(ap); var d2 = ac.dot(ap)
    if d1 <= 0.0 and d2 <= 0.0:
        return a
    var bp = _vsub(p, b)
    var d3 = ab.dot(bp); var d4 = ac.dot(bp)
    if d3 >= 0.0 and d4 <= d3:
        return b
    var vc = d1 * d4 - d3 * d2
    if vc <= 0.0 and d1 >= 0.0 and d3 <= 0.0:
        var v = d1 / max(d1 - d3, Float32(1e-7))
        return Vec3f(a.x + ab.x * v, a.y + ab.y * v, a.z + ab.z * v)
    var cp = _vsub(p, c)
    var d5 = ab.dot(cp); var d6 = ac.dot(cp)
    if d6 >= 0.0 and d5 <= d6:
        return c
    var vb = d5 * d2 - d1 * d6
    if vb <= 0.0 and d2 >= 0.0 and d6 <= 0.0:
        var w = d2 / max(d2 - d6, Float32(1e-7))
        return Vec3f(a.x + ac.x * w, a.y + ac.y * w, a.z + ac.z * w)
    var va = d3 * d6 - d5 * d4
    if va <= 0.0 and (d4 - d3) >= 0.0 and (d5 - d6) >= 0.0:
        var w = (d4 - d3) / max((d4 - d3) + (d5 - d6), Float32(1e-7))
        var bc = _vsub(c, b)
        return Vec3f(b.x + bc.x * w, b.y + bc.y * w, b.z + bc.z * w)
    var denom = Float32(1.0) / max(va + vb + vc, Float32(1e-7))
    var v = vb * denom; var w = vc * denom
    return Vec3f(a.x + ab.x * v + ac.x * w, a.y + ab.y * v + ac.y * w, a.z + ab.z * v + ac.z * w)


def physics_trimesh_resolve_sphere(
    tris: Pointer[TriMeshTriangle, ImmAnyOrigin],
    tri_count: Int,
    mut center: Vec3f,
    radius: Float32,
) -> Int:
    """Pushes a sphere out of penetrating static TriMesh triangles; returns contact count."""
    var hits = 0
    var r2 = radius * radius
    for i in range(tri_count):
        var tri = tris[unsafe_offset=i]
        var cp = _closest_point_on_tri(center, tri.v0, tri.v1, tri.v2)
        var diff = _vsub(center, cp)
        var d2 = diff.dot(diff)
        if d2 < r2 and d2 > Float32(1e-12):
            var dist = sqrt(d2)
            var pen = radius - dist
            var inv = pen / dist
            center = Vec3f(center.x + diff.x * inv, center.y + diff.y * inv, center.z + diff.z * inv)
            hits += 1
    return hits


def verify_constraint_layouts():
    comptime assert size_of[PhysicsJoint]() == 72, "PhysicsJoint must be 72 bytes"
    comptime assert size_of[PhysicsEvent]() == 64, "PhysicsEvent must be 64 bytes"
    comptime assert size_of[TriMeshTriangle]() == 36, "TriMeshTriangle must be 36 bytes"
