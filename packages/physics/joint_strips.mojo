"""Order of the ball joints in loops: strips that threads solve side by side, and the seam between them.

The bodies fall into sets that hang from something fixed or from each other. The joints that build a set carry its
load, and each of the others closes a loop. Eight sets, one for each lane of a tile, make a strip. A sweep takes the
carrying joints of a strip in the order of the bank, so the load goes down a path in one sweep, and then those that
close loops, by color. Taking all joints by color would leave a net with ten times the error.

The order comes from the joints and never from the number of threads.
"""

from std.bit import count_trailing_zeros
from std.memory import Pointer
from math.vec import TILE_WIDTH
from .bounds import scratch_column
from .joint_bank import JOINT_DISTANCE, PhysicsJointBank
from .tree_order import LEFT_COLUMN, NONE, _is_free
from .world import PhysicsWorld

comptime SPLIT_JOINTS: Int = 512   # Fewer stay in one strip, in the order of the bank
comptime LEAST_SETS: Int = 4       # A last strip of fewer joins the one before
comptime CLOSING_COLORS: Int = 31  # A joint that finds none belongs to the rest, which one thread solves

# Key of a joint: its strip, or the seam or the rest after the last one, times this, plus 1 and its color if it closes a loop
comptime STRIP_KEYS: Int = 32

# Scratch columns that the trees have left
comptime SET_COLUMN: Int = LEFT_COLUMN  # Union-find of the sets
comptime NUMBER_COLUMN: Int = 6         # Of a set: whether something fixed holds it, then its number, from 1 on
comptime COLOR_COLUMN: Int = 7          # Colors that the joints of a body have taken


@always_inline
def joint_sequence(bank: PhysicsJointBank) -> Pointer[UInt32, MutUntrackedOrigin]:
    """The joints of the tiles in their order, after the key of each joint of the bank. Free until the contacts are colored."""
    return bank.node_lanes().unsafe_offset(bank.joint_cap)


@always_inline
def part_starts(bank: PhysicsJointBank) -> Pointer[UInt32, MutUntrackedOrigin]:
    """First tile of each strip, of each seam color and of the rest, and the end. They take the links that the trees
    leave, six words for each joint of a tile."""
    return bank.links().unsafe_offset(bank.tile_link).unsafe_bitcast[UInt32]()


def _set_of(world: PhysicsWorld, body: Int) -> Int:
    var up = world.u32_col(scratch_column(world, SET_COLUMN))
    var r = body
    while Int(up[unsafe_offset=r]) != r:
        up[unsafe_offset=r] = up[unsafe_offset=Int(up[unsafe_offset=r])]
        r = Int(up[unsafe_offset=r])
    return r


def _find_sets(world: PhysicsWorld, bank: PhysicsJointBank, count: Int) -> Int:
    """Leaves 1 in the key of a joint that closes a loop and 0 in that of one that carries. Numbers the sets by the first
    joint that carries them, and returns how many there are."""
    var keys = bank.node_lanes()
    var order = joint_sequence(bank)
    var up = world.u32_col(scratch_column(world, SET_COLUMN))
    var held = world.u32_col(scratch_column(world, NUMBER_COLUMN))
    for i in range(world.high_water):
        up[unsafe_offset=i] = UInt32(i)
        held[unsafe_offset=i] = 0
    for i in range(count):
        ref s = bank.states()[unsafe_offset=Int(order[unsafe_offset=i])]
        var free_a = _is_free(world, s.a)
        var r = _set_of(world, Int(s.a) if free_a else Int(s.b))
        var closes = held[unsafe_offset=r] != 0
        if free_a and _is_free(world, s.b):
            var other = _set_of(world, Int(s.b))
            closes = r == other or (closes and held[unsafe_offset=other] != 0)
            if not closes:
                up[unsafe_offset=other] = UInt32(r)
                held[unsafe_offset=r] |= held[unsafe_offset=other]
        else:
            held[unsafe_offset=r] = 1
        keys[unsafe_offset=Int(order[unsafe_offset=i])] = UInt32(Int(closes))
    for i in range(world.high_water):
        held[unsafe_offset=i] = 0
    var sets = 0
    for i in range(count):
        var k = Int(order[unsafe_offset=i])
        if keys[unsafe_offset=k] != 0:
            continue
        ref s = bank.states()[unsafe_offset=k]
        var r = _set_of(world, Int(s.a) if _is_free(world, s.a) else Int(s.b))
        if held[unsafe_offset=r] == 0:
            sets += 1
            held[unsafe_offset=r] = UInt32(sets)
    return sets


