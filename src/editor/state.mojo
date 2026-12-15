from std.utils import StaticTuple
from abi.host import AiStatus
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import SLAB_SMALL_BYTES, SLAB_SMALL_2K_BYTES, SLAB_MEDIUM_BYTES
from ecs.world import (
    EcsWorld,
    PREFAB_MONOLITH,
    PREFAB_AMBER,
    PREFAB_EMERALD,
    PREFAB_PEDESTAL,
    PREFAB_WALL_CRIMSON,
    PREFAB_WALL_TEAL,
    PREFAB_WALL_BACK,
    PREFAB_COLUMN,
    PREFAB_LIGHT_CANOPY,
    PREFAB_CHROME_ORB,
    PREFAB_GOLD_ORB,
)
from audio import MalphasAudioWorld
from physics import PhysicsWorld
from rhi.planner import CameraDataGPU
from ui.ui import (
    ACCENT_COUNT,
    UiColorPickerState,
    UiContext,
    UiRect,
    UiScrollState,
    rgba8,
    ui_emit_bytes_ctx,
    ui_format_f32_into,
    ui_measure_bytes_ctx,
    ui_set_theme,
)

# Strictly isolated Editor state module: NEVER imported by runtime or entry_player.mojo.
comptime WORKBENCH_SCHEMA_HASH: UInt64 = 0x6D616C7068617309
comptime HIERARCHY_SCHEMA_HASH: UInt64 = 0x6869657261726304

comptime EDITOR_MODE_EDIT: UInt32 = 0
comptime EDITOR_MODE_PLAY: UInt32 = 1
comptime EDITOR_MODE_PAUSED: UInt32 = 2

comptime VIEW_MODE_3D: UInt32 = 0
comptime VIEW_MODE_2D: UInt32 = 1
comptime VIEW_MODE_UI: UInt32 = 2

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

comptime GIZMO_MODE_MOVE: UInt32 = 0
comptime GIZMO_MODE_ROTATE: UInt32 = 1
comptime GIZMO_MODE_SCALE: UInt32 = 2

comptime GIZMO_AXIS_NONE: UInt32 = 0
comptime GIZMO_AXIS_X: UInt32 = 1
comptime GIZMO_AXIS_Y: UInt32 = 2
comptime GIZMO_AXIS_Z: UInt32 = 3
comptime GIZMO_AXIS_XY: UInt32 = 4
comptime GIZMO_AXIS_XZ: UInt32 = 5
comptime GIZMO_AXIS_YZ: UInt32 = 6
comptime GIZMO_AXIS_UNIFORM: UInt32 = 7

comptime BOTTOM_TAB_CONSOLE: UInt32 = 0
comptime BOTTOM_TAB_ASSETS: UInt32 = 1

comptime ASSET_FILTER_ALL: UInt32 = 0
comptime ASSET_FILTER_GEOM: UInt32 = 1
comptime ASSET_FILTER_ORBS: UInt32 = 2
comptime ASSET_FILTER_ARCH: UInt32 = 3

comptime VP_DRAG_NONE: UInt32 = 0
comptime VP_DRAG_ORBIT: UInt32 = 1
comptime VP_DRAG_PAN: UInt32 = 2

comptime FLY_KEY_W: UInt32 = 1 << 0
comptime FLY_KEY_S: UInt32 = 1 << 1
comptime FLY_KEY_A: UInt32 = 1 << 2
comptime FLY_KEY_D: UInt32 = 1 << 3
comptime FLY_KEY_Q: UInt32 = 1 << 4
comptime FLY_KEY_E: UInt32 = 1 << 5

# Entity ID high-bit partition matching shaders/visibility.slang
comptime VIS_ENTITY_GPU_SWARM_BIT: UInt32 = 0x80000000
comptime VIS_ENTITY_EDITOR_GIZMO_BIT: UInt32 = 0x40000000
comptime VIS_ENTITY_ID_MASK: UInt32 = 0x3FFFFFFF

