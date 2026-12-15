"""
Declarative Render Graph compiler in freestanding Mojo 1.2.
Compiles pass/resource declarations into topological execution order,
dead-pass culling, minimal Vulkan 1.3 synchronization2 barriers, and
disjoint-lifetime transient VRAM aliasing offsets with zero heap allocation.
"""

comptime RG_MAX_PASSES: Int = 32
comptime RG_MAX_RESOURCES: Int = 48
comptime RG_MAX_ACCESSES: Int = 128
comptime RG_MAX_BARRIERS: Int = 128
comptime RG_NONE: UInt32 = 0xFFFFFFFF

# Resource kinds (ABI-aligned with pal/vk_graph.h)
comptime RG_RES_BUFFER: UInt32 = 0
comptime RG_RES_IMAGE_COLOR: UInt32 = 1
comptime RG_RES_IMAGE_DEPTH: UInt32 = 2
comptime RG_RES_IMAGE_HIZ: UInt32 = 3
comptime RG_RES_SWAPCHAIN: UInt32 = 4

# Resource usage states (ABI-aligned with pal/vk_graph.h)
comptime RG_USAGE_NONE: UInt32 = 0
comptime RG_USAGE_TRANSFER_SRC: UInt32 = 1
comptime RG_USAGE_TRANSFER_DST: UInt32 = 2
comptime RG_USAGE_COMPUTE_READ: UInt32 = 3
comptime RG_USAGE_COMPUTE_WRITE: UInt32 = 4
comptime RG_USAGE_COMPUTE_RW: UInt32 = 5
comptime RG_USAGE_INDIRECT_READ: UInt32 = 6
comptime RG_USAGE_VERTEX_READ: UInt32 = 7
comptime RG_USAGE_FRAGMENT_SAMPLED: UInt32 = 8
comptime RG_USAGE_COLOR_WRITE: UInt32 = 9
comptime RG_USAGE_DEPTH_WRITE: UInt32 = 10
comptime RG_USAGE_DEPTH_READ: UInt32 = 11
comptime RG_USAGE_PRESENT: UInt32 = 12

# Pass kinds
comptime RG_PASS_TRANSFER: UInt32 = 0
comptime RG_PASS_COMPUTE: UInt32 = 1
comptime RG_PASS_GRAPHICS: UInt32 = 2

# Vulkan 1.3 synchronization2 stage / access / layout constants
comptime VK_STAGE2_NONE: UInt64 = 0
comptime VK_STAGE2_DRAW_INDIRECT: UInt64 = 2
comptime VK_STAGE2_VERTEX_SHADER: UInt64 = 8
comptime VK_STAGE2_FRAGMENT_SHADER: UInt64 = 128
comptime VK_STAGE2_EARLY_FRAG_TESTS: UInt64 = 256
comptime VK_STAGE2_LATE_FRAG_TESTS: UInt64 = 512
comptime VK_STAGE2_COLOR_ATTACHMENT_OUT: UInt64 = 1024
comptime VK_STAGE2_COMPUTE_SHADER: UInt64 = 2048
comptime VK_STAGE2_TRANSFER: UInt64 = 4096
comptime VK_STAGE2_INDEX_INPUT: UInt64 = 0x1000000000

comptime VK_ACCESS2_NONE: UInt64 = 0
comptime VK_ACCESS2_INDIRECT_READ: UInt64 = 1
comptime VK_ACCESS2_INDEX_READ: UInt64 = 2
comptime VK_ACCESS2_COLOR_WRITE: UInt64 = 256
comptime VK_ACCESS2_DEPTH_READ: UInt64 = 512
comptime VK_ACCESS2_DEPTH_RW: UInt64 = 1536
comptime VK_ACCESS2_TRANSFER_READ: UInt64 = 2048
comptime VK_ACCESS2_TRANSFER_WRITE: UInt64 = 4096
comptime VK_ACCESS2_SHADER_SAMPLED_READ: UInt64 = 4294967296
comptime VK_ACCESS2_SHADER_STORAGE_READ: UInt64 = 8589934592
comptime VK_ACCESS2_SHADER_STORAGE_WRITE: UInt64 = 17179869184

