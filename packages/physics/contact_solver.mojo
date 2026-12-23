"""W = 8 contact solver: sub-stepped soft constraints with warm starting and Coulomb cones.

Patches are colored so that no two of one color share a moving body, then packed into tiles of
eight lanes (see coloring.mojo). A tile holds everything one sweep reads except the body rows and
the arms. Patches of bodies with more than CONTACT_COLORS contacts go to a last group that is
solved lane by lane.
"""

from std.math import sqrt
from std.memory import bitcast
from std.sys import size_of
from math.vec import PI, TILE_WIDTH, TileF32, Vec3Lanes, Vec3Tile, Vec3f
from math.xform import QuatTile, TileBool, TileU32
from .coloring import GroupStarts
from .contact import MAX_PATCH_POINTS, PATCH_BEGAN, PATCH_TOUCHING, ContactPatch, PatchPtr, tangent_basis
from .dynamics import WARM_ERROR, RowLanes, RowPtr, gather_row, load_displacement, scatter_row, state_row
from .inertia import SymMat3Lanes, SymMat3Tile
from .storage import ARM_ROWS, CONTACT_COLORS, CONTACT_TILE_ROWS, PATCHES_PER_BODY
from .types import SHAPE_PLANE, ContactManifold
from .world import PhysicsWorld

comptime CONTACT_HERTZ: Float32 = 60.0         # Stiffness between two moving bodies, twice as high against a fixed one
# Highest stiffness times substep length. Twice as much leaves tall piles shaking.
comptime CONTACT_STIFFNESS_LIMIT: Float32 = 0.125
comptime CONTACT_DAMPING_RATIO: Float32 = 10.0
comptime MAX_PUSH_SPEED: Float32 = 3.0         # m/s given to a body to leave an overlap
comptime RESTITUTION_THRESHOLD: Float32 = 0.25  # m/s, slower impacts do not bounce
comptime RESTITUTION_SWEEPS: Int = 8

# Tile rows
comptime ROW_A: Int = 0
comptime ROW_B: Int = 1
comptime ROW_N: Int = 2
comptime ROW_T: Int = 5
comptime ROW_U: Int = 8
comptime ROW_FRICTION: Int = 11
comptime ROW_RESTITUTION: Int = 12
comptime ROW_BIAS_RATE: Int = 13
comptime ROW_MASS_SCALE: Int = 14
comptime ROW_IMPULSE_SCALE: Int = 15
comptime ROW_ROUND_A: Int = 16
comptime ROW_ROUND_B: Int = 17
comptime ROW_GRAVITY_N: Int = 18
comptime ROW_COUNT: Int = 19
comptime ROW_POINTS: Int = 20

# Rows of each point
comptime POINT_ROWS: Int = 20
comptime PT_A: Int = 0
comptime PT_B: Int = 3
comptime PT_SEP: Int = 6
comptime PT_MASS_N: Int = 7
comptime PT_MASS_TT: Int = 8
comptime PT_MASS_TU: Int = 9
comptime PT_MASS_UU: Int = 10
comptime PT_SLIP: Int = 11
comptime PT_JN: Int = 12
comptime PT_JT: Int = 13
comptime PT_JU: Int = 14
comptime PT_SUM: Int = 15
comptime PT_APPROACH: Int = 16
comptime PT_RN: Int = 17
comptime PT_RT: Int = 18
comptime PT_RU: Int = 19

# Rows of each point at the current pose, written when the pose changes (see `_pose_tile`)
comptime ARM_A: Int = 0
comptime ARM_B: Int = 3
comptime ARM_SEP: Int = 6
comptime ARM_TILE_ROWS: Int = ARM_ROWS * MAX_PATCH_POINTS


@always_inline
def _tile(world: PhysicsWorld, t: Int) -> RowPtr:
    return world.f32_col(world.arrays.tiles + t * CONTACT_TILE_ROWS * TILE_WIDTH * 4)


