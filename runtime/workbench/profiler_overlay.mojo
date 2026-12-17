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
    ui_tab_bar,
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
from workbench.profiler_history import PROFILER_SAMPLES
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
    var lbl_w = th.scaled(96.0)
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
    var f_xs = th.font_sm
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


def _ensure_ecs_dag_compiled(mut state: EditorWorldState):
    """Build the reference system dependency graph once for the schedule view."""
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


def _draw_history(mut state: EditorWorldState, rect: UiRect, gpu: Bool):
    var th = state.ui_ctx.theme
    var latest = state.profiler_history.slot(state.profiler_history.count - 1)
    var color = th.accent if gpu else th.axis_z
    var height = th.scaled(20)
    var buf = Array[UInt8, 80](fill=0)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = 0
    var peak = state.profiler_history.gpu_peak if gpu else Float32(state.profiler_history.ui_peak)
    if gpu:
        var ms = state.profiler_history.gpu_ms[latest]
        if ms >= 0:
            fmt_str(p, n, 80, "GPU sum ")
            fmt_f32(p, n, 80, ms, 2)
            fmt_str(p, n, 80, " ms")
        else:
            fmt_str(p, n, 80, "No GPU timestamps")
        if peak >= 0:
            fmt_str(p, n, 80, "    Peak ")
            fmt_f32(p, n, 80, peak, 2)
            fmt_str(p, n, 80, " ms")
    else:
        fmt_str(p, n, 80, "UI primitives ")
        fmt_u64(p, n, 80, UInt64(state.profiler_history.ui_counts[latest]))
        fmt_str(p, n, 80, "    Peak ")
        fmt_u64(p, n, 80, UInt64(state.profiler_history.ui_peak))
    ui_label_bytes(state.ui_ctx, UiRect(rect.x, rect.y, rect.w, height),
                   Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p)), n, th.text_primary, th.font_sm)
    _ = buf.unsafe_ptr()
    var graph = UiRect(rect.x, rect.y + height, rect.w, max(rect.h - height, Float32(0)))
    if graph.h < th.scaled(8):
        return
    ui_panel(state.ui_ctx, graph, th.bg_input, th.border_subtle, th.radius_sm, 1)
    var inset = graph.inset(th.pad_xs)
    var step = inset.w / Float32(PROFILER_SAMPLES)
    var cl = state.ui_ctx.clip.current().intersect(inset)
    for i in range(state.profiler_history.count):
        var slot = state.profiler_history.slot(i)
        var v = state.profiler_history.gpu_ms[slot] if gpu else Float32(state.profiler_history.ui_counts[slot])
        if v < 0:
            continue
        var h = max(Float32(1), inset.h * v / max(peak, Float32(0.001)))
        var right = inset.x1() - step * Float32(state.profiler_history.count - i - 1)
        ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
            right - max(step - 1, Float32(1)), inset.y1() - h, right, inset.y1(),
            cl.x, cl.y, cl.x1(), cl.y1(), color, 0, 0, 0,
        ))


def _draw_pass_groups(mut state: EditorWorldState, gt: GpuTelemetry, rect: UiRect):
    var th = state.ui_ctx.theme
    var x = rect.x
    var y = rect.y
    var inner_w = rect.w
    var show_swarm = gt.swarm_count > 0 or gt.swarm_step_us > 0.1
    # The host groups several timestamp ranges under each of these labels.
    if gt.telemetry_valid == 0:
        ui_label(state.ui_ctx, rect, String("No GPU timestamps"), th.text_muted, th.font_sm, False, True)
        return
    var row_count = 8 if show_swarm else 7
    var row_h = min(th.scaled(23), rect.h / Float32(row_count))
    var max_pass = max(
        max(max(gt.tlas_build_us, gt.hiz_cull_us), max(gt.vis_raster_us, gt.hiz_build_us)),
        max(max(gt.sirius_us, gt.resolve_ui_us), max(gt.swarm_step_us, gt.scene_scatter_us)),
    )
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Scene scatter", gt.scene_scatter_us, max_pass, th.text_secondary); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "TLAS build", gt.tlas_build_us, max_pass, rgba8(236, 178, 68)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Hi-Z Cull", gt.hiz_cull_us, max_pass, rgba8(88, 178, 224)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Vis Raster", gt.vis_raster_us, max_pass, rgba8(92, 198, 134)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Hi-Z Build", gt.hiz_build_us, max_pass, rgba8(116, 146, 224)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Sirius + RT", gt.sirius_us, max_pass, rgba8(232, 132, 74)); y += row_h
    _draw_pass_bar_row(state, x, y, inner_w, row_h, "Resolve + UI*", gt.resolve_ui_us, max_pass, th.accent); y += row_h
    if show_swarm:
        _draw_pass_bar_row(state, x, y, inner_w, row_h, "GPU Swarm", gt.swarm_step_us, max_pass, rgba8(196, 118, 228)); y += row_h


