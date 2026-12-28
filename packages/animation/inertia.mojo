"""Inertialization (Bollo, GDC 2018): after a transition only the target clip plays, and the offset to the pose
that was on screen decays to zero in value, velocity and acceleration."""

from std.math import sqrt
from math.vec import HALF_PI, QUARTER_PI, TILE_WIDTH, TileF32, Vec3Tile
from math.xform import QuatTile, quat_mul_tile, quat_normalize_tile, sincos_tile_fast
from .blend import BoneTile
from .types import MAX_ANIM_BONES, PoseBuffer

comptime ANIM_VELOCITY_STEP_S: Float32 = 1.0 / 1024.0
"""Spacing of the two samples that give a clip's velocity."""


@always_inline
def _angle_tile(y: TileF32, x: TileF32) -> TileF32:
    """`atan2(y, x)` for `y, x >= 0`, not both zero, within 2e-7 of its value."""
    var lo = min(y, x)
    var hi = max(y, x)
    # Above tan(pi / 8), atan(t) = pi / 4 + atan((t - 1) / (t + 1)).
    var upper = lo.gt(hi * TileF32(0.41421356))
    var t = upper.select(lo - hi, lo) / upper.select(lo + hi, hi)
    var z = t * t
    var p = z.fma(TileF32(8.05374449538e-2), TileF32(-1.38776856032e-1))
    p = z.fma(p, TileF32(1.99777106478e-1))
    p = z.fma(p, TileF32(-3.33329491539e-1))
    var a = (p * z).fma(t, t) + upper.select(TileF32(QUARTER_PI), TileF32(0.0))
    return y.gt(x).select(TileF32(HALF_PI) - a, a)


@always_inline
def _turn(to: QuatTile, start: QuatTile) -> QuatTile:
    """`to * conjugate(start)`. The step between samples amplifies its rounding a thousand times, so the terms keep
    the order of `Quat.mul`."""
    var b = QuatTile(-start.x, -start.y, -start.z, start.w)
    return QuatTile(
        to.w * b.x + to.x * b.w + to.y * b.z - to.z * b.y,
        to.w * b.y - to.x * b.z + to.y * b.w + to.z * b.x,
        to.w * b.z + to.x * b.y - to.y * b.x + to.z * b.w,
        to.w * b.w - to.x * b.x - to.y * b.y - to.z * b.z,
    )


@always_inline
def _rotate(q: QuatTile, v: Vec3Tile) -> Vec3Tile:
    var u = Vec3Tile(q.x, q.y, q.z)
    var t = u.cross(v) * TileF32(2.0)
    return v + t * q.w + u.cross(t)


@always_inline
def _log_and_curvature(q: QuatTile) -> Tuple[Vec3Tile, TileF32]:
    """`quat_log` per lane, and the `c` of the inverse left Jacobian `w - r x w / 2 + c r x (r x w)` there."""
    var flip = q.w.lt(TileF32(0.0))
    var v = Vec3Tile(flip.select(-q.x, q.x), flip.select(-q.y, q.y), flip.select(-q.z, q.z))
    var w = abs(q.w)
    var n = sqrt(v.dot(v))
    var half = _angle_tile(n, w)
    var inv_n = TileF32(1.0) / n
    var scale = n.lt(TileF32(1e-8)).select(TileF32(2.0), TileF32(2.0) * half * inv_n)
    var angle = TileF32(2.0) * half
    var c = (TileF32(1.0) - half * w * inv_n) / (angle * angle)
    return (v * scale, angle.gt(TileF32(1e-2)).select(c, TileF32(1.0 / 12.0)))


@always_inline
def anim_velocity_sample(
    time_s: Float32, speed: Float32, duration_s: Float32, looping: Bool, dt_s: Float32
) -> Tuple[Float32, Float32]:
    """Clip time `dt_s` real seconds away from `time_s`, and that step. The step flips to the other side when
    the sample would cross a loop seam or start before the clip."""
    var other = time_s + dt_s * speed
    if (other < 0.0 and (looping or speed > 0.0)) or (looping and other > duration_s):
        return (time_s - dt_s * speed, -dt_s)
    return (other, dt_s)


