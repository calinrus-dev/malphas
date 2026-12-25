from std.testing import TestSuite, assert_equal, assert_true
from render_graph import RgResourceKind, RgUsage, RgUsageState, rg_usage_to_vk
from renderer.graph import (
    RenderGraph,
    RG_RES_BUFFER,
    RG_RES_IMAGE_COLOR,
    RG_RES_IMAGE_DEPTH,
    RG_RES_SWAPCHAIN,
    RG_USAGE_COMPUTE_READ,
    RG_USAGE_COMPUTE_WRITE,
    RG_USAGE_VERTEX_READ,
    RG_USAGE_FRAGMENT_SAMPLED,
    RG_USAGE_COLOR_WRITE,
    RG_USAGE_PRESENT,
    RG_PASS_COMPUTE,
    RG_PASS_GRAPHICS,
    RG_PASS_TRANSFER,
    VK_STAGE2_COMPUTE_SHADER,
    VK_STAGE2_VERTEX_SHADER,
    VK_STAGE2_INDEX_INPUT,
    VK_ACCESS2_SHADER_STORAGE_WRITE,
    VK_ACCESS2_SHADER_STORAGE_READ,
    VK_ACCESS2_INDEX_READ,
    VK_LAYOUT_UNDEFINED,
    VK_LAYOUT_COLOR_ATTACHMENT,
    VK_LAYOUT_SHADER_READ_ONLY,
    VK_LAYOUT_PRESENT_SRC,
    rg_reset,
    rg_add_resource,
    rg_add_pass,
    rg_pass_use,
    rg_add_explicit_edge,
    rg_compile,
    rg_build_malphas_frame_graph,
)


def test_dead_pass_culling_and_transient_aliasing() raises:
    var rg = RenderGraph()
    var r_a = rg_add_resource(rg, RG_RES_IMAGE_COLOR, False, 2 << 20, 65536)
    var r_b = rg_add_resource(rg, RG_RES_IMAGE_COLOR, False, 2 << 20, 65536)
    var r_c = rg_add_resource(rg, RG_RES_IMAGE_COLOR, False, 2 << 20, 65536)
    var r_dead = rg_add_resource(rg, RG_RES_IMAGE_COLOR, False, 8 << 20, 65536)
    var r_swap = rg_add_resource(rg, RG_RES_SWAPCHAIN, True, 0, 65536)

    var p0 = rg_add_pass(rg, 10, RG_PASS_GRAPHICS, False)
    assert_equal(rg_pass_use(rg, p0, r_a, RG_USAGE_COLOR_WRITE), Int32(0))

    var p_dead = rg_add_pass(rg, 99, RG_PASS_GRAPHICS, False)
    assert_equal(rg_pass_use(rg, p_dead, r_dead, RG_USAGE_COLOR_WRITE), Int32(0))

    var p1 = rg_add_pass(rg, 11, RG_PASS_GRAPHICS, False)
    assert_equal(rg_pass_use(rg, p1, r_a, RG_USAGE_FRAGMENT_SAMPLED), Int32(0))
    assert_equal(rg_pass_use(rg, p1, r_b, RG_USAGE_COLOR_WRITE), Int32(0))

    var p2 = rg_add_pass(rg, 12, RG_PASS_GRAPHICS, False)
    assert_equal(rg_pass_use(rg, p2, r_b, RG_USAGE_FRAGMENT_SAMPLED), Int32(0))
    assert_equal(rg_pass_use(rg, p2, r_c, RG_USAGE_COLOR_WRITE), Int32(0))

    var p3 = rg_add_pass(rg, 13, RG_PASS_GRAPHICS, False)
    assert_equal(rg_pass_use(rg, p3, r_b, RG_USAGE_FRAGMENT_SAMPLED), Int32(0))
    assert_equal(rg_pass_use(rg, p3, r_c, RG_USAGE_FRAGMENT_SAMPLED), Int32(0))
    assert_equal(rg_pass_use(rg, p3, r_swap, RG_USAGE_COLOR_WRITE), Int32(0))

    var p4 = rg_add_pass(rg, 14, RG_PASS_TRANSFER, True)
    assert_equal(rg_pass_use(rg, p4, r_swap, RG_USAGE_PRESENT), Int32(0))

    assert_equal(rg_compile(rg), Int32(0))
    assert_equal(rg.live_pass_count, UInt32(5))
    assert_equal(rg.passes[Int(p_dead)].is_live, UInt32(0))
    assert_equal(rg.resources[Int(r_dead)].is_live, UInt32(0))

    # r_a lifetime [0..1], r_b [1..3], r_c [2..3] -> r_c MUST alias onto r_a (peak 4 MiB vs 6 MiB unaliased)
    assert_equal(rg.transient_unaliased_bytes, UInt64(6 << 20))
    assert_equal(rg.transient_peak_bytes, UInt64(4 << 20))
    assert_equal(rg.resources[Int(r_a)].alias_offset, rg.resources[Int(r_c)].alias_offset)
    assert_true(rg.resources[Int(r_b)].alias_offset != rg.resources[Int(r_a)].alias_offset)

    # The first barrier of r_c waits for the last access of r_a, a read
    var reuse = rg.barriers[Int(rg.passes[Int(p2)].barrier_start) + 1]
    assert_equal(reuse.resource_id, r_c)
    assert_equal(reuse.src_stage, rg_usage_to_vk(RG_USAGE_FRAGMENT_SAMPLED, RG_RES_IMAGE_COLOR).stage)
    assert_equal(reuse.src_access, UInt64(0))
    assert_equal(reuse.old_layout, UInt32(0))

    # Zero spurious barrier on r_b read-after-read in p3 (only r_c + r_swap transition)
    assert_equal(rg.passes[Int(p3)].barrier_count, UInt32(2))

    # Verify final present barrier layout
    var pres_b = rg.barriers[Int(rg.passes[Int(p4)].barrier_start)]
    assert_equal(pres_b.old_layout, VK_LAYOUT_COLOR_ATTACHMENT)
    assert_equal(pres_b.new_layout, VK_LAYOUT_PRESENT_SRC)


