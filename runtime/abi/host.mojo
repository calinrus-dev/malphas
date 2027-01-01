from std.benchmark import keep
from std.memory import OpaquePointer
from std.reflection import reflect
from std.sys import size_of
from std.utils import StaticTuple

from abi.constants import (
    AI_STATE_ERROR, AI_STATE_IDLE, AI_STATE_STREAMING, AI_STATE_THINKING, AI_STATE_TOOL_WAIT,
    AI_SUBMIT_CANCEL, AI_SUBMIT_CLEAR, AI_SUBMIT_HOST_OP, AI_SUBMIT_QUEUE, AI_SUBMIT_STEER,
    CURSOR_CROSSHAIR, CURSOR_DEFAULT, CURSOR_GRAB, CURSOR_GRABBING, CURSOR_POINTER,
    CURSOR_RESIZE_EW, CURSOR_RESIZE_NS, CURSOR_TEXT,
    EVENT_FOCUS_LOST, EVENT_GAMEPAD_AXIS, EVENT_GAMEPAD_BTN, EVENT_GAMEPAD_CONN, EVENT_KEY,
    EVENT_KEY_UP, EVENT_NONE, EVENT_POINTER_BTN, EVENT_POINTER_DELTA, EVENT_POINTER_MOV, EVENT_POINTER_SCROLL,
    EVENT_RESIZE, EVENT_TEXT_CHAR,
    FRAME_FLAG_CAMERA_WRITTEN, FRAME_FLAG_CLOSE_APPROVED, FRAME_FLAG_CLOSE_REQUEST,
    FRAME_FLAG_POINTER_CAPTURE, FRAME_FLAG_PROJECT, FRAME_FLAG_SCENE_WRITTEN, FRAME_FLAG_SHOW_GUIDES_OVERLAY,
    FRAME_FLAG_SIM_RUNNING, FRAME_FLAG_TOGGLE_FULLSCREEN,
    KEY_BACKSPACE, KEY_DELETE, KEY_DOWN, KEY_END, KEY_ENTER, KEY_ESC, KEY_F1, KEY_F5,
    KEY_F11, KEY_F12, KEY_HOME, KEY_LEFT, KEY_NONE, KEY_RIGHT, KEY_SPACE, KEY_TAB, KEY_UP,
    MALPHAS_ABI_VERSION, MESH_POOL_BUILTIN, MOD_ALT, MOD_CTRL, MOD_SHIFT,
    MOUSE_LEFT, MOUSE_MIDDLE, MOUSE_RELEASE_BIT, MOUSE_RIGHT,
    PLATFORM_ANDROID, PLATFORM_LINUX, PLATFORM_MACOS, PLATFORM_WIN64,
    RESOURCE_HOST_SWARM_HASH,
    STREAM_BACKEND_IO_URING, STREAM_BACKEND_NONE, STREAM_BACKEND_POSIX, STREAM_BACKEND_WIN32,
    SWARM_MODE_EXTERNAL_VOXEL, SWARM_MODE_FIELD, SWARM_MODE_ORBIT,
    VK_CAP_ASYNC_TRANSFER, VK_CAP_REBAR, VK_CAP_UMA_COHERENT,
    VOXEL_FLAG_EMISSIVE, VOXEL_FLAG_HIDDEN, VOXEL_META_FLAG_ARGB, VOXEL_META_FLAG_EMISSIVE,
)

comptime AllocPagesFn = def(UInt64, UInt32) thin abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]
comptime FreePagesFn = def(OpaquePointer[MutUntrackedOrigin], UInt64) thin abi("C") -> None
comptime DispatchJobsFn = def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None
comptime RegisterSchemaFn = def(OpaquePointer[ImmAnyOrigin], UInt32) thin abi("C") -> Int32
comptime LogMsgFn = def(UInt32, Pointer[UInt8, ImmAnyOrigin], UInt32) thin abi("C") -> None

comptime StreamSubmitFn = def(
    OpaquePointer[MutUntrackedOrigin],
    OpaquePointer[ImmAnyOrigin],
) thin abi("C") -> Int32
comptime StreamPollFn = def(
    OpaquePointer[MutUntrackedOrigin],
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
) thin abi("C") -> UInt32
comptime StreamWaitFn = def(
    OpaquePointer[MutUntrackedOrigin],
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
) thin abi("C") -> UInt32

