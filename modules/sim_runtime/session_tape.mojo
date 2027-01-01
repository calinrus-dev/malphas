"""The input of a Play session by tick: a host records it, and plays it again over the same scene."""

from abi.host import HostIoTable
from anim_runtime.skin_runtime import SkinRuntime
from ecs import World
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_memory import _copy_raw_bytes, _round_page_4k
from input import INPUT_EVENT_NONE, INPUT_EVENT_POINTER_DELTA, INPUT_EVENT_POINTER_MOV, InputActionMap, RawInputEvent, RecordedInput
from physics import PhysicsWorld
from scene.scene_state import scene_state_get
from .replay import (
    REPLAY_EVENT_BYTES, ReplayCheckpoint, ReplayHeader, ReplayStatus, ecs_world_state_hash_fnv64, replay_decode,
    replay_encode, replay_encoded_size, replay_verify_checkpoints, sim_state_hash,
)

comptime TAPE_MAX_BYTES: UInt64 = 4194304  # Of the file
comptime TAPE_CHECK_TICKS: UInt32 = 60
comptime _FRAME_RECORDS: Int = 128  # More than a frame adds: 64 events of the host and a few records of the tape
# Records that `InputActionMap` ignores. HUD: code = width | height << 16, (x, y) = its corner. The lowest bit of the kind
# says that the pointer is for the game.
comptime TAPE_VIEW: UInt32 = 0x100
comptime TAPE_DROP: UInt32 = 0x102  # The map forgot its input


enum TapeMode(TrivialRegisterPassable, Equatable):
    case idle
    case recording
    case recorded
    case replaying
    case replayed
    case diverged


