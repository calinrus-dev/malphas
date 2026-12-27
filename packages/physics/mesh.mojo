"""Static triangle meshes: built once into memory of their own, then read by rays and bodies.

The triangles lie in the order of a tree whose nodes hold the boxes of eight children side by side.
Each one knows the triangle over every edge and whether the surface bends away there. Where it does
not, a body that slides along can only meet the faces, never the edge between them.
"""

from std.bit import count_trailing_zeros
from std.math import sqrt
from std.memory import OpaquePointer, Pointer, bitcast, pack_bits
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import TileBool, TileU32
from .distance import Vec3d, _cross, _dot, _wide
from .types import BODY_COORD_LIMIT, PhysicsAllocFn, PhysicsFreeFn, RaycastHit, _vec3_within


@always_inline
def _across_ray(p: Vec3f, d: Vec3f, along: Int) -> Vec3f:
    """`p` sheared so that the ray `d` runs along z, which then is the distance on the ray."""
    if along == 0:
        var t = p.x / d.x
        return Vec3f(p.y - d.y * t, p.z - d.z * t, t)
    if along == 1:
        var t = p.y / d.y
        return Vec3f(p.z - d.z * t, p.x - d.x * t, t)
    var t = p.z / d.z
    return Vec3f(p.x - d.x * t, p.y - d.y * t, t)


@always_inline
def _edge_side(p: Vec3f, q: Vec3f) -> Float64:
    return Float64(p.x) * Float64(q.y) - Float64(p.y) * Float64(q.x)

comptime MESH_OK: Int32 = 0
comptime MESH_NO_MEMORY: Int32 = -1
comptime MESH_INVALID: Int32 = -2  # An index or a corner out of bounds, or no triangle with an area

comptime SLIVER: Float64 = 1e-6         # Height of a triangle over its longest side, below which it is left out
comptime EDGE_COSINE: Float32 = 0.9962  # An edge that bends less than 5 degrees belongs to the faces
comptime FLUSH: Float32 = 1e-4          # Slope beyond an edge that still counts as level
comptime EDGE_BENDS: UInt32 = 1 << 31   # In `over`: a body can touch the edge itself
comptime EDGE_DROPS: UInt32 = 1 << 30   # The surface goes down beyond the edge, however little
comptime EDGE_RISES: UInt32 = 1 << 29   # It goes up
comptime EDGE_PLACE: UInt32 = EDGE_RISES - 1  # Leaves the triangle beyond
comptime NO_TRIANGLE: UInt32 = EDGE_PLACE
comptime OPEN_EDGE: UInt32 = EDGE_BENDS | EDGE_DROPS | NO_TRIANGLE

comptime MESH_LEAF: UInt32 = 1 << 31    # In `child`: a triangle, not a node
comptime MESH_STACK: Int = 80           # Seven children wait for each of ten levels, and eight for the last
comptime BOX_SLACK: Float32 = 1.000001  # A ray along the side of a box is in it, whatever the rounding,
comptime BOX_SIDE: Float32 = 1e-20      # and one in the plane of a side too


@fieldwise_init
struct MeshTriangle(TrivialRegisterPassable):
    """64 bytes. The corners run counterclockwise seen from outside."""
    var a: Vec3f
    var b: Vec3f
    var c: Vec3f
    var normal: Vec3f
    var over: SIMD[DType.uint32, 4]  # Triangle beyond ab, bc and ca, with its marks. Last, its place in the list it came in

    @always_inline
    def corner(self, k: Int) -> Vec3f:
        return self.a if k == 0 else (self.b if k == 1 else self.c)


@fieldwise_init
struct MeshNode(TrivialRegisterPassable):
    """Boxes of up to eight children. Those of the missing ones are inside out, so nothing meets them."""
    var lo: Vec3Tile
    var hi: Vec3Tile
    var child: TileU32

    @always_inline
    def near(self, lo: Vec3f, hi: Vec3f, reach2: Float32) -> TileBool:
        """The children no further from the box from `lo` to `hi` than the root of `reach2`."""
        var none = TileF32(0.0)
        var x = max(max(self.lo.x - hi.x, lo.x - self.hi.x), none)
        var y = max(max(self.lo.y - hi.y, lo.y - self.hi.y), none)
        var z = max(max(self.lo.z - hi.z, lo.z - self.hi.z), none)
        return (x * x + y * y + z * z).le(TileF32(reach2)) & self.lo.x.le(self.hi.x)