comptime ReadFileFn = def(
    Pointer[UInt8, ImmAnyOrigin],
    OpaquePointer[MutUntrackedOrigin],
    UInt64,
    Pointer[UInt64, MutUntrackedOrigin],
) thin abi("C") -> Int32
comptime WriteFileFn = def(
    Pointer[UInt8, ImmAnyOrigin],
    OpaquePointer[ImmAnyOrigin],
    UInt64,
    UInt32,
) thin abi("C") -> Int32
comptime AiSubmitFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Pointer[UInt8, ImmAnyOrigin],
    UInt32,
    UInt32,
) thin abi("C") -> Int32
comptime AiConfigFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Pointer[UInt8, ImmAnyOrigin],
    UInt32,
    UInt32,
) thin abi("C") -> Int32
comptime AiPollStateFn = def(
    OpaquePointer[MutUntrackedOrigin],
    OpaquePointer[MutUntrackedOrigin],
    Pointer[UInt8, MutUntrackedOrigin],
    UInt32,
) thin abi("C") -> Int32
comptime AiPollToolFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Pointer[UInt32, MutUntrackedOrigin],
    Pointer[UInt8, MutUntrackedOrigin],
    UInt32,
) thin abi("C") -> Int32
comptime AiToolResultFn = def(
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
    Int32,
    Pointer[UInt8, ImmAnyOrigin],
) thin abi("C") -> Int32
comptime AiPublishCtxFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Pointer[UInt8, ImmAnyOrigin],
    UInt32,
    UInt32,
) thin abi("C") -> Int32
comptime TakeDropFn = def(OpaquePointer[MutUntrackedOrigin], Pointer[UInt8, MutUntrackedOrigin], UInt32) thin abi("C") -> Int32
comptime ImportGlbFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Optional[Pointer[UInt8, ImmAnyOrigin]],
    UInt32,
    OpaquePointer[MutUntrackedOrigin],
) thin abi("C") -> Int32
comptime AudioOpenFn = def(
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
    UInt32,
    UInt32,
) thin abi("C") -> Int32
comptime AudioCloseFn = def(OpaquePointer[MutUntrackedOrigin]) thin abi("C") -> None
comptime AudioPushPcmFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Pointer[Float32, ImmAnyOrigin],
    UInt32,
) thin abi("C") -> UInt32
comptime AudioTelemetryFn = def(
    OpaquePointer[MutUntrackedOrigin],
    OpaquePointer[MutUntrackedOrigin],
) thin abi("C") -> Int32
comptime AudioBakeFdtdFn = def(
    OpaquePointer[MutUntrackedOrigin],
    OpaquePointer[ImmAnyOrigin],
    Optional[Pointer[UInt8, ImmAnyOrigin]],
    Pointer[Float32, MutUntrackedOrigin],
) thin abi("C") -> Int32
comptime AudioNullPumpFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Pointer[Float32, MutUntrackedOrigin],
    UInt32,
) thin abi("C") -> Int32
comptime RemoveFileFn = def(Pointer[UInt8, ImmAnyOrigin], Pointer[UInt8, ImmAnyOrigin]) thin abi("C") -> Int32
comptime RenameFileFn = def(
    Pointer[UInt8, ImmAnyOrigin],
    Pointer[UInt8, ImmAnyOrigin],
    Pointer[UInt8, ImmAnyOrigin],
    UInt32,
) thin abi("C") -> Int32
comptime ListFilesFn = def(
    Pointer[UInt8, ImmAnyOrigin],
    Pointer[UInt8, ImmAnyOrigin],
    Optional[Pointer[FileEntry, MutUntrackedOrigin]],
    UInt32,
) thin abi("C") -> Int32
comptime SkinSetInstancesFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Optional[Pointer[UInt32, ImmAnyOrigin]],
    UInt32,
    Pointer[UInt32, MutUntrackedOrigin],
) thin abi("C") -> Int32
comptime SkinDescribeFn = def(
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
    OpaquePointer[MutUntrackedOrigin],
) thin abi("C") -> Int32
comptime SkinSetPaletteFn = def(
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
    Optional[Pointer[Float32, ImmAnyOrigin]],
    UInt32,
) thin abi("C") -> Int32
comptime SkinSetMorphFn = def(
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
    Optional[Pointer[Float32, ImmAnyOrigin]],
    UInt32,
) thin abi("C") -> Int32
comptime SwarmConfigureFn = def(
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
    UInt32,
) thin abi("C") -> Int32
comptime SwarmWriteVoxelsFn = def(
    OpaquePointer[MutUntrackedOrigin],
    UInt32,
    OpaquePointer[ImmAnyOrigin],
    UInt32,
) thin abi("C") -> Int32
comptime ParticleEmitFn = def(
    OpaquePointer[MutUntrackedOrigin],
    Pointer[ParticleEmitter, ImmAnyOrigin],
) thin abi("C") -> Int32


