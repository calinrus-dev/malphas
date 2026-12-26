"""Bounds-checked bit streams with varint, quantized float and unit quaternion packing.

The first error sticks: later writes do nothing and later reads return 0, so a codec can check `status` once at the
end. `-O3` fuses `a * b + c` into one rounding and `-O0` does not. The arithmetic here calls `fma` itself or multiplies
exactly in Float64, so that a value packs to the same bits in every build.
"""

from math import Quat, Vec3f
from std.math import fma, sqrt

# 10 bits per component. Code 511 is 0, which keeps the identity exact.
comptime _QUAT_MID: Float64 = 511.0
comptime _QUAT_SCALE: Float64 = 511.0 * 1.4142135623730951
comptime PACKED_QUAT_IDENTITY: UInt32 = (3 << 30) | (511 << 20) | (511 << 10) | 511
# A frame of the simulation. It counts from 0 and never wraps, so an older frame is always the lower number.
# `FrameNumber.max` is no frame. At 60 Hz the numbers last 828 days.
comptime FrameNumber = UInt32


enum NetStatus(TrivialRegisterPassable, Equatable):
    case ok
    case overflow  # The destination has no room.
    case truncated  # The packet ended early.
    case malformed  # No encoder writes these bits, or the ids or frames of a snapshot to encode are out of order.


struct BitWriter[o: MutOrigin](Movable):
    var buf: Span[UInt8, Self.o]
    var bit_count: Int
    var status: NetStatus

    def __init__(out self, buf: Span[UInt8, Self.o]):
        self.buf = buf
        self.bit_count = 0
        self.status = NetStatus.ok

    def fail(mut self, status: NetStatus):
        if self.status == NetStatus.ok:
            self.status = status

    @always_inline
    def write_bits[count: Int](mut self, value: UInt32):
        """Writes the low `count` bits of `value`, least significant first, or none if they do not fit."""
        comptime assert 1 <= count and count <= 32, "count must be in 1..32"
        if self.status != NetStatus.ok or self.bit_count + count > len(self.buf) * 8:
            self.fail(NetStatus.overflow)
            return
        var used = self.bit_count & 7
        var first = self.bit_count >> 3
        var word = UInt64(self.buf[first]) & ((UInt64(1) << UInt64(used)) - 1)
        word |= (UInt64(value) & ((UInt64(1) << UInt64(count)) - 1)) << UInt64(used)
        for i in range((used + count + 7) >> 3):
            self.buf[first + i] = UInt8((word >> UInt64(i * 8)) & 0xFF)
        self.bit_count += count

    def finish(self) -> Int:
        """Returns the size in bytes, or 0 after an error. The bits after the last one are zeros."""
        return (self.bit_count + 7) >> 3 if self.status == NetStatus.ok else 0

    def write_bool(mut self, value: Bool):
        self.write_bits[1](UInt32(1) if value else UInt32(0))

    def write_varuint(mut self, value: UInt32):
        var rest = value
        while rest >= 0x80:
            self.write_bits[8]((rest & 0x7F) | 0x80)
            rest >>= 7
        self.write_bits[8](rest)

    def write_varint(mut self, value: Int32):
        """Zig-zag codes the sign into bit 0, so that small magnitudes stay short."""
        self.write_varuint((UInt32(value) << 1) ^ UInt32(value >> 31))

    def write_float[bits: Int, lo: Float32, hi: Float32](mut self, value: Float32):
        """Rounds to the nearest of `2^bits` levels in `lo..hi`. NaN becomes `lo`."""
        comptime assert lo < hi, "lo must be below hi"
        comptime top = Float64((UInt64(1) << UInt64(bits)) - 1)
        var t = (Float64(value) - Float64(lo)) / (Float64(hi) - Float64(lo))
        if not (t > 0.0):
            t = 0.0
        self.write_bits[bits](UInt32(fma(min(t, 1.0), top, 0.5)))

    def write_vec3[bits: Int, lo: Float32, hi: Float32](mut self, v: Vec3f):
        for value in [v.x, v.y, v.z]:
            self.write_float[bits, lo, hi](value)

    def write_quat(mut self, q: Quat):
        self.write_bits[32](pack_quat(q))


