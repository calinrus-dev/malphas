"""Convex polyhedra against each other: separating axes, face clipping and edge crossings.

Of the pairs of edges only those that make a face on the Minkowski sum can separate the shapes:
their arcs cross on the Gauss map, where a face is a point and an edge the arc between its faces.
A box takes part as a polyhedron of its own, built on the fly.
"""

from std.bit import count_leading_zeros, count_trailing_zeros
from std.math import sqrt
from std.memory import Pointer, pack_bits
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import Quat, TileBool, TileU32
from .box_contact import AXIS_BIAS, AXIS_NOISE, CLIP_SLACK, ShapeAxes, _dot3, _vec3
from .contact import MAX_PATCH_POINTS, ContactSet, PatchF32
from .distance import ConvexCore, _wide, core_distance
from .hull import HULL_EDGES, HULL_FACES, HullEdge, PhysicsHull
from .types import HULL_VERTICES, SHAPE_CAPSULE

comptime CLIP_POINTS: Int = 2 * HULL_VERTICES  # Of a face cut by the sides of another one
comptime EDGE_TILES: Int = (HULL_EDGES + TILE_WIDTH - 1) // TILE_WIDTH
comptime BOUND_SLACK: Float32 = 1e-3  # Of the sizes: how far a vertex can lie off its face, with room to spare
comptime LANES = TileU32(0, 1, 2, 3, 4, 5, 6, 7)
comptime PARALLEL: Float32 = 1e-6  # Squared sine of the angle below which two edges give no axis

# Names of a point, the same whichever shape cuts the other: a vertex, or a crossing of two edges by
# the vertices they join
comptime ID_CORNER_A: UInt32 = 1 << 24
comptime ID_CORNER_B: UInt32 = 2 << 24
comptime ID_CROSS: UInt32 = 3 << 24
comptime ID_ROUND: UInt32 = 4 << 24  # Of a ball or capsule: its nearest point, or one end of a line

comptime FACE_COSINE: Float32 = 0.9999  # The nearest feature of a polyhedron is a face
comptime LINE_SLOPE: Float32 = 0.05     # Steepest capsule that still lies on it


@fieldwise_init
struct Faces(TrivialRegisterPassable):
    """A polyhedron in its own axes, with the layout of `PhysicsHull`."""
    var x: Pointer[Float32, ImmUntrackedOrigin]
    var y: Pointer[Float32, ImmUntrackedOrigin]
    var z: Pointer[Float32, ImmUntrackedOrigin]
    var nx: Pointer[Float32, ImmUntrackedOrigin]
    var ny: Pointer[Float32, ImmUntrackedOrigin]
    var nz: Pointer[Float32, ImmUntrackedOrigin]
    var offset: Pointer[Float32, ImmUntrackedOrigin]
    var edges: Pointer[HullEdge, ImmUntrackedOrigin]
    var loop: Pointer[UInt8, ImmUntrackedOrigin]
    var first: Pointer[UInt16, ImmUntrackedOrigin]
    var vertex_count: Int
    var face_count: Int
    var edge_count: Int
    var size: Float32   # Sum of the half extents of its box
    var thin: Float32   # Distance from the center to the nearest face

    @always_inline
    def normal(self, f: Int) -> Vec3f:
        return Vec3f(self.nx[unsafe_offset=f], self.ny[unsafe_offset=f], self.nz[unsafe_offset=f])

    @always_inline
    def vertex(self, i: Int) -> Vec3f:
        return Vec3f(self.x[unsafe_offset=i], self.y[unsafe_offset=i], self.z[unsafe_offset=i])

    @always_inline
    def corner(self, f: Int, i: Int) -> Int:
        """Vertex `i` of face `f`."""
        return Int(self.loop[unsafe_offset=Int(self.first[unsafe_offset=f]) + i])

    @always_inline
    def corners(self, f: Int) -> Int:
        return Int(self.first[unsafe_offset=f + 1]) - Int(self.first[unsafe_offset=f])


