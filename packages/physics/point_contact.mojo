"""Tiles whose contacts have one point each, as balls make them.

The axes of a contact pay off when several points share them. A single point is cheaper in world axes:
its slip is taken once, the pose tells how much slip a push along the normal adds and the reverse, and
the bodies are pushed once at the end. The steps are those of `contact_solver.mojo` and `impacts.mojo`.
"""

from math.vec import TILE_WIDTH, TileF32, Vec3Tile
from math.xform import QuatTile, TileU32
from .contact_solver import (
    ARM_A, ARM_SEP, ARM_TILE_ROWS, MAX_PUSH_SPEED, POINT_ROWS, PT_A, PT_IMPACT_N, PT_IMPACT_T, PT_IMPACT_U, PT_JN, PT_JT,
    PT_JU, PT_MASS_N, PT_MASS_TT, PT_MASS_TU, PT_MASS_UU, PT_REBOUND, PT_SEP, PT_SLIP, PT_SUM, RESTITUTION_THRESHOLD,
    ROW_A, ROW_APART, ROW_B, ROW_COUNT, ROW_FRICTION, ROW_IA, ROW_IB, ROW_POINTS, ROW_RESTITUTION, ROW_ROUND_A,
    ROW_ROUND_B, Softness, _arms, _Axes, _cone, _get, _get3, _get_inertia, _get_u32, _only, _put, _put3, _put_masses,
    _store_pair, _tile, _turned,
)
from .dynamics import WARM_ERROR, RowBlock, RowPtr, gather_row
from .inertia import SymMat3Tile
from .world import PhysicsWorld

# Where other tiles have their second point: the slip along each tangent that a unit push along the
# normal adds, and the arm of B
comptime PT_TURN_T: Int = POINT_ROWS
comptime PT_TURN_U: Int = POINT_ROWS + 1
comptime ARM_B: Int = ARM_SEP + 1


@always_inline
def is_point_tile(world: PhysicsWorld, tile: Int) -> Bool:
    return _get_u32(_tile(world, tile), ROW_COUNT).reduce_max() == 1


@always_inline
def _point(t: RowPtr, row: Int) -> TileF32:
    return _get(t, ROW_POINTS + row)


@always_inline
def _put_point(t: RowPtr, row: Int, v: TileF32):
    _put(t, ROW_POINTS + row, v)


@fieldwise_init
struct _PointPairs(TrivialRegisterPassable):
    """The bodies of eight contacts and their arms, in world axes."""
    var a_idx: TileU32
    var b_idx: TileU32
    var axes: _Axes[TILE_WIDTH]
    var a: RowBlock
    var b: RowBlock
    var arm_a: Vec3Tile
    var arm_b: Vec3Tile

    @staticmethod
    @always_inline
    def load(world: PhysicsWorld, tile: Int) -> Self:
        var t = _tile(world, tile)
        var at = _arms(world, tile)
        var a_idx = _get_u32(t, ROW_A)
        var b_idx = _get_u32(t, ROW_B)
        return Self(
            a_idx, b_idx, _Axes[TILE_WIDTH].load(t), gather_row(world, a_idx, 0), gather_row(world, b_idx, 0),
            _get3[rows=ARM_TILE_ROWS](at, ARM_A), _get3[rows=ARM_TILE_ROWS](at, ARM_B),
        )

    @always_inline
    def slip(self) -> Vec3Tile:
        """Velocity of B relative to A at the point, in the axes of the contact."""
        var a = Vec3Tile(self.a.e, self.a.f, self.a.g).cross(self.arm_a)
        var b = Vec3Tile(self.b.e, self.b.f, self.b.g).cross(self.arm_b)
        return self.axes.into(
            Vec3Tile(self.b.a - self.a.a, self.b.b - self.a.b, self.b.c - self.a.c) + (b - a)
        )

    @always_inline
    def push[serial: Bool](self, world: PhysicsWorld, t: RowPtr, p: Vec3Tile, lane: Int):
        """Gives B the impulse `p`, in world axes, and A the opposite one."""
        _store_pair[serial](
            world, self.a_idx, self.b_idx,
            _pushed(self.a, Vec3Tile(-p.x, -p.y, -p.z), self.arm_a, _get_inertia[TILE_WIDTH](t, ROW_IA)),
            _pushed(self.b, p, self.arm_b, _get_inertia[TILE_WIDTH](t, ROW_IB)), lane,
        )


@always_inline
def _pushed(r: RowBlock, p: Vec3Tile, arm: Vec3Tile, i: SymMat3Tile) -> RowBlock:
    var w = i.mul(arm.cross(p))
    return RowBlock(r.a + p.x * r.d, r.b + p.y * r.d, r.c + p.z * r.d, r.d, r.e + w.x, r.f + w.y, r.g + w.z, r.h)