@fieldwise_init
struct InputEvent(TrivialRegisterPassable):
    var kind: UInt32
    var code: UInt32
    var x: Float32
    var y: Float32


@fieldwise_init
struct ComponentSchema(TrivialRegisterPassable):
    var schema_hash: UInt64
    var type_id: UInt32
    var element_size: UInt32
    var alignment: UInt32
    var flags: UInt32
    var reserved: UInt64


@always_inline
def _struct_at[T: TrivialRegisterPassable](addr: UInt64) -> Optional[T]:
    guard addr != 0 else:
        return None
    return Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(addr))[]


def _span_at[T: TrivialRegisterPassable](addr: UInt64, count: UInt32) -> Span[T, ImmAnyOrigin]:
    guard addr != 0 else:
        return Span[T, ImmAnyOrigin]()
    return Span[T, ImmAnyOrigin](unsafe_ptr=Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(addr)), length=Int(count))


@fieldwise_init
struct StreamReadDesc(TrivialRegisterPassable):
    """40-byte async read request descriptor (mirrors MalphasStreamReadDesc)."""
    var path_ptr: UInt64
    var dst_buf: OpaquePointer[MutUntrackedOrigin]
    var file_offset: UInt64
    var byte_count: UInt64
    var user_tag: UInt64


@fieldwise_init
struct StreamCompletion(TrivialRegisterPassable):
    """24-byte async read completion record (mirrors MalphasStreamCompletion)."""
    var user_tag: UInt64
    var bytes_read: UInt64
    var status: Int32
    var reserved: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0)


@fieldwise_init
struct StreamTable(TrivialRegisterPassable):
    """40-byte host async streaming bridge table (mirrors MalphasStreamTable)."""
    var ctx: OpaquePointer[MutUntrackedOrigin]
    var submit_fn: StreamSubmitFn
    var poll_fn: StreamPollFn
    var wait_fn: StreamWaitFn
    var ring_depth: UInt32
    var backend_kind: UInt32

    @staticmethod
    def at(addr: UInt64) -> Optional[Self]:
        return _struct_at[Self](addr)

    def submit(self, desc: StreamReadDesc) -> Int32:
        var copy = desc
        var res = self.submit_fn(self.ctx, Pointer(to=copy).unsafe_bitcast[NoneType]().as_imm())
        keep(copy)
        return res

    def poll[o: MutOrigin](self, dst: Span[StreamCompletion, o]) -> UInt32:
        if len(dst) == 0:
            return 0
        return self.poll_fn(
            self.ctx, dst.unsafe_ptr().unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](), UInt32(len(dst)),
        )

    def wait[o: MutOrigin](self, dst: Span[StreamCompletion, o]) -> UInt32:
        if len(dst) == 0:
            return 0
        return self.wait_fn(
            self.ctx, dst.unsafe_ptr().unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](), UInt32(len(dst)),
        )


@fieldwise_init
struct FileEntry(TrivialRegisterPassable):
    """80-byte entry of a folder (mirrors MalphasFileEntry)."""
    var name: StaticTuple[UInt8, 64]
    var size_bytes: UInt64
    var mtime_ns: UInt64


@fieldwise_init
struct FileTable(TrivialRegisterPassable):
    """32-byte table of file operations below a trusted root (mirrors MalphasFileTable, which gives the path rules)."""
    var remove_file_fn: RemoveFileFn
    var rename_file_fn: RenameFileFn
    var list_files_fn: ListFilesFn
    var save_root: UInt64

    def list(self, root: Pointer[UInt8, ImmAnyOrigin], folder: Pointer[UInt8, ImmAnyOrigin], files: Span[FileEntry, MutUntrackedOrigin]) -> Int:
        """Writes the first files of a folder below `root` and returns how many it has. Negative without the folder."""
        return Int(self.list_files_fn(root, folder, files.unsafe_ptr(), UInt32(len(files))))


