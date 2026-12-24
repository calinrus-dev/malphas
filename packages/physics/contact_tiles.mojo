"""The two ends of a solve: patches into tiles, and back with the impulses they carried."""

from std.math import sqrt
from std.memory import bitcast
from math.vec import TILE_WIDTH, TileF32, Vec3Tile, Vec3f
from math.xform import TileU32
from .contact import MAX_PATCH_POINTS, PATCH_TOUCHING, ContactPatch, PatchF32, PatchU32
from .contact_cache import TABLE_EMPTY, patches_at
from .contact_solver import (
    ARM_SEP, POINT_ROWS, PT_A, PT_JN, PT_JT, PT_JU, PT_SEP, PT_SUM, ROW_A, ROW_APART, ROW_B, ROW_COUNT, ROW_FRICTION,
    ROW_GRAVITY_N, ROW_N, ROW_POINTS, ROW_RESTITUTION, ROW_ROUND_A, ROW_ROUND_B, ROW_T, ROW_U, _arms, _Axes, _pose_tile,
    _put, _put3, _tile,
)
from .dynamics import RowPtr, gather_col, load_displacement, turned_halves, two_halves
from .jobs import PATCH_GRAIN, CrewPtr, LoopArgs, block_end, run_loop
from .storage import ARM_ROWS
from .types import SHAPE_PLANE, ContactManifold
from .world import PhysicsWorld, load_vec3

# Words of a ContactPatch, whose fields fill a line of four each
comptime PATCH_BODIES: Int = 0
comptime PATCH_NORMAL: Int = 4
comptime PATCH_ROUND: Int = 8
comptime PATCH_X: Int = 16
comptime PATCH_Y: Int = 20
comptime PATCH_Z: Int = 24
comptime PATCH_SEP: Int = 28
comptime PATCH_JN: Int = 32
comptime PATCH_JT: Int = 36
comptime PATCH_JU: Int = 40


@always_inline
def _of_patches(p: Array[RowPtr, TILE_WIDTH], at: Int) -> Tuple[TileF32, TileF32, TileF32, TileF32]:
    """Four words of eight patches, from word `at` on, as four rows."""
    return turned_halves(
        two_halves(p[0].unsafe_offset(at), p[4].unsafe_offset(at)), two_halves(p[1].unsafe_offset(at), p[5].unsafe_offset(at)),
        two_halves(p[2].unsafe_offset(at), p[6].unsafe_offset(at)), two_halves(p[3].unsafe_offset(at), p[7].unsafe_offset(at)),
    )


@always_inline
def _gather3(world: PhysicsWorld, x: Int, y: Int, z: Int, idx: TileU32) -> Vec3Tile:
    return Vec3Tile(gather_col(world, x, idx), gather_col(world, y, idx), gather_col(world, z, idx))


