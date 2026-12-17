from abi.host import FrameState, GpuTelemetry, VkCaps
from ecs.registry import (
    CompMask256,
    schedule_add_system_256,
    schedule_build,
)
from ecs.world_runtime import ecs_make_schedule
from ui.ui import (
    ICON_CLOSE,
    ICON_PROFILER,
    UI_BTN_LEFT,
    UI_CURSOR_POINTER,
    UIPrimitive,
    UiRect,
    rgba8,
    ui_emit_icon_ctx,
    ui_hit_test,
    ui_icon_button,
    ui_id,
    ui_label,
    ui_panel,
    ui_push_prim,
)
from workbench.state import (
    EditorWorldState,
    fmt_f32,
    fmt_str,
    fmt_u64,
    ui_label_bytes,
)


@always_inline
def _prof_divider(mut state: EditorWorldState, x0: Float32, y: Float32, x1: Float32, col: UInt32):
    var cl = state.ui_ctx.clip.current()
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(x0, y, x1, y + 1.0, cl.x, cl.y, cl.x1(), cl.y1(), col, 0, 0, 0))


def _draw_pass_bar_row(
    mut state: EditorWorldState,
    x: Float32,
    y: Float32,
    w: Float32,
    h: Float32,
    name: StringSlice,
    pass_us: Float32,
    scale_us: Float32,
    bar_col: UInt32,
):
    var th = state.ui_ctx.theme
    var lbl_w = th.scaled(74.0)
    var val_w = th.scaled(58.0)
    var gap = th.pad_xs
    var bar_x = x + lbl_w + gap
    var bar_w = max(w - lbl_w - val_w - gap * 2.0, th.scaled(24.0))
    var bar_h = th.scaled(8.0)
    var bar_y = y + (h - bar_h) * 0.5
    var cl = state.ui_ctx.clip.current()

    var nb = Array[UInt8, 24](fill=0)
    var np = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(nb.unsafe_ptr()))
    var nn = 0
    fmt_str(np, nn, 24, name)
    var f_xs = th.font_sm * Float32(0.88)
    ui_label_bytes(
        state.ui_ctx, UiRect(x, y, lbl_w, h),
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(np)),
        nn, th.text_secondary, f_xs,
    )
    _ = nb.unsafe_ptr()

    # Track + proportional fill bar
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
        bar_x, bar_y, bar_x + bar_w, bar_y + bar_h,
        cl.x, cl.y, cl.x1(), cl.y1(), th.bg_input, th.border_subtle, UInt8(2), 1,
    ))
    var frac = min(max(pass_us / max(scale_us, Float32(10.0)), Float32(0.0)), Float32(1.0))
    var fw = max(bar_w * frac, Float32(2.0) if pass_us > 0.05 else Float32(0.0))
    if fw > 0.5:
        ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
            bar_x, bar_y, bar_x + fw, bar_y + bar_h,
            cl.x, cl.y, cl.x1(), cl.y1(), bar_col, 0, UInt8(2), 0,
        ))

    # Right-aligned timing readout (us below 1ms, ms above 1ms)
    var vb = Array[UInt8, 24](fill=0)
    var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(vb.unsafe_ptr()))
    var vn = 0
    if pass_us >= Float32(1000.0):
        fmt_f32(vp, vn, 24, pass_us * Float32(0.001), 2); fmt_str(vp, vn, 24, "ms")
    else:
        fmt_f32(vp, vn, 24, pass_us, 1); fmt_str(vp, vn, 24, "us")
    ui_label_bytes(
        state.ui_ctx, UiRect(bar_x + bar_w + gap, y, val_w, h),
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(vp)),
        vn, th.text_primary, f_xs, True, False,
    )
    _ = vb.unsafe_ptr()