@fieldwise_init
struct PhysicsMesh(Movable):
    """The triangles and, after them, the nodes of the tree, the root first."""
    var storage_ptr: Int
    var bytes: UInt64
    var triangle_count: Int
    var node_count: Int

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0)

    @always_inline
    def triangles(self) -> Pointer[MeshTriangle, MutUntrackedOrigin]:
        return Pointer[MeshTriangle, MutUntrackedOrigin](unsafe_from_address=self.storage_ptr)

    @always_inline
    def nodes(self) -> Pointer[MeshNode, MutUntrackedOrigin]:
        return self.triangles().unsafe_offset(self.triangle_count).unsafe_bitcast[MeshNode]()


def _nodes_over(count: Int) -> Int:
    """Of the tree that `_grow` makes over `count` triangles: all children but the last are full."""
    if count < 2:
        return 0
    var room = 1
    while room * TILE_WIDTH < count:
        room *= TILE_WIDTH
    return 1 + count // room * ((room - 1) // (TILE_WIDTH - 1)) + _nodes_over(count % room)


@always_inline
def _along(v: Vec3f, axis: Int) -> Float32:
    return v.x if axis == 0 else (v.y if axis == 1 else v.z)


@always_inline
def _middle(t: MeshTriangle, axis: Int) -> Float32:
    return _along(t.a, axis) + _along(t.b, axis) + _along(t.c, axis)


