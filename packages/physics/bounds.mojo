"""World bounds of the moving bodies: stretched by their motion for the sweep, tight after a step."""

from std.math import sqrt
from math.vec import TILE_WIDTH, TileF32, Vec3Tile
from math.xform import QuatTile, TileBool, TileU32
from .jobs import LoopArgs
from .storage import COL_REACH, COL_START, _align64
from .types import (
    BODY_FLAG_ALIVE, BODY_FLAG_DIRTY_OUT, BODY_FLAG_DYNAMIC, BODY_FLAG_JOINED, BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING,
    BODY_SPEED_LIMIT, SHAPE_BOX, SHAPE_HULL, SHAPE_MESH, SHAPE_PLANE, SHAPE_SPHERE,
)
from .world import PhysicsWorld

# Contacts exist from this gap on, so a resting body keeps all its points.
comptime CONTACT_MARGIN: Float32 = 0.005
# No margin is wider than this share of the inner radius. Faster motion belongs to the sweep tests, which
# stop a body on its own. They would tear a joined one off the others, so that one gets the whole way
# against what does not move.
comptime MARGIN_SHARE: Float32 = 0.5


@always_inline
def load_col(world: PhysicsWorld, off: Int, i: Int) -> TileF32:
    return world.f32_col(off).unsafe_load[width=TILE_WIDTH](i)


@always_inline
def store_lanes(world: PhysicsWorld, off: Int, i: Int, lanes: TileBool, v: TileF32):
    var p = world.f32_col(off)
    p.unsafe_store[width=TILE_WIDTH](i, lanes.select(v, p.unsafe_load[width=TILE_WIDTH](i)))


@always_inline
def load_col3(world: PhysicsWorld, off_x: Int, off_y: Int, off_z: Int, i: Int) -> Vec3Tile:
    return Vec3Tile(load_col(world, off_x, i), load_col(world, off_y, i), load_col(world, off_z, i))


@always_inline
def scratch_column(world: PhysicsWorld, col: Int) -> Int:
    """Offset of one of the SWEEP_COLUMNS per-body scratch columns."""
    return world.arrays.sweep + col * _align64((world.capacity + TILE_WIDTH) * 4)


@always_inline
def load_start(world: PhysicsWorld, i: Int) -> Vec3Tile:
    """Positions of eight bodies at the start of the step."""
    return load_col3(
        world, scratch_column(world, COL_START), scratch_column(world, COL_START + 1), scratch_column(world, COL_START + 2), i
    )


@always_inline
def is_driven(world: PhysicsWorld, i: Int) -> Bool:
    """A kinematic body with a velocity: whatever touches it must stay awake."""
    if (world.u32_col(world.off_flags)[unsafe_offset=i] & BODY_FLAG_KINEMATIC) == 0:
        return False
    var zero = Float32(0.0)
    return (
        world.f32_col(world.off_vx)[unsafe_offset=i] != zero
        or world.f32_col(world.off_vy)[unsafe_offset=i] != zero
        or world.f32_col(world.off_vz)[unsafe_offset=i] != zero
        or world.f32_col(world.off_wx)[unsafe_offset=i] != zero
        or world.f32_col(world.off_wy)[unsafe_offset=i] != zero
        or world.f32_col(world.off_wz)[unsafe_offset=i] != zero
    )


@always_inline
def is_moving(world: PhysicsWorld, i: Int) -> Bool:
    """An awake dynamic body or a driven one."""
    var f = world.u32_col(world.off_flags)[unsafe_offset=i]
    return (f & (BODY_FLAG_DYNAMIC | BODY_FLAG_SLEEPING)) == BODY_FLAG_DYNAMIC or is_driven(world, i)


