"""Broadphase: sweep and prune over sorted strips, eight bounds tests at a time.

Bodies are sorted by strip along one axis and by lower bound along another. A body then meets
only the bodies of its own and neighboring strips whose lower bound falls inside its span. The
sort keys are quantized but monotone, so they only decide where a scan starts and stops; every
reported pair passed the exact Float32 bounds test.
"""

from std.bit import count_trailing_zeros
from std.math import sqrt
from std.memory import pack_bits
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32
from math.xform import AabbTile, TileBool, TileU32, aabb_overlap_tile
from .bounds import is_driven, moving_lanes, scratch_column
from .jobs import BODIES_PER_JOB, MAX_JOBS, CrewPtr, LoopArgs, can_share, run_loop
from .storage import _align64
from .types import (
    BODY_FLAG_ALIVE, BODY_FLAG_DYNAMIC, BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING, BODY_FLAG_TRIGGER, SHAPE_PLANE,
)
from .world import PhysicsWorld, body_bounds_tile

# Role of a body in the sweep. A pair needs a dynamic body and a moving one.
comptime ROLE_DYNAMIC: UInt32 = 1
comptime ROLE_MOVES: UInt32 = 2
comptime ROLE_PRESENT: UInt32 = 4
comptime ROLE_WIDE: UInt32 = 8
comptime ROLE_PAIR: UInt32 = ROLE_DYNAMIC | ROLE_MOVES

comptime MAX_STRIPS: Int = 256
comptime CELL_BITS: Int = 22          # Cells along the sweep axis; the strip takes the 8 bits above
comptime LAST_CELL: Float32 = 4194303.0
comptime KEY_DIGIT: Int = 10          # Three radix passes over the 30-bit key
comptime PAIR_DIGIT: Int = 11
comptime WIDE_FACTOR: Float32 = 4.0   # Bodies wider than this multiple of the mean skip the sort
comptime SPLIT_FROM: Int = 512        # Sorted moving bodies from which threads share the sweep

# Scratch columns: six sorted bounds, sorted body, sorted key, two radix buffers, role per body.
comptime COL_BODY: Int = 6
comptime COL_KEY: Int = 7
comptime COL_KEY_ALT: Int = 8
comptime COL_BODY_ALT: Int = 9
comptime COL_ROLE: Int = 10

comptime LANES = TileU32(0, 1, 2, 3, 4, 5, 6, 7)

# Bounds past this, and NaN, stay out of the sweep: one such body must not cost the others their pairs.
comptime BOUNDS_LIMIT: Float32 = 1e15


