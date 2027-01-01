"""Tick-stamped input record and the FNV-64 mixers of replay files and state hashes."""

from std.sys.intrinsics import unlikely
from .input import RawInputEvent

comptime FNV64_OFFSET_BASIS: UInt64 = 0xCBF29CE484222325
comptime FNV64_PRIME: UInt64 = 0x100000001B3


@fieldwise_init
struct RecordedInput(Copyable, Movable, TrivialRegisterPassable):
    """24-byte tick-stamped input record."""

    var tick: UInt32
    var modifiers: UInt32
    var event: RawInputEvent


def fnv1a_64_mix_u8(h: UInt64, b: UInt8) -> UInt64:
    return (h ^ UInt64(b)) * FNV64_PRIME


def fnv1a_64_mix_u32(h_in: UInt64, v: UInt32) -> UInt64:
    if unlikely(v < 256):  # A zero byte only multiplies, so the three high ones fold into the first.
        return (h_in ^ UInt64(v)) * (FNV64_PRIME * FNV64_PRIME * FNV64_PRIME * FNV64_PRIME)
    var h = fnv1a_64_mix_u8(h_in, UInt8(v & 0xFF))
    h = fnv1a_64_mix_u8(h, UInt8((v >> 8) & 0xFF))
    h = fnv1a_64_mix_u8(h, UInt8((v >> 16) & 0xFF))
    return fnv1a_64_mix_u8(h, UInt8((v >> 24) & 0xFF))


def fnv1a_64_mix_u64(h_in: UInt64, v: UInt64) -> UInt64:
    var h = fnv1a_64_mix_u32(h_in, UInt32(v & 0xFFFFFFFF))
    return fnv1a_64_mix_u32(h, UInt32((v >> 32) & 0xFFFFFFFF))