@always_inline
def moving_lanes(world: PhysicsWorld, i: Int) -> TileBool:
    """Awake dynamic bodies, and kinematic ones with a velocity."""
    var f = world.u32_col(world.off_flags).unsafe_load[width=TILE_WIDTH](i)
    var kind = f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_KINEMATIC | BODY_FLAG_SLEEPING)
    var kinematic = kind.eq(BODY_FLAG_ALIVE | BODY_FLAG_KINEMATIC)
    if kinematic.reduce_or():
        var zero = TileF32(0.0)
        var v = load_col3(world, world.off_vx, world.off_vy, world.off_vz, i)
        var w = load_col3(world, world.off_wx, world.off_wy, world.off_wz, i)
        kinematic = kinematic & (
            v.x.ne(zero) | v.y.ne(zero) | v.z.ne(zero) | w.x.ne(zero) | w.y.ne(zero) | w.z.ne(zero)
        )
    return kind.eq(BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC) | kinematic


@always_inline
def _core_and_round(world: PhysicsWorld, i: Int) -> Tuple[Vec3Tile, TileF32]:
    """Half extents of the shape cores and the round margins around them. A hull or a mesh takes its box."""
    var kind = world.u32_col(world.off_shape).unsafe_load[width=TILE_WIDTH](i)
    var h = load_col3(world, world.off_hx, world.off_hy, world.off_hz, i)
    var box = kind.eq(TileU32(SHAPE_BOX)) | kind.eq(TileU32(SHAPE_HULL)) | kind.eq(TileU32(SHAPE_MESH))
    var zero = TileF32(0.0)
    return (
        Vec3Tile(box.select(h.x, zero), kind.eq(TileU32(SHAPE_SPHERE)).select(zero, h.y), box.select(h.z, zero)),
        box.select(zero, h.x),
    )


@always_inline
def _extents(q: QuatTile, core: Vec3Tile, margin: TileF32) -> Vec3Tile:
    """|R| core + margin."""
    var two = TileF32(2.0)
    var one = TileF32(1.0)
    var xx = q.x * q.x; var yy = q.y * q.y; var zz = q.z * q.z
    var xy = q.x * q.y; var xz = q.x * q.z; var yz = q.y * q.z
    var wx = q.w * q.x; var wy = q.w * q.y; var wz = q.w * q.z
    return Vec3Tile(
        abs(one - two * (yy + zz)) * core.x + abs(two * (xy - wz)) * core.y + abs(two * (xz + wy)) * core.z + margin,
        abs(two * (xy + wz)) * core.x + abs(one - two * (xx + zz)) * core.y + abs(two * (yz - wx)) * core.z + margin,
        abs(two * (xz - wy)) * core.x + abs(two * (yz + wx)) * core.y + abs(one - two * (xx + yy)) * core.z + margin,
    )


@always_inline
def body_extents(world: PhysicsWorld, i: Int) -> Vec3Tile:
    """Half extents of the world bounds of eight bodies."""
    var q = QuatTile(
        load_col(world, world.off_qx, i), load_col(world, world.off_qy, i),
        load_col(world, world.off_qz, i), load_col(world, world.off_qw, i),
    )
    var shape = _core_and_round(world, i)
    return _extents(q, shape[0], shape[1])


@always_inline
def store_bounds(world: PhysicsWorld, i: Int, lanes: TileBool, lo: Vec3Tile, hi: Vec3Tile):
    store_lanes(world, world.off_min_x, i, lanes, lo.x)
    store_lanes(world, world.off_min_y, i, lanes, lo.y)
    store_lanes(world, world.off_min_z, i, lanes, lo.z)
    store_lanes(world, world.off_max_x, i, lanes, hi.x)
    store_lanes(world, world.off_max_y, i, lanes, hi.y)
    store_lanes(world, world.off_max_z, i, lanes, hi.z)


@always_inline
def _solid_lanes(world: PhysicsWorld, i: Int) -> TileBool:
    return world.u32_col(world.off_shape).unsafe_load[width=TILE_WIDTH](i).ne(TileU32(SHAPE_PLANE))


