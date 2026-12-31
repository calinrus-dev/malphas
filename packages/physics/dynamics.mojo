"""Solver bodies: velocity rows, exact free flight, and momentum-conserving rotation.

Each solver body is four 8-float rows inside the world slab:

    0: vx vy vz invm  wx wy wz 0        velocity
    1: dx dy dz 0     tx ty tz tw       displacement and turn since the start of the step
    2: xx yy zz invm  xy xz yz 0        world inverse inertia at the current orientation
    3: qx qy qz qw    ix iy iz 0        orientation and local inverse inertia

Rows load straight into W = 8 tiles, and body `capacity` is a massless one for unused lanes.
"""

from std.math import exp, sqrt
from math.vec import TILE_WIDTH, TileF32, Vec3Tile, Vec3f
from math.xform import (
    Quat, QuatTile, TileBool, TileU32, quat_mul_tile, quat_normalize_tile, sincos_tile_fast,
)
from .inertia import SymMat3Tile, SymMat3f
from .jobs import BODY_GRAIN, CrewPtr, LoopArgs, run_loop
from .storage import STATE_FLOATS
from .types import BODY_FLAG_ALIVE, BODY_FLAG_DYNAMIC, BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING
from .world import PhysicsWorld, _clear_state_row

# The impulses of the last substep are only a guess for the next one, and applied to bodies that
# have turned since they add energy. They fade once that exceeds this share of their own.
comptime WARM_ERROR: Float32 = 1e-3

comptime RowPtr = Pointer[Float32, MutUntrackedOrigin]


@always_inline
def state_row(world: PhysicsWorld, idx: Int, row: Int) -> RowPtr:
    return world.f32_col(world.arrays.state + (idx * STATE_FLOATS + row * TILE_WIDTH) * 4)


@fieldwise_init
struct Motion(TrivialRegisterPassable):
    """Velocity and inverse mass of one solver body."""
    var v: Vec3f
    var w: Vec3f
    var inv_m: Float32


@always_inline
def load_motion(world: PhysicsWorld, idx: Int) -> Motion:
    var r = state_row(world, idx, 0).unsafe_load[width=TILE_WIDTH](0)
    return Motion(Vec3f(r[0], r[1], r[2]), Vec3f(r[4], r[5], r[6]), r[3])


@always_inline
def store_motion(world: PhysicsWorld, idx: Int, m: Motion):
    state_row(world, idx, 0).unsafe_store[width=TILE_WIDTH](
        0, TileF32(m.v.x, m.v.y, m.v.z, m.inv_m, m.w.x, m.w.y, m.w.z, 0.0)
    )


@always_inline
def load_displacement(world: PhysicsWorld, idx: Int) -> Tuple[Vec3f, Quat]:
    """Translation and rotation of a body since the start of the step."""
    var r = state_row(world, idx, 1).unsafe_load[width=TILE_WIDTH](0)
    return Vec3f(r[0], r[1], r[2]), Quat(r[4], r[5], r[6], r[7])


@always_inline
def load_inv_inertia(world: PhysicsWorld, idx: Int) -> SymMat3f:
    var r = state_row(world, idx, 2).unsafe_load[width=TILE_WIDTH](0)
    return SymMat3f(r[0], r[1], r[2], r[4], r[5], r[6])


@always_inline
def load_orientation(world: PhysicsWorld, idx: Int) -> Quat:
    var r = state_row(world, idx, 3).unsafe_load[width=TILE_WIDTH](0)
    return Quat(r[0], r[1], r[2], r[3])


@fieldwise_init
struct RowLanes[W: SIMDLength](TrivialRegisterPassable):
    """Eight components of `W` bodies. With `W` = 8 also eight 8-float rows, one per body."""
    var a: SIMD[DType.float32, Self.W]
    var b: SIMD[DType.float32, Self.W]
    var c: SIMD[DType.float32, Self.W]
    var d: SIMD[DType.float32, Self.W]
    var e: SIMD[DType.float32, Self.W]
    var f: SIMD[DType.float32, Self.W]
    var g: SIMD[DType.float32, Self.W]
    var h: SIMD[DType.float32, Self.W]


comptime RowBlock = RowLanes[TILE_WIDTH]


comptime RowHalf = SIMD[DType.float32, 4]


