#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <string.h>

static uint32_t needs_local_shadows(const GpuLightEnvHeader32* env) {
    /* Match scene_common.slang. The light flags occupy the bits of a float lane. */
    if (!(env->flags & 4u)) return 0u;
    const GpuLight64* lights = (const GpuLight64*)(env + 1);
    for (uint32_t i = 0u; i < env->light_count && i < MAX_GPU_LIGHTS; ++i) {
        uint32_t flags;
        memcpy(&flags, &lights[i].outer_kind_flags[2], sizeof(flags));
        if ((flags & 3u) == 3u) return 1u;
    }
    return 0u;
}

static void add_post_and_resolve_passes(
    MalphasVkRenderer*    r,
    MalphasRgPlan*        rg,
    uint32_t              r_vis,
    uint32_t              r_depth,
    uint32_t              r_hiz,
    uint32_t              r_sirius,
    uint32_t              r_motion,
    uint32_t              r_hdr,
    uint32_t              r_swap,
    uint32_t              r_particles,
    uint32_t              r_grid,
    MalphasVkFramePasses* out
) {
    out->p_resolve = malphas_rg_add_pass(
        rg, out->post_ready ? "ResolveOpaque" : "ResolveAndUI", MALPHAS_RG_PASS_GRAPHICS, 1u
    );
    malphas_rg_pass_use(rg, out->p_resolve, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
    malphas_rg_pass_use(rg, out->p_resolve, r_hiz, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
    malphas_rg_pass_use(rg, out->p_resolve, r_sirius, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
    if (r_grid != UINT32_MAX) malphas_rg_pass_use(rg, out->p_resolve, r_grid, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
    malphas_rg_pass_use(rg, out->p_resolve, out->post_ready ? r_hdr : r_swap, MALPHAS_RG_USAGE_COLOR_WRITE);
    if (r_particles != UINT32_MAX) {
        malphas_rg_pass_use(rg, out->p_resolve, r_particles, MALPHAS_RG_USAGE_INDIRECT_READ);
        malphas_rg_pass_use(rg, out->p_resolve, r_particles, MALPHAS_RG_USAGE_VERTEX_READ);
    }

    if (out->post_ready) {
        if (out->taa_ready) {
            out->p_taa = malphas_rg_add_pass(rg, "TemporalAA", MALPHAS_RG_PASS_GRAPHICS, 1u);
            malphas_rg_pass_use(rg, out->p_taa, r_hdr, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            malphas_rg_pass_use(rg, out->p_taa, r_motion, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            malphas_rg_pass_use(rg, out->p_taa, r_depth, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            malphas_rg_pass_use(rg, out->p_taa, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            out->p_bloom = malphas_rg_add_pass(rg, "Bloom", MALPHAS_RG_PASS_GRAPHICS, 1u);
            malphas_rg_pass_use(rg, out->p_bloom, r_hdr, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            if (!r->exposure.fixed) {
                out->p_exp = malphas_rg_add_pass(rg, "AutoExposure", MALPHAS_RG_PASS_COMPUTE, 1u);
                malphas_rg_pass_use(rg, out->p_exp, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
            }
        }
        out->p_tonemap = malphas_rg_add_pass(rg, "TonemapAndUI", MALPHAS_RG_PASS_GRAPHICS, 1u);
        malphas_rg_pass_use(rg, out->p_tonemap, r_hdr, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, out->p_tonemap, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, out->p_tonemap, r_sirius, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, out->p_tonemap, r_swap, MALPHAS_RG_USAGE_COLOR_WRITE);
    }
}

void malphas_vk_build_frame_graph(
    MalphasVkRenderer*    r,
    uint32_t              img_idx,
    uint32_t              has_capture,
    MalphasVkFramePasses* out
) {
    memset(out, 0xFF, sizeof(*out));
    out->post_ready = malphas_vk_post_is_ready(r);
    out->spec_ready = (out->post_ready && malphas_vk_spec_is_ready(r)) ? 1u : 0u;
    out->taa_ready  = (out->post_ready && malphas_vk_taa_is_ready(r)) ? 1u : 0u;

    MalphasRgPlan* rg = &r->rg_plan;
    malphas_rg_reset(rg);
    const uint32_t r_scene  = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_ind_p1 = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_ind_p2 = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_sirius = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_vis    = malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 0ULL, 65536ULL,
                                                      r->vis_image, VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_depth  = malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_DEPTH, 1u, 0ULL, 65536ULL,
                                                      r->depth_image, VK_IMAGE_ASPECT_DEPTH_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_hiz    = malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_HIZ, 1u, 0ULL, 65536ULL,
                                                      r->hiz_image, VK_IMAGE_ASPECT_COLOR_BIT, r->hiz_mips,
                                                      r->hiz_valid ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_swap   = malphas_rg_add_resource(rg, MALPHAS_RG_RES_SWAPCHAIN, 1u, 0ULL, 65536ULL,
                                                      r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_motion = out->post_ready ? malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 0ULL, 65536ULL,
                                                      malphas_vk_post_motion_image(r), VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED) : UINT32_MAX;
    const uint32_t r_hdr    = out->post_ready ? malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 0ULL, 65536ULL,
                                                      malphas_vk_post_hdr_image(r), VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED) : UINT32_MAX;

    out->p_scatter = malphas_rg_add_pass(rg, "SceneScatter", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, out->p_scatter, r_scene, MALPHAS_RG_USAGE_COMPUTE_WRITE);
    if (r->swarm_count > 0u) {
        out->p_swarm = malphas_rg_add_pass(rg, "GpuSwarmStep", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, out->p_swarm, r_scene, MALPHAS_RG_USAGE_COMPUTE_RW);
    }
    /* Without the post chain no ray reads the grid. */
    uint32_t r_grid = UINT32_MAX;
    if (out->post_ready && malphas_vk_swarm_grid_stale(r)) {
        r_grid = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
        out->p_voxel_grid = malphas_rg_add_pass(rg, "VoxelGrid", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, out->p_voxel_grid, r_scene, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, out->p_voxel_grid, r_grid, MALPHAS_RG_USAGE_COMPUTE_WRITE);
    }
    if (r->rt_enabled && r->rt_tlas) {
        out->p_tlas = malphas_rg_add_pass(rg, "TlasBuild", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, out->p_tlas, r_scene, MALPHAS_RG_USAGE_COMPUTE_READ);
    }

    out->p_cull1 = malphas_rg_add_pass(rg, "HiZCullP1", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, out->p_cull1, r_scene, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, out->p_cull1, r_ind_p1, MALPHAS_RG_USAGE_COMPUTE_WRITE);
    if (r->hiz_valid) malphas_rg_pass_use(rg, out->p_cull1, r_hiz, MALPHAS_RG_USAGE_COMPUTE_READ);

    out->p_vis1 = malphas_rg_add_pass(rg, "VisRasterP1", MALPHAS_RG_PASS_GRAPHICS, 1u);
    malphas_rg_pass_use(rg, out->p_vis1, r_ind_p1, MALPHAS_RG_USAGE_INDIRECT_READ);
    malphas_rg_pass_use(rg, out->p_vis1, r_scene, MALPHAS_RG_USAGE_VERTEX_READ);
    malphas_rg_pass_use(rg, out->p_vis1, r_vis, MALPHAS_RG_USAGE_COLOR_WRITE);
    malphas_rg_pass_use(rg, out->p_vis1, r_depth, MALPHAS_RG_USAGE_DEPTH_WRITE);

    out->p_hiz1 = malphas_rg_add_pass(rg, "HiZBuildP1", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, out->p_hiz1, r_depth, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, out->p_hiz1, r_hiz, MALPHAS_RG_USAGE_COMPUTE_WRITE);

    out->p_cull2 = malphas_rg_add_pass(rg, "HiZCullP2", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, out->p_cull2, r_hiz, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, out->p_cull2, r_ind_p2, MALPHAS_RG_USAGE_COMPUTE_WRITE);

    out->p_vis2 = malphas_rg_add_pass(rg, "VisRasterP2", MALPHAS_RG_PASS_GRAPHICS, 1u);
    malphas_rg_pass_use(rg, out->p_vis2, r_ind_p2, MALPHAS_RG_USAGE_INDIRECT_READ);
    malphas_rg_pass_use(rg, out->p_vis2, r_vis, MALPHAS_RG_USAGE_COLOR_WRITE);
    malphas_rg_pass_use(rg, out->p_vis2, r_depth, MALPHAS_RG_USAGE_DEPTH_WRITE);

    out->p_hiz2 = malphas_rg_add_pass(rg, "HiZBuildP2", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, out->p_hiz2, r_depth, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, out->p_hiz2, r_hiz, MALPHAS_RG_USAGE_COMPUTE_WRITE);

    if (out->post_ready) {
        out->p_motion = malphas_rg_add_pass(rg, "MotionVecs", MALPHAS_RG_PASS_GRAPHICS, 1u);
        malphas_rg_pass_use(rg, out->p_motion, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, out->p_motion, r_motion, MALPHAS_RG_USAGE_COLOR_WRITE);
        out->p_halfgb = malphas_rg_add_pass(rg, "HalfGBuf", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, out->p_halfgb, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, out->p_halfgb, r_sirius, MALPHAS_RG_USAGE_COMPUTE_WRITE);
    }

    out->p_sir_inv = malphas_rg_add_pass(rg, "SiriusInvalidate", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, out->p_sir_inv, r_scene, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, out->p_sir_inv, r_sirius, MALPHAS_RG_USAGE_COMPUTE_RW);

    out->p_sir_upd = malphas_rg_add_pass(rg, "SiriusUpdate", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, out->p_sir_upd, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
    if (out->post_ready) malphas_rg_pass_use(rg, out->p_sir_upd, r_motion, MALPHAS_RG_USAGE_COMPUTE_READ);
    if (out->spec_ready) malphas_rg_pass_use(rg, out->p_sir_upd, r_hiz, MALPHAS_RG_USAGE_COMPUTE_READ);
    if (r_grid != UINT32_MAX) malphas_rg_pass_use(rg, out->p_sir_upd, r_grid, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, out->p_sir_upd, r_sirius, MALPHAS_RG_USAGE_COMPUTE_RW);

    uint32_t r_particles = UINT32_MAX;
    if (out->post_ready && malphas_vk_particles_active(r)) {
        /* The SDF clipmap needs no edge: the barrier after its update already covers every later compute pass. */
        r_particles = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
        out->p_particles = malphas_rg_add_pass(rg, "ParticleStep", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, out->p_particles, r_particles, MALPHAS_RG_USAGE_COMPUTE_RW);
    }

    add_post_and_resolve_passes(r, rg, r_vis, r_depth, r_hiz, r_sirius, r_motion, r_hdr, r_swap, r_particles, r_grid, out);

    out->p_present = malphas_rg_add_pass(rg, "Present", MALPHAS_RG_PASS_TRANSFER, 1u);
    malphas_rg_pass_use(
        rg, out->p_present, r_swap,
        (has_capture || r->headless) ? MALPHAS_RG_USAGE_TRANSFER_SRC : MALPHAS_RG_USAGE_PRESENT
    );
    malphas_rg_compile(rg);
}

static void record_vis_raster_pass(
    MalphasVkRenderer*              r,
    VkCommandBuffer                 cb,
    uint32_t                        fi,
    uint32_t                        pass_id,
    VkBuffer                        indirect_buf,
    VkDeviceSize                    count_offset,
    uint32_t                        load_op,
    uint32_t                        inst_cap,
    const FramePushConstants128GPU* pc,
    const VkViewport*               vp_3d,
    const VkRect2D*                 sc_3d
) {
    const MalphasRgPlan* rg = &r->rg_plan;
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, pass_id);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[pass_id].ts_begin, 0u);

    VkRenderingAttachmentInfo vis_att;
    memset(&vis_att, 0, sizeof(vis_att));
    vis_att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    vis_att.imageView   = r->vis_view;
    vis_att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    vis_att.loadOp      = (int32_t)load_op;
    vis_att.storeOp     = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingAttachmentInfo dep_att;
    memset(&dep_att, 0, sizeof(dep_att));
    dep_att.sType                         = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    dep_att.imageView                     = r->depth_view;
    dep_att.imageLayout                   = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
    dep_att.loadOp                        = (int32_t)load_op;
    dep_att.storeOp                       = VK_ATTACHMENT_STORE_OP_STORE;
    dep_att.clearValue.depthStencil.depth = 1.0f;

    VkRenderingInfo ri;
    memset(&ri, 0, sizeof(ri));
    ri.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri.renderArea.extent.width  = r->width;
    ri.renderArea.extent.height = r->height;
    ri.layerCount               = 1u;
    ri.colorAttachmentCount     = 1u;
    ri.pColorAttachments        = &vis_att;
    ri.pDepthAttachment         = &dep_att;

    r->cmd_begin_rendering(cb, &ri);
    r->cmd_set_viewport(cb, 0u, 1u, vp_3d);
    r->cmd_set_scissor(cb, 0u, 1u, sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->vis_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->vis_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_bind_index_buf(cb, r->buf_indices.buf, 0ULL, VK_INDEX_TYPE_UINT32);
    r->cmd_push_constants(cb, r->vis_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, pc);
    const uint32_t max_draws = malphas_vk_effective_max_draws(r, inst_cap);
    r->cmd_draw_indexed_indirect_count(
        cb, indirect_buf, 0ULL, r->buf_draw_counts[fi].buf, count_offset,
        max_draws, (uint32_t)sizeof(VkDrawIndexedIndirectCommand)
    );
    r->cmd_end_rendering(cb);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[pass_id].ts_end, 1u);
}

void malphas_vk_record_geometry_passes(
    MalphasVkRenderer*              r,
    VkCommandBuffer                 cb,
    uint32_t                        fi,
    const MalphasFrameState*        frame,
    const FramePushConstants128GPU* pc,
    const MalphasVkFramePasses*     fp,
    uint32_t                        dirty_count,
    uint32_t                        draw_instances,
    uint32_t                        ray_slots,
    uint32_t                        inst_cap,
    uint32_t                        vp_x,
    uint32_t                        vp_y,
    uint32_t                        vp_w,
    uint32_t                        vp_h
) {
    const MalphasRgPlan* rg = &r->rg_plan;

    malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_scatter);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_scatter].ts_begin, 0u);
    if (dirty_count > 0u) {
        ScatterPushConstantsGPU spc;
        memset(&spc, 0, sizeof(spc));
        spc.bda_upload_ring    = r->buf_upload_ring[fi].bda;
        spc.bda_inst_xform     = r->buf_inst_xform.bda;
        spc.bda_inst_meta      = r->buf_inst_meta.bda;
        spc.bda_dirty_aabbs    = r->buf_dirty_aabbs.bda;
        spc.bda_mesh_assets    = r->buf_mesh_assets.bda;
        spc.packet_count       = dirty_count;
        spc.max_instances      = inst_cap;
        spc.max_mesh_assets    = MAX_MESH_ASSETS;
        spc.max_dirty_aabbs    = DIRTY_AABB_CAPACITY;
        spc.bda_sirius_globals = pc->bda_sirius_globals;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->scatter_pipe);
        r->cmd_push_constants(cb, r->scatter_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(spc), &spc);
        r->cmd_dispatch(cb, (dirty_count + 63u) / 64u, 1u, 1u);
    }
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_scatter].ts_end, 1u);

    if (fp->p_swarm != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_swarm);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_swarm].ts_begin, 0u);
        malphas_vk_swarm_record_pass(
            r, cb, fi, (uint32_t)frame->frame_index,
            frame->dt_seconds > 0.0f ? frame->dt_seconds : 0.016f,
            (float)frame->frame_index * 0.016f
        );
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_swarm].ts_end, 1u);
    }
    if (fp->p_voxel_grid != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_voxel_grid);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_voxel_grid].ts_begin, 0u);
        malphas_vk_swarm_record_grid(r, cb);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_voxel_grid].ts_end, 1u);
    }
    if (malphas_vk_skin_active_count(r) > 0u) malphas_vk_skin_record(r, cb, fi, (float)frame->frame_index * 0.016f);
    r->rt_tlas_instances = 0u;
    if (fp->p_tlas != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_tlas);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_tlas].ts_begin, 0u);
        malphas_vk_rt_record_tlas_build(r, cb, ray_slots);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_tlas].ts_end, 1u);
    }

    VkViewport vp_3d = { (float)vp_x, (float)vp_y, (float)vp_w, (float)vp_h, 0.0f, 1.0f };
    VkRect2D   sc_3d = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };

    malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_cull1);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_cull1].ts_begin, 0u);
    malphas_vk_hiz_record_cull(r, cb, fi, draw_instances, 0u, vp_x, vp_y, vp_w, vp_h);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_cull1].ts_end, 1u);

    record_vis_raster_pass(
        r, cb, fi, fp->p_vis1, r->buf_indirect_p1.buf, 0ULL, VK_ATTACHMENT_LOAD_OP_CLEAR,
        inst_cap, pc, &vp_3d, &sc_3d
    );

    malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_hiz1);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_hiz1].ts_begin, 0u);
    malphas_vk_hiz_record_build(r, cb);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_hiz1].ts_end, 1u);

    malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_cull2);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_cull2].ts_begin, 0u);
    malphas_vk_hiz_record_cull(r, cb, fi, draw_instances, 1u, vp_x, vp_y, vp_w, vp_h);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_cull2].ts_end, 1u);

    record_vis_raster_pass(
        r, cb, fi, fp->p_vis2, r->buf_indirect_p2.buf, 4ULL, VK_ATTACHMENT_LOAD_OP_LOAD,
        inst_cap, pc, &vp_3d, &sc_3d
    );

    malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_hiz2);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_hiz2].ts_begin, 0u);
    malphas_vk_hiz_record_build(r, cb);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_hiz2].ts_end, 1u);

    if (fp->p_motion != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_motion);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_motion].ts_begin, 0u);
        malphas_vk_post_record_motion(r, cb, pc, vp_x, vp_y, vp_w, vp_h);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_motion].ts_end, 1u);
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_halfgb);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_halfgb].ts_begin, 0u);
        malphas_vk_post_record_half_gbuf(r, cb, pc);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_halfgb].ts_end, 1u);
    }
}

