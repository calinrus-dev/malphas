from std.utils import StaticTuple
from abi.host import (
    AI_STATE_ERROR,
    AI_STATE_IDLE,
    AI_STATE_STREAMING,
    AI_STATE_THINKING,
    AI_STATE_TOOL_WAIT,
    AI_SUBMIT_CANCEL,
    AI_SUBMIT_CLEAR,
    AI_SUBMIT_HOST_OP,
    AI_SUBMIT_QUEUE,
    AI_SUBMIT_STEER,
    AiBridgeTable,
    AllocPagesFn,
    FrameState,
    FreePagesFn,
    MOD_CTRL,
)
from workbench.commands import (
    CMD_CHECKPOINT_RESTORE,
    CMD_CHECKPOINT_SAVE,
    CMD_SRC_HUMAN,
    EditorCommand,
    editor_dispatch_command,
)
from ui.ui import (
    ICON_AI_SPARK,
    ICON_CLOSE,
    ICON_CODE,
    ICON_QUEUE,
    ICON_SEND,
    ICON_SETTINGS,
    ICON_STEER,
    ICON_STOP,
    ICON_TRASH,
    UiRect,
    ui_begin_row,
    ui_button,
    ui_checkbox,
    ui_emit_icon_ctx,
    ui_end_container,
    ui_float_scrubber,
    ui_icon_button,
    ui_id,
    ui_label,
    ui_next_rect,
    ui_panel,
    ui_scroll_begin,
    ui_scroll_end,
    ui_text_input,
)
from workbench.state import (
    AI_PROVIDER_ANTHROPIC,
    AI_PROVIDER_ANTIGRAVITY,
    AI_PROVIDER_CLAUDE_CODE,
    AI_PROVIDER_CODEX,
    AI_PROVIDER_COUNT,
    AI_PROVIDER_CUSTOM,
    AI_PROVIDER_GEMINI,
    AI_PROVIDER_OLLAMA,
    AI_PROVIDER_OPENAI,
    AI_PROVIDER_OPENROUTER,
    AI_ROLE_ASSISTANT,
    AI_ROLE_SYSTEM,
    AI_ROLE_TOOL,
    AI_ROLE_USER,
    EditorWorldState,
    ai_chat_append_bytes,
    ai_chat_append_str,
    ai_chat_at,
    ai_chat_count,
    editor_set_status,
    fmt_bytes,
    fmt_f32,
    fmt_str,
    fmt_u64,
    ui_label_bytes,
)


def _set_buf[N: Int](mut dst: StaticTuple[UInt8, N], mut out_len: Int32, s: StringSpan):
    var b = s.as_bytes()
    var n = min(len(b), N - 1)
    for i in range(n):
        dst[i] = b[i]
    dst[n] = 0
    out_len = Int32(n)


def _provider_name(pid: UInt32) -> String:
    if pid == AI_PROVIDER_OPENROUTER: return String("OpenRouter")
    if pid == AI_PROVIDER_OPENAI: return String("OpenAI")
    if pid == AI_PROVIDER_ANTHROPIC: return String("Anthropic")
    if pid == AI_PROVIDER_GEMINI: return String("Gemini")
    if pid == AI_PROVIDER_OLLAMA: return String("Ollama Local")
    if pid == AI_PROVIDER_CODEX: return String("Codex CLI")
    if pid == AI_PROVIDER_CLAUDE_CODE: return String("Claude Code")
    if pid == AI_PROVIDER_ANTIGRAVITY: return String("Antigravity IPC")
    return String("Custom API")


