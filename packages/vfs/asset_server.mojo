"""Typed asset state tracking with generational handles, an async load queue and hot reload.

`AssetServer` performs no I/O and never allocates. The owning thread pops a `PendingLoad`, hands it to an
I/O worker by value, and later reports the result with `complete_load` or `fail_load`. Payload bytes belong to
the caller; the server records only their hash and size.
"""

from vfs.archive import VfsStatus
from vfs.handles import AssetKind

comptime ASSET_TAG_ANY: UInt32 = 0
comptime _NONE: UInt32 = 0xFFFFFFFF


enum LoadState(TrivialRegisterPassable, Equatable):
    case unloaded
    case queued
    case loading
    case ready
    case failed

    @always_inline
    def is_pending(self) -> Bool:
        match self:
            case LoadState.queued: return True
            case LoadState.loading: return True
            case LoadState.unloaded: return False
            case LoadState.ready: return False
            case LoadState.failed: return False


enum AssetEventKind(TrivialRegisterPassable, Equatable):
    case loaded
    case reloaded
    case failed
    case unloaded


@fieldwise_init
struct TypedAssetHandle[kind_tag: UInt32](TrivialRegisterPassable, Equatable):
    """Generational handle. `kind_tag` is an `ASSET_KIND_*` code, or `ASSET_TAG_ANY` when the kind is only known at run time."""

    var slot: UInt32
    var generation: UInt32
    var kind: AssetKind

    @staticmethod
    @always_inline
    def invalid() -> Self:
        return Self(0, 0, AssetKind.none)

    @always_inline
    def is_null(self) -> Bool:
        return self.generation == 0

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self.slot == other.slot and self.generation == other.generation and self.kind == other.kind

    @always_inline
    def erase(self) -> AnyAssetHandle:
        return AnyAssetHandle(self.slot, self.generation, self.kind)

    @always_inline
    def typed[tag: UInt32](self) -> Optional[TypedAssetHandle[tag]]:
        """Narrows to `tag`, or returns `None` when the asset has another kind."""
        if self.is_null() or UInt32(self.kind.to_u8()) != tag:
            return None
        return TypedAssetHandle[tag](self.slot, self.generation, self.kind)


comptime AnyAssetHandle = TypedAssetHandle[ASSET_TAG_ANY]


@fieldwise_init
struct PendingLoad(TrivialRegisterPassable):
    var handle: AnyAssetHandle
    var path_hash: UInt64
    var revision: UInt32


@fieldwise_init
struct AssetEvent(TrivialRegisterPassable):
    """One state change. `source` differs from `handle` when a dependency of `handle` was reloaded."""

    var kind: AssetEventKind
    var handle: AnyAssetHandle
    var source: AnyAssetHandle
    var path_hash: UInt64
    var revision: UInt32
    var err_code: Int32

    @staticmethod
    def empty() -> Self:
        return Self(AssetEventKind.unloaded, AnyAssetHandle.invalid(), AnyAssetHandle.invalid(), 0, 0, 0)


@fieldwise_init
struct AssetInfo(TrivialRegisterPassable):
    """Snapshot of a live asset. `payload_hash` and `byte_size` keep the last good load during and after a failed reload."""

    var path_hash: UInt64
    var payload_hash: UInt64
    var byte_size: UInt64
    var refcount: UInt32
    var revision: UInt32
    var err_code: Int32
    var state: LoadState
    var has_payload: Bool
    var dirty: Bool


@fieldwise_init
struct _ServerSlot(TrivialRegisterPassable):
    var path_hash: UInt64
    var payload_hash: UInt64
    var byte_size: UInt64
    var visit_epoch: UInt64
    var generation: UInt32
    var refcount: UInt32
    var revision: UInt32
    var err_code: Int32
    var next_free: UInt32
    var first_dependent: UInt32
    var kind: AssetKind
    var state: LoadState
    var has_payload: Bool
    var dirty: Bool
    # Set when the source changes while its load is in flight, so that result is discarded.
    var superseded: Bool
    # Survives reclaim: a slot has at most one queue entry, which bounds the queue by `capacity`.
    var in_queue: Bool

    @staticmethod
    def free(generation: UInt32, next_free: UInt32, in_queue: Bool) -> Self:
        return Self(
            0, 0, 0, 0, generation, 0, 0, 0, next_free, _NONE,
            AssetKind.none, LoadState.unloaded, False, False, False, in_queue,
        )


