"""Entity snapshots coded as the difference from a baseline that the receiver already has.

A snapshot is a span of `NetEntityState` in strictly ascending `net_id` order. States hold integers, so the decoder
rebuilds exactly what the encoder saw. A packet has the frame, the frames since the baseline, and a record for each
entity that spawned, changed or left: a set bit, the gap to the previous id, a removal bit, a field mask and the
changed fields. A clear bit ends the list.
"""

from math import Quat, Vec3f
from std.math import floor
from .bitstream import PACKED_QUAT_IDENTITY, BitReader, BitWriter, FrameNumber, NetStatus, pack_quat, unpack_quat

# Position xyz, rotation, velocity xyz, user data.
comptime _Fields = SIMD[DType.int32, 8]
comptime _ROTATION: Int = 3
comptime _SPAWN_FIELDS = _Fields(0, 0, 0, Int32(PACKED_QUAT_IDENTITY), 0, 0, 0, 0)
# Powers of two, so that scaling a Float32 in Float64 is exact. Positions reach 2097 km.
comptime _POSITION_SCALE: Float64 = 1024.0
comptime _VELOCITY_SCALE: Float64 = 256.0


def _to_fixed(v: Vec3f, scale: Float64) -> SIMD[DType.int32, 4]:
    """Rounds to the nearest step. Saturates at the range of Int32, and NaN becomes its lower end."""
    var fixed = SIMD[DType.int32, 4](Int32.min)
    for i, value in enumerate([v.x, v.y, v.z]):
        var x = floor(Float64(value) * scale + 0.5)
        if x > -2147483648.0:
            fixed[i] = Int32(min(x, 2147483647.0))
    return fixed


@fieldwise_init
struct NetEntityState(Equatable, TrivialRegisterPassable):
    """One replicated entity: position to 1/1024 m, rotation in 32 bits, velocity to 1/256 m/s and 32 user bits.

    The game assigns `net_id` and never uses it for a second entity. An ECS slot does not serve: once reused, the new
    entity would travel as a change of the old one.
    """

    var fields: _Fields
    var net_id: UInt32

    @staticmethod
    def quantize(net_id: UInt32, position: Vec3f, rotation: Quat, velocity: Vec3f, data: UInt32) -> Self:
        var p = _to_fixed(position, _POSITION_SCALE)
        var v = _to_fixed(velocity, _VELOCITY_SCALE)
        return Self(_Fields(p[0], p[1], p[2], Int32(pack_quat(rotation)), v[0], v[1], v[2], Int32(data)), net_id)

    def position(self) -> Vec3f:
        return self._vec3(0, _POSITION_SCALE)

    def rotation(self) -> Quat:
        """The identity if the bits are no rotation, as in a state filled with zeros."""
        return unpack_quat(UInt32(self.fields[_ROTATION])).or_else(Quat.identity())

    def velocity(self) -> Vec3f:
        return self._vec3(4, _VELOCITY_SCALE)

    def data(self) -> UInt32:
        return UInt32(self.fields[7])

    def _vec3(self, first: Int, scale: Float64) -> Vec3f:
        var v = (self.fields.cast[DType.float64]() / scale).cast[DType.float32]()
        return Vec3f(v[first], v[first + 1], v[first + 2])


def encode_snapshot(
    mut w: BitWriter, frame: FrameNumber, baseline_frame: FrameNumber,
    baseline: Span[NetEntityState, _], current: Span[NetEntityState, _],
) -> NetStatus:
    """Writes what turns `baseline` into `current`. For a full snapshot pass `frame` twice and an empty baseline.

    Returns the status of `w`. It is `malformed` if the baseline is newer than the frame, and from the first id that
    repeats or breaks the order in either span.
    """
    if baseline_frame > frame:
        w.fail(NetStatus.malformed)
    w.write_bits[32](frame)
    w.write_varuint(frame - baseline_frame)
    var b = 0
    var c = 0
    var next_id = UInt32(0)
    var lowest = 0  # That the next id can be. Unlike `next_id`, it counts the entities that did not change.
    while b < len(baseline) or c < len(current):
        var removed = c == len(current) or (b < len(baseline) and baseline[b].net_id < current[c].net_id)
        var id = baseline[b].net_id if removed else current[c].net_id
        if Int(id) < lowest:
            w.fail(NetStatus.malformed)
            return w.status
        lowest = Int(id) + 1
        var known = b < len(baseline) and baseline[b].net_id == id
        var base = baseline[b].fields if known else _SPAWN_FIELDS
        var fields = base if removed else current[c].fields
        b += Int(known)
        c += Int(not removed)
        if known and not removed and fields == base:
            continue
        w.write_bool(True)
        w.write_varuint(id - next_id)
        w.write_bool(removed)
        next_id = id + 1
        if removed:
            continue
        for i in range(8):
            w.write_bool(fields[i] != base[i])
        for i in range(8):
            if fields[i] == base[i]:
                continue
            if i == _ROTATION:
                w.write_bits[32](UInt32(fields[i]))
            else:
                w.write_varint(fields[i] - base[i])
    w.write_bool(False)
    return w.status