comptime VK_LAYOUT_UNDEFINED: UInt32 = 0
comptime VK_LAYOUT_GENERAL: UInt32 = 1
comptime VK_LAYOUT_COLOR_ATTACHMENT: UInt32 = 2
comptime VK_LAYOUT_DEPTH_STENCIL_ATTACHMENT: UInt32 = 3
comptime VK_LAYOUT_SHADER_READ_ONLY: UInt32 = 5
comptime VK_LAYOUT_TRANSFER_SRC: UInt32 = 6
comptime VK_LAYOUT_TRANSFER_DST: UInt32 = 7
comptime VK_LAYOUT_DEPTH_READ_ONLY: UInt32 = 1000241001
comptime VK_LAYOUT_PRESENT_SRC: UInt32 = 1000001002


@fieldwise_init
struct RgUsageState(TrivialRegisterPassable):
    var stage: UInt64
    var access: UInt64
    var layout: UInt32
    var is_write: UInt32


@always_inline
def rg_usage_to_vk(usage: UInt32, res_kind: UInt32) -> RgUsageState:
    if usage == RG_USAGE_TRANSFER_SRC:
        return RgUsageState(VK_STAGE2_TRANSFER, VK_ACCESS2_TRANSFER_READ, VK_LAYOUT_TRANSFER_SRC, 0)
    if usage == RG_USAGE_TRANSFER_DST:
        return RgUsageState(VK_STAGE2_TRANSFER, VK_ACCESS2_TRANSFER_WRITE, VK_LAYOUT_TRANSFER_DST, 1)
    if usage == RG_USAGE_COMPUTE_READ:
        var acc = VK_ACCESS2_SHADER_STORAGE_READ if res_kind == RG_RES_BUFFER else VK_ACCESS2_SHADER_SAMPLED_READ
        return RgUsageState(VK_STAGE2_COMPUTE_SHADER, acc, VK_LAYOUT_SHADER_READ_ONLY, 0)
    if usage == RG_USAGE_COMPUTE_WRITE:
        return RgUsageState(VK_STAGE2_COMPUTE_SHADER, VK_ACCESS2_SHADER_STORAGE_WRITE, VK_LAYOUT_GENERAL, 1)
    if usage == RG_USAGE_COMPUTE_RW:
        return RgUsageState(
            VK_STAGE2_COMPUTE_SHADER,
            VK_ACCESS2_SHADER_STORAGE_READ | VK_ACCESS2_SHADER_STORAGE_WRITE,
            VK_LAYOUT_GENERAL,
            1,
        )
    if usage == RG_USAGE_INDIRECT_READ:
        return RgUsageState(VK_STAGE2_DRAW_INDIRECT, VK_ACCESS2_INDIRECT_READ, VK_LAYOUT_UNDEFINED, 0)
    if usage == RG_USAGE_VERTEX_READ:
        return RgUsageState(
            VK_STAGE2_VERTEX_SHADER | VK_STAGE2_INDEX_INPUT,
            VK_ACCESS2_SHADER_STORAGE_READ | VK_ACCESS2_INDEX_READ,
            VK_LAYOUT_UNDEFINED,
            0,
        )
    if usage == RG_USAGE_FRAGMENT_SAMPLED:
        var acc = VK_ACCESS2_SHADER_STORAGE_READ if res_kind == RG_RES_BUFFER else VK_ACCESS2_SHADER_SAMPLED_READ
        return RgUsageState(VK_STAGE2_FRAGMENT_SHADER, acc, VK_LAYOUT_SHADER_READ_ONLY, 0)
    if usage == RG_USAGE_COLOR_WRITE:
        return RgUsageState(VK_STAGE2_COLOR_ATTACHMENT_OUT, VK_ACCESS2_COLOR_WRITE, VK_LAYOUT_COLOR_ATTACHMENT, 1)
    if usage == RG_USAGE_DEPTH_WRITE:
        return RgUsageState(
            VK_STAGE2_EARLY_FRAG_TESTS | VK_STAGE2_LATE_FRAG_TESTS,
            VK_ACCESS2_DEPTH_RW,
            VK_LAYOUT_DEPTH_STENCIL_ATTACHMENT,
            1,
        )
    if usage == RG_USAGE_DEPTH_READ:
        return RgUsageState(
            VK_STAGE2_EARLY_FRAG_TESTS | VK_STAGE2_LATE_FRAG_TESTS,
            VK_ACCESS2_DEPTH_READ,
            VK_LAYOUT_DEPTH_READ_ONLY,
            0,
        )
    if usage == RG_USAGE_PRESENT:
        return RgUsageState(VK_STAGE2_NONE, VK_ACCESS2_NONE, VK_LAYOUT_PRESENT_SRC, 1)
    return RgUsageState(VK_STAGE2_NONE, VK_ACCESS2_NONE, VK_LAYOUT_UNDEFINED, 0)


