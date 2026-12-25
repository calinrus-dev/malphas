"""Spline curves and light-volume manipulators for the Workbench viewport."""

from std.math import atan2, cos, floor, sin, sqrt, tan
from math.vec import Vec3f, clamp_f32, lerp_f32
from math.xform import Quat

comptime SPLINE_MAX_POINTS: Int = 64
comptime SPLINE_SAMPLES_PER_SEGMENT: Int = 16
comptime SPLINE_LUT_ENTRIES: Int = SPLINE_MAX_POINTS * SPLINE_SAMPLES_PER_SEGMENT + 1

comptime _SAMPLE_STEP: Float32 = 1.0 / Float32(SPLINE_SAMPLES_PER_SEGMENT)
comptime _INV_GOLDEN: Float32 = 0.6180339887
comptime _ZERO: Vec3f = Vec3f(0.0, 0.0, 0.0)


enum SplineKind(TrivialRegisterPassable, Equatable):
    case catmull_rom
    case cubic_bezier
    case linear


enum LightVolumeKind(TrivialRegisterPassable, Equatable):
    case box_probe
    case sphere_probe
    case spot_cone
    case area_rect


@fieldwise_init
struct SplineControlPoint(TrivialRegisterPassable):
    """A knot. Tangents are Bezier handle offsets from `pos`; only `cubic_bezier` reads them."""
    var pos: Vec3f
    var in_tangent: Vec3f
    var out_tangent: Vec3f
    var roll_rad: Float32
    var width: Float32

    @staticmethod
    def at(pos: Vec3f) -> Self:
        return Self(pos, _ZERO, _ZERO, 0.0, 1.0)


@fieldwise_init
struct SplineFrame(TrivialRegisterPassable):
    """Right-handed frame, `binormal = tangent x normal`, with the authored roll applied."""
    var pos: Vec3f
    var tangent: Vec3f
    var normal: Vec3f
    var binormal: Vec3f
    var width: Float32


@fieldwise_init
struct SplineHit(TrivialRegisterPassable):
    """Closest approach of a picking ray. Divide `distance` by `ray_distance` for an angular tolerance."""
    var t: Float32
    var pos: Vec3f
    var distance: Float32
    var ray_distance: Float32


@fieldwise_init
struct _Bezier(TrivialRegisterPassable):
    var a: Vec3f
    var b: Vec3f
    var c: Vec3f
    var d: Vec3f

    def position(self, u: Float32) -> Vec3f:
        var v = 1.0 - u
        return self.a * (v * v * v) + self.b * (3.0 * v * v * u) + self.c * (3.0 * v * u * u) + self.d * (u * u * u)

    def derivative(self, u: Float32) -> Vec3f:
        var v = 1.0 - u
        return (
            (self.b - self.a) * (3.0 * v * v) + (self.c - self.b) * (6.0 * v * u) + (self.d - self.c) * (3.0 * u * u)
        )

    def direction(self, u: Float32) -> Vec3f:
        """Unit tangent. A handle of zero length leaves the limit direction, towards the next distinct control."""
        var extent = max((self.b - self.a).length_sq(), max((self.c - self.a).length_sq(), (self.d - self.a).length_sq()))
        var eps = extent * 1e-10
        var dir = self.derivative(u)
        if dir.length_sq() <= eps:
            dir = self.c - self.a if u < 0.5 else self.d - self.b
        if dir.length_sq() <= eps:
            dir = self.d - self.a
        return _unit(dir)

    def length(self, u0: Float32, u1: Float32) -> Float32:
        """Arc length by five-point Gauss-Legendre quadrature."""
        var half = (u1 - u0) * 0.5
        var mid = (u0 + u1) * 0.5
        var total = self.derivative(mid).length() * 0.5688888889
        total += (
            self.derivative(mid - half * 0.5384693101).length() + self.derivative(mid + half * 0.5384693101).length()
        ) * 0.4786286705
        total += (
            self.derivative(mid - half * 0.9061798459).length() + self.derivative(mid + half * 0.9061798459).length()
        ) * 0.2369268851
        return total * half


