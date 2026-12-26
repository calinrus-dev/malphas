"""How every source reaches the listener: one distance law and one way into the ambisonic bus."""

from std.math import sqrt
from math.vec import Vec3f
from phx_audio.ambisonics import FoaBus
from phx_audio.arena import sanitize_f32_scalar


def distance_gain(source: Vec3f, listener: Vec3f) -> Float64:
    """`1 / (0.6 + d)` at `d` meters, and at most 1."""
    var dx = Float64(source.x - listener.x)
    var dy = Float64(source.y - listener.y)
    var dz = Float64(source.z - listener.z)
    return min(1.0, 1.0 / (0.6 + sqrt(dx * dx + dy * dy + dz * dz)))


def encode_source(foa: FoaBus, room_feed_addr: Int, mono_addr: Int, frames: Int, source: Vec3f, listener: Vec3f):
    """Adds a mono block to the ambisonic bus from the direction of `source`, and to the feed of the room."""
    var gain = distance_gain(source, listener)
    # The bus takes front, left and up. The listener faces -Z until the whole bus turns with the view.
    foa.encode_source_add(
        mono_addr, frames,
        Float64(listener.z - source.z), Float64(listener.x - source.x), Float64(source.y - listener.y), gain,
    )
    var mono = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=mono_addr)
    var room_feed = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=room_feed_addr)
    var level = Float32(gain)
    for i in range(frames):
        room_feed[unsafe_offset=i] = sanitize_f32_scalar(room_feed[unsafe_offset=i] + mono[unsafe_offset=i] * level)