@always_inline
def _at[T: AnyType, N: Int, //](ref a: Array[T, N]) -> Pointer[T, ImmUntrackedOrigin]:
    return Pointer[T, ImmUntrackedOrigin](unsafe_from_address=Int(a.unsafe_ptr()))


@always_inline
def faces_of(hull: PhysicsHull) -> Faces:
    return Faces(
        _at(hull.x), _at(hull.y), _at(hull.z), _at(hull.nx), _at(hull.ny), _at(hull.nz), _at(hull.offset),
        _at(hull.edges), _at(hull.loop), _at(hull.first), hull.vertex_count, hull.face_count, hull.edge_count,
        hull.half.x + hull.half.y + hull.half.z, hull.inner,
    )


@fieldwise_init
struct _Frame(TrivialRegisterPassable):
    """Axes and center of a shape in the frame of the other one."""
    var x: PatchF32
    var y: PatchF32
    var z: PatchF32
    var at: Vec3f

    @always_inline
    def turn(self, v: Vec3f) -> Vec3f:
        return _vec3(self.x * v.x + self.y * v.y + self.z * v.z)

    @always_inline
    def turn_tile(self, v: Vec3Tile) -> Vec3Tile:
        return Vec3Tile(
            v.x * self.x[0] + v.y * self.y[0] + v.z * self.z[0],
            v.x * self.x[1] + v.y * self.y[1] + v.z * self.z[1],
            v.x * self.x[2] + v.y * self.y[2] + v.z * self.z[2],
        )

    @always_inline
    def turn_back(self, v: Vec3f) -> Vec3f:
        return Vec3f(
            self.x[0] * v.x + self.x[1] * v.y + self.x[2] * v.z,
            self.y[0] * v.x + self.y[1] * v.y + self.y[2] * v.z,
            self.z[0] * v.x + self.z[1] * v.y + self.z[2] * v.z,
        )


@always_inline
def _lowest(
    x: Pointer[Float32, _], y: Pointer[Float32, _], z: Pointer[Float32, _], count: Int, n: Vec3f
) -> Float32:
    """Least height of a vertex along `n`."""
    var low = TileF32(3e38)
    for i in range(0, count, TILE_WIDTH):
        low = min(low, (
            x.unsafe_load[width=TILE_WIDTH](i) * n.x + y.unsafe_load[width=TILE_WIDTH](i) * n.y
            + z.unsafe_load[width=TILE_WIDTH](i) * n.z
        ))
    return low.reduce_min()


struct _Placed:
    """The vertices of a polyhedron in the frame of the other one."""
    var x: Array[Float32, HULL_VERTICES]
    var y: Array[Float32, HULL_VERTICES]
    var z: Array[Float32, HULL_VERTICES]
    var count: Int

    def __init__(out self, f: Faces, frame: _Frame):
        self.x = Array[Float32, HULL_VERTICES](uninitialized=True)
        self.y = Array[Float32, HULL_VERTICES](uninitialized=True)
        self.z = Array[Float32, HULL_VERTICES](uninitialized=True)
        self.count = f.vertex_count
        for i in range(0, f.vertex_count, TILE_WIDTH):
            var x = f.x.unsafe_load[width=TILE_WIDTH](i)
            var y = f.y.unsafe_load[width=TILE_WIDTH](i)
            var z = f.z.unsafe_load[width=TILE_WIDTH](i)
            self.x.unsafe_ptr().unsafe_store[width=TILE_WIDTH](i, x * frame.x[0] + y * frame.y[0] + z * frame.z[0] + frame.at.x)
            self.y.unsafe_ptr().unsafe_store[width=TILE_WIDTH](i, x * frame.x[1] + y * frame.y[1] + z * frame.z[1] + frame.at.y)
            self.z.unsafe_ptr().unsafe_store[width=TILE_WIDTH](i, x * frame.x[2] + y * frame.y[2] + z * frame.z[2] + frame.at.z)

    @always_inline
    def lowest(self, n: Vec3f) -> Float32:
        return _lowest(self.x.unsafe_ptr(), self.y.unsafe_ptr(), self.z.unsafe_ptr(), self.count, n)

    @always_inline
    def vertex(self, i: Int) -> Vec3f:
        return Vec3f(self.x[i], self.y[i], self.z[i])


@always_inline
def _eight(v: Vec3f) -> Vec3Tile:
    return Vec3Tile(TileF32(v.x), TileF32(v.y), TileF32(v.z))


struct _Heights:
    """Of the center of the other polyhedron over each face. Less the ball inside that one, it bounds what the face
    can separate. Any other point inside will do, without a ball."""
    var over: Array[Float32, HULL_FACES + 4]
    var top: Int  # The face furthest below the center

    def __init__(out self, f: Faces, center: Vec3f):
        self.over = Array[Float32, HULL_FACES + 4](uninitialized=True)
        var most = TileF32(-3e38)
        var at = TileU32(0)
        for i in range(0, f.face_count, TILE_WIDTH):
            var h = (
                f.nx.unsafe_load[width=TILE_WIDTH](i) * center.x + f.ny.unsafe_load[width=TILE_WIDTH](i) * center.y
                + f.nz.unsafe_load[width=TILE_WIDTH](i) * center.z - f.offset.unsafe_load[width=TILE_WIDTH](i)
            )
            self.over.unsafe_ptr().unsafe_store[width=TILE_WIDTH](i, h)
            at = h.gt(most).select(TileU32(UInt32(i)) + LANES, at)
            most = max(most, h)
        self.top = Int(most.eq(TileF32(most.reduce_max())).select(at, TileU32(0xFFFFFFFF)).reduce_min())


def _best_face(f: Faces, heights: _Heights, other: _Placed, ball: Float32, margin: Float32) -> Tuple[Int, Float32]:
    """The face that separates most, and by how much. Stops at one beyond the margin. The other polyhedron has the
    ball of radius `ball` around its center inside."""
    var best = heights.top
    var most = other.lowest(f.normal(best)) - f.offset[unsafe_offset=best]
    for t in range(0, f.face_count, TILE_WIDTH):
        if most > margin:
            break
        var open = pack_bits(heights.over.unsafe_ptr().unsafe_load[width=TILE_WIDTH](t).gt(TileF32(most + ball)))
        while open != 0:
            var i = t + Int(count_trailing_zeros(open))
            open &= open - 1
            var sep = other.lowest(f.normal(i)) - f.offset[unsafe_offset=i]
            if sep > most or (sep == most and i < best):
                most = sep
                best = i
                open &= pack_bits(heights.over.unsafe_ptr().unsafe_load[width=TILE_WIDTH](t).gt(TileF32(most + ball)))
    return best, most


def _best_face(f: Faces, other: _Placed, margin: Float32) -> Tuple[Int, Float32]:
    return _best_face(f, _Heights(f, other.vertex(0)), other, -BOUND_SLACK * f.size, margin)


@always_inline
def _top_gap(f: Faces, heights: _Heights, axes: ShapeAxes, other: Faces, other_axes: ShapeAxes) -> Float32:
    """How far the face furthest below the center of the other polyhedron separates them, but for the rounding."""
    var n = f.normal(heights.top)
    var turned = _vec3(other_axes.to_local(axes.to_world(PatchF32(n.x, n.y, n.z, 0.0))))
    return heights.over[heights.top] + _lowest(other.x, other.y, other.z, other.vertex_count, turned)


struct _NearEdges:
    """The edges of a polyhedron with a direction between the normals beside them along which the center of the
    other one is `least` or more over the edge. Free of branches, as any of them would be hard to predict."""
    var edges: Array[HullEdge, HULL_EDGES]
    var count: Int

    def __init__(out self, f: Faces, heights: _Heights, least: Float32):
        self.edges = Array[HullEdge, HULL_EDGES](uninitialized=True)
        var some = 0
        for i in range(f.edge_count):
            var edge = f.edges[unsafe_offset=i]
            self.edges[some] = edge
            some += Int(max(heights.over[Int(edge.left)], heights.over[Int(edge.right)]) >= min(least, Float32(0.0)))
        var kept = 0
        for i in range(some):
            var edge = self.edges[i]
            var high = max(heights.over[Int(edge.left)], heights.over[Int(edge.right)])
            # Between the normals it grows by one over the cosine of half their angle at most
            var c = f.normal(Int(edge.left)).dot(f.normal(Int(edge.right)))
            self.edges[kept] = edge
            kept += Int((high >= least) | (Float32(2.0) * high * high >= least * least * (Float32(1.0) + c)))
        self.count = kept

    @always_inline
    def of(self, f: Faces) -> Faces:
        """The polyhedron with these edges alone. They have to outlive it."""
        var near = f
        near.edges = _at(self.edges)
        near.edge_count = self.count
        return near


struct _EdgeTiles:
    """The edges of a polyhedron in the frame of the other one, eight at a time."""
    var start: Array[Vec3Tile, EDGE_TILES]
    var along: Array[Vec3Tile, EDGE_TILES]
    var left: Array[Vec3Tile, EDGE_TILES]   # Normals beside each edge, turned inwards
    var right: Array[Vec3Tile, EDGE_TILES]
    var count: Int

    def __init__(out self, f: Faces, frame: _Frame, placed: _Placed):
        self.start = Array[Vec3Tile, EDGE_TILES](uninitialized=True)
        self.along = Array[Vec3Tile, EDGE_TILES](uninitialized=True)
        self.left = Array[Vec3Tile, EDGE_TILES](uninitialized=True)
        self.right = Array[Vec3Tile, EDGE_TILES](uninitialized=True)
        self.count = (f.edge_count + TILE_WIDTH - 1) // TILE_WIDTH
        for t in range(self.count):
            var p = _eight(Vec3f(0.0, 0.0, 0.0))
            var q = p; var l = p; var r = p
            comptime for k in range(TILE_WIDTH):
                var edge = f.edges[unsafe_offset=min(t * TILE_WIDTH + k, f.edge_count - 1)]
                var from_ = placed.vertex(Int(edge.a)); var to = placed.vertex(Int(edge.b))
                var nl = f.normal(Int(edge.left)); var nr = f.normal(Int(edge.right))
                p.x[k] = from_.x; p.y[k] = from_.y; p.z[k] = from_.z
                q.x[k] = to.x; q.y[k] = to.y; q.z[k] = to.z
                l.x[k] = nl.x; l.y[k] = nl.y; l.z[k] = nl.z
                r.x[k] = nr.x; r.y[k] = nr.y; r.z[k] = nr.z
            # The lanes left over take no part, as edges without length
            var used = LANES.lt(TileU32(UInt32(f.edge_count - t * TILE_WIDTH)))
            self.start[t] = p
            self.along[t] = (q - p) * used.select(TileF32(1.0), TileF32(0.0))
            self.left[t] = frame.turn_tile(l) * TileF32(-1.0); self.right[t] = frame.turn_tile(r) * TileF32(-1.0)


@always_inline
def _arcs_cross(b: _EdgeTiles, t: Int, along: Vec3Tile, left: Vec3Tile, right: Vec3Tile) -> TileBool:
    """Which edges of a tile make a face on the Minkowski sum with an edge of the other polyhedron."""
    var zero = TileF32(0.0)
    var cba = b.left[t].dot(along)
    var dba = b.right[t].dot(along)
    var adc = left.dot(b.along[t])
    var bdc = right.dot(b.along[t])
    return (cba * dba).lt(zero) & (adc * bdc).lt(zero) & (cba * bdc).gt(zero)


@always_inline
def _edge_gaps[plate: Bool = False](
    b: _EdgeTiles, t: Int, start: Vec3f, along: Vec3Tile, arm: Vec3f, crossing: TileBool
) -> TileF32:
    """How far the edges of a tile and one that begins at `start` separate, where their arcs cross. `arm` goes to it
    from the inside. Of a plate, pairs that only repeat its face do not count: rounding picks their side."""
    var n = along.cross(b.along[t])
    var n2 = n.dot(n)
    var arcs = crossing & n2.gt(along.dot(along) * b.along[t].dot(b.along[t]) * PARALLEL)
    var out = n.dot(_eight(arm))
    comptime if plate:
        arcs = arcs & (out * out).gt(n2 * TileF32(Float32(1e-4) * arm.dot(arm)))
    var sep = (b.start[t] - _eight(start)).dot(n) * out.lt(TileF32(0.0)).select(TileF32(-1.0), TileF32(1.0))
    return arcs.select(sep / sqrt(max(n2, TileF32(1e-38))), TileF32(-3e38))


def _best_edges(a: Faces, middle: Vec3f, b: _EdgeTiles, noise: Float32) -> Tuple[Int, Int, Float32]:
    """The pair of edges that separates most, in the frame of A, which has the point `middle` inside."""
    # Few tiles have arcs that cross, and which ones is hard to predict
    var crossing = Array[UInt32, HULL_EDGES * EDGE_TILES](uninitialized=True)
    var count = 0
    for i in range(a.edge_count):
        var edge = a.edges[unsafe_offset=i]
        var along = _eight(a.vertex(Int(edge.b)) - a.vertex(Int(edge.a)))
        var left = _eight(a.normal(Int(edge.left)))
        var right = _eight(a.normal(Int(edge.right)))
        for t in range(b.count):
            crossing[count] = UInt32(i * EDGE_TILES + t)
            count += Int(_arcs_cross(b, t, along, left, right).reduce_or())
    var most = TileF32(-3e38)
    var found = TileU32(0)  # The entry of `crossing` behind each lane of `most`
    for k in range(count):
        var t = Int(crossing[k]) % EDGE_TILES
        var edge = a.edges[unsafe_offset=Int(crossing[k]) // EDGE_TILES]
        var pa = a.vertex(Int(edge.a))
        var along = _eight(a.vertex(Int(edge.b)) - pa)
        var arcs = _arcs_cross(b, t, along, _eight(a.normal(Int(edge.left))), _eight(a.normal(Int(edge.right))))
        var sep = _edge_gaps(b, t, pa, along, pa - middle, arcs)
        found = sep.gt(most).select(TileU32(UInt32(k)), found)
        most = max(most, sep)
    var top = most.reduce_max()
    if top == Float32(-3e38):
        return 0, 0, top - noise
    # Of equals the first tile counts, and in it the last lane
    var at = most.eq(TileF32(top)).select(found, TileU32(0xFFFFFFFF))
    var first = at.reduce_min()
    var lane = TILE_WIDTH - 1 - Int(count_leading_zeros(pack_bits(at.eq(TileU32(first)))))
    var pair = Int(crossing[Int(first)])
    return pair // EDGE_TILES, pair % EDGE_TILES * TILE_WIDTH + lane, top - noise


struct _Cut:
    """A face cut by planes. `name` is the feature of each vertex and `side` that of the edge after it:
    two vertices of the cut face, or a side of the other one."""
    var p: Array[Vec3f, CLIP_POINTS]
    var name: Array[UInt32, CLIP_POINTS]
    var side: Array[UInt32, CLIP_POINTS]
    var count: Int

    def __init__(out self):
        self.p = Array[Vec3f, CLIP_POINTS](uninitialized=True)
        self.name = Array[UInt32, CLIP_POINTS](uninitialized=True)
        self.side = Array[UInt32, CLIP_POINTS](uninitialized=True)
        self.count = 0

    @always_inline
    def push(mut self, p: Vec3f, name: UInt32, side: UInt32):
        self.p[self.count] = p
        self.name[self.count] = name
        self.side[self.count] = side
        self.count += 1

    @always_inline
    def take(mut self, other: _Cut):
        """Copies the points of `other`, which has room for many more."""
        self.count = other.count
        for i in range(other.count):
            self.p[i] = other.p[i]
            self.name[i] = other.name[i]
            self.side[i] = other.side[i]


comptime CUT_BY_SIDE: UInt32 = 1 << 31


@always_inline
def _edge_name(a: Int, b: Int) -> UInt32:
    return UInt32(min(a, b) << 6 | max(a, b))


def _clip_on_face(
    ref_: Faces, other: Faces, frame: _Frame, placed: _Placed, f: Int, sep: Float32, margin: Float32, tie: Float32,
    ref_is_a: Bool, mut cut: _Cut, mut depth: Array[Float32, CLIP_POINTS],
) -> Int:
    """Cuts the face of `other` that looks at face `f` by the sides of that one. Leaves in `cut` the corners
    of what is left that lie within the margin, in the frame of the reference, and returns their number."""
    var n = ref_.normal(f)
    var offset = ref_.offset[unsafe_offset=f]
    var facing = 0
    var least = Float32(3e38)
    var back = frame.turn_back(n)
    for i in range(0, other.face_count, TILE_WIDTH):
        var c = (
            other.nx.unsafe_load[width=TILE_WIDTH](i) * back.x + other.ny.unsafe_load[width=TILE_WIDTH](i) * back.y
            + other.nz.unsafe_load[width=TILE_WIDTH](i) * back.z
        )
        # Beside the face of a triangle lie the planes of its neighbors
        c = LANES.lt(TileU32(UInt32(other.face_count - i))).select(c, TileF32(3e38))
        var low = c.reduce_min()
        if low < least:
            least = low
            facing = i + Int(count_trailing_zeros(pack_bits(c.eq(TileF32(low)))))
    var corner_ref = ID_CORNER_A if ref_is_a else ID_CORNER_B
    var corner_other = ID_CORNER_B if ref_is_a else ID_CORNER_A
    var corners = other.corners(facing)
    for i in range(corners):
        var v = other.corner(facing, i)
        cut.push(placed.vertex(v), corner_other | UInt32(v), _edge_name(v, other.corner(facing, (i + 1) % corners)))
    var sides = ref_.corners(f)
    var slack = CLIP_SLACK * ref_.thin
    var rest = _Cut()
    var ways = Array[Float32, CLIP_POINTS](uninitialized=True)
    for s in range(sides):
        var va = ref_.corner(f, s)
        var vb = ref_.corner(f, (s + 1) % sides)
        var a = Vec3f(ref_.x[unsafe_offset=va], ref_.y[unsafe_offset=va], ref_.z[unsafe_offset=va])
        var way = Vec3f(ref_.x[unsafe_offset=vb], ref_.y[unsafe_offset=vb], ref_.z[unsafe_offset=vb]) - a
        var outward = way.cross(n).normalized()
        var limit = outward.dot(a) + slack
        # Like boxes, faces that meet only along an edge or at a corner carry nothing. One of a stacked
        # block has many such neighbors, and which way each would push is up to the rounding.
        var reach = Float32(3e38)
        var most = Float32(-3e38)
        for i in range(cut.count):
            ways[i] = outward.dot(cut.p[i])
            reach = min(reach, ways[i])
            most = max(most, ways[i])
        if reach >= limit - Float32(2.0) * slack and sep > -(slack + tie):
            return 0
        if most <= limit:
            continue
        rest.count = 0
        for i in range(cut.count):
            var j = i + 1 if i + 1 < cut.count else 0
            var hi = ways[i] - limit
            var hj = ways[j] - limit
            if hi <= Float32(0.0):
                rest.push(cut.p[i], cut.name[i], cut.side[i])
            if (hi <= Float32(0.0)) == (hj <= Float32(0.0)):
                continue
            var name: UInt32
            if (cut.side[i] & CUT_BY_SIDE) != 0:  # Two sides meet: a corner of the reference face
                name = corner_ref | UInt32(vb if s + 1 == sides and cut.side[i] == CUT_BY_SIDE else va)
            else:
                var mine = _edge_name(va, vb)
                name = ID_CROSS | (mine << 12 | cut.side[i] if ref_is_a else cut.side[i] << 12 | mine)
            rest.push(
                cut.p[i] + (cut.p[j] - cut.p[i]) * (hi / (hi - hj)), name,
                CUT_BY_SIDE | UInt32(s) if hi <= Float32(0.0) else cut.side[i],
            )
        cut.take(rest)
    var kept = 0
    for i in range(cut.count):
        var h = n.dot(cut.p[i]) - offset
        if h <= margin:
            cut.p[kept] = cut.p[i]
            cut.name[kept] = cut.name[i]
            depth[kept] = h
            kept += 1
    if kept > 0 or sep > Float32(0.0):
        return kept
    for i in range(placed.count):  # They overlap beside the face: the deepest vertex stands for all
        var p = placed.vertex(i)
        if n.dot(p) - offset <= sep + tie:
            cut.p[0] = p
            cut.name[0] = corner_other | UInt32(i)
            depth[0] = sep
            return 1
    return 0


def _collide_on_face(
    ref_: Faces, other: Faces, frame: _Frame, placed: _Placed, f: Int, sep: Float32, margin: Float32, tie: Float32,
    ref_is_a: Bool, mut points: Array[Vec3f, MAX_PATCH_POINTS], mut out: ContactSet,
):
    """Fills `points`, in the frame of the reference, and the separations and names of `out` with the best
    points of `other` on face `f`."""
    var cut = _Cut()
    var depth = Array[Float32, CLIP_POINTS](uninitialized=True)
    var kept = _clip_on_face(ref_, other, frame, placed, f, sep, margin, tie, ref_is_a, cut, depth)
    var n = ref_.normal(f)
    var chosen = Array[Int, MAX_PATCH_POINTS](fill=0)
    var count = kept
    if kept <= MAX_PATCH_POINTS:
        for i in range(kept):
            chosen[i] = i
    else:
        count = spread_points(cut, depth, kept, n, tie, chosen)
    for k in range(count):
        var i = chosen[k]
        points[k] = cut.p[i] - n * (Float32(0.5) * depth[i])
        out.push(points[k], depth[i], cut.name[i])


def spread_points(
    cut: _Cut, depth: Array[Float32, CLIP_POINTS], n: Int, normal: Vec3f, tie: Float32, mut chosen: Array[Int, MAX_PATCH_POINTS]
) -> Int:
    """The deepest point, the one furthest from it, and the ones that add the largest area on each side.
    Points within `tie` of the deepest count as equal, so rounding does not decide."""
    var lowest = Float32(3e38)
    for i in range(n):
        lowest = min(lowest, depth[i])
    var first = -1
    var reach = Float32(-3e38)
    for i in range(n):
        var r = cut.p[i].x + cut.p[i].y * Float32(0.61803399) + cut.p[i].z * Float32(0.3819660)
        if depth[i] <= lowest + tie and r > reach:
            reach = r
            first = i
    var second = first
    var far = Float32(-1.0)
    for i in range(n):
        var d = (cut.p[i] - cut.p[first]).length_sq()
        if d > far:
            far = d
            second = i
    var way = cut.p[second] - cut.p[first]
    var left = -1
    var right = -1
    var most = Float32(0.0)
    var least = Float32(0.0)
    for i in range(n):
        var area = way.cross(cut.p[i] - cut.p[first]).dot(normal)
        if area > most:
            most = area
            left = i
        if area < least:
            least = area
            right = i
    chosen[0] = first
    chosen[1] = second
    var count = 2
    if left >= 0:
        chosen[count] = left
        count += 1
    if right >= 0:
        chosen[count] = right
        count += 1
    return count


def _collide_on_edges(
    a: Faces, middle: Vec3f, b: Faces, placed: _Placed, i: Int, j: Int, mut points: Array[Vec3f, MAX_PATCH_POINTS],
    mut out: ContactSet,
) -> Tuple[Vec3f, Bool]:
    """One point where the two edges pass each other. Returns the normal, from A, which has the point
    `middle` inside, to B, and whether they pass between their ends."""
    var ea = a.edges[unsafe_offset=i]
    var eb = b.edges[unsafe_offset=j]
    var pa = a.vertex(Int(ea.a))
    var u = a.vertex(Int(ea.b)) - pa
    var pb = placed.vertex(Int(eb.a))
    var v = placed.vertex(Int(eb.b)) - pb
    var n = u.cross(v).normalized()
    if n.dot(pa - middle) < Float32(0.0):
        n = -n
    var d = pb - pa
    var uu = u.dot(u); var vv = v.dot(v); var uv = u.dot(v)
    var ud = u.dot(d); var vd = v.dot(d)
    var det = uu * vv - uv * uv
    var far_s = (ud * vv - vd * uv) / det
    var far_t = (ud * uv - vd * uu) / det
    var s = min(max(far_s, Float32(0.0)), Float32(1.0))
    var t = min(max(far_t, Float32(0.0)), Float32(1.0))
    points[0] = (pa + u * s + pb + v * t) * Float32(0.5)
    out.push(points[0], n.dot(d), ID_CROSS | _edge_name(Int(ea.a), Int(ea.b)) << 12 | _edge_name(Int(eb.a), Int(eb.b)))
    return n, s == far_s and t == far_t


@always_inline
def collide_polyhedra(a: Faces, qa: Quat, b: Faces, qb: Quat, d: Vec3f, margin: Float32, mut out: ContactSet):
    """Fills an empty `out` with the contact of A at the origin and B at `d`."""
    var found = out  # Of this frame, or LLVM takes the call for a tail call that sees no box on the stack
    _collide_polyhedra(a, qa, b, qb, d, margin, found)
    out = found


def _collide_polyhedra(a: Faces, qa: Quat, b: Faces, qb: Quat, d: Vec3f, margin: Float32, mut out: ContactSet):
    var ax = ShapeAxes.of(qa)
    var bx = ShapeAxes.of(qb)
    var shift = PatchF32(d.x, d.y, d.z, 0.0)
    var at = _vec3(ax.to_local(shift))
    var over_a = _Heights(a, at)
    # Most pairs do not touch, and one of these two faces shows it before any vertex is placed
    var room = margin + Float32(4.0) * AXIS_NOISE * (a.size + b.size + at.length())
    if _top_gap(a, over_a, ax, b, bx) > room:
        return
    var over_b = _Heights(b, -_vec3(bx.to_local(shift)))
    if _top_gap(b, over_b, bx, a, ax) > room:
        return
    var b_in_a = _Frame(ax.to_local(bx.x), ax.to_local(bx.y), ax.to_local(bx.z), at)
    var a_in_b = _Frame(bx.to_local(ax.x), bx.to_local(ax.y), bx.to_local(ax.z), -_vec3(bx.to_local(shift)))
    var placed_b = _Placed(b, b_in_a)
    var slack = BOUND_SLACK * (a.size + b.size)
    var fa, sep_a = _best_face(a, over_a, placed_b, b.thin - slack, margin)
    if sep_a > margin:
        return
    var placed_a = _Placed(a, a_in_b)
    var fb, sep_b = _best_face(b, over_b, placed_a, a.thin - slack, margin)
    if sep_b > margin:
        return
    var noise = AXIS_NOISE * (a.size + b.size + b_in_a.at.length())
    var center = Vec3f(0.0, 0.0, 0.0)
    var bias = AXIS_BIAS * min(a.thin, b.thin) + Float32(2.0) * noise
    var use_a = sep_b <= sep_a + bias if a.size >= b.size else sep_a > sep_b + bias
    # Only edges that can beat the face, or part the shapes, are of use
    var least = min((sep_a if use_a else sep_b) + bias, margin) - slack
    var edges_a = _NearEdges(a, over_a, least + b.thin)
    var edges_b = _NearEdges(b, over_b, least + a.thin)
    var near_a = edges_a.of(a)
    var near_b = edges_b.of(b)
    var i, j, sep_edges = _best_edges(near_a, center, _EdgeTiles(near_b, b_in_a, placed_b), noise)
    if sep_edges > margin:
        return
    var points = Array[Vec3f, MAX_PATCH_POINTS](fill=Vec3f(0.0, 0.0, 0.0))
    var n: Vec3f
    if sep_edges > (sep_a if use_a else sep_b) + bias:
        n = _collide_on_edges(near_a, center, near_b, placed_b, i, j, points, out)[0]
        out.normal = _vec3(ax.to_world(PatchF32(n.x, n.y, n.z, 0.0)))
    elif use_a:
        _collide_on_face(a, b, b_in_a, placed_b, fa, sep_a, margin, bias, True, points, out)
        n = a.normal(fa)
        out.normal = _vec3(ax.to_world(PatchF32(n.x, n.y, n.z, 0.0)))
    else:
        _collide_on_face(b, a, a_in_b, placed_a, fb, sep_b, margin, bias, False, points, out)
        n = b.normal(fb)
        out.normal = -_vec3(bx.to_world(PatchF32(n.x, n.y, n.z, 0.0)))
    _ = edges_a.count  # `near_a` and `near_b` point into them
    _ = edges_b.count
    var on_b = not use_a and not (sep_edges > sep_b + bias)
    for k in range(out.count):
        var p = PatchF32(points[k].x, points[k].y, points[k].z, 0.0)
        var w = _vec3(bx.to_world(p) + shift) if on_b else _vec3(ax.to_world(p))
        out.x[k] = w.x
        out.y[k] = w.y
        out.z[k] = w.z


# Two vertices that differ in one bit, and the faces on the left and right of the edge between them
comptime BOX_EDGES: SIMD[DType.uint8, 32] = [
    0, 1, 3, 5, 0, 2, 5, 1, 0, 4, 1, 3, 1, 3, 0, 5, 1, 5, 3, 0, 2, 3, 5, 2, 2, 6, 2, 1, 3, 7, 0, 2,
]
comptime BOX_LAST_EDGES: SIMD[DType.uint8, 16] = [4, 5, 4, 3, 4, 6, 1, 4, 5, 7, 4, 0, 6, 7, 2, 4]
comptime BOX_LOOPS: SIMD[DType.uint8, 32] = [
    1, 3, 7, 5, 0, 4, 6, 2, 2, 6, 7, 3, 0, 1, 5, 4, 4, 5, 7, 6, 0, 2, 3, 1, 0, 0, 0, 0, 0, 0, 0, 0,
]


struct BoxFaces:
    """A box as a polyhedron. Bit 0, 1 and 2 of a vertex tell its side in x, y and z, and the faces are
    +x, -x, +y, -y, +z and -z."""
    var x: Array[Float32, 8]
    var y: Array[Float32, 8]
    var z: Array[Float32, 8]
    var nx: Array[Float32, 8]
    var ny: Array[Float32, 8]
    var nz: Array[Float32, 8]
    var offset: Array[Float32, 8]
    var edges: Array[HullEdge, 12]
    var loop: Array[UInt8, 32]
    var first: Array[UInt16, 7]
    var half: Vec3f

    def __init__(out self, half: Vec3f):
        self.edges = Array[HullEdge, 12](uninitialized=True)
        self.loop = Array[UInt8, 32](uninitialized=True)
        self.half = half
        self.x = Array[Float32, 8](uninitialized=True)
        self.y = Array[Float32, 8](uninitialized=True)
        self.z = Array[Float32, 8](uninitialized=True)
        self.offset = Array[Float32, 8](uninitialized=True)
        # Whole tiles, as they are read back at once
        self.x.unsafe_ptr().unsafe_store(0, TileF32(-1.0, 1.0, -1.0, 1.0, -1.0, 1.0, -1.0, 1.0) * half.x)
        self.y.unsafe_ptr().unsafe_store(0, TileF32(-1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0) * half.y)
        self.z.unsafe_ptr().unsafe_store(0, TileF32(-1.0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0, 1.0) * half.z)
        self.offset.unsafe_ptr().unsafe_store(0, TileF32(half.x, half.x, half.y, half.y, half.z, half.z, 1e30, 1e30))
        self.nx = [1.0, -1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        self.ny = [0.0, 0.0, 1.0, -1.0, 0.0, 0.0, 0.0, 0.0]
        self.nz = [0.0, 0.0, 0.0, 0.0, 1.0, -1.0, 0.0, 0.0]
        self.edges.unsafe_ptr().unsafe_bitcast[UInt8]().unsafe_store[width=32](0, BOX_EDGES)
        self.edges.unsafe_ptr().unsafe_bitcast[UInt8]().unsafe_store[width=16](32, BOX_LAST_EDGES)
        self.loop.unsafe_ptr().unsafe_store[width=32](0, BOX_LOOPS)
        self.first = [0, 4, 8, 12, 16, 20, 24]

    def faces(self) -> Faces:
        return Faces(
            _at(self.x), _at(self.y), _at(self.z), _at(self.nx), _at(self.ny), _at(self.nz), _at(self.offset),
            _at(self.edges), _at(self.loop), _at(self.first), 8, 6, 12, self.half.x + self.half.y + self.half.z,
            min(self.half.x, min(self.half.y, self.half.z)),
        )


def collide_round_polyhedron(
    u: Vec3f, r: Float32, p: Faces, qp: Quat, core: ConvexCore, d: Vec3f, margin: Float32, mut out: ContactSet
):
    """Ball or capsule A at the origin, its core from `-u` to `u`, against polyhedron B at `d`, whose shape
    `core` repeats for the distance. Two points where the capsule lies along a face, else one."""
    var axes = ShapeAxes.of(qp)
    var a = axes.to_local(PatchF32(-d.x - u.x, -d.y - u.y, -d.z - u.z, 0.0))  # Ends of the core seen from B
    var b = axes.to_local(PatchF32(u.x - d.x, u.y - d.y, u.z - d.z, 0.0))
    # Most pairs do not touch, and the plane across the way to the nearest point of the core shows it
    var line = b - a
    var line2 = _dot3(line, line)
    var c = a + line * min(max(-_dot3(a, line) / max(line2, Float32(1e-30)), Float32(0.0)), Float32(1.0))
    var c2 = _dot3(c, c)
    var room = r + margin + Float32(4.0) * AXIS_NOISE * (p.size + sqrt(_dot3(a, a)) + sqrt(line2))
    var low = min(_dot3(a, c), _dot3(b, c))  # Of the core. Rounding can tilt the way to a long one
    if low + _lowest(p.x, p.y, p.z, p.vertex_count, -_vec3(c)) > room * sqrt(c2):
        return
    var round = ConvexCore.of(SHAPE_CAPSULE, Vec3f(r, u.length(), r), Quat.identity())
    round.a = _wide(u)
    var near = core_distance(round, core, _wide(d), Float64(r) + Float64(margin))
    var face = 0
    var sep = Float32(-3e38)
    var apart = near.distance > 1e-6 * Float64(p.size)
    var n: Vec3f  # From B to A, in the axes of B
    if apart:
        sep = Float32(near.distance) - r
        if sep > margin:
            return
        var w = near.normal
        n = -_vec3(axes.to_local(PatchF32(Float32(w[0]), Float32(w[1]), Float32(w[2]), 0.0)))
        var best = Float32(-2.0)
        for f in range(p.face_count):
            if p.normal(f).dot(n) > best:
                best = p.normal(f).dot(n)
                face = f
    else:
        for f in range(p.face_count):
            var m = p.normal(f)
            var s = min(m.dot(_vec3(a)), m.dot(_vec3(b))) - p.offset[unsafe_offset=f]
            if s > sep:
                sep = s
                face = f
        sep -= r
        n = p.normal(face)
    out.normal = -_vec3(axes.to_world(PatchF32(n.x, n.y, n.z, 0.0)))
    out.radius_a = r
    # Along a face: the part of the core over it
    var m = p.normal(face)
    var way = _vec3(b) - _vec3(a)
    if way.length_sq() > Float32(0.0) and m.dot(n) > FACE_COSINE and abs(m.dot(way)) < LINE_SLOPE * way.length():
        var t0 = Float32(0.0)
        var t1 = Float32(1.0)
        for i in range(p.corners(face)):
            var va = p.corner(face, i)
            var vb = p.corner(face, (i + 1) % p.corners(face))
            var c = Vec3f(p.x[unsafe_offset=va], p.y[unsafe_offset=va], p.z[unsafe_offset=va])
            var side = (Vec3f(p.x[unsafe_offset=vb], p.y[unsafe_offset=vb], p.z[unsafe_offset=vb]) - c).cross(m).normalized()
            var h0 = side.dot(_vec3(a) - c)
            var h1 = side.dot(_vec3(b) - c)
            if h0 > Float32(0.0) and h1 > Float32(0.0):
                t1 = -1.0
            elif h0 > Float32(0.0):
                t0 = max(t0, h0 / (h0 - h1))
            elif h1 > Float32(0.0):
                t1 = min(t1, h0 / (h0 - h1))
        if t1 > t0:
            for k in range(2):
                var t = t0 if k == 0 else t1
                var s = m.dot(_vec3(a) + way * t) - p.offset[unsafe_offset=face] - r
                if s <= margin:
                    var at = u * (Float32(2.0) * t - Float32(1.0))
                    out.push(at + out.normal * (r + Float32(0.5) * s), s, ID_ROUND | UInt32(k + 1))
            if out.count > 0:
                out.normal = -_vec3(axes.to_world(PatchF32(m.x, m.y, m.z, 0.0)))
                return
    var at = Vec3f(Float32(near.on_a[0]), Float32(near.on_a[1]), Float32(near.on_a[2]))
    if not apart:
        at = -u if m.dot(_vec3(a)) < m.dot(_vec3(b)) else u
    out.push(at + out.normal * (r + Float32(0.5) * sep), sep, ID_ROUND)


def collide_plane_polyhedron(p: Faces, q: Quat, height: Float32, n: Vec3f, margin: Float32, mut out: ContactSet):
    """Polyhedron A, whose center is `height` above a plane, with the half-space under it. `n` points
    out of the solid."""
    var axes = ShapeAxes.of(q)
    var local = _vec3(axes.to_local(PatchF32(n.x, n.y, n.z, 0.0)))
    var cut = _Cut()
    var depth = Array[Float32, CLIP_POINTS](uninitialized=True)
    for i in range(p.vertex_count):
        var v = Vec3f(p.x[unsafe_offset=i], p.y[unsafe_offset=i], p.z[unsafe_offset=i])
        var sep = height + v.dot(local)
        if sep <= margin:
            depth[cut.count] = sep
            cut.push(v, ID_CORNER_A | UInt32(i), 0)
    out.normal = -n
    var chosen = Array[Int, MAX_PATCH_POINTS](fill=0)
    var count = cut.count
    if count <= MAX_PATCH_POINTS:
        for i in range(count):
            chosen[i] = i
    else:
        count = spread_points(cut, depth, count, local, AXIS_BIAS * p.thin, chosen)
    for k in range(count):
        var i = chosen[k]
        var v = cut.p[i]
        out.push(_vec3(axes.to_world(PatchF32(v.x, v.y, v.z, 0.0))) - n * (Float32(0.5) * depth[i]), depth[i], cut.name[i])