comptime UNDO_MAX_SLOTS: Int = 32
comptime CHECKPOINT_MAX_SLOTS: Int = 8
comptime UNDO_DEFAULT_SNAP_BYTES: UInt64 = 65536
comptime UNDO_MAX_SNAP_BYTES: UInt64 = 4194304
comptime PIE_DEFAULT_SNAP_BYTES: UInt64 = 131072
comptime EXPANDED_WORDS: Int = 64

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
struct UndoEntry(TrivialRegisterPassable):
    """One PAL-backed exact-handle binary snapshot entry in the Undo/Redo timeline."""
    var buf_ptr: UInt64
    var buf_cap: UInt64
    var byte_len: UInt64
    var selected_eid: UInt64
    var merge_key: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, INVALID_ENTITY, 0)


struct UndoStack(Copyable, Movable):
    """Fixed-capacity PAL-backed binary snapshot Undo/Redo stack with drag coalescing."""
    var entries: StaticTuple[UndoEntry, UNDO_MAX_SLOTS]
    var count: Int32
    var cursor: Int32

    def __init__(out self):
        self.entries = StaticTuple[UndoEntry, UNDO_MAX_SLOTS](fill=UndoEntry.empty())
        self.count = 0
        self.cursor = -1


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

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            0, 0, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0,
            0.0, 0.0, 6.7, 0.0, 0.72, 0.0, 0.0, StaticTuple[UInt8, 32](fill=0),
        )


struct CheckpointBank(Copyable, Movable):
    """8-slot anchored RAM time-travel checkpoint bank (slot 0 never evicted by agent bursts)."""
    var slots: StaticTuple[CheckpointEntry, CHECKPOINT_MAX_SLOTS]
    var next_id: UInt32
    var next_named_slot: Int32

    def __init__(out self):
        self.slots = StaticTuple[CheckpointEntry, CHECKPOINT_MAX_SLOTS](fill=CheckpointEntry.empty())
        self.next_id = 1
        self.next_named_slot = 1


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


def _init_ascii_tuple[N: Int](s: StringSlice, mut out_len: Int32) -> StaticTuple[UInt8, N]:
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
        self.auto_approve_tools = 1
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