@always_inline
def _scratch_f32(world: PhysicsWorld, col: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    return world.f32_col(scratch_column(world, col))


@always_inline
def _scratch_u32(world: PhysicsWorld, col: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    return world.u32_col(scratch_column(world, col))


@always_inline
def _min_col(world: PhysicsWorld, axis: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    return world.f32_col(world.off_min_x if axis == 0 else (world.off_min_y if axis == 1 else world.off_min_z))


@always_inline
def _max_col(world: PhysicsWorld, axis: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    return world.f32_col(world.off_max_x if axis == 0 else (world.off_max_y if axis == 1 else world.off_max_z))


@fieldwise_init
struct _PairWriter(TrivialRegisterPassable):
    """Appends pair keys to the candidate array and counts the ones that no longer fit.

    Once full, a pair with a fixed body replaces one between two dynamic bodies: losing a floor
    is worse than losing a neighbor.
    """
    var pairs: Pointer[UInt64, MutUntrackedOrigin]
    var role: Pointer[UInt32, MutUntrackedOrigin]
    var layers: Pointer[UInt32, MutUntrackedOrigin]
    var mask: Pointer[UInt32, MutUntrackedOrigin]
    var cap: Int
    var count: Int
    var next_victim: Int
    var dropped: UInt32

    @staticmethod
    @always_inline
    def into(world: PhysicsWorld, pairs: Pointer[UInt64, MutUntrackedOrigin], cap: Int) -> Self:
        return Self(
            pairs, _scratch_u32(world, COL_ROLE), world.u32_col(world.off_layers), world.u32_col(world.off_mask),
            cap, 0, 0, 0,
        )

    @always_inline
    def add(mut self, i: UInt32, j: UInt32):
        """Orders a pair: the awake dynamic body first, the lower index first when both are."""
        var ri = self.role[unsafe_offset=Int(i)] & ROLE_PAIR
        var rj = self.role[unsafe_offset=Int(j)] & ROLE_PAIR
        if (ri | rj) != ROLE_PAIR:
            return
        var i_first: Bool
        if ri == ROLE_PAIR and rj == ROLE_PAIR:
            i_first = i < j
        elif ri == ROLE_PAIR or rj == ROLE_PAIR:
            i_first = ri == ROLE_PAIR
        else:
            i_first = (ri & ROLE_DYNAMIC) != 0
        self.push(i if i_first else j, j if i_first else i, (ri & rj & ROLE_DYNAMIC) != 0)

    @always_inline
    def push(mut self, a: UInt32, b: UInt32, both_dynamic: Bool):
        if (
            (self.layers[unsafe_offset=Int(a)] & self.mask[unsafe_offset=Int(b)]) == 0
            or (self.layers[unsafe_offset=Int(b)] & self.mask[unsafe_offset=Int(a)]) == 0
        ):
            return
        var at = self.count
        if at < self.cap:
            self.count += 1
        else:
            self.dropped += 1
            at = -1 if both_dynamic else self._victim()
            if at < 0:
                return
        self.pairs[unsafe_offset=at] = (UInt64(a) << 32) | UInt64(b)

    def _victim(mut self) -> Int:
        """Next pair of two dynamic bodies, or -1. Each entry is looked at once per sweep."""
        while self.next_victim < self.cap:
            var at = self.next_victim
            var key = self.pairs[unsafe_offset=at]
            self.next_victim += 1
            var both = self.role[unsafe_offset=Int(key >> 32)] & self.role[unsafe_offset=Int(key & 0xFFFFFFFF)]
            if (both & ROLE_DYNAMIC) != 0:
                return at
        return -1


@fieldwise_init
struct _SweepAxes(TrivialRegisterPassable):
    """Axis choice and the monotone map from coordinates to cells and strips."""
    var sweep: Int
    var strip: Int
    var sweep_lo: Float32
    var cells_per_unit: Float32
    var strip_lo: Float32
    var strips_per_unit: Float32
    var strips: Int

    @always_inline
    def cell(self, v: Float32) -> UInt32:
        return UInt32(min(max((v - self.sweep_lo) * self.cells_per_unit, Float32(0.0)), LAST_CELL))

    @always_inline
    def strip_of(self, v: Float32) -> Int:
        return Int(min(max((v - self.strip_lo) * self.strips_per_unit, Float32(0.0)), Float32(self.strips - 1)))


@fieldwise_init
struct _Run(TrivialRegisterPassable):
    """One sorted run of bodies, `[first, first + count)` in the scratch columns, and its reach.

    `strip_starts` holds the first entry of each strip. `reach_*` is the widest body of the run:
    how far before a box a scan has to start to see every body that extends into it.
    """
    var first: Int
    var count: Int
    var reach_sweep: Float32
    var reach_strip: Float32


comptime StripTable = Array[Int32, MAX_STRIPS + 1]


@always_inline
def _scan_from(lower: Float32, reach: Float32) -> Float32:
    """Lowest bound a body can have and still extend to `lower`, rounded down."""
    return lower - reach - (abs(lower) + reach) * Float32(1e-6)


def _assign_roles[fast: Bool](world: PhysicsWorld, mut present: Int, mut moving: Int):
    """Roles for the contact pairs, or with `fast` for the pairs of marked bodies with fixed ones:
    there the marked bodies move and the dynamic side is played by the fixed ones."""
    var flags = world.u32_col(world.off_flags)
    var shape = world.u32_col(world.off_shape)
    var role = _scratch_u32(world, COL_ROLE)
    var limit = TileF32(BOUNDS_LIMIT)
    for i in range(0, world.high_water, TILE_WIDTH):
        var f = flags.unsafe_load[width=TILE_WIDTH](i)
        var box = body_bounds_tile(world, i)
        var here = (
            (f & (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER)).eq(BODY_FLAG_ALIVE)
            & shape.unsafe_load[width=TILE_WIDTH](i).ne(SHAPE_PLANE)
            & (abs(box.min_x) + abs(box.max_x)).lt(limit)
            & (abs(box.min_y) + abs(box.max_y)).lt(limit)
            & (abs(box.min_z) + abs(box.max_z)).lt(limit)
        )
        var dyn = (f & BODY_FLAG_DYNAMIC).ne(0)
        var moves: TileBool
        comptime if fast:
            dyn = ~dyn
            moves = world.u32_col(world.arrays.mark).unsafe_load[width=TILE_WIDTH](i).ne(0)
            here = here & (dyn | moves)
        else:
            moves = moving_lanes(world, i)
        var r = (
            TileU32(ROLE_PRESENT)
            | dyn.select(TileU32(ROLE_DYNAMIC), TileU32(0))
            | moves.select(TileU32(ROLE_MOVES), TileU32(0))
        )
        role.unsafe_store[width=TILE_WIDTH](i, here.select(r, TileU32(0)))
        present += Int(here.select(TileU32(1), TileU32(0)).reduce_add())
        moving += Int((here & moves).select(TileU32(1), TileU32(0)).reduce_add())


def _pairs_with_planes(world: PhysicsWorld, mut out: _PairWriter):
    """Dynamic bodies whose bounds reach under a plane. One of the two has to move."""
    var flags = world.u32_col(world.off_flags)
    var kinds = BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_TRIGGER
    var half = TileF32(0.5)
    for p in range(world.plane_count):
        var b = Int(world.u32_col(world.off_planes)[unsafe_offset=p])
        if (flags[unsafe_offset=b] & BODY_FLAG_TRIGGER) != 0:
            continue
        var rest = BODY_FLAG_SLEEPING if not is_driven(world, b) else UInt32(0)
        var nx = world.f32_col(world.off_hx)[unsafe_offset=b]
        var ny = world.f32_col(world.off_hy)[unsafe_offset=b]
        var nz = world.f32_col(world.off_hz)[unsafe_offset=b]
        var offset = (
            nx * world.f32_col(world.off_px)[unsafe_offset=b]
            + ny * world.f32_col(world.off_py)[unsafe_offset=b]
            + nz * world.f32_col(world.off_pz)[unsafe_offset=b]
        )
        for i in range(0, world.high_water, TILE_WIDTH):
            var f = flags.unsafe_load[width=TILE_WIDTH](i)
            var near = (f & (kinds | rest)).eq(BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)
            if not near.reduce_or():
                continue
            var box = body_bounds_tile(world, i)
            var height = (
                (box.min_x + box.max_x) * (half * nx) + (box.min_y + box.max_y) * (half * ny)
                + (box.min_z + box.max_z) * (half * nz)
            )
            var reach = (
                (box.max_x - box.min_x) * (half * abs(nx)) + (box.max_y - box.min_y) * (half * abs(ny))
                + (box.max_z - box.min_z) * (half * abs(nz))
            )
            # Written so that bounds that are not finite stay near.
            var bits = pack_bits(near & ~(height - reach).gt(offset))
            while bits != 0:
                out.push(UInt32(i + Int(count_trailing_zeros(bits))), UInt32(b), False)
                bits &= bits - 1


def _pairs_by_scan(world: PhysicsWorld, mut out: _PairWriter):
    """Tests every moving body against every body: the cheapest way when few move."""
    var role = _scratch_u32(world, COL_ROLE)
    for i in range(world.high_water):
        var ri = role[unsafe_offset=i]
        if (ri & ROLE_MOVES) == 0:
            continue
        # What the other body must bring for the pair to count.
        var needs = TileU32(ROLE_PRESENT | (ROLE_PAIR & ~ri))
        var box = AabbTile(
            TileF32(world.f32_col(world.off_min_x)[unsafe_offset=i]),
            TileF32(world.f32_col(world.off_min_y)[unsafe_offset=i]),
            TileF32(world.f32_col(world.off_min_z)[unsafe_offset=i]),
            TileF32(world.f32_col(world.off_max_x)[unsafe_offset=i]),
            TileF32(world.f32_col(world.off_max_y)[unsafe_offset=i]),
            TileF32(world.f32_col(world.off_max_z)[unsafe_offset=i]),
        )
        for base in range(0, world.high_water, TILE_WIDTH):
            var rj = role.unsafe_load[width=TILE_WIDTH](base)
            var hit = aabb_overlap_tile(box, body_bounds_tile(world, base)) & (rj & needs).eq(needs)
            if not hit.reduce_or():
                continue
            # Two moving bodies meet once, from the lower index.
            hit = hit & ((rj & ROLE_MOVES).eq(0) | (LANES + UInt32(base)).gt(UInt32(i)))
            var bits = pack_bits(hit)
            while bits != 0:
                out.add(UInt32(i), UInt32(base) + UInt32(count_trailing_zeros(bits)))
                bits &= bits - 1


def _choose_axes(world: PhysicsWorld, present: Int, mut moving_wide: Int, mut wide: Int) -> _SweepAxes:
    """Picks the axes with the most room between bodies and marks the bodies too wide to sort."""
    var role = _scratch_u32(world, COL_ROLE)
    var size = Array[Float32, 3](fill=Float32(0.0))
    var mean = Array[Float32, 3](fill=Float32(0.0))
    var deviation = Array[Float32, 3](fill=Float32(0.0))
    var room = Array[Float32, 3](fill=Float32(0.0))
    for axis in range(3):
        var lo = _min_col(world, axis)
        var hi = _max_col(world, axis)
        var origin = TileF32(0.0)
        for i in range(world.high_water):
            if (role[unsafe_offset=i] & ROLE_MOVES) != 0:
                origin = TileF32(lo[unsafe_offset=i])  # Keeps the squares small far from zero
                break
        var sum_size = TileF32(0.0)
        var sum_pos = TileF32(0.0)
        var sum_sq = TileF32(0.0)
        var movers = TileF32(0.0)
        for i in range(0, world.high_water, TILE_WIDTH):
            var r = role.unsafe_load[width=TILE_WIDTH](i)
            var here = (r & ROLE_PRESENT).ne(0)
            var moves = (r & ROLE_MOVES).ne(0)
            var a = lo.unsafe_load[width=TILE_WIDTH](i)
            var p = moves.select(a - origin, TileF32(0.0))
            sum_size += here.select(hi.unsafe_load[width=TILE_WIDTH](i) - a, TileF32(0.0))
            sum_pos += p
            sum_sq += p * p
            movers += moves.select(TileF32(1.0), TileF32(0.0))
        var n = movers.reduce_add()
        var m = sum_pos.reduce_add() / n
        size[axis] = max(sum_size.reduce_add() / Float32(present), Float32(1e-20))
        mean[axis] = origin[0] + m
        deviation[axis] = sqrt(max(sum_sq.reduce_add() / n - m * m, Float32(0.0)))
        room[axis] = deviation[axis] / size[axis]

    var sweep = 0 if room[0] >= room[1] and room[0] >= room[2] else (1 if room[1] >= room[2] else 2)
    var u = (sweep + 1) % 3
    var v = (sweep + 2) % 3
    var strip = u if room[u] >= room[v] else v

    var wide_sweep = TileF32(size[sweep] * WIDE_FACTOR)
    var wide_strip = TileF32(size[strip] * WIDE_FACTOR)
    var lo_col = _min_col(world, sweep)
    var hi_col = _max_col(world, sweep)
    var lo_strip = _min_col(world, strip)
    var hi_strip = _max_col(world, strip)
    var first = TileF32(3.4e38)
    var last = TileF32(-3.4e38)
    for i in range(0, world.high_water, TILE_WIDTH):
        var r = role.unsafe_load[width=TILE_WIDTH](i)
        var here = (r & ROLE_PRESENT).ne(0)
        var a = lo_col.unsafe_load[width=TILE_WIDTH](i)
        var big = here & (
            (hi_col.unsafe_load[width=TILE_WIDTH](i) - a).gt(wide_sweep)
            | (hi_strip.unsafe_load[width=TILE_WIDTH](i) - lo_strip.unsafe_load[width=TILE_WIDTH](i)).gt(wide_strip)
        )
        var sorted = here & ~big
        first = min(first, sorted.select(a, TileF32(3.4e38)))
        last = max(last, sorted.select(a, TileF32(-3.4e38)))
        role.unsafe_store[width=TILE_WIDTH](i, r | big.select(TileU32(ROLE_WIDE), TileU32(0)))
        wide += Int(big.select(TileU32(1), TileU32(0)).reduce_add())
        moving_wide += Int((big & (r & ROLE_MOVES).ne(0)).select(TileU32(1), TileU32(0)).reduce_add())

    # Strips three bodies wide over the bulk of the moving ones; the ends absorb the outliers.
    var sweep_lo = first.reduce_min()
    var span = last.reduce_max() - sweep_lo
    var half = deviation[strip] * Float32(3.0)
    var width = max(size[strip] * Float32(3.0), half * Float32(2.0) / Float32(MAX_STRIPS))
    return _SweepAxes(
        sweep, strip,
        sweep_lo, LAST_CELL / max(span, Float32(1e-20)),
        mean[strip] - half, Float32(1.0) / width,
        min(Int(half * Float32(2.0) / width) + 1, MAX_STRIPS),
    )


def _sort_run(world: PhysicsWorld, first: Int, count: Int):
    """Three-pass radix sort of (key, body), from the alternate columns into the main ones."""
    comptime BINS = 1 << KEY_DIGIT
    var starts = Array[UInt32, 3 * BINS](fill=UInt32(0))
    var key_in = _scratch_u32(world, COL_KEY_ALT)
    var body_in = _scratch_u32(world, COL_BODY_ALT)
    var key_out = _scratch_u32(world, COL_KEY)
    var body_out = _scratch_u32(world, COL_BODY)
    for j in range(first, first + count):
        var k = Int(key_in[unsafe_offset=j])
        starts[k & (BINS - 1)] += 1
        starts[BINS + ((k >> KEY_DIGIT) & (BINS - 1))] += 1
        starts[2 * BINS + (k >> (2 * KEY_DIGIT))] += 1
    for p in range(3):
        var at = UInt32(first)
        for b in range(p * BINS, (p + 1) * BINS):
            var c = starts[b]
            starts[b] = at
            at += c
        for j in range(first, first + count):
            var k = key_in[unsafe_offset=j]
            var b = p * BINS + (Int(k >> UInt32(p * KEY_DIGIT)) & (BINS - 1))
            var at_b = Int(starts[b])
            starts[b] += 1
            key_out[unsafe_offset=at_b] = k
            body_out[unsafe_offset=at_b] = body_in[unsafe_offset=j]
        swap(key_in, key_out)
        swap(body_in, body_out)


def _fill_run(world: PhysicsWorld, axes: _SweepAxes, first: Int, count: Int, mut starts: StripTable) -> _Run:
    """Copies the bounds of a sorted run into contiguous columns and indexes its strips."""
    var body = _scratch_u32(world, COL_BODY)
    var key = _scratch_u32(world, COL_KEY)
    var other = 3 - axes.sweep - axes.strip
    var reach = Array[Float32, 2](fill=Float32(0.0))
    for c in range(3):
        var axis = axes.sweep if c == 0 else (axes.strip if c == 1 else other)
        var lo = _min_col(world, axis)
        var hi = _max_col(world, axis)
        var lo_out = _scratch_f32(world, 2 * c)
        var hi_out = _scratch_f32(world, 2 * c + 1)
        var widest = Float32(0.0)
        for j in range(first, first + count):
            var i = Int(body[unsafe_offset=j])
            var a = lo[unsafe_offset=i]
            var b = hi[unsafe_offset=i]
            lo_out[unsafe_offset=j] = a
            hi_out[unsafe_offset=j] = b
            widest = max(widest, b - a)
        if c < 2:
            reach[c] = widest
    var j = first
    for s in range(axes.strips):
        while j < first + count and Int(key[unsafe_offset=j] >> UInt32(CELL_BITS)) < s:
            j += 1
        starts[s] = Int32(j)
    starts[axes.strips] = Int32(first + count)
    return _Run(first, count, reach[0], reach[1])


@fieldwise_init
struct _Box(TrivialRegisterPassable):
    """Bounds of one body in sweep, strip and remaining axis order."""
    var lo_sweep: Float32
    var hi_sweep: Float32
    var lo_strip: Float32
    var hi_strip: Float32
    var lo_other: Float32
    var hi_other: Float32


@always_inline
def _scan(world: PhysicsWorld, box: _Box, body: UInt32, start: Int, end: Int, last_key: UInt32, mut out: _PairWriter):
    """Tests the sorted entries `[start, end)` up to `last_key` against one box."""
    var key = _scratch_u32(world, COL_KEY)
    var bodies = _scratch_u32(world, COL_BODY)
    var awake = (out.role[unsafe_offset=Int(body)] & ROLE_PAIR) == ROLE_PAIR
    var layers = out.layers[unsafe_offset=Int(body)]
    var mask = out.mask[unsafe_offset=Int(body)]
    var j = start
    while j < end:
        var hit = (
            _scratch_f32(world, 0).unsafe_load[width=TILE_WIDTH](j).le(TileF32(box.hi_sweep))
            & _scratch_f32(world, 1).unsafe_load[width=TILE_WIDTH](j).ge(TileF32(box.lo_sweep))
            & _scratch_f32(world, 2).unsafe_load[width=TILE_WIDTH](j).le(TileF32(box.hi_strip))
            & _scratch_f32(world, 3).unsafe_load[width=TILE_WIDTH](j).ge(TileF32(box.lo_strip))
            & _scratch_f32(world, 4).unsafe_load[width=TILE_WIDTH](j).le(TileF32(box.hi_other))
            & _scratch_f32(world, 5).unsafe_load[width=TILE_WIDTH](j).ge(TileF32(box.lo_other))
        )
        var bits = pack_bits(hit)
        if end - j < TILE_WIDTH:
            bits &= (UInt8(1) << UInt8(end - j)) - 1
        while bits != 0:
            var other = bodies[unsafe_offset=j + Int(count_trailing_zeros(bits))]
            bits &= bits - 1
            if awake and (out.role[unsafe_offset=Int(other)] & ROLE_PAIR) == ROLE_PAIR and out.count < out.cap:
                # Two awake bodies, as in most pairs of a pile. The slot is written first and kept if their layers meet.
                out.pairs[unsafe_offset=out.count] = (UInt64(min(body, other)) << 32) | UInt64(max(body, other))
                out.count += Int(
                    (layers & out.mask[unsafe_offset=Int(other)]) != 0 and (out.layers[unsafe_offset=Int(other)] & mask) != 0
                )
            else:
                out.add(body, other)
        j += TILE_WIDTH
        if j <= end and key[unsafe_offset=j - 1] > last_key:
            return


@always_inline
def _box_at(world: PhysicsWorld, j: Int) -> _Box:
    return _Box(
        _scratch_f32(world, 0)[unsafe_offset=j], _scratch_f32(world, 1)[unsafe_offset=j],
        _scratch_f32(world, 2)[unsafe_offset=j], _scratch_f32(world, 3)[unsafe_offset=j],
        _scratch_f32(world, 4)[unsafe_offset=j], _scratch_f32(world, 5)[unsafe_offset=j],
    )


def _sweep_runs(
    world: PhysicsWorld, axes: _SweepAxes,
    movers: _Run, mover_strips: StripTable, still: _Run, still_strips: StripTable,
    mut out: _PairWriter,
):
    """Moving bodies against each other and against the still ones, strip by strip."""
    var key = _scratch_u32(world, COL_KEY)
    var body = _scratch_u32(world, COL_BODY)
    var mover_at = StripTable(fill=Int32(0))
    var still_at = StripTable(fill=Int32(0))
    var strip = -1
    var lowest = Float32(0.0)
    var lower = _scratch_f32(world, 0)
    for i in range(movers.first, movers.first + movers.count):
        var s = Int(key[unsafe_offset=i] >> UInt32(CELL_BITS))
        if s != strip:
            # Within a strip the cells only grow, so the scan starts only move forward.
            strip = s
            mover_at = mover_strips.copy()
            still_at = still_strips.copy()
        if i == movers.first or key[unsafe_offset=i] != key[unsafe_offset=i - 1]:
            # The bodies of one cell are in no order: they all scan from the lowest of them.
            lowest = lower[unsafe_offset=i]
            var j = i + 1
            while j < movers.first + movers.count and key[unsafe_offset=j] == key[unsafe_offset=i]:
                lowest = min(lowest, lower[unsafe_offset=j])
                j += 1
        var box = _box_at(world, i)
        var id = body[unsafe_offset=i]
        var last = axes.cell(box.hi_sweep)
        var top = axes.strip_of(box.hi_strip)
        _scan(world, box, id, i + 1, Int(mover_strips[s + 1]), (UInt32(s) << UInt32(CELL_BITS)) | last, out)
        var from_cell = axes.cell(_scan_from(lowest, movers.reach_sweep))
        for t in range(s + 1, top + 1):
            var base = UInt32(t) << UInt32(CELL_BITS)
            var at = Int(mover_at[t])
            var end = Int(mover_strips[t + 1])
            while at < end and key[unsafe_offset=at] < (base | from_cell):
                at += 1
            mover_at[t] = Int32(at)
            _scan(world, box, id, at, end, base | last, out)
        if still.count == 0:
            continue
        from_cell = axes.cell(_scan_from(lowest, still.reach_sweep))
        for t in range(axes.strip_of(_scan_from(box.lo_strip, still.reach_strip)), top + 1):
            var base = UInt32(t) << UInt32(CELL_BITS)
            var at = Int(still_at[t])
            var end = Int(still_strips[t + 1])
            while at < end and key[unsafe_offset=at] < (base | from_cell):
                at += 1
            still_at[t] = Int32(at)
            _scan(world, box, id, at, end, base | last, out)


@fieldwise_init
struct _SweepWork(Movable):
    """A sweep cut into chunks of whole strips, for the threads of a step to share. It lies at the start of
    `arrays.pairs_tmp`, which is free until the pairs are sorted, and the pairs of the chunks follow it."""
    var axes: _SweepAxes
    var movers: _Run
    var still: _Run
    var mover_strips: StripTable
    var still_strips: StripTable
    var room: Int                           # Pairs a chunk can store for each of its movers
    var starts: Array[Int32, MAX_JOBS + 1]  # First mover of each chunk, where the one before ends
    var counts: Array[Int32, MAX_JOBS]      # Pairs each chunk stored


comptime SWEEP_WORK_BYTES: Int = _align64(size_of[_SweepWork]())


@always_inline
def _sweep_work(world: PhysicsWorld) -> Pointer[_SweepWork, MutUntrackedOrigin]:
    return world.u64_col(world.arrays.pairs_tmp).unsafe_bitcast[_SweepWork]()


@always_inline
def _chunk_pairs(world: PhysicsWorld, slot: Int) -> Pointer[UInt64, MutUntrackedOrigin]:
    return world.u64_col(world.arrays.pairs_tmp + SWEEP_WORK_BYTES + slot * 8)


def _sweep_chunk(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Stores the pairs of some chunks and returns how many there are. A chunk without room for all of its own
    counts as more than `arrays.pairs` takes."""
    ref work = _sweep_work(world)[]
    var found = 0
    for c in range(begin, end):
        var first = Int(work.starts[c])
        var count = Int(work.starts[c + 1]) - first
        var out = _PairWriter.into(world, _chunk_pairs(world, first * work.room), count * work.room)
        _sweep_runs(
            world, work.axes, _Run(first, count, work.movers.reach_sweep, work.movers.reach_strip), work.mover_strips,
            work.still, work.still_strips, out,
        )
        work.counts[c] = Int32(out.count)
        found += out.count if out.dropped == 0 else world.arrays.pair_cap + 1
    return found


def _sweep_on_crew(
    crew: CrewPtr, world: PhysicsWorld, axes: _SweepAxes,
    movers: _Run, mover_strips: StripTable, still: _Run, still_strips: StripTable,
    mut out: _PairWriter,
) -> Bool:
    """Runs `_sweep_runs` on the threads of a step. A sweep starts its scans over at every strip, so chunks of whole
    strips, joined in order, leave in `out` what a single one would. Returns False with `out` as it was if the movers
    are few or lie in one strip, or if a pair finds no room: which ones to drop depends on the order of all."""
    var jobs = (movers.count + world.arrays.patch_count) // BODIES_PER_JOB
    if movers.count < SPLIT_FROM or not can_share(crew, jobs):
        return False
    var room = (world.arrays.pair_cap - SWEEP_WORK_BYTES // 8) // movers.count
    var starts = Array[Int32, MAX_JOBS + 1](fill=Int32(0))
    var chunks = 0
    for s in range(axes.strips):
        var first = Int(starts[chunks])
        var size = Int(mover_strips[s + 1]) - first
        # A chunk ends with the strip that gives it an even share of the movers left.
        if size > 0 and size * (MAX_JOBS - chunks) >= movers.count - first:
            chunks += 1
            starts[chunks] = mover_strips[s + 1]
    if chunks < 2 or room < 1:
        return False
    var work = _sweep_work(world)
    work[] = _SweepWork(
        axes, movers, still, mover_strips.copy(), still_strips.copy(), room, starts^, Array[Int32, MAX_JOBS](fill=Int32(0))
    )
    if out.count + run_loop[_sweep_chunk](crew, world, chunks, 1, LoopArgs.of(), jobs) > out.cap:
        return False
    for c in range(chunks):
        var pairs = _chunk_pairs(world, Int(work[].starts[c]) * room)
        var dest = out.pairs.unsafe_offset(out.count)
        for i in range(Int(work[].counts[c])):
            dest[unsafe_offset=i] = pairs[unsafe_offset=i]
        out.count += Int(work[].counts[c])
    return True


def _query_run(
    world: PhysicsWorld, axes: _SweepAxes, box: _Box, id: UInt32, run: _Run, strips: StripTable, mut out: _PairWriter
):
    """Reports the bodies of a sorted run that overlap one wide box."""
    var key = _scratch_u32(world, COL_KEY)
    var from_cell = axes.cell(_scan_from(box.lo_sweep, run.reach_sweep))
    var last = axes.cell(box.hi_sweep)
    for t in range(axes.strip_of(_scan_from(box.lo_strip, run.reach_strip)), axes.strip_of(box.hi_strip) + 1):
        var base = UInt32(t) << UInt32(CELL_BITS)
        var lo = Int(strips[t])
        var end = Int(strips[t + 1])
        var hi = end
        while lo < hi:
            var mid = (lo + hi) >> 1
            if key[unsafe_offset=mid] < (base | from_cell):
                lo = mid + 1
            else:
                hi = mid
        _scan(world, box, id, lo, end, base | last, out)


def _pairs_by_strips(world: PhysicsWorld, present: Int, moving: Int, crew: Optional[CrewPtr], mut out: _PairWriter):
    var role = _scratch_u32(world, COL_ROLE)
    var moving_wide = 0
    var wide = 0
    var axes = _choose_axes(world, present, moving_wide, wide)
    var mover_count = moving - moving_wide
    var still_count = present - moving - (wide - moving_wide)

    var key = _scratch_u32(world, COL_KEY_ALT)
    var body = _scratch_u32(world, COL_BODY_ALT)
    var lo_sweep = _min_col(world, axes.sweep)
    var lo_strip = _min_col(world, axes.strip)
    var next_mover = 0
    var next_still = mover_count
    var next_wide = mover_count + still_count
    var wide_first = next_wide
    for i in range(world.high_water):
        var r = role[unsafe_offset=i]
        if r == 0:
            continue
        if (r & ROLE_WIDE) != 0:
            _scratch_u32(world, COL_BODY)[unsafe_offset=next_wide] = UInt32(i)
            next_wide += 1
            continue
        var at: Int
        if (r & ROLE_MOVES) != 0:
            at = next_mover
            next_mover += 1
        else:
            at = next_still
            next_still += 1
        var strip = UInt32(axes.strip_of(lo_strip[unsafe_offset=i]))
        key[unsafe_offset=at] = (strip << UInt32(CELL_BITS)) | axes.cell(lo_sweep[unsafe_offset=i])
        body[unsafe_offset=at] = UInt32(i)

    _sort_run(world, 0, mover_count)
    _sort_run(world, mover_count, still_count)
    var mover_strips = StripTable(fill=Int32(0))
    var still_strips = StripTable(fill=Int32(0))
    var movers = _fill_run(world, axes, 0, mover_count, mover_strips)
    var still = _fill_run(world, axes, mover_count, still_count, still_strips)
    if not crew or not _sweep_on_crew(crew.value(), world, axes, movers, mover_strips, still, still_strips, out):
        _sweep_runs(world, axes, movers, mover_strips, still, still_strips, out)

    # Wide bodies are few: each one queries the runs, and the wide ones meet pair by pair.
    var other = 3 - axes.sweep - axes.strip
    var wide_body = _scratch_u32(world, COL_BODY)
    for w in range(wide_first, next_wide):
        var i = Int(wide_body[unsafe_offset=w])
        var box = _Box(
            _min_col(world, axes.sweep)[unsafe_offset=i], _max_col(world, axes.sweep)[unsafe_offset=i],
            _min_col(world, axes.strip)[unsafe_offset=i], _max_col(world, axes.strip)[unsafe_offset=i],
            _min_col(world, other)[unsafe_offset=i], _max_col(world, other)[unsafe_offset=i],
        )
        _query_run(world, axes, box, UInt32(i), movers, mover_strips, out)
        var moves = (role[unsafe_offset=i] & ROLE_MOVES) != 0
        if moves:
            _query_run(world, axes, box, UInt32(i), still, still_strips, out)
        for w2 in range(w + 1, next_wide):
            var j = Int(wide_body[unsafe_offset=w2])
            if (
                box.lo_sweep <= _max_col(world, axes.sweep)[unsafe_offset=j]
                and box.hi_sweep >= _min_col(world, axes.sweep)[unsafe_offset=j]
                and box.lo_strip <= _max_col(world, axes.strip)[unsafe_offset=j]
                and box.hi_strip >= _min_col(world, axes.strip)[unsafe_offset=j]
                and box.lo_other <= _max_col(world, other)[unsafe_offset=j]
                and box.hi_other >= _min_col(world, other)[unsafe_offset=j]
            ):
                out.add(UInt32(i), UInt32(j))


def sort_pairs(world: PhysicsWorld, count: Int):
    """Sorts the pair keys: insertion for a handful, else radix over the digits a body index uses."""
    var a = world.u64_col(world.arrays.pairs)
    if count <= 32:
        for i in range(1, count):
            var k = a[unsafe_offset=i]
            var j = i - 1
            while j >= 0 and a[unsafe_offset=j] > k:
                a[unsafe_offset=j + 1] = a[unsafe_offset=j]
                j -= 1
            a[unsafe_offset=j + 1] = k
        return
    comptime BINS = 1 << PAIR_DIGIT
    var b = world.u64_col(world.arrays.pairs_tmp)
    var digits = 1
    while (world.high_water - 1) >> (digits * PAIR_DIGIT) != 0:
        digits += 1
    # Low word, then high word: an even number of passes, so the result ends in `pairs`.
    for p in range(2 * digits):
        var shift = UInt64(p * PAIR_DIGIT) if p < digits else UInt64(32 + (p - digits) * PAIR_DIGIT)
        var starts = Array[UInt32, BINS](fill=UInt32(0))
        for i in range(count):
            starts[Int((a[unsafe_offset=i] >> shift) & UInt64(BINS - 1))] += 1
        var at = UInt32(0)
        for d in range(BINS):
            var c = starts[d]
            starts[d] = at
            at += c
        for i in range(count):
            var k = a[unsafe_offset=i]
            var d = Int((k >> shift) & UInt64(BINS - 1))
            b[unsafe_offset=Int(starts[d])] = k
            starts[d] += 1
        swap(a, b)


def _sweep[fast: Bool](world: PhysicsWorld, mut dropped: UInt32, crew: Optional[CrewPtr]) -> Int:
    var present = 0
    var moving = 0
    _assign_roles[fast](world, present, moving)
    var out = _PairWriter.into(world, world.u64_col(world.arrays.pairs), world.arrays.pair_cap)
    comptime if not fast:
        _pairs_with_planes(world, out)
    # Sorting costs about a hundred tests per body. Below that, scanning is cheaper.
    if moving * world.high_water <= 104 * present + 32768:
        _pairs_by_scan(world, out)
    else:
        _pairs_by_strips(world, present, moving, crew, out)
    dropped += out.dropped
    return out.count


def sweep_pairs(world: PhysicsWorld, mut dropped: UInt32, crew: Optional[CrewPtr] = None) -> Int:
    """Writes the overlapping pairs to `arrays.pairs` as `a << 32 | b`, each of them once, for `sort_pairs`.

    The bounds columns decide the overlap (touching counts). A pair needs a dynamic body and a
    moving one: awake dynamic, or kinematic with a velocity. `a` is the awake dynamic body, the
    lower index when both are, and the sleeping body when a kinematic one approaches it. `b` may
    be a plane. Triggers and bodies whose layers do not meet take no part. Pairs that do not fit are
    counted in `dropped`. The threads of a crew find and drop the same ones as one alone.
    """
    return _sweep[False](world, dropped, crew)


def find_fast_pairs(world: PhysicsWorld, mut dropped: UInt32) -> Int:
    """Writes the overlapping pairs of a static or kinematic body `a` with a body `b` whose
    `arrays.mark` is set, in the format of `sweep_pairs` but sorted and without planes."""
    var count = _sweep[True](world, dropped, None)
    sort_pairs(world, count)
    return count