def _draw_compact_telemetry_pill(
    mut state: EditorWorldState,
    gt: GpuTelemetry,
    caps: VkCaps,
    vp: UiRect,
):
    """Compact translucent frosted-glass GPU telemetry pill in top-right viewport corner (click to expand)."""
    if vp.w < state.ui_ctx.theme.scaled(420.0) or vp.h < 80.0:
        return
    var th = state.ui_ctx.theme
    var pad = th.pad_sm
    var pill_w = min(th.scaled(218.0), vp.w - pad * 2.0)
    var pill_h = th.scaled(26.0)
    var pill_r = UiRect(vp.x1() - pad - pill_w, vp.y + pad, pill_w, pill_h)

    state.ui_ctx.clip.push(vp)
    var pid = ui_id("prof_pill")
    var hov = ui_hit_test(state.ui_ctx, pill_r)
    if hov:
        state.ui_ctx.input.hot_id = pid
        state.ui_ctx.input.hover_consumed = True
        state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
        if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
            state.profiler_open = 1
            state.layout_dirty = 1

    var bd = th.accent if hov else th.border
    ui_panel(state.ui_ctx, pill_r, th.bg_overlay, bd, th.radius_md, th.border_px, th.shadow_px)

    var total_ms = gt.total_gpu_us * Float32(0.001)
    var fps = Float32(1000.0) / max(total_ms, Float32(0.05)) if gt.telemetry_valid != 0 else Float32(0.0)
    var dot_col = th.accent if (gt.telemetry_valid == 0 or total_ms < 8.5) else (th.warning if total_ms < 16.6 else th.danger)

    var cl = state.ui_ctx.clip.current().intersect(pill_r)
    var isz = th.scaled(14.0)
    _ = ui_emit_icon_ctx(state.ui_ctx, pill_r.x + pad, pill_r.y + (pill_h - isz) * 0.5, isz, ICON_PROFILER, dot_col, cl)

    var buf = Array[UInt8, 48](fill=0)
    var bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var bn = 0
    var is_rt1 = gt.rt_enabled != 0 or caps.hw_ray_query != 0
    if gt.telemetry_valid != 0:
        fmt_f32(bp, bn, 48, total_ms, 2); fmt_str(bp, bn, 48, " ms  |  ")
        fmt_u64(bp, bn, 48, UInt64(Int(fps + 0.5))); fmt_str(bp, bn, 48, " FPS  |  ")
        fmt_str(bp, bn, 48, "RT-1" if is_rt1 else "T0")
    else:
        fmt_str(bp, bn, 48, "Vulkan 1.3  |  ")
        fmt_str(bp, bn, 48, "RT-1" if is_rt1 else "Tier-0")
    var tx = pill_r.x + pad + isz + th.pad_xs
    ui_label_bytes(
        state.ui_ctx, UiRect(tx, pill_r.y, max(pill_r.x1() - tx - pad, Float32(40.0)), pill_h),
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(bp)), bn,
        th.text_primary, th.font_sm * Float32(0.92),
    )
    _ = buf.unsafe_ptr()
    state.ui_ctx.clip.pop()


def _ensure_ecs_dag_compiled(mut state: EditorWorldState):
    """Compiles the engine frame EcsSchedule via schedule_build() once to visualize real parallel DAG waves."""
    if state.ecs_dag_built != 0 or state.ecs.archetypes_ptr == 0:
        return
    var sched = ecs_make_schedule(state.ecs)
    var m_none = CompMask256(0, 0, 0, 0)
    var m_xf = CompMask256.bit(0)
    var m_vel = CompMask256.bit(1)
    var m_wxf = CompMask256.bit(2)
    var m_ren = CompMask256.bit(3)
    var m_dat = CompMask256.bit(4)

    _ = schedule_add_system_256(sched, 1, 0, m_none, m_none, 0, 1)                   # InputPoll
    _ = schedule_add_system_256(sched, 2, 0, m_xf, m_xf.union(m_vel), 1, 2)          # PhysicsStep
    _ = schedule_add_system_256(sched, 3, 0, m_ren, m_dat, 0, 4)                     # AnimSkin (parallel W0!)
    _ = schedule_add_system_256(sched, 4, 0, m_xf, m_wxf, 0, 8)                      # HierarchySync (W1)
    _ = schedule_add_system_256(sched, 5, 0, m_wxf, m_none, 0, 16)                   # SpatialBroadphase (W2)
    _ = schedule_add_system_256(sched, 6, 0, m_wxf.union(m_vel), m_none, 0, 32)      # AudioFOA (parallel W2!)
    _ = schedule_add_system_256(sched, 7, 0, m_wxf.union(m_ren), m_none, 0, 64)      # SiriusSync (parallel W2!)
    _ = schedule_add_system_256(sched, 8, 0, m_wxf.union(m_ren), m_none, 0, 128)     # RhiMirror (parallel W2!)

    var wc = schedule_build(sched)
    var starts = Pointer[UInt16, ImmutAnyOrigin](unsafe_from_address=Int(sched.wave_starts_ptr))
    state.ecs_dag_waves = wc
    state.ecs_dag_sys_count = sched.system_count
    for w in range(min(Int(wc), 8)):
        var cnt = Int(starts[unsafe_offset=w + 1]) - Int(starts[unsafe_offset=w])
        state.ecs_dag_wave_counts[w] = UInt8(max(cnt, 0))
    state.ecs_dag_built = 1