struct EditorWorldState(Copyable, Movable):
    """PAL-owned persistent Godot-class Workbench + EcsWorld preserved across hot-reloads."""
    var schema_hash: UInt64
    var reload_count: UInt32
    var mode: UInt32
    var last_fb_width: UInt32
    var last_fb_height: UInt32
    var selected_entity_id: UInt64
    var hovered_entity_id: UInt64
    var show_light_guide_lobes: UInt32
    var layout_dirty: UInt32
    var atlas_uploaded: UInt32
    var ui_atlas_ptr: UInt64
    var ui_atlas_bytes: UInt64

    var left_w: Float32
    var right_w: Float32
    var bottom_h: Float32
    var left_collapsed: UInt32
    var right_collapsed: UInt32
    var viewport_maximized: UInt32
    var view_mode: UInt32
    var shortcuts_open: UInt32
    var ortho_zoom: Float32
    var ortho_pan_x: Float32
    var ortho_pan_y: Float32
    var custom_accent_rgba: UInt32
    var accent_picker: UiColorPickerState
    var mat_tint_rgba: UInt32
    var mat_picker: UiColorPickerState
    var ai: AiUiState
    var tree_scroll: UiScrollState
    var insp_scroll: UiScrollState
    var tree_search_buf: StaticTuple[UInt8, 64]
    var tree_search_len: Int32
    var collapsed_bits: StaticTuple[UInt64, EXPANDED_WORDS]
    var comp_collapsed_mask: UInt64

    var gizmo_mode: UInt32
    var gizmo_hover_axis: UInt32
    var gizmo_drag_axis: UInt32
    var gizmo_drag_start_mx: Float32
    var gizmo_drag_start_my: Float32
    var gizmo_drag_start_x: Float32
    var gizmo_drag_start_y: Float32
    var gizmo_drag_start_z: Float32
    var gizmo_drag_start_yaw: Float32
    var gizmo_drag_start_angle: Float32
    var gizmo_axis_sx: Float32
    var gizmo_axis_sy: Float32
    var gizmo_axis2_sx: Float32
    var gizmo_axis2_sy: Float32
    var vp_drag_mode: UInt32
    var vp_drag_last_x: Float32
    var vp_drag_last_y: Float32
    var keys_held_mask: UInt32
    var pending_pick_click: UInt32
    var last_cam: CameraDataGPU

    var pie_snapshot_ptr: UInt64
    var pie_snapshot_cap: UInt64
    var pie_snapshot_len: UInt64
    var pie_saved_selected: UInt64
    var pie_saved_yaw: Float32
    var pie_saved_pitch: Float32
    var pie_saved_dist: Float32
    var pie_saved_tx: Float32
    var pie_saved_ty: Float32
    var pie_saved_tz: Float32
    var pie_physics_enabled: UInt32
    var physics: PhysicsWorld
    var audio: MalphasAudioWorld

    var status_buf: StaticTuple[UInt8, 96]
    var status_len: Int32

    var now_s: Float32
    var console_open: UInt32
    var bottom_tab: UInt32
    var profiler_open: UInt32
    var console_h: Float32
    var console_scroll: UiScrollState
    var asset_scroll: UiScrollState
    var asset_filter: UInt32
    var asset_spawn_seq: UInt32
    var asset_drag_active: UInt32
    var asset_drag_idx: Int32
    var asset_drag_wx: Float32
    var asset_drag_wy: Float32
    var asset_drag_wz: Float32
    var ecs_dag_built: UInt32
    var ecs_dag_waves: UInt32
    var ecs_dag_sys_count: UInt32
    var ecs_dag_wave_counts: StaticTuple[UInt8, 8]
    var pak_scanned: UInt32
    var pak_ok: UInt32
    var pak_entry_count: UInt32
    var pak_mesh_count: UInt32
    var pak_tex_count: UInt32
    var pak_mat_count: UInt32
    var pak_total_bytes: UInt64
    var pak_name_buf: StaticTuple[UInt8, 48]
    var pak_name_len: Int32
    var log_lines: StaticTuple[LogLine, LOG_CAP]
    var log_total: UInt32

    var ctx_menu_open: UInt32
    var ctx_menu_x: Float32
    var ctx_menu_y: Float32
    var ctx_menu_eid: UInt64

    var undo: UndoStack
    var checkpoints: CheckpointBank
    var ui_ctx: UiContext
    var ecs: EcsWorld

    def __init__(out self):
        self.schema_hash = WORKBENCH_SCHEMA_HASH
        self.reload_count = 0
        self.mode = EDITOR_MODE_EDIT
        self.last_fb_width = 0
        self.last_fb_height = 0
        self.selected_entity_id = INVALID_ENTITY
        self.hovered_entity_id = INVALID_ENTITY
        self.show_light_guide_lobes = 0
        self.layout_dirty = 1
        self.atlas_uploaded = 0
        self.ui_atlas_ptr = 0
        self.ui_atlas_bytes = 0
        self.left_w = 248.0
        self.right_w = 308.0
        self.bottom_h = 28.0
        self.left_collapsed = 0
        self.right_collapsed = 0
        self.viewport_maximized = 0
        self.view_mode = VIEW_MODE_3D
        self.shortcuts_open = 0
        self.ortho_zoom = 3.6
        self.ortho_pan_x = 0.0
        self.ortho_pan_y = 0.85
        self.custom_accent_rgba = 0
        self.accent_picker = UiColorPickerState()
        self.mat_tint_rgba = rgba8(16, 185, 129)
        self.mat_picker = UiColorPickerState()
        self.ai = AiUiState()
        self.tree_scroll = UiScrollState.init()
        self.insp_scroll = UiScrollState.init()
        self.tree_search_buf = StaticTuple[UInt8, 64](fill=0)
        self.tree_search_len = 0
        self.collapsed_bits = StaticTuple[UInt64, EXPANDED_WORDS](fill=0)
        self.comp_collapsed_mask = 0
        self.gizmo_mode = GIZMO_MODE_MOVE
        self.gizmo_hover_axis = GIZMO_AXIS_NONE
        self.gizmo_drag_axis = GIZMO_AXIS_NONE
        self.gizmo_drag_start_mx = 0.0
        self.gizmo_drag_start_my = 0.0
        self.gizmo_drag_start_x = 0.0
        self.gizmo_drag_start_y = 0.0
        self.gizmo_drag_start_z = 0.0
        self.gizmo_drag_start_yaw = 0.0
        self.gizmo_drag_start_angle = 0.0
        self.gizmo_axis_sx = 1.0
        self.gizmo_axis_sy = 0.0
        self.gizmo_axis2_sx = 0.0
        self.gizmo_axis2_sy = 1.0
        self.vp_drag_mode = VP_DRAG_NONE
        self.vp_drag_last_x = 0.0
        self.vp_drag_last_y = 0.0
        self.keys_held_mask = 0
        self.pending_pick_click = 0
        self.last_cam = CameraDataGPU.identity()
        self.pie_snapshot_ptr = 0
        self.pie_snapshot_cap = 0
        self.pie_snapshot_len = 0
        self.pie_saved_selected = INVALID_ENTITY
        self.pie_saved_yaw = -0.26
        self.pie_saved_pitch = 0.16
        self.pie_saved_dist = 6.05
        self.pie_saved_tx = 0.18
        self.pie_saved_ty = 1.08
        self.pie_saved_tz = -0.45
        self.pie_physics_enabled = 1
        self.physics = PhysicsWorld.empty()
        self.audio = MalphasAudioWorld.empty()
        self.status_buf = StaticTuple[UInt8, 96](fill=0)
        self.status_len = 0
        self.now_s = 0.0
        self.console_open = 0
        self.bottom_tab = BOTTOM_TAB_CONSOLE
        self.profiler_open = 0
        self.console_h = 168.0
        self.console_scroll = UiScrollState.init()
        self.asset_scroll = UiScrollState.init()
        self.asset_filter = ASSET_FILTER_ALL
        self.asset_spawn_seq = 0
        self.asset_drag_active = 0
        self.asset_drag_idx = -1
        self.asset_drag_wx = 0.0
        self.asset_drag_wy = 0.75
        self.asset_drag_wz = 0.0
        self.ecs_dag_built = 0
        self.ecs_dag_waves = 0
        self.ecs_dag_sys_count = 0
        self.ecs_dag_wave_counts = StaticTuple[UInt8, 8](fill=0)
        self.pak_scanned = 0
        self.pak_ok = 0
        self.pak_entry_count = 0
        self.pak_mesh_count = 0
        self.pak_tex_count = 0
        self.pak_mat_count = 0
        self.pak_total_bytes = 0
        self.pak_name_buf = StaticTuple[UInt8, 48](fill=0)
        self.pak_name_len = 0
        self.log_lines = StaticTuple[LogLine, LOG_CAP](fill=LogLine.empty())
        self.log_total = 0
        self.ctx_menu_open = 0
        self.ctx_menu_x = 0.0
        self.ctx_menu_y = 0.0
        self.ctx_menu_eid = INVALID_ENTITY
        self.undo = UndoStack()
        self.checkpoints = CheckpointBank()
        self.ui_ctx = UiContext()
        self.ecs = EcsWorld.empty()


