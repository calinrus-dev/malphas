"""Malphas 11-pass canonical frame graph built atop the standalone `malphas_render_graph` compiler."""

from render_graph import (
    RG_MAX_ACCESSES,
    RG_MAX_BARRIERS,
    RG_MAX_PASSES,
    RG_MAX_RESOURCES,
    RG_NONE,
    RG_PASS_COMPUTE,
    RG_PASS_GRAPHICS,
    RG_PASS_TRANSFER,
    RG_RES_BUFFER,
    RG_RES_IMAGE_COLOR,
    RG_RES_IMAGE_DEPTH,
    RG_RES_IMAGE_HIZ,
    RG_RES_SWAPCHAIN,
    RG_USAGE_COLOR_WRITE,
    RG_USAGE_COMPUTE_READ,
    RG_USAGE_COMPUTE_RW,
    RG_USAGE_COMPUTE_WRITE,
    RG_USAGE_DEPTH_READ,
    RG_USAGE_DEPTH_WRITE,
    RG_USAGE_FRAGMENT_SAMPLED,
    RG_USAGE_INDIRECT_READ,
    RG_USAGE_NONE,
    RG_USAGE_PRESENT,
    RG_USAGE_TRANSFER_DST,
    RG_USAGE_TRANSFER_SRC,
    RG_USAGE_VERTEX_READ,
    VK_ACCESS2_COLOR_WRITE,
    VK_ACCESS2_DEPTH_READ,
    VK_ACCESS2_DEPTH_RW,
    VK_ACCESS2_INDEX_READ,
    VK_ACCESS2_INDIRECT_READ,
    VK_ACCESS2_NONE,
    VK_ACCESS2_SHADER_SAMPLED_READ,
    VK_ACCESS2_SHADER_STORAGE_READ,
    VK_ACCESS2_SHADER_STORAGE_WRITE,
    VK_ACCESS2_TRANSFER_READ,
    VK_ACCESS2_TRANSFER_WRITE,
    VK_LAYOUT_COLOR_ATTACHMENT,
    VK_LAYOUT_DEPTH_READ_ONLY,
    VK_LAYOUT_DEPTH_STENCIL_ATTACHMENT,
    VK_LAYOUT_GENERAL,
    VK_LAYOUT_PRESENT_SRC,
    VK_LAYOUT_SHADER_READ_ONLY,
    VK_LAYOUT_TRANSFER_DST,
    VK_LAYOUT_TRANSFER_SRC,
    VK_LAYOUT_UNDEFINED,
    VK_STAGE2_COLOR_ATTACHMENT_OUT,
    VK_STAGE2_COMPUTE_SHADER,
    VK_STAGE2_DRAW_INDIRECT,
    VK_STAGE2_EARLY_FRAG_TESTS,
    VK_STAGE2_FRAGMENT_SHADER,
    VK_STAGE2_INDEX_INPUT,
    VK_STAGE2_LATE_FRAG_TESTS,
    VK_STAGE2_NONE,
    VK_STAGE2_TRANSFER,
    VK_STAGE2_VERTEX_SHADER,
    RenderGraph,
    RgAccessDesc,
    RgBarrierDesc,
    RgPassDesc,
    RgResourceDesc,
    RgUsageState,
    rg_add_explicit_edge,
    rg_add_pass,
    rg_add_resource,
    rg_compile,
    rg_pass_use,
    rg_reset,
    rg_usage_to_vk,
    verify_render_graph_layouts,
)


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
