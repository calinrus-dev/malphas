"""Batches of contacts that share no moving body."""

from std.bit import count_leading_zeros, count_trailing_zeros
from math.vec import TILE_WIDTH
from .contact import PatchPtr
from .contact_cache import TABLE_EMPTY
from .storage import CONTACT_COLORS
from .types import BODY_FLAG_KINEMATIC
from .world import PhysicsWorld

comptime GroupStarts = Array[Int, CONTACT_COLORS + 2]

comptime MARK_OVERFLOW: UInt32 = 1 << 30
comptime MARK_CONSTRAINED: UInt32 = 1 << 31    # Joined bodies and moving kinematic ones


def color_patches(world: PhysicsWorld, patches: PatchPtr, count: Int, mut starts: GroupStarts):
    """Gives every patch a tile lane. `starts[c]` is the first tile of color c; the overflow
    group sits between `starts[CONTACT_COLORS]` and `starts[CONTACT_COLORS + 1]`."""
    var mark = world.u32_col(world.arrays.mark)
    var inv_m = world.f32_col(world.off_inv_mass)
    var flags = world.u32_col(world.off_flags)
    var sizes = Array[Int, CONTACT_COLORS + 1](fill=0)
    var all_colors = (UInt32(1) << UInt32(CONTACT_COLORS)) - 1
    for i in range(count):
        var a = Int(patches[unsafe_offset=i].body_a)
        var b = Int(patches[unsafe_offset=i].body_b)
        var both = inv_m[unsafe_offset=b] > Float32(0.0)
        var used = mark[unsafe_offset=a] | (mark[unsafe_offset=b] if both else UInt32(0))
        var free = ~used & all_colors
        var color = CONTACT_COLORS
        var bit = MARK_OVERFLOW
        if free != 0:
            # Contacts with fixed bodies take the last colors, so each sweep ends on the ground.
            color = Int(count_trailing_zeros(free)) if both else 31 - Int(count_leading_zeros(free))
            bit = UInt32(1) << UInt32(color)
        mark[unsafe_offset=a] |= bit
        if both:
            mark[unsafe_offset=b] |= bit
        elif (flags[unsafe_offset=b] & BODY_FLAG_KINEMATIC) != 0:
            mark[unsafe_offset=b] |= MARK_CONSTRAINED
        patches[unsafe_offset=i].slot = UInt32(color | (sizes[color] << 5))
        sizes[color] += 1

    var next = 0
    for c in range(CONTACT_COLORS + 1):
        starts[c] = next
        next += (sizes[c] + TILE_WIDTH - 1) // TILE_WIDTH
    starts[CONTACT_COLORS + 1] = next
    # The pair table has served its turn in this step. Until the next one it holds the patch of each lane.
    var lanes = world.u32_col(world.arrays.table)
    for i in range(next * TILE_WIDTH):
        lanes[unsafe_offset=i] = TABLE_EMPTY
    for i in range(count):
        var s = Int(patches[unsafe_offset=i].slot)
        var slot = starts[s & 31] * TILE_WIDTH + (s >> 5)
        patches[unsafe_offset=i].slot = UInt32(slot)
        lanes[unsafe_offset=slot] = UInt32(i)
