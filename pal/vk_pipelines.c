#if !defined(_WIN32) && !defined(__APPLE__) && !defined(__ANDROID__)

#if !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <string.h>

void malphas_vk_destroy_ui_atlas(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->ui_atlas_sampler) { r->destroy_sampler(r->device, r->ui_atlas_sampler, NULL); r->ui_atlas_sampler = 0; }
    if (r->ui_atlas_view)    { r->destroy_image_view(r->device, r->ui_atlas_view, NULL); r->ui_atlas_view = 0; }
    if (r->ui_atlas_image)   { r->destroy_image(r->device, r->ui_atlas_image, NULL); r->ui_atlas_image = 0; }
    if (r->ui_atlas_mem)     { r->free_mem(r->device, r->ui_atlas_mem, NULL); r->ui_atlas_mem = 0; }
    malphas_vk_destroy_bda_buffer(r, &r->buf_ui_atlas_staging);
    r->ui_atlas_w = 0u;
    r->ui_atlas_h = 0u;
    r->ui_atlas_initialized = 0u;
    r->ui_atlas_upload_pending = 0u;
}

int32_t malphas_vk_create_ui_atlas(MalphasVkRenderer* r, uint32_t w, uint32_t h) {
    if (!r || w == 0u || h == 0u || w > 4096u || h > 4096u) return -1;
    malphas_vk_destroy_ui_atlas(r);

    if (malphas_vk_create_image_2d(
            r, w, h, VK_FORMAT_R8G8B8A8_UNORM,
            VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->ui_atlas_image, &r->ui_atlas_mem, &r->ui_atlas_view) != 0) {
        return -1;
    }

    VkSamplerCreateInfo sci;
    memset(&sci, 0, sizeof(sci));
    sci.sType        = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
    sci.magFilter    = VK_FILTER_LINEAR;
    sci.minFilter    = VK_FILTER_LINEAR;
    sci.mipmapMode   = VK_SAMPLER_MIPMAP_MODE_LINEAR;
    sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    sci.maxLod       = 1.0f;
    sci.borderColor  = VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK;
    if (r->create_sampler(r->device, &sci, NULL, &r->ui_atlas_sampler) != VK_SUCCESS) {
        malphas_vk_destroy_ui_atlas(r);
        return -2;
    }

    const VkDeviceSize byte_sz = (VkDeviceSize)w * (VkDeviceSize)h * 4ULL;
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    if (malphas_vk_create_bda_buffer_ex(
            r, byte_sz, VK_BUFFER_USAGE_TRANSFER_SRC_BIT, host_vis, host_vis, 1u, &r->buf_ui_atlas_staging) != 0) {
        malphas_vk_destroy_ui_atlas(r);
        return -3;
    }

    VkDescriptorImageInfo dii;
    memset(&dii, 0, sizeof(dii));
    dii.sampler     = r->ui_atlas_sampler;
    dii.imageView   = r->ui_atlas_view;
    dii.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkWriteDescriptorSet wds;
    memset(&wds, 0, sizeof(wds));
    wds.sType           = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wds.dstSet          = r->desc_set;
    wds.dstBinding      = 1u;
    wds.descriptorCount = 1u;
    wds.descriptorType  = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    wds.pImageInfo      = &dii;
    r->update_desc_sets(r->device, 1u, &wds, 0u, NULL);

    r->ui_atlas_w              = w;
    r->ui_atlas_h              = h;
    r->ui_atlas_initialized    = 0u;
    r->ui_atlas_upload_pending = 1u;
    return 0;
}