def prepare_tiles(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Copies patches into their lanes and computes effective masses. Needs the body rows. Returns how
    many tiles have a contact that bounces."""
    var patches = patches_at(world, world.arrays.cache_b)
    var lanes = world.u32_col(world.arrays.table)
    var none = PatchF32(0.0)
    var massless = UInt32(world.capacity)
    var blank = ContactPatch(
        massless, massless, 0, 0, Vec3f(0.0, 0.0, 0.0), 0, 0, 0, 0.0, 0.0, PatchU32(0), none, none, none, none, none, none, none
    )
    var bouncy = 0
    for tile in range(begin, end):
        var p = Array[RowPtr, TILE_WIDTH](fill=RowPtr(unsafe_from_address=Int(Pointer(to=blank))))
        for lane in range(TILE_WIDTH):
            var i = lanes[unsafe_offset=tile * TILE_WIDTH + lane]
            if i != TABLE_EMPTY:
                p[lane] = patches.unsafe_offset(Int(i)).unsafe_bitcast[Float32]()
        bouncy += _fill_tile(world, _tile(world, tile), p)
        _pose_tile(world, tile)
    _ = blank.count
    return bouncy


@always_inline
def _fill_tile(world: PhysicsWorld, t: RowPtr, p: Array[RowPtr, TILE_WIDTH]) -> Int:
    """Writes the rows that stay for the whole step. Returns 1 if a contact bounces, else 0."""
    var bodies = _of_patches(p, PATCH_BODIES)
    var normal = _of_patches(p, PATCH_NORMAL)
    var round_ = _of_patches(p, PATCH_ROUND)
    var ia = bitcast[DType.uint32](bodies[0])
    var ib = bitcast[DType.uint32](bodies[1])
    var n = Vec3Tile(normal[0], normal[1], normal[2])
    var axes = _Axes[TILE_WIDTH].around(n)
    _put(t, ROW_A, bodies[0])
    _put(t, ROW_B, bodies[1])
    _put(t, ROW_COUNT, bodies[2])
    _put3(t, ROW_T, axes.t)
    _put3(t, ROW_U, axes.u)
    _put3(t, ROW_N, n)
    _put(t, ROW_ROUND_A, round_[2])
    _put(t, ROW_ROUND_B, round_[3])
    var zero = TileF32(0.0)
    var bounce = min(gather_col(world, world.off_restitution, ia), gather_col(world, world.off_restitution, ib))
    _put(t, ROW_FRICTION, sqrt(gather_col(world, world.off_friction, ia) * gather_col(world, world.off_friction, ib)))
    _put(t, ROW_RESTITUTION, bounce)
    var gravity = Vec3Tile(TileF32(world.gravity_x), TileF32(world.gravity_y), TileF32(world.gravity_z))
    _put(t, ROW_GRAVITY_N, gather_col(world, world.off_inv_mass, ib).gt(zero).select(zero, -gravity.dot(n)))
    # From the center of A to that of B at the start of the step. A plane has no center to measure from,
    # and nothing reads the lever arm of a fixed body.
    var shape = bitcast[DType.uint32](gather_col(world, world.off_shape, ib))
    var way = _gather3(world, world.off_px, world.off_py, world.off_pz, ib) - _gather3(
        world, world.off_px, world.off_py, world.off_pz, ia
    )
    var apart = way * shape.eq(TileU32(SHAPE_PLANE)).select(zero, TileF32(1.0))
    var points = Int(bitcast[DType.uint32](bodies[2]).reduce_max())
    # A tile of single points stays in world axes
    _put3(t, ROW_APART, apart if points == 1 else axes.into(apart))
    var x = _of_patches(p, PATCH_X)
    var y = _of_patches(p, PATCH_Y)
    var z = _of_patches(p, PATCH_Z)
    var sep = _of_patches(p, PATCH_SEP)
    var jn = _of_patches(p, PATCH_JN)
    var jt = _of_patches(p, PATCH_JT)
    var ju = _of_patches(p, PATCH_JU)
    comptime for k in range(MAX_PATCH_POINTS):
        if k < points:
            var row = ROW_POINTS + k * POINT_ROWS
            var at = Vec3Tile(x[k], y[k], z[k])
            _put3(t, row + PT_A, at if points == 1 else axes.into(at))
            _put(t, row + PT_SEP, sep[k])
            _put(t, row + PT_JN, jn[k])
            _put(t, row + PT_JT, jt[k])
            _put(t, row + PT_JU, ju[k])
            _put(t, row + PT_SUM, zero)
    return Int(bounce.gt(zero).reduce_or())


def _store_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Moves impulses and end-of-step separations from the tiles back to the patches. The points
    that carried an impulse or overlap go to `contacts_ptr` one after another, from the slot of the
    first point of the block on. Their number goes to the table, which the solver has left."""
    var out = world.contacts_ptr()
    var began = world.u64_col(world.off_began)
    var patches = patches_at(world, world.arrays.cache_b)
    var n = begin * MAX_PATCH_POINTS
    for i in range(begin, end):
        var p = patches[unsafe_offset=i]
        var a = Int(p.body_a)
        var t = _tile(world, Int(p.slot) // TILE_WIDTH)
        var arms = _arms(world, Int(p.slot) // TILE_WIDTH)
        var lane = Int(p.slot) % TILE_WIDTH
        var first = n
        for k in range(Int(p.count)):
            var row = ROW_POINTS + k * POINT_ROWS
            var before = p.sep[k]
            var sep = arms[unsafe_offset=(k * ARM_ROWS + ARM_SEP) * TILE_WIDTH + lane]
            p.sep[k] = sep
            p.jn[k] = t[unsafe_offset=(row + PT_JN) * TILE_WIDTH + lane]
            p.jt[k] = t[unsafe_offset=(row + PT_JT) * TILE_WIDTH + lane]
            p.ju[k] = t[unsafe_offset=(row + PT_JU) * TILE_WIDTH + lane]
            var impulse = t[unsafe_offset=(row + PT_SUM) * TILE_WIDTH + lane]
            if impulse > Float32(0.0) or sep <= Float32(0.0):
                var move, turn = load_displacement(world, a)
                var center = load_vec3(world, world.off_px, world.off_py, world.off_pz, a) + move
                var core = p.point(k) - p.normal * (p.radius_a + before * Float32(0.5))
                var at = center + turn.rotate_vec3(core) + p.normal * (p.radius_a + sep * Float32(0.5))
                out[unsafe_offset=n] = ContactManifold(
                    p.body_a, p.body_b, p.normal.x, p.normal.y, p.normal.z, max(-sep, Float32(0.0)),
                    at.x, at.y, at.z, impulse,
                    t[unsafe_offset=ROW_RESTITUTION * TILE_WIDTH + lane],
                    t[unsafe_offset=ROW_FRICTION * TILE_WIDTH + lane],
                )
                n += 1
        for k in range(first, n):
            _set_bit(began, k, (p.flags & PATCH_TOUCHING) == 0)
        p.flags = PATCH_TOUCHING if n > first else UInt32(0)
        patches[unsafe_offset=i] = p
    n -= begin * MAX_PATCH_POINTS
    world.u32_col(world.arrays.table)[unsafe_offset=begin // PATCH_GRAIN] = UInt32(n)
    return n


@always_inline
def _set_bit(words: Pointer[UInt64, MutUntrackedOrigin], i: Int, on: Bool):
    var bit = UInt64(1) << UInt64(i & 63)
    var word = words[unsafe_offset=i >> 6]
    words[unsafe_offset=i >> 6] = (word | bit) if on else (word & ~bit)


def store_patches(crew: CrewPtr, mut world: PhysicsWorld, count: Int):
    """Ends the solve for `count` patches and publishes their contacts, in pair order. Needs the poses
    the step started from."""
    world.stats.contact_count = UInt32(run_loop[_store_block](crew, world, count, PATCH_GRAIN, LoopArgs.of()))
    var out = world.contacts_ptr()
    var began = world.u64_col(world.off_began)
    var sizes = world.u32_col(world.arrays.table)
    var n = Int(sizes[])
    for block in range(PATCH_GRAIN, block_end(crew, count), PATCH_GRAIN):
        for i in range(block * MAX_PATCH_POINTS, block * MAX_PATCH_POINTS + Int(sizes[unsafe_offset=block // PATCH_GRAIN])):
            out[unsafe_offset=n] = out[unsafe_offset=i]
            _set_bit(began, n, (began[unsafe_offset=i >> 6] >> UInt64(i & 63)) & 1 != 0)
            n += 1
    var entity = world.u64_col(world.off_entity)
    var kept = world.u64_col(world.off_contact_entity)
    for i in range(0, world.high_water, TILE_WIDTH):
        kept.unsafe_store[width=TILE_WIDTH](i, entity.unsafe_load[width=TILE_WIDTH](i))