def read_snapshot_header(mut r: BitReader) -> Tuple[FrameNumber, FrameNumber]:
    """Returns the frame and its baseline frame, which are equal if `decode_snapshot` needs an empty baseline.

    They are also equal after an error. A baseline from before frame 0 is `malformed`.
    """
    var frame = r.read_bits[32]()
    var age = r.read_varuint()
    if age > frame:
        r.fail(NetStatus.malformed)
        age = 0
    return (frame, frame - age)


def decode_snapshot[od: MutOrigin](
    mut r: BitReader, baseline: Span[NetEntityState, _], dst: Span[NetEntityState, od]
) -> Optional[Int]:
    """Rebuilds the snapshot in `dst` and returns its entity count, or None with the reason in `r.status`."""
    var count = 0
    var b = 0
    var next_id = UInt64(0)
    while True:
        var more = r.read_bool()
        var id = UInt64(1) << 32
        if more:
            id = next_id + UInt64(r.read_varuint())
            next_id = id + 1
            if id > 0xFFFFFFFF:
                r.fail(NetStatus.malformed)
        if r.status != NetStatus.ok:
            return None
        while b < len(baseline) and UInt64(baseline[b].net_id) < id:
            if count == len(dst):
                r.fail(NetStatus.overflow)
                return None
            dst[count] = baseline[b]
            count += 1
            b += 1
        if not more:
            return count
        var known = b < len(baseline) and UInt64(baseline[b].net_id) == id
        var fields = baseline[b].fields if known else _SPAWN_FIELDS
        b += Int(known)
        if r.read_bool():
            if not known:
                r.fail(NetStatus.malformed)
            continue
        var mask = r.read_bits[8]()
        if known and mask == 0:
            r.fail(NetStatus.malformed)
        for i in range(8):
            if (mask >> UInt32(i)) & 1 == 0:
                continue
            if i == _ROTATION:
                var packed = r.read_bits[32]()
                if not unpack_quat(packed):
                    r.fail(NetStatus.malformed)
                fields[i] = Int32(packed)
            else:
                fields[i] += r.read_varint()
        if count == len(dst):
            r.fail(NetStatus.overflow)
        if r.status != NetStatus.ok:
            return None
        dst[count] = NetEntityState(fields, UInt32(id))
        count += 1


@fieldwise_init
struct InterestArea(TrivialRegisterPassable):
    """All that is within `radius` of a cubic grid cell, in position steps. Viewers in the cell can share a snapshot."""

    var cell_min: SIMD[DType.int64, 4]
    var cell_size: Int64
    var radius: Int64

    @staticmethod
    def around(viewer: Vec3f, cell_size: Float32, radius: Float32) -> Self:
        """The cell that holds `viewer`. `cell_size` is clamped to at least 1/1024 m and `radius` to >= 0."""
        var p = _to_fixed(viewer, _POSITION_SCALE).cast[DType.int64]()
        var lengths = _to_fixed(Vec3f(cell_size, radius, 0.0), _POSITION_SCALE).cast[DType.int64]()
        var cell = max(lengths[0], Int64(1))
        var rad = max(lengths[1], Int64(0))
        return Self((p // cell) * cell, cell, rad)

    def contains(self, state: NetEntityState) -> Bool:
        var sum = UInt64(0)
        for i in range(3):
            var offset = Int64(state.fields[i]) - self.cell_min[i]
            var gap = max(-offset, offset - self.cell_size, 0)
            if gap > self.radius:  # Keeps the sum of three squares below 2^64.
                return False
            sum += UInt64(gap * gap)
        return sum <= UInt64(self.radius * self.radius)


def select_relevant[od: MutOrigin](
    area: InterestArea, states: Span[NetEntityState, _], dst: Span[NetEntityState, od]
) -> Optional[Int]:
    """Copies the states inside `area` in order and returns how many, or None if `dst` has no room for all of them."""
    var count = 0
    for i in range(len(states)):
        if area.contains(states[i]):
            if count == len(dst):
                return None
            dst[count] = states[i]
            count += 1
    return count


def snapshot_checksum(states: Span[NetEntityState, _]) -> UInt64:
    """FNV-1a over 32-bit words, to compare a state between peers."""
    var h = UInt64(0xCBF29CE484222325)
    for i in range(len(states)):
        h = (h ^ UInt64(states[i].net_id)) * 0x100000001B3
        for j in range(8):
            h = (h ^ UInt64(UInt32(states[i].fields[j]))) * 0x100000001B3
    return h