@fieldwise_init
struct _Pages(ImplicitlyCopyable, Movable):
    """Pages of the host with records of 24 bytes."""
    var ptr: Optional[Pointer[NoneType, MutUntrackedOrigin]]
    var bytes: UInt64

    def grow(mut self, records: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
        """Makes room for `records`. Without memory the old pages stay."""
        var size = max(self.bytes, UInt64(65536))
        while size < UInt64(records) * UInt64(REPLAY_EVENT_BYTES): size *= 2
        if size == self.bytes and self.ptr: return True
        var pages = alloc_fn(size, 64)
        if not pages: return False
        if self.ptr:
            _copy_raw_bytes(UInt64(Int(pages.value())), UInt64(Int(self.ptr.value())), Int(self.bytes))
            free_fn(self.ptr.value(), self.bytes)
        self = Self(pages, size)
        return True


@fieldwise_init
struct SessionTape(Movable):
    """Records what each tick reads from its host, or gives it back. It counts the ticks itself, because those of `SimClock`
    start again in each scene. `release` keeps the numbers of a tape that ended."""
    var mode: TapeMode
    var ticks: UInt32  # That have run
    var checked: Bool  # A replay compares its state hashes
    var mismatch: UInt32  # Ticks that had run when a hash differed, or 0
    var view: RawInputEvent  # Last `TAPE_VIEW`
    var header: ReplayHeader
    var _events: _Pages
    var _checks: _Pages
    var _event_count: Int
    var _check_count: Int
    var _next: Int  # Event to replay
    var _modifiers: UInt32  # Of the last record
    var _drops: Int  # `TAPE_DROP` records at the end of the tape
    var _motion: UInt32  # Kind of the last record if another motion can join it, or `INPUT_EVENT_NONE`
    var _from: SIMD[DType.float32, 4]  # Origin of that motion, and delta of the map before it

    def __init__(out self):
        var none = RawInputEvent(0, 0, 0.0, 0.0)
        self = Self(TapeMode.idle, 0, False, 0, none, ReplayHeader.empty(), _Pages(None, 0), _Pages(None, 0), 0, 0, 0, 0, 0, 0, 0.0)
        self.header.checkpoint_interval = TAPE_CHECK_TICKS

    def active(self) -> Bool:
        return self.mode == TapeMode.recording or self.mode == TapeMode.replaying

    def over(self) -> Bool:
        """A replay has run its last tick, or differs."""
        return self.mode == TapeMode.replaying and (self.mismatch != 0 or self.ticks == self.header.tick_count)

    def size(self) -> Int:
        """Bytes of the file."""
        return replay_encoded_size(self._event_count, self._check_count)

    def release(mut self, free_fn: FreePagesFn):
        if self._events.ptr: free_fn(self._events.ptr.value(), self._events.bytes)
        self._events = _Pages(None, 0)
        if self._checks.ptr: free_fn(self._checks.ptr.value(), self._checks.bytes)
        self._checks = _Pages(None, 0)

    def make_room(mut self, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
        """Before a recording starts, and before each of its frames. False when the file would exceed 4 MiB or the memory is
        full: the host then calls `finish`, while the world is that of the last tick."""
        var events = self._event_count + _FRAME_RECORDS; var checks = self._check_count + 1
        if UInt64(replay_encoded_size(events, checks)) > TAPE_MAX_BYTES: return False
        return self._events.grow(events, alloc_fn, free_fn) and self._checks.grow(checks, alloc_fn, free_fn)

    def begin(mut self, world: World) -> Bool:
        """Call it before the first tick. A recording keeps the hash of `world`. False for a replay that compares its hashes
        and was recorded from another world."""
        # The first tick can move the components of a project to newer types, which Stop keeps. Later hashes cover them.
        var hash = ecs_world_state_hash_fnv64(world, engine_only=True)
        if self.mode == TapeMode.recording: self.header.initial_hash = hash
        return not self.checked or self.header.initial_hash == hash

    def ingest(mut self, mut keys: InputActionMap, modifiers: UInt32, events: Pointer[RawInputEvent, _], count: Int):
        """Gives the map the events of a live frame, after `SimClock.open_input`, and records them. A motion joins the one
        before it if that leaves the map the same to the last bit."""
        for i in range(count):
            var event = events[unsafe_offset=i]; var joined = event
            var start = SIMD[DType.float32, 4](keys.mouse_x, keys.mouse_y, keys.mouse_dx, keys.mouse_dy)
            var delta = event.kind == INPUT_EVENT_POINTER_DELTA
            # The first position after a release gives no delta, so the next one cannot replace it.
            var moves = delta or (event.kind == INPUT_EVENT_POINTER_MOV and keys.pointer_valid != 0)
            keys.push_event(event.kind, event.code, event.x, event.y)
            if self.mode != TapeMode.recording: continue
            if moves and event.kind == self._motion and modifiers == self._modifiers:
                ref last = self._event(self._event_count - 1)[].event
                if delta:
                    joined.x += last.x; joined.y += last.y
                var dx = self._from[2] + (joined.x - self._from[0]); var dy = self._from[3] + (joined.y - self._from[1])
                if dx == keys.mouse_dx and dy == keys.mouse_dy:
                    last = joined
                    continue
            self._append(event, modifiers)
            if moves:
                self._motion = event.kind
                self._from = SIMD[DType.float32, 4](0.0, 0.0, start[2], start[3]) if delta else start
        if self.mode == TapeMode.recording and modifiers != self._modifiers:
            self._append(RawInputEvent(INPUT_EVENT_NONE, 0, 0.0, 0.0), modifiers)

    def drop(mut self):
        """Records that the host calls `SimClock.drop_input`. A third call in a row changes nothing in the map."""
        if self.mode != TapeMode.recording or self._drops == 2: return
        var drops = self._drops + 1
        self._append(RawInputEvent(TAPE_DROP, 0, 0.0, 0.0), self._modifiers)
        self._drops = drops

    def see(mut self, view: RawInputEvent):
        """Records the HUD and the owner of the pointer, if they changed."""
        var last = self.view
        if view.kind == last.kind and view.code == last.code and view.x == last.x and view.y == last.y: return
        self.view = view; self._append(view, self._modifiers)

    def next_input(mut self) -> Optional[RecordedInput]:
        """The next event of this tick, with `TAPE_DROP` among them. It keeps `view` up to date."""
        while self._next < self._event_count and self._event(self._next)[].tick == self.ticks:
            var input = self._event(self._next)[]
            self._next += 1
            if input.event.kind & ~1 != TAPE_VIEW: return input
            self.view = input.event
        return None

    def end_tick(mut self, world: World, physics: PhysicsWorld, skin: SkinRuntime, tick: UInt64) -> Bool:
        """Call it after each tick, with the ticks of its scene. False after the last one of a replay."""
        if not self.active(): return True
        self.ticks += 1
        self._motion = INPUT_EVENT_NONE; self._drops = 0
        if self.ticks % TAPE_CHECK_TICKS == 0 and (self.checked or self.mode == TapeMode.recording):
            var hash = sim_state_hash(world, physics, skin, tick)
            var now = ReplayCheckpoint(self.ticks, UInt32(world.entity_count()), hash, scene_state_get(world).sim_time, 0)
            var slot = self._check(Int(self.ticks // TAPE_CHECK_TICKS) - 1)
            if self.mode == TapeMode.recording:
                slot[] = now; self._check_count += 1
            else:
                var ran = Span(unsafe_ptr=Pointer(to=now), length=1)
                _ = replay_verify_checkpoints(Span(unsafe_ptr=slot, length=1), ran, self.mismatch)
        return not self.over()

    def finish(mut self, state_hash: UInt64):
        """Ends the tape, without input that no tick has read. `state_hash` is that of the world that the last tick left."""
        if self.mode == TapeMode.recording:
            while self._event_count > 0 and self._event(self._event_count - 1)[].tick == self.ticks: self._event_count -= 1
            self.header.tick_count = self.ticks; self.header.final_hash = state_hash
            self.mode = TapeMode.recorded
        elif self.over() and self.checked and (self.mismatch != 0 or state_hash != self.header.final_hash):
            self.mismatch = self.ticks; self.mode = TapeMode.diverged
        else:
            self.mode = TapeMode.replayed if self.over() else TapeMode.idle

    def save(self, io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
        """Writes the file of a finished recording, in place of an older one."""
        var bytes = _round_page_4k(UInt64(self.size())); var written = 0
        var pages = alloc_fn(bytes, 64)
        if not pages: return False
        var file = Span(unsafe_ptr=pages.value().unsafe_bitcast[UInt8](), length=self.size())
        var events = Span(unsafe_ptr=self._event(0), length=self._event_count)
        _ = replay_encode(self.header, events, Span(unsafe_ptr=self._check(0), length=self._check_count), file, written)
        var done = io.write_file(path, file) == 0
        free_fn(pages.value(), bytes)
        return done

    def load(
        mut self, io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin], check: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    ) -> StaticString:
        """Gets ready to replay a file. Returns why it cannot."""
        var size = io.file_size(path); var got = UInt64(0)
        if size == 0: return "No recording with this name in the project folder"
        if size > TAPE_MAX_BYTES: return "The recording is over 4 MiB"
        var pages = alloc_fn(_round_page_4k(size), 64)
        if not pages: return "Out of memory for the recording"
        var file = Span(unsafe_ptr=pages.value().unsafe_bitcast[UInt8](), length=Int(size))
        var problem: StaticString = "The recording could not be read"
        if io.read_file(path, file, got) == 0 and got == size: problem = self.decode(file, check, alloc_fn, free_fn)
        free_fn(pages.value(), _round_page_4k(size))
        return problem

    def decode(mut self, file: Span[UInt8, _], check: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> StaticString:
        """`load` for the bytes of a file. It allocates nothing for a file that is damaged or of another version."""
        var no_events = Span[RecordedInput, MutUntrackedOrigin](); var no_checks = Span[ReplayCheckpoint, MutUntrackedOrigin]()
        var status = replay_decode(file, self.header, no_events, no_checks)  # Only checks the file and reads its counts.
        if status == ReplayStatus.err_version: return "The recording is of another Malphas version"
        var head = self.header; var events = Int(head.event_count); var checks = Int(head.checkpoint_count)
        var sound = (status == ReplayStatus.ok or status == ReplayStatus.err_overflow) and UInt64(len(file)) <= TAPE_MAX_BYTES
        sound = sound and head.checkpoint_interval == TAPE_CHECK_TICKS and head.fixed_dt == ReplayHeader.empty().fixed_dt
        if not sound or head.checkpoint_count != head.tick_count // TAPE_CHECK_TICKS: return "The recording is damaged"
        if not self._events.grow(events, alloc_fn, free_fn) or not self._checks.grow(checks, alloc_fn, free_fn):
            return "Out of memory for the recording"
        var into = Span(unsafe_ptr=self._event(0), length=events)
        _ = replay_decode(file, self.header, into, Span(unsafe_ptr=self._check(0), length=checks))
        for i in range(checks):
            if self._check(i)[].tick != UInt32(i + 1) * TAPE_CHECK_TICKS: return "The recording is damaged"
        var tick = UInt32(0)
        for i in range(events):
            var input = into[i]; var x = input.event.x; var y = input.event.y
            var fits = abs(x) < 1e9 and abs(y) < 1e9  # Not NaN either
            if input.event.kind & ~1 == TAPE_VIEW: fits = 0.0 <= x < 65536.0 and 0.0 <= y < 65536.0
            if not fits or input.tick < tick or input.tick >= head.tick_count: return "The recording is damaged"
            tick = input.tick
        self._event_count = events; self._check_count = checks
        self.checked = check; self.mode = TapeMode.replaying
        return ""

    def _event(self, i: Int) -> Pointer[RecordedInput, MutUntrackedOrigin]:
        return self._events.ptr.value().unsafe_bitcast[RecordedInput]().unsafe_offset(i)

    def _check(self, i: Int) -> Pointer[ReplayCheckpoint, MutUntrackedOrigin]:
        return self._checks.ptr.value().unsafe_bitcast[ReplayCheckpoint]().unsafe_offset(i)

    def _append(mut self, event: RawInputEvent, modifiers: UInt32):
        """`make_room` has made the room."""
        self._event(self._event_count)[] = RecordedInput(self.ticks, modifiers, event)
        self._event_count += 1; self._modifiers = modifiers
        self._motion = INPUT_EVENT_NONE; self._drops = 0