static int32_t build_gfx_pipeline(
    MalphasVkRenderer* r, VkShaderModule vs, VkShaderModule fs,
    VkPipelineLayout layout, int32_t color_fmt, int32_t depth_fmt,
    uint32_t depth_enable, uint32_t alpha_blend, VkPipeline* out_pipe
) {
    VkPipelineShaderStageCreateInfo stages[2];
    memset(stages, 0, sizeof(stages));
    stages[0].sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage  = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = vs;
    stages[0].pName  = "main";
    stages[1].sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage  = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = fs;
    stages[1].pName  = "main";

    VkPipelineVertexInputStateCreateInfo vi;
    memset(&vi, 0, sizeof(vi));
    vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;

    VkPipelineInputAssemblyStateCreateInfo ia;
    memset(&ia, 0, sizeof(ia));
    ia.sType    = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;

    VkPipelineViewportStateCreateInfo vp;
    memset(&vp, 0, sizeof(vp));
    vp.sType         = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vp.viewportCount = 1u;
    vp.scissorCount  = 1u;

    VkPipelineRasterizationStateCreateInfo rs;
    memset(&rs, 0, sizeof(rs));
    rs.sType       = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    rs.polygonMode = VK_POLYGON_MODE_FILL;
    rs.cullMode    = VK_CULL_MODE_NONE;
    rs.frontFace   = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    rs.lineWidth   = 1.0f;

    VkPipelineMultisampleStateCreateInfo ms;
    memset(&ms, 0, sizeof(ms));
    ms.sType                = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;

    VkPipelineDepthStencilStateCreateInfo ds;
    memset(&ds, 0, sizeof(ds));
    ds.sType            = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    ds.depthTestEnable  = depth_enable ? VK_TRUE : VK_FALSE;
    ds.depthWriteEnable = depth_enable ? VK_TRUE : VK_FALSE;
    ds.depthCompareOp   = VK_COMPARE_OP_LESS;

    VkPipelineColorBlendAttachmentState cba;
    memset(&cba, 0, sizeof(cba));
    cba.colorWriteMask      = 0xFu;
    cba.blendEnable         = alpha_blend ? VK_TRUE : VK_FALSE;
    cba.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
    cba.dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    cba.colorBlendOp        = VK_BLEND_OP_ADD;
    cba.srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
    cba.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    cba.alphaBlendOp        = VK_BLEND_OP_ADD;

    VkPipelineColorBlendStateCreateInfo cb;
    memset(&cb, 0, sizeof(cb));
    cb.sType           = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    cb.attachmentCount = 1u;
    cb.pAttachments    = &cba;

    const uint32_t dyn_states[2] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dyn;
    memset(&dyn, 0, sizeof(dyn));
    dyn.sType             = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dyn.dynamicStateCount = 2u;
    dyn.pDynamicStates    = dyn_states;

    VkPipelineRenderingCreateInfo pr;
    memset(&pr, 0, sizeof(pr));
    pr.sType                   = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO;
    pr.colorAttachmentCount    = 1u;
    pr.pColorAttachmentFormats = &color_fmt;
    pr.depthAttachmentFormat   = depth_fmt;

    VkGraphicsPipelineCreateInfo gp;
    memset(&gp, 0, sizeof(gp));
    gp.sType               = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    gp.pNext               = &pr;
    gp.stageCount          = 2u;
    gp.pStages             = stages;
    gp.pVertexInputState   = &vi;
    gp.pInputAssemblyState = &ia;
    gp.pViewportState      = &vp;
    gp.pRasterizationState = &rs;
    gp.pMultisampleState   = &ms;
    gp.pDepthStencilState  = &ds;
    gp.pColorBlendState    = &cb;
    gp.pDynamicState       = &dyn;
    gp.layout              = layout;

    return r->create_gfx_pipes(r->device, 0, 1u, &gp, NULL, out_pipe) == VK_SUCCESS ? 0 : -1;
}