@always_inline
def _turn_compliance(arm: Vec3Tile, i: SymMat3Tile, axes: _Axes[TILE_WIDTH]) -> SymMat3Tile:
    """What turning adds to the speed of the point per unit impulse, in the axes of the contact."""
    var t = arm.cross(axes.t)
    var u = arm.cross(axes.u)
    var n = arm.cross(axes.n)
    var it = i.mul(t)
    var iu = i.mul(u)
    var in_ = i.mul(n)
    return SymMat3Tile(t.dot(it), u.dot(iu), n.dot(in_), t.dot(iu), n.dot(it), n.dot(iu))


def pose_point_tile(world: PhysicsWorld, tile: Int):
    """Arms, separation and effective masses at the current pose of the bodies (see `_ArmTile`)."""
    var t = _tile(world, tile)
    var at = _arms(world, tile)
    var axes = _Axes[TILE_WIDTH].load(t)
    var a = gather_row(world, _get_u32(t, ROW_A), 1)
    var b = gather_row(world, _get_u32(t, ROW_B), 1)
    var ia = gather_row(world, _get_u32(t, ROW_A), 2)
    var ib = gather_row(world, _get_u32(t, ROW_B), 2)
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var way = Vec3Tile(b.a - a.a, b.b - a.b, b.c - a.c)
    var apart = _get3(t, ROW_APART)
    var point = _get3(t, ROW_POINTS + PT_A)
    var sep = _point(t, PT_SEP)
    var half = sep * TileF32(0.5)
    var moved_a = _turned(QuatTile(a.e, a.f, a.g, a.h), point - axes.n * (_get(t, ROW_ROUND_A) + half))
    var moved_b = _turned(QuatTile(b.e, b.f, b.g, b.h), point - apart + axes.n * (_get(t, ROW_ROUND_B) + half))
    var moved = way + moved_b - moved_a
    var ease_b = ib.a + ib.b + ib.c
    var ease = ia.a + ia.b + ia.c + ease_b
    var share = ease_b / ease.gt(zero).select(ease, one)
    var arm_a = point + moved_a + (moved + axes.n * sep) * share - axes.n * half
    var arm_b = arm_a - (apart + way)
    _put3(at, ARM_A, arm_a)
    _put(at, ARM_SEP, sep + moved.dot(axes.n))
    _put3(at, ARM_B, arm_b)
    _put3(t, ROW_IA, Vec3Tile(ia.a, ia.b, ia.c))
    _put3(t, ROW_IA + 3, Vec3Tile(ia.e, ia.f, ia.g))
    _put3(t, ROW_IB, Vec3Tile(ib.a, ib.b, ib.c))
    _put3(t, ROW_IB + 3, Vec3Tile(ib.e, ib.f, ib.g))
    var ka = _turn_compliance(arm_a, SymMat3Tile(ia.a, ia.b, ia.c, ia.e, ia.f, ia.g), axes)
    var kb = _turn_compliance(arm_b, SymMat3Tile(ib.a, ib.b, ib.c, ib.e, ib.f, ib.g), axes)
    var linear = ia.d + ib.d
    _put_masses(
        t, ROW_POINTS, _get_u32(t, ROW_COUNT).gt(TileU32(0)),
        linear + (ka.zz + kb.zz), linear + (ka.xx + kb.xx), linear + (ka.yy + kb.yy), ka.xy + kb.xy,
    )
    _put_point(t, PT_TURN_T, ka.xz + kb.xz)
    _put_point(t, PT_TURN_U, ka.yz + kb.yz)


@always_inline
def solve_point_tile[use_bias: Bool, serial: Bool](world: PhysicsWorld, tile: Int, h: Float32, lane: Int):
    """As `_solve_tile`: friction first, then the normal with the speed that friction leaves."""
    var t = _tile(world, tile)
    var pair = _PointPairs.load(world, tile)
    var zero = TileF32(0.0)
    var slip = pair.slip()
    var jn = _point(t, PT_JN)
    var jt = _point(t, PT_JT)
    var ju = _point(t, PT_JU)
    var j = _cone(
        jt, ju, slip.x, slip.y, _point(t, PT_MASS_TT), _point(t, PT_MASS_TU), _point(t, PT_MASS_UU), _point(t, PT_SLIP),
        _get(t, ROW_FRICTION) * jn,
    )
    var nt = j[0]
    var nu = j[1]
    var on = _only(lane)
    comptime if serial:
        nt = on.select(nt, jt)
        nu = on.select(nu, ju)
    var vn = slip.z + (_point(t, PT_TURN_T) * (nt - jt) + _point(t, PT_TURN_U) * (nu - ju))
    var sep = _get[rows=ARM_TILE_ROWS](_arms(world, tile), ARM_SEP)
    var apart = sep.gt(zero)
    var bias = apart.select(sep * TileF32(Float32(1.0) / h), zero)
    var mass = _point(t, PT_MASS_N)
    var new: TileF32
    comptime if use_bias:
        var between, on_ground = Softness.of_contacts(h)
        var moving = pair.b.d.gt(zero)
        var rate = moving.select(TileF32(between.bias_rate), TileF32(on_ground.bias_rate))
        var stiff = apart.select(TileF32(1.0), moving.select(TileF32(between.mass_scale), TileF32(on_ground.mass_scale)))
        var keep = apart.select(zero, moving.select(TileF32(between.impulse_scale), TileF32(on_ground.impulse_scale)))
        bias = apart.select(bias, max(rate * sep, TileF32(-MAX_PUSH_SPEED)))
        new = max(jn - mass * stiff * (vn + bias) - keep * jn, zero)
    else:
        new = max(jn - mass * (vn + bias), zero)
        var bouncy = _get(t, ROW_RESTITUTION).gt(zero)
        if bouncy.reduce_or():
            # A point on its way to an impact keeps its speed for the start of the next substep.
            new = (bouncy & vn.lt(TileF32(-RESTITUTION_THRESHOLD))).select(jn, new)
        var total = _point(t, PT_SUM) + new
        comptime if serial:
            total = on.select(total, _point(t, PT_SUM))
        _put_point(t, PT_SUM, total)
    comptime if serial:
        new = on.select(new, jn)
    _put_point(t, PT_JN, new)
    _put_point(t, PT_JT, nt)
    _put_point(t, PT_JU, nu)
    pair.push[serial](world, t, pair.axes.out(Vec3Tile(nt - jt, nu - ju, new - jn)), lane)


