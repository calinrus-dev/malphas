"""Joint bank: joints between two bodies, their slots, and what they mean for pairs and sleep."""

from std.memory import OpaquePointer
from std.sys import size_of
from math.vec import TILE_WIDTH, Vec3f
from math.xform import Quat
from .bounds import is_moving, scratch_column
from .inertia import SymMat3f
from .types import (
    BODY_COORD_LIMIT, BODY_FLAG_DYNAMIC, BODY_FLAG_JOINED, BODY_FLAG_SLEEPING, INVALID_BODY,
    PhysicsAllocFn, PhysicsEvent, PhysicsFreeFn, _f32_finite, _vec3_within, body_handle_index,
)
from .world import PhysicsWorld, _wake_index, physics_is_alive, physics_wake_body

comptime JOINT_FIXED: UInt32 = 0
comptime JOINT_DISTANCE: UInt32 = 1
comptime JOINT_HINGE: UInt32 = 2
comptime JOINT_SLIDER: UInt32 = 3
# A shorter gap has no direction: a distance joint pushes along +Y, and one this short is a ball joint.
comptime MIN_LENGTH: Float32 = 1e-6
comptime _JOINT_FREE: UInt32 = 0xFFFFFFFF  # Kind of a joint that lost a body, whose slot can be reused