@always_inline
def _exp_and_scale(r: Vec3Tile) -> Tuple[QuatTile, TileF32]:
    """`quat_exp` per lane, and its `sin(|r| / 2) / |r|`."""
    var angle = sqrt(r.dot(r))
    var sc = sincos_tile_fast(angle * TileF32(0.5))
    var k = angle.lt(TileF32(1e-8)).select(TileF32(0.5), sc[0] / angle)
    return (QuatTile(r.x * k, r.y * k, r.z * k, sc[1]), k)


@always_inline
def _spin(r: Vec3Tile, dr: Vec3Tile, w: TileF32, k: TileF32) -> Vec3Tile:
    """Angular velocity of `exp(r)` while `r` changes at `dr`: the left Jacobian of SO(3) applied to `dr`. `w` and
    `k` are the scalar part of `exp(r)` and `sin(|r| / 2) / |r|`."""
    var angle_sq = r.dot(r)
    var c = angle_sq.gt(TileF32(1e-4)).select((TileF32(1.0) - TileF32(2.0) * k * w) / angle_sq, TileF32(1.0 / 6.0))
    var cross = r.cross(dr)
    return dr + cross * (TileF32(2.0) * k * k) + r.cross(cross) * c


# Channels of an offset. Rotations are rotation vectors.
comptime _POS: Int = 0
comptime _POS_RATE: Int = 1
comptime _ROT: Int = 2
comptime _ROT_RATE: Int = 3
comptime _SCALE: Int = 4
comptime _SCALE_RATE: Int = 5
comptime _OFFSET_FLOATS: Int = 18