def _unit(v: Vec3f) -> Vec3f:
    """Unlike `Vec3f.normalized`, keeps the direction of vectors shorter than 1e-10."""
    var largest = max(abs(v.x), max(abs(v.y), abs(v.z)))
    if largest <= 0.0:
        return Vec3f(0.0, 0.0, 1.0)
    return (v * (1.0 / max(largest, Float32(1e-30)))).normalized()


def _perpendicular(tangent: Vec3f) -> Vec3f:
    var up = Vec3f(0.0, 1.0, 0.0) if abs(tangent.y) < 0.99 else Vec3f(1.0, 0.0, 0.0)
    return (up - tangent * up.dot(tangent)).normalized()


def _transport(normal: Vec3f, p0: Vec3f, t0: Vec3f, p1: Vec3f, t1: Vec3f) -> Vec3f:
    """Parallel-transports `normal` by double reflection (Wang et al. 2008), also through 180 degree corners."""
    var n = normal
    var t = t0
    var chord = p1 - p0
    var len_sq = chord.length_sq()
    if len_sq > 1e-20:
        n = n - chord * (2.0 * chord.dot(n) / len_sq)
        t = t - chord * (2.0 * chord.dot(t) / len_sq)
    var bisector = t1 - t
    len_sq = bisector.length_sq()
    if len_sq > 1e-12:
        n = n - bisector * (2.0 * bisector.dot(n) / len_sq)
    return (n - t1 * n.dot(t1)).normalized()


