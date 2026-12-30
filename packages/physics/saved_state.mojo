"""The bytes of a world and its joints in a file, from which another process goes on with the same bits.

Unlike a snapshot they hold no address and no array that a step fills for itself, and a load checks them first. The body of
a hull or a mesh comes back without its geometry: the caller sets `off_hull`, or replaces the body, before the next step.
"""

from std.memory import Pointer
from std.sys import size_of
from math.vec import TILE_WIDTH, Vec3f
from .broadphase import BOUNDS_LIMIT
from .contact import MAX_PATCH_POINTS
from .contact_cache import patches_at
from .joint_bank import _JOINT_FREE, DRIVE_PULL, JOINT_SLIDER, JointDrive, JointState, PhysicsJoint, PhysicsJointBank
from .snapshot import BytesPtr, _link_entities, _Tape
from .solver import _count_bodies
from .storage import PATCHES_PER_BODY
from .types import (
    BODY_FLAG_ALIVE, BODY_FLAG_DYNAMIC, BODY_FLAG_SLEEPING, SHAPE_BOX, SHAPE_HULL, SHAPE_MESH, SHAPE_PLANE, BodyDesc,
    PhysicsAllocFn, _quat_valid, _vec3_within, physics_body_desc_valid,
)
from .world import (
    MAX_PLANE_BODIES, PHYSICS_WORLD_SCHEMA_HASH, PhysicsWorld, _clear_state_row, _column_bytes, _round_tile, physics_world_init,
)

comptime WordsPtr = Pointer[UInt32, MutUntrackedOrigin]
comptime MAX_SUBSTEPS: UInt32 = 256
comptime _FLAG_BITS: UInt32 = 0xFF
# Places among the columns from `off_px` to `off_gen`, which the island of each body follows
comptime _TURN: Int = 3
comptime _HALF: Int = 13
comptime _INV_MASS: Int = 16  # And the three of the inertia
comptime _BOUNDS: Int = 26
comptime _FLAGS: Int = 32  # The columns before it are floats
comptime _SHAPE: Int = 35
comptime _GEN: Int = 36
comptime _ISLAND: Int = 37
comptime _COLUMNS: Int = 38
comptime _JOINT_BYTES: Int = 144
comptime _PATCH_BYTES: Int = 112


@fieldwise_init
struct PhysicsStateHeader(TrivialRegisterPassable):
    """What the bytes start with. The entities of the bodies follow, then the joints, the columns, the free slots and the
    patches of awake and of sleeping bodies."""

    var schema: UInt64
    var rows: UInt32  # Body slots in use, with the free ones between them
    var capacity: UInt32
    var free: UInt32
    var patches: UInt32
    var frozen: UInt32
    var joints: UInt32
    var substeps: UInt32
    var thaw: UInt32
    var gravity: Vec3f
    var sleep_lin_vel2: Float32
    var sleep_ang_vel2: Float32
    var sleep_delay_sec: Float32
    var last_h: Float32
    var joint_last_h: Float32

    @staticmethod
    def of(world: PhysicsWorld, bank: PhysicsJointBank) -> Self:
        return Self(
            PHYSICS_WORLD_SCHEMA_HASH, UInt32(world.high_water), UInt32(world.capacity), UInt32(world.free_count),
            UInt32(world.arrays.patch_count), UInt32(world.arrays.frozen_count), UInt32(bank.joint_count),
            UInt32(world.solver_substeps), UInt32(Int(world.arrays.thaw)),
            Vec3f(world.gravity_x, world.gravity_y, world.gravity_z), world.sleep_lin_vel2, world.sleep_ang_vel2,
            world.sleep_delay_sec, world.arrays.last_h, bank.last_h,
        )

    def joints_at(self) -> Int:
        return size_of[Self]() + 8 * Int(self.rows)

    def columns_at(self) -> Int:
        return self.joints_at() + _JOINT_BYTES * Int(self.joints)

    def free_at(self) -> Int:
        return self.columns_at() + 4 * _COLUMNS * Int(self.rows)

    def patches_at(self) -> Int:
        return self.free_at() + 4 * Int(self.free)

    def bytes(self) -> Int:
        return self.patches_at() + _PATCH_BYTES * (Int(self.patches) + Int(self.frozen))


