"""Fixed-capacity tween pool. Nothing here allocates."""

from std.math import floor, inf, isfinite
from math import TILE_WIDTH, TileBool, TileF32
from .ease import Ease, TileU8, ease_tile

comptime REPEAT_FOREVER: Int = -1
comptime MIN_TWEEN_S: Float32 = 1e-4
comptime MAX_TICK_S: Float32 = 1e6


@fieldwise_init
struct TweenHandle(TrivialRegisterPassable, Equatable):
    """Generational handle. It goes stale when the tween finishes or is cancelled."""

    var _slot: UInt32
    var _generation: UInt32

    comptime INVALID: Self = Self(0, 0)

    @always_inline
    def is_valid(self) -> Bool:
        """Whether `play` succeeded. `TweenPool.is_alive` tells whether the tween is still there."""
        return self._generation != 0


struct TweenDesc(TrivialRegisterPassable):
    """One scalar motion. For a vector or a rotation, tween 0 to 1 and pass the value to `lerp` or `slerp`."""

    var start: Float32
    var end: Float32
    var duration_s: Float32
    """Length of one play. Durations below `MIN_TWEEN_S` are raised to it."""
    var delay_s: Float32
    var repeat_count: Int
    """Plays after the first one, or `REPEAT_FOREVER`."""
    var ease: Ease
    var ping_pong: Bool
    """Every other play runs backwards, so one repeat goes there and back."""
    var tag: UInt32
    """Caller data, copied to the completion event."""

    def __init__(
        out self,
        start: Float32,
        end: Float32,
        duration_s: Float32,
        *,
        ease: Ease = Ease.LINEAR,
        delay_s: Float32 = 0.0,
        repeat_count: Int = 0,
        ping_pong: Bool = False,
        tag: UInt32 = 0,
    ):
        self.start = start
        self.end = end
        self.duration_s = duration_s
        self.delay_s = delay_s
        self.repeat_count = repeat_count
        self.ease = ease
        self.ping_pong = ping_pong
        self.tag = tag

    def plays(self) -> Float32:
        return inf[DType.float32]() if self.repeat_count == REPEAT_FOREVER else Float32(self.repeat_count + 1)

    def is_playable(self) -> Bool:
        return (
            isfinite(self.end - self.start)
            and isfinite(self.duration_s)
            and isfinite(self.delay_s)
            and self.duration_s >= 0.0
            and self.delay_s >= 0.0
            and self.repeat_count >= REPEAT_FOREVER
            and self.repeat_count < (1 << 24)
        )


@fieldwise_init
struct TweenEvent(TrivialRegisterPassable):
    """A tween that ran to its end. Its handle is already stale."""

    var handle: TweenHandle
    var tag: UInt32
    var value: Float32


@fieldwise_init
struct _TweenTile(TrivialRegisterPassable):
    """State of 8 tweens."""

    var elapsed: TileF32
    """Seconds into the current play. Negative during the delay."""
    var duration: TileF32
    var start: TileF32
    var end: TileF32
    var value: TileF32
    var plays_left: TileF32
    var ease: TileU8
    var running: TileBool
    var backwards: TileBool
    var ping_pong: TileBool


