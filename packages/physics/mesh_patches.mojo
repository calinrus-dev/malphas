"""Patch accumulator and deferred-triangle queue shared by static mesh contact generation."""

from math.vec import Vec3f
from .contact import MAX_PATCH_POINTS
from .hull_contact import CLIP_POINTS, _Cut, spread_points

comptime MESH_PATCHES: Int = 4              # Of a body with one mesh, each with a normal of its own
comptime PARALLEL_COSINE: Float32 = 0.9986  # Faces within 3 degrees share a patch
comptime SAME_PLACE2: Float32 = 1e-6        # Points closer than 1 mm are one
comptime PATCH_ROOM: Int = 32               # Points gathered for a patch before the best four are chosen
comptime SHALLOW: Float32 = 1e-2            # Overlap that can do no harm, as a share of half the solid's thickness
comptime LATE_ROOM: Int = 32                # Triangles of a body that can wait for the others
comptime NOT_FREED: Float32 = 3e38          # Whatever the others push
comptime POINT_KIND: UInt32 = 7 << 24       # Bits of a name that tell what a point is


struct _Patches:
    """Contact points by normal, in the axes of the mesh. Once there is no room for another normal, the
    patch with the least overlap gives way."""
    var normal: Array[Vec3f, MESH_PATCHES]    # From the body to the mesh, of the deepest point
    var deepest: Array[Float32, MESH_PATCHES]
    var count: Array[Int, MESH_PATCHES]
    var p: Array[Vec3f, MESH_PATCHES * PATCH_ROOM]  # Halfway between both surfaces
    var sep: Array[Float32, MESH_PATCHES * PATCH_ROOM]
    var id: Array[UInt32, MESH_PATCHES * PATCH_ROOM]
    var used: Int

    def __init__(out self):
        self.normal = Array[Vec3f, MESH_PATCHES](fill=Vec3f(0.0, 0.0, 0.0))
        self.deepest = Array[Float32, MESH_PATCHES](fill=0.0)
        self.count = Array[Int, MESH_PATCHES](fill=0)
        self.p = Array[Vec3f, MESH_PATCHES * PATCH_ROOM](uninitialized=True)
        self.sep = Array[Float32, MESH_PATCHES * PATCH_ROOM](uninitialized=True)
        self.id = Array[UInt32, MESH_PATCHES * PATCH_ROOM](uninitialized=True)
        self.used = 0

    def add(mut self, n: Vec3f, p: Vec3f, sep: Float32, id: UInt32):
        var g = -1
        var alike = PARALLEL_COSINE
        var shallow = 0
        for i in range(self.used):
            var c = self.normal[i].dot(n)
            if c > alike:
                alike = c
                g = i
            if self.deepest[i] > self.deepest[shallow]:
                shallow = i
        if g < 0:
            if self.used < MESH_PATCHES:
                g = self.used
                self.used += 1
            elif sep < self.deepest[shallow]:
                g = shallow
            else:
                return
            self.count[g] = 0
            self.deepest[g] = 3e38
        var first = g * PATCH_ROOM
        var at = first
        # Two triangles that share an edge both give the points on it
        while at < first + self.count[g] and (self.p[at] - p).length_sq() > SAME_PLACE2:
            at += 1
        if at == first + PATCH_ROOM:
            self.keep_best(g)
            at = first + self.count[g]
        if sep < self.deepest[g]:
            self.deepest[g] = sep
            self.normal[g] = n
        if at < first + self.count[g] and self.sep[at] <= sep:
            return
        self.count[g] = max(self.count[g], at - first + 1)
        self.p[at] = p
        self.sep[at] = sep
        self.id[at] = id

    def pushes_along(self, n: Vec3f) -> Bool:
        """Whether a patch pushes along `n`."""
        for g in range(self.used):
            if self.normal[g].dot(n) < -PARALLEL_COSINE:
                return True
        return False

    def way_out(self) -> Vec3f:
        """A move of the body that ends the overlap of every patch, or nearly."""
        var way = Vec3f(0.0, 0.0, 0.0)
        for _ in range(2):
            for g in range(self.used):
                way = way - self.normal[g] * max(self.normal[g].dot(way) - self.deepest[g], Float32(0.0))
        return way

    def keep_best(mut self, g: Int, tie: Float32 = 0.0):
        """Leaves the four points of a patch that hold a body best."""
        if self.count[g] <= MAX_PATCH_POINTS:
            return
        var first = g * PATCH_ROOM
        var all = _Cut()
        var depth = Array[Float32, CLIP_POINTS](uninitialized=True)
        for i in range(self.count[g]):
            all.push(self.p[first + i], self.id[first + i], 0)
            depth[i] = self.sep[first + i]
        var chosen = Array[Int, MAX_PATCH_POINTS](fill=0)
        self.count[g] = spread_points(all, depth, self.count[g], self.normal[g], tie, chosen)
        for k in range(self.count[g]):
            self.p[first + k] = all.p[chosen[k]]
            self.id[first + k] = all.name[chosen[k]]
            self.sep[first + k] = depth[chosen[k]]


struct _LateTriangles:
    """Triangles that wait for the others, those with the shallowest contact first. The deepest are the first to go
    if there are too many."""
    var place: Array[Int, LATE_ROOM]
    var gap: Array[Float32, LATE_ROOM]  # Between the body and the triangle alone, or their overlap. Or NOT_FREED
    var low: Array[Float32, LATE_ROOM]  # Of the contact it would give
    var count: Int

    def __init__(out self):
        self.place = Array[Int, LATE_ROOM](uninitialized=True)
        self.gap = Array[Float32, LATE_ROOM](uninitialized=True)
        self.low = Array[Float32, LATE_ROOM](uninitialized=True)
        self.count = 0

    def add(mut self, place: Int, gap: Float32, low: Float32):
        if self.count == LATE_ROOM:
            if low <= self.low[LATE_ROOM - 1]:
                return
            self.count -= 1
        var at = self.count
        while at > 0 and self.low[at - 1] < low:
            self.place[at] = self.place[at - 1]
            self.gap[at] = self.gap[at - 1]
            self.low[at] = self.low[at - 1]
            at -= 1
        self.place[at] = place
        self.gap[at] = gap
        self.low[at] = low
        self.count += 1
