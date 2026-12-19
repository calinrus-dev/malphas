"""Standalone isolated verification test for `malphas_render_graph` (0 dependencies)."""

from std.testing import TestSuite, assert_equal, assert_true
from render_graph import (
    RG_PASS_COMPUTE,
    RG_PASS_GRAPHICS,
    RG_PASS_TRANSFER,
    RG_RES_BUFFER,
    RG_RES_IMAGE_COLOR,
    RG_RES_SWAPCHAIN,
    RG_USAGE_COLOR_WRITE,
    RG_USAGE_COMPUTE_WRITE,
    RG_USAGE_FRAGMENT_SAMPLED,
    RG_USAGE_PRESENT,
    VK_LAYOUT_UNDEFINED,
    RenderGraph,
    rg_add_explicit_edge,
    rg_add_pass,
    rg_add_resource,
    rg_compile,
    rg_pass_use,
    rg_reset,
    verify_render_graph_layouts,
)


def test_standalone_rg_compile_and_aliasing() raises:
    verify_render_graph_layouts()
    var rg = RenderGraph()
    rg_reset(rg)
    var r_tmp = rg_add_resource(rg, RG_RES_BUFFER, False, 1024 * 1024, 256)
    var r_col = rg_add_resource(rg, RG_RES_IMAGE_COLOR, False, 4 * 1024 * 1024, 65536, 1280, 720, 1, VK_LAYOUT_UNDEFINED)
    var r_swp = rg_add_resource(rg, RG_RES_SWAPCHAIN, True, 0, 65536, 1280, 720, 1, VK_LAYOUT_UNDEFINED)

    var p_dead = rg_add_pass(rg, 0, RG_PASS_COMPUTE, False)
    _ = rg_pass_use(rg, p_dead, r_tmp, RG_USAGE_COMPUTE_WRITE)

    var p_draw = rg_add_pass(rg, 1, RG_PASS_GRAPHICS, False)
    _ = rg_pass_use(rg, p_draw, r_col, RG_USAGE_COLOR_WRITE)

    var p_comp = rg_add_pass(rg, 2, RG_PASS_GRAPHICS, False)
    _ = rg_pass_use(rg, p_comp, r_col, RG_USAGE_FRAGMENT_SAMPLED)
    _ = rg_pass_use(rg, p_comp, r_swp, RG_USAGE_COLOR_WRITE)

    var p_pres = rg_add_pass(rg, 3, RG_PASS_TRANSFER, True)
    _ = rg_pass_use(rg, p_pres, r_swp, RG_USAGE_PRESENT)

    assert_equal(rg_compile(rg), Int32(0))
    assert_equal(Int(rg.live_pass_count), 3)
    assert_true(rg.barrier_count >= 3)

    # Rejected declarations preserve the plan. A cycle after a live prefix must discard it.
    assert_equal(rg_pass_use(rg, p_draw, r_col, RG_USAGE_COLOR_WRITE), Int32(-2))
    assert_equal(rg_add_explicit_edge(rg, p_pres, rg.pass_count), Int32(-1))
    assert_equal(rg.compiled, UInt32(1))
    assert_equal(rg_add_explicit_edge(rg, p_pres, p_comp), Int32(0))
    assert_equal(rg_compile(rg), Int32(-3))
    assert_equal(rg.compiled, UInt32(0))
    assert_equal(rg.live_pass_count, UInt32(0))
    assert_equal(rg.barrier_count, UInt32(0))
    assert_equal(rg.transient_peak_bytes, UInt64(0))
    assert_equal(rg.transient_unaliased_bytes, UInt64(0))


def test_empty_plan_and_declaration_changes() raises:
    var rg = RenderGraph()
    assert_equal(rg_compile(rg), Int32(0))
    assert_equal(rg.compiled, UInt32(1))
    var buf = rg_add_resource(rg, RG_RES_BUFFER, False, 256)
    assert_equal(rg.compiled, UInt32(0))
    assert_equal(rg_compile(rg), Int32(0))
    var pid = rg_add_pass(rg, 0, RG_PASS_COMPUTE, True)
    assert_equal(rg.compiled, UInt32(0))
    assert_equal(rg_compile(rg), Int32(0))
    assert_equal(rg_pass_use(rg, pid, buf, RG_USAGE_COMPUTE_WRITE), Int32(0))
    assert_equal(rg.compiled, UInt32(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
