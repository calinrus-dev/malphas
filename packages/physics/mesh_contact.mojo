"""Contacts of the other shapes with a static mesh.

A body meets one triangle at a time, and what that one may do depends on the triangles around it. Where
the surface goes on without bending away only the face pushes, so nothing catches on the edges inside
a floor. The way out of a triangle can then be much longer than the overlap, as for a plank on a table and
the side under its rim. Such a triangle waits, and gives nothing if the others free the body from it. So
does one whose rim lies at the height the body rests at, or a floor of separate tiles would stop it at each.
At the foot of a slope the face pushes a little beyond its edge, because contacts are found once a step.
Contacts with parallel faces join into one patch, the one that a plane would give.

Everything happens in the axes of the mesh, around the center of the body. A triangle is solid behind
its face and is met only by bodies whose center is in front of it.
"""

from std.bit import count_leading_zeros
from std.memory import pack_bits
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import TileU32
from .box_contact import AXIS_BIAS, AXIS_NOISE, CLIP_SLACK, ShapeAxes, _vec3
from .contact import MAX_PATCH_POINTS, ContactSet, PatchF32
from .hull import HULL_FACES, HullEdge
from .hull_bodies import body_hull
from .hull_contact import (
    CLIP_POINTS, ID_CORNER_A, ID_CORNER_B, ID_CROSS, ID_ROUND, LANES, BoxFaces, Faces, _arcs_cross, _at,
    _clip_on_face, _collide_on_edges, _Cut, _edge_gaps, _EdgeTiles, _eight, _Frame, _Placed, faces_of, spread_points,
)
from .mesh import (
    EDGE_BENDS, EDGE_DROPS, EDGE_PLACE, EDGE_RISES, NO_TRIANGLE, MeshTriangle, NearTriangles, PhysicsMesh, is_summit,
)
from .mesh_bodies import body_mesh
from .types import SHAPE_BOX, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_MESH, SHAPE_PLANE
from .world import PhysicsWorld, body_quat, load_vec3

from .mesh_patches import (
    LATE_ROOM, MESH_PATCHES, NOT_FREED, PARALLEL_COSINE, PATCH_ROOM, POINT_KIND, SAME_PLACE2, SHALLOW,
    _LateTriangles, _Patches,
)


@always_inline
def is_level(t: MeshTriangle) -> Bool:
    """Whether the surface goes on level or rises beyond every edge."""
    return ((t.over[0] | t.over[1] | t.over[2]) & EDGE_DROPS) == 0


@always_inline
def _rises(mesh: PhysicsMesh, t: MeshTriangle, k: Int, center: Vec3f) -> Bool:
    """Whether the surface goes up beyond an edge, and `center` is in front of it there too. A body behind a thin wall is
    not, though it can be close to the floor on the other side."""
    if (t.over[k] & EDGE_RISES) == 0:
        return False
    var beyond = mesh.triangles()[unsafe_offset=Int(t.over[k] & EDGE_PLACE)]
    return beyond.normal.dot(beyond.a - center) < Float32(0.0)