def _draw_memory_stats(mut state: EditorWorldState, gt: GpuTelemetry, rect: UiRect) -> Float32:
    var th = state.ui_ctx.theme
    var cl = state.ui_ctx.clip.current()
    var x = rect.x
    var y = rect.y
    var inner_w = rect.w
    var f_xs = th.font_sm
    # GPU memory, culling and asset pool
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
    return y


def _draw_scene_stats(mut state: EditorWorldState, gt: GpuTelemetry, frame: FrameState, caps: VkCaps, rect: UiRect):
    var th = state.ui_ctx.theme
    var cl = state.ui_ctx.clip.current()
    var x = rect.x
    var y = rect.y
    var inner_w = rect.w
    var f_xs = th.font_sm
    if frame.gpu_telemetry_ptr != 0:
        y = _draw_memory_stats(state, gt, rect)
    _prof_divider(state, x, y, x + inner_w, th.border_subtle)
    y += th.scaled(5.0)

    # Planar ECS telemetry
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
    fmt_str(up, un, 96, "Last flush ")
    fmt_u64(up, un, 96, UInt64(state.ecs.last_flushed_tiles))
    fmt_str(up, un, 96, " tiles | Undo ")
    fmt_u64(up, un, 96, UInt64(max(Int(state.undo.cursor), 0))); fmt_str(up, un, 96, "/")
    fmt_u64(up, un, 96, UInt64(max(Int(state.undo.count) - 1, 0)))
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(15.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(up)), un, th.text_secondary, f_xs)
    _ = ubuf.unsafe_ptr()
    y += th.scaled(18.0)

    # Reference schedule, independent of actual CPU timings.
    _prof_divider(state, x, y, x + inner_w, th.border_subtle)
    y += th.scaled(4.0)
    var dbuf = Array[UInt8, 80](fill=0)
    var dp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dbuf.unsafe_ptr()))
    var dn = 0
    fmt_str(dp, dn, 80, "Schedule ")
    fmt_u64(dp, dn, 80, UInt64(state.ecs_dag_sys_count)); fmt_str(dp, dn, 80, " sys -> ")
    fmt_u64(dp, dn, 80, UInt64(state.ecs_dag_waves)); fmt_str(dp, dn, 80, " parallel waves")
    ui_label_bytes(state.ui_ctx, UiRect(x, y, inner_w, th.scaled(14.0)), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(dp)), dn, th.text_primary, f_xs)
    _ = dbuf.unsafe_ptr()
    y += th.scaled(16.0)

    var n_waves = min(max(Int(state.ecs_dag_waves), 1), 6)
    var wgap = th.pad_xs
    var chip_w = max((inner_w - wgap * Float32(n_waves - 1)) / Float32(n_waves), Float32(0))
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

    var rt = Array[UInt8, 64](fill=0)
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(rt.unsafe_ptr()))
    var size = 0
    if frame.gpu_telemetry_ptr == 0:
        fmt_str(ptr, size, 64, "GPU counters unavailable")
    elif gt.rt_enabled != 0:
        fmt_str(ptr, size, 64, "RT active    ")
        fmt_u64(ptr, size, 64, UInt64(gt.rt_blas_count))
        fmt_str(ptr, size, 64, " BLAS")
    elif caps.hw_ray_query != 0:
        fmt_str(ptr, size, 64, "RT available, inactive")
    else:
        fmt_str(ptr, size, 64, "Tier 0 SDF")
    if gt.telemetry_valid != 0:
        fmt_str(ptr, size, 64, "    ")
        fmt_u64(ptr, size, 64, UInt64(gt.rg_pass_count))
        fmt_str(ptr, size, 64, " render passes")
    ui_label_bytes(state.ui_ctx, UiRect(x, y + chip_h + th.pad_xs, inner_w, th.scaled(16)),
                   Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(ptr)), size, th.text_secondary, th.font_sm)
    _ = rt.unsafe_ptr()