def draw_profiler_overlay(
    mut state: EditorWorldState,
    frame: FrameState,
    caps: VkCaps,
    vp: UiRect,
):
    """Live Vulkan 1.3 frosted-glass telemetry pill (default) or expanded GPU & Planar ECS Profiler HUD."""
    var gt = GpuTelemetry.empty()
    if frame.gpu_telemetry_ptr != 0:
        gt = Pointer[GpuTelemetry, ImmutAnyOrigin](unsafe_from_address=Int(frame.gpu_telemetry_ptr))[]

    if state.profiler_open == 0:
        _draw_compact_telemetry_pill(state, gt, caps, vp)
        return
    if vp.w < 200.0 or vp.h < 180.0:
        return

    var th = state.ui_ctx.theme
    var pad = th.pad_sm

    var show_swarm = gt.swarm_count > 0 or gt.swarm_step_us > 0.1
    var n_pass_rows = 7 if show_swarm else 6
    var pw = min(th.scaled(312.0), vp.w - pad * 2.0)
    var hdr_h = th.scaled(28.0)
    var row_h = th.scaled(17.0)
    var ph = min(
        hdr_h + th.scaled(42.0) + Float32(n_pass_rows) * row_h + th.scaled(162.0),
        vp.h - pad * 2.0,
    )
    var panel_r = UiRect(vp.x1() - pad - pw, vp.y + pad, pw, ph)

    state.ui_ctx.clip.push(panel_r)

    ui_panel(
        state.ui_ctx, panel_r,
        th.bg_overlay,
        th.border, th.radius_md, th.border_px, th.shadow_px,
    )

    var x = panel_r.x + pad
    var inner_w = max(pw - pad * 2.0, Float32(80.0))
    var y = panel_r.y

    # 1. Header + Profiler icon + RT Tier badge + close button
    var hdr_ico = th.scaled(14.0)
    var hcl = state.ui_ctx.clip.current().intersect(panel_r)
    _ = ui_emit_icon_ctx(state.ui_ctx, x, y + (hdr_h - hdr_ico) * 0.5, hdr_ico, ICON_PROFILER, th.accent, hcl)
    ui_label(state.ui_ctx, UiRect(x + hdr_ico + th.pad_xs, y, inner_w * 0.54, hdr_h), String("GPU & ECS Profiler"), th.text_primary, th.font_sm)
    var bsz = th.scaled(20.0)
    var close_r = UiRect(panel_r.x1() - pad - bsz, y + (hdr_h - bsz) * 0.5, bsz, bsz)
    if ui_icon_button(state.ui_ctx, ui_id("prof_close"), close_r, ICON_CLOSE, False, 0, String("Close Profiler  P")):
        state.profiler_open = 0
        state.layout_dirty = 1

    var rt_w = th.scaled(102.0)
    var rt_r = UiRect(close_r.x - th.pad_xs - rt_w, y + th.scaled(5.0), rt_w, hdr_h - th.scaled(10.0))
    var is_rt1 = gt.rt_enabled != 0 or caps.hw_ray_query != 0
    var rt_col = th.sirius_gold if is_rt1 else th.text_muted
    ui_panel(state.ui_ctx, rt_r, th.bg_card, rt_col, th.radius_sm, 1)
    var rtb = Array[UInt8, 24](fill=0)
    var rtp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(rtb.unsafe_ptr()))
    var rtn = 0
    if is_rt1:
        fmt_str(rtp, rtn, 24, "RT-1 | "); fmt_u64(rtp, rtn, 24, UInt64(gt.rt_blas_count)); fmt_str(rtp, rtn, 24, " BLAS")
    else:
        fmt_str(rtp, rtn, 24, "TIER-0 SDF")
    var f_xs = th.font_sm * Float32(0.88)
    ui_label_bytes(state.ui_ctx, rt_r, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(rtp)), rtn, rt_col, f_xs, False, True)
    _ = rtb.unsafe_ptr()

    y += hdr_h
    _prof_divider(state, panel_r.x + 1.0, y, panel_r.x1() - 1.0, th.border_subtle)
    y += th.scaled(5.0)

    # 2. Headline GPU frame time + implied FPS + 16.67ms budget bar
    var total_ms = gt.total_gpu_us * Float32(0.001)
    var fps = Float32(1000.0) / max(total_ms, Float32(0.05)) if gt.telemetry_valid != 0 else Float32(0.0)
    var hbuf = Array[UInt8, 64](fill=0)
    var hp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(hbuf.unsafe_ptr()))
    var hn = 0
    if gt.telemetry_valid != 0:
        fmt_f32(hp, hn, 64, total_ms, 2); fmt_str(hp, hn, 64, " ms   ")
        fmt_u64(hp, hn, 64, UInt64(Int(fps + 0.5))); fmt_str(hp, hn, 64, " FPS   ")
        fmt_u64(hp, hn, 64, UInt64(gt.rg_pass_count)); fmt_str(hp, hn, 64, " RG passes")
    else:
        fmt_str(hp, hn, 64, "Awaiting GPU timestamp query...")
    var budget_col = th.accent if total_ms < 8.5 else (th.warning if total_ms < 16.6 else th.danger)
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(16.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(hp)), hn, th.text_primary, th.font_sm)
    _ = hbuf.unsafe_ptr()
    y += th.scaled(19.0)

    var cl = state.ui_ctx.clip.current()
    var bh = th.scaled(7.0)
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
        x, y, x + inner_w, y + bh, cl.x, cl.y, cl.x1(), cl.y1(),
        th.bg_input, th.border_subtle, UInt8(2), 1,
    ))
    var bfrac = min(max(total_ms / Float32(16.67), Float32(0.0)), Float32(1.0))
    if gt.telemetry_valid != 0 and bfrac > 0.002:
        ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
            x, y, x + max(inner_w * bfrac, Float32(3.0)), y + bh,
            cl.x, cl.y, cl.x1(), cl.y1(), budget_col, 0, UInt8(2), 0,
        ))
    y += bh + th.scaled(8.0)

    # 3. Per-Pass Vulkan 1.3 Hardware Timestamps
    var max_pass = max(
        max(max(gt.tlas_build_us, gt.hiz_cull_us), max(gt.vis_raster_us, gt.hiz_build_us)),
        max(max(gt.sirius_us, gt.resolve_ui_us), max(gt.swarm_step_us, Float32(250.0))),
    )
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "TLAS Build", gt.tlas_build_us, max_pass, rgba8(236, 178, 68)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Hi-Z Cull", gt.hiz_cull_us, max_pass, rgba8(88, 178, 224)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Vis Raster", gt.vis_raster_us, max_pass, rgba8(92, 198, 134)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Hi-Z Build", gt.hiz_build_us, max_pass, rgba8(116, 146, 224)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Sirius GI", gt.sirius_us, max_pass, rgba8(232, 132, 74)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Resolve+UI", gt.resolve_ui_us, max_pass, th.accent); y += row_h
    if show_swarm:
        _draw_pass_bar_row(state, x, y, inner_w, row_h, "GPU Swarm", gt.swarm_step_us, max_pass, rgba8(196, 118, 228)); y += row_h

    y += th.scaled(4.0)
    _prof_divider(state, x, y, x + inner_w, th.border_subtle)
    y += th.scaled(5.0)

    # 4. TLSF VRAM + Hi-Z Culling + Asset Pool
    var used_mib = Float32(gt.vram_used_bytes) / Float32(1048576.0)
    var res_mib = Float32(gt.vram_reserved_bytes) / Float32(1048576.0)
    var vbuf = Array[UInt8, 80](fill=0)
    var vp_ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(vbuf.unsafe_ptr()))
    var vn = 0
    fmt_str(vp_ptr, vn, 80, "VRAM ")
    fmt_f32(vp_ptr, vn, 80, used_mib, 1); fmt_str(vp_ptr, vn, 80, "/")
    fmt_f32(vp_ptr, vn, 80, res_mib, 1); fmt_str(vp_ptr, vn, 80, " MiB | ")
    fmt_u64(vp_ptr, vn, 80, UInt64(gt.vram_active_allocs)); fmt_str(vp_ptr, vn, 80, " allocs | ")
    fmt_u64(vp_ptr, vn, 80, UInt64(gt.vram_active_blocks)); fmt_str(vp_ptr, vn, 80, " blk")
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(16.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(vp_ptr)), vn, th.text_primary, f_xs)
    _ = vbuf.unsafe_ptr()
    y += th.scaled(17.0)

    var vfrac = min(max(used_mib / max(res_mib, Float32(1.0)), Float32(0.0)), Float32(1.0))
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
        x, y, x + inner_w, y + th.scaled(5.0), cl.x, cl.y, cl.x1(), cl.y1(), th.bg_input, 0, UInt8(2), 0,
    ))
    if vfrac > 0.002:
        ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
            x, y, x + max(inner_w * vfrac, Float32(2.0)), y + th.scaled(5.0), cl.x, cl.y, cl.x1(), cl.y1(), th.accent, 0, UInt8(2), 0,
        ))
    y += th.scaled(9.0)

    var cbuf = Array[UInt8, 80](fill=0)
    var cp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(cbuf.unsafe_ptr()))
    var cn = 0
    fmt_str(cp, cn, 80, "CULL P1:"); fmt_u64(cp, cn, 80, UInt64(gt.draw_p1_count))
    fmt_str(cp, cn, 80, " P2:"); fmt_u64(cp, cn, 80, UInt64(gt.draw_p2_count))
    fmt_str(cp, cn, 80, " Frust:"); fmt_u64(cp, cn, 80, UInt64(gt.frustum_culled))
    fmt_str(cp, cn, 80, " Occ:"); fmt_u64(cp, cn, 80, UInt64(gt.hiz_occluded))
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(15.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(cp)), cn, th.text_secondary, f_xs)
    _ = cbuf.unsafe_ptr()
    y += th.scaled(16.0)

    var pbuf = Array[UInt8, 80](fill=0)
    var pp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(pbuf.unsafe_ptr()))
    var pn = 0
    fmt_str(pp, pn, 80, "POOL "); fmt_u64(pp, pn, 80, UInt64(gt.mesh_count)); fmt_str(pp, pn, 80, " meshes | ")
    fmt_u64(pp, pn, 80, UInt64(gt.material_count)); fmt_str(pp, pn, 80, " mats | ")
    fmt_u64(pp, pn, 80, UInt64(gt.pbr_tex_count)); fmt_str(pp, pn, 80, " tex")
    if gt.swarm_count > 0:
        fmt_str(pp, pn, 80, " | SW "); fmt_u64(pp, pn, 80, UInt64(gt.swarm_count))
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(15.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(pp)), pn, th.text_muted, f_xs)
    _ = pbuf.unsafe_ptr()
    y += th.scaled(18.0)

    _prof_divider(state, x, y, x + inner_w, th.border_subtle)
    y += th.scaled(5.0)

    # 5. Planar ECS Telemetry
    var ebuf = Array[UInt8, 96](fill=0)
    var ep = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ebuf.unsafe_ptr()))
    var en = 0
    fmt_str(ep, en, 96, "ECS "); fmt_u64(ep, en, 96, UInt64(state.ecs.alive_entity_count)); fmt_str(ep, en, 96, " ent | ")
    fmt_u64(ep, en, 96, UInt64(state.ecs.archetype_count)); fmt_str(ep, en, 96, " arch | ")
    fmt_u64(ep, en, 96, UInt64(state.ecs.active_gpu_count)); fmt_str(ep, en, 96, " gpu | ep ")
    fmt_u64(ep, en, 96, UInt64(state.ecs.change_epoch))
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(15.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(ep)), en, th.text_primary, f_xs)
    _ = ebuf.unsafe_ptr()
    y += th.scaled(16.0)

    var ubuf = Array[UInt8, 96](fill=0)
    var up = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ubuf.unsafe_ptr()))
    var un = 0
    fmt_str(up, un, 96, "SYNC "); fmt_u64(up, un, 96, UInt64(frame.dirty_packet_count)); fmt_str(up, un, 96, " pkts | UNDO ")
    fmt_u64(up, un, 96, UInt64(max(Int(state.undo.cursor), 0))); fmt_str(up, un, 96, "/")
    fmt_u64(up, un, 96, UInt64(max(Int(state.undo.count) - 1, 0))); fmt_str(up, un, 96, " | UI ")
    fmt_u64(up, un, 96, UInt64(state.ui_ctx.prim_count))
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(15.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(up)), un, th.text_secondary, f_xs)
    _ = ubuf.unsafe_ptr()
    y += th.scaled(18.0)

    # 6. Live EcsSchedule Parallel DAG Wave Visualizer
    _ensure_ecs_dag_compiled(state)
    _prof_divider(state, x, y, x + inner_w, th.border_subtle)
    y += th.scaled(4.0)
    var dbuf = Array[UInt8, 80](fill=0)
    var dp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dbuf.unsafe_ptr()))
    var dn = 0
    fmt_str(dp, dn, 80, "DAG ")
    fmt_u64(dp, dn, 80, UInt64(state.ecs_dag_sys_count)); fmt_str(dp, dn, 80, " sys -> ")
    fmt_u64(dp, dn, 80, UInt64(state.ecs_dag_waves)); fmt_str(dp, dn, 80, " parallel waves")
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(14.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(dp)), dn, th.text_primary, f_xs)
    _ = dbuf.unsafe_ptr()
    y += th.scaled(16.0)

    var n_waves = min(max(Int(state.ecs_dag_waves), 1), 6)
    var wgap = th.pad_xs
    var chip_w = max((inner_w - wgap * Float32(n_waves - 1)) / Float32(n_waves), th.scaled(28.0))
    var chip_h = th.scaled(16.0)
    for w in range(n_waves):
        var cx = x + Float32(w) * (chip_w + wgap)
        var wcnt = Int(state.ecs_dag_wave_counts[w])
        var wcol = th.accent if wcnt >= 3 else (rgba8(88, 178, 224) if wcnt == 2 else rgba8(236, 178, 68))
        var cr = UiRect(cx, y, chip_w, chip_h)
        ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
            cr.x, cr.y, cr.x1(), cr.y1(), cl.x, cl.y, cl.x1(), cl.y1(),
            th.bg_card, wcol, th.radius_sm, 1,
        ))
        var wb = Array[UInt8, 16](fill=0)
        var wp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(wb.unsafe_ptr()))
        var wn = 0
        fmt_str(wp, wn, 16, "W"); fmt_u64(wp, wn, 16, UInt64(w))
        fmt_str(wp, wn, 16, " x"); fmt_u64(wp, wn, 16, UInt64(wcnt))
        ui_label_bytes(state.ui_ctx, cr, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(wp)), wn, wcol, f_xs * Float32(0.92), False, True)
        _ = wb.unsafe_ptr()

    if ui_hit_test(state.ui_ctx, panel_r):
        state.ui_ctx.input.hover_consumed = True
    state.ui_ctx.clip.pop()