struct _Triangle:
    """A triangle seen from the center of the body, as a polyhedron of one face. Its other normals are those
    beyond the edges that a body can touch, and only these edges are listed. `alone` adds its own."""
    var x: Array[Float32, 8]
    var y: Array[Float32, 8]
    var z: Array[Float32, 8]
    var nx: Array[Float32, 8]
    var ny: Array[Float32, 8]
    var nz: Array[Float32, 8]
    var offset: Array[Float32, 8]
    var edges: Array[HullEdge, 9]
    var loop: Array[UInt8, 4]
    var first: Array[UInt16, 2]
    var edge_count: Int
    var place: Int
    var normal: Vec3f
    var middle: Vec3f
    var center: Vec3f            # Of the body
    var bends: Array[Bool, 3]    # Whether a body can touch the edge from corner k to the next one
    var juts: Array[Bool, 3]     # Whether the surface goes down beyond it, however little
    var rises: Array[Bool, 3]    # Whether it goes up (see `_rises`)
    var is_level: Bool
    var beyond: Array[Vec3f, 3]  # Middle of the triangle over an edge that bends, or a point under the border

    def __init__(out self, mesh: PhysicsMesh, place: Int, center: Vec3f):
        var t = mesh.triangles()[unsafe_offset=place]
        self.x = Array[Float32, 8](fill=0.0)
        self.y = Array[Float32, 8](fill=0.0)
        self.z = Array[Float32, 8](fill=0.0)
        self.nx = Array[Float32, 8](fill=0.0)
        self.ny = Array[Float32, 8](fill=0.0)
        self.nz = Array[Float32, 8](fill=0.0)
        self.offset = Array[Float32, 8](fill=0.0)
        self.edges = Array[HullEdge, 9](uninitialized=True)
        self.loop = Array[UInt8, 4](fill=0)
        self.first = Array[UInt16, 2](fill=0)
        self.edge_count = 0
        self.place = place
        self.normal = t.normal
        self.middle = Vec3f(0.0, 0.0, 0.0)
        self.center = center
        self.bends = Array[Bool, 3](fill=False)
        self.juts = Array[Bool, 3](fill=False)
        self.rises = Array[Bool, 3](fill=False)
        self.is_level = is_level(t)
        self.beyond = Array[Vec3f, 3](fill=Vec3f(0.0, 0.0, 0.0))
        # The last corner fills the lanes left over
        var a = t.a - center; var b = t.b - center; var c = t.c - center
        self.x.unsafe_ptr().unsafe_store[width=TILE_WIDTH](0, TileF32(a.x, b.x, c.x, c.x, c.x, c.x, c.x, c.x))
        self.y.unsafe_ptr().unsafe_store[width=TILE_WIDTH](0, TileF32(a.y, b.y, c.y, c.y, c.y, c.y, c.y, c.y))
        self.z.unsafe_ptr().unsafe_store[width=TILE_WIDTH](0, TileF32(a.z, b.z, c.z, c.z, c.z, c.z, c.z, c.z))
        self.middle = (self.corner(0) + self.corner(1) + self.corner(2)) * Float32(1.0 / 3.0)
        self.first[1] = 3
        self.set_plane(0, t.normal)
        for k in range(3):
            self.loop[k] = UInt8(k)
            self.bends[k] = (t.over[k] & EDGE_BENDS) != 0
            self.juts[k] = (t.over[k] & EDGE_DROPS) != 0
            self.rises[k] = _rises(mesh, t, k, center)
            if not self.bends[k]:
                continue
            var way = self.corner((k + 1) % 3) - self.corner(k)
            var over = t.over[k] & EDGE_PLACE
            if over == NO_TRIANGLE:
                self.beyond[k] = self.corner(k) - t.normal * way.length()
                self.set_plane(1 + k, way.cross(t.normal).normalized())
            else:
                var other = mesh.triangles()[unsafe_offset=Int(over)]
                self.beyond[k] = ((other.a - center) + (other.b - center) + (other.c - center)) * Float32(1.0 / 3.0)
                self.set_plane(1 + k, other.normal)
            self.edges[self.edge_count] = HullEdge(UInt8(k), UInt8((k + 1) % 3), 0, UInt8(1 + k))
            self.edge_count += 1

    @always_inline
    def corner(self, k: Int) -> Vec3f:
        return Vec3f(self.x[k], self.y[k], self.z[k])

    @always_inline
    def set_plane(mut self, i: Int, n: Vec3f):
        self.nx[i] = n.x
        self.ny[i] = n.y
        self.nz[i] = n.z
        self.offset[i] = n.dot(self.corner(0))

    def faces(self, thin: Float32) -> Faces:
        """`thin` measures how far outside its sides a point still counts."""
        return Faces(
            _at(self.x), _at(self.y), _at(self.z), _at(self.nx), _at(self.ny), _at(self.nz), _at(self.offset),
            _at(self.edges), _at(self.loop), _at(self.first), 3, 1, self.edge_count, 0.0, thin,
        )

    def alone(mut self, thin: Float32) -> Faces:
        """The triangle without the rest of the mesh: a plate, whose edges look over the side to the back."""
        self.set_plane(7, -self.normal)
        for k in range(3):
            var next = (k + 1) % 3
            self.set_plane(4 + k, (self.corner(next) - self.corner(k)).cross(self.normal).normalized())
            self.edges[3 + 2 * k] = HullEdge(UInt8(k), UInt8(next), 0, UInt8(4 + k))
            self.edges[4 + 2 * k] = HullEdge(UInt8(k), UInt8(next), UInt8(4 + k), 7)
        var plate = self.faces(thin)
        plate.edges = plate.edges.unsafe_offset(3)
        plate.edge_count = 6
        return plate

    @always_inline
    def name(self, id: UInt32) -> UInt32:
        """The name of a point for the whole mesh. A corner of the body is the same one on any triangle."""
        if id & POINT_KIND == ID_CORNER_A:
            return id
        return ID_CROSS | ((id * 0x9E3779B1 + UInt32(self.place) * 0x85EBCA77) >> 8)

    @always_inline
    def carries(self, id: UInt32) -> Bool:
        """Whether a point that lies on the rim of the triangle can hold a body. Where the surface goes on
        level or rises, the triangle beyond has all that lies past it."""
        if id & POINT_KIND == ID_CORNER_A:
            return True
        if id & POINT_KIND == ID_CORNER_B:
            var k = Int(id & 0xFF)
            return self.juts[k] or self.juts[(k + 2) % 3]
        var ends = id & 0xFFF  # The corners of the edge, as `_edge_name` has them: 0 1, 1 2 or 0 2
        return self.juts[0 if ends == 1 else (1 if ends == 66 else 2)]

    def lets_push(self, mesh: PhysicsMesh, d: Vec3f, slack: Float32) -> Bool:
        """Whether the part of the triangle that reaches furthest along `d`, away from the mesh, is an edge or
        a corner that sticks out that way."""
        var height = Array[Float32, 3](fill=0.0)
        for k in range(3):
            height[k] = d.dot(self.corner(k))
        var top = max(height[0], max(height[1], height[2])) - slack
        var count = 0
        var up = 0
        var down = 0
        for k in range(3):
            if height[k] >= top:
                count += 1
                up = k
            else:
                down = k
        if count == 3:
            return False  # The whole face
        if count == 1:
            return is_summit(mesh, self.place, up, d, top + Float32(2.0) * slack, self.center)
        var k = (down + 1) % 3
        return self.bends[k] and d.dot(self.beyond[k]) <= top + Float32(2.0) * slack


