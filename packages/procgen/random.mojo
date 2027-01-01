"""Seeded PCG32 stream and stateless lattice hashing."""


struct Pcg32(Copyable, Movable):
    """PCG-XSH-RR 64/32. The same seed and stream give the same sequence on every target."""

    var state: UInt64
    var increment: UInt64

    def __init__(out self, seed: UInt64, stream: UInt64 = 0):
        self.increment = (stream << 1) | 1
        self.state = (self.increment + seed) * 6364136223846793005 + self.increment

    def next_u32(mut self) -> UInt32:
        var old = self.state
        self.state = old * 6364136223846793005 + self.increment
        var word = UInt32((((old >> 18) ^ old) >> 27) & 0xFFFFFFFF)
        var rot = UInt32(old >> 59)
        return (word >> rot) | (word << ((0 - rot) & 31))

    def next_f32(mut self) -> Float32:
        """Uniform in [0, 1), a multiple of 2^-24."""
        return Float32(self.next_u32() >> 8) * Float32(5.9604644775390625e-8)

    def next_below(mut self, count: UInt32) -> UInt32:
        """Index in [0, count), or 0 for an empty range. The bias is below count / 2^32."""
        return UInt32((UInt64(self.next_u32()) * UInt64(count)) >> 32)


comptime F32Lanes[W: SIMDLength] = SIMD[DType.float32, W]
comptime U32Lanes[W: SIMDLength] = SIMD[DType.uint32, W]
comptime PRIME_X: UInt32 = 0x9E3779B1
comptime PRIME_Y: UInt32 = 0x85EBCA77
comptime PRIME_Z: UInt32 = 0xC2B2AE3D


@always_inline
def hash_mix[W: SIMDLength, //](key: U32Lanes[W]) -> U32Lanes[W]:
    """Bijective avalanche of each lane."""
    var h = (key ^ (key >> 16)) * 0x7FEB352D
    h = (h ^ (h >> 15)) * 0x846CA68B
    return h ^ (h >> 16)


def layer_seed(seed: UInt64, layer: UInt32) -> UInt32:
    """Seed for one layer of a world, such as its terrain or its ores. Two layers of one world never share a seed."""
    var world = hash_mix(hash_mix(UInt32(seed & 0xFFFFFFFF)) ^ UInt32(seed >> 32))
    return hash_mix(world + layer * PRIME_X)