@always_inline
def _rg_align_up(v: UInt64, a: UInt64) -> UInt64:
    var eff = a if a >= 256 else UInt64(256)
    return (v + (eff - 1)) & ~(eff - 1)


@fieldwise_init
struct RgResourceDesc(TrivialRegisterPassable):
    var kind: UInt32
    var imported: UInt32
    var size_bytes: UInt64
    var alignment: UInt64
    var width: UInt32
    var height: UInt32
    var mip_levels: UInt32
    var initial_layout: UInt32
    var first_exec: UInt32
    var last_exec: UInt32
    var alias_offset: UInt64
    var is_live: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 256, 0, 0, 1, 0, RG_NONE, 0, 0, 0, 0)


@fieldwise_init
struct RgAccessDesc(TrivialRegisterPassable):
    var resource_id: UInt32
    var usage: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0)


@fieldwise_init
struct RgBarrierDesc(TrivialRegisterPassable):
    var resource_id: UInt32
    var is_image: UInt32
    var src_stage: UInt64
    var src_access: UInt64
    var dst_stage: UInt64
    var dst_access: UInt64
    var old_layout: UInt32
    var new_layout: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0)


@fieldwise_init
struct RgPassDesc(TrivialRegisterPassable):
    var tag_id: UInt32
    var kind: UInt32
    var side_effect: UInt32
    var access_start: UInt32
    var access_count: UInt32
    var barrier_start: UInt32
    var barrier_count: UInt32
    var exec_order: UInt32
    var is_live: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


@fieldwise_init
struct RgResTrack(TrivialRegisterPassable):
    var stage: UInt64
    var access: UInt64
    var layout: UInt32
    var was_write: UInt32
    var used: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0)


struct RenderGraph(Movable):
    """Zero-heap freestanding declarative Render Graph compiler."""
    var resources: Array[RgResourceDesc, RG_MAX_RESOURCES]
    var accesses: Array[RgAccessDesc, RG_MAX_ACCESSES]
    var passes: Array[RgPassDesc, RG_MAX_PASSES]
    var barriers: Array[RgBarrierDesc, RG_MAX_BARRIERS]
    var explicit_edges: Array[UInt32, RG_MAX_PASSES]
    var exec_order: Array[UInt32, RG_MAX_PASSES]
    var resource_count: UInt32
    var access_count: UInt32
    var pass_count: UInt32
    var live_pass_count: UInt32
    var barrier_count: UInt32
    var compiled: UInt32
    var transient_peak_bytes: UInt64
    var transient_unaliased_bytes: UInt64

    def __init__(out self):
        self.resources = Array[RgResourceDesc, RG_MAX_RESOURCES](fill=RgResourceDesc.empty())
        self.accesses = Array[RgAccessDesc, RG_MAX_ACCESSES](fill=RgAccessDesc.empty())
        self.passes = Array[RgPassDesc, RG_MAX_PASSES](fill=RgPassDesc.empty())
        self.barriers = Array[RgBarrierDesc, RG_MAX_BARRIERS](fill=RgBarrierDesc.empty())
        self.explicit_edges = Array[UInt32, RG_MAX_PASSES](fill=UInt32(0))
        self.exec_order = Array[UInt32, RG_MAX_PASSES](fill=UInt32(0))
        self.resource_count = 0
        self.access_count = 0
        self.pass_count = 0
        self.live_pass_count = 0
        self.barrier_count = 0
        self.compiled = 0
        self.transient_peak_bytes = 0
        self.transient_unaliased_bytes = 0