struct HostIoTable(TrivialRegisterPassable):
    var read_file_fn: ReadFileFn
    var write_file_fn: WriteFileFn
    var audio_table_ptr: UInt64
    var render_table_ptr: UInt64
    var stream_table_ptr: UInt64
    var file_table_ptr: UInt64

    def __init__(
        out self, read_file_fn: ReadFileFn, write_file_fn: WriteFileFn, audio_table_ptr: UInt64, render_table_ptr: UInt64,
        stream_table_ptr: UInt64, file_table_ptr: UInt64 = 0,
    ):
        self.read_file_fn = read_file_fn
        self.write_file_fn = write_file_fn
        self.audio_table_ptr = audio_table_ptr
        self.render_table_ptr = render_table_ptr
        self.stream_table_ptr = stream_table_ptr
        self.file_table_ptr = file_table_ptr

    @staticmethod
    def at(addr: UInt64) -> Optional[Self]:
        """The table behind `FrameState.io_table_ptr`, or None on a host without file access."""
        return _struct_at[Self](addr)

    def stream_table(self) -> Optional[StreamTable]:
        return StreamTable.at(self.stream_table_ptr)

    def file_table(self) -> Optional[FileTable]:
        return _struct_at[FileTable](self.file_table_ptr)

    def read_file(self, path: Pointer[UInt8, ImmAnyOrigin], dst: Span[mut=True, UInt8, _], mut size: UInt64) -> Int32:
        """Reads the file at a C string path. `size` receives its length, also with -2 when `dst` is too small."""
        var length = UInt64(0)
        var rc = self.read_file_fn(
            path, dst.unsafe_ptr().unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](), UInt64(len(dst)),
            Pointer(to=length).unsafe_origin_cast[MutUntrackedOrigin](),
        )
        keep(length)
        size = length
        return rc

    def file_size(self, path: Pointer[UInt8, ImmAnyOrigin]) -> UInt64:
        """Length of the file at a C string path, or 0 when the host cannot open it."""
        var unused = Array[UInt8, 1](fill=0)
        var size = UInt64(0)
        var rc = self.read_file(path, Span(unused)[:0], size)
        return size if rc == 0 or rc == -2 else 0

    def write_file(self, path: Pointer[UInt8, ImmAnyOrigin], data: Span[UInt8, _], create_only: Bool = False) -> Int32:
        """Replaces the file at a C string path. With `create_only` an existing file stays as it is."""
        return self.write_file_fn(
            path, data.unsafe_ptr().as_imm().unsafe_bitcast[NoneType](), UInt64(len(data)), UInt32(create_only),
        )

    def can_create_only(self) -> Bool:
        """Whether the host honors `create_only`. One that does answers 1 to an empty path."""
        var empty = StaticString("\0")
        return self.write_file(empty.unsafe_ptr(), empty.as_bytes()[:0], True) == 1


@fieldwise_init
struct AnimClipDesc(TrivialRegisterPassable):
    """40-byte read-only descriptor of one baked animation clip (mirrors MalphasAnimClipDesc)."""
    var channels_ptr: UInt64
    var times_ptr: UInt64
    var values_ptr: UInt64
    var channel_count: UInt32
    var keyframe_count: UInt32
    var duration: Float32
    var looping: UInt32

    @staticmethod
    def zero() -> Self:
        return Self(0, 0, 0, 0, 0, 0.0, 0)


@fieldwise_init
struct SkinDesc(TrivialRegisterPassable):  # 64 bytes, read-only: one skinned or morphed mesh slot (mirrors MalphasSkinDesc)
    var mesh_index: UInt32
    var joint_count: UInt32
    var vertex_count: UInt32
    var generation: UInt32
    var parents_ptr: UInt64
    var inv_bind_ptr: UInt64
    var bind_trs_ptr: UInt64
    var clip_count: UInt32
    var morph_target_count: UInt32
    var clips_ptr: UInt64
    var morph_weights_ptr: UInt64  # Valid until `skin_generation` changes, like the other pointers

    @staticmethod
    def zero() -> Self: return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


@fieldwise_init
struct VoxelInstance32(TrivialRegisterPassable):
    """32-byte GPU Swarm external voxel instance (mirrors MalphasVoxelInstance32)."""
    var pos_x: Float32
    var pos_y: Float32
    var pos_z: Float32
    var scale: Float32
    var color_argb: UInt32
    var damage_u8_packed: UInt32
    var mesh_id: UInt32
    var flags: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0.0, 0.0, 0.0, 0.0, 0, 0, 0, 0)


@fieldwise_init
struct SwarmTable(TrivialRegisterPassable):
    """32-byte host GPU Swarm service table (mirrors MalphasSwarmTable)."""
    var ctx: OpaquePointer[MutUntrackedOrigin]
    var configure: SwarmConfigureFn
    var write_voxels: SwarmWriteVoxelsFn
    var max_entities: UInt32
    var particle_table_offset: UInt32


