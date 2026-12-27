# Budget-bounded page cache for chunked `.mpak` streaming.
#
# The cache tracks metadata only. `StreamPageHandle.slot` indexes a caller-owned
# frame, which the caller must not read unless the page is pinned. The caller
# performs the reads that `pop_io_request` hands out.

comptime _NIL: Int32 = -1


enum StreamPageState(TrivialRegisterPassable, Equatable):
    case free
    case pending_io
    case resident
    case pinned
    case error


enum StreamCacheStatus(TrivialRegisterPassable, Equatable):
    case ok
    case pending
    case budget_exhausted
    case slots_exhausted
    case stale_handle
    case invalid_state
    case invalid_size
    case truncated
    case invalidated

    @always_inline
    def is_ok(self) -> Bool:
        return self == StreamCacheStatus.ok


@fieldwise_init
struct StreamPageKey(TrivialRegisterPassable, Equatable):
    var pak_id: UInt32
    var chunk_index: UInt32

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self.pak_id == other.pak_id and self.chunk_index == other.chunk_index


@fieldwise_init
struct StreamPageHandle(TrivialRegisterPassable, Equatable):
    """Generation 0 is never issued, so `invalid()` matches no page."""
    var slot: UInt32
    var generation: UInt32

    @staticmethod
    @always_inline
    def invalid() -> Self:
        return Self(0, 0)

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self.slot == other.slot and self.generation == other.generation


@fieldwise_init
struct StreamIoRequest(TrivialRegisterPassable):
    var key: StreamPageKey
    var handle: StreamPageHandle
    var byte_size: UInt64


@fieldwise_init
struct StreamPage(TrivialRegisterPassable):
    var key: StreamPageKey
    var byte_size: UInt64
    var generation: UInt32
    var pin_count: UInt32
    # Links for the one list that owns the slot: free, I/O queue or LRU.
    var prev: Int32
    var next: Int32
    var hash_next: Int32
    var state: StreamPageState
    # The read was handed out by `pop_io_request` and the frame is in use.
    var io_issued: Bool
    # `evict_pak` removed the key; the slot is released once its user is done.
    var detached: Bool

    @staticmethod
    @always_inline
    def empty(generation: UInt32) -> Self:
        return Self(StreamPageKey(0, 0), 0, generation, 0, _NIL, _NIL, _NIL, StreamPageState.free, False, False)


@fieldwise_init
struct StreamSlotList(TrivialRegisterPassable):
    var head: Int32
    var tail: Int32

    @always_inline
    def push_front[n: Int](mut self, mut pages: Array[StreamPage, n], slot: Int32):
        pages[Int(slot)].prev = _NIL
        pages[Int(slot)].next = self.head
        if self.head == _NIL:
            self.tail = slot
        else:
            pages[Int(self.head)].prev = slot
        self.head = slot

    @always_inline
    def push_back[n: Int](mut self, mut pages: Array[StreamPage, n], slot: Int32):
        pages[Int(slot)].prev = self.tail
        pages[Int(slot)].next = _NIL
        if self.tail == _NIL:
            self.head = slot
        else:
            pages[Int(self.tail)].next = slot
        self.tail = slot

    @always_inline
    def remove[n: Int](mut self, mut pages: Array[StreamPage, n], slot: Int32):
        var prev = pages[Int(slot)].prev
        var next = pages[Int(slot)].next
        if prev == _NIL:
            self.head = next
        else:
            pages[Int(prev)].next = next
        if next == _NIL:
            self.tail = prev
        else:
            pages[Int(next)].prev = prev
        pages[Int(slot)].prev = _NIL
        pages[Int(slot)].next = _NIL