struct SplineCurve(Copyable, Movable):
    """
    Inline spline of up to `SPLINE_MAX_POINTS` knots, uniform in `t`: knot `i` sits at `i / segment_count()`.

    Every editing method rebuilds the arc-length table. Code that writes `points` directly calls `rebuild_arc_lut`.
    Closed curves wrap `t` and distance; open curves clamp them.
    """
    var points: Array[SplineControlPoint, SPLINE_MAX_POINTS]
    var count: Int
    var kind: SplineKind
    var closed: Bool
    var arc: Array[Float32, SPLINE_LUT_ENTRIES]
    var normals: Array[Vec3f, SPLINE_LUT_ENTRIES]
    var closure_twist: Float32

    def __init__(out self, kind: SplineKind, closed: Bool = False):
        self.points = Array[SplineControlPoint, SPLINE_MAX_POINTS](fill=SplineControlPoint.at(_ZERO))
        self.count = 0
        self.kind = kind
        self.closed = closed
        self.arc = Array[Float32, SPLINE_LUT_ENTRIES](fill=0.0)
        self.normals = Array[Vec3f, SPLINE_LUT_ENTRIES](fill=Vec3f(0.0, 1.0, 0.0))
        self.closure_twist = 0.0

    def segment_count(self) -> Int:
        if self.count < 2:
            return 0
        return self.count if self.closed else self.count - 1

    def length(self) -> Float32:
        return self.arc[self.segment_count() * SPLINE_SAMPLES_PER_SEGMENT]

    def _next(self, i: Int) -> Int:
        return i + 1 if i + 1 < self.count else 0

    def _knot_slope(self, i: Int) -> Vec3f:
        """Uniform Catmull-Rom slope, one-sided at the ends of an open curve."""
        var before = i - 1
        var after = i + 1
        if self.closed:
            before = before if before >= 0 else self.count - 1
            after = self._next(i)
        elif before < 0:
            return self.points[after].pos - self.points[i].pos
        elif after == self.count:
            return self.points[i].pos - self.points[before].pos
        return (self.points[after].pos - self.points[before].pos) * 0.5

    def _segment(self, i: Int) -> _Bezier:
        if self.count < 2:
            var only = self.points[0].pos
            return _Bezier(only, only, only, only)
        var j = self._next(i)
        var a = self.points[i]
        var d = self.points[j]
        var out_handle = a.out_tangent
        var in_handle = d.in_tangent
        if self.kind == SplineKind.catmull_rom:
            out_handle = self._knot_slope(i) * (1.0 / 3.0)
            in_handle = self._knot_slope(j) * (-1.0 / 3.0)
        elif self.kind == SplineKind.linear:
            out_handle = (d.pos - a.pos) * (1.0 / 3.0)
            in_handle = -out_handle
        return _Bezier(a.pos, a.pos + out_handle, d.pos + in_handle, d.pos)

    def _locate(self, t: Float32) -> Tuple[Int, Float32]:
        """Segment and local parameter of `t`."""
        var wrapped = t - floor(t) if self.closed else clamp_f32(t, 0.0, 1.0)
        var segments = max(self.segment_count(), 1)
        var x = wrapped * Float32(segments)
        var i = min(Int(x), segments - 1)
        return (i, x - Float32(i))

    def eval_position(self, t: Float32) -> Vec3f:
        var at = self._locate(t)
        return self._segment(at[0]).position(at[1])

    def eval_tangent(self, t: Float32) -> Vec3f:
        """Unit tangent."""
        var at = self._locate(t)
        return self._segment(at[0]).direction(at[1])

    def eval_frame(self, t: Float32) -> SplineFrame:
        """Bishop frame transported from the start. Closed curves spread the closing twist along their length."""
        var at = self._locate(t)
        var i = at[0]
        var u = at[1]
        var segment = self._segment(i)
        var step = min(Int(u * Float32(SPLINE_SAMPLES_PER_SEGMENT)), SPLINE_SAMPLES_PER_SEGMENT - 1)
        var k = i * SPLINE_SAMPLES_PER_SEGMENT + step
        var u0 = Float32(step) * _SAMPLE_STEP
        var pos = segment.position(u)
        var tangent = segment.direction(u)
        var normal = _transport(self.normals[k], segment.position(u0), segment.direction(u0), pos, tangent)

        var a = self.points[i]
        var b = self.points[self._next(i)]
        var angle = lerp_f32(a.roll_rad, b.roll_rad, u)
        if self.length() > 0.0:
            var dist = lerp_f32(self.arc[k], self.arc[k + 1], (u - u0) * Float32(SPLINE_SAMPLES_PER_SEGMENT))
            angle += self.closure_twist * dist / self.length()
        var side = tangent.cross(normal)
        normal = (normal * cos(angle) + side * sin(angle)).normalized()
        return SplineFrame(pos, tangent, normal, tangent.cross(normal), lerp_f32(a.width, b.width, u))

    def rebuild_arc_lut(mut self):
        """Recomputes the cumulative length and the transported normal of every sample."""
        var segments = self.segment_count()
        var pos = self.points[0].pos
        var tangent = self._segment(0).direction(0.0)
        var normal = _perpendicular(tangent)
        self.arc[0] = 0.0
        self.normals[0] = normal
        var total: Float64 = 0.0
        for i in range(segments):
            var segment = self._segment(i)
            for step in range(SPLINE_SAMPLES_PER_SEGMENT):
                var k = i * SPLINE_SAMPLES_PER_SEGMENT + step
                var u = Float32(step) * _SAMPLE_STEP
                var next_pos = segment.position(u)
                var next_tangent = segment.direction(u)
                normal = _transport(normal, pos, tangent, next_pos, next_tangent)
                self.normals[k] = normal
                pos = next_pos
                tangent = next_tangent
                total += Float64(segment.length(u, u + _SAMPLE_STEP))
                self.arc[k + 1] = Float32(total)
        self.closure_twist = 0.0
        if self.closed and segments > 0:
            var first = self._segment(0)
            var start = first.direction(0.0)
            normal = _transport(normal, pos, tangent, first.a, start)
            self.closure_twist = atan2(normal.cross(self.normals[0]).dot(start), normal.dot(self.normals[0]))

    def t_at_distance(self, dist: Float32) -> Float32:
        """Curve parameter at an arc length from the start."""
        var total = self.length()
        if total <= 0.0:
            return 0.0
        var target = dist - floor(dist / total) * total if self.closed else clamp_f32(dist, 0.0, total)
        var lo = 0
        var hi = self.segment_count() * SPLINE_SAMPLES_PER_SEGMENT
        while lo + 1 < hi:
            var mid = (lo + hi) >> 1
            if self.arc[mid] <= target:
                lo = mid
            else:
                hi = mid
        var i = lo // SPLINE_SAMPLES_PER_SEGMENT
        var segment = self._segment(i)
        var u0 = Float32(lo - i * SPLINE_SAMPLES_PER_SEGMENT) * _SAMPLE_STEP
        var rest = target - self.arc[lo]
        var span = self.arc[lo + 1] - self.arc[lo]
        var u = u0 + (_SAMPLE_STEP * min(rest / span, Float32(1.0)) if span > 0.0 else Float32(0.0))
        for _ in range(4):
            var speed = segment.derivative(u).length()
            if speed <= total * 1e-6:
                break
            u = clamp_f32(u + (rest - segment.length(u0, u)) / speed, u0, u0 + _SAMPLE_STEP)
        return (Float32(i) + u) / Float32(self.segment_count())

    def sample_at_distance(self, dist: Float32) -> SplineFrame:
        return self.eval_frame(self.t_at_distance(dist))

    def closest_point_on_spline(self, ray_origin: Vec3f, ray_dir: Vec3f) -> Optional[SplineHit]:
        """
        Closest approach of the ray `ray_origin + s * ray_dir`, `s >= 0`. None for a curve without points.

        The nearest chord selects the interval, so strands closer to each other than the chord error can tie.
        """
        if self.count == 0:
            return None
        var dir = _unit(ray_dir)
        var samples = self.segment_count() * SPLINE_SAMPLES_PER_SEGMENT
        var inv = 1.0 / Float32(max(samples, 1))
        var best_x: Float32 = 0.0
        var start = self.eval_position(0.0)
        var best = _ray_distance_sq(ray_origin, dir, start)
        for k in range(samples):
            var end = self.eval_position(Float32(k + 1) * inv)
            var near = _closest_on_chord(ray_origin, dir, start, end)
            if near[0] < best:
                best = near[0]
                best_x = Float32(k) + near[1]
            start = end

        # The curve minimum can lie just outside the interval of the nearest chord.
        var lo = best_x - 1.0
        var hi = best_x + 1.0
        if not self.closed:
            lo = max(lo, Float32(0.0))
            hi = min(hi, Float32(samples))
        for _ in range(26):
            var span = (hi - lo) * _INV_GOLDEN
            var left = _ray_distance_sq(ray_origin, dir, self.eval_position((hi - span) * inv))
            var right = _ray_distance_sq(ray_origin, dir, self.eval_position((lo + span) * inv))
            if left <= right:
                hi = lo + span
            else:
                lo = hi - span
        var t = (lo + hi) * 0.5 * inv
        if self.closed:
            t -= floor(t)
        var pos = self.eval_position(t)
        return SplineHit(t, pos, sqrt(_ray_distance_sq(ray_origin, dir, pos)), max((pos - ray_origin).dot(dir), Float32(0.0)))

    def set_shape(mut self, kind: SplineKind, closed: Bool):
        self.kind = kind
        self.closed = closed
        self.rebuild_arc_lut()

    def insert_point(mut self, index: Int, point: SplineControlPoint) -> Bool:
        """Inserts before `index`; `index == count` appends. False if the curve is full or the index is out of range."""
        guard self.count < SPLINE_MAX_POINTS and index >= 0 and index <= self.count else:
            return False
        for i in range(self.count, index, -1):
            self.points[i] = self.points[i - 1]
        self.points[index] = point
        self.count += 1
        self.rebuild_arc_lut()
        return True

    def append_point(mut self, point: SplineControlPoint) -> Bool:
        return self.insert_point(self.count, point)

    def insert_on_curve(mut self, t: Float32) -> Optional[Int]:
        """Adds a knot at `t` and returns its index. Bezier and linear curves keep their shape. None at a knot."""
        var at = self._locate(t)
        var i = at[0]
        var u = at[1]
        guard self.segment_count() > 0 and self.count < SPLINE_MAX_POINTS and u > 1e-4 and u < 0.9999 else:
            return None
        var s = self._segment(i)
        var ab = s.a.lerp(s.b, u)
        var bc = s.b.lerp(s.c, u)
        var cd = s.c.lerp(s.d, u)
        var left = ab.lerp(bc, u)
        var right = bc.lerp(cd, u)
        var pos = left.lerp(right, u)
        var j = self._next(i)
        var a = self.points[i]
        var d = self.points[j]
        self.points[i].out_tangent = ab - s.a
        self.points[j].in_tangent = cd - s.d
        _ = self.insert_point(i + 1, SplineControlPoint(
            pos, left - pos, right - pos, lerp_f32(a.roll_rad, d.roll_rad, u), lerp_f32(a.width, d.width, u)
        ))
        return i + 1

    def remove_point(mut self, index: Int) -> Bool:
        guard index >= 0 and index < self.count else:
            return False
        self.count -= 1
        for i in range(index, self.count):
            self.points[i] = self.points[i + 1]
        self.points[self.count] = SplineControlPoint.at(_ZERO)
        self.rebuild_arc_lut()
        return True

    def set_point(mut self, index: Int, point: SplineControlPoint) -> Bool:
        guard index >= 0 and index < self.count else:
            return False
        self.points[index] = point
        self.rebuild_arc_lut()
        return True

    def move_point(mut self, index: Int, pos: Vec3f) -> Bool:
        """Moves a knot together with its tangent handles."""
        guard index >= 0 and index < self.count else:
            return False
        self.points[index].pos = pos
        self.rebuild_arc_lut()
        return True