@always_inline
def turned_halves(a: TileF32, b: TileF32, c: TileF32, d: TileF32) -> Tuple[TileF32, TileF32, TileF32, TileF32]:
    """Turns the rows of the 4 x 4 block in each half into its columns, and back."""
    var ab0 = a.shuffle[0, 8, 1, 9, 4, 12, 5, 13](b)
    var ab1 = a.shuffle[2, 10, 3, 11, 6, 14, 7, 15](b)
    var cd0 = c.shuffle[0, 8, 1, 9, 4, 12, 5, 13](d)
    var cd1 = c.shuffle[2, 10, 3, 11, 6, 14, 7, 15](d)
    return (
        ab0.shuffle[0, 1, 8, 9, 4, 5, 12, 13](cd0), ab0.shuffle[2, 3, 10, 11, 6, 7, 14, 15](cd0),
        ab1.shuffle[0, 1, 8, 9, 4, 5, 12, 13](cd1), ab1.shuffle[2, 3, 10, 11, 6, 7, 14, 15](cd1),
    )


@always_inline
def two_halves(p: RowPtr, q: RowPtr) -> TileF32:
    return TileF32(0.0).insert[offset=0](p.unsafe_load[width=4](0)).insert[offset=4](q.unsafe_load[width=4](0))


@always_inline
def gather_row[W: SIMDLength, //](world: PhysicsWorld, idx: SIMD[DType.uint32, W], row: Int) -> RowLanes[W]:
    """Loads one state row of `W` bodies as eight components."""
    var base = state_row(world, 0, row)
    var none = SIMD[DType.float32, W](0.0)
    var out = RowLanes[W](none, none, none, none, none, none, none, none)
    comptime for i in range(0, W, TILE_WIDTH):
        var p0 = base.unsafe_offset(Int(idx[i + 0]) * STATE_FLOATS)
        var p1 = base.unsafe_offset(Int(idx[i + 1]) * STATE_FLOATS)
        var p2 = base.unsafe_offset(Int(idx[i + 2]) * STATE_FLOATS)
        var p3 = base.unsafe_offset(Int(idx[i + 3]) * STATE_FLOATS)
        var p4 = base.unsafe_offset(Int(idx[i + 4]) * STATE_FLOATS)
        var p5 = base.unsafe_offset(Int(idx[i + 5]) * STATE_FLOATS)
        var p6 = base.unsafe_offset(Int(idx[i + 6]) * STATE_FLOATS)
        var p7 = base.unsafe_offset(Int(idx[i + 7]) * STATE_FLOATS)
        var a, b, c, d = turned_halves(two_halves(p0, p4), two_halves(p1, p5), two_halves(p2, p6), two_halves(p3, p7))
        var e, f, g, h = turned_halves(
            two_halves(p0.unsafe_offset(4), p4.unsafe_offset(4)), two_halves(p1.unsafe_offset(4), p5.unsafe_offset(4)),
            two_halves(p2.unsafe_offset(4), p6.unsafe_offset(4)), two_halves(p3.unsafe_offset(4), p7.unsafe_offset(4)),
        )
        out.a = out.a.insert[offset=i](a)
        out.b = out.b.insert[offset=i](b)
        out.c = out.c.insert[offset=i](c)
        out.d = out.d.insert[offset=i](d)
        out.e = out.e.insert[offset=i](e)
        out.f = out.f.insert[offset=i](f)
        out.g = out.g.insert[offset=i](g)
        out.h = out.h.insert[offset=i](h)
    return out


@always_inline
def _store_row[some: Bool](base: RowPtr, idx: UInt32, chosen: Bool, low: RowHalf, high: RowHalf):
    comptime if some:
        if not chosen:
            return
    var row = base.unsafe_offset(Int(idx) * STATE_FLOATS)
    row.unsafe_store[width=4](0, low)
    row.unsafe_store[width=4](4, high)


@always_inline
def scatter_motion[W: SIMDLength, //](world: PhysicsWorld, idx: SIMD[DType.uint32, W], block: RowLanes[W]):
    """Stores the velocities of the bodies with mass."""
    scatter_moving(world, idx, 0, block, block.d.gt(SIMD[DType.float32, W](0.0)))


@always_inline
def scatter_moving[W: SIMDLength, //](
    world: PhysicsWorld, idx: SIMD[DType.uint32, W], row: Int, block: RowLanes[W], moving: SIMD[DType.bool, W]
):
    """Stores one state row of the bodies in `moving`, which have mass. Every thread reads the fixed ones and the one
    that stands in for an empty lane, so none writes them."""
    if moving.reduce_and():
        _scatter_lanes[False](world, idx, row, block, moving)
    else:
        _scatter_lanes[True](world, idx, row, block, moving)


@always_inline
def scatter_row[W: SIMDLength, //](world: PhysicsWorld, idx: SIMD[DType.uint32, W], row: Int, block: RowLanes[W]):
    _scatter_lanes[False](world, idx, row, block, SIMD[DType.bool, W](fill=True))


@always_inline
def _scatter_lanes[W: SIMDLength, //, some: Bool](
    world: PhysicsWorld, idx: SIMD[DType.uint32, W], row: Int, block: RowLanes[W], chosen: SIMD[DType.bool, W]
):
    var base = state_row(world, 0, row)
    comptime for i in range(0, W, TILE_WIDTH):
        var p0, p1, p2, p3 = turned_halves(
            block.a.slice[TILE_WIDTH, offset=i](), block.b.slice[TILE_WIDTH, offset=i](),
            block.c.slice[TILE_WIDTH, offset=i](), block.d.slice[TILE_WIDTH, offset=i](),
        )
        var q0, q1, q2, q3 = turned_halves(
            block.e.slice[TILE_WIDTH, offset=i](), block.f.slice[TILE_WIDTH, offset=i](),
            block.g.slice[TILE_WIDTH, offset=i](), block.h.slice[TILE_WIDTH, offset=i](),
        )
        _store_row[some](base, idx[i + 0], chosen[i + 0], p0.slice[4, offset=0](), q0.slice[4, offset=0]())
        _store_row[some](base, idx[i + 1], chosen[i + 1], p1.slice[4, offset=0](), q1.slice[4, offset=0]())
        _store_row[some](base, idx[i + 2], chosen[i + 2], p2.slice[4, offset=0](), q2.slice[4, offset=0]())
        _store_row[some](base, idx[i + 3], chosen[i + 3], p3.slice[4, offset=0](), q3.slice[4, offset=0]())
        _store_row[some](base, idx[i + 4], chosen[i + 4], p0.slice[4, offset=4](), q0.slice[4, offset=4]())
        _store_row[some](base, idx[i + 5], chosen[i + 5], p1.slice[4, offset=4](), q1.slice[4, offset=4]())
        _store_row[some](base, idx[i + 6], chosen[i + 6], p2.slice[4, offset=4](), q2.slice[4, offset=4]())
        _store_row[some](base, idx[i + 7], chosen[i + 7], p3.slice[4, offset=4](), q3.slice[4, offset=4]())


@always_inline
def gather_col(world: PhysicsWorld, off: Int, idx: TileU32) -> TileF32:
    var p = world.f32_col(off)
    return TileF32(
        p[unsafe_offset=Int(idx[0])], p[unsafe_offset=Int(idx[1])],
        p[unsafe_offset=Int(idx[2])], p[unsafe_offset=Int(idx[3])],
        p[unsafe_offset=Int(idx[4])], p[unsafe_offset=Int(idx[5])],
        p[unsafe_offset=Int(idx[6])], p[unsafe_offset=Int(idx[7])],
    )


@always_inline
def decay_factors(x: TileF32) -> Tuple[TileF32, TileF32, TileF32]:
    """`exp(-x)`, `(1 - exp(-x)) / x` and `(x - 1 + exp(-x)) / x^2` for x >= 0, down to x = 0.

    With x = damping * t they integrate v' = g - damping * v exactly:
    v(t) = v0 * e + g * t * p1 and dx = v0 * t * p1 + g * t^2 * p2.
    """
    var one = TileF32(1.0)
    # Series below 0.25, where the closed forms cancel. The first dropped term is 2e-9.
    var t7 = one - x * TileF32(1.0 / 8.0)
    var t6 = one - x * TileF32(1.0 / 7.0) * t7
    var t5 = one - x * TileF32(1.0 / 6.0) * t6
    var t4 = one - x * TileF32(1.0 / 5.0) * t5
    var t3 = one - x * TileF32(1.0 / 4.0) * t4
    var p2 = TileF32(0.5) * (one - x * TileF32(1.0 / 3.0) * t3)
    var p1 = one - x * p2
    var e = one - x * p1
    var large = x.gt(TileF32(0.25))
    if large.reduce_or():
        var safe = large.select(x, one)
        var el = exp(-safe)
        var l1 = (one - el) / safe
        e = large.select(el, e)
        p1 = large.select(l1, p1)
        p2 = large.select((one - l1) / safe, p2)
    return (e, p1, p2)


@always_inline
def _exp_quat(r: Vec3Tile) -> QuatTile:
    """Unit quaternion of a rotation vector."""
    var r2 = r.dot(r)
    var angle = sqrt(r2)
    var sc = sincos_tile_fast(angle * TileF32(0.5))
    var tiny = r2.lt(TileF32(1e-8))
    var s = tiny.select(TileF32(0.5) - r2 * TileF32(1.0 / 48.0), sc[0] / tiny.select(TileF32(1.0), angle))
    return QuatTile(r.x * s, r.y * s, r.z * s, sc[1])


@always_inline
def _rotate(q: QuatTile, v: Vec3Tile) -> Vec3Tile:
    """Rotation that keeps lengths even when |q| is off by a rounding error."""
    var two = TileF32(2.0) / q.x.fma(q.x, q.y.fma(q.y, q.z.fma(q.z, q.w * q.w)))
    var u = Vec3Tile(q.x, q.y, q.z)
    var t = u.cross(v) * two
    return v + t * q.w + u.cross(t)


@always_inline
def _spin_axis[axis: Int](mut q: QuatTile, mut l: Vec3Tile, rate: TileF32):
    """Turns the body about its own axis by `rate * l[axis]`, keeping the world momentum."""
    var li = l.x if axis == 0 else (l.y if axis == 1 else l.z)
    var sc = sincos_tile_fast(rate * li * TileF32(0.5))
    var s = sc[0]
    var c = sc[1]
    var sin_a = TileF32(2.0) * s * c
    var cos_a = TileF32(1.0) - TileF32(2.0) * s * s
    comptime if axis == 0:
        q = QuatTile(q.w * s + q.x * c, q.y * c + q.z * s, q.z * c - q.y * s, q.w * c - q.x * s)
        l = Vec3Tile(l.x, cos_a * l.y + sin_a * l.z, cos_a * l.z - sin_a * l.y)
    elif axis == 1:
        q = QuatTile(q.x * c - q.z * s, q.y * c + q.w * s, q.z * c + q.x * s, q.w * c - q.y * s)
        l = Vec3Tile(cos_a * l.x - sin_a * l.z, l.y, cos_a * l.z + sin_a * l.x)
    else:
        q = QuatTile(q.x * c + q.y * s, q.y * c - q.x * s, q.z * c + q.w * s, q.w * c - q.z * s)
        l = Vec3Tile(cos_a * l.x + sin_a * l.y, cos_a * l.y - sin_a * l.x, l.z)


@always_inline
def _part(change: TileF32) -> TileF32:
    """Factor of a component whose square changes by `change`, zero once only rounding is left."""
    var part = TileF32(1.0) + change
    return part.gt(TileF32(1e-6)).select(sqrt(max(part, TileF32(0.0))), TileF32(0.0))


@always_inline
def _restore_energy(mut q: QuatTile, mut l: Vec3Tile, start: Vec3Tile, i: Vec3Tile):
    """Gives the body momentum `l` the length and the energy of `start`, and turns the body so that
    its world momentum stays.

    Moving `c * (i_k - mean)` of each squared component, with `mean` the energy over the squared
    length, keeps the length and changes the energy by c times the variance. A second pass serves
    the spins at which the first one uses up a component.
    """
    var tiny = TileF32(1e-12)
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var length = max(start.dot(start), TileF32(1e-30))
    var target = start.dot(Vec3Tile(i.x * start.x, i.y * start.y, i.z * start.z)) / length
    var fit = l
    for _ in range(2):
        var sq = Vec3Tile(fit.x * fit.x, fit.y * fit.y, fit.z * fit.z) * (one / max(fit.dot(fit), TileF32(1e-30)))
        var mean = sq.dot(i)
        var d = Vec3Tile(
            sq.x.gt(zero).select(i.x - mean, zero), sq.y.gt(zero).select(i.y - mean, zero),
            sq.z.gt(zero).select(i.z - mean, zero),
        )
        var c = (target - mean) / max(sq.dot(Vec3Tile(d.x * d.x, d.y * d.y, d.z * d.z)), tiny)
        # No component gives more than it has.
        c = min(max(c, -one / max(max(d.x, max(d.y, d.z)), tiny)), one / max(-min(d.x, min(d.y, d.z)), tiny))
        fit = Vec3Tile(fit.x * _part(c * d.x), fit.y * _part(c * d.y), fit.z * _part(c * d.z))
    fit = fit * sqrt(length / max(fit.dot(fit), TileF32(1e-30)))
    # The shortest turn from `fit` to `l`
    var turn = fit.cross(l) * (one / length)
    q = quat_normalize_tile(quat_mul_tile(q, QuatTile(turn.x, turn.y, turn.z, one + fit.dot(l) / length)))
    l = fit


@always_inline
def turn_free(mut q: QuatTile, mut w: Vec3Tile, inv_i: Vec3Tile, h: TileF32):
    """Advances free rotation by `h`, gyroscopic effect included.

    The kinetic energy splits into a sphere with the middle inverse moment `m` and one term per
    axis, (inv_i - m) * l^2 / 2. The sphere turns the body about its momentum, each term about
    one body axis, all in closed form, and the axis terms are composed symmetrically (Strang).
    World angular momentum is conserved to rounding. A body with two equal moments leaves one
    axis term, so spheres, capsules and square prisms follow the exact solution; for the rest
    `_restore_energy` takes back what the split adds or loses, at any speed.
    """
    var b = _rotate(QuatTile(-q.x, -q.y, -q.z, q.w), w)
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var m = max(min(inv_i.x, inv_i.y), min(max(inv_i.x, inv_i.y), inv_i.z))
    var turns = m.gt(zero)  # A kinematic body has no inertia and keeps its angular velocity
    var scale = one / turns.select(m, one)
    # Inverse moments and momentum in units of the middle one: the momentum itself can overflow.
    var i = Vec3Tile(turns.select(inv_i.x * scale, one), turns.select(inv_i.y * scale, one), turns.select(inv_i.z * scale, one))
    var l = Vec3Tile(b.x / i.x, b.y / i.y, b.z / i.z)
    q = quat_mul_tile(q, _exp_quat(l * h))
    var dx = i.x - one
    var dy = i.y - one
    var dz = i.z - one
    var round_body = dx.eq(zero) & dy.eq(zero) & dz.eq(zero)
    if not round_body.reduce_and():
        var half = h * TileF32(0.5)
        var start = l
        var rolled = q
        # The axis of the middle moment has no term, and a tile of one shape skips it.
        var about_x = dx.ne(zero).reduce_or()
        var about_y = dy.ne(zero).reduce_or()
        if about_x:
            _spin_axis[0](q, l, dx * half)
        if about_y:
            _spin_axis[1](q, l, dy * half)
        if dz.ne(zero).reduce_or():
            _spin_axis[2](q, l, dz * h)
        if about_y:
            _spin_axis[1](q, l, dy * half)
        if about_x:
            _spin_axis[0](q, l, dx * half)
        _restore_energy(q, l, start, i)
        var r = _rotate(q, Vec3Tile(i.x * l.x, i.y * l.y, i.z * l.z))
        # A round body keeps its bits whatever lies in the other lanes, even an empty slot.
        w = Vec3Tile(round_body.select(w.x, r.x), round_body.select(w.y, r.y), round_body.select(w.z, r.z))
        q = QuatTile(
            round_body.select(rolled.x, q.x), round_body.select(rolled.y, q.y), round_body.select(rolled.z, q.z),
            round_body.select(rolled.w, q.w),
        )
    q = quat_normalize_tile(q)


@always_inline
def world_inv_inertia_tile(q: QuatTile, inv_i: Vec3Tile) -> SymMat3Tile:
    """R * diag(inv_i) * R^T, exactly diagonal for a sphere."""
    var two = TileF32(2.0)
    var one = TileF32(1.0)
    var xx = q.x * q.x; var yy = q.y * q.y; var zz = q.z * q.z
    var xy = q.x * q.y; var xz = q.x * q.z; var yz = q.y * q.z
    var wx = q.w * q.x; var wy = q.w * q.y; var wz = q.w * q.z
    var r1 = Vec3Tile(two * (xy - wz), one - two * (xx + zz), two * (yz + wx))
    var r2 = Vec3Tile(two * (xz + wy), two * (yz - wx), one - two * (xx + yy))
    # The rows of R are orthonormal, so the x moment is a multiple of the identity.
    var a = inv_i.y - inv_i.x
    var b = inv_i.z - inv_i.x
    return SymMat3Tile(
        inv_i.x + a * r1.x * r1.x + b * r2.x * r2.x,
        inv_i.x + a * r1.y * r1.y + b * r2.y * r2.y,
        inv_i.x + a * r1.z * r1.z + b * r2.z * r2.z,
        a * r1.x * r1.y + b * r2.x * r2.y,
        a * r1.x * r1.z + b * r2.x * r2.z,
        a * r1.y * r1.z + b * r2.y * r2.z,
    )


@always_inline
def active_tile(world: PhysicsWorld, i: Int) -> TileU32:
    return world.u32_col(world.arrays.active).unsafe_load[width=TILE_WIDTH](i)


@always_inline
def _gather_quat(world: PhysicsWorld, idx: TileU32) -> QuatTile:
    return QuatTile(
        gather_col(world, world.off_qx, idx), gather_col(world, world.off_qy, idx),
        gather_col(world, world.off_qz, idx), gather_col(world, world.off_qw, idx),
    )


def load_bodies(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Fills the state rows of the constrained bodies from the SoA columns."""
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH, TILE_WIDTH):
        var idx = active_tile(world, i)
        var q = _gather_quat(world, idx)
        var inv_i = Vec3Tile(
            gather_col(world, world.off_inv_ix, idx),
            gather_col(world, world.off_inv_iy, idx),
            gather_col(world, world.off_inv_iz, idx),
        )
        var m = world_inv_inertia_tile(q, inv_i)
        var inv_m = gather_col(world, world.off_inv_mass, idx)
        var half = Vec3Tile(
            gather_col(world, world.off_hx, idx), gather_col(world, world.off_hy, idx), gather_col(world, world.off_hz, idx)
        )
        scatter_row(world, idx, 0, RowBlock(
            gather_col(world, world.off_vx, idx), gather_col(world, world.off_vy, idx),
            gather_col(world, world.off_vz, idx), inv_m,
            gather_col(world, world.off_wx, idx), gather_col(world, world.off_wy, idx),
            gather_col(world, world.off_wz, idx), zero,
        ))
        scatter_row(world, idx, 1, RowBlock(zero, zero, zero, zero, zero, zero, zero, one))
        scatter_row(world, idx, 2, RowBlock(m.xx, m.yy, m.zz, inv_m, m.xy, m.xz, m.yz, zero))
        scatter_row(world, idx, 3, RowBlock(q.x, q.y, q.z, q.w, inv_i.x, inv_i.y, inv_i.z, half.dot(half)))
    return 0


def integrate_velocities(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Gravity and damping over one substep. Kinematic bodies keep their velocity."""
    var ht = TileF32(args.h)
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH, TILE_WIDTH):
        var idx = active_tile(world, i)
        var r = gather_row(world, idx, 0)
        var free = r.d.gt(zero)
        var lin = decay_factors(gather_col(world, world.off_lin_damp, idx) * ht)
        var ang = decay_factors(gather_col(world, world.off_ang_damp, idx) * ht)
        var e = free.select(lin[0], one)
        var gt = free.select(lin[1] * ht, zero)
        var ea = free.select(ang[0], one)
        scatter_row(world, idx, 0, RowBlock(
            r.a.fma(e, gt * TileF32(world.gravity_x)),
            r.b.fma(e, gt * TileF32(world.gravity_y)),
            r.c.fma(e, gt * TileF32(world.gravity_z)),
            r.d, r.e * ea, r.f * ea, r.g * ea, r.h,
        ))
    return 0


@always_inline
def turned_by(by: QuatTile, q: QuatTile) -> QuatTile:
    """Product of unit quaternions. One Newton step takes the rounding out of its length."""
    var p = quat_mul_tile(by, q)
    var k = TileF32(1.5) - TileF32(0.5) * (p.x * p.x + p.y * p.y + p.z * p.z + p.w * p.w)
    return QuatTile(p.x * k, p.y * k, p.z * k, p.w * k)


@always_inline
def _pick(first: TileBool, a: QuatTile, b: QuatTile) -> QuatTile:
    return QuatTile(first.select(a.x, b.x), first.select(a.y, b.y), first.select(a.z, b.z), first.select(a.w, b.w))


def integrate_positions(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Moves and turns the constrained bodies by one substep and refreshes their inertia."""
    var ht = TileF32(args.h)
    var zero = TileF32(0.0)
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH, TILE_WIDTH):
        var idx = active_tile(world, i)
        var r = gather_row(world, idx, 0)
        var dp = gather_row(world, idx, 1)
        var o = gather_row(world, idx, 3)
        var q = QuatTile(o.a, o.b, o.c, o.d)
        var inv_i = Vec3Tile(o.e, o.f, o.g)
        var w = Vec3Tile(r.e, r.f, r.g)
        # A round body turns about its spin, which stays, and so does its inertia
        var by = _exp_quat(w * ht)
        var dq = turned_by(by, QuatTile(dp.e, dp.f, dp.g, dp.h))
        var turned = turned_by(by, q)
        var even = inv_i.x.eq(inv_i.y) & inv_i.y.eq(inv_i.z)
        if not even.reduce_and():
            turn_free(q, w, inv_i, ht)
            var q0 = _gather_quat(world, idx)
            dq = _pick(even, dq, quat_mul_tile(q, QuatTile(-q0.x, -q0.y, -q0.z, q0.w)))
            turned = _pick(even, turned, q)
            var m = world_inv_inertia_tile(turned, inv_i)
            scatter_row(world, idx, 0, RowBlock(r.a, r.b, r.c, r.d, w.x, w.y, w.z, r.h))
            scatter_row(world, idx, 2, RowBlock(m.xx, m.yy, m.zz, r.d, m.xy, m.xz, m.yz, zero))
        scatter_row(world, idx, 1, RowBlock(
            r.a.fma(ht, dp.a), r.b.fma(ht, dp.b), r.c.fma(ht, dp.c), zero, dq.x, dq.y, dq.z, dq.w,
        ))
        scatter_row(world, idx, 3, RowBlock(turned.x, turned.y, turned.z, turned.w, inv_i.x, inv_i.y, inv_i.z, o.h))
    return 0


def store_bodies(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Writes the state rows of the constrained bodies back to the SoA columns."""
    var active = world.u32_col(world.arrays.active)
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH):
        var idx = Int(active[unsafe_offset=i])
        if idx == world.capacity or (i > begin * TILE_WIDTH and idx == Int(active[unsafe_offset=i - 1])):
            continue  # An empty lane
        var m = load_motion(world, idx)
        var d = load_displacement(world, idx)[0]
        var q = load_orientation(world, idx)
        world.f32_col(world.off_px)[unsafe_offset=idx] += d.x
        world.f32_col(world.off_py)[unsafe_offset=idx] += d.y
        world.f32_col(world.off_pz)[unsafe_offset=idx] += d.z
        world.f32_col(world.off_qx)[unsafe_offset=idx] = q.x
        world.f32_col(world.off_qy)[unsafe_offset=idx] = q.y
        world.f32_col(world.off_qz)[unsafe_offset=idx] = q.z
        world.f32_col(world.off_qw)[unsafe_offset=idx] = q.w
        world.f32_col(world.off_vx)[unsafe_offset=idx] = m.v.x
        world.f32_col(world.off_vy)[unsafe_offset=idx] = m.v.y
        world.f32_col(world.off_vz)[unsafe_offset=idx] = m.v.z
        world.f32_col(world.off_wx)[unsafe_offset=idx] = m.w.x
        world.f32_col(world.off_wy)[unsafe_offset=idx] = m.w.y
        world.f32_col(world.off_wz)[unsafe_offset=idx] = m.w.z
        if m.inv_m == Float32(0.0):
            # The turn that rounding left in the row of a fixed body would reach the contacts of later steps.
            _clear_state_row(world, idx)
    return 0


def fly_free_bodies(world: PhysicsWorld, crew: CrewPtr, dt: Float32, substeps: Int):
    """Advances the bodies that touch nothing by the closed-form solution for the whole step.

    Linear motion solves v' = g - c v, so a trajectory does not depend on the step length.
    Damped rotation is undamped rotation over the shorter time (1 - exp(-c t)) / c.
    """
    _ = run_loop[_fly_block](crew, world, body_tiles(world), BODY_GRAIN, LoopArgs.of(dt, substeps))


@always_inline
def body_tiles(world: PhysicsWorld) -> Int:
    return (world.high_water + TILE_WIDTH - 1) // TILE_WIDTH


def _fly_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    var dt = args.h
    var substeps = args.first
    var flags = world.u32_col(world.off_flags)
    var mark = world.u32_col(world.arrays.mark)
    var kinds = BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_KINEMATIC | BODY_FLAG_SLEEPING
    var t = TileF32(dt)
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH, TILE_WIDTH):
        var kind = flags.unsafe_load[width=TILE_WIDTH](i) & kinds
        var loose = mark.unsafe_load[width=TILE_WIDTH](i).eq(0)
        var dynamic = kind.eq(BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC) & loose
        var moves = dynamic | (kind.eq(BODY_FLAG_ALIVE | BODY_FLAG_KINEMATIC) & loose)
        if not moves.reduce_or():
            continue
        var lin = decay_factors(world.f32_col(world.off_lin_damp).unsafe_load[width=TILE_WIDTH](i) * t)
        var ang = decay_factors(world.f32_col(world.off_ang_damp).unsafe_load[width=TILE_WIDTH](i) * t)
        var e = dynamic.select(lin[0], one)
        var t1 = dynamic.select(lin[1], one) * t
        var gv = dynamic.select(t1, zero)
        var gx = dynamic.select(lin[2] * t * t, zero)
        _fly_axis(world.f32_col(world.off_px), world.f32_col(world.off_vx), i, moves, e, t1, gv, gx, world.gravity_x)
        _fly_axis(world.f32_col(world.off_py), world.f32_col(world.off_vy), i, moves, e, t1, gv, gx, world.gravity_y)
        _fly_axis(world.f32_col(world.off_pz), world.f32_col(world.off_vz), i, moves, e, t1, gv, gx, world.gravity_z)

        var wx = world.f32_col(world.off_wx).unsafe_load[width=TILE_WIDTH](i)
        var wy = world.f32_col(world.off_wy).unsafe_load[width=TILE_WIDTH](i)
        var wz = world.f32_col(world.off_wz).unsafe_load[width=TILE_WIDTH](i)
        if not (moves & (wx.ne(zero) | wy.ne(zero) | wz.ne(zero))).reduce_or():
            continue
        var q0 = QuatTile(
            world.f32_col(world.off_qx).unsafe_load[width=TILE_WIDTH](i),
            world.f32_col(world.off_qy).unsafe_load[width=TILE_WIDTH](i),
            world.f32_col(world.off_qz).unsafe_load[width=TILE_WIDTH](i),
            world.f32_col(world.off_qw).unsafe_load[width=TILE_WIDTH](i),
        )
        var inv_i = Vec3Tile(
            world.f32_col(world.off_inv_ix).unsafe_load[width=TILE_WIDTH](i),
            world.f32_col(world.off_inv_iy).unsafe_load[width=TILE_WIDTH](i),
            world.f32_col(world.off_inv_iz).unsafe_load[width=TILE_WIDTH](i),
        )
        var q = q0
        var w = Vec3Tile(wx, wy, wz)
        var h = dynamic.select(ang[1], one) * TileF32(dt / Float32(substeps))
        for _ in range(substeps):
            turn_free(q, w, inv_i, h)
        var ea = dynamic.select(ang[0], one)
        world.f32_col(world.off_wx).unsafe_store[width=TILE_WIDTH](i, moves.select(w.x * ea, wx))
        world.f32_col(world.off_wy).unsafe_store[width=TILE_WIDTH](i, moves.select(w.y * ea, wy))
        world.f32_col(world.off_wz).unsafe_store[width=TILE_WIDTH](i, moves.select(w.z * ea, wz))
        world.f32_col(world.off_qx).unsafe_store[width=TILE_WIDTH](i, moves.select(q.x, q0.x))
        world.f32_col(world.off_qy).unsafe_store[width=TILE_WIDTH](i, moves.select(q.y, q0.y))
        world.f32_col(world.off_qz).unsafe_store[width=TILE_WIDTH](i, moves.select(q.z, q0.z))
        world.f32_col(world.off_qw).unsafe_store[width=TILE_WIDTH](i, moves.select(q.w, q0.w))
    return 0


@always_inline
def _fly_axis(
    p: RowPtr, v: RowPtr, i: Int, moves: TileBool,
    e: TileF32, t1: TileF32, gv: TileF32, gx: TileF32, g: Float32,
):
    var p0 = p.unsafe_load[width=TILE_WIDTH](i)
    var v0 = v.unsafe_load[width=TILE_WIDTH](i)
    p.unsafe_store[width=TILE_WIDTH](i, moves.select(p0 + (v0 * t1 + gx * TileF32(g)), p0))
    v.unsafe_store[width=TILE_WIDTH](i, moves.select(v0.fma(e, gv * TileF32(g)), v0))