def rg_reset(mut rg: RenderGraph):
    rg.resource_count = 0
    rg.access_count = 0
    rg.pass_count = 0
    rg.live_pass_count = 0
    rg.barrier_count = 0
    rg.compiled = 0
    rg.transient_peak_bytes = 0
    rg.transient_unaliased_bytes = 0
    var ee = rg.explicit_edges.unsafe_ptr()
    for i in range(RG_MAX_PASSES):
        ee[unsafe_offset=i] = 0


def rg_add_resource(
    mut rg: RenderGraph,
    kind: UInt32,
    imported: Bool,
    size_bytes: UInt64,
    alignment: UInt64 = 65536,
    width: UInt32 = 0,
    height: UInt32 = 0,
    mip_levels: UInt32 = 1,
    initial_layout: UInt32 = VK_LAYOUT_UNDEFINED,
) -> UInt32:
    if Int(rg.resource_count) >= RG_MAX_RESOURCES:
        return RG_NONE
    var rid = rg.resource_count
    rg.resource_count += 1
    var eff_align = alignment if alignment >= 256 else UInt64(256)
    var mips = mip_levels if mip_levels > 0 else UInt32(1)
    rg.resources.unsafe_ptr()[unsafe_offset=Int(rid)] = RgResourceDesc(
        kind,
        UInt32(1) if imported else UInt32(0),
        size_bytes,
        eff_align,
        width,
        height,
        mips,
        initial_layout,
        RG_NONE,
        0,
        0,
        0,
        0,
    )
    return rid


def rg_add_pass(
    mut rg: RenderGraph,
    tag_id: UInt32,
    kind: UInt32,
    side_effect: Bool = False,
) -> UInt32:
    if Int(rg.pass_count) >= RG_MAX_PASSES:
        return RG_NONE
    var pid = rg.pass_count
    rg.pass_count += 1
    rg.passes.unsafe_ptr()[unsafe_offset=Int(pid)] = RgPassDesc(
        tag_id,
        kind,
        UInt32(1) if side_effect else UInt32(0),
        rg.access_count,
        0,
        0,
        0,
        0,
        0,
        0,
    )
    return pid


def rg_pass_use(mut rg: RenderGraph, pass_id: UInt32, resource_id: UInt32, usage: UInt32) -> Int32:
    if pass_id >= rg.pass_count or resource_id >= rg.resource_count or Int(rg.access_count) >= RG_MAX_ACCESSES:
        return -1
    var p_ptr = rg.passes.unsafe_ptr()
    var p = p_ptr[unsafe_offset=Int(pass_id)]
    if p.access_count == 0:
        p.access_start = rg.access_count
    elif p.access_start + p.access_count != rg.access_count:
        return -2
    rg.accesses.unsafe_ptr()[unsafe_offset=Int(rg.access_count)] = RgAccessDesc(resource_id, usage)
    rg.access_count += 1
    p.access_count += 1
    p_ptr[unsafe_offset=Int(pass_id)] = p
    return 0


def rg_add_explicit_edge(mut rg: RenderGraph, from_pass: UInt32, to_pass: UInt32) -> Int32:
    if from_pass >= rg.pass_count or to_pass >= rg.pass_count:
        return -1
    rg.explicit_edges.unsafe_ptr()[unsafe_offset=Int(from_pass)] |= (UInt32(1) << to_pass)
    return 0