struct PakStreamCache[max_pages: Int](Movable):
    """Fixed-capacity page table with LRU eviction and no heap allocation.

    `resident_bytes` includes pinned pages. In-flight and queued reads reserve
    `pending_bytes`, so `resident_bytes + pending_bytes <= budget_bytes` always
    holds and a completed read never lacks room.
    """
    var pages: Array[StreamPage, Self.max_pages]
    var buckets: Array[Int32, Self.max_pages]
    var free_slots: StreamSlotList
    var io_queue: StreamSlotList
    # Unpinned resident and error pages, most recently used first.
    var lru: StreamSlotList
    var budget_bytes: UInt64
    var resident_bytes: UInt64
    var pinned_bytes: UInt64
    var pending_bytes: UInt64
    # Every sized request counts as one hit or one miss. A request that joins a
    # pending read or is refused for lack of room is a miss.
    var hits: UInt64
    var misses: UInt64
    # Resident pages discarded, by pressure or by `evict_pak`.
    var evictions: UInt64
    var io_failures: UInt64

    def __init__(out self, budget_bytes: UInt64):
        comptime assert Self.max_pages > 0 and Self.max_pages <= 0x7FFFFFFF, "max_pages must fit a positive Int32"
        self.pages = Array[StreamPage, Self.max_pages](fill=StreamPage.empty(1))
        self.buckets = Array[Int32, Self.max_pages](fill=_NIL)
        self.free_slots = StreamSlotList(_NIL, _NIL)
        self.io_queue = StreamSlotList(_NIL, _NIL)
        self.lru = StreamSlotList(_NIL, _NIL)
        self.budget_bytes = budget_bytes
        self.resident_bytes = 0
        self.pinned_bytes = 0
        self.pending_bytes = 0
        self.hits = 0
        self.misses = 0
        self.evictions = 0
        self.io_failures = 0
        for i in range(Self.max_pages):
            self.free_slots.push_back(self.pages, Int32(i))

    def page_state(self, handle: StreamPageHandle) -> StreamPageState:
        """Returns `free` for a stale handle."""
        if not self.is_valid(handle):
            return StreamPageState.free
        return self.pages[Int(handle.slot)].state

    @always_inline
    def is_valid(self, handle: StreamPageHandle) -> Bool:
        if handle.slot >= UInt32(Self.max_pages):
            return False
        var page = self.pages[Int(handle.slot)]
        return page.state != StreamPageState.free and page.generation == handle.generation

    def request_page(
        mut self, key: StreamPageKey, byte_size: UInt64, mut out_handle: StreamPageHandle,
    ) -> StreamCacheStatus:
        """Returns `ok` for a resident page, or `pending` once a read is queued.

        The request that queues the read fixes the page size; later requests
        for the same key join it. A page in `error` is read again under a new
        handle. A request refused for lack of room evicts nothing, except when
        the slots it evicts retire.
        """
        out_handle = StreamPageHandle.invalid()
        if byte_size == 0:
            return StreamCacheStatus.invalid_size
        var slot = self._find(key)
        if slot != _NIL:
            var page = self.pages[Int(slot)]
            if page.state == StreamPageState.error:
                self._release(slot)
            else:
                out_handle = StreamPageHandle(UInt32(slot), page.generation)
                if page.state == StreamPageState.pending_io:
                    self.misses += 1
                    return StreamCacheStatus.pending
                self.hits += 1
                if page.state == StreamPageState.resident:
                    self.lru.remove(self.pages, slot)
                    self.lru.push_front(self.pages, slot)
                return StreamCacheStatus.ok
        self.misses += 1

        if byte_size > self.budget_bytes - self.pinned_bytes - self.pending_bytes:
            return StreamCacheStatus.budget_exhausted
        if self.free_slots.head == _NIL and self.lru.tail == _NIL:
            return StreamCacheStatus.slots_exhausted
        while self.resident_bytes + self.pending_bytes > self.budget_bytes - byte_size:
            self._release(self.lru.tail)
        # Releasing a slot whose generation wraps retires it, so one eviction
        # may not be enough.
        while self.free_slots.head == _NIL:
            if self.lru.tail == _NIL:
                return StreamCacheStatus.slots_exhausted
            self._release(self.lru.tail)

        slot = self.free_slots.head
        self.free_slots.remove(self.pages, slot)
        var generation = self.pages[Int(slot)].generation
        var bucket = self._bucket(key)
        var page = StreamPage.empty(generation)
        page.key = key
        page.byte_size = byte_size
        page.state = StreamPageState.pending_io
        page.hash_next = self.buckets[bucket]
        self.pages[Int(slot)] = page
        self.buckets[bucket] = slot
        self.io_queue.push_back(self.pages, slot)
        self.pending_bytes += byte_size
        out_handle = StreamPageHandle(UInt32(slot), generation)
        return StreamCacheStatus.pending

    def pop_io_request(mut self) -> Optional[StreamIoRequest]:
        """Hands out the oldest queued read.

        The caller must finish it with `complete_page_io` or `fail_page_io`,
        even if `evict_pak` runs in between.
        """
        var slot = self.io_queue.head
        if slot == _NIL:
            return None
        self.io_queue.remove(self.pages, slot)
        self.pages[Int(slot)].io_issued = True
        var page = self.pages[Int(slot)]
        return StreamIoRequest(page.key, StreamPageHandle(UInt32(slot), page.generation), page.byte_size)

    def complete_page_io(mut self, handle: StreamPageHandle, bytes_read: UInt64) -> StreamCacheStatus:
        """Makes the page resident.

        A read of any other length than requested fails the page and returns
        `truncated`. Returns `invalidated` if `evict_pak` ran during the read.
        """
        var status = self._check_in_flight(handle)
        if not status.is_ok():
            return status
        var slot = Int32(handle.slot)
        var page = self.pages[Int(slot)]
        if page.detached:
            if bytes_read != page.byte_size:
                self.io_failures += 1
            self._release(slot)
            return StreamCacheStatus.invalidated
        if bytes_read != page.byte_size:
            _ = self.fail_page_io(handle)
            return StreamCacheStatus.truncated
        self.pending_bytes -= page.byte_size
        self.resident_bytes += page.byte_size
        self.pages[Int(slot)].state = StreamPageState.resident
        self.lru.push_front(self.pages, slot)
        return StreamCacheStatus.ok

    def fail_page_io(mut self, handle: StreamPageHandle) -> StreamCacheStatus:
        """Moves the page to `error`, which holds no bytes and is reclaimed first."""
        var status = self._check_in_flight(handle)
        if not status.is_ok():
            return status
        var slot = Int32(handle.slot)
        self.io_failures += 1
        if self.pages[Int(slot)].detached:
            self._release(slot)
            return StreamCacheStatus.invalidated
        self.pending_bytes -= self.pages[Int(slot)].byte_size
        self.pages[Int(slot)].byte_size = 0
        self.pages[Int(slot)].state = StreamPageState.error
        self.lru.push_back(self.pages, slot)
        return StreamCacheStatus.ok

    def pin(mut self, handle: StreamPageHandle) -> StreamCacheStatus:
        if not self.is_valid(handle):
            return StreamCacheStatus.stale_handle
        var slot = Int32(handle.slot)
        var page = self.pages[Int(slot)]
        if page.state == StreamPageState.resident:
            self.lru.remove(self.pages, slot)
            self.pages[Int(slot)].state = StreamPageState.pinned
            self.pinned_bytes += page.byte_size
        elif page.state != StreamPageState.pinned or page.pin_count == UInt32.max:
            return StreamCacheStatus.invalid_state
        self.pages[Int(slot)].pin_count += 1
        return StreamCacheStatus.ok

    def unpin(mut self, handle: StreamPageHandle) -> StreamCacheStatus:
        """The last unpin makes the page most recently used."""
        if not self.is_valid(handle):
            return StreamCacheStatus.stale_handle
        var slot = Int32(handle.slot)
        if self.pages[Int(slot)].state != StreamPageState.pinned:
            return StreamCacheStatus.invalid_state
        self.pages[Int(slot)].pin_count -= 1
        var page = self.pages[Int(slot)]
        if page.pin_count != 0:
            return StreamCacheStatus.ok
        self.pinned_bytes -= page.byte_size
        self.pages[Int(slot)].state = StreamPageState.resident
        self.lru.push_front(self.pages, slot)
        if page.detached:
            self._release(slot)
        return StreamCacheStatus.ok

    def evict_pak(mut self, pak_id: UInt32) -> Int:
        """Invalidates every page of a reloaded pak and returns how many.

        Unpinned pages and queued reads are released now. Pinned pages stay
        readable through their handles until the last unpin, and issued reads
        keep their frame until they finish. New requests never match either.
        """
        var count = 0
        for i in range(Self.max_pages):
            var page = self.pages[i]
            if page.state == StreamPageState.free or page.detached or page.key.pak_id != pak_id:
                continue
            count += 1
            if page.state == StreamPageState.pinned or (page.state == StreamPageState.pending_io and page.io_issued):
                self._unhash(Int32(i))
                self.pages[i].detached = True
            else:
                self._release(Int32(i))
        return count

    def _check_in_flight(self, handle: StreamPageHandle) -> StreamCacheStatus:
        if not self.is_valid(handle):
            return StreamCacheStatus.stale_handle
        var page = self.pages[Int(handle.slot)]
        if page.state != StreamPageState.pending_io or not page.io_issued:
            return StreamCacheStatus.invalid_state
        return StreamCacheStatus.ok

    @always_inline
    def _bucket(self, key: StreamPageKey) -> Int:
        var h = (UInt64(key.pak_id) << 32) | UInt64(key.chunk_index)
        h = (h ^ (h >> 33)) * 0xFF51AFD7ED558CCD
        return Int((h ^ (h >> 33)) % UInt64(Self.max_pages))

    def _find(self, key: StreamPageKey) -> Int32:
        var slot = self.buckets[self._bucket(key)]
        while slot != _NIL and self.pages[Int(slot)].key != key:
            slot = self.pages[Int(slot)].hash_next
        return slot

    def _unhash(mut self, slot: Int32):
        var bucket = self._bucket(self.pages[Int(slot)].key)
        var after = self.pages[Int(slot)].hash_next
        if self.buckets[bucket] == slot:
            self.buckets[bucket] = after
            return
        var cursor = self.buckets[bucket]
        while self.pages[Int(cursor)].hash_next != slot:
            cursor = self.pages[Int(cursor)].hash_next
        self.pages[Int(cursor)].hash_next = after

    def _release(mut self, slot: Int32):
        """Frees an unpinned page, or retires its slot when the generation wraps."""
        var page = self.pages[Int(slot)]
        if page.state == StreamPageState.pending_io:
            self.pending_bytes -= page.byte_size
            if not page.io_issued:
                self.io_queue.remove(self.pages, slot)
        else:
            self.lru.remove(self.pages, slot)
            if page.state == StreamPageState.resident:
                self.resident_bytes -= page.byte_size
                self.evictions += 1
        if not page.detached:
            self._unhash(slot)
        var generation = page.generation + 1
        self.pages[Int(slot)] = StreamPage.empty(generation)
        if generation != 0:
            self.free_slots.push_front(self.pages, slot)