def _best_triangle_edges[plate: Bool = False](
    a: Faces, middle: Vec3f, b: _EdgeTiles, noise: Float32, margin: Float32
) -> Tuple[Int, Int, Float32]:
    """The pair of edges of a triangle and a solid that separates most, or the first one found beyond the margin.
    With three edges a list of the tiles that count, as hulls use, costs more than it saves."""
    var best_a = 0
    var best_b = 0
    var most = Float32(-3e38)
    for i in range(a.edge_count):
        var edge = a.edges[unsafe_offset=i]
        var pa = a.vertex(Int(edge.a))
        var ea = a.vertex(Int(edge.b)) - pa
        var arm = pa - middle
        comptime if plate:
            arm = arm - ea * (arm.dot(ea) / ea.dot(ea))
        var along = _eight(ea)
        var left = _eight(a.normal(Int(edge.left)))
        var right = _eight(a.normal(Int(edge.right)))
        for t in range(b.count):
            var arcs = _arcs_cross(b, t, along, left, right)
            if not arcs.reduce_or():
                continue
            var sep = _edge_gaps[plate](b, t, pa, along, arm, arcs)
            var top = sep.reduce_max()
            if top > most:
                most = top
                best_a = i
                best_b = t * TILE_WIDTH + TILE_WIDTH - 1 - Int(count_leading_zeros(pack_bits(sep.eq(TileF32(top)))))
                if most - noise > margin:
                    return best_a, best_b, most - noise
    return best_a, best_b, most - noise


