"""W = 8 contact solver: sub-stepped soft constraints with warm starting and Coulomb cones.

Patches are colored so that no two of one color share a moving body, then packed into tiles of
eight lanes (see coloring.mojo). A tile holds everything one sweep reads except the body rows and
the arms. It is solved in the axes of its contacts, two tangents and the normal, where most products
with a normal or a tangent vanish. Tiles of contacts with a single point go through point_contact.mojo.
Patches of bodies with more than CONTACT_COLORS contacts go to a last group that is solved lane by lane.
"""

from std.math import sqrt
from std.memory import bitcast
from std.sys import size_of
from math.vec import PI, TILE_WIDTH, TileF32, Vec3Lanes, Vec3Tile
from math.xform import QuatTile, TileBool, TileU32
from .coloring import SERIAL_GROUP, TREE_GROUP, GroupStarts
from .contact import MAX_PATCH_POINTS, ContactPatch
from .contact_common import (
    ARM_A, ARM_CENTERS, ARM_SEP, ARM_TILE_ROWS, CONTACT_DAMPING_RATIO, CONTACT_HERTZ, CONTACT_STIFFNESS_LIMIT,
    MAX_PUSH_SPEED, POINT_ROWS, PT_A, PT_IMPACT_N, PT_IMPACT_T, PT_IMPACT_U, PT_JN, PT_JT, PT_JU, PT_MASS_N,
    PT_MASS_TT, PT_MASS_TU, PT_MASS_UU, PT_REBOUND, PT_SEP, PT_SLIP, PT_SUM, RESTITUTION_THRESHOLD, ROW_A, ROW_APART,
    ROW_B, ROW_COUNT, ROW_FRICTION, ROW_GRAVITY_N, ROW_IA, ROW_IB, ROW_N, ROW_POINTS, ROW_RESTITUTION, ROW_ROUND_A,
    ROW_ROUND_B, ROW_T, ROW_U, Softness, _arms, _Axes, _cone, _get, _get3, _get_inertia, _get_u32, _only, _put, _put3,
    _put_masses, _store_lane, _store_pair, _tile, _turned,
)
from .dynamics import WARM_ERROR, RowBlock, RowLanes, RowPtr, gather_row, scatter_motion, state_row
from .inertia import SymMat3Lanes, SymMat3Tile
from .jobs import TILE_GRAIN, CrewPtr, LoopArgs, LoopBody, run_loop
from .point_contact import is_point_tile, pose_point_tile, solve_point_tile, warm_point_tile
from .storage import ARM_ROWS, CONTACT_COLORS, CONTACT_TILE_ROWS, PATCHES_PER_BODY
from .world import PhysicsWorld


