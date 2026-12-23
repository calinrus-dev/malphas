"""W = 8 contact solver: sub-stepped soft constraints with warm starting and Coulomb cones.

Patches are colored so that no two of one color share a moving body, then packed into tiles of
eight lanes (see coloring.mojo). A tile holds everything one sweep reads except the body rows and
the arms. It is solved in the axes of its contacts, two tangents and the normal, where most products
with a normal or a tangent vanish. Patches of bodies with more than CONTACT_COLORS contacts go to a
last group that is solved lane by lane.
"""

from std.math import sqrt
from std.memory import bitcast
from std.sys import size_of
from math.vec import PI, TILE_WIDTH, TileF32, Vec3Lanes, Vec3Tile, Vec3f
from math.xform import QuatTile, TileBool, TileU32
from .coloring import GroupStarts
from .contact import MAX_PATCH_POINTS, PATCH_BEGAN, PATCH_POINT_SHIFT, PATCH_TOUCHING, ContactPatch, tangent_basis
from .contact_cache import TABLE_EMPTY, patches_at
from .dynamics import WARM_ERROR, RowBlock, RowLanes, RowPtr, gather_row, load_displacement, scatter_motion, state_row
from .inertia import SymMat3Lanes, SymMat3Tile
from .jobs import PATCH_GRAIN, TILE_GRAIN, CrewPtr, LoopArgs, LoopBody, run_loop
from .storage import ARM_ROWS, CONTACT_COLORS, CONTACT_TILE_ROWS, PATCHES_PER_BODY
from .types import SHAPE_PLANE, ContactManifold
from .world import PhysicsWorld, load_vec3

comptime CONTACT_HERTZ: Float32 = 60.0         # Stiffness between two moving bodies, twice as high against a fixed one
# Highest stiffness times substep length. Twice as much leaves tall piles shaking.
comptime CONTACT_STIFFNESS_LIMIT: Float32 = 0.125
comptime CONTACT_DAMPING_RATIO: Float32 = 10.0
comptime MAX_PUSH_SPEED: Float32 = 3.0         # m/s given to a body to leave an overlap
comptime RESTITUTION_THRESHOLD: Float32 = 0.25  # m/s, slower impacts do not bounce

# Tile rows
comptime ROW_A: Int = 0
comptime ROW_B: Int = 1
comptime ROW_COUNT: Int = 2
comptime ROW_T: Int = 3
comptime ROW_U: Int = 6
comptime ROW_N: Int = 9
comptime ROW_IA: Int = 12     # Inverse inertia at the current pose, like the arms
comptime ROW_IB: Int = 18
comptime ROW_APART: Int = 24  # From the center of A to that of B when the points were found
comptime ROW_ROUND_A: Int = 27
comptime ROW_ROUND_B: Int = 28
comptime ROW_FRICTION: Int = 29
comptime ROW_RESTITUTION: Int = 30
comptime ROW_GRAVITY_N: Int = 31
comptime ROW_POINTS: Int = 32

# Rows of each point. Vectors are in the axes of the contact: both tangents, then the normal.
comptime POINT_ROWS: Int = 17
comptime PT_A: Int = 0
comptime PT_SEP: Int = 3
comptime PT_MASS_N: Int = 4
comptime PT_MASS_TT: Int = 5
comptime PT_MASS_TU: Int = 6
comptime PT_MASS_UU: Int = 7
comptime PT_SLIP: Int = 8
comptime PT_JN: Int = 9
comptime PT_JT: Int = 10
comptime PT_JU: Int = 11
comptime PT_SUM: Int = 12
comptime PT_REBOUND: Int = 13  # Speed and impulses of the last round of impacts (see impacts.mojo)
comptime PT_IMPACT_N: Int = 14
comptime PT_IMPACT_T: Int = 15
comptime PT_IMPACT_U: Int = 16

# Rows at the current pose, written when the pose changes (see `_pose_tile`). Both arms of a point end
# at one place, so the arm of B is that of A less the way between the centers.
comptime ARM_A: Int = 0
comptime ARM_SEP: Int = 3
comptime ARM_CENTERS: Int = ARM_ROWS * MAX_PATCH_POINTS
comptime ARM_TILE_ROWS: Int = ARM_CENTERS + 3