struct _Solid:
    """A box or hull in its own axes and in those of the mesh."""
    var faces: Faces
    var half: PatchF32
    var to_mesh: _Frame
    var to_body: _Frame
    var placed: _Placed
    var edges: _EdgeTiles
    var noise: Float32
    var tie: Float32
    var shallow: Float32

    def __init__(out self, faces: Faces, half: Vec3f, body: ShapeAxes, mesh: ShapeAxes, center: Vec3f):
        var zero = Vec3f(0.0, 0.0, 0.0)
        self.faces = faces
        self.half = PatchF32(half.x, half.y, half.z, 0.0)
        self.to_mesh = _Frame(mesh.to_local(body.x), mesh.to_local(body.y), mesh.to_local(body.z), zero)
        self.to_body = _Frame(body.to_local(mesh.x), body.to_local(mesh.y), body.to_local(mesh.z), zero)
        self.placed = _Placed(faces, self.to_mesh)
        self.edges = _EdgeTiles(faces, self.to_mesh, self.placed)
        self.noise = AXIS_NOISE * (Float32(2.0) * faces.size + Float32(0.1) * center.length())
        self.tie = AXIS_BIAS * faces.thin + Float32(2.0) * self.noise
        self.shallow = SHALLOW * faces.thin

    @always_inline
    def stands_at(self, sep: Float32) -> Bool:
        """Whether the solid can rest on a face `sep` below it."""
        return sep <= Float32(0.0) and sep >= -self.shallow

    def is_beside(self, t: MeshTriangle, center: Vec3f, margin: Float32) -> Bool:
        """Whether a side of the box around the solid keeps a triangle beyond the margin."""
        ref to = self.to_body
        var a = t.a - center
        var b = t.b - center
        var c = t.c - center
        var p = to.x * a.x + to.y * a.y + to.z * a.z
        var q = to.x * b.x + to.y * b.y + to.z * b.z
        var r = to.x * c.x + to.y * c.y + to.z * c.z
        return max(min(p, min(q, r)) - self.half, -self.half - max(p, max(q, r))).reduce_max() > margin

    def face_gaps(self, t: _Placed, mut gaps: Array[Float32, HULL_FACES + 4]) -> Tuple[Int, Float32]:
        """Height of a triangle in the axes of the solid over each of its faces. Returns the face that separates most,
        and by how much."""
        ref f = self.faces
        var most = TileF32(-3e38)
        var at = TileU32(0)
        for i in range(0, f.face_count, TILE_WIDTH):
            var n = Vec3Tile(
                f.nx.unsafe_load[width=TILE_WIDTH](i), f.ny.unsafe_load[width=TILE_WIDTH](i), f.nz.unsafe_load[width=TILE_WIDTH](i)
            )
            var low = TileF32(3e38)
            for k in range(3):
                low = min(low, n.x * t.x[k] + n.y * t.y[k] + n.z * t.z[k])
            low -= f.offset.unsafe_load[width=TILE_WIDTH](i)
            gaps.unsafe_ptr().unsafe_store[width=TILE_WIDTH](i, low)
            at = low.gt(most).select(TileU32(UInt32(i)) + LANES, at)
            most = max(most, low)
        var top = most.reduce_max()
        return Int(most.eq(TileF32(top)).select(at, TileU32(0xFFFFFFFF)).reduce_min()), top

    def gap(self, mut t: _Triangle, beside: Float32, margin: Float32) -> Float32:
        """Distance to a triangle with nothing around it, or minus the shortest way out. `beside` is the most that a
        face of the solid separates them. Stops beyond the margin."""
        var plate = t.alone(self.faces.thin)
        return max(
            self.placed.lowest(t.normal) - t.offset[0],
            max(beside, _best_triangle_edges[True](plate, t.middle, self.edges, self.noise, margin)[2]),
        )

    @always_inline
    def corner_tile(self, i: Int) -> Vec3Tile:
        return Vec3Tile(
            self.placed.x.unsafe_ptr().unsafe_load[width=TILE_WIDTH](i),
            self.placed.y.unsafe_ptr().unsafe_load[width=TILE_WIDTH](i),
            self.placed.z.unsafe_ptr().unsafe_load[width=TILE_WIDTH](i),
        )

    @always_inline
    def heights(self, i: Int, n: Vec3f, base: Float32) -> TileF32:
        """Of eight corners over the plane with normal `n` that lies at `base`."""
        return self.corner_tile(i).dot(_eight(n)) - TileF32(base)

    def hangs_over(self, t: MeshTriangle, center: Vec3f, margin: Float32) -> Bool:
        """Whether a corner of the solid is over the plane of a triangle, up to the margin."""
        var base = t.normal.dot(t.a - center)
        for i in range(0, self.placed.count, TILE_WIDTH):
            var height = self.heights(i, t.normal, base)
            if (height.gt(TileF32(0.0)) & height.le(TileF32(margin))).reduce_or():
                return True
        return False

    def corners_over(
        self, mesh: PhysicsMesh, t: MeshTriangle, center: Vec3f, margin: Float32, mut cut: _Cut,
        mut depth: Array[Float32, CLIP_POINTS],
    ) -> Int:
        """The corners of the solid over a triangle, or under it, up to the margin. Where the surface rises beyond an
        edge, also those in front of the triangle that can be over it before the step ends."""
        var n = t.normal
        var base = n.dot(t.a - center)
        var slack = TileF32(CLIP_SLACK * self.faces.thin)
        for i in range(0, self.placed.count, TILE_WIDTH):
            var p = self.corner_tile(i)
            var height = self.heights(i, n, base)
            var over = height.le(TileF32(margin))
            var ahead = height.gt(TileF32(0.0)).select(TileF32(margin), slack)
            comptime for k in range(3):
                var way = t.corner((k + 1) % 3) - t.corner(k)
                var outward = way.cross(n)
                var side = p.dot(_eight(outward))
                var limit = TileF32(outward.dot(t.corner(k) - center))
                var inside = side.le(limit + slack * TileF32(way.length()))
                var coming = side.le(limit + ahead * TileF32(way.length()))
                if (over & (inside ^ coming)).reduce_or() and _rises(mesh, t, k, center):
                    inside = coming
                over = over & inside
                if not over.reduce_or():
                    break
            if not over.reduce_or():
                continue
            for k in range(min(TILE_WIDTH, self.placed.count - i)):
                if over[k]:
                    depth[cut.count] = height[k]
                    cut.push(self.placed.vertex(i + k), ID_CORNER_A | UInt32(i + k), 0)
        return cut.count

    def rests_on(self, mesh: PhysicsMesh, t: MeshTriangle, center: Vec3f, margin: Float32, mut out: _Patches) -> Bool:
        """Adds the corners of the solid over a triangle. Whether nothing else of the solid can rest on it: the surface
        around it is level or rises, and no corner is so deep that there may be a shorter way out. Where it goes down
        somewhere, `meet` adds those that touch."""
        var level = is_level(t)
        if not level and (
            ((t.over[0] | t.over[1] | t.over[2]) & EDGE_RISES) == 0 or not self.hangs_over(t, center, margin)
        ):
            return False
        var cut = _Cut()
        var depth = Array[Float32, CLIP_POINTS](uninitialized=True)
        var kept = self.corners_over(mesh, t, center, margin, cut, depth)
        for k in range(kept):
            if depth[k] < -self.shallow:
                return False
        for k in range(kept):
            if level or depth[k] > Float32(0.0):
                out.add(-t.normal, cut.p[k] - t.normal * (Float32(0.5) * depth[k]), depth[k], cut.name[k])
        return level

    def is_sure(
        self, ref_: Faces, f: Int, cut: _Cut, depth: Array[Float32, CLIP_POINTS], kept: Int, sep: Float32
    ) -> Bool:
        """Whether face `f` is the way out of what was cut on it: the overlap is shallow, or all of it, and no
        side of the face is nearer."""
        var low = Float32(3e38)
        for k in range(kept):
            low = min(low, depth[k])
        if low >= -self.shallow:
            return True
        if low > sep + self.tie:
            return False
        var corners = ref_.corners(f)
        for s in range(corners):
            var a = ref_.vertex(ref_.corner(f, s))
            var inward = ref_.normal(f).cross(ref_.vertex(ref_.corner(f, (s + 1) % corners)) - a)
            var wide = Float32(0.0)
            for k in range(kept):
                wide = max(wide, inward.dot(cut.p[k] - a))
            if wide < -sep * inward.length():
                return False
        return True

    def meet(
        self, mesh: PhysicsMesh, mut t: _Triangle, sep: Float32, margin: Float32, last: Bool, mut out: _Patches,
        mut late: _LateTriangles,
    ):
        """Adds the points where the solid touches a triangle or is about to. `sep` is its height over the face.
        Unless it comes `last`, a triangle that the solid can leave by a shorter way goes to `late` instead, and so
        does one that would push it aside at the height it stands at."""
        var tri = t.faces(self.faces.thin)
        var seen = _Placed(tri, self.to_body)
        var gaps = Array[Float32, HULL_FACES + 4](uninitialized=True)
        var f, best = self.face_gaps(seen, gaps)
        if best > margin:
            return
        var i = 0
        var j = 0
        var sep_edges = Float32(-3e38)
        var inside = t.middle - t.normal * (Float32(1e-3) * (t.corner(1) - t.corner(0)).length())
        if t.edge_count > 0:
            i, j, sep_edges = _best_triangle_edges(tri, inside, self.edges, self.noise, margin)
            if sep_edges > margin:
                return
        # The face of the triangle comes first. Another way out needs a part of the mesh that sticks out that way.
        var apart = sep
        var on_solid = False
        if best > sep + self.tie:
            on_solid = t.lets_push(mesh, -self.to_mesh.turn(self.faces.normal(f)), self.tie)
            if on_solid:
                apart = best
            for g in range(0 if on_solid else self.faces.face_count):
                var s = gaps[g]
                if g != f and s > max(apart, sep + self.tie) and t.lets_push(mesh, -self.to_mesh.turn(self.faces.normal(g)), self.tie):
                    apart = s
                    f = g
                    on_solid = True
        if not last and self.stands_at(sep) and (on_solid or sep_edges > apart + self.tie):
            late.add(t.place, NOT_FREED, sep)
            return
        var n: Vec3f  # From the solid to the triangle
        var sure: Bool
        var kept = 0
        var cut = _Cut()
        var depth = Array[Float32, CLIP_POINTS](uninitialized=True)
        if sep_edges > apart + self.tie:
            var points = Array[Vec3f, MAX_PATCH_POINTS](fill=Vec3f(0.0, 0.0, 0.0))
            var one = ContactSet.empty()
            var away, between = _collide_on_edges(tri, inside, self.faces, self.placed, i, j, points, one)
            n = -away
            sure = between and one.sep[0] >= -self.shallow
            cut.push(points[0], one.id[0], 0)
            depth[0] = one.sep[0]
            kept = 1
        elif on_solid:
            n = self.to_mesh.turn(self.faces.normal(f))
            kept = _clip_on_face(
                self.faces, tri, self.to_body, seen, f, max(apart, Float32(1e-30)), margin, self.tie, True, cut, depth
            )
            sure = self.is_sure(self.faces, f, cut, depth, kept, apart)
            for k in range(kept):
                cut.p[k] = self.to_mesh.turn(cut.p[k]) - n * (Float32(0.5) * depth[k])
        else:
            n = -t.normal
            # As if there were a gap, so that a solid beside the triangle gives nothing
            var all = self.corners_over(
                mesh, mesh.triangles()[unsafe_offset=t.place], t.center, margin, cut, depth
            ) if t.is_level else _clip_on_face(
                tri, self.faces, self.to_mesh, self.placed, 0, max(sep, Float32(1e-30)), margin, self.tie, False, cut, depth
            )
            sure = self.is_sure(tri, 0, cut, depth, all, sep)
            for k in range(all):
                if t.carries(cut.name[k]):
                    cut.p[kept] = cut.p[k] + n * (Float32(0.5) * depth[k])
                    cut.name[kept] = cut.name[k]
                    depth[kept] = depth[k]
                    kept += 1
        if kept == 0:
            return
        if not (sure or last):
            var low = Float32(3e38)
            for k in range(kept):
                low = min(low, depth[k])
            var gap = self.gap(t, best, margin)
            if gap > margin:
                return
            if gap > low + self.tie and gap > low * (Float32(0.9) if low < Float32(0.0) else Float32(1.1)):
                late.add(t.place, gap, low)
                return
        for k in range(kept):
            out.add(n, cut.p[k], depth[k], t.name(cut.name[k]))


