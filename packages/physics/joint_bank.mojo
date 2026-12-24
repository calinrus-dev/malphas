"""Joint bank: joints between two bodies, their slots, and what they mean for pairs and sleep."""

from std.memory import OpaquePointer
from std.sys import size_of
from math.vec import TILE_WIDTH, Vec3f
from math.xform import Quat
from .bounds import is_moving
from .inertia import SymMat3f
from .types import (
    BODY_COORD_LIMIT, BODY_FLAG_DYNAMIC, BODY_FLAG_JOINED, BODY_FLAG_SLEEPING, INVALID_BODY,
    PhysicsAllocFn, PhysicsEvent, PhysicsFreeFn, _f32_finite, _vec3_within, body_handle_index,
)
from .world import PhysicsWorld, _wake_index, physics_is_alive, physics_wake_body

comptime JOINT_FIXED: UInt32 = 0
comptime JOINT_DISTANCE: UInt32 = 1
comptime JOINT_HINGE: UInt32 = 2
# A shorter gap has no direction: a distance joint pushes along +Y, and one this short is a ball joint.
comptime MIN_LENGTH: Float32 = 1e-6
comptime _JOINT_FREE: UInt32 = 0xFFFFFFFF  # Kind of a joint that lost a body, whose slot can be reused


@fieldwise_init
struct PhysicsJoint(Copyable, Movable, TrivialRegisterPassable):
    """72-byte freestanding joint constraint (Fixed, Distance, or Revolute/Hinge with 3D axis).

    Anchors are in the frame of their body and `axis` in the frame of body A. `flags` is 1 for an
    enabled joint; 0 disables it without losing its slot.
    """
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
struct JointState(TrivialRegisterPassable):
    """Warm start and per-step geometry of one joint, stored after the joints of the bank."""

    # Kept between steps
    var reference: Quat   # Orientation of B in the frame of A when the joint was first solved
    var force: Vec3f      # Impulse of the last substep on B at its anchor; x alone for a distance
    var torque: Vec3f
    var captured: Bool    # `reference` is valid
    var enabled: Bool     # The joint held its bodies in the last step

    # Set once per step
    var active: Bool
    var a: Int32
    var b: Int32
    var arm_a0: Vec3f     # World anchors from the body centers, and the gap between them
    var arm_b0: Vec3f
    var gap0: Vec3f
    var axis_a0: Vec3f    # World hinge axis as seen by each body
    var axis_b0: Vec3f
    var rate: Float32     # Spring terms; a rigid joint has no impulse_scale
    var mass_scale: Float32
    var impulse_scale: Float32

    # Refreshed when the bodies move
    var arm_a: Vec3f
    var arm_b: Vec3f
    var gap: Vec3f
    var turn: Vec3f       # Angular error as a rotation vector
    var bias: Vec3f       # Spring stretch times `rate` at the start of the substep
    var bias_turn: Vec3f
    var bend: Vec3f       # What the curvature of the anchor paths adds to slip and spin in a substep
    var bend_turn: Vec3f
    var block: JointBlock

    @staticmethod
    def fresh() -> Self:
        var z = Vec3f(0.0, 0.0, 0.0)
        return Self(
            Quat.identity(), z, z, False, False, False, -1, -1, z, z, z, z, z, 0.0, 0.0, 0.0,
            z, z, z, z, z, z, z, z, JointBlock.empty(),
        )