int32_t malphas_vk_create_pipelines(MalphasVkRenderer* r, const MalphasVkCaps* caps, const char* shader_dir) {
    VkPushConstantRange pcr128  = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u };
    VkPushConstantRange pcr128c = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u };
    VkPushConstantRange pcr64c  = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(ScatterPushConstantsGPU) };
    VkPushConstantRange pcr16   = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 16u };

    VkPipelineLayoutCreateInfo pl_vis;
    memset(&pl_vis, 0, sizeof(pl_vis));
    pl_vis.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_vis.pushConstantRangeCount = 1u;
    pl_vis.pPushConstantRanges    = &pcr128;

    VkPipelineLayoutCreateInfo pl_res = pl_vis;
    pl_res.setLayoutCount = 1u;
    pl_res.pSetLayouts    = &r->desc_layout;

    VkPipelineLayoutCreateInfo pl_ui;
    memset(&pl_ui, 0, sizeof(pl_ui));
    pl_ui.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_ui.setLayoutCount         = 1u;
    pl_ui.pSetLayouts            = &r->desc_layout;
    pl_ui.pushConstantRangeCount = 1u;
    pl_ui.pPushConstantRanges    = &pcr16;

    VkPipelineLayoutCreateInfo pl_sir;
    memset(&pl_sir, 0, sizeof(pl_sir));
    pl_sir.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_sir.pushConstantRangeCount = 1u;
    pl_sir.pPushConstantRanges    = &pcr128c;

    VkPipelineLayoutCreateInfo pl_scat = pl_sir;
    pl_scat.pPushConstantRanges = &pcr64c;

    if (r->create_pipe_layout(r->device, &pl_vis,  NULL, &r->vis_layout)     != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_res,  NULL, &r->resolve_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_ui,   NULL, &r->ui_layout)      != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_sir,  NULL, &r->sirius_layout)  != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_scat, NULL, &r->scatter_layout) != VK_SUCCESS) {
        return -17;
    }

    VkShaderModule vis_vs  = malphas_vk_load_spv_module(r, shader_dir, "visibility.vert.spv");
    VkShaderModule vis_fs  = malphas_vk_load_spv_module(r, shader_dir, "visibility.frag.spv");
    VkShaderModule res_vs  = malphas_vk_load_spv_module(r, shader_dir, "visibility_resolve.vert.spv");
    VkShaderModule res_fs  = malphas_vk_load_spv_module(r, shader_dir, "visibility_resolve.frag.spv");
    VkShaderModule ui_vs   = malphas_vk_load_spv_module(r, shader_dir, "ui_sdf.vert.spv");
    VkShaderModule ui_fs   = malphas_vk_load_spv_module(r, shader_dir, "ui_sdf.frag.spv");
    VkShaderModule sir_cs  = malphas_vk_load_spv_module(r, shader_dir, "sirius_guide.comp.spv");
    VkShaderModule inv_cs  = malphas_vk_load_spv_module(r, shader_dir, "sirius_invalidate.comp.spv");
    VkShaderModule scat_cs = malphas_vk_load_spv_module(r, shader_dir, "scene_scatter.comp.spv");
    int32_t pipe_ok = 0;

    if (!vis_vs || !vis_fs || !res_vs || !res_fs || !ui_vs || !ui_fs || !sir_cs || !inv_cs || !scat_cs) {
        pipe_ok = -18;
    } else {
        if (build_gfx_pipeline(r, vis_vs, vis_fs, r->vis_layout, VK_FORMAT_R32G32_UINT, VK_FORMAT_D32_SFLOAT, 1u, 0u, &r->vis_pipe) != 0) pipe_ok = -19;
        if (pipe_ok == 0 && build_gfx_pipeline(r, res_vs, res_fs, r->resolve_layout, r->swap_format, 0, 0u, 0u, &r->resolve_pipe) != 0) pipe_ok = -20;
        if (pipe_ok == 0 && build_gfx_pipeline(r, ui_vs, ui_fs, r->ui_layout, r->swap_format, 0, 0u, 1u, &r->ui_pipe) != 0) pipe_ok = -21;

        if (pipe_ok == 0) {
            const VkSpecializationMapEntry spec_entries[2] = {
                { 0u, 0u, sizeof(uint32_t) },
                { 1u, sizeof(uint32_t), sizeof(uint32_t) },
            };
            const uint32_t spec_on[2]  = { caps ? caps->hw_ray_query : 0u, 1u };
            const uint32_t spec_off[2] = { caps ? caps->hw_ray_query : 0u, 0u };
            VkSpecializationInfo si_on  = { 2u, 0u, spec_entries, sizeof(spec_on),  spec_on };
            VkSpecializationInfo si_off = { 2u, 0u, spec_entries, sizeof(spec_off), spec_off };

            VkComputePipelineCreateInfo cpci;
            memset(&cpci, 0, sizeof(cpci));
            cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
            cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
            cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
            cpci.stage.module = sir_cs;
            cpci.stage.pName  = "main";
            cpci.layout       = r->sirius_layout;

            cpci.stage.pSpecializationInfo = &si_on;
            if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->sirius_pipe_on) != VK_SUCCESS) pipe_ok = -22;
            cpci.stage.pSpecializationInfo = &si_off;
            if (pipe_ok == 0 && r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->sirius_pipe_off) != VK_SUCCESS) pipe_ok = -23;

            cpci.stage.module              = inv_cs;
            cpci.stage.pSpecializationInfo = &si_on;
            if (pipe_ok == 0 && r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->sirius_invalidate_pipe) != VK_SUCCESS) pipe_ok = -25;

            cpci.stage.module              = scat_cs;
            cpci.stage.pSpecializationInfo = NULL;
            cpci.layout                    = r->scatter_layout;
            if (pipe_ok == 0 && r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->scatter_pipe) != VK_SUCCESS) pipe_ok = -24;
        }
    }

    if (vis_vs)  r->destroy_shader_module(r->device, vis_vs,  NULL);
    if (vis_fs)  r->destroy_shader_module(r->device, vis_fs,  NULL);
    if (res_vs)  r->destroy_shader_module(r->device, res_vs,  NULL);
    if (res_fs)  r->destroy_shader_module(r->device, res_fs,  NULL);
    if (ui_vs)   r->destroy_shader_module(r->device, ui_vs,   NULL);
    if (ui_fs)   r->destroy_shader_module(r->device, ui_fs,   NULL);
    if (sir_cs)  r->destroy_shader_module(r->device, sir_cs,  NULL);
    if (inv_cs)  r->destroy_shader_module(r->device, inv_cs,  NULL);
    if (scat_cs) r->destroy_shader_module(r->device, scat_cs, NULL);
    return pipe_ok;
}