static void record_post_passes(
    MalphasVkRenderer*              r,
    VkCommandBuffer                 cb,
    uint32_t                        fi,
    uint32_t                        img_idx,
    const MalphasFrameState*        frame,
    const FramePushConstants128GPU* pc,
    const MalphasVkFramePasses*     fp,
    uint32_t                        vp_x,
    uint32_t                        vp_y,
    uint32_t                        vp_w,
    uint32_t                        vp_h
) {
    const MalphasRgPlan* rg = &r->rg_plan;
    malphas_vk_spec_record_forward_alpha(r, cb, pc, vp_x, vp_y, vp_w, vp_h);
    if (fp->p_particles != UINT32_MAX) malphas_vk_particles_record_draw(r, cb, fi, vp_x, vp_y, vp_w, vp_h);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_resolve].ts_end, 1u);
    if (fp->taa_ready) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_taa);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_taa].ts_begin, 0u);
        malphas_vk_taa_record_taa(r, cb, pc, frame, vp_x, vp_y, vp_w, vp_h);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_taa].ts_end, 1u);
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_bloom);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_bloom].ts_begin, 0u);
        malphas_vk_taa_record_bloom(r, cb, pc, frame, vp_x, vp_y, vp_w, vp_h);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_bloom].ts_end, 1u);
    }
    if (fp->p_exp != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_exp);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_exp].ts_begin, 0u);
        malphas_vk_taa_record_exposure(r, cb, pc, frame, vp_x, vp_y, vp_w, vp_h);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_exp].ts_end, 1u);
    }
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_tonemap);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_tonemap].ts_begin, 0u);
    malphas_vk_post_record_tonemap(r, cb, img_idx, pc, vp_x, vp_y, vp_w, vp_h);
}