@always_inline
def warm_point_tile[serial: Bool](world: PhysicsWorld, tile: Int, h: Float32, lane: Int):
    var t = _tile(world, tile)
    var pair = _PointPairs.load(world, tile)
    var n = pair.axes.n
    var push = pair.axes.out(Vec3Tile(_point(t, PT_JT), _point(t, PT_JU), _point(t, PT_JN)))
    var lost_a = Vec3Tile(pair.a.e, pair.a.f, pair.a.g).cross(pair.arm_a - n * _get(t, ROW_ROUND_A)).cross(push)
    var lost_b = Vec3Tile(pair.b.e, pair.b.f, pair.b.g).cross(pair.arm_b + n * _get(t, ROW_ROUND_B)).cross(push)
    var error = (
        lost_a.dot(_get_inertia[TILE_WIDTH](t, ROW_IA).mul(lost_a)) + lost_b.dot(_get_inertia[TILE_WIDTH](t, ROW_IB).mul(lost_b))
    ) * TileF32(h * h)
    var room = push.dot(push) * (pair.a.d + pair.b.d) * TileF32(WARM_ERROR)
    var over = error.gt(room)
    comptime if serial:
        over = over & _only(lane)
    if over.reduce_or():
        var keep = over.select(room / over.select(error, TileF32(1.0)), TileF32(1.0))
        push = push * keep
        comptime for row in range(PT_JN, PT_JU + 1):
            _put_point(t, row, _point(t, row) * keep)
    pair.push[serial](world, t, push, lane)


@always_inline
def bounce_point_tile[serial: Bool](
    world: PhysicsWorld, tile: Int, settled: Float32, lane: Int
) -> Tuple[TileF32, TileU32, TileU32]:
    """As `_bounce_lanes`: the normal first, then friction at the slip that it leaves. Returns by how much
    each point missed its speed and the bodies."""
    var t = _tile(world, tile)
    var pair = _PointPairs.load(world, tile)
    var zero = TileF32(0.0)
    var slip = pair.slip()
    var leave = _point(t, PT_REBOUND)
    var active = leave.ge(zero)
    comptime if serial:
        active = active & _only(lane)
    var mass = _point(t, PT_MASS_N)
    var jn = _point(t, PT_IMPACT_N)
    var new = active.select(max(jn - mass * (slip.z - leave), zero), jn)
    var push = new - jn
    var jt = _point(t, PT_IMPACT_T)
    var ju = _point(t, PT_IMPACT_U)
    var j = _cone(
        jt, ju, slip.x + _point(t, PT_TURN_T) * push, slip.y + _point(t, PT_TURN_U) * push,
        _point(t, PT_MASS_TT), _point(t, PT_MASS_TU), _point(t, PT_MASS_UU), _point(t, PT_SLIP), _get(t, ROW_FRICTION) * new,
    )
    var nt = active.select(j[0], jt)
    var nu = active.select(j[1], ju)
    _put_point(t, PT_IMPACT_N, new)
    _put_point(t, PT_IMPACT_T, nt)
    _put_point(t, PT_IMPACT_U, nu)
    _put_point(t, PT_SUM, _point(t, PT_SUM) + push)
    pair.push[serial](world, t, pair.axes.out(Vec3Tile(nt - jt, nu - ju, push)), lane)
    return (abs(push) - mass * max(leave, TileF32(RESTITUTION_THRESHOLD)) * TileF32(settled), pair.a_idx, pair.b_idx)