@fieldwise_init
struct ParticleEmitter(TrivialRegisterPassable):
    """80-byte burst of GPU particles (mirrors MalphasParticleEmitter, which gives the units)."""
    var pos_x: Float32
    var pos_y: Float32
    var pos_z: Float32
    var radius: Float32
    var dir_x: Float32
    var dir_y: Float32
    var dir_z: Float32
    var speed: Float32
    var color_r: Float32
    var color_g: Float32
    var color_b: Float32
    var size: Float32
    var spread: Float32
    var lifetime: Float32
    var gravity: Float32
    var drag: Float32
    var restitution: Float32
    var floor_y: Float32
    var stretch: Float32
    var count: UInt32


@fieldwise_init
struct ParticleTable(TrivialRegisterPassable):
    """24-byte host GPU particle table (mirrors MalphasParticleTable)."""
    var ctx: OpaquePointer[MutUntrackedOrigin]
    var emit: ParticleEmitFn
    var capacity: UInt32
    var max_emits: UInt32


def host_emit_particles(swarm_table_addr: UInt64, emitter: ParticleEmitter) -> Int32:
    """Queues a burst for the next frame. Project systems read the address from RESOURCE_HOST_SWARM_HASH."""
    guard swarm_table_addr != 0 else:
        return -1
    var swarm = Pointer[SwarmTable, ImmAnyOrigin](unsafe_from_address=Int(swarm_table_addr))
    var offset = Int(swarm[].particle_table_offset)
    guard offset != 0 else:
        return -1
    var table = Pointer[ParticleTable, ImmAnyOrigin](unsafe_from_address=Int(swarm_table_addr) + offset)
    return table[].emit(table[].ctx, Pointer(to=emitter))


@fieldwise_init
struct HostRenderTable(TrivialRegisterPassable):
    """64-byte host render service table (mirrors MalphasHostRenderTable)."""
    var ctx: OpaquePointer[MutUntrackedOrigin]
    var skin_set_instances: SkinSetInstancesFn
    var skin_describe: SkinDescribeFn
    var skin_set_palette: SkinSetPaletteFn
    var skin_generation: UInt64
    var skin_set_morph_weights: SkinSetMorphFn
    var surface_ptr: UInt64
    var import_glb: ImportGlbFn

    @staticmethod
    def at(addr: UInt64) -> Optional[Self]:
        """The table behind `HostIoTable.render_table_ptr`, or None on a host without a renderer."""
        return _struct_at[Self](addr)

    def _import(self, path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32) -> Tuple[Int32, GlbImport]:
        var imported = GlbImport.empty()
        # NULL on Android. An Optional of a function takes 16 bytes, so the field cannot be one.
        var import_fn = self.import_glb
        guard Pointer(to=import_fn).unsafe_bitcast[UInt64]()[] != 0 else:
            return (Int32(-1), imported)
        var rc = import_fn(
            self.ctx, path, mesh, Pointer(to=imported).unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](),
        )
        keep(imported)
        return (rc, imported)

    def load_glb(self, path: Pointer[UInt8, ImmAnyOrigin]) -> Tuple[Int32, GlbImport]:
        """Adds the .glb at a C string path to the pools of the renderer. The code is 0 when the second value describes it."""
        return self._import(path, 0)

    def stage_glb(self, path: Pointer[UInt8, ImmAnyOrigin]) -> Tuple[Int32, GlbImport]:
        """Like `load_glb`, but the file joins the pools with the next `glb_of` or `load_glb`. Its ids hold if that succeeds."""
        return self._import(path, 1)

    def replace_glb(self, path: Pointer[UInt8, ImmAnyOrigin], mesh: UInt32) -> Tuple[Int32, GlbImport]:
        """Like `stage_glb`, but the file takes the place of the import that `mesh` belongs to, which the host then frees."""
        return self._import(path, mesh)

    def glb_of(self, mesh: UInt32) -> Optional[GlbImport]:
        """The .glb that a mesh of the pool comes from, or None for one of the pack."""
        var found = self._import(None, mesh)
        return found[1] if found[0] == 0 else None


@fieldwise_init
struct AudioTelemetry(TrivialRegisterPassable):
    var callbacks_total: UInt64
    var frames_total: UInt64
    var xruns: UInt64
    var sample_rate: UInt32
    var channels: UInt32
    var latency_frames: UInt32
    var backend_id: UInt32
    var cpu_load_x100: UInt32
    var is_running: UInt32
    var ftz_daz_active: UInt32
    var ring_fill_frames: UInt32
    var device_count: UInt32
    var fdtd_gpu_bakes: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