def _apply_provider_defaults(mut state: EditorWorldState, pid: UInt32):
    state.ai.provider_id = pid % AI_PROVIDER_COUNT
    state.ai.model_idx = 0
    if state.ai.provider_id == AI_PROVIDER_OPENROUTER:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "anthropic/claude-sonnet-4")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "https://openrouter.ai/api/v1/chat/completions")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "OPENROUTER_API_KEY")
    elif state.ai.provider_id == AI_PROVIDER_OPENAI:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "gpt-5.4")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "https://api.openai.com/v1/chat/completions")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "OPENAI_API_KEY")
    elif state.ai.provider_id == AI_PROVIDER_ANTHROPIC:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "claude-sonnet-4-5")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "https://api.anthropic.com/v1/messages")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "ANTHROPIC_API_KEY")
    elif state.ai.provider_id == AI_PROVIDER_GEMINI:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "gemini-2.5-pro")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "GEMINI_API_KEY")
    elif state.ai.provider_id == AI_PROVIDER_OLLAMA:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "qwen2.5-coder:14b")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "http://127.0.0.1:11434/v1/chat/completions")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "")
    elif state.ai.provider_id == AI_PROVIDER_CODEX:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "codex-cli")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "local://codex")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "OPENAI_API_KEY")
    elif state.ai.provider_id == AI_PROVIDER_CLAUDE_CODE:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "claude-code-cli")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "local://claude")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "ANTHROPIC_API_KEY")
    elif state.ai.provider_id == AI_PROVIDER_ANTIGRAVITY:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "antigravity-ipc")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "unix:///tmp/malphas-ai.sock")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "")
    else:
        _set_buf[96](state.ai.model_buf, state.ai.model_len, "custom-model")
        _set_buf[128](state.ai.endpoint_buf, state.ai.endpoint_len, "http://127.0.0.1:8000/v1/chat/completions")
        _set_buf[64](state.ai.key_env_buf, state.ai.key_env_len, "CUSTOM_API_KEY")
    state.ai.config_dirty = 1
    state.layout_dirty = 1


def _cycle_model_preset(mut state: EditorWorldState):
    state.ai.model_idx = (state.ai.model_idx + 1) % 4
    var m = state.ai.model_idx
    if state.ai.provider_id == AI_PROVIDER_OPENROUTER:
        if m == 0: _set_buf[96](state.ai.model_buf, state.ai.model_len, "anthropic/claude-sonnet-4")
        elif m == 1: _set_buf[96](state.ai.model_buf, state.ai.model_len, "openai/gpt-5.4")
        elif m == 2: _set_buf[96](state.ai.model_buf, state.ai.model_len, "google/gemini-2.5-pro")
        else: _set_buf[96](state.ai.model_buf, state.ai.model_len, "deepseek/deepseek-r1")
    elif state.ai.provider_id == AI_PROVIDER_OPENAI:
        if m == 0: _set_buf[96](state.ai.model_buf, state.ai.model_len, "gpt-5.4")
        elif m == 1: _set_buf[96](state.ai.model_buf, state.ai.model_len, "o3-mini")
        elif m == 2: _set_buf[96](state.ai.model_buf, state.ai.model_len, "gpt-4.1")
        else: _set_buf[96](state.ai.model_buf, state.ai.model_len, "gpt-4.1-mini")
    elif state.ai.provider_id == AI_PROVIDER_ANTHROPIC:
        if m == 0: _set_buf[96](state.ai.model_buf, state.ai.model_len, "claude-sonnet-4-5")
        elif m == 1: _set_buf[96](state.ai.model_buf, state.ai.model_len, "claude-opus-4-1")
        else: _set_buf[96](state.ai.model_buf, state.ai.model_len, "claude-3-5-haiku-latest")
    elif state.ai.provider_id == AI_PROVIDER_GEMINI:
        if m == 0: _set_buf[96](state.ai.model_buf, state.ai.model_len, "gemini-2.5-pro")
        elif m == 1: _set_buf[96](state.ai.model_buf, state.ai.model_len, "gemini-2.5-flash")
        else: _set_buf[96](state.ai.model_buf, state.ai.model_len, "gemini-2.0-flash")
    elif state.ai.provider_id == AI_PROVIDER_OLLAMA:
        if m == 0: _set_buf[96](state.ai.model_buf, state.ai.model_len, "qwen2.5-coder:14b")
        elif m == 1: _set_buf[96](state.ai.model_buf, state.ai.model_len, "deepseek-r1:14b")
        elif m == 2: _set_buf[96](state.ai.model_buf, state.ai.model_len, "llama3.3:latest")
        else: _set_buf[96](state.ai.model_buf, state.ai.model_len, "mistral:latest")
    state.ai.config_dirty = 1
    state.layout_dirty = 1