def _color_joints(world: PhysicsWorld, bank: PhysicsJointBank, count: Int):
    """Gives every joint its key and counts those of each key in `part_starts`."""
    var keys = bank.node_lanes()
    var order = joint_sequence(bank)
    var sizes = part_starts(bank)
    var number = world.u32_col(scratch_column(world, NUMBER_COLUMN))
    var used = world.u32_col(scratch_column(world, COLOR_COLUMN))
    for i in range(world.high_water):
        used[unsafe_offset=i] = 0
    for i in range((bank.strips + 1) * STRIP_KEYS + 1):
        sizes[unsafe_offset=i] = 0
    for i in range(count):
        var k = Int(order[unsafe_offset=i])
        ref s = bank.states()[unsafe_offset=k]
        # A fixed end counts as the other one
        var a = Int(s.a) if _is_free(world, s.a) else Int(s.b)
        var b = Int(s.b) if _is_free(world, s.b) else a
        var strip = min((Int(number[unsafe_offset=_set_of(world, a)]) - 1) // TILE_WIDTH, bank.strips - 1)
        var key = strip * STRIP_KEYS
        if keys[unsafe_offset=k] != 0:
            var other = min((Int(number[unsafe_offset=_set_of(world, b)]) - 1) // TILE_WIDTH, bank.strips - 1)
            var color = Int(count_trailing_zeros(~(used[unsafe_offset=a] | used[unsafe_offset=b])))
            if color == CLOSING_COLORS:
                key = (bank.strips + 1) * STRIP_KEYS
            else:
                used[unsafe_offset=a] |= UInt32(1) << UInt32(color)
                used[unsafe_offset=b] |= UInt32(1) << UInt32(color)
                key = (strip if strip == other else bank.strips) * STRIP_KEYS + 1 + color
        keys[unsafe_offset=k] = UInt32(key)
        sizes[unsafe_offset=key] += 1


def _open_wide_strip(bank: PhysicsJointBank, count: Int):
    """Moves the joints that close loops within a strip to the seam if it has more than half of all joints: the threads
    of the other strips would wait for it."""
    var keys = bank.node_lanes()
    var order = joint_sequence(bank)
    var sizes = part_starts(bank)
    for strip in range(bank.strips):
        var size = 0
        for i in range(STRIP_KEYS):
            size += Int(sizes[unsafe_offset=strip * STRIP_KEYS + i])
        if 2 * size <= count:
            continue
        for i in range(count):
            ref key = keys[unsafe_offset=Int(order[unsafe_offset=i])]
            if Int(key) // STRIP_KEYS == strip and Int(key) % STRIP_KEYS != 0:
                sizes[unsafe_offset=Int(key)] -= 1
                key += UInt32((bank.strips - strip) * STRIP_KEYS)
                sizes[unsafe_offset=Int(key)] += 1
        return


def cut_strips(world: PhysicsWorld, mut bank: PhysicsJointBank) -> Int:
    """Puts the ball joints that no tree solves in order and returns their number. Needs the order of the trees. Leaves
    the joints in `joint_sequence` and the key of each in `bank.node_lanes()`."""
    var keys = bank.node_lanes()
    var order = joint_sequence(bank)
    bank.tile_link = Int(bank.trees()[unsafe_offset=bank.tree_count - 1].link_end) if bank.tree_count > 0 else 0
    bank.single_joints = 0
    bank.strips = 1
    bank.seam_colors = 0
    var count = 0
    for k in range(bank.joint_count):
        keys[unsafe_offset=k] = NONE
        ref s = bank.states()[unsafe_offset=k]
        if not s.active or s.direct:
            continue
        ref j = bank.joints()[unsafe_offset=k]
        s.tiled = j.kind == JOINT_DISTANCE and j.rest_length == Float32(0.0)
        if not s.tiled:
            bank.single_joints += 1
            continue
        keys[unsafe_offset=k] = 0
        order[unsafe_offset=count] = UInt32(k)
        count += 1
    if count < SPLIT_JOINTS:
        return count
    var sets = _find_sets(world, bank, count)
    bank.strips = max((sets + TILE_WIDTH - LEAST_SETS) // TILE_WIDTH, 1)
    _color_joints(world, bank, count)
    _open_wide_strip(bank, count)
    var next = part_starts(bank)
    var seam = bank.strips * STRIP_KEYS
    for i in range(seam + 1, seam + STRIP_KEYS):
        bank.seam_colors += Int(next[unsafe_offset=i] > 0)
    var place = UInt32(0)
    for i in range(seam + STRIP_KEYS + 1):
        var size = next[unsafe_offset=i]
        next[unsafe_offset=i] = place
        place += size
    for k in range(bank.joint_count):
        var key = keys[unsafe_offset=k]
        if key != NONE:
            order[unsafe_offset=Int(next[unsafe_offset=Int(key)])] = UInt32(k)
            next[unsafe_offset=Int(key)] += 1
    return count