@always_inline
def _arms(world: PhysicsWorld, t: Int) -> RowPtr:
    """Arms of a tile. They lie over the patches of the last step, which nothing reads any more and
    which take more room from 56 bodies on; a world has at least 64."""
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
def _get_arms[W: SIMDLength](at: RowPtr, k: Int) -> Tuple[Vec3Lanes[W], Vec3Lanes[W]]:
    var row = k * ARM_ROWS
    return (_get3[W, ARM_TILE_ROWS](at, row + ARM_A), _get3[W, ARM_TILE_ROWS](at, row + ARM_B))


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


def prepare_tiles(world: PhysicsWorld, patches: PatchPtr, count: Int, tile_count: Int, h: Float32):
    """Copies patches into their lanes and computes effective masses. Needs the body rows."""
    var words = tile_count * CONTACT_TILE_ROWS * TILE_WIDTH
    var base = _tile(world, 0)
    for i in range(0, words, TILE_WIDTH):
        base.unsafe_store[width=TILE_WIDTH](i, TileF32(0.0))
    for t in range(tile_count):
        var idx = _tile(world, t).unsafe_bitcast[UInt32]()
        idx.unsafe_store[width=TILE_WIDTH](ROW_A * TILE_WIDTH, TileU32(UInt32(world.capacity)))
        idx.unsafe_store[width=TILE_WIDTH](ROW_B * TILE_WIDTH, TileU32(UInt32(world.capacity)))

    var hertz = min(CONTACT_HERTZ, CONTACT_STIFFNESS_LIMIT / h)
    var moving = Softness.make(hertz, CONTACT_DAMPING_RATIO, h)
    var fixed = Softness.make(Float32(2.0) * hertz, CONTACT_DAMPING_RATIO, h)
    var gravity = Vec3f(world.gravity_x, world.gravity_y, world.gravity_z)
    var inv_m = world.f32_col(world.off_inv_mass)
    var friction = world.f32_col(world.off_friction)
    var restitution = world.f32_col(world.off_restitution)
    var shape = world.u32_col(world.off_shape)
    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
    for i in range(count):
        var p = patches[unsafe_offset=i]
        var a = Int(p.body_a)
        var b = Int(p.body_b)
        var t = _tile(world, Int(p.slot) // TILE_WIDTH)
        var lane = Int(p.slot) % TILE_WIDTH
        var ints = t.unsafe_bitcast[UInt32]()
        ints[unsafe_offset=ROW_A * TILE_WIDTH + lane] = p.body_a
        ints[unsafe_offset=ROW_B * TILE_WIDTH + lane] = p.body_b
        ints[unsafe_offset=ROW_COUNT * TILE_WIDTH + lane] = p.count
        var tu = tangent_basis(p.normal)
        _set3(t, ROW_N, lane, p.normal)
        _set3(t, ROW_T, lane, tu[0])
        _set3(t, ROW_U, lane, tu[1])
        var both = inv_m[unsafe_offset=b] > Float32(0.0)
        var soft = moving if both else fixed
        t[unsafe_offset=ROW_FRICTION * TILE_WIDTH + lane] = sqrt(friction[unsafe_offset=a] * friction[unsafe_offset=b])
        t[unsafe_offset=ROW_RESTITUTION * TILE_WIDTH + lane] = min(restitution[unsafe_offset=a], restitution[unsafe_offset=b])
        t[unsafe_offset=ROW_BIAS_RATE * TILE_WIDTH + lane] = soft.bias_rate
        t[unsafe_offset=ROW_MASS_SCALE * TILE_WIDTH + lane] = soft.mass_scale
        t[unsafe_offset=ROW_IMPULSE_SCALE * TILE_WIDTH + lane] = soft.impulse_scale
        t[unsafe_offset=ROW_ROUND_A * TILE_WIDTH + lane] = p.radius_a
        t[unsafe_offset=ROW_ROUND_B * TILE_WIDTH + lane] = p.radius_b
        t[unsafe_offset=ROW_GRAVITY_N * TILE_WIDTH + lane] = Float32(0.0) if both else -gravity.dot(p.normal)
        # A plane has no center to measure from, and nothing reads the lever arm of a fixed body.
        var d = Vec3f(0.0, 0.0, 0.0)
        if shape[unsafe_offset=b] != SHAPE_PLANE:
            d = Vec3f(
                px[unsafe_offset=b] - px[unsafe_offset=a],
                py[unsafe_offset=b] - py[unsafe_offset=a],
                pz[unsafe_offset=b] - pz[unsafe_offset=a],
            )
        for k in range(Int(p.count)):
            var row = ROW_POINTS + k * POINT_ROWS
            var ra = p.point(k)
            _set3(t, row + PT_A, lane, ra)
            _set3(t, row + PT_B, lane, ra - d)
            t[unsafe_offset=(row + PT_SEP) * TILE_WIDTH + lane] = p.sep[k]
            t[unsafe_offset=(row + PT_JN) * TILE_WIDTH + lane] = p.jn[k]
            t[unsafe_offset=(row + PT_JT) * TILE_WIDTH + lane] = p.jt[k]
            t[unsafe_offset=(row + PT_JU) * TILE_WIDTH + lane] = p.ju[k]

    for k in range(tile_count):
        _pose_tile(world, k)


@always_inline
def _angular[W: SIMDLength, //](
    ra: Vec3Lanes[W], rb: Vec3Lanes[W], ia: SymMat3Lanes[W], ib: SymMat3Lanes[W], u: Vec3Lanes[W], v: Vec3Lanes[W]
) -> SIMD[DType.float32, W]:
    """Angular part of u . K . v for the two anchors."""
    return ra.cross(u).dot(ia.mul(ra.cross(v))) + rb.cross(u).dot(ib.mul(rb.cross(v)))


def _pose_tile(world: PhysicsWorld, tile: Int):
    """Arms, separations and effective masses of the points at the current pose of the bodies."""
    var t = _tile(world, tile)
    var at = _arms(world, tile)
    var arms = _ArmTile.load(world, t)
    var tt = _get3(t, ROW_T)
    var uu = _get3(t, ROW_U)
    var counts = _get_u32(t, ROW_COUNT)
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    for k in range(Int(counts.reduce_max())):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, rb, sep = arms.at(t, row)
        _put3(at, k * ARM_ROWS + ARM_A, ra)
        _put3(at, k * ARM_ROWS + ARM_B, rb)
        _put(at, k * ARM_ROWS + ARM_SEP, sep)
        var used = counts.gt(TileU32(UInt32(k)))
        var kn = used.select(arms.linear + _angular(ra, rb, arms.ia, arms.ib, arms.n, arms.n), one)
        var ktt = used.select(arms.linear + _angular(ra, rb, arms.ia, arms.ib, tt, tt), one)
        var kuu = used.select(arms.linear + _angular(ra, rb, arms.ia, arms.ib, uu, uu), one)
        var ktu = used.select(_angular(ra, rb, arms.ia, arms.ib, tt, uu), zero)
        var inv_det = one / (ktt * kuu - ktu * ktu)
        var mean = (ktt + kuu) * TileF32(0.5)
        var half = (ktt - kuu) * TileF32(0.5)
        _put(t, row + PT_MASS_N, used.select(one / kn, zero))
        _put(t, row + PT_MASS_TT, used.select(kuu * inv_det, zero))
        _put(t, row + PT_MASS_TU, used.select(-ktu * inv_det, zero))
        _put(t, row + PT_MASS_UU, used.select(ktt * inv_det, zero))
        _put(t, row + PT_SLIP, used.select(one / (mean + sqrt(half * half + ktu * ktu)), zero))


@fieldwise_init
struct _PairTile[W: SIMDLength](TrivialRegisterPassable):
    """Velocities, masses and indices of the body pairs of one tile, or of the two at `t`."""
    var ia_idx: SIMD[DType.uint32, Self.W]
    var ib_idx: SIMD[DType.uint32, Self.W]
    var va: Vec3Lanes[Self.W]
    var wa: Vec3Lanes[Self.W]
    var ma: SIMD[DType.float32, Self.W]
    var vb: Vec3Lanes[Self.W]
    var wb: Vec3Lanes[Self.W]
    var mb: SIMD[DType.float32, Self.W]
    var ia: SymMat3Lanes[Self.W]
    var ib: SymMat3Lanes[Self.W]

    @staticmethod
    @always_inline
    def load(world: PhysicsWorld, t: RowPtr) -> Self:
        var ia_idx = _get_u32[Self.W](t, ROW_A)
        var ib_idx = _get_u32[Self.W](t, ROW_B)
        var a = gather_row(world, ia_idx, 0)
        var b = gather_row(world, ib_idx, 0)
        var ia = gather_row(world, ia_idx, 2)
        var ib = gather_row(world, ib_idx, 2)
        return Self(
            ia_idx, ib_idx,
            Vec3Lanes(a.a, a.b, a.c), Vec3Lanes(a.e, a.f, a.g), a.d,
            Vec3Lanes(b.a, b.b, b.c), Vec3Lanes(b.e, b.f, b.g), b.d,
            SymMat3Lanes(ia.a, ia.b, ia.c, ia.e, ia.f, ia.g), SymMat3Lanes(ib.a, ib.b, ib.c, ib.e, ib.f, ib.g),
        )

    @always_inline
    def slip(self, ra: Vec3Lanes[Self.W], rb: Vec3Lanes[Self.W]) -> Vec3Lanes[Self.W]:
        return (self.vb + self.wb.cross(rb)) - (self.va + self.wa.cross(ra))

    @always_inline
    def push(mut self, ra: Vec3Lanes[Self.W], rb: Vec3Lanes[Self.W], j: Vec3Lanes[Self.W]):
        self.va = self.va - j * self.ma
        self.wa = self.wa - self.ia.mul(ra.cross(j))
        self.vb = self.vb + j * self.mb
        self.wb = self.wb + self.ib.mul(rb.cross(j))

    @always_inline
    def store[serial: Bool](self, world: PhysicsWorld, lane: Int):
        var zero = SIMD[DType.float32, Self.W](0.0)
        var a = RowLanes(self.va.x, self.va.y, self.va.z, self.ma, self.wa.x, self.wa.y, self.wa.z, zero)
        var b = RowLanes(self.vb.x, self.vb.y, self.vb.z, self.mb, self.wb.x, self.wb.y, self.wb.z, zero)
        comptime if serial:
            _store_lane(world, Int(self.ia_idx[lane]), a, lane)
            _store_lane(world, Int(self.ib_idx[lane]), b, lane)
        else:
            scatter_row(world, self.ia_idx, 0, a)
            scatter_row(world, self.ib_idx, 0, b)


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
    """Where the points of eight contacts are at the current pose.

    Each body carries its own point of a contact, and both arms end at one place, so equal and
    opposite impulses keep the angular momentum of the pair. As the bodies slide, that place stays
    with the one that turns more easily: a ball that crosses a slab keeps its foot under it.
    """
    var n: Vec3Tile
    var way: Vec3Tile  # Displacement of B relative to A since the points were found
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
        var a = gather_row(world, _get_u32(t, ROW_A), 1)
        var b = gather_row(world, _get_u32(t, ROW_B), 1)
        var ia = gather_row(world, _get_u32(t, ROW_A), 2)
        var ib = gather_row(world, _get_u32(t, ROW_B), 2)
        var ease_a = ia.a + ia.b + ia.c
        var ease_b = ib.a + ib.b + ib.c
        var ease = ease_a + ease_b
        return Self(
            _get3(t, ROW_N), Vec3Tile(b.a - a.a, b.b - a.b, b.c - a.c),
            QuatTile(a.e, a.f, a.g, a.h), QuatTile(b.e, b.f, b.g, b.h),
            _get(t, ROW_ROUND_A), _get(t, ROW_ROUND_B),
            ease_b / ease.gt(TileF32(0.0)).select(ease, TileF32(1.0)), ia.d + ib.d,
            SymMat3Tile(ia.a, ia.b, ia.c, ia.e, ia.f, ia.g), SymMat3Tile(ib.a, ib.b, ib.c, ib.e, ib.f, ib.g),
        )

    @always_inline
    def at(self, t: RowPtr, row: Int) -> Tuple[Vec3Tile, Vec3Tile, TileF32]:
        """Arms of both bodies and separation of the point stored at `row`."""
        var ra = _get3(t, row + PT_A)
        var rb = _get3(t, row + PT_B)
        var s0 = _get(t, row + PT_SEP)
        var half = s0 * TileF32(0.5)
        # The round margin of a sphere or capsule stays on the contact normal while the core turns.
        var moved_a = _turned(self.turn_a, ra - self.n * (self.round_a + half))
        var moved_b = _turned(self.turn_b, rb + self.n * (self.round_b + half))
        var moved = self.way + moved_b - moved_a
        var apart = moved + self.n * s0
        return (
            ra - self.n * half + moved_a + apart * self.share,
            rb + self.n * half + moved_b - apart * (TileF32(1.0) - self.share),
            s0 + moved.dot(self.n),
        )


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
    def apply(
        self, mut pair: _PairTile[Self.W], n: Vec3Lanes[Self.W], on: SIMD[DType.bool, Self.W]
    ) -> SIMD[DType.float32, Self.W]:
        """Pushes the pair and returns what every point adds to its impulse."""
        var zero = SIMD[DType.float32, Self.W](0.0)
        var used = on & self.count.gt(zero)
        var speed = (pair.vb - pair.va).dot(n) * self.count + (
            pair.wb.cross(self.arm_b) - pair.wa.cross(self.arm_a)
        ).dot(n)
        var k = self.count * self.count * (pair.ma + pair.mb) + self.give + _angular(
            self.arm_a, self.arm_b, pair.ia, pair.ib, n, n
        )
        var j = used.select(max(-(speed + self.error) / used.select(k, SIMD[DType.float32, Self.W](1.0)), -self.least), zero)
        pair.va = pair.va - n * (j * self.count * pair.ma)
        pair.wa = pair.wa - pair.ia.mul(self.arm_a.cross(n * j))
        pair.vb = pair.vb + n * (j * self.count * pair.mb)
        pair.wb = pair.wb + pair.ib.mul(self.arm_b.cross(n * j))
        return j


@always_inline
def _tiles_at(world: PhysicsWorld, t: Int, end: Int) -> Int:
    """Two if tile `t` and the next one of its color have the same number of points, more than one.
    Each point waits for the one before, and a second tile fills that wait."""
    if t + 1 == end:
        return 1
    var points = _get_u32(_tile(world, t), ROW_COUNT).reduce_max()
    return 2 if points > 1 and points == _get_u32(_tile(world, t + 1), ROW_COUNT).reduce_max() else 1


@always_inline
def _solve_tile[use_bias: Bool, W: SIMDLength, serial: Bool](world: PhysicsWorld, tile: Int, h: Float32, lane: Int):
    comptime F32W = SIMD[DType.float32, W]
    var t = _tile(world, tile)
    var at = _arms(world, tile)
    var pair = _PairTile[W].load(world, t)
    var n = _get3[W](t, ROW_N)
    var tt = _get3[W](t, ROW_T)
    var uu = _get3[W](t, ROW_U)
    var mu = _get[W](t, ROW_FRICTION)
    var points = Int(_get_u32[W](t, ROW_COUNT).reduce_max())
    var zero = F32W(0.0)
    var one = F32W(1.0)
    var on = _only[W](lane)
    var inv_h = F32W(Float32(1.0) / h)
    var gravity_n = _get[W](t, ROW_GRAVITY_N) * F32W(h)
    var bounces = _get[W](t, ROW_RESTITUTION).gt(zero).reduce_or()
    for k in range(points if bounces else 0):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, rb = _get_arms[W](at, k)
        # Speed at the surface of a point about to cross it, before any point pushes back: undo the
        # gravity of a substep that has not moved yet, then fall the remaining gap.
        var vn = pair.slip(ra, rb).dot(n)
        var v0 = vn
        comptime if use_bias:
            v0 = vn - gravity_n
        var gap = max(_get[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_SEP) * inv_h, zero)
        var hit = -sqrt(max(v0 * v0 - F32W(2.0) * gravity_n * gap, zero))
        var fast = vn.lt(F32W(-RESTITUTION_THRESHOLD)) & (vn + gap).lt(zero)
        fast = fast & _get_u32[W](t, ROW_COUNT).gt(SIMD[DType.uint32, W](UInt32(k)))
        comptime if serial:
            fast = fast & on
        var approach = _get[W](t, row + PT_APPROACH)
        _put(t, row + PT_APPROACH, fast.select(min(approach, hit), approach))

    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, rb = _get_arms[W](at, k)
        var jt = _get[W](t, row + PT_JT)
        var ju = _get[W](t, row + PT_JU)
        var dv = pair.slip(ra, rb)
        var j = _cone(
            jt, ju, dv.dot(tt), dv.dot(uu),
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
        pair.push(ra, rb, tt * (nt - jt) + uu * (nu - ju))

    var rate = _get[W](t, ROW_BIAS_RATE)
    var mass_scale = _get[W](t, ROW_MASS_SCALE)
    var impulse_scale = _get[W](t, ROW_IMPULSE_SCALE)
    var bias = Array[F32W, MAX_PATCH_POINTS](fill=zero)
    var even = _EvenPush[W].empty()
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, rb = _get_arms[W](at, k)
        var sep = _get[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_SEP)
        var apart = sep.gt(zero)
        bias[k] = apart.select(sep * inv_h, zero)
        var give = zero
        comptime if use_bias:
            bias[k] = apart.select(bias[k], max(rate * sep, F32W(-MAX_PUSH_SPEED)))
            give = apart.select(zero, impulse_scale / (mass_scale * _get[W](t, row + PT_MASS_N)))
        even.add(
            _get_u32[W](t, ROW_COUNT).gt(SIMD[DType.uint32, W](UInt32(k))),
            ra, rb, _get[W](t, row + PT_JN), bias[k], give,
        )
    var shared = even.apply(pair, n, on if serial else SIMD[DType.bool, W](fill=True)) if points > 1 else zero
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, rb = _get_arms[W](at, k)
        var jn = _get_u32[W](t, ROW_COUNT).gt(SIMD[DType.uint32, W](UInt32(k))).select(_get[W](t, row + PT_JN) + shared, zero)
        var vn = pair.slip(ra, rb).dot(n)
        var ms = one
        var keep = zero
        comptime if use_bias:
            var apart = _get[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_SEP).gt(zero)
            ms = apart.select(one, mass_scale)
            keep = apart.select(zero, impulse_scale)
        var new = max(jn - _get[W](t, row + PT_MASS_N) * ms * (vn + bias[k]) - keep * jn, zero)
        comptime if serial:
            new = on.select(new, jn)
        _put(t, row + PT_JN, new)
        comptime if not use_bias:
            var total = _get[W](t, row + PT_SUM) + new
            comptime if serial:
                total = on.select(total, _get[W](t, row + PT_SUM))
            _put(t, row + PT_SUM, total)
        pair.push(ra, rb, n * (new - jn))
    pair.store[serial](world, lane)


def solve_contacts[use_bias: Bool](world: PhysicsWorld, starts: GroupStarts, h: Float32):
    """One Gauss-Seidel sweep over every contact, friction first so that non-penetration wins."""
    for c in range(CONTACT_COLORS):
        var t = starts[c]
        while t < starts[c + 1]:
            var tiles = _tiles_at(world, t, starts[c + 1])
            comptime if not use_bias:
                for i in range(tiles):
                    _pose_tile(world, t + i)
            if tiles == 2:
                _solve_tile[use_bias, 2 * TILE_WIDTH, False](world, t, h, 0)
            else:
                _solve_tile[use_bias, TILE_WIDTH, False](world, t, h, 0)
            t += tiles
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
    var pair = _PairTile[W].load(world, t)
    var n = _get3[W](t, ROW_N)
    var tt = _get3[W](t, ROW_T)
    var uu = _get3[W](t, ROW_U)
    var round_a = _get[W](t, ROW_ROUND_A)
    var round_b = _get[W](t, ROW_ROUND_B)
    var points = Int(_get_u32[W](t, ROW_COUNT).reduce_max())
    var none = Vec3Lanes(F32W(0.0), F32W(0.0), F32W(0.0))
    var push = none
    var lost_a = none
    var lost_b = none
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var j = n * _get[W](t, row + PT_JN) + tt * _get[W](t, row + PT_JT) + uu * _get[W](t, row + PT_JU)
        var ra, rb = _get_arms[W](at, k)
        push = push + j
        lost_a = lost_a + pair.wa.cross(ra - n * round_a).cross(j)
        lost_b = lost_b + pair.wb.cross(rb + n * round_b).cross(j)
    var error = (lost_a.dot(pair.ia.mul(lost_a)) + lost_b.dot(pair.ib.mul(lost_b))) * F32W(h * h)
    var room = push.dot(push) * (pair.ma + pair.mb) * F32W(WARM_ERROR)
    var over = error.gt(room)
    comptime if serial:
        over = over & _only[W](lane)
    var keep = over.select(room / over.select(error, F32W(1.0)), F32W(1.0))
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, rb = _get_arms[W](at, k)
        var jn = _get[W](t, row + PT_JN) * keep
        var jt = _get[W](t, row + PT_JT) * keep
        var ju = _get[W](t, row + PT_JU) * keep
        _put(t, row + PT_JN, jn)
        _put(t, row + PT_JT, jt)
        _put(t, row + PT_JU, ju)
        pair.push(ra, rb, n * jn + tt * jt + uu * ju)
    pair.store[serial](world, lane)


def warm_start_contacts(world: PhysicsWorld, starts: GroupStarts, h: Float32):
    """Applies the impulses of the previous substep."""
    for c in range(CONTACT_COLORS):
        var t = starts[c]
        while t < starts[c + 1]:
            var tiles = _tiles_at(world, t, starts[c + 1])
            if tiles == 2:
                _warm_tile[2 * TILE_WIDTH, False](world, t, h, 0)
            else:
                _warm_tile[TILE_WIDTH, False](world, t, h, 0)
            t += tiles
    for t in range(starts[CONTACT_COLORS], starts[CONTACT_COLORS + 1]):
        for lane in range(TILE_WIDTH):
            _warm_tile[TILE_WIDTH, True](world, t, h, lane)


@always_inline
def _bounce_tile[serial: Bool](world: PhysicsWorld, tile: Int, lane: Int) -> Bool:
    var t = _tile(world, tile)
    var at = _arms(world, tile)
    var e = _get(t, ROW_RESTITUTION)
    var zero = TileF32(0.0)
    if not e.gt(zero).reduce_or():
        return False
    var points = Int(_get_u32(t, ROW_COUNT).reduce_max())
    var any = False
    var pushed = zero
    for k in range(points):
        any = any or _get(t, ROW_POINTS + k * POINT_ROWS + PT_APPROACH).lt(zero).reduce_or()
        pushed = pushed + _get(t, ROW_POINTS + k * POINT_ROWS + PT_SUM)
    if not any:
        return False
    # A joint may have moved the bodies since the last sweep.
    _pose_tile(world, tile)
    var pair = _PairTile[TILE_WIDTH].load(world, t)
    var n = _get3(t, ROW_N)
    var tt = _get3(t, ROW_T)
    var uu = _get3(t, ROW_U)
    var mu = _get(t, ROW_FRICTION)
    var on = _only(lane)
    var even = _EvenPush[TILE_WIDTH].empty()
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var approach = _get(t, row + PT_APPROACH)
        var ra, rb = _get_arms[TILE_WIDTH](at, k)
        even.add(
            approach.lt(zero) & e.gt(zero) & pushed.gt(zero), ra, rb, _get(t, row + PT_RN), e * approach, zero,
        )
    var shared = even.apply(pair, n, on if serial else TileBool(fill=True)) if points > 1 else zero
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra, rb = _get_arms[TILE_WIDTH](at, k)
        var approach = _get(t, row + PT_APPROACH)
        var active = approach.lt(zero) & e.gt(zero) & pushed.gt(zero)
        comptime if serial:
            active = active & on
        var before = _get(t, row + PT_RN)
        var jn = active.select(before + shared, before)
        var vn = pair.slip(ra, rb).dot(n)
        var new = active.select(max(jn - _get(t, row + PT_MASS_N) * (vn + e * approach), zero), jn)
        _put(t, row + PT_RN, new)
        _put(t, row + PT_SUM, _get(t, row + PT_SUM) + (new - before))
        pair.push(ra, rb, n * (new - jn))
        # The rebound has its own share of the friction cone.
        var jt = _get(t, row + PT_RT)
        var ju = _get(t, row + PT_RU)
        var dv = pair.slip(ra, rb)
        var j = _cone(
            jt, ju, dv.dot(tt), dv.dot(uu),
            _get(t, row + PT_MASS_TT), _get(t, row + PT_MASS_TU), _get(t, row + PT_MASS_UU),
            _get(t, row + PT_SLIP), mu * new,
        )
        var nt = active.select(j[0], jt)
        var nu = active.select(j[1], ju)
        _put(t, row + PT_RT, nt)
        _put(t, row + PT_RU, nu)
        pair.push(ra, rb, tt * (nt - jt) + uu * (nu - ju))
    pair.store[serial](world, lane)
    return True


def bounce_contacts(world: PhysicsWorld, starts: GroupStarts) -> Bool:
    """One restitution sweep. Returns False when no contact hit fast enough to bounce."""
    var any = False
    for t in range(starts[CONTACT_COLORS]):
        any = _bounce_tile[False](world, t, 0) or any
    for t in range(starts[CONTACT_COLORS], starts[CONTACT_COLORS + 1]):
        for lane in range(TILE_WIDTH):
            any = _bounce_tile[True](world, t, lane) or any
    return any


def store_patches(mut world: PhysicsWorld, patches: PatchPtr, count: Int):
    """Moves impulses and end-of-step separations from the tiles back to the patches, and publishes
    the points that carried an impulse or overlap. Needs the poses the step started from."""
    var out = world.contacts_ptr()
    var began = world.u64_col(world.off_began)
    var n = 0
    for i in range(count):
        var p = patches[unsafe_offset=i]
        var a = Int(p.body_a)
        var t = _tile(world, Int(p.slot) // TILE_WIDTH)
        var lane = Int(p.slot) % TILE_WIDTH
        var da = load_displacement(world, a)
        var db = load_displacement(world, Int(p.body_b))
        var shift = (db[0] - da[0]).dot(p.normal)
        var center = Vec3f(
            world.f32_col(world.off_px)[unsafe_offset=a],
            world.f32_col(world.off_py)[unsafe_offset=a],
            world.f32_col(world.off_pz)[unsafe_offset=a],
        ) + da[0]
        var first = n
        for k in range(Int(p.count)):
            var row = ROW_POINTS + k * POINT_ROWS
            var ra = p.point(k)
            var rb = Vec3f(
                t[unsafe_offset=(row + PT_B) * TILE_WIDTH + lane],
                t[unsafe_offset=(row + PT_B + 1) * TILE_WIDTH + lane],
                t[unsafe_offset=(row + PT_B + 2) * TILE_WIDTH + lane],
            )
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
        p.flags = (PATCH_TOUCHING | (UInt32(0) if before else PATCH_BEGAN)) if n > first else UInt32(0)
        for c in range(first, n):
            var bit = UInt64(1) << UInt64(c & 63)
            var word = began[unsafe_offset=c >> 6]
            began[unsafe_offset=c >> 6] = (word & ~bit) if before else (word | bit)
        patches[unsafe_offset=i] = p
    world.stats.contact_count = UInt32(n)
    var entity = world.u64_col(world.off_entity)
    var kept = world.u64_col(world.off_contact_entity)
    for i in range(0, world.high_water, TILE_WIDTH):
        kept.unsafe_store[width=TILE_WIDTH](i, entity.unsafe_load[width=TILE_WIDTH](i))
