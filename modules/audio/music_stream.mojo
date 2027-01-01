"""Music that plays from disk. A deck reads its WAV file in chunks into a ring, over which a voice of the clip mixer loops."""

from std.utils import StaticTuple
from abi.host import StreamCompletion, StreamReadDesc, StreamTable
from phx_audio.arena import AudioArena, ptr_imm, ptr_mut, sanitize_f32_scalar, zero_bytes
from phx_audio.clips import BUS_MUSIC, CLIP_PAD_FRAMES, ClipMixer, ClipVoice, GainRamp, VoiceHandle
from phx_audio.resampler import PolyphaseResampler, RESAMP_HALF, RESAMP_TAPS
from phx_audio.spatial import ConstantPowerPanner
from phx_audio.voices import AudioClipDesc
from phx_audio.wav_mem import _rd_u32_le, parse_wav_memory

comptime MUSIC_DECKS: Int = 2  # One track plays while the one before it fades out
comptime MUSIC_PATH_BYTES: Int = 304  # Of `project_file_path`
comptime MUSIC_MAX_RATE: Int = 192000
comptime MUSIC_READ_BYTES: Int = 64 * 1024
comptime MUSIC_RING_FRAMES: Int = 65536  # A power of two. 1.36 s at 48 kHz
comptime MUSIC_RING_BYTES: Int = (MUSIC_RING_FRAMES + CLIP_PAD_FRAMES) * 2 * 4  # Of stereo Float32, laid out as a clip
comptime MUSIC_DECK_BYTES: Int = MUSIC_READ_BYTES + MUSIC_RING_BYTES + PolyphaseResampler.required_bytes(1)
comptime _STREAM_FULL: Int32 = -2  # What `submit` returns when every slot of the queue is taken


def _path_end(path: Span[UInt8, _], start: Int) -> Int:
    var end = start
    while end < len(path) - 1 and path[end] != 0:
        end += 1
    return end