def _passes_by(t: MeshTriangle, center: Vec3f, u: Vec3f, low: Float32, reach: Float32) -> Bool:
    """Whether a core from `-u` to `u` around `center`, no lower than `low` over the face, stays further than
    `reach` from a triangle, beyond one of its sides."""
    var h = max(low, Float32(0.0))
    for k in range(3):
        var way = t.corner((k + 1) % 3) - t.corner(k)
        var outward = way.cross(t.normal)
        var beyond = outward.dot(center - t.corner(k)) - abs(outward.dot(u))
        if beyond > Float32(0.0) and beyond * beyond > (reach * reach - h * h) * way.dot(way):
            return True
    return False


def _roll(t: _Triangle, u: Vec3f, r: Float32, margin: Float32, mut out: _Patches):
    """Adds the points where a ball or capsule touches the face of a triangle, its core running from `-u` to `u`."""
    var n = t.normal
    var h0 = -n.dot(u) - t.offset[0]
    var h1 = n.dot(u) - t.offset[0]
    # Over the face: the part of the core between its sides
    var way = u * Float32(2.0)
    var length = way.length()
    var from_ = Float32(0.0)
    var to = Float32(1.0)
    var from_carries = True  # An end of the core does, and one at a side beyond which the surface goes down
    var to_carries = True
    for k in range(3):
        var c = t.corner(k)
        var side = (t.corner((k + 1) % 3) - c).cross(n).normalized()
        # Beside an edge that hardly bends the face goes on, or a ball would fall between two of them. Where the
        # surface rises, an end in front of the triangle can be over it before the step ends.
        var room = Float32(0.0) if t.bends[k] else (Float32(0.1) if t.juts[k] else Float32(1e-3))
        var s0 = side.dot(-u - c) - (margin if t.rises[k] and h0 > r else room * max(h0, Float32(0.0)))
        var s1 = side.dot(u - c) - (margin if t.rises[k] and h1 > r else room * max(h1, Float32(0.0)))
        if s0 > Float32(0.0) and s1 > Float32(0.0):
            to = -1.0
        elif s0 > Float32(0.0) and s0 / (s0 - s1) > from_:
            from_ = s0 / (s0 - s1)
            from_carries = t.juts[k]
        elif s1 > Float32(0.0) and s0 / (s0 - s1) < to:
            to = s0 / (s0 - s1)
            to_carries = t.juts[k]
    if to >= from_:
        for k in range(2 if length > Float32(0.0) else 1):
            var at = from_ if k == 0 else to
            var h = h0 + (h1 - h0) * at
            if (from_carries if k == 0 else to_carries) and h - r <= margin:
                var id = ID_ROUND | (UInt32(k + 1) if length > Float32(0.0) else UInt32(0))
                out.add(-n, way * at - u - n * (Float32(0.5) * (h + r)), h - r, id)