@always_inline
def _tile(world: PhysicsWorld, t: Int) -> RowPtr:
    return world.f32_col(world.arrays.tiles + t * CONTACT_TILE_ROWS * TILE_WIDTH * 4)


@always_inline
def _arms(world: PhysicsWorld, t: Int) -> RowPtr:
    """Arms of a tile. They lie over the patches of the last step, which nothing reads any more and
    which take more room, even in the smallest world, of 64 bodies."""
    comptime PATCHES = 64 * PATCHES_PER_BODY
    comptime assert (PATCHES // TILE_WIDTH + CONTACT_COLORS + 1) * ARM_TILE_ROWS * TILE_WIDTH * 4 <= PATCHES * size_of[ContactPatch]()
    return world.f32_col(world.arrays.cache_a + t * ARM_TILE_ROWS * TILE_WIDTH * 4)


@always_inline
def _get[W: SIMDLength = TILE_WIDTH, rows: Int = CONTACT_TILE_ROWS](t: RowPtr, row: Int) -> SIMD[DType.float32, W]:
    """One row of a tile, or of the `W / 8` tiles of `rows` rows that start at `t`."""
    var v = SIMD[DType.float32, W](0.0)
    comptime for i in range(W // TILE_WIDTH):
        v = v.insert[offset=i * TILE_WIDTH](t.unsafe_load[width=TILE_WIDTH]((i * rows + row) * TILE_WIDTH))
    return v


@always_inline
def _put[W: SIMDLength, //, rows: Int = CONTACT_TILE_ROWS](t: RowPtr, row: Int, v: SIMD[DType.float32, W]):
    comptime for i in range(W // TILE_WIDTH):
        t.unsafe_store[width=TILE_WIDTH]((i * rows + row) * TILE_WIDTH, v.slice[TILE_WIDTH, offset=i * TILE_WIDTH]())


@always_inline
def _get3[W: SIMDLength = TILE_WIDTH, rows: Int = CONTACT_TILE_ROWS](t: RowPtr, row: Int) -> Vec3Lanes[W]:
    return Vec3Lanes(_get[W, rows](t, row), _get[W, rows](t, row + 1), _get[W, rows](t, row + 2))


@always_inline
def _put3(t: RowPtr, row: Int, v: Vec3Tile):
    _put(t, row, v.x)
    _put(t, row + 1, v.y)
    _put(t, row + 2, v.z)


@always_inline
def _get_u32[W: SIMDLength = TILE_WIDTH](t: RowPtr, row: Int) -> SIMD[DType.uint32, W]:
    return bitcast[DType.uint32, W](_get[W](t, row))


@always_inline
def _get_inertia[W: SIMDLength](t: RowPtr, row: Int) -> SymMat3Lanes[W]:
    var d = _get3[W](t, row)
    var o = _get3[W](t, row + 3)
    return SymMat3Lanes(d.x, d.y, d.z, o.x, o.y, o.z)


@always_inline
def _set3(t: RowPtr, row: Int, lane: Int, v: Vec3f):
    t[unsafe_offset=row * TILE_WIDTH + lane] = v.x
    t[unsafe_offset=(row + 1) * TILE_WIDTH + lane] = v.y
    t[unsafe_offset=(row + 2) * TILE_WIDTH + lane] = v.z


@fieldwise_init
struct Softness(TrivialRegisterPassable):
    """Implicit spring-damper of a constraint: bias rate, mass scale and impulse scale."""
    var bias_rate: Float32
    var mass_scale: Float32
    var impulse_scale: Float32

    @staticmethod
    @always_inline
    def make(hertz: Float32, damping_ratio: Float32, h: Float32) -> Self:
        var omega = Float32(2.0) * PI * hertz
        var a1 = Float32(2.0) * damping_ratio + h * omega
        var a2 = h * omega * a1
        var a3 = Float32(1.0) / (Float32(1.0) + a2)
        return Self(omega / a1, a2 * a3, a3)

    @staticmethod
    @always_inline
    def of_contacts(h: Float32) -> Tuple[Self, Self]:
        """Of a contact between two moving bodies, and of one with a fixed body."""
        var hertz = min(CONTACT_HERTZ, CONTACT_STIFFNESS_LIMIT / h)
        return (
            Self.make(hertz, CONTACT_DAMPING_RATIO, h), Self.make(Float32(2.0) * hertz, CONTACT_DAMPING_RATIO, h)
        )


def _center_offset(world: PhysicsWorld, a: Int, b: Int) -> Vec3f:
    """From the center of A to that of B at the start of the step. A plane has no center to measure
    from, and nothing reads the lever arm of a fixed body."""
    if world.u32_col(world.off_shape)[unsafe_offset=b] == SHAPE_PLANE:
        return Vec3f(0.0, 0.0, 0.0)
    return load_vec3(world, world.off_px, world.off_py, world.off_pz, b) - load_vec3(
        world, world.off_px, world.off_py, world.off_pz, a
    )


def prepare_tiles(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Copies patches into their lanes and computes effective masses. Needs the body rows."""
    var patches = patches_at(world, world.arrays.cache_b)
    var lanes = world.u32_col(world.arrays.table)
    for tile in range(begin, end):
        var t = _tile(world, tile)
        for i in range(0, CONTACT_TILE_ROWS * TILE_WIDTH, TILE_WIDTH):
            t.unsafe_store[width=TILE_WIDTH](i, TileF32(0.0))
        var ints = t.unsafe_bitcast[UInt32]()
        ints.unsafe_store[width=TILE_WIDTH](ROW_A * TILE_WIDTH, TileU32(UInt32(world.capacity)))
        ints.unsafe_store[width=TILE_WIDTH](ROW_B * TILE_WIDTH, TileU32(UInt32(world.capacity)))
        for lane in range(TILE_WIDTH):
            var i = lanes[unsafe_offset=tile * TILE_WIDTH + lane]
            if i != TABLE_EMPTY:
                _fill_lane(world, t, lane, patches[unsafe_offset=Int(i)])
        _pose_tile(world, tile)
    return 0


def _fill_lane(world: PhysicsWorld, t: RowPtr, lane: Int, p: ContactPatch):
    var a = Int(p.body_a)
    var b = Int(p.body_b)
    var ints = t.unsafe_bitcast[UInt32]()
    ints[unsafe_offset=ROW_A * TILE_WIDTH + lane] = p.body_a
    ints[unsafe_offset=ROW_B * TILE_WIDTH + lane] = p.body_b
    ints[unsafe_offset=ROW_COUNT * TILE_WIDTH + lane] = p.count
    var tu = tangent_basis(p.normal)
    _set3(t, ROW_N, lane, p.normal)
    _set3(t, ROW_T, lane, tu[0])
    _set3(t, ROW_U, lane, tu[1])
    var friction = world.f32_col(world.off_friction)
    var restitution = world.f32_col(world.off_restitution)
    var both = world.f32_col(world.off_inv_mass)[unsafe_offset=b] > Float32(0.0)
    var gravity = Vec3f(world.gravity_x, world.gravity_y, world.gravity_z)
    t[unsafe_offset=ROW_FRICTION * TILE_WIDTH + lane] = sqrt(friction[unsafe_offset=a] * friction[unsafe_offset=b])
    t[unsafe_offset=ROW_RESTITUTION * TILE_WIDTH + lane] = min(restitution[unsafe_offset=a], restitution[unsafe_offset=b])
    t[unsafe_offset=ROW_ROUND_A * TILE_WIDTH + lane] = p.radius_a
    t[unsafe_offset=ROW_ROUND_B * TILE_WIDTH + lane] = p.radius_b
    t[unsafe_offset=ROW_GRAVITY_N * TILE_WIDTH + lane] = Float32(0.0) if both else -gravity.dot(p.normal)
    var d = _center_offset(world, a, b)
    _set3(t, ROW_APART, lane, Vec3f(d.dot(tu[0]), d.dot(tu[1]), d.dot(p.normal)))
    for k in range(Int(p.count)):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra = p.point(k)
        _set3(t, row + PT_A, lane, Vec3f(ra.dot(tu[0]), ra.dot(tu[1]), ra.dot(p.normal)))
        t[unsafe_offset=(row + PT_SEP) * TILE_WIDTH + lane] = p.sep[k]
        t[unsafe_offset=(row + PT_JN) * TILE_WIDTH + lane] = p.jn[k]
        t[unsafe_offset=(row + PT_JT) * TILE_WIDTH + lane] = p.jt[k]
        t[unsafe_offset=(row + PT_JU) * TILE_WIDTH + lane] = p.ju[k]


@always_inline
def _normal_turn[W: SIMDLength, //](r: Vec3Lanes[W], i: SymMat3Lanes[W]) -> SIMD[DType.float32, W]:
    """Angular part of n . K . n: r x n = (r.y, -r.x, 0)."""
    return r.y * (i.xx * r.y - i.xy * r.x) + r.x * (i.yy * r.x - i.xy * r.y)


def _pose_tile(world: PhysicsWorld, tile: Int):
    """Inertia in the axes of the contacts, arms, separations and effective masses of the points at
    the current pose of the bodies."""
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
    var one = TileF32(1.0)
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
        var kn = used.select(arms.linear + _normal_turn(ra, ia) + _normal_turn(rb, ib), one)
        var ktt = used.select(arms.linear + (ra.z * ta.y - ra.y * ta.z) + (rb.z * tb.y - rb.y * tb.z), one)
        var kuu = used.select(arms.linear + (ra.x * ua.z - ra.z * ua.x) + (rb.x * ub.z - rb.z * ub.x), one)
        var ktu = used.select((ra.z * ua.y - ra.y * ua.z) + (rb.z * ub.y - rb.y * ub.z), zero)
        var inv_det = one / (ktt * kuu - ktu * ktu)
        var mean = (ktt + kuu) * TileF32(0.5)
        var half = (ktt - kuu) * TileF32(0.5)
        _put(t, row + PT_MASS_N, used.select(one / kn, zero))
        _put(t, row + PT_MASS_TT, used.select(kuu * inv_det, zero))
        _put(t, row + PT_MASS_TU, used.select(-ktu * inv_det, zero))
        _put(t, row + PT_MASS_UU, used.select(ktt * inv_det, zero))
        _put(t, row + PT_SLIP, used.select(one / (mean + sqrt(half * half + ktu * ktu)), zero))


@fieldwise_init
struct _Axes[W: SIMDLength](TrivialRegisterPassable):
    """Tangents and normal of the contacts: right-handed axes that stay for the whole step."""
    var t: Vec3Lanes[Self.W]
    var u: Vec3Lanes[Self.W]
    var n: Vec3Lanes[Self.W]

    @staticmethod
    @always_inline
    def load(t: RowPtr) -> Self:
        return Self(_get3[Self.W](t, ROW_T), _get3[Self.W](t, ROW_U), _get3[Self.W](t, ROW_N))

    @always_inline
    def into(self, v: Vec3Lanes[Self.W]) -> Vec3Lanes[Self.W]:
        return Vec3Lanes(v.dot(self.t), v.dot(self.u), v.dot(self.n))

    @always_inline
    def out(self, v: Vec3Lanes[Self.W]) -> Vec3Lanes[Self.W]:
        return self.t * v.x + self.u * v.y + self.n * v.z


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
        var zero = SIMD[DType.float32, Self.W](0.0)
        self.wa = self.wa - self.ia.mul(Vec3Lanes(ra.y * j, -ra.x * j, zero))
        self.wb = self.wb + self.ib.mul(Vec3Lanes(rb.y * j, -rb.x * j, zero))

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
        comptime if serial:
            _store_lane(world, Int(self.ia_idx[lane]), a, lane)
            _store_lane(world, Int(self.ib_idx[lane]), b, lane)
        else:
            scatter_motion(world, self.ia_idx, a)
            scatter_motion(world, self.ib_idx, b)

    @always_inline
    def _moved(self, r: RowLanes[Self.W], dv: Vec3Lanes[Self.W], w: Vec3Lanes[Self.W]) -> RowLanes[Self.W]:
        var dw = self.axes.out(w - self.axes.into(Vec3Lanes(r.e, r.f, r.g)))
        return RowLanes(r.a + dv.x, r.b + dv.y, r.c + dv.z, r.d, r.e + dw.x, r.f + dw.y, r.g + dw.z, r.h)


@always_inline
def _store_lane(world: PhysicsWorld, idx: Int, r: RowLanes[_], k: Int):
    state_row(world, idx, 0).unsafe_store[width=TILE_WIDTH](
        0, TileF32(r.a[k], r.b[k], r.c[k], r.d[k], r.e[k], r.f[k], r.g[k], r.h[k])
    )


@always_inline
def _only[W: SIMDLength = TILE_WIDTH](lane: Int) -> SIMD[DType.bool, W]:
    var m = SIMD[DType.bool, W](fill=False)
    m[lane] = True
    return m


@always_inline
def _turned(q: QuatTile, v: Vec3Tile) -> Vec3Tile:
    """Change of `v` when `q` turns it, without the difference of two large numbers."""
    var u = Vec3Tile(q.x, q.y, q.z)
    return u.cross(v * q.w + u.cross(v)) * TileF32(2.0)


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


@always_inline
def _cone[W: SIMDLength, //](
    jt: SIMD[DType.float32, W], ju: SIMD[DType.float32, W], vt: SIMD[DType.float32, W], vu: SIMD[DType.float32, W],
    mtt: SIMD[DType.float32, W], mtu: SIMD[DType.float32, W], muu: SIMD[DType.float32, W],
    slip: SIMD[DType.float32, W], limit: SIMD[DType.float32, W],
) -> Tuple[SIMD[DType.float32, W], SIMD[DType.float32, W]]:
    """New friction impulse: the one that stops the slip if the cone allows it, otherwise the
    point of the cone's edge that opposes the slip direction."""
    var st = jt - (mtt * vt + mtu * vu)
    var su = ju - (mtu * vt + muu * vu)
    var sticks = (st * st + su * su).le(limit * limit)
    var dt = jt - slip * vt
    var du = ju - slip * vu
    var len2 = dt * dt + du * du
    var outside = len2.gt(limit * limit)
    var scale = outside.select(limit / sqrt(outside.select(len2, 1.0)), 1.0)
    return (sticks.select(st, dt * scale), sticks.select(su, du * scale))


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
        pair.wa = pair.wa - pair.ia.mul(Vec3Lanes(self.arm_a.y * j, -self.arm_a.x * j, zero))
        pair.wb = pair.wb + pair.ib.mul(Vec3Lanes(self.arm_b.y * j, -self.arm_b.x * j, zero))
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
        else:
            _solve_tile[use_bias, TILE_WIDTH, False](world, t, args.h, 0)
        t += tiles
    return 0


def solve_contacts[use_bias: Bool](crew: CrewPtr, world: PhysicsWorld, starts: GroupStarts, h: Float32):
    """One Gauss-Seidel sweep over every contact, friction first so that non-penetration wins."""
    _sweep_colors[_solve_block[use_bias]](crew, world, starts, h)
    for t in range(starts[CONTACT_COLORS], starts[CONTACT_COLORS + 1]):
        comptime if not use_bias:
            _pose_tile(world, t)
        for lane in range(TILE_WIDTH):
            _solve_tile[use_bias, TILE_WIDTH, True](world, t, h, lane)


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
    var error = (lost_a.dot(pair.ia.mul(lost_a)) + lost_b.dot(pair.ib.mul(lost_b))) * F32W(h * h)
    var room = push.dot(push) * pair.mass * F32W(WARM_ERROR)
    var over = error.gt(room)
    comptime if serial:
        over = over & _only[W](lane)
    var keep = over.select(room / over.select(error, F32W(1.0)), F32W(1.0))
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        _put(t, row + PT_JN, _get[W](t, row + PT_JN) * keep)
        _put(t, row + PT_JT, _get[W](t, row + PT_JT) * keep)
        _put(t, row + PT_JU, _get[W](t, row + PT_JU) * keep)
    pair.pushed = push * keep
    pair.wa = pair.wa - pair.ia.mul(turn_a * keep)
    pair.wb = pair.wb + pair.ib.mul(turn_b * keep)
    pair.store[serial](world, lane)


def _warm_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    var t = args.first + begin
    var last = args.first + end
    while t < last:
        var tiles = _tiles_at(world, args, t, last)
        if tiles == 2:
            _warm_tile[2 * TILE_WIDTH, False](world, t, args.h, 0)
        else:
            _warm_tile[TILE_WIDTH, False](world, t, args.h, 0)
        t += tiles
    return 0


def warm_start_contacts(crew: CrewPtr, world: PhysicsWorld, starts: GroupStarts, h: Float32):
    """Applies the impulses of the previous substep."""
    _sweep_colors[_warm_block](crew, world, starts, h)
    for t in range(starts[CONTACT_COLORS], starts[CONTACT_COLORS + 1]):
        for lane in range(TILE_WIDTH):
            _warm_tile[TILE_WIDTH, True](world, t, h, lane)


def _store_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Moves impulses and end-of-step separations from the tiles back to the patches. The points
    that carried an impulse or overlap go to `contacts_ptr`, those of each PATCH_GRAIN patches from
    the slot of the first one on, and each patch keeps their number in its flags."""
    var out = world.contacts_ptr()
    var patches = patches_at(world, world.arrays.cache_b)
    var n = 0
    for i in range(begin, end):
        if i % PATCH_GRAIN == 0:
            n = i * MAX_PATCH_POINTS
        var p = patches[unsafe_offset=i]
        var a = Int(p.body_a)
        var t = _tile(world, Int(p.slot) // TILE_WIDTH)
        var lane = Int(p.slot) % TILE_WIDTH
        var da = load_displacement(world, a)
        var db = load_displacement(world, Int(p.body_b))
        var shift = (db[0] - da[0]).dot(p.normal)
        var center = load_vec3(world, world.off_px, world.off_py, world.off_pz, a) + da[0]
        var apart = _center_offset(world, a, Int(p.body_b))
        var first = n
        for k in range(Int(p.count)):
            var row = ROW_POINTS + k * POINT_ROWS
            var ra = p.point(k)
            var rb = ra - apart
            var half = p.sep[k] * Float32(0.5)
            var core_a = ra - p.normal * (p.radius_a + half)
            var core_b = rb + p.normal * (p.radius_b + half)
            var turned_a = da[1].rotate_vec3(core_a)
            var turned = (db[1].rotate_vec3(core_b) - core_b) - (turned_a - core_a)
            var sep = p.sep[k] + shift + turned.dot(p.normal)
            p.sep[k] = sep
            p.jn[k] = t[unsafe_offset=(row + PT_JN) * TILE_WIDTH + lane]
            p.jt[k] = t[unsafe_offset=(row + PT_JT) * TILE_WIDTH + lane]
            p.ju[k] = t[unsafe_offset=(row + PT_JU) * TILE_WIDTH + lane]
            var impulse = t[unsafe_offset=(row + PT_SUM) * TILE_WIDTH + lane]
            if impulse > Float32(0.0) or sep <= Float32(0.0):
                var at = center + turned_a + p.normal * (p.radius_a + sep * Float32(0.5))
                out[unsafe_offset=n] = ContactManifold(
                    p.body_a, p.body_b, p.normal.x, p.normal.y, p.normal.z, max(-sep, Float32(0.0)),
                    at.x, at.y, at.z, impulse,
                    t[unsafe_offset=ROW_RESTITUTION * TILE_WIDTH + lane],
                    t[unsafe_offset=ROW_FRICTION * TILE_WIDTH + lane],
                )
                n += 1
        var before = (p.flags & PATCH_TOUCHING) != 0
        p.flags = UInt32(n - first) << PATCH_POINT_SHIFT
        if n > first:
            p.flags |= PATCH_TOUCHING | (UInt32(0) if before else PATCH_BEGAN)
        patches[unsafe_offset=i] = p
    return 0


def store_patches(crew: CrewPtr, mut world: PhysicsWorld, count: Int):
    """Ends the solve for `count` patches and publishes their contacts, in pair order. Needs the poses
    the step started from."""
    _ = run_loop[_store_block](crew, world, count, PATCH_GRAIN, LoopArgs.of())
    var out = world.contacts_ptr()
    var patches = patches_at(world, world.arrays.cache_b)
    var began = world.u64_col(world.off_began)
    var n = 0
    var at = 0
    for i in range(count):
        if i % PATCH_GRAIN == 0:
            at = i * MAX_PATCH_POINTS
        var flags = patches[unsafe_offset=i].flags
        for _ in range(Int(flags >> PATCH_POINT_SHIFT)):
            if at != n:
                out[unsafe_offset=n] = out[unsafe_offset=at]
            var bit = UInt64(1) << UInt64(n & 63)
            var word = began[unsafe_offset=n >> 6]
            began[unsafe_offset=n >> 6] = (word | bit) if (flags & PATCH_BEGAN) != 0 else (word & ~bit)
            at += 1
            n += 1
    world.stats.contact_count = UInt32(n)
    var entity = world.u64_col(world.off_entity)
    var kept = world.u64_col(world.off_contact_entity)
    for i in range(0, world.high_water, TILE_WIDTH):
        kept.unsafe_store[width=TILE_WIDTH](i, entity.unsafe_load[width=TILE_WIDTH](i))
