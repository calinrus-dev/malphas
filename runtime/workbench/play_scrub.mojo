"""Timeline of exact ECS snapshots for scrubbing the transient Play world, and local preview clients.

The timeline only reads and writes the `World` passed by the caller. Pass the Play sandbox, never the
authored world. A snapshot holds entities, components and relations. World resources (`SceneState`) and
the physics world are outside it: after a seek the caller applies `PlayScrubFrame.sim_time_s` and
rebuilds its bodies.
"""

from std.memory import OpaquePointer
from std.sys import size_of
from abi.host import AllocPagesFn, FreePagesFn
from ecs import World
from sim_runtime.replay import ecs_world_state_hash_fnv64
from vfs.scene_fmt import MsceneCamera

comptime SCRUB_ALIGN: Int = 64
comptime MAX_PREVIEW_CLIENTS: Int = 8


enum ScrubMode(Copyable, Movable, Equatable):
    """Where the Play world stands relative to the recorded history."""
    case live
    case paused_inspect  # Held on the newest frame.
    case scrubbing       # Held on an older frame.


enum ScrubStatus(Copyable, Movable, Equatable):
    case ok
    case empty
    case out_of_range
    case buffer_full
    case snapshot_error


@fieldwise_init
struct PlayScrubFrame(TrivialRegisterPassable):
    """One recorded tick. `offset` and `byte_len` locate its snapshot in the byte arena."""
    var tick: UInt64
    var sim_time_s: Float64
    var state_hash: UInt64
    var offset: Int
    var byte_len: Int


@always_inline
def _align_up(n: Int) -> Int:
    return (n + SCRUB_ALIGN - 1) & ~(SCRUB_ALIGN - 1)