def _add_buffer_readers(mut rg: RenderGraph, second: RgUsage) raises -> UInt32:
    var buf = rg_add_resource(rg, RG_RES_BUFFER, True, 1024, 256)
    for usage in [RG_USAGE_COMPUTE_WRITE, RG_USAGE_COMPUTE_READ, second]:
        var kind = RG_PASS_GRAPHICS if usage == RG_USAGE_VERTEX_READ else RG_PASS_COMPUTE
        var pid = rg_add_pass(rg, rg.pass_count, kind, True)
        assert_equal(rg_pass_use(rg, pid, buf, usage), Int32(0))
    return buf


def test_buffer_writer_reaches_each_reader_stage() raises:
    for second in [RG_USAGE_COMPUTE_READ, RG_USAGE_VERTEX_READ]:
        var rg = RenderGraph()
        var buf = _add_buffer_readers(rg, second)
        assert_equal(rg_compile(rg), Int32(0))
        assert_equal(rg.live_pass_count, UInt32(3))
        var vertex = second == RG_USAGE_VERTEX_READ
        assert_equal(rg.barrier_count, UInt32(2) if vertex else UInt32(1))
        var readers = VK_STAGE2_COMPUTE_SHADER
        for i in range(Int(rg.barrier_count)):
            var reader = rg.passes[i + 1]
            assert_equal(reader.barrier_count, UInt32(1))
            var b = rg.barriers[Int(reader.barrier_start)]
            assert_equal(b.src_stage, VK_STAGE2_COMPUTE_SHADER)
            assert_equal(b.src_access, VK_ACCESS2_SHADER_STORAGE_WRITE)
            var stage = VK_STAGE2_COMPUTE_SHADER if i == 0 else VK_STAGE2_VERTEX_SHADER | VK_STAGE2_INDEX_INPUT
            var access = VK_ACCESS2_SHADER_STORAGE_READ if i == 0 else VK_ACCESS2_SHADER_STORAGE_READ | VK_ACCESS2_INDEX_READ
            assert_equal(b.dst_stage, stage)
            assert_equal(b.dst_access, access)
            readers |= stage

        var writer = rg_add_pass(rg, 3, RG_PASS_COMPUTE, True)
        assert_equal(rg_pass_use(rg, writer, buf, RG_USAGE_COMPUTE_WRITE), Int32(0))
        assert_equal(rg_compile(rg), Int32(0))
        assert_equal(rg.passes[Int(writer)].barrier_count, UInt32(1))
        assert_equal(rg.barriers[Int(rg.passes[Int(writer)].barrier_start)].src_stage, readers)


def test_cycle_invalidates_plan_and_reset_restores_reader_scopes() raises:
    var rg = RenderGraph()
    _ = _add_buffer_readers(rg, RG_USAGE_VERTEX_READ)
    assert_equal(rg_compile(rg), Int32(0))
    assert_equal(rg.barrier_count, UInt32(2))
    var scopes = [rg.barriers[0], rg.barriers[1]]
    assert_equal(rg_add_explicit_edge(rg, 2, 0), Int32(0))
    assert_equal(rg.compiled, UInt32(0))
    assert_equal(rg_compile(rg), Int32(-3))
    assert_equal(rg.compiled, UInt32(0))
    assert_equal(rg.live_pass_count, UInt32(0))
    assert_equal(rg.barrier_count, UInt32(0))

    rg_reset(rg)
    _ = _add_buffer_readers(rg, RG_USAGE_VERTEX_READ)
    for _ in range(2):
        assert_equal(rg_compile(rg), Int32(0))
        assert_equal(rg.compiled, UInt32(1))
        assert_equal(rg.live_pass_count, UInt32(3))
        assert_equal(rg.barrier_count, UInt32(2))
        for i in range(2):
            var b = rg.barriers[i]
            assert_equal(b.src_stage, scopes[i].src_stage)
            assert_equal(b.src_access, scopes[i].src_access)
            assert_equal(b.dst_stage, scopes[i].dst_stage)
            assert_equal(b.dst_access, scopes[i].dst_access)