def _ray_distance_sq(origin: Vec3f, dir: Vec3f, p: Vec3f) -> Float32:
    var w = p - origin
    return (w - dir * max(w.dot(dir), Float32(0.0))).length_sq()


def _closest_on_chord(origin: Vec3f, dir: Vec3f, a: Vec3f, b: Vec3f) -> Tuple[Float32, Float32]:
    """Squared distance between a ray and a chord, and the chord parameter where it occurs."""
    var e = b - a
    var w = a - origin
    var along = dir.dot(e)
    var len_sq = e.length_sq()
    var denom = len_sq - along * along
    var v: Float32 = 0.0
    if denom > len_sq * 1e-6:
        v = clamp_f32((along * dir.dot(w) - e.dot(w)) / denom, 0.0, 1.0)
    if dir.dot(w) + along * v < 0.0 and len_sq > 0.0:
        v = clamp_f32(-e.dot(w) / len_sq, 0.0, 1.0)
    return (_ray_distance_sq(origin, dir, a + e * v), v)


enum LightHandleKind(TrivialRegisterPassable, Equatable):
    case face
    case radius
    case range
    case cone_angle


@fieldwise_init
struct LightVolume(TrivialRegisterPassable):
    """
    A light or probe volume. Spot cones and area rects emit along local +Z.

    `half_extents` sizes boxes and, in X and Y, rects. `radius` is the sphere radius or the axial range of a cone.
    """
    var kind: LightVolumeKind
    var center: Vec3f
    var rotation: Quat
    var half_extents: Vec3f
    var radius: Float32
    var cone_half_angle: Float32