def _pass_state(world: PhysicsWorld, bank: PhysicsJointBank, buffer: BytesPtr, write: Bool):
    """Copies all but the header out of the world, or back into one with the same counts."""
    var tape = _Tape(Int(buffer) + size_of[PhysicsStateHeader](), write)
    var base = world.storage_ptr
    tape.pass_over(base + world.off_entity, 8 * world.high_water)
    for k in range(bank.joint_count):
        tape.pass_over(Int(bank.joints().unsafe_offset(k)), size_of[PhysicsJoint]())
        tape.pass_over(Int(bank.drives().unsafe_offset(k)), size_of[JointDrive]())
        ref s = bank.states()[unsafe_offset=k]
        tape.pass_over(Int(Pointer(to=s.reference)), 40)  # To the end of `torque`
        var bits = UInt32(Int(s.captured)) | UInt32(Int(s.enabled)) << 1
        tape.pass_over(Int(Pointer(to=bits)), 4)
        s.captured = bits & 1 != 0
        s.enabled = bits & 2 != 0
        tape.pass_over(Int(Pointer(to=s.drive)), 8)  # And `travel`
    for off in range(0, world.off_entity, _column_bytes(world.capacity)): tape.pass_over(base + off, 4 * world.high_water)
    tape.pass_over(base + world.arrays.island, 4 * world.high_water)
    tape.pass_over(base + world.off_free_stack, 4 * world.free_count)
    for i in range(world.arrays.patch_count + world.arrays.frozen_count):
        var asleep = i >= world.arrays.patch_count
        var of_kind = patches_at(world, world.arrays.frozen if asleep else world.arrays.cache_a)
        ref p = of_kind[unsafe_offset=i - world.arrays.patch_count if asleep else i]
        tape.pass_over(Int(Pointer(to=p.body_a)), 28)  # To the end of `normal`
        tape.pass_over(Int(Pointer(to=p.gen_a)), 8)  # And `gen_b`
        tape.pass_over(Int(Pointer(to=p.id)), 16)
        tape.pass_over(Int(Pointer(to=p.jn)), 48)  # And `jt`, `ju`
        tape.pass_over(Int(Pointer(to=p.apart)), 12)


def physics_state_bytes(world: PhysicsWorld, bank: PhysicsJointBank) -> Int:
    return PhysicsStateHeader.of(world, bank).bytes()


def physics_state_save(world: PhysicsWorld, bank: PhysicsJointBank, buffer: BytesPtr):
    """Writes `physics_state_bytes` bytes. `buffer` is aligned to 8. What no step reads of a slot is zero in the file: most
    of it was never written in memory."""
    comptime assert size_of[PhysicsStateHeader]() == 72
    var head = PhysicsStateHeader.of(world, bank)
    buffer.unsafe_bitcast[PhysicsStateHeader]()[] = head
    _pass_state(world, bank, buffer, True)
    var rows = world.high_water
    var words = buffer.unsafe_offset(head.columns_at()).unsafe_bitcast[UInt32]()
    for i in range(rows):
        var flags = words[unsafe_offset=_FLAGS * rows + i]
        if flags & BODY_FLAG_SLEEPING == 0: words[unsafe_offset=_ISLAND * rows + i] = 0
        if flags & BODY_FLAG_ALIVE == 0:
            physics_state_entities(buffer)[i] = 0
            for c in range(_GEN): words[unsafe_offset=c * rows + i] = 0
        elif words[unsafe_offset=_SHAPE * rows + i] == SHAPE_PLANE:
            for c in range(_BOUNDS, _FLAGS): words[unsafe_offset=c * rows + i] = 0