def rg_compile(mut rg: RenderGraph) -> Int32:
    """Compiles pass DAG, culls dead passes, emits minimal sync2 barriers, and aliases transient VRAM."""
    var np = Int(rg.pass_count)
    var nr = Int(rg.resource_count)
    if np == 0:
        rg.compiled = 1
        return 0

    var adj_arr = Array[UInt32, RG_MAX_PASSES](fill=UInt32(0))
    var rev_arr = Array[UInt32, RG_MAX_PASSES](fill=UInt32(0))
    var indeg_arr = Array[UInt32, RG_MAX_PASSES](fill=UInt32(0))
    var lw_arr = Array[UInt32, RG_MAX_RESOURCES](fill=RG_NONE)
    var lr_arr = Array[UInt32, RG_MAX_RESOURCES](fill=UInt32(0))

    var adj = adj_arr.unsafe_ptr()
    var rev = rev_arr.unsafe_ptr()
    var indeg = indeg_arr.unsafe_ptr()
    var lw = lw_arr.unsafe_ptr()
    var lr = lr_arr.unsafe_ptr()
    var p_ptr = rg.passes.unsafe_ptr()
    var r_ptr = rg.resources.unsafe_ptr()
    var a_ptr = rg.accesses.unsafe_ptr()
    var ee_ptr = rg.explicit_edges.unsafe_ptr()

    # 1. Explicit edges + implicit RAW/WAR/WAW hazard edges
    for p in range(np):
        var mask = ee_ptr[unsafe_offset=p]
        for q in range(np):
            if (mask & (UInt32(1) << UInt32(q))) != 0:
                if p == q:
                    return -3
                if (adj[unsafe_offset=p] & (UInt32(1) << UInt32(q))) == 0:
                    adj[unsafe_offset=p] |= (UInt32(1) << UInt32(q))
                    rev[unsafe_offset=q] |= (UInt32(1) << UInt32(p))
                    indeg[unsafe_offset=q] += 1

    for p in range(np):
        var pass_d = p_ptr[unsafe_offset=p]
        for ai in range(Int(pass_d.access_count)):
            var ac = a_ptr[unsafe_offset=Int(pass_d.access_start) + ai]
            var rid = Int(ac.resource_id)
            var us = rg_usage_to_vk(ac.usage, r_ptr[unsafe_offset=rid].kind)
            var prev_w = lw[unsafe_offset=rid]
            if prev_w != RG_NONE and Int(prev_w) != p:
                if (adj[unsafe_offset=Int(prev_w)] & (UInt32(1) << UInt32(p))) == 0:
                    adj[unsafe_offset=Int(prev_w)] |= (UInt32(1) << UInt32(p))
                    rev[unsafe_offset=p] |= (UInt32(1) << prev_w)
                    indeg[unsafe_offset=p] += 1
            if us.is_write != 0:
                var rmask = lr[unsafe_offset=rid]
                for q in range(np):
                    if (rmask & (UInt32(1) << UInt32(q))) != 0 and q != p:
                        if (adj[unsafe_offset=q] & (UInt32(1) << UInt32(p))) == 0:
                            adj[unsafe_offset=q] |= (UInt32(1) << UInt32(p))
                            rev[unsafe_offset=p] |= (UInt32(1) << UInt32(q))
                            indeg[unsafe_offset=p] += 1
                lw[unsafe_offset=rid] = UInt32(p)
                lr[unsafe_offset=rid] = 0
            else:
                lr[unsafe_offset=rid] |= (UInt32(1) << UInt32(p))

    # 2. Reverse reachability from side-effect & imported-write roots (dead-pass culling)
    var live_mask: UInt32 = 0
    var q_arr = Array[UInt32, RG_MAX_PASSES](fill=UInt32(0))
    var q_ptr = q_arr.unsafe_ptr()
    var qh: Int = 0
    var qt: Int = 0
    for p in range(np):
        var pass_d = p_ptr[unsafe_offset=p]
        var is_root = pass_d.side_effect != 0
        if not is_root:
            for ai in range(Int(pass_d.access_count)):
                var ac = a_ptr[unsafe_offset=Int(pass_d.access_start) + ai]
                var rs = r_ptr[unsafe_offset=Int(ac.resource_id)]
                var us = rg_usage_to_vk(ac.usage, rs.kind)
                if us.is_write != 0 and rs.imported != 0:
                    is_root = True
                    break
        if is_root:
            live_mask |= (UInt32(1) << UInt32(p))
            q_ptr[unsafe_offset=qt] = UInt32(p)
            qt += 1

    while qh < qt:
        var cur = Int(q_ptr[unsafe_offset=qh])
        qh += 1
        var deps = rev[unsafe_offset=cur]
        for d in range(np):
            if (deps & (UInt32(1) << UInt32(d))) != 0 and (live_mask & (UInt32(1) << UInt32(d))) == 0:
                live_mask |= (UInt32(1) << UInt32(d))
                q_ptr[unsafe_offset=qt] = UInt32(d)
                qt += 1

    # 3. Kahn topological sort preserving declaration order among ready passes
    var done_mask: UInt32 = 0
    var placed: Int = 0
    rg.live_pass_count = 0
    var eo_ptr = rg.exec_order.unsafe_ptr()
    while placed < np:
        var pick: Int = -1
        for p in range(np):
            if (done_mask & (UInt32(1) << UInt32(p))) == 0 and indeg[unsafe_offset=p] == 0:
                pick = p
                break
        if pick < 0:
            return -3
        done_mask |= (UInt32(1) << UInt32(pick))
        placed += 1
        var pd = p_ptr[unsafe_offset=pick]
        if (live_mask & (UInt32(1) << UInt32(pick))) != 0:
            var eo = rg.live_pass_count
            rg.live_pass_count += 1
            eo_ptr[unsafe_offset=Int(eo)] = UInt32(pick)
            pd.exec_order = eo
            pd.is_live = 1
        else:
            pd.is_live = 0
        p_ptr[unsafe_offset=pick] = pd
        var outs = adj[unsafe_offset=pick]
        for nxt in range(np):
            if (outs & (UInt32(1) << UInt32(nxt))) != 0:
                indeg[unsafe_offset=nxt] -= 1

    # 4. Minimal Vulkan 1.3 synchronization2 barrier synthesis & lifetime analysis
    var track_arr = Array[RgResTrack, RG_MAX_RESOURCES](fill=RgResTrack.empty())
    var track = track_arr.unsafe_ptr()
    for r in range(nr):
        var rd = r_ptr[unsafe_offset=r]
        track[unsafe_offset=r] = RgResTrack(0, 0, rd.initial_layout, 0, 0, 0)
        rd.is_live = 0
        rd.first_exec = RG_NONE
        rd.last_exec = 0
        rd.alias_offset = 0
        r_ptr[unsafe_offset=r] = rd

    rg.barrier_count = 0
    var b_ptr = rg.barriers.unsafe_ptr()
    for eo in range(Int(rg.live_pass_count)):
        var pid = Int(eo_ptr[unsafe_offset=eo])
        var pd = p_ptr[unsafe_offset=pid]
        pd.barrier_start = rg.barrier_count
        pd.barrier_count = 0

        for ai in range(Int(pd.access_count)):
            var ac = a_ptr[unsafe_offset=Int(pd.access_start) + ai]
            var rid = Int(ac.resource_id)
            var rd = r_ptr[unsafe_offset=rid]
            var dst = rg_usage_to_vk(ac.usage, rd.kind)
            var is_img: UInt32 = 1 if rd.kind != RG_RES_BUFFER else 0

            rd.is_live = 1
            if UInt32(eo) < rd.first_exec:
                rd.first_exec = UInt32(eo)
            if UInt32(eo) > rd.last_exec:
                rd.last_exec = UInt32(eo)
            r_ptr[unsafe_offset=rid] = rd

            var tr = track[unsafe_offset=rid]
            var layout_changed = (is_img != 0) and (tr.layout != dst.layout)
            var hazard = (tr.used != 0) and ((tr.was_write != 0) or (dst.is_write != 0))
            if layout_changed or hazard:
                if Int(rg.barrier_count) >= RG_MAX_BARRIERS:
                    return -4
                var src_st = tr.stage if tr.used != 0 else (
                    VK_STAGE2_COLOR_ATTACHMENT_OUT if rd.kind == RG_RES_SWAPCHAIN else VK_STAGE2_NONE
                )
                var src_ac = tr.access if (tr.used != 0 and tr.was_write != 0) else VK_ACCESS2_NONE
                b_ptr[unsafe_offset=Int(rg.barrier_count)] = RgBarrierDesc(
                    UInt32(rid),
                    is_img,
                    src_st,
                    src_ac,
                    dst.stage,
                    dst.access,
                    tr.layout,
                    dst.layout,
                )
                rg.barrier_count += 1
                pd.barrier_count += 1

            if tr.used != 0 and tr.was_write == 0 and dst.is_write == 0 and not layout_changed:
                tr.stage |= dst.stage
                tr.access |= dst.access
            else:
                tr.stage = dst.stage
                tr.access = dst.access
                tr.layout = dst.layout if is_img != 0 else VK_LAYOUT_UNDEFINED
                tr.was_write = dst.is_write
                tr.used = 1
            track[unsafe_offset=rid] = tr

        p_ptr[unsafe_offset=pid] = pd

    # 5. Greedy largest-first interval packing for transient VRAM aliasing
    var tids_arr = Array[UInt32, RG_MAX_RESOURCES](fill=UInt32(0))
    var tids = tids_arr.unsafe_ptr()
    var tcnt: Int = 0
    rg.transient_peak_bytes = 0
    rg.transient_unaliased_bytes = 0
    for r in range(nr):
        var rd = r_ptr[unsafe_offset=r]
        if rd.imported == 0 and rd.is_live != 0 and rd.size_bytes > 0:
            tids[unsafe_offset=tcnt] = UInt32(r)
            tcnt += 1
            rg.transient_unaliased_bytes += _rg_align_up(rd.size_bytes, rd.alignment)

    for i in range(tcnt):
        for j in range(i + 1, tcnt):
            if r_ptr[unsafe_offset=Int(tids[unsafe_offset=j])].size_bytes > r_ptr[unsafe_offset=Int(tids[unsafe_offset=i])].size_bytes:
                var tmp = tids[unsafe_offset=i]
                tids[unsafe_offset=i] = tids[unsafe_offset=j]
                tids[unsafe_offset=j] = tmp

    var placed_arr = Array[UInt32, RG_MAX_RESOURCES](fill=UInt32(0))
    var placed_tr = placed_arr.unsafe_ptr()
    var placed_cnt: Int = 0
    for i in range(tcnt):
        var cid = Int(tids[unsafe_offset=i])
        var cur = r_ptr[unsafe_offset=cid]
        var sz = _rg_align_up(cur.size_bytes, cur.alignment)
        var off: UInt64 = 0
        for _ in range(placed_cnt + 1):
            var bumped = False
            for k in range(placed_cnt):
                var other = r_ptr[unsafe_offset=Int(placed_tr[unsafe_offset=k])]
                var time_overlap = not (cur.last_exec < other.first_exec or other.last_exec < cur.first_exec)
                if not time_overlap:
                    continue
                var o_end = other.alias_offset + _rg_align_up(other.size_bytes, other.alignment)
                if off < o_end and other.alias_offset < off + sz:
                    off = _rg_align_up(o_end, cur.alignment)
                    bumped = True
            if not bumped:
                break
        cur.alias_offset = off
        r_ptr[unsafe_offset=cid] = cur
        if off + sz > rg.transient_peak_bytes:
            rg.transient_peak_bytes = off + sz
        placed_tr[unsafe_offset=placed_cnt] = UInt32(cid)
        placed_cnt += 1

    rg.compiled = 1
    return 0