@fieldwise_init
struct FdtdBakeDesc(TrivialRegisterPassable):
    var nx: UInt32
    var ny: UInt32
    var nz: UInt32
    var sample_rate: UInt32
    var num_steps: UInt32
    var pml_width: UInt32
    var src_x: UInt32
    var src_y: UInt32
    var src_z: UInt32
    var dst_x: UInt32
    var dst_y: UInt32
    var dst_z: UInt32
    var dx_m: Float32
    var speed_of_sound: Float32
    var normalize_ir: UInt32
    var reserved: UInt32


@fieldwise_init
struct AudioTable(TrivialRegisterPassable):
    var ctx: OpaquePointer[MutUntrackedOrigin]
    var open_stream: AudioOpenFn
    var close_stream: AudioCloseFn
    var push_pcm: AudioPushPcmFn
    var get_telemetry: AudioTelemetryFn
    var bake_fdtd_ir: AudioBakeFdtdFn
    var pump_null: AudioNullPumpFn
    var reserved0: UInt64


@fieldwise_init
struct AiStatus(TrivialRegisterPassable):
    var state: UInt32
    var queued_count: UInt32
    var response_seq: UInt32
    var text_len: UInt32
    var prompt_tokens: UInt32
    var completion_tokens: UInt32
    var total_tokens: UInt32
    var est_cost_microusd: UInt32
    var provider_id: UInt32
    var ipc_clients: UInt32
    var active_tool_count: UInt32
    var error_code: UInt32
    var reserved0: UInt64
    var reserved1: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


@fieldwise_init
struct AiBridgeTable(TrivialRegisterPassable):
    var ctx: OpaquePointer[MutUntrackedOrigin]
    var submit_prompt: AiSubmitFn
    var configure: AiConfigFn
    var poll_state: AiPollStateFn
    var poll_tool_req: AiPollToolFn
    var submit_tool_result: AiToolResultFn
    var publish_scene_ctx: AiPublishCtxFn
    var take_drop: TakeDropFn

    def poll_reply(self, text: Span[mut=True, UInt8, _], mut status: AiStatus) -> Int32:
        """Reads the provider status and the newest reply. Not 0 while a request is open."""
        var polled = AiStatus.empty()
        var rc = self.poll_state(
            self.ctx, Pointer(to=polled).unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](),
            text.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](), UInt32(len(text)),
        )
        keep(polled)
        status = polled
        return rc

    def next_tool_request(self, json: Span[mut=True, UInt8, _], mut id: UInt32) -> Bool:
        """Takes one pending tool call as a C string, together with the id that its result must carry."""
        var polled = UInt32(0)
        var rc = self.poll_tool_req(
            self.ctx, Pointer(to=polled).unsafe_origin_cast[MutUntrackedOrigin](),
            json.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](), UInt32(len(json)),
        )
        keep(polled)
        id = polled
        return rc == 1

    def next_drop(self, path: Span[mut=True, UInt8, _]) -> Int:
        """Takes the oldest file dropped on the window, as a C string path. Returns its length, or 0 if none waits."""
        return Int(self.take_drop(self.ctx, path.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](), UInt32(len(path))))


@fieldwise_init
struct GlbInstance(TrivialRegisterPassable):
    var position: StaticTuple[Float32, 3]
    var size: Float32
    var base_color: StaticTuple[Float32, 4]
    var emissive: StaticTuple[Float32, 3]
    var emissive_strength: Float32
    var roughness: Float32
    var metallic: Float32
    var alpha_cutoff: Float32
    var alpha_mode: UInt32
    var mesh: UInt32
    var material: UInt32
    var name_offset: UInt32
    var name_length: UInt32


@fieldwise_init
struct GlbMesh(TrivialRegisterPassable):
    """24-byte triangle list of an imported mesh (mirrors MalphasGlbMesh)."""
    var positions: Pointer[Float32, ImmUntrackedOrigin]
    var indices: Pointer[UInt32, ImmUntrackedOrigin]
    var vertex_count: UInt32
    var index_count: UInt32