static void record_present_capture(
    MalphasVkRenderer*          r,
    VkCommandBuffer             cb,
    uint32_t                    img_idx,
    const MalphasVkFramePasses* fp,
    VkBuffer                    capture_buf,
    uint32_t                    capture_region
) {
    malphas_vk_rg_emit_pass_barriers(r, cb, &r->rg_plan, fp->p_present);
    if (!capture_buf && !capture_region) return;
    if (capture_region) malphas_vk_capture_record(r, cb, r->swap_images[img_idx]);
    if (capture_buf) {
        VkBufferImageCopy bic;
        memset(&bic, 0, sizeof(bic));
        bic.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        bic.imageSubresource.layerCount = 1u;
        bic.imageExtent.width           = r->width;
        bic.imageExtent.height          = r->height;
        bic.imageExtent.depth           = 1u;
        r->cmd_copy_img_to_buf(cb, r->swap_images[img_idx], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, capture_buf, 1u, &bic);
    }
    if (!r->headless) {
        VkImageMemoryBarrier2 bc;
        malphas_vk_fill_image_barrier2(
            &bc, r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_NONE, /* The present semaphore signals after this stage. */
            VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR
        );
        VkDependencyInfo depc = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &bc };
        r->cmd_barrier2(cb, &depc);
    }
}

