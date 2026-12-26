"""Fixed-capacity tween pool, timeline and time-scale controller. Nothing here allocates."""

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

    def total_s(self) -> Float32:
        """Delay and every play. Infinite with `REPEAT_FOREVER`."""
        return max(self.duration_s, MIN_TWEEN_S).fma(self.plays(), self.delay_s)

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


struct TweenPool[capacity: Int](Movable, Sized):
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
        """Whether the tween is running, delayed or paused."""
        var slot = Int(handle._slot)
        return slot < Self.capacity and handle._generation % 2 == 1 and self._generation[slot] == handle._generation

    def value(self, handle: TweenHandle) -> Optional[Float32]:
        """Current value, or `None` once the tween has ended."""
        if not self.is_alive(handle):
            return None
        var slot = Int(handle._slot)
        return self._tiles[slot // TILE_WIDTH].value[slot % TILE_WIDTH]

    def pause(mut self, handle: TweenHandle) -> Bool:
        return self._set_running(handle, False)

    def resume(mut self, handle: TweenHandle) -> Bool:
        return self._set_running(handle, True)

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

    def _set_running(mut self, handle: TweenHandle, running: Bool) -> Bool:
        if not self.is_alive(handle):
            return False
        var slot = Int(handle._slot)
        self._tiles[slot // TILE_WIDTH].running[slot % TILE_WIDTH] = running
        return True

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


struct Timeline(TrivialRegisterPassable):
    """Lays tweens out in time by setting their delays. Build it between two ticks of the pool.

        var intro = Timeline()
        _ = intro.append(pool, TweenDesc(0.0, 1.0, 0.3))
        _ = intro.join(pool, TweenDesc(8.0, 0.0, 0.3))
        _ = intro.append(pool, TweenDesc(1.0, 0.0, 0.2), gap_s=1.5)
    """

    var _group_start_s: Float32
    var end_s: Float32
    """When the last tween ends. Infinite after a `REPEAT_FOREVER` tween, and later appends then fail."""

    def __init__(out self, start_s: Float32 = 0.0):
        self._group_start_s = start_s
        self.end_s = start_s

    def append[capacity: Int](
        mut self, mut pool: TweenPool[capacity], desc: TweenDesc, gap_s: Float32 = 0.0
    ) -> TweenHandle:
        """Starts `desc` `gap_s` after everything so far. A negative gap overlaps."""
        if not isfinite(gap_s):
            return TweenHandle.INVALID
        self._group_start_s = max(self.end_s + gap_s, Float32(0.0))
        return self.join(pool, desc)

    def join[capacity: Int](mut self, mut pool: TweenPool[capacity], desc: TweenDesc) -> TweenHandle:
        """Starts `desc` together with the last appended tween."""
        var placed = desc
        placed.delay_s += self._group_start_s
        var handle = pool.play(placed)
        if handle.is_valid():
            self.end_s = max(self.end_s, placed.total_s())
        return handle


@always_inline
def _ramp(start: Float32, end: Float32, u: Float32) -> Float32:
    """Smoothstep from `start` to `end` for `u` in `[0, 1]`."""
    return (u * u * Float32(-2.0).fma(u, 3.0)).fma(end - start, start)


@always_inline
def _add_ramp_area(area: Float32, start: Float32, end: Float32, length_s: Float32, t: Float32) -> Float32:
    """Adds the integral over `[0, t]` of a `_ramp` that takes `length_s`."""
    if length_s <= 0.0:
        return area
    var u = min(max(t / length_s, Float32(0.0)), Float32(1.0))
    var eased = u * u * u * Float32(-0.5).fma(u, 1.0)
    return length_s.fma(eased.fma(end - start, start * u), area)


struct TimeScaleController(TrivialRegisterPassable):
    """Turns real time into game time, with hit stops and slow motion.

    `advance` integrates the scale in closed form, so the frame rate changes game time only by rounding. A hit stop
    freezes the slow motion under it as well.
    """

    var _freeze_s: Float32
    var _clock_s: Float32
    var _from: Float32
    var _slow: Float32
    var _ramp_in_s: Float32
    var _hold_s: Float32
    var _ramp_out_s: Float32

    def __init__(out self):
        self._freeze_s = 0.0
        self._clock_s = 0.0
        self._from = 1.0
        self._slow = 1.0
        self._ramp_in_s = 0.0
        self._hold_s = 0.0
        self._ramp_out_s = 0.0

    def hit_stop(mut self, duration_s: Float32):
        """Freezes game time. Overlapping stops do not add up: the longer one wins."""
        if isfinite(duration_s):
            self._freeze_s = max(self._freeze_s, duration_s)

    def slow_motion(mut self, scale: Float32, ramp_in_s: Float32, hold_s: Float32, ramp_out_s: Float32) -> Bool:
        """Ramps from the current scale to `scale`, holds it, and ramps back to 1. Returns False and changes nothing if
        an argument is negative or not finite."""
        if not (isfinite(scale + ramp_in_s + hold_s + ramp_out_s) and min(scale, ramp_in_s, hold_s, ramp_out_s) >= 0.0):
            return False
        self._from = self._running_scale()
        self._slow = scale
        self._ramp_in_s = ramp_in_s
        self._hold_s = hold_s
        self._ramp_out_s = ramp_out_s
        self._clock_s = 0.0
        return True

    def scale(self) -> Float32:
        """Scale right now: 0 during a hit stop."""
        return 0.0 if self._freeze_s > 0.0 else self._running_scale()

    def advance(mut self, real_dt_s: Float32) -> Float32:
        """Game seconds in the next `real_dt_s` seconds. NaN, infinite or non-positive steps give 0."""
        if not (isfinite(real_dt_s) and real_dt_s > 0.0):
            return 0.0
        var frozen = min(self._freeze_s, real_dt_s)
        self._freeze_s -= frozen
        var step = real_dt_s - frozen
        var tail = self._clock_s + step - self._total_s()
        if tail >= step:
            return step
        var before = self._slow_area()
        self._clock_s += step
        # Rounding must not run the game backwards.
        return max(self._slow_area() - before, Float32(0.0)) + max(tail, Float32(0.0))

    def _total_s(self) -> Float32:
        return self._ramp_in_s + self._hold_s + self._ramp_out_s

    def _running_scale(self) -> Float32:
        var t = self._clock_s
        if t >= self._total_s():
            return 1.0
        if t < self._ramp_in_s:
            return _ramp(self._from, self._slow, t / self._ramp_in_s)
        t -= self._ramp_in_s + self._hold_s
        return _ramp(self._slow, 1.0, t / self._ramp_out_s) if t > 0.0 else self._slow

    def _slow_area(self) -> Float32:
        """Game time from the start of the slow motion to `_clock_s`, up to its end."""
        var after_in = self._clock_s - self._ramp_in_s
        var held = self._slow * min(max(after_in, Float32(0.0)), self._hold_s)
        var area = _add_ramp_area(held, self._from, self._slow, self._ramp_in_s, self._clock_s)
        return _add_ramp_area(area, self._slow, 1.0, self._ramp_out_s, after_in - self._hold_s)