def _roll_on_edges(mesh: PhysicsMesh, t: _Triangle, u: Vec3f, r: Float32, margin: Float32, mut out: _Patches):
    for k in range(3):
        if t.bends[k]:
            _roll_on_edge(mesh, t, k, u, r, margin, out)


def _roll_on_edge(mesh: PhysicsMesh, t: _Triangle, k: Int, u: Vec3f, r: Float32, margin: Float32, mut out: _Patches):
    """Adds the point of a core nearest to an edge that sticks out, if it lies beyond both faces."""
    var c = t.corner(k)
    var e = t.corner((k + 1) % 3) - c
    var way = u * Float32(2.0)
    var from_ = -u - c
    var ee = e.dot(e); var ww = way.dot(way); var ew = e.dot(way)
    var fe = from_.dot(e); var fw = from_.dot(way)
    # Shares of the core and of the edge
    var s = Float32(0.0)
    var det = ee * ww - ew * ew
    if det > Float32(1e-6) * ee * ww:
        s = min(max((ew * fe - ee * fw) / det, Float32(0.0)), Float32(1.0))
    elif ww > Float32(0.0):  # Side by side: the middle of the part they have in common
        var a = min(max(-fw / ww, Float32(0.0)), Float32(1.0))
        var b = min(max((ew - fw) / ww, Float32(0.0)), Float32(1.0))
        s = Float32(0.5) * (a + b)
    var on = (fe + s * ew) / ee
    var at_corner = on <= Float32(0.0) or on >= Float32(1.0)
    if at_corner:
        on = Float32(0.0) if on <= Float32(0.0) else Float32(1.0)
        if ww > Float32(0.0):
            s = min(max((on * ew - fw) / ww, Float32(0.0)), Float32(1.0))
    var core = way * s - u
    var apart = core - (c + e * on)
    var far = apart.length()
    if far <= Float32(1e-6) * r or far - r > margin:
        return
    var d = apart * (Float32(1.0) / far)
    if d.dot(t.normal) < Float32(0.0):
        return  # The triangle beyond has it, or it passes under a border
    if at_corner:
        if not t.lets_push(mesh, d, Float32(1e-3) * r):
            return
    elif e.cross(t.normal).dot(d) <= Float32(0.0) or d.dot(t.beyond[k] - c) > Float32(0.0):
        return
    out.add(-d, core - d * (Float32(0.5) * (far + r)), far - r, ID_ROUND)