struct TweenPool[capacity: Int](Copyable, Movable, Sized):
    """Up to `capacity` running tweens, stored inline as tiles of 8 lanes."""

    var _tiles: Array[_TweenTile, Self.capacity // TILE_WIDTH]
    var _tag: Array[UInt32, Self.capacity]
    var _generation: Array[UInt32, Self.capacity]
    """Odd while the slot is in use."""
    var _free: Array[UInt32, Self.capacity]
    var _free_count: Int
    var _used_tiles: Int
    var _events: Array[TweenEvent, Self.capacity]
    var _event_head: Int
    var _event_count: Int
    var dropped_events: Int
    """Events overwritten before they were read. Draining after every tick keeps it at 0."""

    def __init__(out self):
        comptime assert Self.capacity > 0 and Self.capacity % TILE_WIDTH == 0, "capacity must be a multiple of 8"
        var off = TileBool(fill=False)
        var idle = _TweenTile(0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0, off, off, off)
        self._tiles = Array[_TweenTile, Self.capacity // TILE_WIDTH](fill=idle)
        self._tag = Array[UInt32, Self.capacity](fill=0)
        self._generation = Array[UInt32, Self.capacity](fill=0)
        self._free = Array[UInt32, Self.capacity](fill=0)
        for i in range(Self.capacity):
            self._free[i] = UInt32(Self.capacity - 1 - i)
        self._free_count = Self.capacity
        self._used_tiles = 0
        self._events = Array[TweenEvent, Self.capacity](fill=TweenEvent(TweenHandle.INVALID, 0, 0.0))
        self._event_head = 0
        self._event_count = 0
        self.dropped_events = 0

    def __len__(self) -> Int:
        return Self.capacity - self._free_count

    def play(mut self, desc: TweenDesc) -> TweenHandle:
        """Starts a tween at `desc.start`. Returns `INVALID` if the pool is full or `desc` is not playable."""
        if self._free_count == 0 or not desc.is_playable():
            return TweenHandle.INVALID
        self._free_count -= 1
        var slot = Int(self._free[self._free_count])
        var lane = slot % TILE_WIDTH
        ref tile = self._tiles[slot // TILE_WIDTH]
        tile.elapsed[lane] = -desc.delay_s
        tile.duration[lane] = max(desc.duration_s, MIN_TWEEN_S)
        tile.start[lane] = desc.start
        tile.end[lane] = desc.end
        tile.value[lane] = desc.start
        tile.plays_left[lane] = desc.plays()
        tile.ease[lane] = desc.ease.code
        tile.running[lane] = True
        tile.backwards[lane] = False
        tile.ping_pong[lane] = desc.ping_pong
        self._tag[slot] = desc.tag
        self._generation[slot] += 1
        self._used_tiles = max(self._used_tiles, slot // TILE_WIDTH + 1)
        return TweenHandle(UInt32(slot), self._generation[slot])

    @always_inline
    def is_alive(self, handle: TweenHandle) -> Bool:
        """Whether the tween is running or delayed."""
        var slot = Int(handle._slot)
        return slot < Self.capacity and handle._generation % 2 == 1 and self._generation[slot] == handle._generation

    def value(self, handle: TweenHandle) -> Optional[Float32]:
        """Current value, or `None` once the tween has ended."""
        if not self.is_alive(handle):
            return None
        var slot = Int(handle._slot)
        return self._tiles[slot // TILE_WIDTH].value[slot % TILE_WIDTH]

    def cancel(mut self, handle: TweenHandle) -> Bool:
        """Frees the tween without a completion event. Returns False for a stale handle."""
        if not self.is_alive(handle):
            return False
        self._release(Int(handle._slot))
        return True

    def tick(mut self, dt_s: Float32):
        """Advances every running tween. A step may cross several plays. A `dt_s` that is NaN or not positive does
        nothing."""
        if not dt_s > 0.0:
            return
        var dt = TileF32(min(dt_s, MAX_TICK_S))
        for i in range(self._used_tiles):
            ref tile = self._tiles[i]
            if not tile.running.reduce_or():
                continue
            var elapsed = tile.elapsed + tile.running.select(dt, TileF32(0.0))
            var crossed = max(floor(elapsed / tile.duration), TileF32(0.0))
            var done = tile.running & crossed.ge(tile.plays_left)
            # The last play stops at its end instead of wrapping.
            crossed = done.select(tile.plays_left - TileF32(1.0), crossed)
            tile.plays_left -= crossed
            tile.elapsed = crossed.fma(-tile.duration, elapsed)
            var half = crossed * TileF32(0.5)
            tile.backwards ^= tile.ping_pong & half.ne(floor(half))
            var t = done.select(TileF32(1.0), tile.elapsed / tile.duration)
            t = tile.backwards.select(TileF32(1.0) - t, t)
            var y = ease_tile(tile.ease, t)
            tile.value = y.eq(TileF32(1.0)).select(tile.end, y.fma(tile.end - tile.start, tile.start))
            if done.reduce_or():
                for lane in range(TILE_WIDTH):
                    if done[lane]:
                        self._finish(i * TILE_WIDTH + lane)

    def pop_event(mut self) -> Optional[TweenEvent]:
        """Oldest unread completion. Tweens that end in the same tick come in slot order."""
        if self._event_count == 0:
            return None
        var event = self._events[self._event_head]
        self._event_head = (self._event_head + 1) % Self.capacity
        self._event_count -= 1
        return event

    def _finish(mut self, slot: Int):
        if self._event_count == Self.capacity:
            _ = self.pop_event()
            self.dropped_events += 1
        self._events[(self._event_head + self._event_count) % Self.capacity] = TweenEvent(
            TweenHandle(UInt32(slot), self._generation[slot]),
            self._tag[slot],
            self._tiles[slot // TILE_WIDTH].value[slot % TILE_WIDTH],
        )
        self._event_count += 1
        self._release(slot)

    def _release(mut self, slot: Int):
        self._tiles[slot // TILE_WIDTH].running[slot % TILE_WIDTH] = False
        self._generation[slot] += 1
        self._free[self._free_count] = UInt32(slot)
        self._free_count += 1
