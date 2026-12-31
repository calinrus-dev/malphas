"""Finds the .glb and .wav files of the open project that changed on disk, and puts their new version in the live worlds."""

from std.sys import size_of
from abi.host import EVENT_RESIZE, FileEntry, FrameState, HostIoTable
from audio import CLIP_PATH_BYTES, MUSIC_DECKS, MalphasAudioWorld, audio_reload_music
from ecs import World
from ecs.planar_meta import _fnv_u64, schema_hash_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_world_snapshot_save
from ecs.world_memory import free_pages
from ecs.world_storage import ecs_find_component_by_hash
from scene.scene_refs import MeshAssetRef
from sim_runtime.clip_resource import _file_length, sim_reload_clips
from sim_runtime.mesh_assets import MeshSwap, _shown_asset, mesh_asset_path_valid, sim_load_mesh_swap
from sim_runtime.project_manifest import project_file_path
from sim_runtime.project_runtime import sim_load_snapshot
from sim_runtime.scene_ids import LogText
from vfs.archive import vfs_fnv1a_64_span

comptime LIVE_FILES: Int = 256
comptime FOLDER_FILES: Int = 4096  # The first ones by name that a check sees
comptime NOT_SEEN: UInt64 = UInt64.max


@fieldwise_init
struct LiveFile(TrivialRegisterPassable):
    var asset: MeshAssetRef  # Only its path counts, also for a sound
    var hash: UInt64  # Of the path
    var folder: Int  # Length of the folder in the path, with its slash
    var live: UInt64  # Stamp of the version that was loaded or refused last: a hash of its size and time, or 0 for no file
    var seen: UInt64  # Stamp in the last check
    var wanted: Bool  # Something live shows or plays it, and this check has not looked for it yet