def draw_profiler_overlay(
    mut state: EditorWorldState,
    frame: FrameState,
    caps: VkCaps,
    panel: UiRect,
):
    """Render the dedicated profiler drawer. Never paint over a closed drawer."""
    if state.profiler_open == 0 or panel.is_empty():
        return
    var gt = GpuTelemetry.empty()
    if frame.gpu_telemetry_ptr != 0:
        gt = Pointer[GpuTelemetry, ImmutAnyOrigin](unsafe_from_address=Int(frame.gpu_telemetry_ptr))[]
    # The host assigns the final primitive count after the UI frame has ended.
    state.profiler_history.record(frame.frame_index, gt.total_gpu_us, gt.telemetry_valid != 0, frame.ui_primitive_count)
    _ensure_ecs_dag_compiled(state)

    var th = state.ui_ctx.theme
    var gap = th.pad_sm
    var header = th.scaled(30)
    var inset = panel.inset_xy(gap, 0)
    var top = UiRect(panel.x, panel.y, panel.w, header)
    state.ui_ctx.clip.push(panel)
    ui_panel(state.ui_ctx, panel, th.bg_panel, th.border, 0, 1)
    ui_panel(state.ui_ctx, top, th.bg_header, th.border_subtle, 0, 1)
    var side = th.scaled(22)
    var close = UiRect(inset.x1() - side, panel.y + (header - side) * 0.5, side, side)
    if ui_icon_button(state.ui_ctx, ui_id("prof_close"), close, ICON_CLOSE):
        state.profiler_open = 0
        state.layout_dirty = 1

    var wide = panel.w >= th.scaled(840)
    var first = inset.w * Float32(0.31) if wide else inset.w
    var middle = inset.w * Float32(0.30) if wide else inset.w
    var h = max(panel.h - header - gap - th.pad_xs, Float32(0))
    var y = panel.y + header + th.pad_xs
    var history = UiRect(inset.x, y, first, h)
    var timings = UiRect(history.x1() + gap, y, middle, h) if wide else history
    var details = UiRect(timings.x1() + gap, y, inset.x1() - timings.x1() - gap, h) if wide else history
    var brand_w = th.scaled(98) if panel.w >= th.scaled(390) else Float32(0)
    if brand_w > 0:
        var icon = th.scaled(15)
        _ = ui_emit_icon_ctx(state.ui_ctx, inset.x, panel.y + (header - icon) * 0.5,
                             icon, ICON_PROFILER, th.accent, state.ui_ctx.clip.current())
        ui_label(state.ui_ctx, UiRect(inset.x + icon + th.pad_xs, panel.y, brand_w - icon, header),
                 String("Profiler"), th.text_primary, th.font_md)
    if wide:
        ui_label(state.ui_ctx, UiRect(history.x + brand_w, panel.y, history.w - brand_w, header),
                 String("Last 90 samples"), th.text_secondary, th.font_sm)
        ui_label(state.ui_ctx, UiRect(timings.x, panel.y, timings.w, header),
                 String("GPU pass groups"), th.text_primary, th.font_md)
        ui_label(state.ui_ctx, UiRect(details.x, panel.y, details.w - side - gap, header),
                 String("Memory and scene"), th.text_primary, th.font_md)
    else:
        var tabs = UiRect(inset.x + brand_w, close.y, min(th.scaled(280), max(close.x - inset.x - brand_w - gap, Float32(0))), side)
        if ui_tab_bar(state.ui_ctx, ui_id("prof_tabs"), tabs, String("History"), String("Passes"), String("Scene"),
                      String(""), 3, state.profiler_history.tab):
            state.layout_dirty = 1

    if wide or state.profiler_history.tab == 0:
        var graph_h = max((history.h - th.scaled(24)) * 0.5, Float32(0))
        state.ui_ctx.clip.push(history)
        _draw_history(state, UiRect(history.x, y, history.w, graph_h), True)
        _draw_history(state, UiRect(history.x, y + graph_h + th.pad_xs, history.w, graph_h), False)
        var footer = Array[UInt8, 64](fill=0)
        var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(footer.unsafe_ptr()))
        var n = 0
        fmt_str(dst, n, 64, "Previous UI frame    Limit ")
        fmt_u64(dst, n, 64, UInt64(state.ui_ctx.out_cap))
        ui_label_bytes(state.ui_ctx, UiRect(history.x, history.y1() - th.scaled(18), history.w, th.scaled(18)),
                       Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(dst)), n, th.text_secondary, th.font_sm)
        _ = footer.unsafe_ptr()
        state.ui_ctx.clip.pop()
    if wide or state.profiler_history.tab == 1:
        state.ui_ctx.clip.push(timings)
        var note_h = th.scaled(18)
        _draw_pass_groups(state, gt, UiRect(timings.x, y, timings.w, max(timings.h - note_h, Float32(0))))
        if gt.telemetry_valid != 0:
            ui_label(state.ui_ctx, UiRect(timings.x, timings.y1() - note_h, timings.w, note_h),
                     String("* Includes post-processing"), th.text_secondary, th.font_sm)
        state.ui_ctx.clip.pop()
    if wide or state.profiler_history.tab == 2:
        state.ui_ctx.clip.push(details)
        _draw_scene_stats(state, gt, frame, caps, details)
        state.ui_ctx.clip.pop()
    if ui_hit_test(state.ui_ctx, panel):
        state.ui_ctx.input.hover_consumed = True
    state.ui_ctx.clip.pop()