def physics_state_entities(buffer: BytesPtr) -> Span[UInt64, MutUntrackedOrigin]:
    """The entity of each body slot, 0 for none."""
    var head = buffer.unsafe_bitcast[PhysicsStateHeader]()
    return Span(unsafe_ptr=head.unsafe_offset(1).unsafe_bitcast[UInt64](), length=Int(head[].rows))


def _finite(words: WordsPtr, count: Int) -> Bool:
    for i in range(count):
        if words[unsafe_offset=i] & 0x7F800000 == 0x7F800000: return False
    return True


def _spawnable(floats: Pointer[Float32, MutUntrackedOrigin], rows: Int, i: Int, shape: UInt32) -> Bool:
    """Whether the finite floats of a body are within what a spawn and `physics_set_orientation` let in. Steps can
    carry it past the positions of a spawn, so that limit is the one of the broadphase."""
    var at = floats.unsafe_offset(i)
    var half = at.unsafe_offset(_HALF * rows); var turn = at.unsafe_offset(_TURN * rows)
    var pos = Vec3f(at[], at[unsafe_offset=rows], at[unsafe_offset=2 * rows])
    var desc = BodyDesc.static_box(
        Vec3f(0.0, 0.0, 0.0), Vec3f(half[], half[unsafe_offset=rows], half[unsafe_offset=2 * rows]),
    )
    desc.shape_kind = SHAPE_BOX if shape >= SHAPE_HULL else shape  # Those two spawn as the box around them
    for c in range(_INV_MASS, _INV_MASS + 4):
        if at[unsafe_offset=c * rows] < 0: return False
    return _vec3_within(pos, BOUNDS_LIMIT) and physics_body_desc_valid(desc) and _quat_valid(
        turn[], turn[unsafe_offset=rows], turn[unsafe_offset=2 * rows], turn[unsafe_offset=3 * rows])


def physics_state_check(buffer: BytesPtr, bytes: Int, max_bodies: Int, max_joints: Int) -> Int:
    """Size of the state that `buffer` starts with, or 0 if a step could not go on from it. The entities are for the caller to
    check."""
    if bytes < size_of[PhysicsStateHeader](): return 0
    var head = buffer.unsafe_bitcast[PhysicsStateHeader]()[]
    var rows = Int(head.rows); var room = head.capacity * UInt32(PATCHES_PER_BODY)
    if (
        head.schema != PHYSICS_WORLD_SCHEMA_HASH or not 64 <= Int(head.capacity) <= _round_tile(max_bodies)
        or head.capacity % UInt32(TILE_WIDTH) != 0 or head.rows > head.capacity or head.free > head.rows
        or head.patches > room or head.frozen > room or Int(head.joints) > max_joints
        or not 1 <= head.substeps <= MAX_SUBSTEPS or head.thaw > 1 or head.bytes() > bytes
        or not _finite(buffer.unsafe_bitcast[UInt32]().unsafe_offset(10), 8)
    ): return 0

    for k in range(Int(head.joints)):
        var w = buffer.unsafe_offset(head.joints_at() + _JOINT_BYTES * k).unsafe_bitcast[UInt32]()
        if (
            (w[] > JOINT_SLIDER and w[] != _JOINT_FREE) or w[unsafe_offset=33] > 3 or w[unsafe_offset=34] > UInt32(DRIVE_PULL)
            or not _finite(w.unsafe_offset(6), 27) or not _finite(w.unsafe_offset(35), 1)
        ): return 0

    var words = buffer.unsafe_offset(head.columns_at()).unsafe_bitcast[UInt32]()
    var flags = words.unsafe_offset(_FLAGS * rows)
    var dead = 0; var planes = 0
    for i in range(rows):
        # The root of an island is its first body. A search for it also goes through the free slots.
        if words[unsafe_offset=_ISLAND * rows + i] > UInt32(i): return 0
        if flags[unsafe_offset=i] == 0:
            dead += 1
            continue
        var shape = words[unsafe_offset=_SHAPE * rows + i]
        if (
            flags[unsafe_offset=i] > _FLAG_BITS or flags[unsafe_offset=i] & BODY_FLAG_ALIVE == 0 or shape > SHAPE_MESH
            or (shape >= SHAPE_HULL and physics_state_entities(buffer)[i] == 0)  # Nobody could give it a geometry
            or (shape == SHAPE_PLANE and flags[unsafe_offset=i] & BODY_FLAG_DYNAMIC != 0)  # A pair never starts with a plane
        ): return 0
        for c in range(_FLAGS):
            if not _finite(words.unsafe_offset(c * rows + i), 1): return 0
        if not _spawnable(words.unsafe_bitcast[Float32](), rows, i, shape): return 0
        planes += Int(shape == SHAPE_PLANE)
    if planes > MAX_PLANE_BODIES or dead != Int(head.free): return 0

    comptime SEEN = _FLAG_BITS + 1
    var stack = buffer.unsafe_offset(head.free_at()).unsafe_bitcast[UInt32](); var each_once = True
    for i in range(dead):
        var slot = stack[unsafe_offset=i]
        each_once = slot < head.rows and flags[unsafe_offset=Int(slot)] == 0
        if not each_once: break
        flags[unsafe_offset=Int(slot)] = SEEN
    for i in range(rows): flags[unsafe_offset=i] &= _FLAG_BITS
    if not each_once: return 0

    for i in range(Int(head.patches) + Int(head.frozen)):
        var w = buffer.unsafe_offset(head.patches_at() + _PATCH_BYTES * i).unsafe_bitcast[UInt32]()
        if (
            w[] >= head.rows or w[unsafe_offset=1] >= head.rows or w[unsafe_offset=2] > UInt32(MAX_PATCH_POINTS)
            or not _finite(w.unsafe_offset(4), 3) or not _finite(w.unsafe_offset(13), 15)
        ): return 0
    return head.bytes()