struct PlayScrubTimeline(Movable):
    """Bounded history in one PAL block: byte arena, staging area, frame index.

    Each snapshot is contiguous in the arena, and the oldest frames leave first. A snapshot is
    staged before anything is evicted, so a failed capture keeps the whole history. The block
    holds `max_bytes` twice: once for the arena and once for staging.
    """

    var _arena: Pointer[UInt8, MutUntrackedOrigin]
    var _staging: Pointer[UInt8, MutUntrackedOrigin]
    var _frames: Pointer[PlayScrubFrame, MutUntrackedOrigin]
    var _free: FreePagesFn
    var _block_bytes: UInt64
    var _max_bytes: Int
    var _max_frames: Int
    var _first: Int
    var _count: Int
    var _cursor: Int
    var _mode: ScrubMode

    def __init__(
        out self, block: OpaquePointer[MutUntrackedOrigin], block_bytes: Int, free_fn: FreePagesFn,
        max_bytes: Int, max_frames: Int,
    ):
        self._arena = block.unsafe_bitcast[UInt8]()
        self._staging = self._arena.unsafe_offset(max_bytes)
        self._frames = self._staging.unsafe_offset(max_bytes).unsafe_bitcast[PlayScrubFrame]()
        self._free = free_fn
        self._block_bytes = UInt64(block_bytes)
        self._max_bytes = max_bytes
        self._max_frames = max_frames
        self._first = 0
        self._count = 0
        self._cursor = 0
        self._mode = ScrubMode.live

    @staticmethod
    def create(alloc_fn: AllocPagesFn, free_fn: FreePagesFn, max_bytes: Int, max_frames: Int) -> Optional[Self]:
        """Reserves the history once. `max_bytes` rounds down to 64. None on a bad budget or out of memory."""
        var arena_bytes = max_bytes & ~(SCRUB_ALIGN - 1)
        guard arena_bytes > 0 and max_frames > 0 else:
            return None
        var block_bytes = arena_bytes * 2 + _align_up(max_frames * size_of[PlayScrubFrame]())
        var block = alloc_fn(UInt64(block_bytes), UInt32(SCRUB_ALIGN))
        guard block else:
            return None
        return Self(block.value(), block_bytes, free_fn, arena_bytes, max_frames)

    def __deinit__(deinit self):
        self._free(self._arena.unsafe_bitcast[NoneType](), self._block_bytes)

    @always_inline
    def frame_count(self) -> Int:
        return self._count

    @always_inline
    def cursor(self) -> Int:
        """Index of the frame the Play world holds, from 0 for the oldest."""
        return self._cursor

    @always_inline
    def mode(self) -> ScrubMode:
        return self._mode.copy()

    @always_inline
    def _slot(self, idx: Int) -> Int:
        return (self._first + idx) % self._max_frames

    @always_inline
    def _at(self, idx: Int) -> PlayScrubFrame:
        return self._frames[unsafe_offset=self._slot(idx)]

    def frame(self, idx: Int) -> Optional[PlayScrubFrame]:
        guard idx >= 0 and idx < self._count else:
            return None
        return self._at(idx)

    def find_tick(self, tick: UInt64) -> Optional[Int]:
        """Index of the frame recorded at exactly `tick`."""
        var lo = 0
        var hi = self._count
        while lo < hi:
            var mid = (lo + hi) // 2
            if self._at(mid).tick < tick:
                lo = mid + 1
            else:
                hi = mid
        if lo < self._count and self._at(lo).tick == tick:
            return lo
        return None

    def clear(mut self):
        self._first = 0
        self._count = 0
        self._cursor = 0
        self._mode = ScrubMode.live

    def pause(mut self):
        """Holds the newest frame. Does nothing while already held."""
        if self._mode == ScrubMode.live:
            self._mode = ScrubMode.paused_inspect

    def _evict_oldest(mut self):
        self._first = self._slot(1)
        self._count -= 1

    def _reserve(mut self, byte_len: Int) -> Int:
        """Evicts the oldest frames until `byte_len <= _max_bytes` contiguous bytes are free."""
        while self._count > 0:
            var head = self._at(0).offset
            var newest = self._at(self._count - 1)
            var tail = _align_up(newest.offset + newest.byte_len)
            if newest.offset >= head:
                if byte_len <= self._max_bytes - tail:
                    return tail
                if byte_len <= head:
                    return 0
            elif byte_len <= head - tail:
                return tail
            self._evict_oldest()
        return 0

    def record_world(mut self, world: World, tick: UInt64, sim_time_s: Float64) -> ScrubStatus:
        """Appends the state of `world` after `tick`.

        Ticks must increase. Returns `out_of_range` for an older tick, or while the cursor is on an older
        frame: call `resume_from_cursor` first. Returns `buffer_full` if the snapshot alone exceeds `max_bytes`.
        """
        if self._count > 0 and (self._cursor != self._count - 1 or tick <= self._at(self._cursor).tick):
            return ScrubStatus.out_of_range
        var staging = Span[UInt8, MutUntrackedOrigin](unsafe_ptr=self._staging, length=self._max_bytes)
        var byte_len = world.save_snapshot(staging, exact_handles=True)
        if byte_len == 0:
            return ScrubStatus.buffer_full
        if self._count == self._max_frames:
            self._evict_oldest()
        var offset = self._reserve(byte_len)
        for i in range(byte_len):
            self._arena[unsafe_offset=offset + i] = self._staging[unsafe_offset=i]
        self._frames[unsafe_offset=self._slot(self._count)] = PlayScrubFrame(
            tick, sim_time_s, ecs_world_state_hash_fnv64(world.raw()), offset, byte_len,
        )
        self._count += 1
        self._cursor = self._count - 1
        return ScrubStatus.ok

    def _load(self, idx: Int, mut target_world: World) -> ScrubStatus:
        if self._count == 0:
            return ScrubStatus.empty
        if idx < 0 or idx >= self._count:
            return ScrubStatus.out_of_range
        var frame = self._at(idx)
        var bytes = Span[UInt8, MutUntrackedOrigin](
            unsafe_ptr=self._arena.unsafe_offset(frame.offset), length=frame.byte_len,
        )
        try:
            _ = target_world.load_snapshot(bytes)
        except:
            return ScrubStatus.snapshot_error
        if ecs_world_state_hash_fnv64(target_world.raw()) != frame.state_hash:
            return ScrubStatus.snapshot_error
        return ScrubStatus.ok

    def load_tick(self, tick: UInt64, mut preview_world: World) -> ScrubStatus:
        """Loads a frame into a preview client's own world. The cursor and the mode stay."""
        var idx = self.find_tick(tick)
        return self._load(idx.value() if idx else self._count, preview_world)

    def seek_index(mut self, idx: Int, mut target_world: World) -> ScrubStatus:
        """Loads frame `idx` into the Play world and checks its state hash.

        The cursor moves only on `ok`. After `snapshot_error` the world may be incomplete: seek again or stop Play.
        """
        var status = self._load(idx, target_world)
        if status == ScrubStatus.ok:
            self._cursor = idx
            self._mode = ScrubMode.paused_inspect if idx == self._count - 1 else ScrubMode.scrubbing
        return status

    def seek_tick(mut self, target_tick: UInt64, mut target_world: World) -> ScrubStatus:
        var idx = self.find_tick(target_tick)
        return self.seek_index(idx.value() if idx else self._count, target_world)

    def step_frame(mut self, delta: Int, mut target_world: World) -> ScrubStatus:
        """Moves the cursor by `delta` frames. A step past either end returns `out_of_range`."""
        return self.seek_index(self._cursor + delta, target_world)

    def resume_from_cursor(mut self):
        """Drops every frame after the cursor and goes live, so the next record starts a new branch."""
        if self._count > 0:
            self._count = self._cursor + 1
        self._mode = ScrubMode.live


