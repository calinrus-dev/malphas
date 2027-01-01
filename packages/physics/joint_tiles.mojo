"""Ball joints of loops, eight at a time, with the steps of `joints.mojo`.

A joint goes into the first tile of its strip, or of its seam color, with a free lane after the last one that
moves a body of it. So no tile moves a body twice, and joints that share one keep the order of `joint_strips.mojo`:
a sweep over the tiles, forwards or backwards, gives what a sweep over the joints would. Threads share the
strips, then the tiles of each seam color. One thread solves the rest.
"""

from std.math import sqrt
from std.memory import Pointer
from math.vec import TILE_WIDTH, TileF32, Vec3Tile, Vec3f
from math.xform import QuatTile, TileBool, TileU32
from .bounds import scratch_column
from .contact_solver import _get, _get3, _get_inertia, _get_u32, _put, _put3, _turned
from .dynamics import WARM_ERROR, RowBlock, RowPtr, _exp_quat, _gather_quat, _rotate, gather_row, scatter_motion, scatter_moving, turned_by
from .inertia import SymMat3Tile
from .jobs import BODY_GRAIN, TILE_GRAIN, CrewPtr, LoopArgs, LoopBody, run_loop
from .joint_bank import TREE_ROWS, PhysicsJointBank, joints_at
from .joint_strips import STRIP_KEYS, joint_sequence, part_starts
from .joint_tree import ARC_TURN2, JOINT_MAX_PUSH
from .tree_order import BRANCH_COLUMN, UNDER_COLUMN, _is_free
from .world import PhysicsWorld

comptime SPIN_KEPT2: Float32 = 1e-14  # A smaller turn (squared, rad) changes the spin by less than its rounding

# Tile rows
comptime ROW_A: Int = 0
comptime ROW_B: Int = 1
comptime ROW_JOINT: Int = 2
comptime ROW_ARM_A0: Int = 3
comptime ROW_ARM_B0: Int = 6
comptime ROW_GAP0: Int = 9
comptime ROW_RATE: Int = 12
comptime ROW_MASS_SCALE: Int = 13
comptime ROW_IMPULSE_SCALE: Int = 14
comptime ROW_FORCE: Int = 15
comptime ROW_ARM_A: Int = 18
comptime ROW_ARM_B: Int = 21
comptime ROW_BIAS: Int = 24
comptime ROW_BEND: Int = 27
comptime ROW_POINT: Int = 30
comptime ROW_IA: Int = 36
comptime ROW_IB: Int = 42
comptime ROW_FILL: Int = 48
comptime JOINT_TILE_ROWS: Int = 49

comptime SIZE_WORD: Int = ROW_FILL * TILE_WIDTH  # Joints in the tile
comptime NEXT_WORD: Int = SIZE_WORD + 1          # The tile itself, or one to try instead once it is full

# Scratch columns that the trees have left
comptime LAST_COLUMN: Int = UNDER_COLUMN    # One past the last tile that moves a body
comptime LISTED_COLUMN: Int = BRANCH_COLUMN  # The bodies that tiles move, padded with the massless one

comptime TILES_PER_JOB: Int = 32
comptime MAX_LOOP_JOBS: Int = 8  # More would wait for each other at the end of loops this short


@always_inline
def _joint_tile(bank: PhysicsJointBank, t: Int) -> RowPtr:
    """The tiles take the rows of the links that the trees leave. There is one for each joint."""
    comptime assert JOINT_TILE_ROWS * TILE_WIDTH * 4 <= TREE_ROWS * TILE_WIDTH * 8
    return bank.link(bank.tile_link + t).unsafe_bitcast[Float32]()


