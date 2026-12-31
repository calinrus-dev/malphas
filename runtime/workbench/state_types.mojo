"""Workbench log, document, undo, checkpoint, recovery, and AI transcript sub-structs."""

from std.utils import StaticTuple
from abi.host import AiStatus
from ecs.archetype import DEFAULT_MAX_ENTITIES, INVALID_ENTITY
from ui.ui import UiScrollState
from vfs.vfs import MsceneCamera, MSCENE_SIRIUS_GUIDING, MSCENE_SIRIUS_SHOW_LOBES
from workbench.project import ProjectSpec

comptime AI_PROVIDER_OPENROUTER: UInt32 = 0
comptime AI_PROVIDER_OPENAI: UInt32 = 1
comptime AI_PROVIDER_ANTHROPIC: UInt32 = 2
comptime AI_PROVIDER_GEMINI: UInt32 = 3
comptime AI_PROVIDER_OLLAMA: UInt32 = 4
comptime AI_PROVIDER_CODEX: UInt32 = 5
comptime AI_PROVIDER_CLAUDE_CODE: UInt32 = 6
comptime AI_PROVIDER_ANTIGRAVITY: UInt32 = 7
comptime AI_PROVIDER_CUSTOM: UInt32 = 8
comptime AI_PROVIDER_COUNT: UInt32 = 9

comptime AI_ROLE_USER: UInt8 = 0
comptime AI_ROLE_ASSISTANT: UInt8 = 1
comptime AI_ROLE_TOOL: UInt8 = 2
comptime AI_ROLE_SYSTEM: UInt8 = 3
comptime AI_CHAT_CAP: Int = 32
comptime AI_MSG_CAP: Int = 192

comptime UNDO_MAX_SLOTS: Int = 32
comptime CHECKPOINT_MAX_SLOTS: Int = 8
comptime UNDO_DEFAULT_SNAP_BYTES: UInt64 = 65536
comptime UNDO_MAX_HELD_BYTES: UInt64 = 512 * 1024 * 1024  # All steps of the history
comptime PIE_DEFAULT_SNAP_BYTES: UInt64 = 131072
comptime EXPANDED_WORDS: Int = DEFAULT_MAX_ENTITIES // 64

comptime LOG_INFO: UInt8 = 0
comptime LOG_WARN: UInt8 = 1
comptime LOG_ERR: UInt8 = 2
comptime LOG_CAP: Int = 64
comptime LOG_TEXT_CAP: Int = 80


@fieldwise_init
struct LogLine(TrivialRegisterPassable):
    """One timestamped, leveled Console entry (fixed-size, zero-alloc)."""
    var text: StaticTuple[UInt8, LOG_TEXT_CAP]
    var length: UInt8
    var level: UInt8
    var time_s: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(StaticTuple[UInt8, LOG_TEXT_CAP](fill=0), 0, LOG_INFO, 0.0)


@fieldwise_init
struct SceneDocument(TrivialRegisterPassable):
    """The save destination and lighting associated with one side of Open or New."""
    var name: StaticTuple[UInt8, 32]
    var name_len: Int32
    var saved_epoch: UInt32
    var saved: UInt64
    var guiding: UInt32
    var lobes: UInt32
    var saved_flags: UInt32
    var saved_camera: MsceneCamera
    var untitled: Bool
    var animate_demo: Bool
    var project: ProjectSpec
    var identity: UInt64  # Set by New and Open, kept by Save As. Scopes checkpoints.
    var disk: UInt64  # Hash of the scene file last read or written, 0 if none.

    @staticmethod
    def empty() -> Self:
        return Self(
            StaticTuple[UInt8, 32](fill=0), 0, 0, 0, 1, 0,
            MSCENE_SIRIUS_GUIDING, MsceneCamera.default(), False, False, ProjectSpec.empty(), 0, 0,
        )

    def flags(self) -> UInt32:
        return self.guiding * MSCENE_SIRIUS_GUIDING | self.lobes * MSCENE_SIRIUS_SHOW_LOBES


@fieldwise_init
struct UndoEntry(TrivialRegisterPassable):
    """One PAL-backed exact-handle binary snapshot entry in the Undo/Redo timeline."""
    var buf_ptr: UInt64
    var buf_cap: UInt64
    var byte_len: UInt64
    var selected_eid: UInt64
    var merge_key: UInt64
    var revision: UInt64
    var action: UInt16
    var source: UInt8
    var other_document: SceneDocument
    var other_camera: MsceneCamera

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, INVALID_ENTITY, 0, 0, 0, 0, SceneDocument.empty(), MsceneCamera.default())


struct UndoStack(Copyable, Movable):
    """Fixed-capacity PAL-backed binary snapshot Undo/Redo stack with drag coalescing."""
    var entries: StaticTuple[UndoEntry, UNDO_MAX_SLOTS]
    var count: Int32
    var cursor: Int32
    var serial: UInt64
    var failed: Bool
    var active_source: UInt8
    var human_edit_after_agent: Bool

    def __init__(out self):
        self.entries = StaticTuple[UndoEntry, UNDO_MAX_SLOTS](fill=UndoEntry.empty())
        self.count = 0
        self.cursor = -1
        self.serial = 0
        self.failed = False
        self.active_source = 0
        self.human_edit_after_agent = False