@fieldwise_init
struct LightVolumeLimits(TrivialRegisterPassable):
    """Sizes in metres and angles in radians. `max_half_angle` stays below a right angle."""
    var min_size: Float32
    var max_size: Float32
    var min_half_angle: Float32
    var max_half_angle: Float32

    @staticmethod
    def default() -> Self:
        return Self(0.01, 1000.0, 0.0174532925, 1.3962634)


@fieldwise_init
struct LightVolumeHandle(TrivialRegisterPassable):
    """A grab point that slides along the unit world direction `dir`. `axis` is the local axis of a face."""
    var kind: LightHandleKind
    var axis: Int
    var pos: Vec3f
    var dir: Vec3f


def light_handle_count(kind: LightVolumeKind) -> Int:
    match kind:
        case LightVolumeKind.box_probe: return 6
        case LightVolumeKind.sphere_probe: return 6
        case LightVolumeKind.spot_cone: return 5
        case LightVolumeKind.area_rect: return 4


def light_handle(volume: LightVolume, index: Int) -> LightVolumeHandle:
    """Handle `index` of `light_handle_count`: +X, -X, +Y, -Y, then +Z, -Z, or the range of a cone."""
    var axis = index >> 1
    var sign: Float32 = 1.0 if (index & 1) == 0 else -1.0
    var local = Vec3f(sign if axis == 0 else 0.0, sign if axis == 1 else 0.0, sign if axis == 2 else 0.0)
    var dir = volume.rotation.rotate_vec3(local)
    match volume.kind:
        case LightVolumeKind.sphere_probe:
            return LightVolumeHandle(LightHandleKind.radius, axis, volume.center + dir * volume.radius, dir)
        case LightVolumeKind.spot_cone:
            var base = volume.center + volume.rotation.rotate_vec3(Vec3f(0.0, 0.0, volume.radius))
            if axis == 2:
                return LightVolumeHandle(LightHandleKind.range, axis, base, dir)
            var rim = volume.radius * tan(volume.cone_half_angle)
            return LightVolumeHandle(LightHandleKind.cone_angle, axis, base + dir * rim, dir)
        case _:
            var size = _extent(volume.half_extents, axis)
            return LightVolumeHandle(LightHandleKind.face, axis, volume.center + dir * size, dir)