def test_buffer_waits_for_the_memory_it_reuses() raises:
    var rg = RenderGraph()
    for i in range(2):
        var buf = rg_add_resource(rg, RG_RES_BUFFER, False, 1024, 256)
        assert_equal(rg_pass_use(rg, rg_add_pass(rg, UInt32(i), RG_PASS_COMPUTE, True), buf, RG_USAGE_COMPUTE_WRITE), Int32(0))
    assert_equal(rg_compile(rg), Int32(0))
    assert_equal(rg.transient_peak_bytes, UInt64(1024))
    assert_equal(rg.barrier_count, UInt32(1))
    var write = rg_usage_to_vk(RG_USAGE_COMPUTE_WRITE, RG_RES_BUFFER)
    assert_equal(rg.barriers[0].resource_id, UInt32(1))
    assert_equal(rg.barriers[0].src_stage, write.stage)
    assert_equal(rg.barriers[0].src_access, write.access)


def test_color_scope_covers_load_op() raises:
    var state = rg_usage_to_vk(RG_USAGE_COLOR_WRITE, RG_RES_IMAGE_COLOR)
    assert_equal(state.access, UInt64(128 | 256))  # color attachment read | write


def test_canonical_malphas_11pass_frame_graph_and_non_overlap() raises:
    var rg = RenderGraph()
    assert_equal(rg_build_malphas_frame_graph(rg, 2560, 1440, False), Int32(0))
    assert_equal(rg.live_pass_count, UInt32(11))
    assert_true(rg.barrier_count >= 12)
    # r_ind1 (dies at exec 2) and r_ind2 (starts at exec 4) MUST alias in transient VRAM!
    assert_true(rg.transient_peak_bytes < rg.transient_unaliased_bytes)

    # Mathematical non-overlap proof across ALL pairs of live transient resources
    for i in range(Int(rg.resource_count)):
        var a = rg.resources[i]
        if a.imported != 0 or a.is_live == 0 or a.size_bytes == 0:
            continue
        var a0 = a.alias_offset
        var a1 = a0 + ((a.size_bytes + a.alignment - 1) & ~(a.alignment - 1))
        assert_equal(a0 & (a.alignment - 1), UInt64(0))
        for j in range(i + 1, Int(rg.resource_count)):
            var b = rg.resources[j]
            if b.imported != 0 or b.is_live == 0 or b.size_bytes == 0:
                continue
            var time_overlap = not (a.last_exec < b.first_exec or b.last_exec < a.first_exec)
            if time_overlap:
                var b0 = b.alias_offset
                var b1 = b0 + ((b.size_bytes + b.alignment - 1) & ~(b.alignment - 1))
                assert_true(a1 <= b0 or b1 <= a0)

    # Frame >= 1 (hiz_valid=True) compiles cleanly with fewer initial layout transitions on Hi-Z
    var b_f0 = rg.barrier_count
    assert_equal(rg_build_malphas_frame_graph(rg, 2560, 1440, True), Int32(0))
    assert_equal(rg.live_pass_count, UInt32(11))
    assert_true(rg.barrier_count <= b_f0)


def test_usage_states_match_vk_graph_c() raises:
    """Literals are the Vulkan values that `usage_to_vk` in `pal/vk_graph.c` returns."""
    def check(usage: RgUsage, buffer: RgUsageState, image_access: UInt64) raises:
        for kind in [RgResourceKind.buffer, RgResourceKind.image_color]:
            var got = rg_usage_to_vk(usage, kind)
            assert_equal(got.stage, buffer.stage)
            assert_equal(got.access, buffer.access if kind == RgResourceKind.buffer else image_access)
            assert_equal(got.layout, buffer.layout)
            assert_equal(got.is_write, buffer.is_write)

    check(RgUsage.none, RgUsageState(0, 0, 0, 0), 0)
    check(RgUsage.transfer_src, RgUsageState(0x1000, 0x800, 6, 0), 0x800)
    check(RgUsage.transfer_dst, RgUsageState(0x1000, 0x1000, 7, 1), 0x1000)
    check(RgUsage.compute_read, RgUsageState(0x800, 0x200000000, 5, 0), 0x100000000)
    check(RgUsage.compute_write, RgUsageState(0x800, 0x400000000, 1, 1), 0x400000000)
    check(RgUsage.compute_rw, RgUsageState(0x800, 0x600000000, 1, 1), 0x600000000)
    check(RgUsage.indirect_read, RgUsageState(0x2, 0x1, 0, 0), 0x1)
    check(RgUsage.vertex_read, RgUsageState(0x1000000008, 0x200000002, 0, 0), 0x200000002)
    check(RgUsage.fragment_sampled, RgUsageState(0x80, 0x200000000, 5, 0), 0x100000000)
    check(RgUsage.color_write, RgUsageState(0x400, 0x180, 2, 1), 0x180)
    check(RgUsage.depth_write, RgUsageState(0x300, 0x600, 3, 1), 0x600)
    check(RgUsage.depth_read, RgUsageState(0x300, 0x200, 1000241001, 0), 0x200)
    check(RgUsage.present, RgUsageState(0, 0, 1000001002, 1), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