@always_inline
def editor_is_expanded(state: EditorWorldState, entity_id: UInt64) -> Bool:
    var idx = Int(entity_index(entity_id))
    var word = idx >> 6
    if word < 0 or word >= EXPANDED_WORDS:
        return True
    return ((state.collapsed_bits[word] >> UInt64(idx & 63)) & 1) == 0


@always_inline
def editor_set_expanded(mut state: EditorWorldState, entity_id: UInt64, expanded: Bool):
    var idx = Int(entity_index(entity_id))
    var word = idx >> 6
    if word < 0 or word >= EXPANDED_WORDS:
        return
    var bit = UInt64(1) << UInt64(idx & 63)
    if expanded:
        state.collapsed_bits[word] = state.collapsed_bits[word] & ~bit
    else:
        state.collapsed_bits[word] = state.collapsed_bits[word] | bit


@always_inline
def editor_toggle_expanded(mut state: EditorWorldState, entity_id: UInt64):
    editor_set_expanded(state, entity_id, not editor_is_expanded(state, entity_id))


def editor_log(mut state: EditorWorldState, level: UInt8, msg: StringSlice):
    """Appends a timestamped entry to the fixed Console ring buffer (oldest overwritten)."""
    var line = LogLine.empty()
    var b = msg.as_bytes()
    var n = min(len(b), LOG_TEXT_CAP)
    for i in range(n):
        line.text[i] = b[i]
    line.length = UInt8(n)
    line.level = level
    line.time_s = state.now_s
    state.log_lines[Int(state.log_total % UInt32(LOG_CAP))] = line
    state.log_total += 1
    if state.console_open != 0:
        state.console_scroll.scroll_y = 1e9  # follow tail; clamped by ui_scroll_begin