struct MusicDeck(Copyable, Movable):
    """One track. The tick thread owns it, except for the read buffer, which belongs to the stream queue while `reading`."""

    var path: StaticTuple[UInt8, MUSIC_PATH_BYTES]  # A C string. The one of the request goes with its library
    var name_at: Int  # Where the path from the project folder starts
    var key: UInt64
    var voice: VoiceHandle
    var memory: Int  # Address of `MUSIC_DECK_BYTES`: the read buffer, the ring and the filter
    var file_bytes: Int
    var data_at: Int  # First byte of the samples in the file
    var frames: Int  # Length of the song, or 0 until its header has been read
    var rate: Int
    var channels: Int
    var is_float: Bool
    var next: Int  # Song frame, at `rate`, where the next chunk starts
    var write: Int  # Ring frame that it goes to
    var held: Int  # Frames in the read buffer that wait for room in the ring
    var wanted: Int  # Bytes of the last read
    var open: Bool
    var reading: Bool
    var stale: Bool  # The read in flight is for an earlier track or version
    var reloaded: Bool
    var failed: Bool  # Reads no more. The voice stays for a stop, the next track or a reload
    var unreported: Bool
    var failed_path: StaticTuple[UInt8, MUSIC_PATH_BYTES]  # Of the last failure. Another track can have the deck by now
    var failed_name_at: Int

    def __init__(out self):
        self.path = StaticTuple[UInt8, MUSIC_PATH_BYTES](fill=0)
        self.name_at = 0; self.key = 0
        self.voice = VoiceHandle(-1, 0)
        self.memory = 0; self.file_bytes = 0; self.data_at = 0
        self.frames = 0; self.rate = 1; self.channels = 1; self.is_float = False
        self.next = 0; self.write = 0; self.held = 0; self.wanted = 0
        self.open = False; self.reading = False; self.stale = False
        self.reloaded = False; self.failed = False; self.unreported = False
        self.failed_path = self.path; self.failed_name_at = 0

    def name(ref self) -> Span[UInt8, origin_of(self)]:
        """The path from the project folder."""
        var bytes = Span(unsafe_ptr=Pointer(to=self.path).unsafe_bitcast[UInt8](), length=MUSIC_PATH_BYTES)
        return bytes[self.name_at : _path_end(bytes, self.name_at)]

    def failed_name(ref self) -> Span[UInt8, origin_of(self)]:
        """As `name`, for the track that failed last."""
        var bytes = Span(unsafe_ptr=Pointer(to=self.failed_path).unsafe_bitcast[UInt8](), length=MUSIC_PATH_BYTES)
        return bytes[self.failed_name_at : _path_end(bytes, self.failed_name_at)]

    def start(mut self, mixer: ClipMixer, slot: Int, path: Span[UInt8, _], name_at: Int, key: UInt64, file_bytes: Int):
        """Puts a new file on the deck and a silent voice in the free `slot`."""
        for i in range(MUSIC_PATH_BYTES):
            self.path[i] = path[i] if i < len(path) else 0
        self.name_at = name_at
        self.key = key
        var voice = ClipVoice()
        voice.active = True
        voice.generation = mixer._voice_ptr(slot)[].generation + 1
        voice.bus_id = BUS_MUSIC
        voice.gain = GainRamp(0.0)
        mixer._voice_ptr(slot)[] = voice
        self.voice = VoiceHandle(Int32(slot), voice.generation)
        self.next = 0; self.rate = 1
        self.reloaded = False
        self._begin(file_bytes)

    def reload(mut self, mixer: ClipMixer, file_bytes: Int):
        """Reads a changed file from its header on. The song goes on at the second that the voice had reached."""
        if self.frames != 0:
            self.next = (self.next - self._ahead(mixer)) % self.frames
        ref voice = mixer._voice_ptr(Int(self.voice.slot))[]
        voice.frame = 0; voice.phase = 0
        self.reloaded = True
        if self.failed: self.unreported = False  # The version that goes failed. Otherwise it was the track before.
        self._begin(file_bytes)

    def _begin(mut self, file_bytes: Int):
        self.file_bytes = file_bytes
        self.frames = 0; self.write = 0; self.held = 0
        self.open = True; self.stale = self.reading
        self.failed = False  # After `start`, `unreported` can still be for the track before.

    def close(mut self):
        self.open = False
        self.stale = self.reading

    def is_playing(self, mixer: ClipMixer) -> Bool:
        return self.open and mixer.is_playing(self.voice)

    def lacks_samples(self, mixer: ClipMixer, num_frames: Int) -> Bool:
        """Whether a block of the mixer would read past the decoded frames, with the filter taps ahead of the cursor."""
        var need = (num_frames * self.rate + mixer.sample_rate - 1) // mixer.sample_rate + RESAMP_HALF + 1
        return self.frames == 0 or self._ahead(mixer) < need

    def finish_read(mut self, mixer: ClipMixer, done: StreamCompletion):
        """Takes the read buffer back from the queue."""
        self.reading = False
        if self.stale:
            self.stale = False
        elif done.status != 0 or done.bytes_read != UInt64(self.wanted):
            self._fail()
        elif self.frames == 0:
            self._read_header(mixer)
        else:
            self.held = self.wanted // self._frame_bytes()

    def pump(mut self, mixer: ClipMixer, table: StreamTable, tag: UInt64):
        """Decodes what fits in the ring and asks for the next chunk."""
        if not self.is_playing(mixer):
            self.close()
            return
        var decoded = False
        # The filter still reads the frames right behind the cursor.
        while self.held > 0 and self._ahead(mixer) + self.held <= MUSIC_RING_FRAMES - RESAMP_HALF:
            self._decode()
            decoded = True
        if decoded:
            self._copy_seam()
        if not self.reading and not self.failed and self.held == 0:
            self._submit(table, tag)

    def _fail(mut self):
        self.failed = True
        self.unreported = True
        self.failed_path = self.path; self.failed_name_at = self.name_at

    def _frame_bytes(self) -> Int:
        return self.channels * (4 if self.is_float else 2)

    def _pcm(self) -> Int:
        """Address of ring frame 0, after the padding that a clip has."""
        return self.memory + MUSIC_READ_BYTES + RESAMP_HALF * self.channels * 4

    def _ahead(self, mixer: ClipMixer) -> Int:
        """Decoded frames from the cursor on."""
        return (self.write - mixer._voice_ptr(Int(self.voice.slot))[].frame) & (MUSIC_RING_FRAMES - 1)

    def _submit(mut self, table: StreamTable, tag: UInt64):
        """Asks for the header, or for the next frames up to the end of the song."""
        var at = 0
        self.wanted = min(MUSIC_READ_BYTES, self.file_bytes)
        if self.frames != 0:
            var frame_bytes = self._frame_bytes()
            at = self.data_at + self.next * frame_bytes
            self.wanted = min(MUSIC_READ_BYTES // frame_bytes, self.frames - self.next) * frame_bytes
        var status = table.submit(StreamReadDesc(
            UInt64(Int(Pointer(to=self.path))), ptr_mut[UInt8](self.memory).unsafe_bitcast[NoneType](), UInt64(at),
            UInt64(self.wanted), tag,
        ))
        self.reading = status == 0
        if status != 0 and status != _STREAM_FULL:
            self._fail()

    def _read_header(mut self, mixer: ClipMixer):
        """Finds the format and the length, and gives them to the voice."""
        var header = parse_wav_memory(self.memory, self.wanted)
        if not header.is_ok() or header.channels > 2 or header.sample_rate > MUSIC_MAX_RATE:
            self._fail()
            return
        # The parser cuts the size of the samples to the bytes that it has.
        var size = Int(_rd_u32_le(ptr_imm[UInt8](self.memory), header.data_offset - 4))
        var left = self.file_bytes - header.data_offset
        var frames = min(size, left) // (header.channels * header.bits_per_sample // 8)
        # A changed file that ends early is still being written, unless its encoder streams and leaves 0xFFFFFFFF.
        if frames == 0 or (self.reloaded and size > left and size != 0xFFFFFFFF):
            self._fail()
            return
        self.next = self.next * header.sample_rate // self.rate % frames
        self.frames = frames
        self.data_at = header.data_offset
        self.rate = header.sample_rate
        self.channels = header.channels
        self.is_float = header.is_float32()

        zero_bytes(self.memory + MUSIC_READ_BYTES, MUSIC_RING_BYTES)  # The filter also reads before the first frame.
        var filter = PolyphaseResampler()
        if self.rate != mixer.sample_rate:
            var arena = AudioArena(self.memory + MUSIC_READ_BYTES + MUSIC_RING_BYTES, PolyphaseResampler.required_bytes(1))
            _ = filter.init_in_arena(arena, self.rate, mixer.sample_rate, 1)
        ref voice = mixer._voice_ptr(Int(self.voice.slot))[]
        voice.clip = AudioClipDesc(self._pcm(), MUSIC_RING_FRAMES, self.channels, self.rate, True)
        voice.converter = filter
        var center = ConstantPowerPanner(mixer.sample_rate, 0.0, 1.0, 0.0)  # With the width of `ClipMixer.play_clip`
        var width = Float64(1.4142135623730951) if self.channels == 2 else Float64(1.0)
        voice.pan_l = Float32(center.target_l * width)
        voice.pan_r = Float32(center.target_r * width)

    def _decode(mut self):
        """Moves the chunk of the read buffer to the ring. A song that fits in the buffer stays there for its next loop."""
        comptime SCALE = Float32(1.0 / 32768.0)
        var ring = ptr_mut[Float32](self._pcm())
        var at = self.write * self.channels
        var mask = MUSIC_RING_FRAMES * self.channels - 1
        if self.is_float:
            var src = ptr_imm[Float32](self.memory)
            for i in range(self.held * self.channels):
                ring[unsafe_offset=(at + i) & mask] = sanitize_f32_scalar(src[unsafe_offset=i])
        else:
            var src = ptr_imm[Int16](self.memory)
            for i in range(self.held * self.channels):
                ring[unsafe_offset=(at + i) & mask] = Float32(src[unsafe_offset=i]) * SCALE
        self.write = (self.write + self.held) & (MUSIC_RING_FRAMES - 1)
        self.next = (self.next + self.held) % self.frames
        if self.held < self.frames:
            self.held = 0

    def _copy_seam(self):
        """Puts both ends of the ring side by side after it, as in a loaded clip, for the filter taps that cross them."""
        var ring = ptr_mut[Float32](self._pcm())
        var seam = (MUSIC_RING_FRAMES + RESAMP_HALF) * self.channels
        var mask = MUSIC_RING_FRAMES * self.channels - 1
        for i in range(2 * RESAMP_TAPS * self.channels):
            ring[unsafe_offset=seam + i] = ring[unsafe_offset=(i - RESAMP_TAPS * self.channels) & mask]