struct PoseInertializer(Copyable, Movable):
    """Fixed-capacity decaying offset between the shown pose and the clip that is playing."""
    var offsets: Array[Float32, MAX_ANIM_BONES * _OFFSET_FLOATS]
    """Tiles of 8 bones: per tile, x, y and z of each channel, 8 lanes each."""
    var bone_count: Int
    var elapsed_s: Float32
    var duration_s: Float32

    def __init__(out self):
        self.offsets = Array[Float32, MAX_ANIM_BONES * _OFFSET_FLOATS](fill=0.0)
        self.bone_count = 0
        self.elapsed_s = 0.0
        self.duration_s = 0.0

    def reset(mut self):
        self.bone_count = 0
        self.elapsed_s = 0.0
        self.duration_s = 0.0

    def advance(mut self, dt_s: Float32):
        self.elapsed_s += dt_s
        if self.elapsed_s >= self.duration_s:
            self.reset()

    @always_inline
    def _load[channel: Int](self, base: Int) -> Vec3Tile:
        var p = self.offsets.unsafe_ptr().unsafe_offset(base * _OFFSET_FLOATS + channel * 3 * TILE_WIDTH)
        return Vec3Tile(
            p.unsafe_load[width=TILE_WIDTH](0),
            p.unsafe_load[width=TILE_WIDTH](TILE_WIDTH),
            p.unsafe_load[width=TILE_WIDTH](2 * TILE_WIDTH),
        )

    @always_inline
    def _store[channel: Int](mut self, base: Int, v: Vec3Tile):
        var p = self.offsets.unsafe_ptr().unsafe_offset(base * _OFFSET_FLOATS + channel * 3 * TILE_WIDTH)
        p.unsafe_store(0, v.x)
        p.unsafe_store(TILE_WIDTH, v.y)
        p.unsafe_store(2 * TILE_WIDTH, v.z)

    def apply(self, mut pose: PoseBuffer, lag_s: Float32 = 0.0):
        """Add the offset that remained `lag_s` seconds ago to a pose sampled from the playing clip."""
        var n = min(self.bone_count, pose.bone_count)
        if n <= 0:
            return
        var k = self._weights(lag_s)
        for i in range(0, n, TILE_WIDTH):
            var b = BoneTile.load(pose, i, n)
            b.pos = b.pos + self._load[_POS](i) * k[0] + self._load[_POS_RATE](i) * k[1]
            var q = _exp_and_scale(self._load[_ROT](i) * k[0] + self._load[_ROT_RATE](i) * k[1])[0]
            b.rot = quat_normalize_tile(quat_mul_tile(q, b.rot))
            b.scale = b.scale + self._load[_SCALE](i) * k[0] + self._load[_SCALE_RATE](i) * k[1]
            b.store(pose, i, n)

    @always_inline
    def _weights(self, lag_s: Float32 = 0.0) -> SIMD[DType.float32, 4]:
        """Weights of the initial offset and rate, then their time derivatives. With `s = t / T` the offset is
        `x0 (1-s)^3 (1+3s+6s^2) + v0 T s (1-s)^4`."""
        var s = (self.elapsed_s - lag_s) / self.duration_s
        var u = Float32(1.0) - s
        var u3 = u * u * u
        return SIMD[DType.float32, 4](
            u3 * (Float32(1.0) + s * (Float32(3.0) + s * Float32(6.0))),
            self.duration_s * s * u3 * u,
            Float32(-30.0) * s * s * u * u / self.duration_s,
            u3 * (Float32(1.0) - Float32(5.0) * s),
        )

    def begin(
        mut self,
        source: PoseBuffer,
        source_other: PoseBuffer,
        source_dt_s: Float32,
        target: PoseBuffer,
        target_other: PoseBuffer,
        target_dt_s: Float32,
        duration_s: Float32,
    ):
        """Start a decay from the shown pose to `target`. Each `*_other` sample lies `*_dt_s` real seconds from
        its pose (negative: before it). The offset still decaying on `source` is part of the shown pose."""
        var n = min(source.bone_count, target.bone_count)
        var active = min(self.bone_count, n)
        var k = self._weights() if active > 0 else SIMD[DType.float32, 4](0.0)
        var inv_src = TileF32(1.0 / source_dt_s)
        var inv_dst = TileF32(1.0 / target_dt_s)
        for i in range(0, n, TILE_WIDTH):
            var a = BoneTile.load(source, i, n)
            var a1 = BoneTile.load(source_other, i, n)
            var t = BoneTile.load(target, i, n)
            var t1 = BoneTile.load(target_other, i, n)
            var vel = (a1.pos - a.pos) * inv_src
            var omega = _log_and_curvature(_turn(a1.rot, a.rot))[0] * inv_src
            var svel = (a1.scale - a.scale) * inv_src
            if i < active:
                # Bones the running decay does not cover have no offset.
                var on = TileF32(0.0)
                comptime for l in range(TILE_WIDTH):
                    on[l] = 1.0 if i + l < active else 0.0
                var pos = self._load[_POS](i) * on
                var pos_rate = self._load[_POS_RATE](i) * on
                var rot = self._load[_ROT](i) * on
                var rot_rate = self._load[_ROT_RATE](i) * on
                var scale = self._load[_SCALE](i) * on
                var scale_rate = self._load[_SCALE_RATE](i) * on
                var r = rot * k[0] + rot_rate * k[1]
                var dr = rot * k[2] + rot_rate * k[3]
                var exp = _exp_and_scale(r)
                a.pos = a.pos + pos * k[0] + pos_rate * k[1]
                a.rot = quat_normalize_tile(quat_mul_tile(exp[0], a.rot))
                a.scale = a.scale + scale * k[0] + scale_rate * k[1]
                vel = vel + pos * k[2] + pos_rate * k[3]
                omega = _spin(r, dr, exp[0].w, exp[1]) + _rotate(exp[0], omega)
                svel = svel + scale * k[2] + scale_rate * k[3]
            var err = quat_normalize_tile(_turn(a.rot, t.rot))
            var log = _log_and_curvature(err)
            var target_omega = _log_and_curvature(_turn(t1.rot, t.rot))[0] * inv_dst
            omega = omega - _rotate(err, target_omega)
            var cross = log[0].cross(omega)
            self._store[_POS](i, a.pos - t.pos)
            self._store[_POS_RATE](i, vel - (t1.pos - t.pos) * inv_dst)
            self._store[_ROT](i, log[0])
            self._store[_ROT_RATE](i, omega - cross * TileF32(0.5) + log[0].cross(cross) * log[1])
            self._store[_SCALE](i, a.scale - t.scale)
            self._store[_SCALE_RATE](i, svel - (t1.scale - t.scale) * inv_dst)
        self.bone_count = n
        self.elapsed_s = 0.0
        self.duration_s = duration_s
