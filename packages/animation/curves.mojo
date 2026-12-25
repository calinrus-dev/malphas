"""Freestanding scalar & transform keyframe property curves (Step, Linear, EaseInOut, Cubic Hermite)."""

from std.sys import size_of


enum CurveInterp(TrivialRegisterPassable, Equatable):
    """Interpolation between two keys of a curve."""

    case step
    case linear
    case ease_in_out
    case cubic_hermite


enum CurveWrap(TrivialRegisterPassable, Equatable):
    """How a curve continues outside its keys."""

    case clamp
    case loop
    case ping_pong


comptime CURVE_STEP = CurveInterp.step
comptime CURVE_LINEAR = CurveInterp.linear
comptime CURVE_EASE_IN_OUT = CurveInterp.ease_in_out
comptime CURVE_CUBIC_HERMITE = CurveInterp.cubic_hermite

comptime WRAP_CLAMP = CurveWrap.clamp
comptime WRAP_LOOP = CurveWrap.loop
comptime WRAP_PING_PONG = CurveWrap.ping_pong


@fieldwise_init
struct ScalarKeyframe(Copyable, Movable, TrivialRegisterPassable):
    """16-byte scalar animation keyframe with incoming/outgoing Hermite tangents."""
    var time_s: Float32
    var value: Float32
    var in_tangent: Float32
    var out_tangent: Float32


@fieldwise_init
struct TransformKeyframe(Copyable, Movable, TrivialRegisterPassable):
    """32-byte 3D transform keyframe (position + scale + yaw)."""
    var time_s: Float32
    var px: Float32
    var py: Float32
    var pz: Float32
    var sx: Float32
    var sy: Float32
    var sz: Float32
    var yaw: Float32


@always_inline
def curve_wrap_time(time_s: Float32, duration_s: Float32, wrap_mode: CurveWrap) -> Float32:
    if duration_s <= Float32(1e-6):
        return Float32(0.0)
    if wrap_mode == WRAP_CLAMP:
        return min(max(time_s, Float32(0.0)), duration_s)
    var cycles = time_s / duration_s
    var fl = Float32(Int32(cycles) - Int32(1 if Float32(Int32(cycles)) > cycles else 0))
    var frac = min(max(cycles - fl, Float32(0.0)), Float32(1.0))
    if wrap_mode == WRAP_PING_PONG:
        if (Int32(fl) & 1) != 0:
            return (Float32(1.0) - frac) * duration_s
    return frac * duration_s


@always_inline
def _smoothstep_t(t: Float32) -> Float32:
    var u = min(max(t, Float32(0.0)), Float32(1.0))
    return u * u * (Float32(3.0) - Float32(2.0) * u)


def eval_scalar_curve(
    keys: Pointer[ScalarKeyframe, ImmAnyOrigin],
    key_count: Int,
    time_s: Float32,
    interp_mode: CurveInterp = CURVE_LINEAR,
    wrap_mode: CurveWrap = WRAP_CLAMP,
) -> Float32:
    """Evaluates a sorted scalar keyframe track in O(log K)."""
    if key_count <= 0:
        return Float32(0.0)
    if key_count == 1:
        return keys[unsafe_offset=0].value
    var t0 = keys[unsafe_offset=0].time_s
    var t_end = keys[unsafe_offset=key_count - 1].time_s
    var t = t0 + curve_wrap_time(time_s - t0, max(t_end - t0, Float32(0.0)), wrap_mode)
    if t <= t0:
        return keys[unsafe_offset=0].value
    if t >= t_end:
        return keys[unsafe_offset=key_count - 1].value

    var lo = 0
    var hi = key_count - 1
    while lo + 1 < hi:
        var mid = (lo + hi) >> 1
        if keys[unsafe_offset=mid].time_s <= t:
            lo = mid
        else:
            hi = mid
    var k0 = keys[unsafe_offset=lo]
    var k1 = keys[unsafe_offset=lo + 1]
    if interp_mode == CURVE_STEP:
        return k0.value
    var span = max(k1.time_s - k0.time_s, Float32(1e-6))
    var u = min(max((t - k0.time_s) / span, Float32(0.0)), Float32(1.0))
    if interp_mode == CURVE_LINEAR:
        return k0.value + (k1.value - k0.value) * u
    if interp_mode == CURVE_EASE_IN_OUT:
        var s = _smoothstep_t(u)
        return k0.value + (k1.value - k0.value) * s
    var u2 = u * u
    var u3 = u2 * u
    var h00 = Float32(2.0) * u3 - Float32(3.0) * u2 + Float32(1.0)
    var h10 = u3 - Float32(2.0) * u2 + u
    var h01 = Float32(-2.0) * u3 + Float32(3.0) * u2
    var h11 = u3 - u2
    return h00 * k0.value + h10 * (k0.out_tangent * span) + h01 * k1.value + h11 * (k1.in_tangent * span)


@always_inline
def _key_channels(k: TransformKeyframe) -> SIMD[DType.float32, 8]:
    return SIMD[DType.float32, 8](k.px, k.py, k.pz, k.sx, k.sy, k.sz, k.yaw, 0.0)