def collide_mesh(
    world: PhysicsWorld, a: Int, b: Int, d: Vec3f, margin: Float32, mut sets: Array[ContactSet, MESH_PATCHES]
) -> Int:
    """Contacts of body `a` with mesh `b` at `d` from it, the deepest first. Returns their number."""
    var kind = world.u32_col(world.off_shape)[unsafe_offset=a]
    if kind == SHAPE_MESH or kind == SHAPE_PLANE:
        return 0
    ref mesh = body_mesh(world, b)[]
    var half = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, a)
    var body = ShapeAxes.of(body_quat(world, a))
    var axes = ShapeAxes.of(body_quat(world, b))
    var center = -_vec3(axes.to_local(PatchF32(d.x, d.y, d.z, 0.0)))
    var turned = _Frame(axes.to_local(body.x), axes.to_local(body.y), axes.to_local(body.z), Vec3f(0.0, 0.0, 0.0))
    var is_solid = kind == SHAPE_BOX or kind == SHAPE_HULL
    var r = Float32(0.0) if is_solid else half.x
    var core = half if is_solid else Vec3f(0.0, half.y if kind == SHAPE_CAPSULE else Float32(0.0), 0.0)
    var span = _vec3(abs(turned.x)) * core.x + _vec3(abs(turned.y)) * core.y + _vec3(abs(turned.z)) * core.z
    var found = _Patches()
    var late = _LateTriangles()
    var near = NearTriangles(center - span, center + span, r + margin)
    if is_solid:
        var box = BoxFaces(half)
        var solid = _Solid(box.faces() if kind == SHAPE_BOX else faces_of(body_hull(world, a)[]), half, body, axes, center)
        while True:
            var place = near.next(mesh)
            if place < 0:
                break
            var t = mesh.triangles()[unsafe_offset=place]
            var up = t.normal.dot(t.a - center)
            if up > Float32(0.0):
                continue
            var sep = solid.placed.lowest(t.normal) - up
            if sep > margin or solid.rests_on(mesh, t, center, margin, found) or solid.is_beside(t, center, margin):
                continue
            var seen = _Triangle(mesh, place, center)
            solid.meet(mesh, seen, sep, margin, False, found, late)
        for k in range(late.count):
            var t = mesh.triangles()[unsafe_offset=late.place[k]]
            var sep = solid.placed.lowest(t.normal) - t.normal.dot(t.a - center)
            if found.pushes_along(t.normal):
                if solid.stands_at(sep):
                    continue
            else:
                var moved = _Triangle(mesh, late.place[k], center + found.way_out())
                var gaps = Array[Float32, HULL_FACES + 4](uninitialized=True)
                var beside = solid.face_gaps(_Placed(moved.faces(solid.faces.thin), solid.to_body), gaps)[1]
                if solid.gap(moved, beside, margin) >= Float32(0.5) * late.gap[k]:
                    continue
            var seen = _Triangle(mesh, late.place[k], center)
            solid.meet(mesh, seen, sep, margin, True, found, late)
        _ = box.half
    else:
        var u = turned.turn(core)
        while True:
            var place = near.next(mesh)
            if place < 0:
                break
            var t = mesh.triangles()[unsafe_offset=place]
            var up = t.normal.dot(t.a - center)
            var low = -abs(t.normal.dot(u)) - up
            if up > Float32(0.0) or low - r > margin or _passes_by(t, center, u, low, r + margin):
                continue
            var seen = _Triangle(mesh, place, center)
            _roll(seen, u, r, margin, found)
            if seen.edge_count > 0 and low <= r and low >= r * (Float32(1.0) - SHALLOW):
                late.add(place, NOT_FREED, low)
            else:
                _roll_on_edges(mesh, seen, u, r, margin, found)
        for k in range(late.count):
            if not found.pushes_along(mesh.triangles()[unsafe_offset=late.place[k]].normal):
                _roll_on_edges(mesh, _Triangle(mesh, late.place[k], center), u, r, margin, found)
    # The deepest patch first
    var order = Array[Int, MESH_PATCHES](fill=0)
    for g in range(found.used):
        var k = g
        while k > 0 and found.deepest[order[k - 1]] > found.deepest[g]:
            order[k] = order[k - 1]
            k -= 1
        order[k] = g
    var tie = AXIS_BIAS * world.f32_col(world.off_inner)[unsafe_offset=a]
    for k in range(found.used):
        var g = order[k]
        found.keep_best(g, tie)
        var n = found.normal[g]
        var out = ContactSet.empty()
        out.normal = _vec3(axes.to_world(PatchF32(n.x, n.y, n.z, 0.0)))
        out.radius_a = r
        for i in range(g * PATCH_ROOM, g * PATCH_ROOM + found.count[g]):
            var p = found.p[i]
            out.push(_vec3(axes.to_world(PatchF32(p.x, p.y, p.z, 0.0))), found.sep[i], found.id[i])
        sets[k] = out
    return found.used