def _put_first(t: Pointer[MeshTriangle, MutUntrackedOrigin], first: Int, count: Int, front: Int, axis: Int):
    """Moves the `front` lowest triangles along `axis` before the others (Hoare's selection)."""
    var lo = first
    var hi = first + count - 1
    while lo < hi:
        var pivot = _middle(t[unsafe_offset=(lo + hi) // 2], axis)
        var i = lo
        var j = hi
        while i <= j:
            while _middle(t[unsafe_offset=i], axis) < pivot:
                i += 1
            while _middle(t[unsafe_offset=j], axis) > pivot:
                j -= 1
            if i <= j:
                var kept = t[unsafe_offset=i]
                t[unsafe_offset=i] = t[unsafe_offset=j]
                t[unsafe_offset=j] = kept
                i += 1
                j -= 1
        if first + front <= j:
            hi = j
        elif first + front >= i:
            lo = i
        else:
            return


def _widest_axis(t: Pointer[MeshTriangle, MutUntrackedOrigin], first: Int, count: Int) -> Int:
    var best = 0
    var most = Float32(-1.0)
    for axis in range(3):
        var lo = Float32(3e38)
        var hi = Float32(-3e38)
        for i in range(first, first + count):
            lo = min(lo, _middle(t[unsafe_offset=i], axis))
            hi = max(hi, _middle(t[unsafe_offset=i], axis))
        if hi - lo > most:
            most = hi - lo
            best = axis
    return best


def _grow(mesh: PhysicsMesh, first: Int, count: Int, mut used: Int) -> Int:
    """Orders a range of triangles, builds the tree over it and returns its node."""
    var t = mesh.triangles()
    var at = used
    used += 1
    var room = 1
    while room * TILE_WIDTH < count:
        room *= TILE_WIDTH
    var begin = Array[Int, TILE_WIDTH](fill=first)
    var size = Array[Int, TILE_WIDTH](fill=0)
    size[0] = count
    var parts = 1
    var i = 0
    while i < parts:
        if size[i] <= room:
            i += 1
            continue
        var front = (size[i] + room - 1) // room // 2 * room
        _put_first(t, begin[i], size[i], front, _widest_axis(t, begin[i], size[i]))
        begin[parts] = begin[i] + front
        size[parts] = size[i] - front
        size[i] = front
        parts += 1
    var none = TileF32(3e38)
    var node = MeshNode(Vec3Tile(none, none, none), Vec3Tile(-none, -none, -none), TileU32(0))
    for k in range(parts):
        for j in range(begin[k], begin[k] + size[k]):
            for c in range(3):
                var p = t[unsafe_offset=j].corner(c)
                node.lo.x[k] = min(node.lo.x[k], p.x)
                node.lo.y[k] = min(node.lo.y[k], p.y)
                node.lo.z[k] = min(node.lo.z[k], p.z)
                node.hi.x[k] = max(node.hi.x[k], p.x)
                node.hi.y[k] = max(node.hi.y[k], p.y)
                node.hi.z[k] = max(node.hi.z[k], p.z)
        node.child[k] = MESH_LEAF | UInt32(begin[k]) if size[k] == 1 else UInt32(_grow(mesh, begin[k], size[k], used))
    mesh.nodes()[unsafe_offset=at] = node
    return at


@always_inline
def _place_hash(p: Vec3f) -> UInt64:
    var h = UInt64(0)
    for axis in range(3):
        h = (h ^ UInt64(bitcast[DType.uint32](_along(p, axis) + Float32(0.0)))) * UInt64(0x9E3779B97F4A7C15)  # -0 becomes 0
        h ^= h >> 29
    return h


@always_inline
def _same_place(p: Vec3f, q: Vec3f) -> Bool:
    return p.x == q.x and p.y == q.y and p.z == q.z


@always_inline
def _bends(t: MeshTriangle, on_edge: Vec3f, other: MeshTriangle, tip: Vec3f) -> Bool:
    """Whether the surface goes down from `t` to the triangle over its edge, whose third corner is `tip`."""
    return t.normal.dot(other.normal) < EDGE_COSINE and (tip - on_edge).dot(t.normal) <= Float32(0.0)


@always_inline
def _slope(t: MeshTriangle, p: Vec3f, q: Vec3f, tip: Vec3f) -> UInt32:
    """The mark of an edge from `p` to `q` for the way the surface goes beyond it, up to `tip`."""
    var rise = (tip - p).dot(t.normal)
    var level = FLUSH * (q - p).length()
    return EDGE_DROPS if rise < -level else (EDGE_RISES if rise > level else UInt32(0))


def _link_edges(mesh: PhysicsMesh, table: Pointer[UInt32, MutUntrackedOrigin], mask: Int):
    """Finds what lies over every edge: the triangle with an edge between the same two places that runs
    the other way. A third one there, or one that is turned over, has nothing beyond."""
    var t = mesh.triangles()
    for i in range(mask + 1):
        table[unsafe_offset=i] = NO_TRIANGLE
    for i in range(3 * mesh.triangle_count):
        var mine = t[unsafe_offset=i // 3]
        var p = mine.corner(i % 3)
        var q = mine.corner((i + 1) % 3)
        var at = Int((_place_hash(p) + _place_hash(q)) >> 20) & mask
        while table[unsafe_offset=at] != NO_TRIANGLE:
            var j = Int(table[unsafe_offset=at])
            var other = t[unsafe_offset=j // 3]
            if (
                other.over[j % 3] == OPEN_EDGE and _same_place(other.corner(j % 3), q)
                and _same_place(other.corner((j + 1) % 3), p)
            ):
                var tip = other.corner((j + 2) % 3)
                var bends = EDGE_BENDS | EDGE_DROPS if _bends(mine, p, other, tip) else UInt32(0)
                other.over[j % 3] = UInt32(i // 3) | bends | _slope(other, q, p, mine.corner((i + 2) % 3))
                t[unsafe_offset=j // 3] = other
                mine = t[unsafe_offset=i // 3]
                mine.over[i % 3] = UInt32(j // 3) | bends | _slope(mine, p, q, tip)
                t[unsafe_offset=i // 3] = mine
                break
            at = (at + 1) & mask
        if table[unsafe_offset=at] == NO_TRIANGLE:
            table[unsafe_offset=at] = UInt32(i)


@always_inline
def _corners(
    vertices: Pointer[Vec3f, ImmAnyOrigin], indices: Pointer[UInt32, ImmAnyOrigin], i: Int
) -> Tuple[Vec3f, Vec3f, Vec3f]:
    return (
        vertices[unsafe_offset=Int(indices[unsafe_offset=3 * i])], vertices[unsafe_offset=Int(indices[unsafe_offset=3 * i + 1])],
        vertices[unsafe_offset=Int(indices[unsafe_offset=3 * i + 2])],
    )


def _normal_of(a: Vec3f, b: Vec3f, c: Vec3f) -> Vec3d:
    """Unit normal, or zero for a sliver."""
    var ab = _wide(b) - _wide(a)
    var bc = _wide(c) - _wide(b)
    var ca = _wide(a) - _wide(c)
    var n = _cross(ab, bc)
    var area = sqrt(_dot(n, n))
    if area <= SLIVER * max(_dot(ab, ab), max(_dot(bc, bc), _dot(ca, ca))):
        return Vec3d(0.0)
    return n * (1.0 / area)


def physics_mesh_build(
    mut mesh: PhysicsMesh, alloc_fn: PhysicsAllocFn, free_fn: PhysicsFreeFn, vertices: Pointer[Vec3f, ImmAnyOrigin],
    vertex_count: Int, indices: Pointer[UInt32, ImmAnyOrigin], triangle_count: Int,
) -> Int32:
    """Copies a list of triangles, three indices each, into memory from `alloc_fn` and orders them.

    The corners run counterclockwise seen from outside. Triangles without an area are left out. Two
    edges between the same places are the same edge, even if their vertices are not. Meant for loading.
    """
    for i in range(vertex_count):
        if not _vec3_within(vertices[unsafe_offset=i], BODY_COORD_LIMIT):
            return MESH_INVALID
    var count = 0
    for i in range(triangle_count):
        for k in range(3):
            if Int(indices[unsafe_offset=3 * i + k]) >= vertex_count:
                return MESH_INVALID
        var a, b, c = _corners(vertices, indices, i)
        var up = _normal_of(a, b, c)
        count += Int(_dot(up, up) > 0.0)
    if count == 0:
        return MESH_INVALID
    var nodes = max(_nodes_over(count), 1)
    var bytes = UInt64(count * size_of[MeshTriangle]() + nodes * size_of[MeshNode]())
    var slots = 64
    while slots < 6 * count:
        slots *= 2
    var storage = alloc_fn(bytes, 64)
    var table = alloc_fn(UInt64(slots * 4), 64)
    if not storage or not table:
        if storage:
            free_fn(storage.value(), bytes)
        if table:
            free_fn(table.value(), UInt64(slots * 4))
        return MESH_NO_MEMORY
    mesh = PhysicsMesh(Int(storage.value()), bytes, count, nodes)
    var n = 0
    for i in range(triangle_count):
        var a, b, c = _corners(vertices, indices, i)
        var up = _normal_of(a, b, c)
        if _dot(up, up) == 0.0:
            continue
        var over = SIMD[DType.uint32, 4](OPEN_EDGE)
        over[3] = UInt32(i)
        mesh.triangles()[unsafe_offset=n] = MeshTriangle(a, b, c, Vec3f(Float32(up[0]), Float32(up[1]), Float32(up[2])), over)
        n += 1
    var used = 0
    _ = _grow(mesh, 0, count, used)
    _link_edges(mesh, table.value().unsafe_bitcast[UInt32](), slots - 1)
    free_fn(table.value(), UInt64(slots * 4))
    return MESH_OK


def physics_mesh_destroy(mut mesh: PhysicsMesh, free_fn: PhysicsFreeFn):
    if mesh.storage_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mesh.storage_ptr), mesh.bytes)
    mesh = PhysicsMesh.empty()


def is_summit(mesh: PhysicsMesh, place: Int, corner: Int, d: Vec3f, top: Float32, center: Vec3f) -> Bool:
    """Whether no triangle around a corner of the one at `place` reaches higher than `top` over `center` along `d`."""
    for back in range(2):  # Around the corner, and from a border on the other way
        var at = place
        var c = corner
        while True:
            var t = mesh.triangles()[unsafe_offset=at]
            if max(d.dot(t.a - center), max(d.dot(t.b - center), d.dot(t.c - center))) > top:
                return False
            var next = t.over[(c + 2) % 3 if back == 1 else c] & EDGE_PLACE
            if next == NO_TRIANGLE:
                break
            if Int(next) == place:
                return True
            at = Int(next)
            var p = t.corner(c)
            var other = mesh.triangles()[unsafe_offset=at]
            c = 0 if _same_place(other.a, p) else (1 if _same_place(other.b, p) else 2)
    return True


struct NearTriangles:
    """The triangles whose box comes within `reach` of the one from `lo` to `hi`, one after another."""
    var lo: Vec3f
    var hi: Vec3f
    var reach2: Float32
    var stack: Array[UInt32, MESH_STACK]  # Nodes and triangles still to look at
    var waiting: Int

    def __init__(out self, lo: Vec3f, hi: Vec3f, reach: Float32 = 0.0):
        self.lo = lo
        self.hi = hi
        self.reach2 = reach * reach
        self.stack = Array[UInt32, MESH_STACK](uninitialized=True)
        self.stack[0] = 0
        self.waiting = 1

    def next(mut self, mesh: PhysicsMesh) -> Int:
        """The place of another one, or -1 after the last."""
        while self.waiting > 0:
            self.waiting -= 1
            var at = self.stack[self.waiting]
            if (at & MESH_LEAF) != 0:
                return Int(at & ~MESH_LEAF)
            ref node = mesh.nodes()[unsafe_offset=Int(at)]
            # Without a branch for each child, which would often go the wrong way
            var one = node.near(self.lo, self.hi, self.reach2).select(TileU32(1), TileU32(0))
            for k in range(TILE_WIDTH):
                self.stack[self.waiting] = node.child[k]
                self.waiting += Int(one[k])
        return -1


struct TrianglesOnWay:
    """The triangles whose box meets another one that moves along `way` from `origin`, `size` to each side of it."""
    var ahead: Vec3f   # Corners of the moving box at the start
    var behind: Vec3f
    var times: Vec3f   # Inverse of the way
    var stack: Array[UInt32, MESH_STACK]  # Nodes and triangles still to look at
    var waiting: Int

    def __init__(out self, origin: Vec3f, way: Vec3f, size: Vec3f):
        self.ahead = origin + size
        self.behind = origin - size
        var tiny = Float32(1e-30)
        self.times = Vec3f(
            Float32(1.0) / (way.x if abs(way.x) > tiny else tiny), Float32(1.0) / (way.y if abs(way.y) > tiny else tiny),
            Float32(1.0) / (way.z if abs(way.z) > tiny else tiny),
        )
        self.stack = Array[UInt32, MESH_STACK](uninitialized=True)
        self.stack[0] = 0
        self.waiting = 1

    def next(mut self, mesh: PhysicsMesh, until: Float32) -> Int:
        """The place of another one that is met before share `until` of the way, or -1 after the last."""
        var side = TileF32(BOX_SIDE)
        while self.waiting > 0:
            self.waiting -= 1
            var at = self.stack[self.waiting]
            if (at & MESH_LEAF) != 0:
                return Int(at & ~MESH_LEAF)
            ref node = mesh.nodes()[unsafe_offset=Int(at)]
            var x0 = (node.lo.x - self.ahead.x - side) * self.times.x; var x1 = (node.hi.x - self.behind.x + side) * self.times.x
            var y0 = (node.lo.y - self.ahead.y - side) * self.times.y; var y1 = (node.hi.y - self.behind.y + side) * self.times.y
            var z0 = (node.lo.z - self.ahead.z - side) * self.times.z; var z1 = (node.hi.z - self.behind.z + side) * self.times.z
            var enter = max(max(min(x0, x1), min(y0, y1)), max(min(z0, z1), TileF32(0.0)))
            var leave = min(min(max(x0, x1), max(y0, y1)), min(max(z0, z1), TileF32(until))) * TileF32(BOX_SLACK)
            var one = (enter.le(leave) & node.lo.x.le(node.hi.x)).select(TileU32(1), TileU32(0))
            for k in range(TILE_WIDTH):
                self.stack[self.waiting] = node.child[k]
                self.waiting += Int(one[k])
        return -1


def mesh_ray(mesh: PhysicsMesh, origin: Vec3f, dir: Vec3f, max_t: Float32, mut hit: Int) -> Float32:
    """Distance along the unit vector `dir` to the first triangle, whose place goes to `hit`, or `max_t`.
    Both sides of a triangle stop the ray, and rays do not slip through shared edges."""
    var along = 0 if abs(dir.x) > max(abs(dir.y), abs(dir.z)) else (1 if abs(dir.y) > abs(dir.z) else 2)
    # A ray that runs along a side of the boxes has no time to cross it
    var tiny = Float32(1e-30)
    var ix = TileF32(Float32(1.0) / (dir.x if abs(dir.x) > tiny else tiny))
    var iy = TileF32(Float32(1.0) / (dir.y if abs(dir.y) > tiny else tiny))
    var iz = TileF32(Float32(1.0) / (dir.z if abs(dir.z) > tiny else tiny))
    var side = TileF32(BOX_SIDE)
    var stack = Array[UInt32, MESH_STACK](uninitialized=True)
    var since = Array[Float32, MESH_STACK](uninitialized=True)
    stack[0] = 0
    since[0] = 0.0
    var waiting = 1
    var best = max_t
    while waiting > 0:
        waiting -= 1
        if since[waiting] > best:
            continue
        ref node = mesh.nodes()[unsafe_offset=Int(stack[waiting])]
        var x0 = (node.lo.x - origin.x - side) * ix; var x1 = (node.hi.x - origin.x + side) * ix
        var y0 = (node.lo.y - origin.y - side) * iy; var y1 = (node.hi.y - origin.y + side) * iy
        var z0 = (node.lo.z - origin.z - side) * iz; var z1 = (node.hi.z - origin.z + side) * iz
        var enter = max(max(min(x0, x1), min(y0, y1)), max(min(z0, z1), TileF32(0.0)))
        var leave = min(min(max(x0, x1), max(y0, y1)), max(z0, z1)) * TileF32(BOX_SLACK)
        var met = UInt32(pack_bits(enter.le(min(leave, TileF32(best))) & node.lo.x.le(node.hi.x)))
        var base = waiting
        while met != 0:
            var k = Int(count_trailing_zeros(met))
            met &= met - 1
            if enter[k] > best:
                continue
            if (node.child[k] & MESH_LEAF) == 0:
                # The nearest child goes on top
                var i = waiting
                while i > base and since[i - 1] < enter[k]:
                    since[i] = since[i - 1]
                    stack[i] = stack[i - 1]
                    i -= 1
                since[i] = enter[k]
                stack[i] = node.child[k]
                waiting += 1
                continue
            var place = Int(node.child[k] & ~MESH_LEAF)
            var tri = mesh.triangles()[unsafe_offset=place]
            var a = _across_ray(tri.a - origin, dir, along)
            var b = _across_ray(tri.b - origin, dir, along)
            var c = _across_ray(tri.c - origin, dir, along)
            var u = _edge_side(c, b)
            var v = _edge_side(a, c)
            var w = _edge_side(b, a)
            if (min(u, v, w) < 0.0 and max(u, v, w) > 0.0) or u + v + w == 0.0:
                continue
            var t = Float32((u * Float64(a.z) + v * Float64(b.z) + w * Float64(c.z)) / (u + v + w))
            if t > Float32(1e-5) and t < best:
                best = t
                hit = place
    return best


def physics_mesh_raycast(mesh: PhysicsMesh, origin: Vec3f, direction: Vec3f, max_dist: Float32) -> RaycastHit:
    """First triangle on a ray, in the axes of the mesh. `handle` and `entity` give its place in the list
    the mesh was built from."""
    if mesh.triangle_count == 0 or not max_dist > Float32(0.0) or not direction.length_sq() > Float32(1e-12):
        return RaycastHit.miss()
    var d = direction.normalized()
    var place = -1
    var t = mesh_ray(mesh, origin, d, max_dist, place)
    if place < 0:
        return RaycastHit.miss()
    var tri = mesh.triangles()[unsafe_offset=place]
    var n = tri.normal if tri.normal.dot(d) <= Float32(0.0) else -tri.normal
    return RaycastHit(UInt64(tri.over[3]), UInt64(tri.over[3]), origin + d * t, n, t, 1)