@fieldwise_init
struct GlbImport(TrivialRegisterPassable):
    var instances_ptr: UInt64
    var meshes_ptr: UInt64
    var names_ptr: UInt64
    var instance_count: UInt32
    var mesh_count: UInt32
    var first_mesh_id: UInt32
    var first_material_id: UInt32
    var message: StaticTuple[UInt8, 96]

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, StaticTuple[UInt8, 96](fill=0))

    def mesh_of(self, mesh: UInt32) -> Optional[GlbMesh]:
        """The triangles of a mesh of the pool that belongs to this file. The host keeps them with its renderer."""
        guard mesh >= self.first_mesh_id and mesh - self.first_mesh_id < self.mesh_count else:
            return None
        return _struct_at[GlbMesh](self.meshes_ptr + UInt64(Int(mesh - self.first_mesh_id) * size_of[GlbMesh]()))

    def instances(self) -> Span[GlbInstance, ImmAnyOrigin]:
        """One entry per object of the file, in memory that the host keeps with its renderer."""
        return _span_at[GlbInstance](self.instances_ptr, self.instance_count)

    def name_of(self, item: GlbInstance) -> Span[UInt8, ImmAnyOrigin]:
        """The UTF-8 name of the node of an object, in the same memory. Empty for a node without one."""
        return _span_at[UInt8](self.names_ptr + UInt64(item.name_offset), item.name_length)


@fieldwise_init
struct VkCaps(TrivialRegisterPassable):
    var api_version: UInt32
    var hw_ray_query: UInt32
    var subgroup_size: UInt32
    var unified_memory: UInt32
    var vram_bytes: UInt64
    var picked_entity_id: UInt64
    var bda_ui_primitives: UInt64
    var bda_light_guides: UInt64
    var device_name_hash: UInt64
    var transfer_caps: UInt32
    var max_gpu_instances: UInt32


@fieldwise_init
struct GpuTelemetry(TrivialRegisterPassable):
    var total_gpu_us: Float32
    var scene_scatter_us: Float32
    var swarm_step_us: Float32
    var tlas_build_us: Float32
    var hiz_cull_us: Float32
    var vis_raster_us: Float32
    var hiz_build_us: Float32
    var sirius_us: Float32
    var resolve_ui_us: Float32
    var vram_frag_ratio: Float32
    var rg_pass_count: UInt32
    var draw_p1_count: UInt32
    var draw_p2_count: UInt32
    var frustum_culled: UInt32
    var hiz_occluded: UInt32
    var telemetry_valid: UInt32
    var vram_used_bytes: UInt64
    var vram_reserved_bytes: UInt64
    var vram_active_blocks: UInt32
    var vram_active_allocs: UInt32
    var rt_enabled: UInt32
    var rt_blas_count: UInt32
    var mesh_count: UInt32
    var material_count: UInt32
    var pbr_tex_count: UInt32
    var swarm_count: UInt32
    var reserved0: UInt32
    var reserved1: UInt32
    var swarm_table_ptr: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
            0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        )

    @staticmethod
    def at(addr: UInt64) -> Optional[Self]:
        """The counters behind `FrameState.gpu_telemetry_ptr`, or None on a host without a GPU."""
        return _struct_at[Self](addr)


@fieldwise_init
struct FrameState(TrivialRegisterPassable):
    var frame_index: UInt64
    var dt_seconds: Float32
    var time_seconds: Float32
    var fb_width: UInt32
    var fb_height: UInt32
    var dpi_scale: Float32
    var input_count: UInt32
    var mouse_x: Float32
    var mouse_y: Float32
    var request_idle_wait: UInt32
    var ui_primitive_count: UInt32
    var active_entity_count: UInt32
    var sirius_guiding_enabled: UInt32
    var ray_tier: UInt32
    var frame_flags: UInt32
    var world_state_ptr: UInt64
    var input_events_ptr: UInt64
    var ui_primitives_ptr: UInt64
    var light_guides_ptr: UInt64
    var upload_ring_ptr: UInt64
    var camera_gpu_ptr: UInt64
    var io_table_ptr: UInt64
    var ui_atlas_rgba_ptr: UInt64
    var upload_ring_capacity: UInt32
    var dirty_packet_count: UInt32
    var ui_primitive_capacity: UInt32
    var selected_entity_id: UInt32
    var vp_x: UInt32
    var vp_y: UInt32
    var vp_w: UInt32
    var vp_h: UInt32
    var cursor_shape: UInt32
    var key_modifiers: UInt32
    var pick_drain_frames: UInt32
    var ui_atlas_dirty: UInt32
    var ai_bridge_ptr: UInt64
    var gpu_telemetry_ptr: UInt64

    def io_table(self) -> Optional[HostIoTable]:
        return HostIoTable.at(self.io_table_ptr)

    def render_table(self) -> Optional[HostRenderTable]:
        """The services of the renderer, or None on a host without one."""
        var io = self.io_table()
        return HostRenderTable.at(io.value().render_table_ptr) if io else None

    def gpu_telemetry(self) -> Optional[GpuTelemetry]:
        return GpuTelemetry.at(self.gpu_telemetry_ptr)

    def ai_bridge(self) -> Optional[AiBridgeTable]:
        """The agent services of the host, or None on a host without them."""
        return _struct_at[AiBridgeTable](self.ai_bridge_ptr)

    def input_events(self) -> Span[InputEvent, ImmAnyOrigin]:
        """The input since the previous frame, oldest first."""
        guard self.input_events_ptr != 0 else:
            return Span[InputEvent, ImmAnyOrigin]()
        return Span[InputEvent, ImmAnyOrigin](
            unsafe_ptr=Pointer[InputEvent, ImmAnyOrigin](unsafe_from_address=Int(self.input_events_ptr)),
            length=Int(self.input_count),
        )