def collide_mesh_bodies(world: PhysicsWorld, a: Int, b: Int, d: Vec3f, margin: Float32, mut out: ContactSet) -> Bool:
    """The deepest contact of two bodies of which one is a mesh, `b` being at `d` from `a`."""
    out = ContactSet.empty()
    var sets = Array[ContactSet, MESH_PATCHES](fill=out)
    var swapped = world.u32_col(world.off_shape)[unsafe_offset=a] == SHAPE_MESH
    if collide_mesh(world, b if swapped else a, a if swapped else b, -d if swapped else d, margin, sets) == 0:
        return False
    out = sets[0]
    if swapped:
        out.flip(d)
    return True


struct MeshContacts:
    """The contacts of the last pair with a mesh. Its entries in the list of pairs follow each other, one for
    each patch, and all need the same search."""
    var key: UInt64
    var count: Int
    var sets: Array[ContactSet, MESH_PATCHES]

    def __init__(out self):
        self.key = 0xFFFFFFFFFFFFFFFF
        self.count = 0
        self.sets = Array[ContactSet, MESH_PATCHES](fill=ContactSet.empty())

    @always_inline
    def has_several(self, key: UInt64) -> Bool:
        return self.key == key and self.count > 1

    def find(mut self, world: PhysicsWorld, i: Int, margin: Float32, mut out: ContactSet) -> Bool:
        """The contact that entry `i` of `arrays.pairs` stands for."""
        var keys = world.u64_col(world.arrays.pairs)
        var key = keys[unsafe_offset=i]
        if key != self.key:
            var a = Int(key >> 32)
            var b = Int(key & 0xFFFFFFFF)
            var d = load_vec3(world, world.off_px, world.off_py, world.off_pz, b) - load_vec3(
                world, world.off_px, world.off_py, world.off_pz, a
            )
            self.key = key
            self.count = collide_mesh(world, a, b, d, margin, self.sets)
        var copy = 0
        while i > copy and keys[unsafe_offset=i - copy - 1] == key:
            copy += 1
        if copy >= self.count:
            return False
        out = self.sets[copy]
        return True


def repeat_mesh_pairs(world: PhysicsWorld, count: Int) -> Int:
    """Gives each pair with a mesh one entry in `arrays.pairs` for every patch it can have, next to each other.
    Without room for all they keep one, for the deepest. Returns the new number of entries."""
    var keys = world.u64_col(world.arrays.pairs)
    var shape = world.u32_col(world.off_shape)
    var end = count
    for i in range(count):
        if shape[unsafe_offset=Int(keys[unsafe_offset=i] & 0xFFFFFFFF)] == SHAPE_MESH:
            end += MESH_PATCHES - 1
    if end == count or end > world.arrays.pair_cap:
        return count
    var at = end
    for i in range(count - 1, -1, -1):
        var key = keys[unsafe_offset=i]
        for _ in range(MESH_PATCHES if shape[unsafe_offset=Int(key & 0xFFFFFFFF)] == SHAPE_MESH else 1):
            at -= 1
            keys[unsafe_offset=at] = key
    return end
