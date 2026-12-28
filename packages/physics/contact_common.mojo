"""Shared contact tile layout, math helpers, and Coulomb cone projection."""

from std.math import sqrt
from std.memory import bitcast
from std.sys import size_of
from math.vec import PI, TILE_WIDTH, TileF32, Vec3Lanes, Vec3Tile
from math.xform import QuatTile, TileBool
from .contact import MAX_PATCH_POINTS, ContactPatch
from .dynamics import RowLanes, RowPtr, scatter_motion, state_row
from .inertia import SymMat3Lanes
from .storage import ARM_ROWS, CONTACT_COLORS, CONTACT_TILE_ROWS, PATCHES_PER_BODY
from .world import PhysicsWorld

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
comptime ROW_APART: Int = 24  # From the center of A to that of B, as `ContactPatch` keeps it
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
    comptime assert (PATCHES // TILE_WIDTH + CONTACT_COLORS + 2) * ARM_TILE_ROWS * TILE_WIDTH * 4 <= PATCHES * size_of[ContactPatch]()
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


@always_inline
def _put_masses(t: RowPtr, row: Int, used: TileBool, kn: TileF32, ktt: TileF32, kuu: TileF32, ktu: TileF32):
    """Effective masses of the point at `row`, from its compliance along the axes of the contact."""
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var tt = used.select(ktt, one)
    var uu = used.select(kuu, one)
    var tu = used.select(ktu, zero)
    var inv_det = one / (tt * uu - tu * tu)
    var mean = (tt + uu) * TileF32(0.5)
    var half = (tt - uu) * TileF32(0.5)
    _put(t, row + PT_MASS_N, used.select(one / used.select(kn, one), zero))
    _put(t, row + PT_MASS_TT, used.select(uu * inv_det, zero))
    _put(t, row + PT_MASS_TU, used.select(-tu * inv_det, zero))
    _put(t, row + PT_MASS_UU, used.select(tt * inv_det, zero))
    _put(t, row + PT_SLIP, used.select(one / (mean + sqrt(half * half + tu * tu)), zero))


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

    @staticmethod
    @always_inline
    def around(n: Vec3Lanes[Self.W]) -> Self:
        """The axes of `tangent_basis`."""
        comptime F32W = SIMD[DType.float32, Self.W]
        var s = n.z.ge(F32W(0.0)).select(F32W(1.0), F32W(-1.0))
        var a = F32W(-1.0) / (s + n.z)
        var b = n.x * n.y * a
        return Self(
            Vec3Lanes(F32W(1.0) + s * n.x * n.x * a, s * b, -s * n.x), Vec3Lanes(b, s + n.y * n.y * a, -n.y), n
        )

    @always_inline
    def into(self, v: Vec3Lanes[Self.W]) -> Vec3Lanes[Self.W]:
        return Vec3Lanes(v.dot(self.t), v.dot(self.u), v.dot(self.n))

    @always_inline
    def out(self, v: Vec3Lanes[Self.W]) -> Vec3Lanes[Self.W]:
        return self.t * v.x + self.u * v.y + self.n * v.z


@always_inline
def _store_lane(world: PhysicsWorld, idx: Int, r: RowLanes[_], k: Int):
    state_row(world, idx, 0).unsafe_store[width=TILE_WIDTH](
        0, TileF32(r.a[k], r.b[k], r.c[k], r.d[k], r.e[k], r.f[k], r.g[k], r.h[k])
    )


@always_inline
def _store_pair[W: SIMDLength, //, serial: Bool](
    world: PhysicsWorld, a_idx: SIMD[DType.uint32, W], b_idx: SIMD[DType.uint32, W], a: RowLanes[W], b: RowLanes[W], lane: Int
):
    """Stores the velocities of both bodies of every lane, or of `lane` alone."""
    comptime if serial:
        _store_lane(world, Int(a_idx[lane]), a, lane)
        _store_lane(world, Int(b_idx[lane]), b, lane)
    else:
        scatter_motion(world, a_idx, a)
        scatter_motion(world, b_idx, b)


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