@fieldwise_init
struct PreviewClientSlot(TrivialRegisterPassable):
    var camera: MsceneCamera
    var sync_tick: UInt64
    var state_hash: UInt64
    var client_id: UInt32
    var active: Bool
    var muted: Bool
    var desync: Bool

    @staticmethod
    def empty() -> Self:
        return Self(MsceneCamera.default(), 0, 0, 0, False, False, False)


struct MultiClientPreviewTable(Copyable, Movable):
    """Up to eight local clients, each with its own camera and last reported tick."""

    var slots: Array[PreviewClientSlot, MAX_PREVIEW_CLIENTS]

    def __init__(out self):
        self.slots = Array[PreviewClientSlot, MAX_PREVIEW_CLIENTS](fill=PreviewClientSlot.empty())

    def find(self, client_id: UInt32) -> Optional[Int]:
        for i in range(MAX_PREVIEW_CLIENTS):
            if self.slots[i].active and self.slots[i].client_id == client_id:
                return i
        return None

    def register(mut self, client_id: UInt32, camera: MsceneCamera, joined: PlayScrubFrame) -> Optional[Int]:
        """Adds a client that starts from a recorded frame. None if the id is in use or the table is full."""
        if self.find(client_id):
            return None
        for i in range(MAX_PREVIEW_CLIENTS):
            if not self.slots[i].active:
                self.slots[i] = PreviewClientSlot(
                    camera, joined.tick, joined.state_hash, client_id, True, False, False,
                )
                return i
        return None

    def unregister(mut self, client_id: UInt32) -> Bool:
        var i = self.find(client_id)
        if not i:
            return False
        self.slots[i.value()] = PreviewClientSlot.empty()
        return True

    def set_camera(mut self, client_id: UInt32, camera: MsceneCamera) -> Bool:
        var i = self.find(client_id)
        if not i:
            return False
        self.slots[i.value()].camera = camera
        return True

    def set_muted(mut self, client_id: UInt32, muted: Bool) -> Bool:
        """A muted client keeps its slot and is still checked for desync."""
        var i = self.find(client_id)
        if not i:
            return False
        self.slots[i.value()].muted = muted
        return True

    def report_tick(mut self, client_id: UInt32, tick: UInt64, state_hash: UInt64) -> Bool:
        """Stores the last tick a client simulated and the hash of its world."""
        var i = self.find(client_id)
        if not i:
            return False
        self.slots[i.value()].sync_tick = tick
        self.slots[i.value()].state_hash = state_hash
        return True

    def detect_desync(mut self, timeline: PlayScrubTimeline) -> Int:
        """Updates every desync flag and returns how many clients diverge.

        A client is in sync only if the timeline holds its tick with the same hash. A tick that was
        evicted, or dropped by `resume_from_cursor`, cannot be confirmed and counts as a desync.
        """
        var diverged = 0
        for i in range(MAX_PREVIEW_CLIENTS):
            if not self.slots[i].active:
                continue
            var idx = timeline.find_tick(self.slots[i].sync_tick)
            var synced = Bool(idx) and timeline._at(idx.value()).state_hash == self.slots[i].state_hash
            self.slots[i].desync = not synced
            diverged += Int(not synced)
        return diverged
