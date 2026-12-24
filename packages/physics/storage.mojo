"""Byte layout of the solver arrays that follow the body columns in the world slab."""

from std.sys import size_of
from math.vec import TILE_WIDTH
from .contact import ContactPatch

comptime PAIRS_PER_BODY: Int = 16   # Candidate pairs out of the sweep; a solid block of boxes has 13
comptime PATCHES_PER_BODY: Int = 6  # Contact patches kept by the solver; packed equal spheres have 6

comptime CONTACT_COLORS: Int = 23    # Body-disjoint batches; bodies with more contacts overflow
comptime CONTACT_TILE_ROWS: Int = 100  # 8-lane rows of one contact tile (see contact_solver.mojo)
comptime ARM_ROWS: Int = 4           # 8-lane rows of one point in `cache_a` while the solver runs
comptime STATE_FLOATS: Int = 32      # Four 8-float rows per solver body (see dynamics.mojo)
comptime STATE_DQW: Int = 15         # w of the turn since the start of the step
comptime STATE_QW: Int = 27          # w of the current orientation
comptime SWEEP_COLUMNS: Int = 15     # 4-byte columns per body: the first 11 belong to the broadphase
comptime COL_REACH: Int = 11         # How far the surface of a body can move in this step
comptime COL_START: Int = 12         # x, y, z of its position at the start of the step


@always_inline
def _align64(v: Int) -> Int:
    return (v + 63) & ~63


@fieldwise_init
struct SolverArrays(TrivialRegisterPassable):
    """Offsets from the slab base, capacities, and the bookkeeping of the contact cache."""

    var pair_cap: Int
    var patch_cap: Int
    var table_mask: Int

    var state: Int     # (capacity + 1) solver bodies; the last one is massless and never moves
    var mark: Int      # u32 per body: contact colors in use, nonzero for constrained bodies
    var island: Int    # u32 per body: union-find parent, and the island root while asleep
    var active: Int    # u32 list of the constrained bodies of this step, in whole tiles (see tree_order.mojo)
    var pairs: Int     # u64 candidate pairs, body_a << 32 | body_b
    var pairs_tmp: Int
    var sweep: Int     # SWEEP_COLUMNS 4-byte columns of (capacity + 8)
    var cache_a: Int   # Patches of the last two steps, swapped every step
    var cache_b: Int
    var frozen: Int    # Patches of sleeping islands
    var table: Int     # u32 open-addressing table from pair to patch
    var tiles: Int     # W = 8 contact tiles

    var patch_count: Int   # Patches of the last step, in `cache_a`
    var frozen_count: Int
    var thaw: Bool         # A sleeping island was woken since the last step
    var last_h: Float32    # Substep length the cached impulses belong to

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, False, 0.0)

    @staticmethod
    def place(capacity: Int, mut cur: Int) -> Self:
        """Assigns every array from byte `cur` on and advances it past the last one."""
        var a = Self.empty()
        a.pair_cap = capacity * PAIRS_PER_BODY
        a.patch_cap = capacity * PATCHES_PER_BODY
        var table = 64
        while table < a.patch_cap * 2:
            table <<= 1
        a.table_mask = table - 1
        var patch_bytes = _align64(a.patch_cap * size_of[ContactPatch]())
        var tile_count = a.patch_cap // TILE_WIDTH + CONTACT_COLORS + 2
        a.state = cur; cur += (capacity + 1) * STATE_FLOATS * 4
        a.mark = cur; cur += _align64((capacity + 1) * 4)
        a.island = cur; cur += _align64((capacity + 1) * 4)
        a.active = cur; cur += _align64((capacity + capacity // 4 + 2 * TILE_WIDTH) * 4)
        a.pairs = cur; cur += _align64(a.pair_cap * 8)
        a.pairs_tmp = cur; cur += _align64(a.pair_cap * 8)
        a.sweep = cur; cur += _align64((capacity + TILE_WIDTH) * 4) * SWEEP_COLUMNS
        a.cache_a = cur; cur += patch_bytes
        a.cache_b = cur; cur += patch_bytes
        a.frozen = cur; cur += patch_bytes
        a.table = cur; cur += _align64(table * 4)
        a.tiles = cur; cur += tile_count * CONTACT_TILE_ROWS * TILE_WIDTH * 4
        return a

    @always_inline
    def forget_contacts(mut self):
        self.patch_count = 0
        self.frozen_count = 0
        self.thaw = False
        self.last_h = 0.0