struct BitReader[o: ImmOrigin](Movable):
    var buf: Span[UInt8, Self.o]
    var bit_pos: Int
    var status: NetStatus

    def __init__(out self, buf: Span[UInt8, Self.o]):
        self.buf = buf
        self.bit_pos = 0
        self.status = NetStatus.ok

    def fail(mut self, status: NetStatus):
        if self.status == NetStatus.ok:
            self.status = status

    @always_inline
    def read_bits[count: Int](mut self) -> UInt32:
        comptime assert 1 <= count and count <= 32, "count must be in 1..32"
        if self.status != NetStatus.ok or self.bit_pos + count > len(self.buf) * 8:
            self.fail(NetStatus.truncated)
            return 0
        var skip = self.bit_pos & 7
        var first = self.bit_pos >> 3
        var word = UInt64(0)
        for i in range((skip + count + 7) >> 3):
            word |= UInt64(self.buf[first + i]) << UInt64(i * 8)
        self.bit_pos += count
        return UInt32((word >> UInt64(skip)) & ((UInt64(1) << UInt64(count)) - 1))

    def read_bool(mut self) -> Bool:
        return self.read_bits[1]() != 0

    def read_varuint(mut self) -> UInt32:
        """Rejects values above 32 bits and padded forms, so that each value has one encoding."""
        var value = UInt32(0)
        for i in range(5):
            var group = self.read_bits[8]()
            if (i == 4 and group > 0x0F) or (i > 0 and group == 0):
                self.fail(NetStatus.malformed)
                return 0
            value |= (group & 0x7F) << UInt32(i * 7)
            if group < 0x80:
                break
        return value

    def read_varint(mut self) -> Int32:
        var z = self.read_varuint()
        return Int32(z >> 1) ^ -Int32(z & 1)

    def read_float[bits: Int, lo: Float32, hi: Float32](mut self) -> Float32:
        """Returns a value in `lo..hi`, or `lo` after an error."""
        comptime top = Float64((UInt64(1) << UInt64(bits)) - 1)
        return min(Float32(fma(Float64(self.read_bits[bits]()), (Float64(hi) - Float64(lo)) / top, Float64(lo))), hi)

    def read_vec3[bits: Int, lo: Float32, hi: Float32](mut self) -> Vec3f:
        return Vec3f(self.read_float[bits, lo, hi](), self.read_float[bits, lo, hi](), self.read_float[bits, lo, hi]())

    def read_quat(mut self) -> Quat:
        """Returns a unit quaternion, or the identity after an error."""
        var q = unpack_quat(self.read_bits[32]())
        if q and self.status == NetStatus.ok:
            return q.value()
        self.fail(NetStatus.malformed)
        return Quat.identity()


def pack_quat(q: Quat) -> UInt32:
    """Normalizes and packs the largest index and the other components. Zero, infinity and NaN become the identity."""
    var c = SIMD[DType.float32, 4](q.x, q.y, q.z, q.w)
    var largest = 0
    var length_sq = Float64(0.0)
    for i in range(4):
        length_sq += Float64(c[i]) * Float64(c[i])
        if abs(c[i]) > abs(c[largest]):
            largest = i
    if not (length_sq > 0.0 and length_sq < 1e100):
        return PACKED_QUAT_IDENTITY
    # q and -q are one rotation. The sign that makes the largest component positive is not sent.
    var scale = (-_QUAT_SCALE if c[largest] < 0.0 else _QUAT_SCALE) / sqrt(length_sq)
    var packed = UInt32(largest)
    for i in range(4):
        if i != largest:
            packed = (packed << 10) | UInt32(fma(Float64(c[i]), scale, _QUAT_MID + 0.5))
    return packed


def unpack_quat(packed: UInt32) -> Optional[Quat]:
    """Returns a unit quaternion, or None if the three components are too long to be the smallest ones."""
    var largest = Int(packed >> 30)
    var c = SIMD[DType.float32, 4](0.0)
    var sum = Float64(0.0)
    var shift = 20
    for i in range(4):
        if i != largest:
            var v = Float32((Float64((packed >> UInt32(shift)) & 0x3FF) - _QUAT_MID) / _QUAT_SCALE)
            c[i] = v
            sum += Float64(v) * Float64(v)
            shift -= 10
    # The three smallest squares of a unit quaternion add up to 3/4 at most, and rounding adds 0.0021.
    if sum > 0.7525:
        return None
    c[largest] = Float32(sqrt(1.0 - sum))
    return Quat(c[0], c[1], c[2], c[3])