void malphas_vk_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->vis_pipe)               r->destroy_pipe(r->device, r->vis_pipe, NULL);
    if (r->resolve_pipe)           r->destroy_pipe(r->device, r->resolve_pipe, NULL);
    if (r->ui_pipe)                r->destroy_pipe(r->device, r->ui_pipe, NULL);
    if (r->sirius_pipe_on)         r->destroy_pipe(r->device, r->sirius_pipe_on, NULL);
    if (r->sirius_pipe_off)        r->destroy_pipe(r->device, r->sirius_pipe_off, NULL);
    if (r->sirius_invalidate_pipe) r->destroy_pipe(r->device, r->sirius_invalidate_pipe, NULL);
    if (r->scatter_pipe)           r->destroy_pipe(r->device, r->scatter_pipe, NULL);
    if (r->vis_layout)             r->destroy_pipe_layout(r->device, r->vis_layout, NULL);
    if (r->resolve_layout)         r->destroy_pipe_layout(r->device, r->resolve_layout, NULL);
    if (r->ui_layout)              r->destroy_pipe_layout(r->device, r->ui_layout, NULL);
    if (r->sirius_layout)          r->destroy_pipe_layout(r->device, r->sirius_layout, NULL);
    if (r->scatter_layout)         r->destroy_pipe_layout(r->device, r->scatter_layout, NULL);
}

#else

typedef int malphas_vk_pipelines_nonempty_tu;

#endif /* !_WIN32 && !__APPLE__ && !__ANDROID__ */