void malphas_vk_record_shading_and_ui_passes(
    MalphasVkRenderer*              r,
    VkCommandBuffer                 cb,
    uint32_t                        fi,
    uint32_t                        img_idx,
    const MalphasFrameState*        frame,
    const GpuLightEnvHeader32*      env,
    const FramePushConstants128GPU* pc,
    const MalphasVkFramePasses*     fp,
    uint32_t                        dirty_count,
    uint32_t                        ray_slots,
    uint32_t                        vp_x,
    uint32_t                        vp_y,
    uint32_t                        vp_w,
    uint32_t                        vp_h,
    VkBuffer                        capture_buf,
    uint32_t                        capture_region
) {
    const MalphasRgPlan* rg = &r->rg_plan;

    malphas_vk_sirius_record_passes(r, cb, fi, pc, frame, dirty_count, ray_slots, fp);

    if (fp->p_particles != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_particles);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_particles].ts_begin, 0u);
        malphas_vk_particles_record_step(r, cb, fi, frame->dt_seconds);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_particles].ts_end, 1u);
    }

    malphas_vk_rg_emit_pass_barriers(r, cb, rg, fp->p_resolve);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->p_resolve].ts_begin, 0u);

    VkRenderingAttachmentInfo res_att;
    memset(&res_att, 0, sizeof(res_att));
    res_att.sType                       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    res_att.imageView                   = fp->post_ready ? malphas_vk_post_hdr_view(r) : r->swap_views[img_idx];
    res_att.imageLayout                 = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    res_att.loadOp                      = VK_ATTACHMENT_LOAD_OP_CLEAR;
    res_att.storeOp                     = VK_ATTACHMENT_STORE_OP_STORE;
    res_att.clearValue.color.float32[0] = r->outdoor_sky ? 0.56f : 0.043f;
    res_att.clearValue.color.float32[1] = r->outdoor_sky ? 0.74f : 0.047f;
    res_att.clearValue.color.float32[2] = r->outdoor_sky ? 0.93f : 0.063f;
    res_att.clearValue.color.float32[3] = 1.00f;

    VkRenderingInfo ri2;
    memset(&ri2, 0, sizeof(ri2));
    ri2.sType = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri2.renderArea.extent.width = r->width; ri2.renderArea.extent.height = r->height;
    ri2.layerCount = 1u; ri2.colorAttachmentCount = 1u; ri2.pColorAttachments = &res_att;

    VkViewport vp_full = { 0.0f, 0.0f, (float)r->width, (float)r->height, 0.0f, 1.0f };
    VkRect2D   sc_3d   = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };
    VkRect2D   sc_full = { { 0, 0 }, { r->width, r->height } };

    r->cmd_begin_rendering(cb, &ri2);
    r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    const uint32_t shadows = needs_local_shadows(env);
    r->local_shadow_rt = r->resolve_rt_pipe && ray_slots && r->rt_tlas_instances == ray_slots && shadows;
    VkPipeline resolve = r->local_shadow_rt ? r->resolve_rt_pipe : r->resolve_pipe;
    if (shadows && r->swarm_count > 0u && r->swarm_mode == MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) {
        resolve = r->resolve_voxel_pipe[r->local_shadow_rt];
    }
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, resolve);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->resolve_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->resolve_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, pc);
    r->cmd_draw(cb, 3u, 1u, 0u, 0u);
    r->cmd_end_rendering(cb);

    if (fp->post_ready) {
        record_post_passes(r, cb, fi, img_idx, frame, pc, fp, vp_x, vp_y, vp_w, vp_h);
        res_att.imageView = r->swap_views[img_idx];
    }

    uint32_t ui_cnt = frame->ui_primitive_count;
    if (ui_cnt > UI_BUFFER_CAPACITY) ui_cnt = UI_BUFFER_CAPACITY;
    if (ui_cnt > 0u) {
        uint32_t bd_slot = malphas_vk_ui_backdrop_record(r, cb, (uint64_t)r->swap_images[img_idx]);
        res_att.loadOp = VK_ATTACHMENT_LOAD_OP_LOAD;
        if (bd_slot == UINT32_MAX) { /* No backdrop transitions: order the load after the scene color writes. */
            VkMemoryBarrier2 mb_ui = {
                VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
                VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
                VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT
            };
            VkDependencyInfo dep_ui = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_ui, 0u, NULL, 0u, NULL };
            r->cmd_barrier2(cb, &dep_ui);
        }
        r->cmd_begin_rendering(cb, &ri2);
        UIPushGPU uip = {
            r->buf_ui[fi].bda + UI_FRAME_HEADER_BYTES, 1.0f / (float)r->width, 1.0f / (float)r->height,
            frame->mouse_x, frame->mouse_y, frame->dpi_scale > 0.1f ? frame->dpi_scale : 1.0f, bd_slot
        };
        r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
        r->cmd_set_scissor(cb, 0u, 1u, &sc_full);
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->ui_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->ui_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, r->ui_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 32u, &uip);
        r->cmd_draw(cb, 6u, ui_cnt, 0u, 0u);
        r->cmd_end_rendering(cb);
    }
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[fp->post_ready ? fp->p_tonemap : fp->p_resolve].ts_end, 1u);

    record_present_capture(r, cb, img_idx, fp, capture_buf, capture_region);
}
