"""Copies of a world and its joints, to go back to a moment and step again with the same bits.

A snapshot holds what a step reads from the one before: bodies, sleeping islands, the contact patches
with their impulses, and the contact list with what its events need. The arrays a step fills for
itself, more than half of the world, and the unused part of the others are left out. Offsets in a
world count from its own storage, so a snapshot also loads into another world of the same capacity.
"""

from std.memory import Pointer
from std.sys import size_of
from .contact import ContactPatch
from .joint_bank import JointDrive, JointState, PhysicsJoint, PhysicsJointBank
from .types import BODY_FLAG_DIRTY_OUT, BODY_FLAG_DYNAMIC, BODY_FLAG_KINEMATIC, ContactManifold
from .world import PhysicsWorld, _clear_state_row, _column_bytes, _round_tile

comptime BytesPtr = Pointer[UInt8, MutUntrackedOrigin]
comptime _CHUNK: Int = 64


@fieldwise_init
struct _Header(TrivialRegisterPassable):
    var world_bytes: UInt64  # Of the storage: worlds of the same size have the same layout
    var total: UInt64
    var joint_count: Int
    var last_h: Float32      # Of the joints


struct _Tape:
    """Runs over the parts of a snapshot: `save` copies them out of the world, `load` back into it."""
    var at: Int
    var write: Bool

    def __init__(out self, at: Int, write: Bool):
        self.at = at
        self.write = write

    def pass_over(mut self, address: Int, bytes: Int):
        var src = BytesPtr(unsafe_from_address=address if self.write else self.at)
        var dst = BytesPtr(unsafe_from_address=self.at if self.write else address)
        var whole = bytes & ~(_CHUNK - 1)
        for i in range(0, whole, _CHUNK):
            dst.unsafe_store[width=_CHUNK](i, src.unsafe_load[width=_CHUNK](i))
        for i in range(whole, bytes):
            dst[unsafe_offset=i] = src[unsafe_offset=i]
        self.at += bytes


def _pass_world(world: PhysicsWorld, mut tape: _Tape):
    """The columns come first in the storage. All but the generations end at the last tile in use."""
    var base = world.storage_ptr
    var contacts = Int(world.stats.contact_count)
    var rows = _round_tile(world.high_water)
    for off in range(0, world.off_entity, _column_bytes(world.capacity)):
        tape.pass_over(base + off, (world.capacity if off == world.off_gen else rows) * 4)
    tape.pass_over(base + world.off_entity, rows * 8)
    tape.pass_over(base + world.off_hull, rows * 8)
    tape.pass_over(base + world.off_free_stack, world.free_count * 4)
    tape.pass_over(base + world.off_planes, world.plane_count * 4)
    tape.pass_over(base + world.off_contacts, contacts * size_of[ContactManifold]())
    tape.pass_over(base + world.off_began, (contacts + 63) // 64 * 8)
    tape.pass_over(base + world.off_contact_entity, world.high_water * 8)
    tape.pass_over(base + world.arrays.island, world.high_water * 4)
    tape.pass_over(base + world.arrays.cache_a, world.arrays.patch_count * size_of[ContactPatch]())
    tape.pass_over(base + world.arrays.frozen, world.arrays.frozen_count * size_of[ContactPatch]())


def _pass_joints(bank: PhysicsJointBank, mut tape: _Tape):
    if bank.joint_count > 0:
        tape.pass_over(bank.joints_ptr, bank.joint_count * size_of[PhysicsJoint]())
        tape.pass_over(Int(bank.states()), bank.joint_count * size_of[JointState]())
        tape.pass_over(Int(bank.drives()), bank.joint_count * size_of[JointDrive]())


def physics_snapshot_bytes(world: PhysicsWorld, bank: PhysicsJointBank) -> UInt64:
    """Size of a snapshot taken now. It grows with the bodies and contacts of the world."""
    if world.storage_ptr == 0:
        return 0
    var contacts = Int(world.stats.contact_count)
    var columns = world.off_entity // _column_bytes(world.capacity)
    return UInt64(
        size_of[_Header]() + size_of[PhysicsWorld]()
        + (columns + 3) * _round_tile(world.high_water) * 4
        + (world.capacity + world.free_count + world.plane_count) * 4
        + contacts * size_of[ContactManifold]() + (contacts + 63) // 64 * 8 + world.high_water * 12
        + (world.arrays.patch_count + world.arrays.frozen_count) * size_of[ContactPatch]()
        + bank.joint_count * (size_of[PhysicsJoint]() + size_of[JointState]() + size_of[JointDrive]())
    )


def physics_snapshot_save(world: PhysicsWorld, bank: PhysicsJointBank, buffer: BytesPtr, bytes: UInt64) -> UInt64:
    """Writes a snapshot to the start of `buffer` and returns its size, or 0 if `bytes` is too small."""
    var total = physics_snapshot_bytes(world, bank)
    if total == 0 or bytes < total:
        return 0
    var header = _Header(world.storage_bytes, total, bank.joint_count, bank.last_h)
    var fields = world.copy()
    var tape = _Tape(Int(buffer), True)
    tape.pass_over(Int(Pointer(to=header)), size_of[_Header]())
    tape.pass_over(Int(Pointer(to=fields)), size_of[PhysicsWorld]())
    _pass_world(world, tape)
    _pass_joints(bank, tape)
    _ = header.total
    _ = fields^
    return total


def physics_snapshot_load(
    mut world: PhysicsWorld, mut bank: PhysicsJointBank, buffer: BytesPtr, bytes: UInt64
) -> Bool:
    """Puts back a snapshot of a world and a bank of the same capacity. Handles of its bodies are valid
    again, those of later ones are not. The hulls of its bodies have to be where they were, and a
    stepper that blends positions needs `physics_stepper_forget`. Returns False, and changes nothing, if
    it does not fit."""
    if world.storage_ptr == 0 or bytes < UInt64(size_of[_Header]()):
        return False
    var header = _Header(0, 0, 0, 0.0)
    var fields = PhysicsWorld.empty()
    var tape = _Tape(Int(buffer), False)
    tape.pass_over(Int(Pointer(to=header)), size_of[_Header]())
    if header.world_bytes != world.storage_bytes or header.total > bytes or header.joint_count > bank.joint_cap:
        return False
    tape.pass_over(Int(Pointer(to=fields)), size_of[PhysicsWorld]())
    fields.storage_ptr = world.storage_ptr
    # Slots past the snapshot are empty
    for i in range(fields.high_water, world.high_water):
        world.u32_col(world.off_flags)[unsafe_offset=i] = 0
    world = fields^
    bank.joint_count = header.joint_count
    bank.last_h = header.last_h
    _pass_world(world, tape)
    _pass_joints(bank, tape)
    # A step refills the solver rows of the bodies that move and relies on those of the fixed ones.
    # The pose of the others counts as new for a copy outside, such as `physics_sync_to_soa` keeps.
    var flags = world.u32_col(world.off_flags)
    for i in range(world.high_water):
        if (flags[unsafe_offset=i] & BODY_FLAG_DYNAMIC) == 0:
            _clear_state_row(world, i)
        if (flags[unsafe_offset=i] & (BODY_FLAG_DYNAMIC | BODY_FLAG_KINEMATIC)) != 0:
            flags[unsafe_offset=i] |= BODY_FLAG_DIRTY_OUT
    return True