struct LiveFiles(Movable):
    """What a host keeps to `reload` files. One that nothing shows any more keeps its stamp for when Undo brings it back."""

    var files: Array[LiveFile, LIVE_FILES]
    var count: Int
    var sounds: Int  # Clips loaded and tracks started, as of the last call
    var next_s: Float32
    var woken: Bool  # The host saw a change, or the scene is another one
    var settling: Bool  # A change waits for the next check, so the host must not sleep
    var note: LogText  # For the log, after a `reload` that did something
    var failed: Bool  # `note` is an error, and the last version is still live

    def __init__(out self):
        self.files = Array[LiveFile, LIVE_FILES](fill=LiveFile(MeshAssetRef.empty(), 0, 0, NOT_SEEN, 0, False))
        self.count = 0; self.sounds = 0; self.next_s = 0.0
        self.woken = True; self.settling = False
        self.note = LogText(); self.failed = False

    def reload(
        mut self, mut world: World, mut authored: World, mut audio: MalphasAudioWorld, frame: FrameState, root: Pointer[UInt8, ImmAnyOrigin],
        polls: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    ) -> Optional[MeshSwap]:
        """Loads at most one changed file below the project folder `root`, once two checks 0.1 s apart see the same stamp.
        The host applies the result to the snapshots that it keeps, and releases it. `authored` is the scene behind Play, or
        an empty world. Without `polls`, a check needs an event of the host, another scene or a new sound."""
        self.note = LogText()
        for ev in frame.input_events(): self.woken = self.woken or ev.kind == EVENT_RESIZE
        var clips = audio.clips.value()[].count if audio.clips else 0
        var sounds = clips + (audio.clips.value()[].tracks if audio.clips else 0)
        self.woken = self.woken or sounds != self.sounds; self.sounds = sounds
        var on_time = frame.time_seconds >= self.next_s
        if not (on_time if self.settling else self.woken or (polls and on_time)): return None
        self.woken = False; self._watch(world); self._watch(authored)
        for i in range(clips):
            var clip = MeshAssetRef(audio.clips.value()[].paths[i], 0, 0, 0)
            self._want(clip.file()[: _file_length(clip.file())])
        for i in range(MUSIC_DECKS if audio.clips else 0):
            ref deck = audio.clips.value()[].decks[i]
            if deck.open and len(deck.name()) < CLIP_PATH_BYTES: self._want(deck.name())
        var io = frame.io_table().value()
        var changed = self._check(io, root, alloc_fn, free_fn)
        self.next_s = frame.time_seconds + (Float32(0.1) if self.settling else Float32(0.5))
        if not changed: return None
        var file = changed.value(); var problem = LogText(); var swap = Optional[MeshSwap](None)
        if not mesh_asset_path_valid(file.asset.file()):
            var path = project_file_path(root, file.asset.file())
            var streamed = audio_reload_music(audio, file.hash, Int(io.file_size(path.unsafe_ptr().as_imm())))
            if not sim_reload_clips(audio, io, root, file.hash, alloc_fn, free_fn, streamed):
                problem = LogText("cut short, too large or not a PCM16 or Float32 WAV")
        elif io.render_table_ptr != 0:
            var path = project_file_path(root, file.asset.file())
            swap = sim_load_mesh_swap(
                world, authored, frame.render_table().value(), path.unsafe_ptr().as_imm(), file.asset, alloc_fn, free_fn, problem)
            if not swap and not problem.view(): return None  # Written again with the same bytes
        if swap:
            swap.value().apply(world, alloc_fn, free_fn)
            if authored.raw().entities_ptr != 0: swap.value().apply(authored, alloc_fn, free_fn)
        self.failed = Bool(problem.view())
        self.note = LogText("" if self.failed else "Reloaded ")
        self.note.append(StringSpan(unsafe_from_utf8=file.asset.file()))
        if self.failed: self.note.append(" keeps its last version: ")
        self.note.append(problem.view())
        if swap and swap.value().lost: self.note.append(". Missing objects show as cubes")
        return swap^

    def _watch(mut self, world: World):
        var cid = ecs_find_component_by_hash(world.raw(), schema_hash_of[MeshAssetRef]())
        for idx in range(1, Int(world.raw().next_entity_index)):
            var asset = _shown_asset(world, idx, cid)
            if asset and mesh_asset_path_valid(asset.value().file()): self._want(asset.value().file())

    def _want(mut self, path: Span[UInt8, _]):
        var hash = vfs_fnv1a_64_span(path); var i = 0
        while i < self.count and self.files[i].hash != hash: i += 1
        if i == LIVE_FILES or len(path) == 0: return
        if i == self.count:
            self.files[i] = LiveFile(MeshAssetRef.empty(), hash, 0, NOT_SEEN, 0, True)
            for k in range(len(path)):
                self.files[i].asset.path[k] = path[k]
                if path[k] == 47: self.files[i].folder = k + 1
            self.count += 1
        self.files[i].wanted = True

    def _check(mut self, io: HostIoTable, root: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Optional[LiveFile]:
        """Lists each folder of the wanted files once. Returns a file that is complete, which then counts as loaded."""
        comptime BYTES = UInt64(FOLDER_FILES * size_of[FileEntry]())
        var ready = Optional[LiveFile](None); self.settling = False
        var pages = alloc_fn(BYTES, 64) if io.file_table_ptr != 0 else None
        for i in range(self.count if pages else 0):
            if not self.files[i].wanted: continue
            var first = self.files[i]; var folder = first.asset.path
            folder[max(first.folder - 1, 0)] = 0
            var entries = Span(unsafe_ptr=pages.value().unsafe_bitcast[FileEntry](), length=FOLDER_FILES)
            var found = io.file_table().value().list(root, Pointer(to=folder).as_imm().unsafe_bitcast[UInt8](), entries)
            entries = entries[: min(max(found, 0), FOLDER_FILES)]
            var key = vfs_fnv1a_64_span(first.asset.file()[: first.folder])
            for k in range(i, self.count):
                ref file = self.files[k]
                if not file.wanted or vfs_fnv1a_64_span(file.asset.file()[: file.folder]) != key: continue
                file.wanted = False
                var stamp = _stamp_of(entries, file.asset.file()[file.folder :])
                var settled = stamp == file.seen; file.seen = stamp
                if file.live == NOT_SEEN: file.live = stamp  # The first check comes right after the load.
                if stamp == 0 or stamp == file.live: continue  # A deleted file keeps its live version.
                var path = project_file_path(root, file.asset.file())
                if not settled or Bool(ready): self.settling = True
                elif io.file_size(path.unsafe_ptr().as_imm()) != 0:  # A locked or empty one waits for a later check.
                    file.live = stamp; ready = file  # Before the read, so that a write after it is seen again
        if pages: free_fn(pages.value(), BYTES)
        return ready


def _stamp_of(entries: Span[FileEntry, _], name: Span[UInt8, _]) -> UInt64:
    for entry in entries:
        var i = 0
        while i < len(name) and entry.name[i] == name[i]: i += 1
        if i == len(name) and entry.name[i] == 0: return max(_fnv_u64(entry.size_bytes, entry.mtime_ns), 1)
    return 0


def sim_swap_snapshot(
    mut swap: MeshSwap, like: World, mut ptr: UInt64, cap: UInt64, mut length: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Bool:
    """Applies `swap` to a snapshot, which moves to new pages of the same size. After False it is as it was."""
    var world = World.empty()
    var pages = alloc_fn(cap, 64)
    if not pages: return False
    if sim_load_snapshot(like, world, ptr, length, alloc_fn, free_fn):
        swap.apply(world, alloc_fn, free_fn)
        var written = ecs_world_snapshot_save(world.raw(), UInt64(Int(pages.value())), cap, True)
        if written != 0:
            free_pages(free_fn, ptr, cap)
            ptr = UInt64(Int(pages.value())); length = written; return True
    free_fn(pages.value(), cap)
    return False