@always_inline
def _normal_turn[W: SIMDLength, //](r: Vec3Lanes[W], i: SymMat3Lanes[W]) -> SIMD[DType.float32, W]:
    """Angular part of n . K . n: r x n = (r.y, -r.x, 0)."""
    return r.y * (i.xx * r.y - i.xy * r.x) + r.x * (i.yy * r.x - i.xy * r.y)


@always_inline
def _turn_by_normal[W: SIMDLength, //](i: SymMat3Lanes[W], r: Vec3Lanes[W], j: SIMD[DType.float32, W]) -> Vec3Lanes[W]:
    """I . (r x n j), without the products with the zero of r x n."""
    var x = r.y * j
    var y = -r.x * j
    return Vec3Lanes(i.xx.fma(x, i.xy * y), i.xy.fma(x, i.yy * y), i.xz.fma(x, i.yz * y))


def _pose_tile(world: PhysicsWorld, tile: Int):
    """Inertia in the axes of the contacts, arms, separations and effective masses of the points at
    the current pose of the bodies."""
    if is_point_tile(world, tile):
        pose_point_tile(world, tile)
        return
    var t = _tile(world, tile)
    var at = _arms(world, tile)
    var arms = _ArmTile.load(world, t)
    var ia = arms.ia
    var ib = arms.ib
    _put3(t, ROW_IA, Vec3Tile(ia.xx, ia.yy, ia.zz))
    _put3(t, ROW_IA + 3, Vec3Tile(ia.xy, ia.xz, ia.yz))
    _put3(t, ROW_IB, Vec3Tile(ib.xx, ib.yy, ib.zz))
    _put3(t, ROW_IB + 3, Vec3Tile(ib.xy, ib.xz, ib.yz))
    _put3(at, ARM_CENTERS, arms.centers)
    var counts = _get_u32(t, ROW_COUNT)
    var zero = TileF32(0.0)
    for k in range(Int(counts.reduce_max())):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, sep = arms.at(t, row)
        var rb = ra - arms.centers
        _put3(at, k * ARM_ROWS + ARM_A, ra)
        _put(at, k * ARM_ROWS + ARM_SEP, sep)
        var used = counts.gt(TileU32(UInt32(k)))
        # u . K . v for the axes: r x t = (0, r.z, -r.y) and r x u = (-r.z, 0, r.x)
        var ta = ia.mul(Vec3Tile(zero, ra.z, -ra.y))
        var tb = ib.mul(Vec3Tile(zero, rb.z, -rb.y))
        var ua = ia.mul(Vec3Tile(-ra.z, zero, ra.x))
        var ub = ib.mul(Vec3Tile(-rb.z, zero, rb.x))
        _put_masses(
            t, row, used, arms.linear + _normal_turn(ra, ia) + _normal_turn(rb, ib),
            arms.linear + (ra.z * ta.y - ra.y * ta.z) + (rb.z * tb.y - rb.y * tb.z),
            arms.linear + (ra.x * ua.z - ra.z * ua.x) + (rb.x * ub.z - rb.z * ub.x),
            (ra.z * ua.y - ra.y * ua.z) + (rb.z * ub.y - rb.y * ub.z),
        )


@fieldwise_init
struct _PairTile[W: SIMDLength](TrivialRegisterPassable):
    """Motion, masses and indices of the body pairs of one tile, or of the two at `t`. Everything but
    the rows `a` and `b` is in the axes of the contacts."""
    var ia_idx: SIMD[DType.uint32, Self.W]
    var ib_idx: SIMD[DType.uint32, Self.W]
    var axes: _Axes[Self.W]
    var a: RowLanes[Self.W]
    var b: RowLanes[Self.W]
    var mass: SIMD[DType.float32, Self.W]  # Sum of the inverse masses
    var v: Vec3Lanes[Self.W]     # Velocity of B relative to A
    var pushed: Vec3Lanes[Self.W]  # Impulse on B so far, and its opposite on A
    var wa: Vec3Lanes[Self.W]
    var wb: Vec3Lanes[Self.W]
    var ia: SymMat3Lanes[Self.W]
    var ib: SymMat3Lanes[Self.W]

    @staticmethod
    @always_inline
    def load(world: PhysicsWorld, t: RowPtr) -> Self:
        var ia_idx = _get_u32[Self.W](t, ROW_A)
        var ib_idx = _get_u32[Self.W](t, ROW_B)
        var a = gather_row(world, ia_idx, 0)
        var b = gather_row(world, ib_idx, 0)
        var axes = _Axes[Self.W].load(t)
        var zero = SIMD[DType.float32, Self.W](0.0)
        return Self(
            ia_idx, ib_idx, axes, a, b, a.d + b.d,
            axes.into(Vec3Lanes(b.a - a.a, b.b - a.b, b.c - a.c)), Vec3Lanes(zero, zero, zero),
            axes.into(Vec3Lanes(a.e, a.f, a.g)), axes.into(Vec3Lanes(b.e, b.f, b.g)),
            _get_inertia[Self.W](t, ROW_IA), _get_inertia[Self.W](t, ROW_IB),
        )

    @always_inline
    def slip(self, ra: Vec3Lanes[Self.W], rb: Vec3Lanes[Self.W]) -> Vec3Lanes[Self.W]:
        return self.v + (self.wb.cross(rb) - self.wa.cross(ra))

    @always_inline
    def push_normal(mut self, ra: Vec3Lanes[Self.W], rb: Vec3Lanes[Self.W], j: SIMD[DType.float32, Self.W]):
        self.pushed.z = self.pushed.z + j
        self.v.z = self.v.z + j * self.mass
        self.wa = self.wa - _turn_by_normal(self.ia, ra, j)
        self.wb = self.wb + _turn_by_normal(self.ib, rb, j)

    @always_inline
    def push_friction(
        mut self, ra: Vec3Lanes[Self.W], rb: Vec3Lanes[Self.W],
        t: SIMD[DType.float32, Self.W], u: SIMD[DType.float32, Self.W],
    ):
        self.pushed.x = self.pushed.x + t
        self.pushed.y = self.pushed.y + u
        self.v.x = self.v.x + t * self.mass
        self.v.y = self.v.y + u * self.mass
        self.wa = self.wa - self.ia.mul(Vec3Lanes(-ra.z * u, ra.z * t, ra.x * u - ra.y * t))
        self.wb = self.wb + self.ib.mul(Vec3Lanes(-rb.z * u, rb.z * t, rb.x * u - rb.y * t))

    @always_inline
    def store[serial: Bool](self, world: PhysicsWorld, lane: Int):
        """Adds what changed to the rows, so that a body nothing pushed keeps its bits."""
        var push = self.axes.out(self.pushed)
        var a = self._moved(self.a, push * -self.a.d, self.wa)
        var b = self._moved(self.b, push * self.b.d, self.wb)
        _store_pair[serial](world, self.ia_idx, self.ib_idx, a, b, lane)

    @always_inline
    def _moved(self, r: RowLanes[Self.W], dv: Vec3Lanes[Self.W], w: Vec3Lanes[Self.W]) -> RowLanes[Self.W]:
        var dw = self.axes.out(w - self.axes.into(Vec3Lanes(r.e, r.f, r.g)))
        return RowLanes(r.a + dv.x, r.b + dv.y, r.c + dv.z, r.d, r.e + dw.x, r.f + dw.y, r.g + dw.z, r.h)


@fieldwise_init
struct _ArmTile(TrivialRegisterPassable):
    """Where the points of eight contacts are at the current pose, in the axes of the contacts.

    Each body carries its own point of a contact, and both arms end at one place, so equal and
    opposite impulses keep the angular momentum of the pair. As the bodies slide, that place stays
    with the one that turns more easily: a ball that crosses a slab keeps its foot under it.
    """
    var apart: Vec3Tile    # From the center of A to that of B when the points were found
    var way: Vec3Tile      # Displacement of B relative to A since then
    var centers: Vec3Tile  # Their sum
    var turn_a: QuatTile
    var turn_b: QuatTile
    var round_a: TileF32
    var round_b: TileF32
    var share: TileF32  # Part of the distance between the two points that the arm of A covers
    var linear: TileF32  # Sum of the inverse masses
    var ia: SymMat3Tile
    var ib: SymMat3Tile

    @staticmethod
    @always_inline
    def load(world: PhysicsWorld, t: RowPtr) -> Self:
        var axes = _Axes[TILE_WIDTH].load(t)
        var a = gather_row(world, _get_u32(t, ROW_A), 1)
        var b = gather_row(world, _get_u32(t, ROW_B), 1)
        var ia = gather_row(world, _get_u32(t, ROW_A), 2)
        var ib = gather_row(world, _get_u32(t, ROW_B), 2)
        var ease_a = ia.a + ia.b + ia.c
        var ease_b = ib.a + ib.b + ib.c
        var ease = ease_a + ease_b
        var qa = axes.into(Vec3Tile(a.e, a.f, a.g))
        var qb = axes.into(Vec3Tile(b.e, b.f, b.g))
        var apart = _get3(t, ROW_APART)
        var way = axes.into(Vec3Tile(b.a - a.a, b.b - a.b, b.c - a.c))
        return Self(
            apart, way, apart + way,
            QuatTile(qa.x, qa.y, qa.z, a.h), QuatTile(qb.x, qb.y, qb.z, b.h),
            _get(t, ROW_ROUND_A), _get(t, ROW_ROUND_B),
            ease_b / ease.gt(TileF32(0.0)).select(ease, TileF32(1.0)), ia.d + ib.d,
            _inertia_in(axes, ia), _inertia_in(axes, ib),
        )

    @always_inline
    def at(self, t: RowPtr, row: Int) -> Tuple[Vec3Tile, TileF32]:
        """Arm of A and separation of the point stored at `row`."""
        var ra = _get3(t, row + PT_A)
        var rb = ra - self.apart
        var s0 = _get(t, row + PT_SEP)
        var half = s0 * TileF32(0.5)
        # The round margin of a sphere or capsule stays on the contact normal while the core turns.
        var moved_a = _turned(self.turn_a, Vec3Tile(ra.x, ra.y, ra.z - (self.round_a + half)))
        var moved_b = _turned(self.turn_b, Vec3Tile(rb.x, rb.y, rb.z + (self.round_b + half)))
        var moved = self.way + moved_b - moved_a
        var gap = Vec3Tile(moved.x, moved.y, moved.z + s0)
        ra = ra + moved_a + gap * self.share
        return (Vec3Tile(ra.x, ra.y, ra.z - half), s0 + moved.z)


@always_inline
def _inertia_in(axes: _Axes[TILE_WIDTH], r: RowBlock) -> SymMat3Tile:
    var i = SymMat3Tile(r.a, r.b, r.c, r.e, r.f, r.g)
    var t = i.mul(axes.t)
    var u = i.mul(axes.u)
    var n = i.mul(axes.n)
    return SymMat3Tile(t.dot(axes.t), u.dot(axes.u), n.dot(axes.n), t.dot(axes.u), t.dot(axes.n), u.dot(axes.n))


@fieldwise_init
struct _EvenPush[W: SIMDLength](TrivialRegisterPassable):
    """One impulse shared by all points of a contact, solved before the points on their own. Taken
    one by one, the first point stops most of a flat landing by itself and tips the box."""
    var count: SIMD[DType.float32, Self.W]
    var arm_a: Vec3Lanes[Self.W]
    var arm_b: Vec3Lanes[Self.W]
    var error: SIMD[DType.float32, Self.W]  # Sum of what each point wants its speed to change by
    var give: SIMD[DType.float32, Self.W]   # Sum of the softness of the points
    var least: SIMD[DType.float32, Self.W]

    @staticmethod
    @always_inline
    def empty() -> Self:
        var zero = SIMD[DType.float32, Self.W](0.0)
        var none = Vec3Lanes[Self.W](zero, zero, zero)
        return Self(zero, none, none, zero, zero, 3.0e38)

    @always_inline
    def add(
        mut self, used: SIMD[DType.bool, Self.W], ra: Vec3Lanes[Self.W], rb: Vec3Lanes[Self.W],
        jn: SIMD[DType.float32, Self.W], bias: SIMD[DType.float32, Self.W], give: SIMD[DType.float32, Self.W],
    ):
        var share = used.select(SIMD[DType.float32, Self.W](1.0), SIMD[DType.float32, Self.W](0.0))
        self.count = self.count + share
        self.arm_a = self.arm_a + ra * share
        self.arm_b = self.arm_b + rb * share
        self.error = self.error + used.select(bias + give * jn, SIMD[DType.float32, Self.W](0.0))
        self.give = self.give + used.select(give, SIMD[DType.float32, Self.W](0.0))
        self.least = used.select(min(self.least, jn), self.least)

    @always_inline
    def apply(self, mut pair: _PairTile[Self.W], on: SIMD[DType.bool, Self.W]) -> SIMD[DType.float32, Self.W]:
        """Pushes the pair and returns what every point adds to its impulse."""
        var zero = SIMD[DType.float32, Self.W](0.0)
        var used = on & self.count.gt(zero)
        var speed = pair.v.z * self.count + (pair.wb.cross(self.arm_b).z - pair.wa.cross(self.arm_a).z)
        var k = self.count * self.count * pair.mass + self.give + _normal_turn(
            self.arm_a, pair.ia
        ) + _normal_turn(self.arm_b, pair.ib)
        var j = used.select(max(-(speed + self.error) / used.select(k, SIMD[DType.float32, Self.W](1.0)), -self.least), zero)
        # `count` impulses of j, and their arms summed
        pair.pushed.z = pair.pushed.z + j * self.count
        pair.v.z = pair.v.z + j * self.count * pair.mass
        pair.wa = pair.wa - _turn_by_normal(pair.ia, self.arm_a, j)
        pair.wb = pair.wb + _turn_by_normal(pair.ib, self.arm_b, j)
        return j


@always_inline
def _tiles_at(world: PhysicsWorld, args: LoopArgs, t: Int, end: Int) -> Int:
    """Two if tile `t` and the next one of its color have the same number of points, more than one.
    Each point waits for the one before, and a second tile fills that wait. Only every other tile
    starts a pair, so blocks of any size solve a tile in the same company: two may round otherwise
    than one."""
    if t + 1 == end or (t - args.first) % 2 != 0:
        return 1
    var points = _get_u32(_tile(world, t), ROW_COUNT).reduce_max()
    return 2 if points > 1 and points == _get_u32(_tile(world, t + 1), ROW_COUNT).reduce_max() else 1


@always_inline
def _solve_tile[use_bias: Bool, W: SIMDLength, serial: Bool](world: PhysicsWorld, tile: Int, h: Float32, lane: Int):
    comptime F32W = SIMD[DType.float32, W]
    var t = _tile(world, tile)
    var at = _arms(world, tile)
    var centers = _get3[W, ARM_TILE_ROWS](at, ARM_CENTERS)
    var pair = _PairTile[W].load(world, t)
    var mu = _get[W](t, ROW_FRICTION)
    var points = Int(_get_u32[W](t, ROW_COUNT).reduce_max())
    var zero = F32W(0.0)
    var one = F32W(1.0)
    var on = _only[W](lane)
    var inv_h = F32W(Float32(1.0) / h)
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra = _get3[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
        var rb = ra - centers
        var jt = _get[W](t, row + PT_JT)
        var ju = _get[W](t, row + PT_JU)
        var dv = pair.slip(ra, rb)
        var j = _cone(
            jt, ju, dv.x, dv.y,
            _get[W](t, row + PT_MASS_TT), _get[W](t, row + PT_MASS_TU), _get[W](t, row + PT_MASS_UU),
            _get[W](t, row + PT_SLIP), mu * _get[W](t, row + PT_JN),
        )
        var nt = j[0]
        var nu = j[1]
        comptime if serial:
            nt = on.select(nt, jt)
            nu = on.select(nu, ju)
        _put(t, row + PT_JT, nt)
        _put(t, row + PT_JU, nu)
        pair.push_friction(ra, rb, nt - jt, nu - ju)

    var soft = Softness.of_contacts(h)
    var moving = pair.b.d.gt(zero)
    var rate = moving.select(F32W(soft[0].bias_rate), F32W(soft[1].bias_rate))
    var mass_scale = moving.select(F32W(soft[0].mass_scale), F32W(soft[1].mass_scale))
    var impulse_scale = moving.select(F32W(soft[0].impulse_scale), F32W(soft[1].impulse_scale))
    var bias = Array[F32W, MAX_PATCH_POINTS](fill=zero)
    var used = Array[SIMD[DType.bool, W], MAX_PATCH_POINTS](fill=SIMD[DType.bool, W](fill=False))
    var bouncy = _get[W](t, ROW_RESTITUTION).gt(zero)
    var any_bouncy = bouncy.reduce_or()
    var even = _EvenPush[W].empty()
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra = _get3[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
        var rb = ra - centers
        var sep = _get[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_SEP)
        var apart = sep.gt(zero)
        used[k] = _get_u32[W](t, ROW_COUNT).gt(SIMD[DType.uint32, W](UInt32(k)))
        bias[k] = apart.select(sep * inv_h, zero)
        var give = zero
        comptime if use_bias:
            bias[k] = apart.select(bias[k], max(rate * sep, F32W(-MAX_PUSH_SPEED)))
            give = apart.select(zero, impulse_scale / (mass_scale * _get[W](t, row + PT_MASS_N)))
        else:
            # A point on its way to an impact keeps its speed for the start of the next substep.
            if any_bouncy:
                used[k] = used[k] & ~(bouncy & pair.slip(ra, rb).z.lt(F32W(-RESTITUTION_THRESHOLD)))
        even.add(used[k], ra, rb, _get[W](t, row + PT_JN), bias[k], give)
    var shared = even.apply(pair, on if serial else SIMD[DType.bool, W](fill=True)) if points > 1 else zero
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra = _get3[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
        var rb = ra - centers
        var jn = _get[W](t, row + PT_JN)
        jn = used[k].select(jn + shared, jn)
        var vn = pair.slip(ra, rb).z
        var ms = one
        var keep = zero
        comptime if use_bias:
            var apart = _get[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_SEP).gt(zero)
            ms = apart.select(one, mass_scale)
            keep = apart.select(zero, impulse_scale)
        var new = used[k].select(max(jn - _get[W](t, row + PT_MASS_N) * ms * (vn + bias[k]) - keep * jn, zero), jn)
        comptime if serial:
            new = on.select(new, jn)
        _put(t, row + PT_JN, new)
        comptime if not use_bias:
            var total = _get[W](t, row + PT_SUM) + new
            comptime if serial:
                total = on.select(total, _get[W](t, row + PT_SUM))
            _put(t, row + PT_SUM, total)
        pair.push_normal(ra, rb, new - jn)
    pair.store[serial](world, lane)


def _sweep_colors[body: LoopBody](crew: CrewPtr, world: PhysicsWorld, starts: GroupStarts, h: Float32):
    """Runs `body` over the tiles of one color after another."""
    for c in range(CONTACT_COLORS):
        _ = run_loop[body](crew, world, starts[c + 1] - starts[c], TILE_GRAIN, LoopArgs.of(h, starts[c]))


def _solve_block[use_bias: Bool](world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    var t = args.first + begin
    var last = args.first + end
    while t < last:
        var tiles = _tiles_at(world, args, t, last)
        comptime if not use_bias:
            for i in range(tiles):
                _pose_tile(world, t + i)
        if tiles == 2:
            _solve_tile[use_bias, 2 * TILE_WIDTH, False](world, t, args.h, 0)
        elif is_point_tile(world, t):
            solve_point_tile[use_bias, False](world, t, args.h, 0)
        else:
            _solve_tile[use_bias, TILE_WIDTH, False](world, t, args.h, 0)
        t += tiles
    return 0


def solve_contacts[use_bias: Bool](crew: CrewPtr, world: PhysicsWorld, starts: GroupStarts, h: Float32):
    """One Gauss-Seidel sweep over every contact but those of joint trees, friction first so that
    non-penetration wins."""
    _sweep_colors[_solve_block[use_bias]](crew, world, starts, h)
    for t in range(starts[SERIAL_GROUP], starts[TREE_GROUP]):
        comptime if not use_bias:
            _pose_tile(world, t)
        for lane in range(TILE_WIDTH):
            if is_point_tile(world, t):
                solve_point_tile[use_bias, True](world, t, h, lane)
            else:
                _solve_tile[use_bias, TILE_WIDTH, True](world, t, h, lane)


@always_inline
def _plus[W: SIMDLength, //](v: Vec3Lanes[W], d: Vec3Lanes[W], s: SIMD[DType.float32, W]) -> Vec3Lanes[W]:
    """v + d * s."""
    return Vec3Lanes(d.x.fma(s, v.x), d.y.fma(s, v.y), d.z.fma(s, v.z))


@always_inline
def _lost[W: SIMDLength, //](w: Vec3Lanes[W], x: Vec3Lanes[W], y: Vec3Lanes[W], z: Vec3Lanes[W]) -> Vec3Lanes[W]:
    """Sum of (w x arm) x impulse over the points, from the rows of the sum of arm x impulse^T."""
    var trace = x.x + y.y + z.z
    return Vec3Lanes(x.dot(w) - w.x * trace, y.dot(w) - w.y * trace, z.dot(w) - w.z * trace)


@always_inline
def _warm_tile[W: SIMDLength, serial: Bool](world: PhysicsWorld, tile: Int, h: Float32, lane: Int):
    comptime F32W = SIMD[DType.float32, W]
    var t = _tile(world, tile)
    var at = _arms(world, tile)
    var centers = _get3[W, ARM_TILE_ROWS](at, ARM_CENTERS)
    var pair = _PairTile[W].load(world, t)
    var round_a = _get[W](t, ROW_ROUND_A)
    var round_b = _get[W](t, ROW_ROUND_B)
    var points = Int(_get_u32[W](t, ROW_COUNT).reduce_max())
    var none = Vec3Lanes(F32W(0.0), F32W(0.0), F32W(0.0))
    var push = none
    var turn_a = none
    var turn_b = none
    var lost_a = none
    var lost_b = none
    if points < 3:  # Too few to pay for the sum below
        for k in range(points):
            var row = ROW_POINTS + k * POINT_ROWS
            var j = Vec3Lanes(_get[W](t, row + PT_JT), _get[W](t, row + PT_JU), _get[W](t, row + PT_JN))
            var ra = _get3[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
            var rb = ra - centers
            push = push + j
            turn_a = turn_a + ra.cross(j)
            turn_b = turn_b + rb.cross(j)
            lost_a = lost_a + pair.wa.cross(Vec3Lanes(ra.x, ra.y, ra.z - round_a)).cross(j)
            lost_b = lost_b + pair.wb.cross(Vec3Lanes(rb.x, rb.y, rb.z + round_b)).cross(j)
    else:
        # Rows of the sum of arm x impulse^T over the points, about A. Both torques and both losses are linear in
        # it, and that of B differs by the way between the centers.
        var mx = none
        var my = none
        var mz = none
        for k in range(points):
            var row = ROW_POINTS + k * POINT_ROWS
            var j = Vec3Lanes(_get[W](t, row + PT_JT), _get[W](t, row + PT_JU), _get[W](t, row + PT_JN))
            var ra = _get3[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
            push = push + j
            mx = _plus(mx, j, ra.x)
            my = _plus(my, j, ra.y)
            mz = _plus(mz, j, ra.z)
        var nx = _plus(mx, push, -centers.x)
        var ny = _plus(my, push, -centers.y)
        var nz = _plus(mz, push, -centers.z)
        turn_a = Vec3Lanes(my.z - mz.y, mz.x - mx.z, mx.y - my.x)
        turn_b = Vec3Lanes(ny.z - nz.y, nz.x - nx.z, nx.y - ny.x)
        lost_a = _lost(pair.wa, mx, my, _plus(mz, push, -round_a))
        lost_b = _lost(pair.wb, nx, ny, _plus(nz, push, round_b))
    var error = (lost_a.dot(pair.ia.mul(lost_a)) + lost_b.dot(pair.ib.mul(lost_b))) * F32W(h * h)
    var room = push.dot(push) * pair.mass * F32W(WARM_ERROR)
    var over = error.gt(room)
    comptime if serial:
        over = over & _only[W](lane)
    if over.reduce_or():
        var keep = over.select(room / over.select(error, F32W(1.0)), F32W(1.0))
        for k in range(points):
            var row = ROW_POINTS + k * POINT_ROWS
            _put(t, row + PT_JN, _get[W](t, row + PT_JN) * keep)
            _put(t, row + PT_JT, _get[W](t, row + PT_JT) * keep)
            _put(t, row + PT_JU, _get[W](t, row + PT_JU) * keep)
        push = push * keep
        turn_a = turn_a * keep
        turn_b = turn_b * keep
    pair.pushed = push
    pair.wa = pair.wa - pair.ia.mul(turn_a)
    pair.wb = pair.wb + pair.ib.mul(turn_b)
    pair.store[serial](world, lane)


def _warm_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    var t = args.first + begin
    var last = args.first + end
    while t < last:
        var tiles = _tiles_at(world, args, t, last)
        if tiles == 2:
            _warm_tile[2 * TILE_WIDTH, False](world, t, args.h, 0)
        elif is_point_tile(world, t):
            warm_point_tile[False](world, t, args.h, 0)
        else:
            _warm_tile[TILE_WIDTH, False](world, t, args.h, 0)
        t += tiles
    return 0


def warm_start_contacts(crew: CrewPtr, world: PhysicsWorld, starts: GroupStarts, h: Float32):
    """Applies the impulses of the previous substep but those of joint trees."""
    _sweep_colors[_warm_block](crew, world, starts, h)
    for t in range(starts[SERIAL_GROUP], starts[TREE_GROUP]):
        for lane in range(TILE_WIDTH):
            if is_point_tile(world, t):
                warm_point_tile[True](world, t, h, lane)
            else:
                _warm_tile[TILE_WIDTH, True](world, t, h, lane)