@always_inline
def editor_log_count(state: EditorWorldState) -> Int:
    return min(Int(state.log_total), LOG_CAP)


@always_inline
def editor_log_at(state: EditorWorldState, i: Int) -> LogLine:
    """i = 0 is the oldest retained entry."""
    var first = Int(state.log_total) - editor_log_count(state)
    return state.log_lines[(first + i) % LOG_CAP]


def editor_set_status(mut state: EditorWorldState, msg: StringSlice, level: UInt8 = LOG_INFO):
    var b = msg.as_bytes()
    var n = min(len(b), 95)
    for i in range(n):
        state.status_buf[i] = b[i]
    state.status_buf[n] = 0
    state.status_len = Int32(n)
    editor_log(state, level, msg)


def editor_toggle_theme(mut state: EditorWorldState):
    var light = not state.ui_ctx.theme.is_light
    ui_set_theme(state.ui_ctx, light, state.ui_ctx.theme.accent_id, state.custom_accent_rgba)
    state.layout_dirty = 1
    editor_set_status(state, "Theme: Light" if light else "Theme: Dark")


def editor_set_custom_accent(mut state: EditorWorldState, rgba: UInt32):
    state.custom_accent_rgba = rgba
    ui_set_theme(state.ui_ctx, state.ui_ctx.theme.is_light, state.ui_ctx.theme.accent_id, rgba)
    state.layout_dirty = 1


def editor_cycle_accent(mut state: EditorWorldState):
    var nxt = (state.ui_ctx.theme.accent_id + 1) % ACCENT_COUNT
    state.custom_accent_rgba = 0
    ui_set_theme(state.ui_ctx, state.ui_ctx.theme.is_light, nxt, 0)
    state.layout_dirty = 1
    if nxt == 0:
        editor_set_status(state, "Accent: Cobalt")
    elif nxt == 1:
        editor_set_status(state, "Accent: Steel")
    elif nxt == 2:
        editor_set_status(state, "Accent: Amber")
    elif nxt == 3:
        editor_set_status(state, "Accent: Sage")
    else:
        editor_set_status(state, "Accent: Crimson")


def ai_chat_append_bytes(
    mut state: EditorWorldState,
    role: UInt8,
    ptr: Pointer[UInt8, ImmutAnyOrigin],
    length: Int,
):
    if length <= 0:
        return
    var msg = AiChatMessage.empty()
    var n = min(length, AI_MSG_CAP - 1)
    for i in range(n):
        var ch = ptr[unsafe_offset=i]
        msg.text[i] = 32 if (ch == 10 or ch == 13 or ch == 9) else ch
    msg.length = UInt16(n)
    msg.role = role
    msg.time_s = state.now_s
    state.ai.messages[Int(state.ai.msg_total % UInt32(AI_CHAT_CAP))] = msg
    state.ai.msg_total += 1
    state.ai.scroll.scroll_y = 1e9
    state.layout_dirty = 1


def ai_chat_append_str(mut state: EditorWorldState, role: UInt8, text: StringSlice):
    var b = text.as_bytes()
    ai_chat_append_bytes(
        state, role, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(b.unsafe_ptr())), len(b)
    )


@always_inline
def ai_chat_count(state: EditorWorldState) -> Int:
    return min(Int(state.ai.msg_total), AI_CHAT_CAP)


@always_inline
def ai_chat_at(state: EditorWorldState, i: Int) -> AiChatMessage:
    var first = Int(state.ai.msg_total) - ai_chat_count(state)
    return state.ai.messages[(first + i) % AI_CHAT_CAP]