def _submit_prompt(mut state: EditorWorldState, frame: FrameState, mode: UInt32):
    if state.ai.prompt_len <= 0:
        return
    var p_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.prompt_buf)))
    var n = Int(state.ai.prompt_len)
    ai_chat_append_bytes(state, AI_ROLE_USER, p_im, n)

    # Save short preview when queued behind active work
    var qn = min(n, 120)
    for i in range(qn):
        state.ai.queued_preview[i] = state.ai.prompt_buf[i]
    state.ai.queued_preview[qn] = 0
    state.ai.queued_preview_len = Int32(qn)

    if frame.ai_bridge_ptr != 0:
        var br = Pointer[AiBridgeTable, ImmAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]
        _ = br.submit_prompt(br.ctx, p_im, UInt32(n), mode)
        editor_set_status(state, "AI steered immediately" if mode == AI_SUBMIT_STEER else "Prompt sent to AI")
    else:
        ai_chat_append_str(state, AI_ROLE_SYSTEM, "Host AI runtime offline (run via pal_posix).")

    state.ai.prompt_len = 0
    state.ai.prompt_buf[0] = 0
    state.layout_dirty = 1


def draw_ai_panel(
    mut state: EditorWorldState,
    mut frame: FrameState,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Dockable Agentic AI Assistant panel: provider/model selector, safety/time-travel bar, token/cost, queue & steer."""
    if rect.w <= 1.0 or rect.h <= 1.0:
        return
    var th = state.ui_ctx.theme
    ui_panel(state.ui_ctx, rect, th.bg_panel, 0, 0, 0)
    var pad = th.pad_sm
    var gap = th.pad_xs
    var hdr_h = th.header_height + th.scaled(4.0)
    var bsz = th.scaled(22.0)

    # 1. Header bar: spark icon + title + state pill + settings / clear / close
    var cl = state.ui_ctx.clip.current().intersect(rect)
    var ico_s = th.scaled(14.0)
    _ = ui_emit_icon_ctx(state.ui_ctx, rect.x + pad, rect.y + (hdr_h - ico_s) * 0.5, ico_s, ICON_AI_SPARK, th.accent, cl)
    ui_label(state.ui_ctx, UiRect(rect.x + pad + ico_s + gap, rect.y, th.scaled(116.0), hdr_h), String("AI ASSISTANT"), th.text_secondary, th.font_sm)

    var ast = state.ai.last_status.state
    var st_lbl = String("THINK") if ast == AI_STATE_THINKING else (String("STREAM") if ast == AI_STATE_STREAMING else (String("TOOL") if ast == AI_STATE_TOOL_WAIT else (String("ERR") if ast == AI_STATE_ERROR else String("READY"))))
    var st_col = th.accent if (ast == AI_STATE_THINKING or ast == AI_STATE_STREAMING) else (th.warning if ast == AI_STATE_TOOL_WAIT else (th.danger if ast == AI_STATE_ERROR else th.success))
    var bx = rect.x1() - pad - bsz * 3.0 - gap * 2.0
    var by = rect.y + (hdr_h - bsz) * 0.5
    var pill_w = th.scaled(52.0)
    var pill_r = UiRect(bx - pill_w - gap, rect.y + (hdr_h - th.scaled(18.0)) * 0.5, pill_w, th.scaled(18.0))
    ui_panel(state.ui_ctx, pill_r, th.bg_card, st_col, th.radius_sm, 1)
    ui_label(state.ui_ctx, pill_r, st_lbl, st_col, th.font_sm, False, True)

    if ui_icon_button(state.ui_ctx, ui_id("ai_cfg_btn"), UiRect(bx, by, bsz, bsz), ICON_SETTINGS, state.ai.settings_open != 0, 0, String("AI settings")):
        state.ai.settings_open = 0 if state.ai.settings_open != 0 else 1
        state.layout_dirty = 1
    bx += bsz + gap
    if ui_icon_button(state.ui_ctx, ui_id("ai_clr_btn"), UiRect(bx, by, bsz, bsz), ICON_TRASH, False, 0, String("Clear chat & queue")):
        state.ai.msg_total = 0
        state.ai.queued_preview_len = 0
        if frame.ai_bridge_ptr != 0:
            var br = Pointer[AiBridgeTable, ImmAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]
            _ = br.submit_prompt(br.ctx, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.prompt_buf))), 0, AI_SUBMIT_CLEAR)
        state.layout_dirty = 1
    bx += bsz + gap
    if ui_icon_button(state.ui_ctx, ui_id("ai_hide_btn"), UiRect(bx, by, bsz, bsz), ICON_CLOSE, False, 0, String("Hide AI  Ctrl+I")):
        state.ai.open = 0
        state.layout_dirty = 1

    # 2. Provider + Model Selector Row
    var y = rect.y + hdr_h
    var inner_w = max(rect.w - pad * 2.0, Float32(120.0))
    var row_h = th.scaled(24.0)
    var prov_w = min(inner_w * Float32(0.35), th.scaled(110.0))
    # The CLI and IPC providers take no model, endpoint, key or sampling settings.
    var pid = state.ai.provider_id
    var http = pid != AI_PROVIDER_CODEX and pid != AI_PROVIDER_CLAUDE_CODE and pid != AI_PROVIDER_ANTIGRAVITY
    if ui_button(state.ui_ctx, ui_id("ai_prov_cyc"), UiRect(rect.x + pad, y, prov_w, row_h), _provider_name(state.ai.provider_id), False):
        _apply_provider_defaults(state, (state.ai.provider_id + 1) % AI_PROVIDER_COUNT)
    if http:
        var mp_w = th.scaled(46.0)
        var mod_x = rect.x + pad + prov_w + gap
        var mod_w = max(inner_w - prov_w - mp_w - gap * 2.0, Float32(48.0))
        var m_res = ui_text_input(
            state.ui_ctx, ui_id("ai_model_in"), UiRect(mod_x, y, mod_w, row_h),
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.ai.model_buf))),
            state.ai.model_len, 96, String("model-id"),
        )
        if m_res.changed or m_res.committed:
            state.ai.config_dirty = 1
        if pid != AI_PROVIDER_CUSTOM and ui_button(state.ui_ctx, ui_id("ai_mod_cyc"), UiRect(mod_x + mod_w + gap, y, mp_w, row_h), String("Next")):
            _cycle_model_preset(state)
    y += row_h + gap

    # 3. Token Usage + Cost + Queue Telemetry Strip
    var tok_r = UiRect(rect.x + pad, y, inner_w, th.scaled(20.0))
    ui_panel(state.ui_ctx, tok_r, th.bg_card, th.border_subtle, th.radius_sm, 1)
    var tbuf = Array[UInt8, 96](fill=0)
    var tp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(tbuf.unsafe_ptr()))
    var tn = 0
    fmt_str(tp, tn, 96, "TOK "); fmt_u64(tp, tn, 96, UInt64(state.ai.last_status.total_tokens))
    fmt_str(tp, tn, 96, " ("); fmt_u64(tp, tn, 96, UInt64(state.ai.last_status.prompt_tokens))
    fmt_str(tp, tn, 96, "/"); fmt_u64(tp, tn, 96, UInt64(state.ai.last_status.completion_tokens))
    fmt_str(tp, tn, 96, ") | $")
    var dollars = Float32(state.ai.last_status.est_cost_microusd) / Float32(1000000.0)
    fmt_f32(tp, tn, 96, dollars, 4)
    fmt_str(tp, tn, 96, " | Q:"); fmt_u64(tp, tn, 96, UInt64(state.ai.last_status.queued_count))
    ui_label_bytes(state.ui_ctx, tok_r.inset_xy(gap, 0.0), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(tp)), tn, th.text_muted, th.font_sm)
    _ = tbuf.unsafe_ptr()
    y += tok_r.h + gap

    # 3b. Compact Safety & Time-Travel Bar: [Lock AI] [+Ckpt] [Revert AI] [File Undo]
    var bar_h = th.scaled(22.0)
    var bw4 = max((inner_w - gap * 3.0) / Float32(4.0), Float32(40.0))
    var sx = rect.x + pad
    var locked = state.ai.writes_locked != 0
    if ui_button(state.ui_ctx, ui_id("ai_lock_btn"), UiRect(sx, y, bw4, bar_h), String("Locked") if locked else String("Lock AI"), locked):
        state.ai.writes_locked = 0 if locked else 1
        if state.ai.writes_locked != 0:
            state.ai.auto_approve_tools = 0
        state.ai.config_dirty = 1
        state.layout_dirty = 1
        editor_set_status(state, "AI writes LOCKED (read-only)" if state.ai.writes_locked != 0 else "AI scene edits unlocked (disk writes still gated)")
    sx += bw4 + gap
    if ui_button(state.ui_ctx, ui_id("ai_ckpt_save"), UiRect(sx, y, bw4, bar_h), String("+Ckpt"), False):
        var cmd = EditorCommand.make(CMD_CHECKPOINT_SAVE, CMD_SRC_HUMAN)
        var lb = StaticString("manual").as_bytes()
        for k in range(len(lb)): cmd.tag[k] = lb[k]
        cmd.tag_len = UInt32(len(lb))
        _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    sx += bw4 + gap
    var has_pre = state.checkpoints.slots[0].occupied != 0
    if ui_button(state.ui_ctx, ui_id("ai_revert_pre"), UiRect(sx, y, bw4, bar_h), String("Revert AI"), has_pre):
        var cmd = EditorCommand.make(CMD_CHECKPOINT_RESTORE, CMD_SRC_HUMAN)
        cmd.arg0 = 0
        _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    sx += bw4 + gap
    if ui_button(state.ui_ctx, ui_id("ai_file_undo"), UiRect(sx, y, bw4, bar_h), String("File Undo"), False):
        if frame.ai_bridge_ptr != 0:
            var br = Pointer[AiBridgeTable, ImmAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]
            var ob = StaticString('{"tool":"file_rollback"}').as_bytes()
            _ = br.submit_prompt(br.ctx, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ob.unsafe_ptr())), UInt32(len(ob)), AI_SUBMIT_HOST_OP)
            editor_set_status(state, "Requested RAM file rollback")
    y += bar_h + gap

    # 4. Collapsible Advanced Config Drawer (Endpoint, Key Env, Temp, Max Tokens, Auto-Tools, IPC)
    if state.ai.settings_open != 0:
        var cfg_h = th.scaled(124.0) if http else th.scaled(28.0)
        var cfg_r = UiRect(rect.x + pad, y, inner_w, cfg_h)
        ui_panel(state.ui_ctx, cfg_r, th.bg_card, th.border_subtle, th.radius_md, 1)
        var cy = cfg_r.y + gap
        var cw = inner_w - gap * 2.0
        if http:
            var e_res = ui_text_input(
                state.ui_ctx, ui_id("ai_ep_in"), UiRect(cfg_r.x + gap, cy, cw, th.scaled(22.0)),
                Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.ai.endpoint_buf))),
                state.ai.endpoint_len, 128, String("API Endpoint URL"),
            )
            if e_res.changed or e_res.committed:
                state.ai.config_dirty = 1
            cy += th.scaled(26.0)
            var k_res = ui_text_input(
                state.ui_ctx, ui_id("ai_key_in"), UiRect(cfg_r.x + gap, cy, cw, th.scaled(22.0)),
                Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.ai.key_env_buf))),
                state.ai.key_env_len, 64, String("API Key Env Var (e.g. OPENROUTER_API_KEY)"),
            )
            if k_res.changed or k_res.committed:
                state.ai.config_dirty = 1
            cy += th.scaled(26.0)
            var hw = (cw - gap) * 0.5
            var t_sc = ui_float_scrubber(state.ui_ctx, ui_id("ai_temp"), UiRect(cfg_r.x + gap, cy, hw, th.scaled(22.0)), String("Temp"), state.ai.temperature, 0.02, 0.0, 2.0, th.accent, 2)
            if t_sc.changed or t_sc.committed:
                state.ai.config_dirty = 1
            var mtok_f = Float32(state.ai.max_tokens)
            var m_sc = ui_float_scrubber(state.ui_ctx, ui_id("ai_mtok"), UiRect(cfg_r.x + gap + hw + gap, cy, hw, th.scaled(22.0)), String("MaxT"), mtok_f, 32.0, 128.0, 16384.0, 0, 0)
            if m_sc.changed or m_sc.committed:
                state.ai.max_tokens = Int32(mtok_f)
                state.ai.config_dirty = 1
            cy += th.scaled(26.0)
        var allow_disk = (state.ai.writes_locked == 0 and state.ai.auto_approve_tools != 0)
        if ui_checkbox(state.ui_ctx, ui_id("ai_auto"), UiRect(cfg_r.x + gap, cy, cw * 0.58, th.scaled(20.0)), String("Allow disk writes"), allow_disk):
            state.ai.auto_approve_tools = 1 if allow_disk else 0
            if allow_disk:
                state.ai.writes_locked = 0
            state.ai.config_dirty = 1
        ui_label(state.ui_ctx, UiRect(cfg_r.x + gap + cw * 0.58, cy, cw * 0.42, th.scaled(20.0)), String("IPC: .sock"), th.success, th.font_sm, True, False)
        y += cfg_h + gap

    # 5. Footer Composer Height (Input + Queue / Steer / Stop buttons)
    var comp_h = th.scaled(62.0)
    var foot_y = max(rect.y1() - comp_h - pad, y + th.scaled(48.0))
    var chat_vp = UiRect(rect.x + pad * 0.5, y, max(rect.w - pad, Float32(40.0)), max(foot_y - y - gap, Float32(36.0)))

    # Scrollable Transcript with wrapped lines per message card
    _ = ui_scroll_begin(state.ui_ctx, ui_id("ai_chat_scroll"), chat_vp, state.ai.scroll, gap, pad * 0.5)
    var n_msg = ai_chat_count(state)
    var line_h = th.scaled(16.0)
    var chars_per_line = max(Int((chat_vp.w - pad * 3.0) / max(th.font_sm * Float32(0.58), Float32(6.0))), 18)

    if n_msg == 0:
        var empty_r = ui_next_rect(state.ui_ctx, 0.0, th.scaled(74.0))
        ui_panel(state.ui_ctx, empty_r, th.bg_card, th.border_subtle, th.radius_md, 1)
        ui_label(state.ui_ctx, UiRect(empty_r.x + pad, empty_r.y + th.scaled(6.0), empty_r.w - pad * 2.0, line_h), String("Bilingual Human + Agent Assistant"), th.text_primary, th.font_sm)
        ui_label(state.ui_ctx, UiRect(empty_r.x + pad, empty_r.y + th.scaled(26.0), empty_r.w - pad * 2.0, line_h), String("ECS, vision, RAM ckpts & file undo."), th.text_muted, th.font_sm)
        ui_label(state.ui_ctx, UiRect(empty_r.x + pad, empty_r.y + th.scaled(46.0), empty_r.w - pad * 2.0, line_h), String("CLI: pixi run ctl (Codex/Claude/AGY)"), th.accent, th.font_sm)
    else:
        for i in range(n_msg):
            var msg = ai_chat_at(state, i)
            var mlen = Int(msg.length)
            var n_lines = min(max((mlen + chars_per_line - 1) // chars_per_line, 1), 6)
            var card_h = th.scaled(22.0) + Float32(n_lines) * line_h + gap
            var cr = ui_next_rect(state.ui_ctx, 0.0, card_h)
            var role_col = th.accent if msg.role == AI_ROLE_USER else (th.sirius_gold if msg.role == AI_ROLE_TOOL else (th.text_muted if msg.role == AI_ROLE_SYSTEM else th.border))
            var role_lbl = String("YOU") if msg.role == AI_ROLE_USER else (String("TOOL") if msg.role == AI_ROLE_TOOL else (String("SYS") if msg.role == AI_ROLE_SYSTEM else String("AI")))
            ui_panel(state.ui_ctx, cr, th.bg_card, role_col, th.radius_md, 1)
            ui_label(state.ui_ctx, UiRect(cr.x + pad, cr.y + th.scaled(3.0), cr.w - pad * 2.0, th.scaled(16.0)), role_lbl, role_col, th.font_sm)
            var base_ptr = Int(Pointer(to=msg.text))
            for li in range(n_lines):
                var off = li * chars_per_line
                var seg_n = min(chars_per_line, max(mlen - off, 0))
                if seg_n > 0:
                    ui_label_bytes(
                        state.ui_ctx,
                        UiRect(cr.x + pad, cr.y + th.scaled(20.0) + Float32(li) * line_h, cr.w - pad * 2.0, line_h),
                        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=base_ptr + off),
                        seg_n, th.text_primary, th.font_sm,
                    )
    ui_scroll_end(state.ui_ctx, state.ai.scroll)

    # 6. Composer Box + Queue (Enter) / Steer (Ctrl+Enter) / Stop Actions
    var comp_r = UiRect(rect.x + pad, foot_y, inner_w, comp_h)
    ui_panel(state.ui_ctx, comp_r, th.bg_card, th.border, th.radius_md, 1)
    var in_r = UiRect(comp_r.x + gap, comp_r.y + gap, max(comp_r.w - gap * 2.0, Float32(40.0)), th.scaled(26.0))
    var p_res = ui_text_input(
        state.ui_ctx, ui_id("ai_prompt_in"), in_r,
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.ai.prompt_buf))),
        state.ai.prompt_len, 256, String("Command scene or ask AI..."),
    )
    if p_res.committed and state.ai.prompt_len > 0:
        var ctrl = (frame.key_modifiers & MOD_CTRL) != 0
        _submit_prompt(state, frame, AI_SUBMIT_STEER if ctrl else AI_SUBMIT_QUEUE)

    var btn_y = in_r.y1() + gap
    var btn_h = th.scaled(24.0)
    var q_w = th.scaled(82.0)
    var st_w = th.scaled(74.0)
    var stop_w = th.scaled(28.0)
    var bx0 = comp_r.x + gap
    if ui_button(state.ui_ctx, ui_id("ai_send_q"), UiRect(bx0, btn_y, q_w, btn_h), String("Queue") if ast == AI_STATE_THINKING else String("Send"), True):
        _submit_prompt(state, frame, AI_SUBMIT_QUEUE)
    bx0 += q_w + gap
    if ui_button(state.ui_ctx, ui_id("ai_steer_btn"), UiRect(bx0, btn_y, st_w, btn_h), String("Steer"), False):
        _submit_prompt(state, frame, AI_SUBMIT_STEER)
    bx0 += st_w + gap
    if ui_icon_button(state.ui_ctx, ui_id("ai_stop_btn"), UiRect(bx0, btn_y, stop_w, btn_h), ICON_STOP, False, th.danger if ast == AI_STATE_THINKING else th.text_muted, String("Stop / Cancel AI")):
        if frame.ai_bridge_ptr != 0:
            var br = Pointer[AiBridgeTable, ImmAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]
            _ = br.submit_prompt(br.ctx, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.prompt_buf))), 0, AI_SUBMIT_CANCEL)
            state.layout_dirty = 1
    var hint_x = bx0 + stop_w + gap
    if comp_r.x1() - hint_x > th.scaled(44.0):
        ui_label(state.ui_ctx, UiRect(hint_x, btn_y, comp_r.x1() - hint_x - gap, btn_h), String("Ctrl+Ent"), th.text_muted, th.font_sm, True, False)