def rg_build_malphas_frame_graph(
    mut rg: RenderGraph,
    fb_width: UInt32,
    fb_height: UInt32,
    hiz_valid: Bool,
) -> Int32:
    """Declares and compiles the canonical 11-pass 2-Phase Hi-Z + Sirius + UI frame graph."""
    rg_reset(rg)
    var px = UInt64(fb_width) * UInt64(fb_height)
    var r_scene = rg_add_resource(rg, RG_RES_BUFFER, True, 0, 256)
    var r_ind1 = rg_add_resource(rg, RG_RES_BUFFER, False, 1310720, 256)
    var r_ind2 = rg_add_resource(rg, RG_RES_BUFFER, False, 1310720, 256)
    var r_sirius = rg_add_resource(rg, RG_RES_BUFFER, True, 0, 256)
    var r_vis = rg_add_resource(rg, RG_RES_IMAGE_COLOR, False, px * 8, 65536, fb_width, fb_height, 1, VK_LAYOUT_UNDEFINED)
    var r_depth = rg_add_resource(rg, RG_RES_IMAGE_DEPTH, False, px * 4, 65536, fb_width, fb_height, 1, VK_LAYOUT_UNDEFINED)
    var hiz_init = VK_LAYOUT_SHADER_READ_ONLY if hiz_valid else VK_LAYOUT_UNDEFINED
    var r_hiz = rg_add_resource(rg, RG_RES_IMAGE_HIZ, True, px * 6, 65536, fb_width, fb_height, 10, hiz_init)
    var r_swap = rg_add_resource(rg, RG_RES_SWAPCHAIN, True, 0, 65536, fb_width, fb_height, 1, VK_LAYOUT_UNDEFINED)

    var p_scat = rg_add_pass(rg, 0, RG_PASS_COMPUTE, True)
    _ = rg_pass_use(rg, p_scat, r_scene, RG_USAGE_COMPUTE_WRITE)

    var p_c1 = rg_add_pass(rg, 1, RG_PASS_COMPUTE, False)
    _ = rg_pass_use(rg, p_c1, r_scene, RG_USAGE_COMPUTE_READ)
    _ = rg_pass_use(rg, p_c1, r_ind1, RG_USAGE_COMPUTE_WRITE)
    if hiz_valid:
        _ = rg_pass_use(rg, p_c1, r_hiz, RG_USAGE_COMPUTE_READ)

    var p_vis_p1 = rg_add_pass(rg, 2, RG_PASS_GRAPHICS, False)
    _ = rg_pass_use(rg, p_vis_p1, r_ind1, RG_USAGE_INDIRECT_READ)
    _ = rg_pass_use(rg, p_vis_p1, r_scene, RG_USAGE_VERTEX_READ)
    _ = rg_pass_use(rg, p_vis_p1, r_vis, RG_USAGE_COLOR_WRITE)
    _ = rg_pass_use(rg, p_vis_p1, r_depth, RG_USAGE_DEPTH_WRITE)

    var p_h1 = rg_add_pass(rg, 3, RG_PASS_COMPUTE, False)
    _ = rg_pass_use(rg, p_h1, r_depth, RG_USAGE_COMPUTE_READ)
    _ = rg_pass_use(rg, p_h1, r_hiz, RG_USAGE_COMPUTE_WRITE)

    var p_c2 = rg_add_pass(rg, 4, RG_PASS_COMPUTE, False)
    _ = rg_pass_use(rg, p_c2, r_hiz, RG_USAGE_COMPUTE_READ)
    _ = rg_pass_use(rg, p_c2, r_ind2, RG_USAGE_COMPUTE_WRITE)

    var p_vis_p2 = rg_add_pass(rg, 5, RG_PASS_GRAPHICS, False)
    _ = rg_pass_use(rg, p_vis_p2, r_ind2, RG_USAGE_INDIRECT_READ)
    _ = rg_pass_use(rg, p_vis_p2, r_vis, RG_USAGE_COLOR_WRITE)
    _ = rg_pass_use(rg, p_vis_p2, r_depth, RG_USAGE_DEPTH_WRITE)

    var p_h2 = rg_add_pass(rg, 6, RG_PASS_COMPUTE, True)
    _ = rg_pass_use(rg, p_h2, r_depth, RG_USAGE_COMPUTE_READ)
    _ = rg_pass_use(rg, p_h2, r_hiz, RG_USAGE_COMPUTE_WRITE)

    var p_sinv = rg_add_pass(rg, 7, RG_PASS_COMPUTE, False)
    _ = rg_pass_use(rg, p_sinv, r_scene, RG_USAGE_COMPUTE_READ)
    _ = rg_pass_use(rg, p_sinv, r_sirius, RG_USAGE_COMPUTE_RW)

    var p_supd = rg_add_pass(rg, 8, RG_PASS_COMPUTE, False)
    _ = rg_pass_use(rg, p_supd, r_sirius, RG_USAGE_COMPUTE_RW)

    var p_res = rg_add_pass(rg, 9, RG_PASS_GRAPHICS, False)
    _ = rg_pass_use(rg, p_res, r_vis, RG_USAGE_FRAGMENT_SAMPLED)
    _ = rg_pass_use(rg, p_res, r_hiz, RG_USAGE_FRAGMENT_SAMPLED)
    _ = rg_pass_use(rg, p_res, r_sirius, RG_USAGE_FRAGMENT_SAMPLED)
    _ = rg_pass_use(rg, p_res, r_swap, RG_USAGE_COLOR_WRITE)

    var p_pres = rg_add_pass(rg, 10, RG_PASS_TRANSFER, True)
    _ = rg_pass_use(rg, p_pres, r_swap, RG_USAGE_PRESENT)

    return rg_compile(rg)
