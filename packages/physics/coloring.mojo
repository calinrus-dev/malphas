"""Batches of contacts that share no moving body, and the contacts of joint trees by body."""

from std.bit import count_leading_zeros, count_trailing_zeros
from math.vec import TILE_WIDTH
from .bounds import scratch_column
from .contact import MAX_PATCH_POINTS, PatchPtr
from .contact_cache import TABLE_EMPTY
from .joint_bank import PhysicsJointBank
from .tree_order import NODE_COLUMN, NONE, TREE_COLUMN
from .storage import CONTACT_COLORS
from .types import BODY_FLAG_KINEMATIC
from .world import PhysicsWorld

# After the colors
comptime SERIAL_GROUP: Int = CONTACT_COLORS    # Contacts of bodies that ran out of them
comptime TREE_GROUP: Int = CONTACT_COLORS + 1  # Contacts of bodies in a tree of joints (see tree_contact.mojo)
comptime GROUPS: Int = CONTACT_COLORS + 2

comptime GroupStarts = Array[Int, GROUPS + 1]

comptime MARK_OVERFLOW: UInt32 = 1 << 30
comptime MARK_CONSTRAINED: UInt32 = 1 << 31    # Joined bodies and moving kinematic ones


def color_patches(world: PhysicsWorld, bank: PhysicsJointBank, patches: PatchPtr, count: Int, mut starts: GroupStarts):
    """Gives every patch a tile lane. `starts[g]` is the first tile of group g, and `starts[GROUPS]` the
    end. The lanes of TREE_GROUP go by the node of their body, those of the others by their number of points,
    the most first: a tile costs as much as its longest contact."""
    var mark = world.u32_col(world.arrays.mark)
    var inv_m = world.f32_col(world.off_inv_mass)
    var flags = world.u32_col(world.off_flags)
    var node = world.u32_col(scratch_column(world, NODE_COLUMN))
    var tree = world.u32_col(scratch_column(world, TREE_COLUMN))
    var trees = bank.loose_trees > 0
    var nodes = Int(bank.trees()[unsafe_offset=bank.loose_trees - 1].node_end) if trees else -1
    for n in range(nodes + 1):
        bank.node_lanes()[unsafe_offset=n] = 0
    var sizes = Array[Int, GROUPS * MAX_PATCH_POINTS](fill=0)
    var all_colors = (UInt32(1) << UInt32(CONTACT_COLORS)) - 1
    for i in range(count):
        var a = Int(patches[unsafe_offset=i].body_a)
        var b = Int(patches[unsafe_offset=i].body_b)
        var both = inv_m[unsafe_offset=b] > Float32(0.0)
        var used = mark[unsafe_offset=a] | (mark[unsafe_offset=b] if both else UInt32(0))
        var free = ~used & all_colors
        var color = SERIAL_GROUP
        var bit = MARK_OVERFLOW
        var place = 0
        if trees and (node[unsafe_offset=a] != NONE or node[unsafe_offset=b] != NONE):
            color = TREE_GROUP
            place = Int(node[unsafe_offset=a] if node[unsafe_offset=a] != NONE else node[unsafe_offset=b])
            bank.node_lanes()[unsafe_offset=place] += 1
            for body in range(2):
                var end = a if body == 0 else b
                if node[unsafe_offset=end] != NONE:
                    bank.trees()[unsafe_offset=Int(tree[unsafe_offset=end])].touched = True
        elif free != 0:
            # Contacts with fixed bodies take the last colors, so each sweep ends on the ground.
            color = Int(count_trailing_zeros(free)) if both else 31 - Int(count_leading_zeros(free))
            bit = UInt32(1) << UInt32(color)
        mark[unsafe_offset=a] |= bit
        if both:
            mark[unsafe_offset=b] |= bit
        elif (flags[unsafe_offset=b] & BODY_FLAG_KINEMATIC) != 0:
            mark[unsafe_offset=b] |= MARK_CONSTRAINED
        var size = (color + 1) * MAX_PATCH_POINTS - Int(patches[unsafe_offset=i].count)
        patches[unsafe_offset=i].slot = UInt32(color | ((place if color == TREE_GROUP else sizes[size]) << 5))
        sizes[size] += 1

    var next = 0
    for g in range(GROUPS):
        starts[g] = next
        var lane = next * TILE_WIDTH
        for k in range(g * MAX_PATCH_POINTS, (g + 1) * MAX_PATCH_POINTS):
            var size = sizes[k]
            sizes[k] = lane
            lane += size
        next = (lane + TILE_WIDTH - 1) // TILE_WIDTH
    starts[GROUPS] = next
    var lane = UInt32(starts[TREE_GROUP] * TILE_WIDTH)
    for n in range(nodes + 1):
        lane += bank.node_lanes()[unsafe_offset=n]
        bank.node_lanes()[unsafe_offset=n] = lane
    # The pair table has served its turn in this step. Until the next one it holds the patch of each lane.
    var lanes = world.u32_col(world.arrays.table)
    for i in range(next * TILE_WIDTH):
        lanes[unsafe_offset=i] = TABLE_EMPTY
    for i in range(count - 1, -1, -1):
        var s = Int(patches[unsafe_offset=i].slot)
        var slot = sizes[((s & 31) + 1) * MAX_PATCH_POINTS - Int(patches[unsafe_offset=i].count)] + (s >> 5)
        if s & 31 == TREE_GROUP:
            # The end of a node goes back lane by lane to its start
            bank.node_lanes()[unsafe_offset=s >> 5] -= 1
            slot = Int(bank.node_lanes()[unsafe_offset=s >> 5])
        patches[unsafe_offset=i].slot = UInt32(slot)
        lanes[unsafe_offset=slot] = UInt32(i)