def _extent(v: Vec3f, axis: Int) -> Float32:
    return v.x if axis == 0 else (v.y if axis == 1 else v.z)


def pick_light_handle(volume: LightVolume, ray_origin: Vec3f, ray_dir: Vec3f, tolerance: Float32) -> Optional[Int]:
    """The handle nearest to the ray, within `tolerance` metres per metre of view distance."""
    var dir = _unit(ray_dir)
    var best = tolerance * tolerance
    var found: Optional[Int] = None
    for i in range(light_handle_count(volume.kind)):
        var w = light_handle(volume, i).pos - ray_origin
        var depth = w.dot(dir)
        if depth <= 0.0:
            continue
        var ratio = (w - dir * depth).length_sq() / (depth * depth)
        if ratio <= best:
            best = ratio
            found = i
    return found


def ray_plane(ray_origin: Vec3f, ray_dir: Vec3f, point: Vec3f, normal: Vec3f) -> Optional[Vec3f]:
    """Where a ray meets a plane. None behind the origin or within about 0.06 degrees of parallel."""
    var dir = _unit(ray_dir)
    var facing = dir.dot(normal)
    if abs(facing) < 1e-3:
        return None
    var s = (point - ray_origin).dot(normal) / facing
    if s < 0.0:
        return None
    return ray_origin + dir * s


@fieldwise_init
struct LightVolumeDrag(TrivialRegisterPassable):
    """A drag in progress. Each update starts from the grabbed volume, so clamping never accumulates drift."""
    var start: LightVolume
    var handle: LightVolumeHandle
    var plane_normal: Vec3f
    var grab: Float32

    @staticmethod
    def begin(volume: LightVolume, index: Int, ray_origin: Vec3f, ray_dir: Vec3f) -> Optional[Self]:
        """Grabs a handle on the plane through its axis that most faces the ray. None when looking along the axis."""
        var handle = light_handle(volume, index)
        var view = _unit(ray_dir)
        var normal = view - handle.dir * view.dot(handle.dir)
        if normal.length_sq() < 1e-4:
            return None
        normal = normal.normalized()
        var hit = ray_plane(ray_origin, ray_dir, handle.pos, normal)
        if not hit:
            return None
        return Self(volume, handle, normal, (hit.value() - handle.pos).dot(handle.dir))

    def update(
        self, mut volume: LightVolume, ray_origin: Vec3f, ray_dir: Vec3f, limits: LightVolumeLimits
    ) -> Bool:
        """Resizes `volume` to the new ray. False, leaving it alone, when the ray misses the drag plane."""
        var hit = ray_plane(ray_origin, ray_dir, self.handle.pos, self.plane_normal)
        if not hit:
            return False
        var delta = (hit.value() - self.handle.pos).dot(self.handle.dir) - self.grab
        volume = self.start
        match self.handle.kind:
            case LightHandleKind.face:
                # The opposite face stays where it is.
                var axis = self.handle.axis
                var before = _extent(self.start.half_extents, axis)
                var size = clamp_f32(before + delta * 0.5, limits.min_size, limits.max_size)
                if axis == 0:
                    volume.half_extents.x = size
                elif axis == 1:
                    volume.half_extents.y = size
                else:
                    volume.half_extents.z = size
                volume.center = self.start.center + self.handle.dir * (size - before)
            case LightHandleKind.cone_angle:
                var rim = self.start.radius * tan(self.start.cone_half_angle) + delta
                volume.cone_half_angle = clamp_f32(
                    atan2(rim, self.start.radius), limits.min_half_angle, limits.max_half_angle
                )
            case _:
                volume.radius = clamp_f32(self.start.radius + delta, limits.min_size, limits.max_size)
        return True
