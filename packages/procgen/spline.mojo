"""Catmull-Rom splines with constant-speed sampling."""

from std.math import floor, sqrt
from math import Vec3f

comptime MAX_LENGTH: Float32 = 1e18


@fieldwise_init
struct Spline3D[points_origin: Origin, table_origin: MutOrigin](ImplicitlyCopyable, Movable):
    """C1 curve through every control point, open or closed.

    `t` in [0, 1] spreads evenly over the segments. `distance` in [0, length()] spreads evenly along the
    curve, for patrols, rails and camera tracks. Open curves clamp both, closed curves wrap them.
    """

    var points: Span[Vec3f, Self.points_origin]
    var lengths: Span[Float32, Self.table_origin]
    """Arc length from the start at evenly spaced `t`."""
    var looped: Bool

    @staticmethod
    def over(
        points: Span[Vec3f, Self.points_origin], lengths: Span[Float32, Self.table_origin], looped: Bool = False
    ) -> Optional[Self]:
        """Fills `lengths` and returns the curve, or None with under two points or table entries, or no finite length.

        Sixteen entries per segment keep distance errors near 1e-5 of the length.
        """
        if len(points) < 2 or len(lengths) < 2:
            return None
        var spline = Self(points, lengths, looped)
        lengths[0] = 0.0
        for i in range(1, len(lengths)):
            lengths[i] = lengths[i - 1] + spline._arc_length(spline._node(i - 1), spline._node(i))
        if not spline.length() < MAX_LENGTH:  # Also NaN, from a broken control point.
            return None
        return spline^

    def length(self) -> Float32:
        return self.lengths[len(self.lengths) - 1]

    def position(self, t: Float32) -> Vec3f:
        return self._position(self._parameter(t))

    def tangent(self, t: Float32) -> Vec3f:
        """Unit direction of travel, or -Z, forward, where the curve stands still."""
        return _unit(self._velocity(self._parameter(t)))

    def position_at(self, distance: Float32) -> Vec3f:
        return self._position(self._parameter_at(distance))

    def tangent_at(self, distance: Float32) -> Vec3f:
        """Unit direction of travel, or -Z, forward, where the curve stands still."""
        return _unit(self._velocity(self._parameter_at(distance)))

    def _segments(self) -> Int:
        return len(self.points) if self.looped else len(self.points) - 1

    def _node(self, index: Int) -> Float32:
        return Float32(index * self._segments()) / Float32(len(self.lengths) - 1)

    def _parameter(self, t: Float32) -> Float32:
        var segments = Float32(self._segments())
        return self._wrap(t * segments, segments)

    def _wrap(self, value: Float32, period: Float32) -> Float32:
        var wrapped = floor(value / period).fma(-period, value) if self.looped else value
        # NaN fails the comparison and lands on the start.
        return min(wrapped, period) if wrapped > 0.0 else Float32(0.0)

    def _control(self, index: Int) -> Vec3f:
        """Control point, with the open ends extended by reflection so the curve leaves along its first chord."""
        var count = len(self.points)
        if self.looped:
            return self.points[(index + count) % count]
        if index < 0:
            return self.points[0] + (self.points[0] - self.points[1])
        if index >= count:
            return self.points[count - 1] + (self.points[count - 1] - self.points[count - 2])
        return self.points[index]

    def _chord_sum(self, segment: Int, before: Float32, along: Float32, after: Float32) -> Vec3f:
        """Weighted sum of the chords into, along and out of a segment. Chords keep precision far from the origin."""
        var start = self._control(segment)
        var end = self._control(segment + 1)
        var a = start - self._control(segment - 1)
        var b = end - start
        var c = self._control(segment + 2) - end
        return Vec3f(
            a.x.fma(before, b.x.fma(along, c.x * after)),
            a.y.fma(before, b.y.fma(along, c.y * after)),
            a.z.fma(before, b.z.fma(along, c.z * after)),
        )

    def _position(self, u: Float32) -> Vec3f:
        var segment = min(Int(u), self._segments() - 1)
        var t = u - Float32(segment)
        var s = 1.0 - t
        return self.points[segment] + self._chord_sum(
            segment, 0.5 * t * s * s, t * t.fma(1.5 - t, 0.5), -0.5 * s * t * t
        )

    def _velocity(self, u: Float32) -> Vec3f:
        """Derivative over `u`, which counts segments."""
        var segment = min(Int(u), self._segments() - 1)
        var t = u - Float32(segment)
        var s = 1.0 - t
        return self._chord_sum(segment, s * t.fma(-1.5, 0.5), (t * s).fma(3.0, 0.5), t * s.fma(-1.5, 0.5))

    def _arc_length(self, u0: Float32, u1: Float32) -> Float32:
        """Three-point Gauss-Legendre integral of the speed."""
        var half = (u1 - u0) * 0.5
        var middle = u0 + half
        var outer = _norm(self._velocity(half.fma(-0.7745966692414834, middle)))
        outer += _norm(self._velocity(half.fma(0.7745966692414834, middle)))
        return outer.fma(half * Float32(5.0 / 9.0), _norm(self._velocity(middle)) * (half * Float32(8.0 / 9.0)))

    def _parameter_at(self, distance: Float32) -> Float32:
        var target = self._wrap(distance, self.length())
        var low = 0
        var high = len(self.lengths) - 1
        while high - low > 1:
            var middle = (low + high) // 2
            if self.lengths[middle] <= target:
                low = middle
            else:
                high = middle
        var u0 = self._node(low)
        var u1 = self._node(high)
        var span = self.lengths[high] - self.lengths[low]
        if span <= 0.0:
            return u0
        var u = ((target - self.lengths[low]) / span).fma(u1 - u0, u0)
        # Linear lookup alone leaves the speed rippling between entries. One Newton step removes most of it.
        var speed = _norm(self._velocity(u))
        if speed * (u1 - u0) > 0.1 * span:
            u += (target - self.lengths[low] - self._arc_length(u0, u)) / speed
        return min(max(u, u0), u1)


def _norm(v: Vec3f) -> Float32:
    return sqrt(v.x.fma(v.x, v.y.fma(v.y, v.z * v.z)))


def _unit(v: Vec3f) -> Vec3f:
    var n = _norm(v)
    return Vec3f(v.x / n, v.y / n, v.z / n) if n > 1e-12 else Vec3f(0.0, 0.0, -1.0)