@fieldwise_init
struct PhysicsJoint(Copyable, Movable, TrivialRegisterPassable):
    """72-byte freestanding joint constraint (Fixed, Distance, Hinge around an axis or Slider along it).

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
struct JointDrive(TrivialRegisterPassable):
    """Limits and motor of the free axis of a hinge or slider, and the cone of a ball joint."""
    var low: Float32    # Angle or way from where the joint was first solved. No limits while low > high
    var high: Float32
    var swing: Float32  # Largest angle between the axes of both bodies. 0 without a cone
    var speed: Float32  # The motor turns or moves B against A at this speed, with `force` at most
    var force: Float32

    @staticmethod
    def none() -> Self:
        return Self(1.0, -1.0, 0.0, 0.0, 0.0)

    @always_inline
    def acts(self) -> Bool:
        return self.low <= self.high or self.swing > Float32(0.0) or self.force > Float32(0.0)


# What the free axis of a joint does in a substep
comptime DRIVE_FREE: Int32 = 0
comptime DRIVE_LOW: Int32 = 1    # Stopped at a limit
comptime DRIVE_HIGH: Int32 = 2
comptime DRIVE_TRACK: Int32 = 3  # The motor keeps its speed
comptime DRIVE_PUSH: Int32 = 4   # The motor gives all it has to reach it, forwards or backwards
comptime DRIVE_PULL: Int32 = 5


@fieldwise_init
struct JointState(TrivialRegisterPassable):
    """Warm start and per-step geometry of one joint, stored after the joints of the bank."""

    # Kept between steps
    var reference: Quat   # Orientation of B in the frame of A when the joint was first solved
    var force: Vec3f      # Impulse of the last substep on B at its anchor; x alone for a distance
    var torque: Vec3f
    var captured: Bool    # `reference` is valid
    var enabled: Bool     # The joint held its bodies in the last step, with the drive it has now
    var drive: Int32      # DRIVE_*
    var travel: Float32   # Angle or way of the free axis

    # Set once per step
    var active: Bool
    var direct: Bool      # Part of a tree, see `joint_tree.mojo`
    var tiled: Bool       # Part of a tile, see `joint_tiles.mojo`
    var held: Bool        # The contacts of its tree met it with the drive as part of the joint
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

    # Set by the impacts of a substep
    var motor_given: Float32  # Impulse of the motor in all impacts of the substep
    var limit_given: Float32  # Impulse of the limit in the impacts marked last
    var stop: Int32       # DRIVE_LOW or DRIVE_HIGH if the joint was at that limit when they were marked

    # Refreshed when the bodies move
    var arm_a: Vec3f
    var arm_b: Vec3f
    var gap: Vec3f
    var turn: Vec3f       # Angular error as a rotation vector
    var bias: Vec3f       # Spring stretch times `rate` at the start of the substep
    var bias_turn: Vec3f
    var bend: Vec3f       # What the curvature of the anchor paths adds to slip and spin in a substep
    var bend_turn: Vec3f
    var axis: Vec3f       # Of the drive, in world axes
    var block: JointBlock

    @staticmethod
    def fresh() -> Self:
        var z = Vec3f(0.0, 0.0, 0.0)
        return Self(
            Quat.identity(), z, z, False, False, DRIVE_FREE, 0.0, False, False, False, False, -1, -1,
            z, z, z, z, z, 0.0, 0.0, 0.0, 0.0, 0.0, DRIVE_FREE, z, z, z, z, z, z, z, z, z, JointBlock.empty(),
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


comptime Row = SIMD[DType.float64, 8]  # Two vectors of four: velocity and spin, or impulse and torque
comptime RowsPtr = Pointer[Row, MutUntrackedOrigin]
comptime NODE_ROWS: Int = 15
comptime TREE_ROWS: Int = 31


@fieldwise_init
struct TreeLink(TrivialRegisterPassable):
    """A joint of a tree with the body it hangs from. The body below is fixed if its node is -1."""
    var joint: Int32
    var below: Int32
    var above: Int32
    var node_below: Int32
    var node_above: Int32
    var rows: Int32


struct TreeSpan(TrivialRegisterPassable):
    """Links and nodes of one tree, the root first."""
    var link: Int32
    var link_end: Int32
    var node: Int32
    var node_end: Int32
    var folded: Bool   # Its rows are those of the current pose
    var soft: Bool     # It has springs, which pull before the bodies move and not after
    var driven: Bool   # It has limits or motors
    var touched: Bool  # One of its bodies has a contact
    var free: Bool     # It goes through the step on its own (see tree_order.mojo)
    var stirred: Bool  # A contact pushed one since the tree was solved
    var redo: Bool     # The sweep over its contacts starts again: a limit or a motor let go
    var still: Bool    # Its last solution, in an impact, gave back the velocities it started from

    def __init__(
        out self, link: Int32, link_end: Int32, node: Int32, node_end: Int32, folded: Bool, soft: Bool, driven: Bool,
        touched: Bool, free: Bool, stirred: Bool, redo: Bool,
    ):
        self.link = link
        self.link_end = link_end
        self.node = node
        self.node_end = node_end
        self.folded = folded
        self.soft = soft
        self.driven = driven
        self.touched = touched
        self.free = free
        self.stirred = stirred
        self.redo = redo
        self.still = False


struct PhysicsJointBank(Movable):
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
    var refreshed: Bool    # The states of the joints are those of the current pose
    var tree_count: Int    # Trees of joints in this step, and after them the driven joints of loops
    var loose_trees: Int   # Those before the joints of loops share no moving body
    var tile_count: Int    # Tiles of ball joints in loops
    var tile_link: Int     # The link whose rows the first one takes
    var tile_bodies: Int   # Tiles of the bodies they move
    var single_joints: Int  # Joints of loops outside them
    var strips: Int        # Parts of the tiles that share no moving body (see joint_strips.mojo)
    var seam_colors: Int   # Parts after them, whose own joints share none
    var loop_jobs: Int     # Threads for which the tiles of the last step had work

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
        self.refreshed = False
        self.tree_count = 0
        self.loose_trees = 0
        self.tile_count = 0
        self.tile_link = 0
        self.tile_bodies = 0
        self.single_joints = 0
        self.strips = 0
        self.seam_colors = 0
        self.loop_jobs = 0

    @always_inline
    def joints(self) -> Pointer[PhysicsJoint, MutUntrackedOrigin]:
        return Pointer[PhysicsJoint, MutUntrackedOrigin](unsafe_from_address=self.joints_ptr)

    @always_inline
    def states(self) -> Pointer[JointState, MutUntrackedOrigin]:
        return Pointer[JointState, MutUntrackedOrigin](
            unsafe_from_address=self.joints_ptr + _state_offset(self.joint_cap)
        )

    @always_inline
    def drives(self) -> Pointer[JointDrive, MutUntrackedOrigin]:
        return Pointer[JointDrive, MutUntrackedOrigin](unsafe_from_address=self.joints_ptr + _drive_offset(self.joint_cap))

    @always_inline
    def links(self) -> Pointer[TreeLink, MutUntrackedOrigin]:
        return Pointer[TreeLink, MutUntrackedOrigin](unsafe_from_address=self.joints_ptr + _tree_offset(self.joint_cap))

    @always_inline
    def trees(self) -> Pointer[TreeSpan, MutUntrackedOrigin]:
        return self.links().unsafe_offset(self.joint_cap).unsafe_bitcast[TreeSpan]()

    @always_inline
    def node_bodies(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.trees().unsafe_offset(self.joint_cap).unsafe_bitcast[UInt32]()

    @always_inline
    def node_links(self) -> Pointer[Int32, MutUntrackedOrigin]:
        """The link that joins each node to the one above it, or -1."""
        return self.node_bodies().unsafe_offset(2 * self.joint_cap).unsafe_bitcast[Int32]()

    @always_inline
    def node_lanes(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        """First contact lane of each node. That of the next one is the end."""
        return self.node_bodies().unsafe_offset(4 * self.joint_cap)

    @always_inline
    def link(self, l: Int) -> RowsPtr:
        return RowsPtr(unsafe_from_address=self.joints_ptr + _rows_offset(self.joint_cap)).unsafe_offset(l * TREE_ROWS)

    @always_inline
    def node(self, n: Int) -> RowsPtr:
        return self.link(self.joint_cap).unsafe_offset(n * NODE_ROWS)

    @always_inline
    def events(self) -> Pointer[PhysicsEvent, MutUntrackedOrigin]:
        return Pointer[PhysicsEvent, MutUntrackedOrigin](unsafe_from_address=self.events_ptr)


@always_inline
def joints_at(address: Int) -> Pointer[PhysicsJointBank, MutAnyOrigin]:
    """The bank behind `LoopArgs.at`."""
    return Pointer[PhysicsJointBank, MutAnyOrigin](unsafe_from_address=address)


@always_inline
def _state_offset(joint_cap: Int) -> Int:
    return (joint_cap * size_of[PhysicsJoint]() + 63) & ~63


@always_inline
def _drive_offset(joint_cap: Int) -> Int:
    return (_state_offset(joint_cap) + joint_cap * size_of[JointState]() + 63) & ~63


@always_inline
def _tree_offset(joint_cap: Int) -> Int:
    return (_drive_offset(joint_cap) + joint_cap * size_of[JointDrive]() + 63) & ~63


@always_inline
def _rows_offset(joint_cap: Int) -> Int:
    """Of the rows of the links. Those of the nodes follow, two for each joint at most."""
    return (_tree_offset(joint_cap) + joint_cap * (size_of[TreeLink]() + size_of[TreeSpan]() + 6 * 4) + 4 + 63) & ~63


def physics_joint_bank_init(
    mut bank: PhysicsJointBank,
    alloc_fn: PhysicsAllocFn,
    joint_cap: Int = 256,
    event_cap: Int = 512,
    free_fn: Optional[PhysicsFreeFn] = None,
) -> Int32:
    """Allocates an empty bank. Returns -1 without memory for the joints and -2 without memory for the events. In that
    case `free_fn` takes back the block of the joints, which is lost without it."""
    var jc = max(joint_cap, 16)
    var ec = max(event_cap, 16)
    var jb = UInt64((_rows_offset(jc) + jc * (TREE_ROWS + 2 * NODE_ROWS) * size_of[Row]() + 4095) & ~4095)
    var eb = UInt64(((ec * size_of[PhysicsEvent]()) + 4095) & ~4095)
    var jm = alloc_fn(jb, 64)
    if not jm:
        return -1
    var em = alloc_fn(eb, 64)
    if not em:
        if free_fn:
            free_fn.value()(jm.value(), jb)
        return -2
    bank = PhysicsJointBank(Int(jm.value()), jb, jc, 0, Int(em.value()), eb, ec, 0)
    return 0


def physics_joint_bank_grow(
    mut bank: PhysicsJointBank, alloc_fn: PhysicsAllocFn, free_fn: PhysicsFreeFn, joint_cap: Int
) -> Bool:
    """Moves a bank to storage with room for `joint_cap` joints, more than it has now. The joints keep their index, and the
    next step goes on from their impulses and angles. Returns False, and changes nothing, if there is no memory."""
    var grown = PhysicsJointBank.empty()
    if physics_joint_bank_init(grown, alloc_fn, joint_cap, bank.event_cap, free_fn) != 0:
        return False
    for k in range(bank.joint_count):
        grown.joints()[unsafe_offset=k] = bank.joints()[unsafe_offset=k]
        grown.states()[unsafe_offset=k] = bank.states()[unsafe_offset=k]
        grown.drives()[unsafe_offset=k] = bank.drives()[unsafe_offset=k]
    for i in range(bank.event_count):
        grown.events()[unsafe_offset=i] = bank.events()[unsafe_offset=i]
    grown.joint_count = bank.joint_count
    grown.event_count = bank.event_count
    grown.last_h = bank.last_h
    physics_joint_bank_destroy(bank, free_fn)
    bank = grown^
    return True


def physics_joint_bank_destroy(mut bank: PhysicsJointBank, free_fn: PhysicsFreeFn):
    if bank.joints_ptr != 0 and bank.joints_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=bank.joints_ptr), bank.joints_bytes)
    if bank.events_ptr != 0 and bank.events_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=bank.events_ptr), bank.events_bytes)
    bank = PhysicsJointBank.empty()


@no_inline
def _unit_axis(axis: Vec3f) -> Vec3f:
    """The direction of an axis, +Z if it has no length. Not inlined: which products the compiler fuses, and so the last bits,
    would depend on the caller, and `physics_joint_set_axis` would take the same axis for another one."""
    return axis.normalized() if axis.length_sq() > Float32(1e-12) else Vec3f(0.0, 0.0, 1.0)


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
    """Adds a Fixed, Distance, Hinge or Slider joint; returns its index, or -1 if full or invalid.

    All but the distance joint keep the relative orientation the bodies have when the joint is first
    solved. `axis` is the one a hinge turns around and a slider moves along, in the frame of body A
    (+Z if zero-length), and the middle of the cone of a ball joint: a distance joint with
    `rest_length` 0. Anchors, axis and rest length stay within BODY_COORD_LIMIT. The index of a joint
    that lost a body is reused.
    """
    if (
        bank.joints_ptr == 0
        or kind > JOINT_SLIDER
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
    var u = _unit_axis(axis)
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
    bank.drives()[unsafe_offset=idx] = JointDrive.none()
    return Int32(idx)


def _holds(bank: PhysicsJointBank, joint: Int32) -> Bool:
    return joint >= 0 and Int(joint) < bank.joint_count and bank.joints()[unsafe_offset=Int(joint)].kind != _JOINT_FREE


def _set_drive(mut bank: PhysicsJointBank, joint: Int32, d: JointDrive):
    """The next step wakes the bodies of a joint whose drive changed, as if it had just been enabled, and finds
    out anew what the drive does: the limit it stood at may be gone."""
    ref now = bank.drives()[unsafe_offset=Int(joint)]
    if d.low != now.low or d.high != now.high or d.swing != now.swing or d.speed != now.speed or d.force != now.force:
        now = d
        bank.states()[unsafe_offset=Int(joint)].enabled = False
        bank.states()[unsafe_offset=Int(joint)].drive = DRIVE_FREE


def physics_joint_set_spring(mut bank: PhysicsJointBank, joint: Int32, stiffness: Float32, damping: Float32) -> Bool:
    """Changes the spring of a joint, in the ranges of `physics_joint_add`. The orientation it keeps and the angle or place
    that its limits count from stay. The next step wakes its bodies."""
    if not _holds(bank, joint) or not (_f32_finite(stiffness) and _f32_finite(damping)):
        return False
    var s = min(max(stiffness, Float32(0.01)), Float32(1.0))
    var d = min(max(damping, Float32(0.0)), Float32(1.0))
    ref now = bank.joints()[unsafe_offset=Int(joint)]
    if s != now.stiffness or d != now.damping:
        now.stiffness = s
        now.damping = d
        bank.states()[unsafe_offset=Int(joint)].enabled = False
    return True


def physics_joint_set_axis(mut bank: PhysicsJointBank, joint: Int32, axis: Vec3f) -> Bool:
    """Gives a hinge, a slider or the cone of a ball joint another axis, in the frame of body A. The next step wakes its
    bodies. A hinge counts its angle from where they are then: after a turn about the old axis, the new one would not point
    the same way in both. A cone still counts from where they were when the joint was first solved."""
    if not _holds(bank, joint):
        return False
    ref j = bank.joints()[unsafe_offset=Int(joint)]
    if j.kind == JOINT_FIXED or (j.kind == JOINT_DISTANCE and j.rest_length > Float32(0.0)):
        return False
    if not _vec3_within(axis, BODY_COORD_LIMIT):
        return False
    var u = _unit_axis(axis)
    if u.x != j.axis_x or u.y != j.axis_y or u.z != j.axis_z:
        j.axis_x = u.x
        j.axis_y = u.y
        j.axis_z = u.z
        ref s = bank.states()[unsafe_offset=Int(joint)]
        s.captured = s.captured and j.kind != JOINT_HINGE
        s.enabled = False
        s.drive = DRIVE_FREE
    return True


def physics_joint_set_limits(mut bank: PhysicsJointBank, joint: Int32, low: Float32, high: Float32) -> Bool:
    """Keeps a hinge between two angles, within half a turn, or a slider between two places. Both count
    from where the bodies were when the joint was first solved. `low > high` takes the limits away."""
    if not _holds(bank, joint) or bank.joints()[unsafe_offset=Int(joint)].kind < JOINT_HINGE:
        return False
    if not (_f32_finite(low) and _f32_finite(high)):
        return False
    var d = bank.drives()[unsafe_offset=Int(joint)]
    d.low = low
    d.high = high
    _set_drive(bank, joint, d)
    return True


def physics_joint_set_motor(mut bank: PhysicsJointBank, joint: Int32, speed: Float32, force: Float32) -> Bool:
    """Turns or moves B against A at `speed` (rad/s or m/s) with a torque or force of `force` at most.
    Speed 0 is a brake, and force 0 takes the motor away."""
    if not _holds(bank, joint) or bank.joints()[unsafe_offset=Int(joint)].kind < JOINT_HINGE:
        return False
    if not (_f32_finite(speed) and _f32_finite(force)) or force < Float32(0.0):
        return False
    var d = bank.drives()[unsafe_offset=Int(joint)]
    d.speed = speed
    d.force = force
    _set_drive(bank, joint, d)
    return True


def physics_joint_set_cone(mut bank: PhysicsJointBank, joint: Int32, swing: Float32) -> Bool:
    """Keeps the axis of body B within the angle `swing` of that of body A. 0 takes the cone away. For
    a ball joint, whose `axis` is where both point when the joint is first solved."""
    if not _holds(bank, joint) or bank.joints()[unsafe_offset=Int(joint)].kind != JOINT_DISTANCE:
        return False
    if bank.joints()[unsafe_offset=Int(joint)].rest_length > Float32(0.0):
        return False
    if not _f32_finite(swing) or swing < Float32(0.0):
        return False
    var d = bank.drives()[unsafe_offset=Int(joint)]
    d.swing = swing
    _set_drive(bank, joint, d)
    return True


def physics_joint_travel(bank: PhysicsJointBank, joint: Int32) -> Float32:
    """Angle of a hinge, or the way of a slider, at the end of the last step."""
    return bank.states()[unsafe_offset=Int(joint)].travel if _holds(bank, joint) else Float32(0.0)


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


def physics_joint_remove(mut world: PhysicsWorld, mut bank: PhysicsJointBank, joint: Int32) -> Bool:
    """Lets go of the bodies of a joint and wakes them. Its index is free for the next one. False if it has no joint."""
    if not _holds(bank, joint):
        return False
    var j = bank.joints()[unsafe_offset=Int(joint)]
    physics_wake_body(world, j.body_a)
    physics_wake_body(world, j.body_b)
    _drop_joint(bank, Int(joint))
    _trim_joints(bank)
    return True


def drop_joined_pairs(world: PhysicsWorld, bank: PhysicsJointBank, count: Int) -> Int:
    """Removes the pairs held by an enabled joint from the first `count` sorted entries of
    `arrays.pairs`: joined bodies overlap at their joint and do not collide. Returns the new count."""
    if bank.joint_count == 0 or count == 0:
        return count
    var keys = world.u64_col(world.arrays.pairs)
    comptime JOINED = UInt64(1) << 31  # Above every body index, so marked entries stay in order
    # The entries of the first body of each pair. One that has none keeps an old place, which holds another body.
    var first = world.u32_col(scratch_column(world, 0))
    var end = world.u32_col(scratch_column(world, 1))
    for i in range(count):
        var a = Int(keys[unsafe_offset=i] >> 32)
        if i == 0 or Int(keys[unsafe_offset=i - 1] >> 32) != a:
            first[unsafe_offset=a] = UInt32(i)
        end[unsafe_offset=a] = UInt32(i + 1)
    var joined = False
    for k in range(bank.joint_count):
        var a, b, moves = joint_bodies(world, bank, k)
        if not moves:
            continue
        for order in range(2):
            var key = (UInt64(a) << 32) | UInt64(b) if order == 0 else (UInt64(b) << 32) | UInt64(a)
            var lo = Int(first[unsafe_offset=Int(key >> 32)])
            if lo >= count or (keys[unsafe_offset=lo] >> 32) != (key >> 32):
                continue
            var hi = Int(end[unsafe_offset=Int(key >> 32)])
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