def physics_state_load(mut world: PhysicsWorld, mut bank: PhysicsJointBank, buffer: BytesPtr, alloc_fn: PhysicsAllocFn) -> Bool:
    """Makes an empty world and fills it, and a bank with room for the joints, from what `physics_state_check` took. Handles
    are those of the save. False, without a change, if there is no memory."""
    var head = buffer.unsafe_bitcast[PhysicsStateHeader]()[]
    if physics_world_init(world, alloc_fn, Int(head.capacity)) != 0: return False
    world.high_water = Int(head.rows)
    world.free_count = Int(head.free)
    world.body_count = world.high_water - world.free_count
    world.gravity_x = head.gravity.x; world.gravity_y = head.gravity.y; world.gravity_z = head.gravity.z
    world.solver_substeps = Int(head.substeps); world.sleep_delay_sec = head.sleep_delay_sec
    world.sleep_lin_vel2 = head.sleep_lin_vel2; world.sleep_ang_vel2 = head.sleep_ang_vel2
    world.arrays.patch_count = Int(head.patches); world.arrays.frozen_count = Int(head.frozen)
    world.arrays.thaw = head.thaw != 0; world.arrays.last_h = head.last_h
    bank.joint_count = Int(head.joints); bank.last_h = head.joint_last_h
    for k in range(bank.joint_count): bank.states()[unsafe_offset=k] = JointState.fresh()
    _pass_state(world, bank, buffer, False)
    for i in range(world.high_water):
        world.u64_col(world.off_hull)[unsafe_offset=i] = 0
        _clear_state_row(world, i)  # A step fills these rows for the bodies that move and reads those of the rest
        if world.u32_col(world.off_flags)[unsafe_offset=i] == 0: continue
        var shape = world.u32_col(world.off_shape)[unsafe_offset=i]
        world.mesh_count += Int(shape == SHAPE_MESH)
        if shape == SHAPE_PLANE:
            world.u32_col(world.off_planes)[unsafe_offset=world.plane_count] = UInt32(i)
            world.plane_count += 1
    _link_entities(world)
    _count_bodies(world)  # A body that goes before the next step looks for sleeping ones to wake
    return True