def _catmull_rom_tangent(
    keys: Pointer[TransformKeyframe, ImmAnyOrigin], key_count: Int, i: Int, wrap_mode: CurveWrap
) -> SIMD[DType.float32, 8]:
    """`(h1 d0 + h0 d1) / (h0 + h1)` from the key spacings `h` and segment slopes `d` around key `i`."""
    var last = key_count - 1
    var k = keys[unsafe_offset=i]
    var at = _key_channels(k)
    var h0: Float32 = 0.0
    var h1: Float32 = 0.0
    var before = at
    var after = at
    if i > 0:
        var p = keys[unsafe_offset=i - 1]
        h0 = k.time_s - p.time_s
        before = _key_channels(p)
    elif wrap_mode == WRAP_LOOP:
        var p = keys[unsafe_offset=last - 1]
        var end = keys[unsafe_offset=last]
        h0 = end.time_s - p.time_s
        before = _key_channels(p) - (_key_channels(end) - at)
    elif wrap_mode == WRAP_PING_PONG:
        var p = keys[unsafe_offset=1]
        h0 = p.time_s - k.time_s
        before = _key_channels(p)
    if i < last:
        var n = keys[unsafe_offset=i + 1]
        h1 = n.time_s - k.time_s
        after = _key_channels(n)
    elif wrap_mode == WRAP_LOOP:
        var n = keys[unsafe_offset=1]
        var first = keys[unsafe_offset=0]
        h1 = n.time_s - first.time_s
        after = _key_channels(n) + (at - _key_channels(first))
    elif wrap_mode == WRAP_PING_PONG:
        var n = keys[unsafe_offset=last - 1]
        h1 = k.time_s - n.time_s
        after = _key_channels(n)
    # A missing or coincident neighbour leaves the slope of the other side.
    if h0 <= Float32(1e-6):
        return (after - at) * (Float32(1.0) / max(h1, Float32(1e-6)))
    if h1 <= Float32(1e-6):
        return (at - before) * (Float32(1.0) / h0)
    return ((at - before) * (h1 / h0) + (after - at) * (h0 / h1)) * (Float32(1.0) / (h0 + h1))


def eval_transform_curve(
    keys: Pointer[TransformKeyframe, ImmAnyOrigin],
    key_count: Int,
    time_s: Float32,
    interp_mode: CurveInterp = CURVE_EASE_IN_OUT,
    wrap_mode: CurveWrap = WRAP_LOOP,
) -> TransformKeyframe:
    """
    Evaluates a 3D transform keyframe track in O(log K).

    Keys carry no tangents, so `CURVE_CUBIC_HERMITE` derives non-uniform Catmull-Rom ones. `WRAP_LOOP` carries
    them across the seam with the cycle's net motion, `WRAP_PING_PONG` mirrors them, `WRAP_CLAMP` ends with the
    slope of the first and last segments.
    """
    if key_count <= 0:
        return TransformKeyframe(0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 0.0)
    if key_count == 1:
        return keys[unsafe_offset=0]
    var t0 = keys[unsafe_offset=0].time_s
    var t_end = keys[unsafe_offset=key_count - 1].time_s
    var t = t0 + curve_wrap_time(time_s - t0, max(t_end - t0, Float32(0.0)), wrap_mode)
    if t <= t0:
        return keys[unsafe_offset=0]
    if t >= t_end:
        return keys[unsafe_offset=key_count - 1]

    var lo = 0
    var hi = key_count - 1
    while lo + 1 < hi:
        var mid = (lo + hi) >> 1
        if keys[unsafe_offset=mid].time_s <= t:
            lo = mid
        else:
            hi = mid
    var k0 = keys[unsafe_offset=lo]
    var k1 = keys[unsafe_offset=lo + 1]
    if interp_mode == CURVE_STEP:
        return k0
    var span = max(k1.time_s - k0.time_s, Float32(1e-6))
    var u = min(max((t - k0.time_s) / span, Float32(0.0)), Float32(1.0))
    if interp_mode == CURVE_CUBIC_HERMITE:
        var p0 = _key_channels(k0)
        var p1 = _key_channels(k1)
        var m0 = _catmull_rom_tangent(keys, key_count, lo, wrap_mode)
        var m1 = _catmull_rom_tangent(keys, key_count, lo + 1, wrap_mode)
        var u2 = u * u
        var u3 = u2 * u
        var h01 = Float32(3.0) * u2 - Float32(2.0) * u3
        var v = (
            p0 * (Float32(1.0) - h01) + p1 * h01
            + m0 * (span * (u3 - Float32(2.0) * u2 + u)) + m1 * (span * (u3 - u2))
        )
        return TransformKeyframe(t, v[0], v[1], v[2], v[3], v[4], v[5], v[6])
    var a = _smoothstep_t(u) if interp_mode == CURVE_EASE_IN_OUT else u
    var om = Float32(1.0) - a
    return TransformKeyframe(
        t,
        k0.px * om + k1.px * a,
        k0.py * om + k1.py * a,
        k0.pz * om + k1.pz * a,
        k0.sx * om + k1.sx * a,
        k0.sy * om + k1.sy * a,
        k0.sz * om + k1.sz * a,
        k0.yaw * om + k1.yaw * a,
    )


def verify_curve_layouts():
    comptime assert size_of[ScalarKeyframe]() == 16
    comptime assert size_of[TransformKeyframe]() == 32