def stretch_bounds(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Grows the bounds of the moving bodies by their contact margin and returns how many move.

    COL_REACH keeps the distance any point of the shape can cover in the step: straight motion,
    one step of gravity and the turn of the core. The two margins of a pair add up to at least
    the margin `pair_margin` gives it.
    """
    var g = sqrt(world.gravity_x * world.gravity_x + world.gravity_y * world.gravity_y + world.gravity_z * world.gravity_z)
    var t = TileF32(args.h)
    var zero = TileF32(0.0)
    var fall = TileF32(g * args.h * args.h)
    var limit = TileF32(BODY_SPEED_LIMIT)
    var count = 0
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH, TILE_WIDTH):
        var moves = moving_lanes(world, i)
        var reach_col = world.f32_col(scratch_column(world, COL_REACH))
        if not moves.reduce_or():
            reach_col.unsafe_store[width=TILE_WIDTH](i, zero)
            continue
        count += Int(moves.select(TileU32(1), TileU32(0)).reduce_add())
        # An impulse can push a velocity to infinity. A finite one never exceeds the limit.
        var v = load_col3(world, world.off_vx, world.off_vy, world.off_vz, i)
        var w = load_col3(world, world.off_wx, world.off_wy, world.off_wz, i)
        v = Vec3Tile(min(max(v.x, -limit), limit), min(max(v.y, -limit), limit), min(max(v.z, -limit), limit))
        w = Vec3Tile(min(max(w.x, -limit), limit), min(max(w.y, -limit), limit), min(max(w.z, -limit), limit))
        store_lanes(world, world.off_vx, i, moves, v.x)
        store_lanes(world, world.off_vy, i, moves, v.y)
        store_lanes(world, world.off_vz, i, moves, v.z)
        store_lanes(world, world.off_wx, i, moves, w.x)
        store_lanes(world, world.off_wy, i, moves, w.y)
        store_lanes(world, world.off_wz, i, moves, w.z)

        var shape = _core_and_round(world, i)
        var reach = (sqrt(v.dot(v)) + sqrt(w.dot(w)) * sqrt(shape[0].dot(shape[0]))) * t + fall
        reach_col.unsafe_store[width=TILE_WIDTH](i, moves.select(reach, zero))
        var share = load_col(world, world.off_inner, i) * TileF32(MARGIN_SHARE)
        var joined = (world.u32_col(world.off_flags).unsafe_load[width=TILE_WIDTH](i) & BODY_FLAG_JOINED).ne(0)
        var margin = min(TileF32(CONTACT_MARGIN), share) + joined.select(reach, min(reach, share))
        var ext = body_extents(world, i)
        ext = Vec3Tile(ext.x + margin, ext.y + margin, ext.z + margin)
        var p = load_col3(world, world.off_px, world.off_py, world.off_pz, i)
        store_bounds(world, i, moves & _solid_lanes(world, i), p - ext, p + ext)
    return count


@always_inline
def pair_margin(world: PhysicsWorld, a: Int, b: Int) -> Float32:
    """Gap below which a pair gets a contact: a fixed margin plus what the pair can close."""
    var inner = world.f32_col(world.off_inner)
    var reach = world.f32_col(scratch_column(world, COL_REACH))
    var flags = world.u32_col(world.off_flags)
    var share = min(inner[unsafe_offset=a], inner[unsafe_offset=b]) * MARGIN_SHARE
    var way = reach[unsafe_offset=a] + reach[unsafe_offset=b]
    if (flags[unsafe_offset=a] & BODY_FLAG_JOINED) == 0 or (flags[unsafe_offset=b] & BODY_FLAG_DYNAMIC) != 0:
        way = min(way, share)
    return min(CONTACT_MARGIN, share) + way


def settle_bounds(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Tight bounds of the bodies that moved, and their mark for the next position sync."""
    var flags = world.u32_col(world.off_flags)
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH, TILE_WIDTH):
        var moves = moving_lanes(world, i)
        if not moves.reduce_or():
            continue
        var ext = body_extents(world, i)
        var p = load_col3(world, world.off_px, world.off_py, world.off_pz, i)
        store_bounds(world, i, moves & _solid_lanes(world, i), p - ext, p + ext)
        var f = flags.unsafe_load[width=TILE_WIDTH](i)
        flags.unsafe_store[width=TILE_WIDTH](i, moves.select(f | BODY_FLAG_DIRTY_OUT, f))
    return 0