@always_inline
def _words(bank: PhysicsJointBank, t: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    return _joint_tile(bank, t).unsafe_bitcast[UInt32]()


@always_inline
def _set3(t: RowPtr, row: Int, lane: Int, v: Vec3f):
    t[unsafe_offset=row * TILE_WIDTH + lane] = v.x
    t[unsafe_offset=(row + 1) * TILE_WIDTH + lane] = v.y
    t[unsafe_offset=(row + 2) * TILE_WIDTH + lane] = v.z


@always_inline
def _put_inertia(t: RowPtr, row: Int, i: SymMat3Tile):
    _put3(t, row, Vec3Tile(i.xx, i.yy, i.zz))
    _put3(t, row + 3, Vec3Tile(i.xy, i.xz, i.yz))


def _open_tile(bank: PhysicsJointBank, after: Int) -> Int:
    """The first tile from `after` on with a free lane, or the one to add. A full tile names a later one."""
    var tile = after
    while tile < bank.tile_count:
        ref next = _words(bank, tile)[unsafe_offset=NEXT_WORD]
        if Int(next) == tile:
            break
        if Int(next) < bank.tile_count:
            next = _words(bank, Int(next))[unsafe_offset=NEXT_WORD]  # Shortens the way of the next search
        tile = Int(next)
    return tile


def fill_joint_tiles(world: PhysicsWorld, mut bank: PhysicsJointBank, count: Int):
    """Gives the `count` joints that `cut_strips` put in order a lane each. `load_joint_tiles` fills in the rest."""
    var last = world.u32_col(scratch_column(world, LAST_COLUMN))
    var listed = world.u32_col(scratch_column(world, LISTED_COLUMN))
    var bodies = 0
    for i in range(world.high_water):
        last[unsafe_offset=i] = 0
    bank.tile_count = 0
    bank.tile_bodies = 0
    if count == 0:
        return
    var starts = part_starts(bank)
    var parts = 0
    var start = 0
    var before = -1
    for i in range(count):
        var k = Int(joint_sequence(bank)[unsafe_offset=i])
        # All keys of a strip are one part. After the strips each key is its own.
        var part = Int(bank.node_lanes()[unsafe_offset=k])
        if part < bank.strips * STRIP_KEYS:
            part -= part % STRIP_KEYS
        if part != before:
            before = part
            start = bank.tile_count
            starts[unsafe_offset=parts] = UInt32(start)
            parts += 1
        ref s = bank.states()[unsafe_offset=k]
        var a = Int(s.a)
        var b = Int(s.b)
        var free_a = _is_free(world, s.a)
        var free_b = _is_free(world, s.b)
        var tile = _open_tile(bank, max(start, Int(max(
            last[unsafe_offset=a] if free_a else UInt32(0), last[unsafe_offset=b] if free_b else UInt32(0)
        ))))
        var words = _words(bank, tile)
        if tile == bank.tile_count:
            for lane in range(TILE_WIDTH):
                words[unsafe_offset=ROW_A * TILE_WIDTH + lane] = UInt32(world.capacity)
                words[unsafe_offset=ROW_B * TILE_WIDTH + lane] = UInt32(world.capacity)
            words[unsafe_offset=SIZE_WORD] = 0
            words[unsafe_offset=NEXT_WORD] = UInt32(tile)
            bank.tile_count += 1
        var lane = Int(words[unsafe_offset=SIZE_WORD])
        words[unsafe_offset=SIZE_WORD] += 1
        if lane == TILE_WIDTH - 1:
            words[unsafe_offset=NEXT_WORD] = UInt32(tile + 1)
        for body in range(2):
            var end = a if body == 0 else b
            if free_a if body == 0 else free_b:
                if last[unsafe_offset=end] == 0:
                    listed[unsafe_offset=bodies] = UInt32(end)
                    bodies += 1
                last[unsafe_offset=end] = UInt32(tile + 1)
        words[unsafe_offset=ROW_A * TILE_WIDTH + lane] = UInt32(a)
        words[unsafe_offset=ROW_B * TILE_WIDTH + lane] = UInt32(b)
        words[unsafe_offset=ROW_JOINT * TILE_WIDTH + lane] = UInt32(k)
    for part in range(parts, bank.strips + bank.seam_colors + 2):  # The rest, if it is empty, and the end
        starts[unsafe_offset=part] = UInt32(bank.tile_count)
    bank.tile_bodies = (bodies + TILE_WIDTH - 1) // TILE_WIDTH
    for i in range(bodies, bank.tile_bodies * TILE_WIDTH):
        listed[unsafe_offset=i] = UInt32(world.capacity)


def load_joint_tiles(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Copies what the substeps need of the joints into their lanes."""
    ref bank = joints_at(args.at)[]
    for tile in range(begin, end):
        var words = _words(bank, tile)
        var t = _joint_tile(bank, tile)
        for row in range(ROW_ARM_A0, ROW_ARM_A):
            _put(t, row, TileF32(0.0))
        for lane in range(Int(words[unsafe_offset=SIZE_WORD])):
            ref s = bank.states()[unsafe_offset=Int(words[unsafe_offset=ROW_JOINT * TILE_WIDTH + lane])]
            _set3(t, ROW_ARM_A0, lane, s.arm_a0)
            _set3(t, ROW_ARM_B0, lane, s.arm_b0)
            _set3(t, ROW_GAP0, lane, s.gap0)
            _set3(t, ROW_FORCE, lane, s.force)
            t[unsafe_offset=ROW_RATE * TILE_WIDTH + lane] = s.rate
            t[unsafe_offset=ROW_MASS_SCALE * TILE_WIDTH + lane] = s.mass_scale
            t[unsafe_offset=ROW_IMPULSE_SCALE * TILE_WIDTH + lane] = s.impulse_scale
    return 0


def keep_tile_impulses(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Hands the impulses back to the joints, which carry them to the next step."""
    ref bank = joints_at(args.at)[]
    for tile in range(begin, end):
        var words = _words(bank, tile)
        var f = _get3(_joint_tile(bank, tile), ROW_FORCE)
        for lane in range(Int(words[unsafe_offset=SIZE_WORD])):
            var k = Int(words[unsafe_offset=ROW_JOINT * TILE_WIDTH + lane])
            bank.states()[unsafe_offset=k].force = Vec3f(f.x[lane], f.y[lane], f.z[lane])
    return 0


def count_loop_jobs(mut bank: PhysicsJointBank) -> Int:
    """Finds the number of threads that the tiles have work for. Returns an estimate of the tiles that one thread solves
    while the others wait: those that the longest strip has beyond the average of the other strips, and the rest."""
    bank.loop_jobs = 0
    if bank.tile_count == 0:
        return 0
    var starts = part_starts(bank)
    var seam_end = bank.strips + bank.seam_colors
    var width = bank.strips
    for part in range(bank.strips, seam_end):
        var tiles = Int(starts[unsafe_offset=part + 1] - starts[unsafe_offset=part])
        width = max(width, (tiles + TILE_GRAIN - 1) // TILE_GRAIN)
    bank.loop_jobs = min(MAX_LOOP_JOBS, bank.tile_count // TILES_PER_JOB, width)
    var longest = 0
    for strip in range(bank.strips):
        longest = max(longest, Int(starts[unsafe_offset=strip + 1] - starts[unsafe_offset=strip]))
    var others = Int(starts[unsafe_offset=bank.strips]) - longest
    return bank.tile_count - Int(starts[unsafe_offset=seam_end]) + longest - others // max(bank.strips - 1, 1)


@always_inline
def tile_bodies_of(world: PhysicsWorld) -> Pointer[UInt32, MutUntrackedOrigin]:
    """The bodies that tiles move, in the order of the tiles. There are `bank.tile_bodies` tiles of them."""
    return world.u32_col(scratch_column(world, LISTED_COLUMN))


@always_inline
def is_tile_body(world: PhysicsWorld, body: Int) -> Bool:
    """Whether a tile moves the body. Only for a step with tiles, and until continuous collision."""
    return world.u32_col(scratch_column(world, LAST_COLUMN))[unsafe_offset=body] != 0


def _strip_block[body: LoopBody](world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    var starts = part_starts(joints_at(args.at)[])
    return body(world, args, Int(starts[unsafe_offset=begin]), Int(starts[unsafe_offset=end]))


def _sweep_tiles[body: LoopBody](crew: CrewPtr, world: PhysicsWorld, h: Float32 = 0.0, back: Bool = False):
    """Runs `body` over all strips at once, then over one seam color after another and the rest, or the other way."""
    ref bank = crew[].bank()[]
    if bank.tile_count == 0:
        return
    var starts = part_starts(bank)
    for i in range(bank.seam_colors + 2):
        var p = bank.seam_colors + 1 - i if back else i
        if p == 0:
            _ = run_loop[_strip_block[body]](crew, world, bank.strips, 1, LoopArgs.of(h, 0, Int(crew[].bank_address)))
            continue
        var first = Int(starts[unsafe_offset=bank.strips + p - 1])
        var count = Int(starts[unsafe_offset=bank.strips + p]) - first
        var args = LoopArgs.of(h, first, Int(crew[].bank_address))
        if p <= bank.seam_colors:
            _ = run_loop[body](crew, world, count, TILE_GRAIN, args)
        else:
            _ = body(world, args, 0, count)


@always_inline
def _capped(v: Vec3Tile, limit: TileF32) -> Vec3Tile:
    var l2 = v.dot(v)
    var over = l2.gt(limit * limit)
    return v * over.select(limit / sqrt(over.select(l2, TileF32(1.0))), TileF32(1.0))


@always_inline
def _arm_mass(i: SymMat3Tile, r: Vec3Tile) -> SymMat3Tile:
    """What the turn of a body adds to the slip at the end of arm `r`: (r x e) . K . (r x e) for each pair of axes."""
    # K times r x e for each axis e, less a component along it that nothing reads
    var xx = i.xx * r.y - i.xy * r.x; var xz = i.xz * r.x - i.xx * r.z
    var yx = i.yy * r.z - i.yz * r.y; var yy = i.xy * r.y - i.yy * r.x; var yz = i.yz * r.x - i.xy * r.z
    var zx = i.yz * r.z - i.zz * r.y; var zy = i.xz * r.y - i.yz * r.x; var zz = i.zz * r.x - i.xz * r.z
    return SymMat3Tile(
        r.z * yx - r.y * zx, r.x * zz - r.z * xz, r.y * xx - r.x * yy, r.z * yz - r.y * zz, r.z * yy - r.y * zy, r.x * zy - r.z * xx
    )


@always_inline
def _point_mass(m: TileF32, ia: SymMat3Tile, ib: SymMat3Tile, ra: Vec3Tile, rb: Vec3Tile) -> SymMat3Tile:
    """Inverse of what a unit impulse along each world axis adds to the slip: `_joint_block` for a ball."""
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var a = _arm_mass(ia, ra)
    var b = _arm_mass(ib, rb)
    var xx = m + a.xx + b.xx; var yy = m + a.yy + b.yy; var zz = m + a.zz + b.zz
    var xy = a.xy + b.xy; var xz = a.xz + b.xz; var yz = a.yz + b.yz
    var cxx = yy * zz - yz * yz
    var cxy = xz * yz - xy * zz
    var cxz = xy * yz - xz * yy
    var det = xx * cxx + xy * cxy + xz * cxz
    var scale = xx + yy + zz
    var sound = det.gt(scale * scale * scale * TileF32(1e-12))
    var d = sound.select(one / sound.select(det, one), zero)
    var out = SymMat3Tile(
        cxx * d, (xx * zz - xz * xz) * d, (xx * yy - xy * xy) * d, cxy * d, cxz * d, (xy * xz - xx * yz) * d
    )
    if not sound.reduce_and():
        # Only the diagonal, as in `_sym_inverse`. An empty lane has none.
        var least = scale * TileF32(1e-6)
        var there = ~sound
        var used = xx.gt(least)
        out.xx = (there & used).select(one / used.select(xx, one), out.xx)
        used = yy.gt(least)
        out.yy = (there & used).select(one / used.select(yy, one), out.yy)
        used = zz.gt(least)
        out.zz = (there & used).select(one / used.select(zz, one), out.zz)
    return out


@always_inline
def _is_round(i: SymMat3Tile) -> TileBool:
    """Whether every axis of the body has the same moment, which leaves the matrix exactly diagonal."""
    var zero = TileF32(0.0)
    return i.xx.eq(i.yy) & i.yy.eq(i.zz) & i.xy.eq(zero) & i.xz.eq(zero) & i.yz.eq(zero)


@fieldwise_init
struct _Arms(TrivialRegisterPassable):
    """Where eight joints are at the current pose."""
    var a: Vec3Tile
    var b: Vec3Tile
    var gap: Vec3Tile

    @staticmethod
    @always_inline
    def at(t: RowPtr, a: RowBlock, b: RowBlock) -> Self:
        """From the displacement rows of the bodies."""
        var a0 = _get3(t, ROW_ARM_A0)
        var b0 = _get3(t, ROW_ARM_B0)
        var moved_a = _turned(QuatTile(a.e, a.f, a.g, a.h), a0)
        var moved_b = _turned(QuatTile(b.e, b.f, b.g, b.h), b0)
        var way = Vec3Tile(b.a - a.a, b.b - a.b, b.c - a.c)
        return Self(a0 + moved_a, b0 + moved_b, _get3(t, ROW_GAP0) + way + (moved_b - moved_a))


@always_inline
def _inertia(r: RowBlock) -> SymMat3Tile:
    return SymMat3Tile(r.a, r.b, r.c, r.e, r.f, r.g)


@always_inline
def _gyro_acceleration(world: PhysicsWorld, idx: TileU32, i: SymMat3Tile, w: Vec3Tile) -> Vec3Tile:
    """Angular acceleration of free bodies: inv(I) (I w x w)."""
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var round_body = _is_round(i)
    if round_body.reduce_and():
        return Vec3Tile(zero, zero, zero)
    var o = gather_row(world, idx, 3)
    var q = QuatTile(o.a, o.b, o.c, o.d)
    var b = _rotate(QuatTile(-o.a, -o.b, -o.c, o.d), w)
    var m = Vec3Tile(one / round_body.select(one, o.e), one / round_body.select(one, o.f), one / round_body.select(one, o.g))
    var g = _rotate(q, Vec3Tile(o.e * (m.y - m.z) * b.y * b.z, o.f * (m.z - m.x) * b.z * b.x, o.g * (m.x - m.y) * b.x * b.y))
    return Vec3Tile(round_body.select(zero, g.x), round_body.select(zero, g.y), round_body.select(zero, g.z))


def pose_joint_tiles(crew: CrewPtr, world: PhysicsWorld, h: Float32):
    """First half of `joints_warm_start`: arms, masses, the bend of the paths and how much of the last impulse
    is left. Reads the velocities before any joint has changed them."""
    var args = LoopArgs.of(h, 0, Int(crew[].bank_address))
    _ = run_loop[_pose_block](crew, world, crew[].bank()[].tile_count, TILE_GRAIN, args)


def _pose_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    ref bank = joints_at(args.at)[]
    var h = args.h
    var one = TileF32(1.0)
    for tile in range(begin, end):
        var t = _joint_tile(bank, tile)
        var a_idx = _get_u32(t, ROW_A)
        var b_idx = _get_u32(t, ROW_B)
        var arms = _Arms.at(t, gather_row(world, a_idx, 1), gather_row(world, b_idx, 1))
        var a = gather_row(world, a_idx, 2)
        var b = gather_row(world, b_idx, 2)
        var m = a.d + b.d
        var ia = _inertia(a)
        var ib = _inertia(b)
        _put3(t, ROW_ARM_A, arms.a)
        _put3(t, ROW_ARM_B, arms.b)
        _put3(t, ROW_BIAS, arms.gap * _get(t, ROW_RATE))
        _put_inertia(t, ROW_IA, ia)
        _put_inertia(t, ROW_IB, ib)
        _put_inertia(t, ROW_POINT, _point_mass(m, ia, ib, arms.a, arms.b))
        var va = gather_row(world, a_idx, 0)
        var vb = gather_row(world, b_idx, 0)
        var wa = Vec3Tile(va.e, va.f, va.g)
        var wb = Vec3Tile(vb.e, vb.f, vb.g)
        var f = _get3(t, ROW_FORCE)
        var lost_a = arms.a.cross(wa.cross(f))
        var lost_b = arms.b.cross(wb.cross(f))
        var error = (lost_a.dot(ia.mul(lost_a)) + lost_b.dot(ib.mul(lost_b))) * TileF32(h * h)
        var room = f.dot(f) * m * TileF32(WARM_ERROR)
        var over = error.gt(room)
        _put3(t, ROW_FORCE, f * over.select(room / over.select(error, one), one))
        var turn2 = max(wa.dot(wa), wb.dot(wb)) * TileF32(h * h)
        var fast = turn2.gt(TileF32(ARC_TURN2))
        var half = fast.select(TileF32(ARC_TURN2) / fast.select(turn2, one), one) * TileF32(Float32(0.5) * h)
        var bend = wb.cross(wb.cross(arms.b)) - wa.cross(wa.cross(arms.a))
        bend = bend + _gyro_acceleration(world, b_idx, ib, wb).cross(arms.b)
        bend = bend - _gyro_acceleration(world, a_idx, ia, wa).cross(arms.a)
        _put3(t, ROW_BEND, bend * half)
    return 0


@always_inline
def _push(mut a: RowBlock, mut b: RowBlock, f: Vec3Tile, turn_a: Vec3Tile, turn_b: Vec3Tile):
    """Adds impulse `f` on B, and its opposite on A, to the velocities. The turns are what it does to the spins."""
    a.a -= f.x * a.d; a.b -= f.y * a.d; a.c -= f.z * a.d
    a.e -= turn_a.x; a.f -= turn_a.y; a.g -= turn_a.z
    b.a += f.x * b.d; b.b += f.y * b.d; b.c += f.z * b.d
    b.e += turn_b.x; b.f += turn_b.y; b.g += turn_b.z


def warm_joint_tiles(crew: CrewPtr, world: PhysicsWorld):
    """Applies the impulses of the last substep."""
    _sweep_tiles[_warm_block](crew, world)


def _warm_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    ref bank = joints_at(args.at)[]
    for tile in range(args.first + begin, args.first + end):
        var t = _joint_tile(bank, tile)
        var a_idx = _get_u32(t, ROW_A)
        var b_idx = _get_u32(t, ROW_B)
        var a = gather_row(world, a_idx, 0)
        var b = gather_row(world, b_idx, 0)
        var f = _get3(t, ROW_FORCE)
        _push(
            a, b, f, _get_inertia[TILE_WIDTH](t, ROW_IA).mul(_get3(t, ROW_ARM_A).cross(f)),
            _get_inertia[TILE_WIDTH](t, ROW_IB).mul(_get3(t, ROW_ARM_B).cross(f)),
        )
        scatter_motion(world, a_idx, a)
        scatter_motion(world, b_idx, b)
    return 0


@always_inline
def _close(
    t: RowPtr, mut a: RowBlock, mut b: RowBlock, ra: Vec3Tile, rb: Vec3Tile, ia: SymMat3Tile, ib: SymMat3Tile,
    point: SymMat3Tile, more: Vec3Tile,
):
    """Stops the slip of the anchors plus `more`, less what a spring gives way."""
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var slip = Vec3Tile(b.a - a.a, b.b - a.b, b.c - a.c) + (
        Vec3Tile(b.e, b.f, b.g).cross(rb) - Vec3Tile(a.e, a.f, a.g).cross(ra)
    ) + more
    var f = point.mul(slip)
    var ta = ra.cross(f)
    var tb = rb.cross(f)
    var turn_a = ia.mul(ta)
    var turn_b = ib.mul(tb)
    # See `_closing_impulse`
    var work = f.dot(f) * (a.d + b.d) + ta.dot(turn_a) + tb.dot(turn_b)
    var some = work.gt(zero)
    var share = some.select(-slip.dot(f) / some.select(work, one), zero)
    var last = _get3(t, ROW_FORCE)
    var give = _get(t, ROW_IMPULSE_SCALE)
    if give.gt(zero).reduce_or():
        f = f * (share * _get(t, ROW_MASS_SCALE)) - last * give
        turn_a = ia.mul(ra.cross(f))
        turn_b = ib.mul(rb.cross(f))
    else:
        f = f * share
        turn_a = turn_a * share
        turn_b = turn_b * share
    _put3(t, ROW_FORCE, last + f)
    _push(a, b, f, turn_a, turn_b)


def aim_joint_tiles(crew: CrewPtr, world: PhysicsWorld):
    """The biased sweep of `joints_solve`."""
    _sweep_tiles[_aim_block](crew, world)


def _aim_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    ref bank = joints_at(args.at)[]
    for tile in range(args.first + begin, args.first + end):
        var t = _joint_tile(bank, tile)
        var a_idx = _get_u32(t, ROW_A)
        var b_idx = _get_u32(t, ROW_B)
        var a = gather_row(world, a_idx, 0)
        var b = gather_row(world, b_idx, 0)
        _close(
            t, a, b, _get3(t, ROW_ARM_A), _get3(t, ROW_ARM_B), _get_inertia[TILE_WIDTH](t, ROW_IA),
            _get_inertia[TILE_WIDTH](t, ROW_IB), _get_inertia[TILE_WIDTH](t, ROW_POINT),
            _get3(t, ROW_BEND) + _get3(t, ROW_BIAS),
        )
        scatter_motion(world, a_idx, a)
        scatter_motion(world, b_idx, b)
    return 0


@always_inline
def _small_turn(v: Vec3Tile) -> QuatTile:
    """Unit quaternions of rotation vectors, by their series up to 0.01 rad."""
    var r2 = v.dot(v)
    var s = TileF32(0.5) - r2 * TileF32(1.0 / 48.0)
    var w = TileF32(1.0) - r2 * TileF32(0.125)
    var far = r2.gt(TileF32(1e-4))
    if far.reduce_or():
        var q = _exp_quat(v)
        return QuatTile(far.select(q.x, v.x * s), far.select(q.y, v.y * s), far.select(q.z, v.z * s), far.select(q.w, w))
    return QuatTile(v.x * s, v.y * s, v.z * s, w)


@always_inline
def _shift(world: PhysicsWorld, idx: TileU32, mut d: RowBlock, mut v: RowBlock, i: SymMat3Tile, move: Vec3Tile, turn: Vec3Tile):
    """Displaces the bodies that have mass. Their momentum and their energy stay, as in `joints.mojo`.
    The orientation of round bodies waits for `follow_tile_turns`."""
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    var free = v.d.gt(zero)
    var by = _small_turn(turn)
    var p = turned_by(by, QuatTile(d.e, d.f, d.g, d.h))
    d.a = free.select(d.a + move.x, d.a); d.b = free.select(d.b + move.y, d.b); d.c = free.select(d.c + move.z, d.c)
    d.e = free.select(p.x, d.e); d.f = free.select(p.y, d.f); d.g = free.select(p.z, d.g); d.h = free.select(p.w, d.h)
    scatter_moving(world, idx, 1, d, free)
    var uneven = free & ~_is_round(i)
    if not uneven.reduce_or():
        return
    var o = gather_row(world, idx, 3)
    var before = QuatTile(o.a, o.b, o.c, o.d)
    var q = turned_by(by, before)
    var kept = uneven & turn.dot(turn).gt(TileF32(SPIN_KEPT2))
    var inv = Vec3Tile(kept.select(o.e, one), kept.select(o.f, one), kept.select(o.g, one))
    var w = _rotate(QuatTile(-o.a, -o.b, -o.c, o.d), Vec3Tile(v.e, v.f, v.g))
    var l = Vec3Tile(w.x / inv.x, w.y / inv.y, w.z / inv.z)
    var change = _rotate(QuatTile(-q.x, -q.y, -q.z, q.w), _rotate(before, l)) - l  # Seen from the body
    var most = TileF32(2.0) * min(inv.x, min(inv.y, inv.z))
    var u = w + Vec3Tile(change.x * min(inv.x, most), change.y * min(inv.y, most), change.z * min(inv.z, most))
    var energy = u.x * u.x / inv.x + u.y * u.y / inv.y + u.z * u.z / inv.z
    kept = kept & energy.gt(zero)
    var r = _rotate(q, u * sqrt(max(w.dot(l), zero) / kept.select(energy, one)))
    v.e = kept.select(r.x, v.e); v.f = kept.select(r.y, v.f); v.g = kept.select(r.z, v.g)
    o.a = uneven.select(q.x, o.a); o.b = uneven.select(q.y, o.b)
    o.c = uneven.select(q.z, o.c); o.d = uneven.select(q.w, o.d)
    scatter_moving(world, idx, 3, o, uneven)


def follow_tile_turns(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Gives the round bodies of the tiles the orientation that belongs to their turn since the step began. In a substep
    only single joints and joints with a drive read it."""
    var listed = world.u32_col(scratch_column(world, LISTED_COLUMN))
    for i in range(begin * TILE_WIDTH, end * TILE_WIDTH, TILE_WIDTH):
        var idx = listed.unsafe_load[width=TILE_WIDTH](i)
        var o = gather_row(world, idx, 3)
        var even = o.e.gt(TileF32(0.0)) & o.e.eq(o.f) & o.f.eq(o.g)
        if not even.reduce_or():
            continue
        var d = gather_row(world, idx, 1)
        var q = turned_by(QuatTile(d.e, d.f, d.g, d.h), _gather_quat(world, idx))
        o.a = even.select(q.x, o.a); o.b = even.select(q.y, o.b)
        o.c = even.select(q.z, o.c); o.d = even.select(q.w, o.d)
        scatter_moving(world, idx, 3, o, even)
    return 0


def relax_joint_tiles(crew: CrewPtr, world: PhysicsWorld, h: Float32):
    """The relaxation sweep of `joints_solve`, from the last tile to the first."""
    _sweep_tiles[_relax_block](crew, world, h, True)
    ref bank = crew[].bank()[]
    if bank.single_joints > 0 or bank.tree_count > bank.loose_trees:
        _ = run_loop[follow_tile_turns](crew, world, bank.tile_bodies, BODY_GRAIN, LoopArgs.of())


def _relax_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    ref bank = joints_at(args.at)[]
    var h = args.h
    var zero = TileF32(0.0)
    var one = TileF32(1.0)
    for tile in range(args.first + end - 1, args.first + begin - 1, -1):
        var t = _joint_tile(bank, tile)
        var a_idx = _get_u32(t, ROW_A)
        var b_idx = _get_u32(t, ROW_B)
        var da = gather_row(world, a_idx, 1)
        var db = gather_row(world, b_idx, 1)
        var a = gather_row(world, a_idx, 0)
        var b = gather_row(world, b_idx, 0)
        var m = a.d + b.d
        var ia = _inertia(gather_row(world, a_idx, 2))
        var ib = _inertia(gather_row(world, b_idx, 2))
        var arms = _Arms.at(t, da, db)
        var rigid = _get(t, ROW_IMPULSE_SCALE).eq(zero)
        var gap = _capped(arms.gap, TileF32(JOINT_MAX_PUSH * h)) * rigid.select(one, zero)
        var f = _point_mass(m, ia, ib, arms.a, arms.b).mul(gap)
        _shift(world, a_idx, da, a, ia, f * a.d, ia.mul(arms.a.cross(f)))
        _shift(world, b_idx, db, b, ib, f * -b.d, ib.mul(arms.b.cross(f)) * TileF32(-1.0))
        arms = _Arms.at(t, da, db)
        _close(t, a, b, arms.a, arms.b, ia, ib, _point_mass(m, ia, ib, arms.a, arms.b), _get3(t, ROW_BIAS))
        scatter_motion(world, a_idx, a)
        scatter_motion(world, b_idx, b)
    return 0