@fieldwise_init
struct JointBlock(TrivialRegisterPassable):
    """Inverse effective mass of the point rows and the angular rows of one joint, coupled.

    With `W` the relative spin per unit force and `P` the inverse angular mass restricted to the
    locked axes, the system [K W^T; W P^-1] splits into P and the Schur complement K - W^T P W.
    A distance joint keeps only the scalar `line` along `normal`.
    """
    var spin_x: Vec3f  # Columns of W
    var spin_y: Vec3f
    var spin_z: Vec3f
    var angular: SymMat3f
    var point: SymMat3f
    var normal: Vec3f
    var line: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        var z = Vec3f(0.0, 0.0, 0.0)
        var m = SymMat3f(0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
        return Self(z, z, z, m, m, z, 0.0)

    @always_inline
    def solve(self, slip: Vec3f, spin: Vec3f) -> Tuple[Vec3f, Vec3f]:
        """Impulses (force, torque) on B that cancel a relative anchor velocity and spin."""
        var p = self.angular.mul(spin)
        var f = self.point.mul(Vec3f(self.spin_x.dot(p), self.spin_y.dot(p), self.spin_z.dot(p)) - slip)
        var follow = self.spin_x * f.x + self.spin_y * f.y + self.spin_z * f.z
        return f, -(p + self.angular.mul(follow))


struct PhysicsJointBank(Copyable, Movable):
    """PAL-backed freestanding pool of joints + collision/trigger events (0 heap allocs/step)."""
    var joints_ptr: Int
    var joints_bytes: UInt64
    var joint_cap: Int
    var joint_count: Int   # Slots in use, free ones before the last joint included
    var events_ptr: Int
    var events_bytes: UInt64
    var event_cap: Int
    var event_count: Int
    var last_h: Float32    # Substep length the stored impulses belong to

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
        self.last_h = 0.0

    @always_inline
    def joints(self) -> Pointer[PhysicsJoint, MutUntrackedOrigin]:
        return Pointer[PhysicsJoint, MutUntrackedOrigin](unsafe_from_address=self.joints_ptr)

    @always_inline
    def states(self) -> Pointer[JointState, MutUntrackedOrigin]:
        return Pointer[JointState, MutUntrackedOrigin](
            unsafe_from_address=self.joints_ptr + _state_offset(self.joint_cap)
        )

    @always_inline
    def events(self) -> Pointer[PhysicsEvent, MutUntrackedOrigin]:
        return Pointer[PhysicsEvent, MutUntrackedOrigin](unsafe_from_address=self.events_ptr)


@always_inline
def _state_offset(joint_cap: Int) -> Int:
    return (joint_cap * size_of[PhysicsJoint]() + 63) & ~63


def physics_joint_bank_init(
    mut bank: PhysicsJointBank,
    alloc_fn: PhysicsAllocFn,
    joint_cap: Int = 256,
    event_cap: Int = 512,
) -> Int32:
    var jc = max(joint_cap, 16)
    var ec = max(event_cap, 16)
    var jb = UInt64((_state_offset(jc) + jc * size_of[JointState]() + 4095) & ~4095)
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
    """Adds a Fixed, Distance, or Hinge joint; returns its index, or -1 if full or invalid.

    `JOINT_FIXED` and `JOINT_HINGE` keep the relative orientation the bodies have when the joint
    is first solved. `axis` is the hinge axis in the frame of body A (+Z if zero-length). A
    distance joint with `rest_length` 0 is a ball joint. Anchors, axis and rest length stay within
    BODY_COORD_LIMIT. The index of a joint that lost a body is reused.
    """
    if (
        bank.joints_ptr == 0
        or kind > JOINT_HINGE
        or body_a == body_b
        or not (_vec3_within(anchor_a, BODY_COORD_LIMIT) and _vec3_within(anchor_b, BODY_COORD_LIMIT))
        or not (_vec3_within(axis, BODY_COORD_LIMIT) and abs(rest_length) <= BODY_COORD_LIMIT)
        or not (_f32_finite(stiffness) and _f32_finite(damping))
    ):
        return -1
    var js = bank.joints()
    var idx = 0
    while idx < bank.joint_count and js[unsafe_offset=idx].kind != _JOINT_FREE:
        idx += 1
    if idx == bank.joint_count:
        if idx >= bank.joint_cap:
            return -1
        bank.joint_count += 1
    var u = axis.normalized() if axis.length_sq() > Float32(1e-12) else Vec3f(0.0, 0.0, 1.0)
    js[unsafe_offset=idx] = PhysicsJoint(
        kind, 1, body_a, body_b,
        anchor_a.x, anchor_a.y, anchor_a.z,
        anchor_b.x, anchor_b.y, anchor_b.z,
        rest_length if rest_length > MIN_LENGTH else Float32(0.0),
        min(max(stiffness, Float32(0.01)), Float32(1.0)),
        min(max(damping, Float32(0.0)), Float32(1.0)),
        u.x, u.y, u.z,
    )
    bank.states()[unsafe_offset=idx] = JointState.fresh()
    return Int32(idx)


def joint_bodies(world: PhysicsWorld, bank: PhysicsJointBank, k: Int) -> Tuple[Int, Int, Bool]:
    """Body indices of joint `k`, and whether it is enabled, alive and moves at least one body."""
    var j = bank.joints()[unsafe_offset=k]
    if j.flags == 0 or not physics_is_alive(world, j.body_a) or not physics_is_alive(world, j.body_b):
        return -1, -1, False
    var a = body_handle_index(j.body_a)
    var b = body_handle_index(j.body_b)
    var flags = world.u32_col(world.off_flags)
    return a, b, ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_DYNAMIC) != 0