@fieldwise_init
struct HostTable(TrivialRegisterPassable):
    var abi_version: UInt32
    var platform_id: UInt32
    var alloc_pages_fn: AllocPagesFn
    var free_pages_fn: FreePagesFn
    var dispatch_jobs_fn: DispatchJobsFn
    var register_schema_fn: RegisterSchemaFn
    var log_msg_fn: LogMsgFn
    var vk_caps: Pointer[VkCaps, MutUntrackedOrigin]
    var frame_state: Pointer[FrameState, MutUntrackedOrigin]


def verify_abi_sizes():
    comptime assert size_of[InputEvent]() == 16, "InputEvent must be 16 bytes"
    comptime assert size_of[ComponentSchema]() == 32, "ComponentSchema must be 32 bytes"
    comptime assert size_of[StreamReadDesc]() == 40, "StreamReadDesc must be 40 bytes"
    comptime assert size_of[StreamCompletion]() == 24, "StreamCompletion must be 24 bytes"
    comptime assert size_of[StreamTable]() == 40, "StreamTable must be 40 bytes"
    comptime assert size_of[HostIoTable]() == 48, "HostIoTable must be 48 bytes"
    comptime assert size_of[FileEntry]() == 80, "FileEntry must be 80 bytes"
    comptime assert size_of[FileTable]() == 32, "FileTable must be 32 bytes"
    comptime assert size_of[AnimClipDesc]() == 40, "AnimClipDesc must be 40 bytes"
    comptime assert size_of[SkinDesc]() == 64 and reflect[SkinDesc].field_offset[name="morph_weights_ptr"]() == 56, "SkinDesc must be 64B with morph_weights_ptr at 56"
    comptime assert size_of[VoxelInstance32]() == 32, "VoxelInstance32 must be 32 bytes"
    comptime assert size_of[SwarmTable]() == 32, "SwarmTable must be 32 bytes"
    comptime assert size_of[ParticleEmitter]() == 80, "ParticleEmitter must be 80 bytes"
    comptime assert size_of[ParticleTable]() == 24, "ParticleTable must be 24 bytes"
    comptime assert size_of[HostRenderTable]() == 64, "HostRenderTable must be 64 bytes"
    comptime assert size_of[AudioTelemetry]() == 64, "AudioTelemetry must be 64 bytes"
    comptime assert size_of[FdtdBakeDesc]() == 64, "FdtdBakeDesc must be 64 bytes"
    comptime assert size_of[AudioTable]() == 64, "AudioTable must be 64 bytes"
    comptime assert size_of[AiStatus]() == 64, "AiStatus must be 64 bytes"
    comptime assert size_of[AiBridgeTable]() == 64, "AiBridgeTable must be 64 bytes"
    comptime assert size_of[GlbInstance]() == 80, "GlbInstance must be 80 bytes"
    comptime assert size_of[GlbMesh]() == 24, "GlbMesh must be 24 bytes"
    comptime assert size_of[GlbImport]() == 136, "GlbImport must be 136 bytes"
    comptime assert size_of[VkCaps]() == 64, "VkCaps must be 64 bytes"
    comptime assert size_of[GpuTelemetry]() == 128, "GpuTelemetry must be 128 bytes"
    comptime assert size_of[FrameState]() == 192, "FrameState must be 192 bytes"
    comptime assert size_of[HostTable]() == 64, "HostTable must be 64 bytes"