@fieldwise_init
struct CheckpointEntry(TrivialRegisterPassable):
    """One anchored RAM scene+camera checkpoint (slot 0 = un-evictable auto:pre-agent, slots 1..7 = named)."""
    var buf_ptr: UInt64
    var buf_cap: UInt64
    var byte_len: UInt64
    var selected_eid: UInt64
    var id: UInt32
    var alive_count: UInt32
    var view_mode: UInt32
    var occupied: UInt8
    var label_len: UInt8
    var pad0: UInt16
    var cam_yaw: Float32
    var cam_pitch: Float32
    var cam_dist: Float32
    var cam_tx: Float32
    var cam_ty: Float32
    var cam_tz: Float32
    var time_s: Float32
    var label: StaticTuple[UInt8, 32]
    var document: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            0, 0, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0,
            0.0, 0.0, 6.7, 0.0, 0.72, 0.0, 0.0, StaticTuple[UInt8, 32](fill=0), 0,
        )


struct CheckpointBank(Copyable, Movable):
    """8-slot anchored RAM time-travel checkpoint bank (slot 0 never evicted by agent bursts)."""
    var slots: StaticTuple[CheckpointEntry, CHECKPOINT_MAX_SLOTS]
    var next_id: UInt32
    var next_named_slot: Int32
    var active_document: UInt64

    def __init__(out self):
        self.active_document = 0
        self.slots = StaticTuple[CheckpointEntry, CHECKPOINT_MAX_SLOTS](fill=CheckpointEntry.empty())
        self.next_id = 1
        self.next_named_slot = 1


struct RecoverySession(Copyable, Movable):
    """One recovery copy per project and scene. A copy left by an earlier run is kept until the user decides."""
    var captured: UInt64
    var captured_flags: UInt32
    var captured_camera: MsceneCamera
    var next_attempt_s: Float64
    var retry_s: Float64
    var path: StaticTuple[UInt8, 304]
    var owns: Bool  # This session wrote or opened the copy at `path`.
    var pending: Bool  # A copy from an earlier run awaits Recover or Discard.

    def __init__(out self):
        self.captured = 0
        self.captured_flags = 0xFFFFFFFF
        self.captured_camera = MsceneCamera.default()
        self.next_attempt_s = 0
        self.retry_s = 0
        self.path = StaticTuple[UInt8, 304](fill=0)
        self.owns = False
        self.pending = False


@fieldwise_init
struct AiChatMessage(TrivialRegisterPassable):
    """One fixed-size AI chat transcript entry (user, assistant, tool, or system)."""
    var text: StaticTuple[UInt8, AI_MSG_CAP]
    var length: UInt16
    var role: UInt8
    var pad: UInt8
    var time_s: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(StaticTuple[UInt8, AI_MSG_CAP](fill=0), 0, AI_ROLE_SYSTEM, 0, 0.0)


def _init_ascii_tuple[N: Int](s: StringSpan, mut out_len: Int32) -> StaticTuple[UInt8, N]:
    var buf = StaticTuple[UInt8, N](fill=0)
    var b = s.as_bytes()
    var n = min(len(b), N - 1)
    for i in range(n):
        buf[i] = b[i]
    out_len = Int32(n)
    return buf


struct AiUiState(Copyable, Movable):
    """Dockable Agentic AI Assistant panel state, provider/model config, queue preview, and transcript."""
    var open: UInt32
    var panel_w: Float32
    var settings_open: UInt32
    var provider_id: UInt32
    var model_idx: UInt32
    var auto_approve_tools: UInt32
    var writes_locked: UInt32
    var agent_burst_armed: UInt32
    var config_dirty: UInt32
    var temperature: Float32
    var max_tokens: Int32
    var prompt_buf: StaticTuple[UInt8, 256]
    var prompt_len: Int32
    var model_buf: StaticTuple[UInt8, 96]
    var model_len: Int32
    var endpoint_buf: StaticTuple[UInt8, 128]
    var endpoint_len: Int32
    var key_env_buf: StaticTuple[UInt8, 64]
    var key_env_len: Int32
    var queued_preview: StaticTuple[UInt8, 128]
    var queued_preview_len: Int32
    var scroll: UiScrollState
    var messages: StaticTuple[AiChatMessage, AI_CHAT_CAP]
    var msg_total: UInt32
    var last_status: AiStatus
    var last_response_seq: UInt32
    var last_ctx_publish_s: Float32
    var tool_exec_count: UInt32

    def __init__(out self):
        self.open = 0
        self.panel_w = 328.0
        self.settings_open = 0
        self.provider_id = AI_PROVIDER_OPENROUTER
        self.model_idx = 0
        self.auto_approve_tools = 0
        self.writes_locked = 0
        self.agent_burst_armed = 1
        self.config_dirty = 1
        self.temperature = 0.2
        self.max_tokens = 2048
        self.prompt_buf = StaticTuple[UInt8, 256](fill=0)
        self.prompt_len = 0
        self.model_len = 0
        self.model_buf = _init_ascii_tuple[96]("anthropic/claude-sonnet-4", self.model_len)
        self.endpoint_len = 0
        self.endpoint_buf = _init_ascii_tuple[128]("https://openrouter.ai/api/v1/chat/completions", self.endpoint_len)
        self.key_env_len = 0
        self.key_env_buf = _init_ascii_tuple[64]("OPENROUTER_API_KEY", self.key_env_len)
        self.queued_preview = StaticTuple[UInt8, 128](fill=0)
        self.queued_preview_len = 0
        self.scroll = UiScrollState.init()
        self.messages = StaticTuple[AiChatMessage, AI_CHAT_CAP](fill=AiChatMessage.empty())
        self.msg_total = 0
        self.last_status = AiStatus.empty()
        self.last_response_seq = 0
        self.last_ctx_publish_s = -10.0
        self.tool_exec_count = 0