def _drop_joint(mut bank: PhysicsJointBank, k: Int):
    var js = bank.joints()
    js[unsafe_offset=k].kind = _JOINT_FREE
    js[unsafe_offset=k].flags = 0
    js[unsafe_offset=k].body_a = INVALID_BODY
    js[unsafe_offset=k].body_b = INVALID_BODY


def _trim_joints(mut bank: PhysicsJointBank):
    while bank.joint_count > 0 and bank.joints()[unsafe_offset=bank.joint_count - 1].kind == _JOINT_FREE:
        bank.joint_count -= 1


def drop_joined_pairs(world: PhysicsWorld, bank: PhysicsJointBank, count: Int) -> Int:
    """Removes the pairs held by an enabled joint from the first `count` sorted entries of
    `arrays.pairs`: joined bodies overlap at their joint and do not collide. Returns the new count."""
    var keys = world.u64_col(world.arrays.pairs)
    comptime JOINED = UInt64(1) << 31  # Above every body index, so marked entries stay in order
    var joined = False
    for k in range(bank.joint_count):
        var a, b, moves = joint_bodies(world, bank, k)
        if not moves:
            continue
        for order in range(2):
            var key = (UInt64(a) << 32) | UInt64(b) if order == 0 else (UInt64(b) << 32) | UInt64(a)
            var lo = 0
            var hi = count
            while lo < hi:
                var mid = (lo + hi) >> 1
                if (keys[unsafe_offset=mid] & ~JOINED) < key:
                    lo = mid + 1
                else:
                    hi = mid
            if lo < count and keys[unsafe_offset=lo] == key:
                keys[unsafe_offset=lo] = key | JOINED
                joined = True
    if not joined:
        return count
    var kept = 0
    for i in range(count):
        if (keys[unsafe_offset=i] & JOINED) == 0:
            keys[unsafe_offset=kept] = keys[unsafe_offset=i]
            kept += 1
    return kept


def wake_joined_bodies(mut world: PhysicsWorld, mut bank: PhysicsJointBank):
    """Keeps joined bodies awake together and frees the joints of removed bodies.

    A moving kinematic body counts as awake, and so do the bodies of a joint that was just added,
    enabled or disabled.
    """
    var flags = world.u32_col(world.off_flags)
    for i in range(0, world.high_water, TILE_WIDTH):
        flags.unsafe_store[width=TILE_WIDTH](i, flags.unsafe_load[width=TILE_WIDTH](i) & ~BODY_FLAG_JOINED)
    if bank.joint_count == 0:
        return
    var js = bank.joints()
    var ss = bank.states()
    var changed = True
    while changed:
        changed = False
        for k in range(bank.joint_count):
            var j = js[unsafe_offset=k]
            if j.kind == _JOINT_FREE:
                continue
            if not physics_is_alive(world, j.body_a) or not physics_is_alive(world, j.body_b):
                physics_wake_body(world, j.body_a)
                physics_wake_body(world, j.body_b)
                _drop_joint(bank, k)
                changed = True
                continue
            if ss[unsafe_offset=k].enabled != (j.flags != 0):
                ss[unsafe_offset=k].enabled = j.flags != 0
                physics_wake_body(world, j.body_a)
                physics_wake_body(world, j.body_b)
                changed = True
            var a, b, moves = joint_bodies(world, bank, k)
            if not moves:
                continue
            flags[unsafe_offset=a] |= BODY_FLAG_JOINED
            flags[unsafe_offset=b] |= BODY_FLAG_JOINED
            var asleep = (flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING
            if asleep != 0 and (is_moving(world, a) or is_moving(world, b)):
                _wake_index(world, a)
                _wake_index(world, b)
                changed = True
    _trim_joints(bank)


def verify_joint_layouts():
    comptime assert size_of[PhysicsJoint]() == 72, "PhysicsJoint must be 72 bytes"