# =========================================================================
# Freestanding Zero-Alloc ASCII Formatting & Label Helpers
# =========================================================================
@always_inline
def fmt_str(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, s: StringSlice):
    var b = s.as_bytes()
    var n = min(len(b), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = b[i]
    pos += n


@always_inline
def fmt_string(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, s: String):
    var b = s.as_bytes()
    var n = min(len(b), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = b[i]
    pos += n


@always_inline
def fmt_bytes(
    buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int,
    src: Pointer[UInt8, ImmutAnyOrigin], src_len: Int,
):
    var n = min(max(src_len, 0), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = src[unsafe_offset=i]
    pos += n


def fmt_u64(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: UInt64):
    if pos >= cap:
        return
    if val == 0:
        buf[unsafe_offset=pos] = 48
        pos += 1
        return
    var rev = StaticTuple[UInt8, 24](fill=0)
    var tmp = val
    var n = 0
    while tmp > 0 and n < 24:
        rev[n] = UInt8(48 + Int(tmp % 10))
        tmp //= 10
        n += 1
    for i in range(n):
        if pos < cap:
            buf[unsafe_offset=pos] = rev[n - 1 - i]
            pos += 1


def fmt_i32(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: Int32):
    if val < 0:
        if pos < cap:
            buf[unsafe_offset=pos] = 45
            pos += 1
        fmt_u64(buf, pos, cap, UInt64(-Int64(val)))
    else:
        fmt_u64(buf, pos, cap, UInt64(val))


def fmt_f32(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: Float32, decimals: Int = 2):
    if pos >= cap:
        return
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf) + pos)
    pos += ui_format_f32_into(val, decimals, dst, cap - pos)


@always_inline
def _ascii_lower(c: UInt8) -> UInt8:
    return c + 32 if (c >= 65 and c <= 90) else c


def ascii_contains_ci(
    hay_ptr: Pointer[UInt8, ImmutAnyOrigin], hay_len: Int,
    needle_ptr: Pointer[UInt8, ImmutAnyOrigin], needle_len: Int,
) -> Bool:
    if needle_len <= 0:
        return True
    if hay_len < needle_len:
        return False
    for i in range(hay_len - needle_len + 1):
        var ok = True
        for j in range(needle_len):
            if _ascii_lower(hay_ptr[unsafe_offset=i + j]) != _ascii_lower(needle_ptr[unsafe_offset=j]):
                ok = False
                break
        if ok:
            return True
    return False


def ui_label_bytes(
    mut ctx: UiContext, rect: UiRect,
    bytes_ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int,
    color_rgba8: UInt32 = 0, font_size: Float32 = 0.0,
    align_right: Bool = False, align_center: Bool = False,
):
    if length <= 0 or not ctx.clip.rect_visible(rect):
        return
    var fs = ctx.theme.font_sm if font_size <= 0.0 else font_size
    var col = ctx.theme.text_primary if color_rgba8 == 0 else color_rgba8
    var tw = ui_measure_bytes_ctx(ctx, bytes_ptr, length, fs)
    var tx = rect.x
    if align_center:
        tx = rect.x + max((rect.w - tw) * 0.5, Float32(0.0))
    elif align_right:
        tx = rect.x + max(rect.w - tw, Float32(0.0))
    var ty = rect.y + (rect.h - fs) * 0.5
    var cl = ctx.clip.current().intersect(rect)
    _ = ui_emit_bytes_ctx(ctx, tx, ty, bytes_ptr, length, fs, col, cl)


@always_inline
def prefab_display_name(prefab_id: UInt32) -> StaticString:
    if prefab_id == PREFAB_MONOLITH:
        return "Raven Monolith"
    if prefab_id == PREFAB_AMBER:
        return "Armillary Gyro"
    if prefab_id == PREFAB_EMERALD:
        return "Jade Toroid"
    if prefab_id == PREFAB_PEDESTAL:
        return "Sanctum Floor"
    if prefab_id == PREFAB_WALL_CRIMSON:
        return "Brise-Soleil Wall"
    if prefab_id == PREFAB_WALL_TEAL:
        return "Travertine Wall"
    if prefab_id == PREFAB_WALL_BACK:
        return "Emerald Apse"
    if prefab_id == PREFAB_COLUMN:
        return "Fluted Pilaster"
    if prefab_id == PREFAB_LIGHT_CANOPY:
        return "Skylight Cove"
    if prefab_id == PREFAB_CHROME_ORB:
        return "Obsidian Basin"
    if prefab_id == PREFAB_GOLD_ORB:
        return "Brass Inlays"
    return "Entity"


@always_inline
def slab_tier_name(slab_bytes: UInt32) -> String:
    if Int(slab_bytes) <= SLAB_SMALL_BYTES:
        return String("1K")
    if Int(slab_bytes) <= SLAB_SMALL_2K_BYTES:
        return String("2K")
    if Int(slab_bytes) <= SLAB_MEDIUM_BYTES:
        return String("4K")
    return String("16K")