@fieldwise_init
struct _DependencyEdge(TrivialRegisterPassable):
    var child: UInt32
    var parent: UInt32
    var next: UInt32


struct AssetServer[capacity: Int = 1024, max_dependencies: Int = 4096, max_events: Int = 1024](Movable):
    """Fixed-capacity asset table with inline storage. Use it from one thread.

    `capacity` must be a power of two. Dependency edges do not hold references: a parent that needs its children
    alive keeps its own handles to them.
    """

    var slots: Array[_ServerSlot, Self.capacity]
    var free_head: UInt32
    var live_count: Int
    # Open addressing with linear probing. Entries are slot + 1; 0 is empty.
    var path_index: Array[UInt32, Self.capacity * 2]
    var queue: Array[UInt32, Self.capacity]
    var queue_head: Int
    var queue_count: Int
    var edges: Array[_DependencyEdge, Self.max_dependencies]
    var edge_count: Int
    var walk: Array[UInt32, Self.capacity]
    var walk_epoch: UInt64
    var events: Array[AssetEvent, Self.max_events]
    var event_head: Int
    var event_count: Int
    var dropped_events: UInt64

    def __init__(out self):
        comptime assert Self.capacity > 0 and (Self.capacity & (Self.capacity - 1)) == 0, "capacity must be a power of two"
        comptime assert Self.max_dependencies > 0 and Self.max_events > 0, "edge and event pools must not be empty"
        self.slots = Array[_ServerSlot, Self.capacity](fill=_ServerSlot.free(1, _NONE, False))
        self.free_head = 0
        self.live_count = 0
        self.path_index = Array[UInt32, Self.capacity * 2](fill=0)
        self.queue = Array[UInt32, Self.capacity](fill=0)
        self.queue_head = 0
        self.queue_count = 0
        self.edges = Array[_DependencyEdge, Self.max_dependencies](fill=_DependencyEdge(0, 0, _NONE))
        self.edge_count = 0
        self.walk = Array[UInt32, Self.capacity](fill=0)
        self.walk_epoch = 0
        self.events = Array[AssetEvent, Self.max_events](fill=AssetEvent.empty())
        self.event_head = 0
        self.event_count = 0
        self.dropped_events = 0
        for i in range(Self.capacity - 1):
            self.slots[i].next_free = UInt32(i + 1)

    # --- Handles and reference counts ---

    def load(mut self, path_hash: UInt64, kind: AssetKind) -> AnyAssetHandle:
        """Takes a reference to the asset at `path_hash`, queuing a load the first time it is requested.

        Returns a null handle when the table is full, `path_hash` is 0, `kind` is `none`, or the path is already
        registered with another kind. A failed asset stays failed until `mark_path_changed` queues it again.
        """
        if path_hash == 0 or kind == AssetKind.none:
            return AnyAssetHandle.invalid()
        var pos = self._probe(path_hash)
        if self.path_index[pos] != 0:
            var found = Int(self.path_index[pos] - 1)
            if self.slots[found].kind != kind:
                return AnyAssetHandle.invalid()
            self.slots[found].refcount += 1
            return self._handle_at(found)
        if self.free_head == _NONE:
            return AnyAssetHandle.invalid()
        var idx = Int(self.free_head)
        self.free_head = self.slots[idx].next_free
        self.slots[idx].path_hash = path_hash
        self.slots[idx].kind = kind
        self.slots[idx].refcount = 1
        self.slots[idx].revision = 1
        self.path_index[pos] = UInt32(idx + 1)
        self.live_count += 1
        self._enqueue(idx)
        return self._handle_at(idx)

    def load_typed[tag: UInt32](mut self, path_hash: UInt64) -> TypedAssetHandle[tag]:
        """Calls `load` with the kind named by an `ASSET_KIND_*` tag."""
        comptime assert tag >= 1 and tag <= 8, "tag must name a concrete ASSET_KIND_* code"
        var h = self.load(path_hash, AssetKind.from_u8(UInt8(tag)))
        return TypedAssetHandle[tag](h.slot, h.generation, h.kind)

    def is_valid[tag: UInt32](self, h: TypedAssetHandle[tag]) -> Bool:
        return self._live_index(h) >= 0

    def clone_handle[tag: UInt32](mut self, h: TypedAssetHandle[tag]) -> TypedAssetHandle[tag]:
        """Adds a reference. Returns a null handle when `h` is stale."""
        var idx = self._live_index(h)
        if idx < 0:
            return TypedAssetHandle[tag].invalid()
        self.slots[idx].refcount += 1
        return h

    def release_handle[tag: UInt32](mut self, h: TypedAssetHandle[tag]) -> VfsStatus:
        """Drops a reference. The asset stays loaded, and `load` can revive it, until `gc_unreferenced` runs."""
        var idx = self._live_index(h)
        if idx < 0 or self.slots[idx].refcount == 0:
            return VfsStatus.stale_handle
        self.slots[idx].refcount -= 1
        return VfsStatus.ok

    def gc_unreferenced(mut self) -> Int:
        """Unloads every asset without references, which invalidates its handles. Returns how many were unloaded."""
        var reclaimed = 0
        for idx in range(Self.capacity):
            if self.slots[idx].state == LoadState.unloaded or self.slots[idx].refcount != 0:
                continue
            self._emit(AssetEventKind.unloaded, idx, idx)
            self._erase_path(self.slots[idx].path_hash)
            # A slot whose generation wraps to 0 is retired, so no old handle can ever match it again.
            var next_generation = self.slots[idx].generation + 1
            self.slots[idx] = _ServerSlot.free(next_generation, self.free_head, self.slots[idx].in_queue)
            if next_generation != 0:
                self.free_head = UInt32(idx)
            reclaimed += 1
        if reclaimed > 0:
            self.live_count -= reclaimed
            self._sweep_edges()
        return reclaimed

    # --- Queries ---

    def state[tag: UInt32](self, h: TypedAssetHandle[tag]) -> LoadState:
        """Returns `unloaded` for a stale handle."""
        var idx = self._live_index(h)
        return self.slots[idx].state if idx >= 0 else LoadState.unloaded

    def info[tag: UInt32](self, h: TypedAssetHandle[tag]) -> Optional[AssetInfo]:
        var idx = self._live_index(h)
        if idx < 0:
            return None
        var s = self.slots[idx]
        return AssetInfo(
            s.path_hash, s.payload_hash, s.byte_size, s.refcount, s.revision, s.err_code,
            s.state, s.has_payload, s.dirty,
        )

    # --- Load queue ---

    def pop_pending_load(mut self) -> Optional[PendingLoad]:
        """Moves the oldest queued asset to `loading` and returns the request for an I/O worker."""
        while self.queue_count > 0:
            var idx = Int(self.queue[self.queue_head])
            self.queue_head = (self.queue_head + 1) & (Self.capacity - 1)
            self.queue_count -= 1
            self.slots[idx].in_queue = False
            # The asset may have been unloaded while it waited.
            if self.slots[idx].state == LoadState.queued:
                self.slots[idx].state = LoadState.loading
                return PendingLoad(self._handle_at(idx), self.slots[idx].path_hash, self.slots[idx].revision)
        return None

    def complete_load[tag: UInt32](mut self, h: TypedAssetHandle[tag], payload_hash: UInt64, byte_size: UInt64) -> VfsStatus:
        """Accepts the result of a load in flight.

        `stale_handle` tells the caller to discard the payload: the asset was unloaded, is not loading, or changed
        on disk after the request was popped. In the last case the asset is already queued again.
        """
        var idx = self._finish_load(h)
        if idx < 0:
            return VfsStatus.stale_handle
        var event = AssetEventKind.reloaded if self.slots[idx].has_payload else AssetEventKind.loaded
        self.slots[idx].state = LoadState.ready
        self.slots[idx].has_payload = True
        self.slots[idx].payload_hash = payload_hash
        self.slots[idx].byte_size = byte_size
        self.slots[idx].err_code = 0
        self._emit(event, idx, idx)
        if self.slots[idx].revision > 1:
            for i in range(self._collect_dependents(idx)):
                var dependent = Int(self.walk[i])
                if self.slots[dependent].has_payload:
                    self._emit(AssetEventKind.reloaded, dependent, idx)
        return VfsStatus.ok

    def fail_load[tag: UInt32](mut self, h: TypedAssetHandle[tag], err_code: Int32) -> VfsStatus:
        """Records a failed load. Returns `stale_handle` in the same cases as `complete_load`."""
        var idx = self._finish_load(h)
        if idx < 0:
            return VfsStatus.stale_handle
        self.slots[idx].state = LoadState.failed
        self.slots[idx].err_code = err_code
        self._emit(AssetEventKind.failed, idx, idx)
        return VfsStatus.ok

    # --- Hot reload ---

    def add_dependency[p: UInt32, c: UInt32](mut self, parent: TypedAssetHandle[p], child: TypedAssetHandle[c]) -> VfsStatus:
        """Records that `parent` uses `child`. Repeating an edge has no effect, and cycles are allowed."""
        var parent_idx = self._live_index(parent)
        var child_idx = self._live_index(child)
        if parent_idx < 0 or child_idx < 0:
            return VfsStatus.stale_handle
        var e = self.slots[child_idx].first_dependent
        while e != _NONE:
            if Int(self.edges[Int(e)].parent) == parent_idx:
                return VfsStatus.ok
            e = self.edges[Int(e)].next
        if self.edge_count == Self.max_dependencies:
            return VfsStatus.capacity
        self._link_edge(UInt32(child_idx), UInt32(parent_idx))
        return VfsStatus.ok

    def mark_path_changed(mut self, path_hash: UInt64) -> Optional[Int]:
        """Queues a reload and marks every transitive dependent dirty. Returns their count, or `None` for an unknown path.

        `reloaded` events for the asset and its loaded dependents follow in `complete_load`, once the new payload exists.
        """
        if path_hash == 0:
            return None
        var entry = self.path_index[self._probe(path_hash)]
        if entry == 0:
            return None
        var idx = Int(entry - 1)
        self.slots[idx].revision += 1
        match self.slots[idx].state:
            case LoadState.ready: self._enqueue(idx)
            case LoadState.failed: self._enqueue(idx)
            case LoadState.loading: self.slots[idx].superseded = True
            case LoadState.queued: pass
            case LoadState.unloaded: pass
        var count = self._collect_dependents(idx)
        for i in range(count):
            self.slots[Int(self.walk[i])].dirty = True
        return count

    def clear_dirty[tag: UInt32](mut self, h: TypedAssetHandle[tag]) -> VfsStatus:
        """Acknowledges that the caller rebuilt whatever it derived from the dependencies of `h`."""
        var idx = self._live_index(h)
        if idx < 0:
            return VfsStatus.stale_handle
        self.slots[idx].dirty = False
        return VfsStatus.ok

    # --- Events ---

    def pop_event(mut self) -> Optional[AssetEvent]:
        """Returns the oldest event. A full buffer overwrites its oldest event and counts it in `dropped_events`."""
        if self.event_count == 0:
            return None
        var ev = self.events[self.event_head]
        self.event_head = (self.event_head + 1) % Self.max_events
        self.event_count -= 1
        return ev

    def drain_events[o: MutOrigin](mut self, dst: Span[AssetEvent, o]) -> Int:
        """Moves up to `len(dst)` events into `dst`, oldest first, and returns how many were written."""
        var count = min(len(dst), self.event_count)
        for i in range(count):
            dst[i] = self.events[(self.event_head + i) % Self.max_events]
        self.event_head = (self.event_head + count) % Self.max_events
        self.event_count -= count
        return count

    # --- Internals ---

    @always_inline
    def _live_index[tag: UInt32](self, h: TypedAssetHandle[tag]) -> Int:
        if h.is_null() or Int(h.slot) >= Self.capacity:
            return -1
        var idx = Int(h.slot)
        if self.slots[idx].state == LoadState.unloaded:
            return -1
        if self.slots[idx].generation != h.generation or self.slots[idx].kind != h.kind:
            return -1
        return idx

    @always_inline
    def _handle_at(self, idx: Int) -> AnyAssetHandle:
        return AnyAssetHandle(UInt32(idx), self.slots[idx].generation, self.slots[idx].kind)

    @always_inline
    def _home(self, path_hash: UInt64) -> Int:
        var x = (path_hash ^ (path_hash >> 33)) * 0xFF51AFD7ED558CCD
        return Int((x ^ (x >> 33)) & UInt64(Self.capacity * 2 - 1))

    def _probe(self, path_hash: UInt64) -> Int:
        """Returns the index position holding `path_hash`, or the empty position where it belongs."""
        var pos = self._home(path_hash)
        while self.path_index[pos] != 0 and self.slots[Int(self.path_index[pos] - 1)].path_hash != path_hash:
            pos = (pos + 1) & (Self.capacity * 2 - 1)
        return pos

    def _erase_path(mut self, path_hash: UInt64):
        # Shift later entries of the probe run back into the hole, so the index needs no tombstones.
        var mask = Self.capacity * 2 - 1
        var hole = self._probe(path_hash)
        var pos = (hole + 1) & mask
        while self.path_index[pos] != 0:
            var home = self._home(self.slots[Int(self.path_index[pos] - 1)].path_hash)
            if ((pos - home) & mask) >= ((pos - hole) & mask):
                self.path_index[hole] = self.path_index[pos]
                hole = pos
            pos = (pos + 1) & mask
        self.path_index[hole] = 0

    def _enqueue(mut self, idx: Int):
        self.slots[idx].state = LoadState.queued
        if self.slots[idx].in_queue:
            return
        self.slots[idx].in_queue = True
        self.queue[(self.queue_head + self.queue_count) & (Self.capacity - 1)] = UInt32(idx)
        self.queue_count += 1

    def _finish_load[tag: UInt32](mut self, h: TypedAssetHandle[tag]) -> Int:
        """Returns the slot whose load result is current, or -1. Requeues an asset that changed while loading."""
        var idx = self._live_index(h)
        if idx < 0 or self.slots[idx].state != LoadState.loading:
            return -1
        if self.slots[idx].superseded:
            self.slots[idx].superseded = False
            self._enqueue(idx)
            return -1
        return idx

    def _link_edge(mut self, child: UInt32, parent: UInt32):
        self.edges[self.edge_count] = _DependencyEdge(child, parent, self.slots[Int(child)].first_dependent)
        self.slots[Int(child)].first_dependent = UInt32(self.edge_count)
        self.edge_count += 1

    def _sweep_edges(mut self):
        """Compacts the edge pool to edges between live assets and rebuilds the per-child lists."""
        var old_count = self.edge_count
        self.edge_count = 0
        for idx in range(Self.capacity):
            self.slots[idx].first_dependent = _NONE
        for i in range(old_count):
            var e = self.edges[i]
            if self.slots[Int(e.child)].state != LoadState.unloaded and self.slots[Int(e.parent)].state != LoadState.unloaded:
                self._link_edge(e.child, e.parent)

    def _collect_dependents(mut self, start: Int) -> Int:
        """Writes the transitive dependents of `start` to `walk` in breadth-first order, each once and without `start`."""
        self.walk_epoch += 1
        self.slots[start].visit_epoch = self.walk_epoch
        var count = 0
        var cursor = 0
        var node = start
        while True:
            var e = self.slots[node].first_dependent
            while e != _NONE:
                var parent = Int(self.edges[Int(e)].parent)
                if self.slots[parent].visit_epoch != self.walk_epoch:
                    self.slots[parent].visit_epoch = self.walk_epoch
                    self.walk[count] = UInt32(parent)
                    count += 1
                e = self.edges[Int(e)].next
            if cursor == count:
                return count
            node = Int(self.walk[cursor])
            cursor += 1

    def _emit(mut self, kind: AssetEventKind, idx: Int, source: Int):
        var ev = AssetEvent(
            kind, self._handle_at(idx), self._handle_at(source),
            self.slots[idx].path_hash, self.slots[idx].revision, self.slots[idx].err_code,
        )
        self.events[(self.event_head + self.event_count) % Self.max_events] = ev
        if self.event_count == Self.max_events:
            self.event_head = (self.event_head + 1) % Self.max_events
            self.dropped_events += 1
        else:
            self.event_count += 1
