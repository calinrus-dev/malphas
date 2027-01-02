#if defined(__linux__) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#endif
#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include "pal_jobs.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int32_t malphas_vk_bindless_init(MalphasVkRenderer* r) {
    if (!r || !r->device) return -1;
    memset(r->bindless_tex_bitmap, 0, sizeof(r->bindless_tex_bitmap));
    r->bindless_img_bitmap = 0ULL;
    r->depth_bindless_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    r->hiz_tex_slot        = MALPHAS_BINDLESS_INVALID_SLOT;
    for (uint32_t m = 0u; m < MALPHAS_HIZ_MAX_MIPS; ++m) {
        r->hiz_mip_slots[m] = MALPHAS_BINDLESS_INVALID_SLOT;
    }

    static const uint32_t filters[4] = { VK_FILTER_LINEAR, VK_FILTER_LINEAR, VK_FILTER_NEAREST, VK_FILTER_NEAREST };
    static const uint32_t mips[4]    = { VK_SAMPLER_MIPMAP_MODE_LINEAR, VK_SAMPLER_MIPMAP_MODE_LINEAR,
                                         VK_SAMPLER_MIPMAP_MODE_NEAREST, VK_SAMPLER_MIPMAP_MODE_NEAREST };
    static const uint32_t addrs[4]   = { VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, VK_SAMPLER_ADDRESS_MODE_REPEAT,
                                         VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, VK_SAMPLER_ADDRESS_MODE_REPEAT };

    VkDescriptorImageInfo infos[4];
    memset(infos, 0, sizeof(infos));
    for (uint32_t i = 0u; i < 4u; ++i) {
        VkSamplerCreateInfo sci;
        memset(&sci, 0, sizeof(sci));
        sci.sType        = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
        sci.magFilter    = filters[i];
        sci.minFilter    = filters[i];
        sci.mipmapMode   = mips[i];
        sci.addressModeU = addrs[i];
        sci.addressModeV = addrs[i];
        sci.addressModeW = addrs[i];
        sci.maxLod       = 16.0f;
        sci.borderColor  = VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK;
        if (r->create_sampler(r->device, &sci, NULL, &r->bindless_samplers[i]) != VK_SUCCESS) {
            malphas_vk_bindless_destroy(r);
            return -2;
        }
        infos[i].sampler = r->bindless_samplers[i];
    }

    VkWriteDescriptorSet wds;
    memset(&wds, 0, sizeof(wds));
    wds.sType           = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wds.dstSet          = r->desc_set;
    wds.dstBinding      = 3u;
    wds.dstArrayElement = 0u;
    wds.descriptorCount = 4u;
    wds.descriptorType  = VK_DESCRIPTOR_TYPE_SAMPLER;
    wds.pImageInfo      = infos;
    r->update_desc_sets(r->device, 1u, &wds, 0u, NULL);
    return 0;
}

void malphas_vk_bindless_destroy(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    for (uint32_t i = 0u; i < 4u; ++i) {
        if (r->bindless_samplers[i]) {
            r->destroy_sampler(r->device, r->bindless_samplers[i], NULL);
            r->bindless_samplers[i] = 0;
        }
    }
}

void malphas_vk_bindless_update_texture(MalphasVkRenderer* r, uint32_t slot, VkImageView view, uint32_t layout) {
    if (!r || !r->desc_set || slot >= MALPHAS_BINDLESS_MAX_TEXTURES || !view) return;
    VkDescriptorImageInfo dii;
    memset(&dii, 0, sizeof(dii));
    dii.imageView   = view;
    dii.imageLayout = layout;

    VkWriteDescriptorSet wds;
    memset(&wds, 0, sizeof(wds));
    wds.sType           = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wds.dstSet          = r->desc_set;
    wds.dstBinding      = 2u;
    wds.dstArrayElement = slot;
    wds.descriptorCount = 1u;
    wds.descriptorType  = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
    wds.pImageInfo      = &dii;
    r->update_desc_sets(r->device, 1u, &wds, 0u, NULL);
}

uint32_t malphas_vk_bindless_register_texture(MalphasVkRenderer* r, VkImageView view, uint32_t layout) {
    if (!r || !view) return MALPHAS_BINDLESS_INVALID_SLOT;
    for (uint32_t w = 0u; w < (MALPHAS_BINDLESS_MAX_TEXTURES / 32u); ++w) {
        uint32_t free_bits = ~r->bindless_tex_bitmap[w];
        if (free_bits == 0u) continue;
        uint32_t bit = 0u;
        while (((free_bits >> bit) & 1u) == 0u) ++bit;
        r->bindless_tex_bitmap[w] |= (1u << bit);
        uint32_t slot = w * 32u + bit;
        malphas_vk_bindless_update_texture(r, slot, view, layout);
        return slot;
    }
    return MALPHAS_BINDLESS_INVALID_SLOT;
}

void malphas_vk_bindless_free_texture(MalphasVkRenderer* r, uint32_t slot) {
    if (!r || slot >= MALPHAS_BINDLESS_MAX_TEXTURES) return;
    r->bindless_tex_bitmap[slot >> 5u] &= ~(1u << (slot & 31u));
}

uint32_t malphas_vk_bindless_register_storage_image(MalphasVkRenderer* r, VkImageView view) {
    if (!r || !view) return MALPHAS_BINDLESS_INVALID_SLOT;
    uint64_t free_bits = ~r->bindless_img_bitmap;
    if (free_bits == 0ULL) return MALPHAS_BINDLESS_INVALID_SLOT;
    uint32_t slot = 0u;
    while (((free_bits >> slot) & 1ULL) == 0ULL) ++slot;
    r->bindless_img_bitmap |= (1ULL << slot);

    VkDescriptorImageInfo dii;
    memset(&dii, 0, sizeof(dii));
    dii.imageView   = view;
    dii.imageLayout = VK_IMAGE_LAYOUT_GENERAL;

    VkWriteDescriptorSet wds;
    memset(&wds, 0, sizeof(wds));
    wds.sType           = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wds.dstSet          = r->desc_set;
    wds.dstBinding      = 4u;
    wds.dstArrayElement = slot;
    wds.descriptorCount = 1u;
    wds.descriptorType  = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
    wds.pImageInfo      = &dii;
    r->update_desc_sets(r->device, 1u, &wds, 0u, NULL);
    return slot;
}

void malphas_vk_bindless_free_storage_image(MalphasVkRenderer* r, uint32_t slot) {
    if (!r || slot >= MALPHAS_BINDLESS_MAX_STORAGE_IMAGES) return;
    r->bindless_img_bitmap &= ~(1ULL << slot);
}

int32_t malphas_vk_create_descriptors(MalphasVkRenderer* r) {
    const VkFlags all_stages = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT | VK_SHADER_STAGE_COMPUTE_BIT;
    const VkFlags uab_flags  = VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT |
                               VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT |
                               VK_DESCRIPTOR_BINDING_UPDATE_UNUSED_WHILE_PENDING_BIT;

    VkDescriptorSetLayoutBinding binds[6];
    memset(binds, 0, sizeof(binds));
    binds[0].binding         = 0u;
    binds[0].descriptorType  = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
    binds[0].descriptorCount = 1u;
    binds[0].stageFlags      = VK_SHADER_STAGE_FRAGMENT_BIT | VK_SHADER_STAGE_COMPUTE_BIT;
    binds[1].binding         = 1u;
    binds[1].descriptorType  = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    binds[1].descriptorCount = 1u;
    binds[1].stageFlags      = VK_SHADER_STAGE_FRAGMENT_BIT;
    binds[2].binding         = 2u;
    binds[2].descriptorType  = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
    binds[2].descriptorCount = MALPHAS_BINDLESS_MAX_TEXTURES;
    binds[2].stageFlags      = all_stages;
    binds[3].binding         = 3u;
    binds[3].descriptorType  = VK_DESCRIPTOR_TYPE_SAMPLER;
    binds[3].descriptorCount = MALPHAS_BINDLESS_MAX_SAMPLERS;
    binds[3].stageFlags      = all_stages;
    binds[4].binding         = 4u;
    binds[4].descriptorType  = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
    binds[4].descriptorCount = MALPHAS_BINDLESS_MAX_STORAGE_IMAGES;
    binds[4].stageFlags      = all_stages;
    binds[5].binding         = 5u;
    binds[5].descriptorType  = VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
    binds[5].descriptorCount = 1u;
    binds[5].stageFlags      = VK_SHADER_STAGE_FRAGMENT_BIT | VK_SHADER_STAGE_COMPUTE_BIT;

    const uint32_t bind_cnt = r->rt_enabled ? 6u : 5u;
    const VkFlags bind_flags[6] = { 0u, 0u, uab_flags, VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT, uab_flags, uab_flags };
    VkDescriptorSetLayoutBindingFlagsCreateInfo bfci = {
        VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO, NULL, bind_cnt, bind_flags
    };

    VkDescriptorSetLayoutCreateInfo dslci;
    memset(&dslci, 0, sizeof(dslci));
    dslci.sType        = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
    dslci.pNext        = &bfci;
    dslci.flags        = VK_DESCRIPTOR_SET_LAYOUT_CREATE_UPDATE_AFTER_BIND_POOL_BIT;
    dslci.bindingCount = bind_cnt;
    dslci.pBindings    = binds;

    VkDescriptorPoolSize dps[5] = {
        { VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1u + MALPHAS_BINDLESS_MAX_TEXTURES },
        { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1u },
        { VK_DESCRIPTOR_TYPE_SAMPLER, MALPHAS_BINDLESS_MAX_SAMPLERS },
        { VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, MALPHAS_BINDLESS_MAX_STORAGE_IMAGES },
        { VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR, 1u },
    };
    VkDescriptorPoolCreateInfo dpci;
    memset(&dpci, 0, sizeof(dpci));
    dpci.sType         = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
    dpci.flags         = VK_DESCRIPTOR_POOL_CREATE_UPDATE_AFTER_BIND_BIT;
    dpci.maxSets       = 1u;
    dpci.poolSizeCount = r->rt_enabled ? 5u : 4u;
    dpci.pPoolSizes    = dps;

    if (r->create_desc_layout(r->device, &dslci, NULL, &r->desc_layout) != VK_SUCCESS ||
        r->create_desc_pool(r->device, &dpci, NULL, &r->desc_pool) != VK_SUCCESS) {
        return -13;
    }

    VkDescriptorSetAllocateInfo dsai = {
        VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL, r->desc_pool, 1u, &r->desc_layout
    };
    if (r->alloc_desc_sets(r->device, &dsai, &r->desc_set) != VK_SUCCESS) return -14;
    return malphas_vk_bindless_init(r);
}

VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, file);
    FILE* f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "error: cannot open shader '%s'\n", path);
        return 0;
    }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 0; }
    long sz = ftell(f);
    if (sz <= 0 || (sz & 3L) != 0L) { fclose(f); return 0; }
    rewind(f);
    uint32_t* code = (uint32_t*)malloc((size_t)sz);
    if (!code) { fclose(f); return 0; }
    if (fread(code, 1u, (size_t)sz, f) != (size_t)sz) { free(code); fclose(f); return 0; }
    fclose(f);

    VkShaderModuleCreateInfo smci;
    memset(&smci, 0, sizeof(smci));
    smci.sType    = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
    smci.codeSize = (size_t)sz;
    smci.pCode    = code;
    VkShaderModule mod = 0;
    if (r->create_shader_module(r->device, &smci, NULL, &mod) != VK_SUCCESS) mod = 0;
    free(code);
    return mod;
}

void malphas_vk_destroy_ui_atlas(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->ui_atlas_sampler) { r->destroy_sampler(r->device, r->ui_atlas_sampler, NULL); r->ui_atlas_sampler = 0; }
    if (r->ui_atlas_view)    { r->destroy_image_view(r->device, r->ui_atlas_view, NULL); r->ui_atlas_view = 0; }
    if (r->ui_atlas_image)   { r->destroy_image(r->device, r->ui_atlas_image, NULL); r->ui_atlas_image = 0; }
    malphas_vram_free(&r->vram, &r->ui_atlas_alloc);
    malphas_vk_destroy_bda_buffer(r, &r->buf_ui_atlas_staging);
    r->ui_atlas_w = 0u;
    r->ui_atlas_h = 0u;
    r->ui_atlas_initialized = 0u;
    r->ui_atlas_upload_pending = 0u;
}

/* Replaces the atlas, which the GPU must not be reading. After a failure the last one stays bound.
 * `fmt` is RGBA8, or R8 for an atlas whose four channels all hold the byte of R. */
int32_t malphas_vk_create_ui_atlas(MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt) {
    if (!r || w == 0u || h == 0u || w > 4096u || h > 4096u) return -1;
    VkImage          image   = 0;
    VkImageView      view    = 0;
    VkSampler        sampler = 0;
    MalphasVramAlloc alloc;
    BdaBuffer        staging;
    memset(&alloc, 0, sizeof(alloc));
    memset(&staging, 0, sizeof(staging));
    if (malphas_vk_create_image_2d(
            r, w, h, fmt,
            VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &image, &alloc, &view) != 0) {
        return -1;
    }
    int32_t rc = 0;
    if (fmt == VK_FORMAT_R8_UNORM) {
        r->destroy_image_view(r->device, view, NULL);
        view = 0;
        VkImageViewCreateInfo vci;
        memset(&vci, 0, sizeof(vci));
        vci.sType                       = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vci.image                       = image;
        vci.viewType                    = VK_IMAGE_VIEW_TYPE_2D;
        vci.format                      = fmt;
        vci.components                  = (VkComponentMapping){
            VK_COMPONENT_SWIZZLE_R, VK_COMPONENT_SWIZZLE_R, VK_COMPONENT_SWIZZLE_R, VK_COMPONENT_SWIZZLE_R
        };
        vci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        vci.subresourceRange.levelCount = 1u;
        vci.subresourceRange.layerCount = 1u;
        if (r->create_image_view(r->device, &vci, NULL, &view) != VK_SUCCESS) rc = -4;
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

    const VkDeviceSize byte_sz = (VkDeviceSize)w * (VkDeviceSize)h * (fmt == VK_FORMAT_R8_UNORM ? 1ULL : 4ULL);
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    if (rc == 0 && r->create_sampler(r->device, &sci, NULL, &sampler) != VK_SUCCESS) {
        rc = -2;
    } else if (rc == 0 && malphas_vk_create_bda_buffer_ex(
            r, byte_sz, VK_BUFFER_USAGE_TRANSFER_SRC_BIT, host_vis, host_vis, 1u, &staging) != 0) {
        r->destroy_sampler(r->device, sampler, NULL);
        rc = -3;
    }
    if (rc != 0) {
        r->destroy_image_view(r->device, view, NULL);
        r->destroy_image(r->device, image, NULL);
        malphas_vram_free(&r->vram, &alloc);
        return rc;
    }

    malphas_vk_destroy_ui_atlas(r);
    r->ui_atlas_image       = image;
    r->ui_atlas_alloc       = alloc;
    r->ui_atlas_view        = view;
    r->ui_atlas_sampler     = sampler;
    r->buf_ui_atlas_staging = staging;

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
    r->ui_atlas_format         = fmt;
    r->ui_atlas_initialized    = 0u;
    r->ui_atlas_upload_pending = 1u;
    return 0;
}

int32_t malphas_vk_build_gfx_pipeline(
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
    ds.depthWriteEnable = (depth_enable == 1u) ? VK_TRUE : VK_FALSE;
    ds.depthCompareOp   = (depth_enable == 2u) ? VK_COMPARE_OP_LESS_OR_EQUAL : VK_COMPARE_OP_LESS;

    VkPipelineColorBlendAttachmentState cba;
    memset(&cba, 0, sizeof(cba));
    cba.colorWriteMask      = 0xFu;
    cba.blendEnable         = alpha_blend ? VK_TRUE : VK_FALSE;
    cba.srcColorBlendFactor = (alpha_blend == 2u) ? VK_BLEND_FACTOR_ONE : VK_BLEND_FACTOR_SRC_ALPHA;
    cba.dstColorBlendFactor = (alpha_blend == 2u) ? VK_BLEND_FACTOR_ONE : VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    cba.colorBlendOp        = VK_BLEND_OP_ADD;
    cba.srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
    cba.dstAlphaBlendFactor = (alpha_blend == 2u) ? VK_BLEND_FACTOR_ONE : VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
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

enum { CORE_COMPUTE_PIPES = 8u, PIPELINE_JOBS = CORE_COMPUTE_PIPES + 12u };

typedef struct PipelineWork {
    MalphasVkRenderer*          r;
    const MalphasVkCaps*        caps;
    const char*                 shader_dir;
    VkShaderModule              vis_vs, vis_fs, res_vs, res_fs, ui_vs, ui_fs;
    int32_t                     res_fmt;
    VkComputePipelineCreateInfo comp[CORE_COMPUTE_PIPES];
    VkPipeline*                 comp_out[CORE_COMPUTE_PIPES];
    int32_t                     rc[PIPELINE_JOBS];
} PipelineWork;

static int32_t resolve_variant(const PipelineWork* w, const char* file, VkPipeline* out) {
    MalphasVkRenderer* r = w->r;
    VkShaderModule fs = malphas_vk_load_spv_module(r, w->shader_dir, file);
    if (!fs) return -1;
    const int32_t rc = malphas_vk_build_gfx_pipeline(r, w->res_vs, fs, r->resolve_layout, w->res_fmt, 0, 0u, 0u, out);
    r->destroy_shader_module(r->device, fs, NULL);
    return rc;
}

/* Vulkan needs no lock around pipeline creation. Each job writes only its own pipelines, layouts and result. */
static void pipeline_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker_id) {
    PipelineWork* w = (PipelineWork*)ctx;
    MalphasVkRenderer* r = w->r;
    (void)worker_id;
    for (uint32_t i = begin; i < end; ++i) {
        int32_t rc = 0;
        switch (i) {
        case 0u: (void)malphas_vk_sirius_create_pipelines(r, w->caps, w->shader_dir); break;
        case 1u: (void)malphas_vk_spec_create_pipelines(r, w->shader_dir); break;
        case 2u: (void)malphas_vk_taa_create_pipelines(r, w->shader_dir); break;
        case 3u: if (r->rt_enabled && resolve_variant(w, "visibility_resolve_rt.frag.spv", &r->resolve_rt_pipe) != 0) rc = -31; break;
        case 4u: if (malphas_vk_build_gfx_pipeline(r, w->res_vs, w->res_fs, r->resolve_layout, w->res_fmt, 0, 0u, 0u, &r->resolve_pipe) != 0) rc = -20; break;
        case 5u: if (malphas_vk_build_gfx_pipeline(r, w->vis_vs, w->vis_fs, r->vis_layout, VK_FORMAT_R32G32_UINT, VK_FORMAT_D32_SFLOAT, 1u, 0u, &r->vis_pipe) != 0) rc = -19; break;
        case 6u: if (malphas_vk_build_gfx_pipeline(r, w->ui_vs, w->ui_fs, r->ui_layout, r->swap_format, 0, 0u, 1u, &r->ui_pipe) != 0) rc = -21; break;
        case 7u: if (malphas_vk_swarm_create_pipelines(r, w->shader_dir) != 0) rc = -29; break;
        case 8u: (void)malphas_vk_skin_create_pipeline(r, w->shader_dir); break;
        case 9u: (void)malphas_vk_particles_create_pipelines(r, w->shader_dir); break;
        case 10u: if (resolve_variant(w, "visibility_resolve_voxel.frag.spv", &r->resolve_voxel_pipe[0]) != 0) rc = -32; break;
        case 11u: if (r->rt_enabled && resolve_variant(w, "visibility_resolve_voxel_rt.frag.spv", &r->resolve_voxel_pipe[1]) != 0) rc = -33; break;
        default: {
            const uint32_t c = i - (PIPELINE_JOBS - CORE_COMPUTE_PIPES);
            if (w->comp[c].stage.module &&
                r->create_comp_pipes(r->device, 0, 1u, &w->comp[c], NULL, w->comp_out[c]) != VK_SUCCESS &&
                w->comp_out[c] != &r->ui_blur_pipe) rc = -22 - (int32_t)c;
            break;
        }
        }
        w->rc[i] = rc;
    }
}

int32_t malphas_vk_create_pipelines(MalphasVkRenderer* r, const MalphasVkCaps* caps, const char* shader_dir) {
    VkPushConstantRange pcr128  = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u };
    VkPushConstantRange pcr128c = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u };
    VkPushConstantRange pcr64c  = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(ScatterPushConstantsGPU) };
    VkPushConstantRange pcr_hiz = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(HizBuildPushGPU) };
    VkPushConstantRange pcr_cul = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(CullHizPushGPU) };
    VkPushConstantRange pcr32   = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 32u };
    VkPushConstantRange pcr24c  = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 24u };

    VkPipelineLayoutCreateInfo pl_vis;
    memset(&pl_vis, 0, sizeof(pl_vis));
    pl_vis.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_vis.setLayoutCount         = 1u;
    pl_vis.pSetLayouts            = &r->desc_layout;
    pl_vis.pushConstantRangeCount = 1u;
    pl_vis.pPushConstantRanges    = &pcr128;

    VkPipelineLayoutCreateInfo pl_res = pl_vis;

    VkPipelineLayoutCreateInfo pl_ui;
    memset(&pl_ui, 0, sizeof(pl_ui));
    pl_ui.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_ui.setLayoutCount         = 1u;
    pl_ui.pSetLayouts            = &r->desc_layout;
    pl_ui.pushConstantRangeCount = 1u;
    pl_ui.pPushConstantRanges    = &pcr32;

    VkPipelineLayoutCreateInfo pl_sir;
    memset(&pl_sir, 0, sizeof(pl_sir));
    pl_sir.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_sir.setLayoutCount         = 1u;
    pl_sir.pSetLayouts            = &r->desc_layout;
    pl_sir.pushConstantRangeCount = 1u;
    pl_sir.pPushConstantRanges    = &pcr128c;

    VkPipelineLayoutCreateInfo pl_scat = pl_sir;
    pl_scat.setLayoutCount      = 0u;
    pl_scat.pSetLayouts         = NULL;
    pl_scat.pPushConstantRanges = &pcr64c;

    VkPipelineLayoutCreateInfo pl_hiz = pl_sir;
    pl_hiz.setLayoutCount      = 1u;
    pl_hiz.pSetLayouts         = &r->desc_layout;
    pl_hiz.pPushConstantRanges = &pcr_hiz;

    VkPipelineLayoutCreateInfo pl_cull = pl_hiz;
    pl_cull.pPushConstantRanges = &pcr_cul;
    VkPipelineLayoutCreateInfo pl_ublur = pl_hiz;
    pl_ublur.pPushConstantRanges = &pcr24c;

    if (r->create_pipe_layout(r->device, &pl_vis,  NULL, &r->vis_layout)       != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_res,  NULL, &r->resolve_layout)   != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_ui,   NULL, &r->ui_layout)        != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_sir,  NULL, &r->sirius_layout)    != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_scat, NULL, &r->scatter_layout)   != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_hiz,  NULL, &r->hiz_build_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_cull, NULL, &r->cull_hiz_layout)  != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_ublur,NULL, &r->ui_blur_layout)   != VK_SUCCESS) {
        return -17;
    }

    VkShaderModule vis_vs   = malphas_vk_load_spv_module(r, shader_dir, "visibility.vert.spv");
    VkShaderModule vis_fs   = malphas_vk_load_spv_module(r, shader_dir, "visibility.frag.spv");
    VkShaderModule res_vs   = malphas_vk_load_spv_module(r, shader_dir, "visibility_resolve.vert.spv");
    /* Keep a ray-free resolve for frames without shadow-casting lights. */
    VkShaderModule res_fs   = malphas_vk_load_spv_module(r, shader_dir, "visibility_resolve.frag.spv");
    VkShaderModule ui_vs    = malphas_vk_load_spv_module(r, shader_dir, "ui_sdf.vert.spv");
    VkShaderModule ui_fs    = malphas_vk_load_spv_module(r, shader_dir, "ui_sdf.frag.spv");
    VkShaderModule sir_cs   = r->rt_enabled ? malphas_vk_load_spv_module(r, shader_dir, "sirius_guide_rt.comp.spv") : 0;
    if (!sir_cs) {
        r->rt_enabled = 0u;
        sir_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_guide.comp.spv");
    }
    VkShaderModule inv_cs   = malphas_vk_load_spv_module(r, shader_dir, "sirius_invalidate.comp.spv");
    VkShaderModule scat_cs  = malphas_vk_load_spv_module(r, shader_dir, "scene_scatter.comp.spv");
    VkShaderModule hiz_cs   = malphas_vk_load_spv_module(r, shader_dir, "hiz_build.comp.spv");
    VkShaderModule cull1_cs = malphas_vk_load_spv_module(r, shader_dir, "cull_hiz_p1.comp.spv");
    VkShaderModule cull2_cs = malphas_vk_load_spv_module(r, shader_dir, "cull_hiz_p2.comp.spv");
    VkShaderModule ublur_cs = malphas_vk_load_spv_module(r, shader_dir, "ui_blur.comp.spv");
    int32_t pipe_ok = 0;

    if (!vis_vs || !vis_fs || !res_vs || !res_fs || !ui_vs || !ui_fs ||
        !sir_cs || !inv_cs || !scat_cs || !hiz_cs || !cull1_cs || !cull2_cs) {
        pipe_ok = -18;
    } else {
        const VkSpecializationMapEntry spec_entries[2] = {
            { 0u, 0u, sizeof(uint32_t) },
            { 1u, sizeof(uint32_t), sizeof(uint32_t) },
        };
        const uint32_t spec_on[2]  = { caps ? caps->hw_ray_query : 0u, 1u };
        const uint32_t spec_off[2] = { caps ? caps->hw_ray_query : 0u, 0u };
        const VkSpecializationInfo si_on  = { 2u, 0u, spec_entries, sizeof(spec_on),  spec_on };
        const VkSpecializationInfo si_off = { 2u, 0u, spec_entries, sizeof(spec_off), spec_off };
        const struct {
            VkShaderModule cs; const VkSpecializationInfo* spec; VkPipelineLayout layout; VkPipeline* out;
        } core[CORE_COMPUTE_PIPES] = {
            { sir_cs,   &si_on,  r->sirius_layout,    &r->sirius_pipe_on },
            { sir_cs,   &si_off, r->sirius_layout,    &r->sirius_pipe_off },
            { scat_cs,  NULL,    r->scatter_layout,   &r->scatter_pipe },
            { inv_cs,   &si_on,  r->sirius_layout,    &r->sirius_invalidate_pipe },
            { hiz_cs,   NULL,    r->hiz_build_layout, &r->hiz_build_pipe },
            { cull1_cs, NULL,    r->cull_hiz_layout,  &r->cull_hiz_p1_pipe },
            { cull2_cs, NULL,    r->cull_hiz_layout,  &r->cull_hiz_p2_pipe },
            { ublur_cs, NULL,    r->ui_blur_layout,   &r->ui_blur_pipe },
        };
        PipelineWork w;
        memset(&w, 0, sizeof(w));
        w.r = r; w.caps = caps; w.shader_dir = shader_dir;
        w.vis_vs = vis_vs; w.vis_fs = vis_fs; w.res_vs = res_vs; w.res_fs = res_fs; w.ui_vs = ui_vs; w.ui_fs = ui_fs;
        for (uint32_t i = 0u; i < CORE_COMPUTE_PIPES; ++i) {
            w.comp[i].sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
            w.comp[i].stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
            w.comp[i].stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
            w.comp[i].stage.module = core[i].cs;
            w.comp[i].stage.pName  = "main";
            w.comp[i].stage.pSpecializationInfo = core[i].spec;
            w.comp[i].layout       = core[i].layout;
            w.comp_out[i]          = core[i].out;
        }
        /* These two run first: the jobs read the HDR format and rt_enabled that they settle. */
        (void)malphas_vk_post_create_pipelines(r, shader_dir);
        if (malphas_vk_rt_create_pipeline(r, shader_dir) != 0) pipe_ok = -30;
        w.res_fmt = malphas_vk_post_is_ready(r) ? malphas_vk_post_hdr_format(r) : r->swap_format;
        if (pipe_ok == 0) {
            MalphasJobFn job = pipeline_job;
            void* fn = NULL;
            memcpy(&fn, &job, sizeof(fn));
            malphas_job_pool_dispatch(fn, &w, PIPELINE_JOBS, 1u);
            for (uint32_t i = 0u; pipe_ok == 0 && i < PIPELINE_JOBS; ++i) pipe_ok = w.rc[i];
        }
    }

    if (vis_vs)   r->destroy_shader_module(r->device, vis_vs,   NULL);
    if (vis_fs)   r->destroy_shader_module(r->device, vis_fs,   NULL);
    if (res_vs)   r->destroy_shader_module(r->device, res_vs,   NULL);
    if (res_fs)   r->destroy_shader_module(r->device, res_fs,   NULL);
    if (ui_vs)    r->destroy_shader_module(r->device, ui_vs,    NULL);
    if (ui_fs)    r->destroy_shader_module(r->device, ui_fs,    NULL);
    if (sir_cs)   r->destroy_shader_module(r->device, sir_cs,   NULL);
    if (inv_cs)   r->destroy_shader_module(r->device, inv_cs,   NULL);
    if (scat_cs)  r->destroy_shader_module(r->device, scat_cs,  NULL);
    if (hiz_cs)   r->destroy_shader_module(r->device, hiz_cs,   NULL);
    if (cull1_cs) r->destroy_shader_module(r->device, cull1_cs, NULL);
    if (cull2_cs) r->destroy_shader_module(r->device, cull2_cs, NULL);
    if (ublur_cs) r->destroy_shader_module(r->device, ublur_cs, NULL);
    return pipe_ok;
}

void malphas_vk_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    malphas_vk_taa_destroy_pipelines(r);
    malphas_vk_spec_destroy_pipelines(r);
    malphas_vk_skin_destroy_pipeline(r);
    malphas_vk_post_destroy_pipelines(r);
    malphas_vk_sirius_destroy_pipelines(r);
    malphas_vk_rt_destroy_pipeline(r);
    malphas_vk_swarm_destroy_pipelines(r);
    malphas_vk_particles_destroy_pipelines(r);
    if (r->vis_pipe)               { r->destroy_pipe(r->device, r->vis_pipe, NULL);               r->vis_pipe = 0; }
    if (r->resolve_pipe)           { r->destroy_pipe(r->device, r->resolve_pipe, NULL);           r->resolve_pipe = 0; }
    if (r->resolve_rt_pipe)        { r->destroy_pipe(r->device, r->resolve_rt_pipe, NULL);        r->resolve_rt_pipe = 0; }
    for (uint32_t i = 0u; i < 2u; ++i) {
        if (r->resolve_voxel_pipe[i]) { r->destroy_pipe(r->device, r->resolve_voxel_pipe[i], NULL); r->resolve_voxel_pipe[i] = 0; }
    }
    if (r->ui_pipe)                { r->destroy_pipe(r->device, r->ui_pipe, NULL);                r->ui_pipe = 0; }
    if (r->ui_blur_pipe)           { r->destroy_pipe(r->device, r->ui_blur_pipe, NULL);           r->ui_blur_pipe = 0; }
    if (r->sirius_pipe_on)         { r->destroy_pipe(r->device, r->sirius_pipe_on, NULL);         r->sirius_pipe_on = 0; }
    if (r->sirius_pipe_off)        { r->destroy_pipe(r->device, r->sirius_pipe_off, NULL);        r->sirius_pipe_off = 0; }
    if (r->sirius_invalidate_pipe) { r->destroy_pipe(r->device, r->sirius_invalidate_pipe, NULL); r->sirius_invalidate_pipe = 0; }
    if (r->scatter_pipe)           { r->destroy_pipe(r->device, r->scatter_pipe, NULL);           r->scatter_pipe = 0; }
    if (r->hiz_build_pipe)         { r->destroy_pipe(r->device, r->hiz_build_pipe, NULL);         r->hiz_build_pipe = 0; }
    if (r->cull_hiz_p1_pipe)       { r->destroy_pipe(r->device, r->cull_hiz_p1_pipe, NULL);       r->cull_hiz_p1_pipe = 0; }
    if (r->cull_hiz_p2_pipe)       { r->destroy_pipe(r->device, r->cull_hiz_p2_pipe, NULL);       r->cull_hiz_p2_pipe = 0; }
    if (r->vis_layout)             { r->destroy_pipe_layout(r->device, r->vis_layout, NULL);       r->vis_layout = 0; }
    if (r->resolve_layout)         { r->destroy_pipe_layout(r->device, r->resolve_layout, NULL);   r->resolve_layout = 0; }
    if (r->ui_layout)              { r->destroy_pipe_layout(r->device, r->ui_layout, NULL);        r->ui_layout = 0; }
    if (r->sirius_layout)          { r->destroy_pipe_layout(r->device, r->sirius_layout, NULL);    r->sirius_layout = 0; }
    if (r->scatter_layout)         { r->destroy_pipe_layout(r->device, r->scatter_layout, NULL);   r->scatter_layout = 0; }
    if (r->hiz_build_layout)       { r->destroy_pipe_layout(r->device, r->hiz_build_layout, NULL); r->hiz_build_layout = 0; }
    if (r->cull_hiz_layout)        { r->destroy_pipe_layout(r->device, r->cull_hiz_layout, NULL);  r->cull_hiz_layout = 0; }
    if (r->ui_blur_layout)         { r->destroy_pipe_layout(r->device, r->ui_blur_layout, NULL);   r->ui_blur_layout = 0; }
}

static int32_t malphas_vk_spv_file_valid(const char* dir, const char* file) {
    char path[512];
    int n = snprintf(path, sizeof(path), "%s/%s", dir, file);
    if (n <= 0 || (size_t)n >= sizeof(path)) return 0;
    FILE* f = fopen(path, "rb");
    if (!f) return 0;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 0; }
    long sz = ftell(f);
    if (sz < 20L || (sz & 3L) != 0L) { fclose(f); return 0; }
    rewind(f);
    uint32_t hdr[5];
    size_t got = fread(hdr, 1u, sizeof(hdr), f);
    fclose(f);
    return (got == sizeof(hdr) && hdr[0] == 0x07230203u && hdr[4] == 0u) ? 1 : 0;
}

/* A reload creates every pipeline beside the one in use. Meanwhile these stand in for the create functions of the device
 * and list each handle with the value it had. The pipeline jobs share the list. */
typedef struct ReplacedHandle {
    VkHandle64* at;
    VkHandle64  old;
    uint32_t    is_layout;
} ReplacedHandle;

static struct {
    PFN_vkCreatePipelineLayout    create_layout;
    PFN_vkCreateGraphicsPipelines create_gfx;
    PFN_vkCreateComputePipelines  create_comp;
    ReplacedHandle                list[128]; /* a renderer has about 60 */
    atomic_uint                   count;
} g_reload;

static VkResult reload_note(VkHandle64* at, VkHandle64 old, uint32_t is_layout, VkResult res) {
    if (res != VK_SUCCESS) *at = 0;
    g_reload.list[atomic_fetch_add(&g_reload.count, 1u)] = (ReplacedHandle){ at, old, is_layout };
    return res;
}
static VkResult VK_CALL reload_create_layout(VkDevice d, const VkPipelineLayoutCreateInfo* ci, const void* a, VkPipelineLayout* out) {
    const VkHandle64 old = *out;
    return reload_note(out, old, 1u, g_reload.create_layout(d, ci, a, out));
}
static VkResult VK_CALL reload_create_gfx(
    VkDevice d, VkPipelineCache cache, uint32_t n, const VkGraphicsPipelineCreateInfo* ci, const void* a, VkPipeline* out
) {
    const VkHandle64 old = *out;
    return reload_note(out, old, 0u, g_reload.create_gfx(d, cache, n, ci, a, out));
}
static VkResult VK_CALL reload_create_comp(
    VkDevice d, VkPipelineCache cache, uint32_t n, const VkComputePipelineCreateInfo* ci, const void* a, VkPipeline* out
) {
    const VkHandle64 old = *out;
    return reload_note(out, old, 0u, g_reload.create_comp(d, cache, n, ci, a, out));
}

int32_t malphas_vk_renderer_reload_shaders(void* renderer, const MalphasVkCaps* caps, const char* shader_dir) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || !r->device || !shader_dir || !shader_dir[0]) return -1;
    static const char* const core_spvs[] = {
        "visibility.vert.spv",
        "visibility.frag.spv",
        "visibility_resolve.vert.spv",
        "visibility_resolve.frag.spv",
        "visibility_resolve_voxel.frag.spv",
        "ui_sdf.vert.spv",
        "ui_sdf.frag.spv",
        "sirius_invalidate.comp.spv",
        "sirius_guide_commit.comp.spv",
        "scene_scatter.comp.spv",
        "hiz_build.comp.spv",
        "cull_hiz_p1.comp.spv",
        "cull_hiz_p2.comp.spv",
    };
    for (uint32_t i = 0u; i < (uint32_t)(sizeof(core_spvs) / sizeof(core_spvs[0])); ++i) {
        if (!malphas_vk_spv_file_valid(shader_dir, core_spvs[i])) return -2;
    }
    /* Rebuilding without a ray tracing shader turns ray tracing off for good, so wait for both. */
    if (r->rt_enabled ? !malphas_vk_spv_file_valid(shader_dir, "sirius_guide_rt.comp.spv") ||
                        !malphas_vk_spv_file_valid(shader_dir, "rt_tlas_instances.comp.spv")
                      : !malphas_vk_spv_file_valid(shader_dir, "sirius_guide.comp.spv")) {
        return -2;
    }
    const uint32_t rt_enabled = r->rt_enabled;
    g_reload.create_layout = r->create_pipe_layout; r->create_pipe_layout = reload_create_layout;
    g_reload.create_gfx    = r->create_gfx_pipes;   r->create_gfx_pipes   = reload_create_gfx;
    g_reload.create_comp   = r->create_comp_pipes;  r->create_comp_pipes  = reload_create_comp;
    atomic_store(&g_reload.count, 0u);
    int32_t rc = malphas_vk_create_pipelines(r, caps, shader_dir);
    r->create_pipe_layout = g_reload.create_layout;
    r->create_gfx_pipes   = g_reload.create_gfx;
    r->create_comp_pipes  = g_reload.create_comp;

    /* At startup an effect may be missing, and ray tracing may turn off. A reload must not lose what there was. */
    const uint32_t count = atomic_load(&g_reload.count);
    for (uint32_t i = 0u; i < count && rc == 0; ++i) if (g_reload.list[i].old && !*g_reload.list[i].at) rc = -3;
    if (rc == 0 && r->rt_enabled != rt_enabled) rc = -3;
    r->rt_enabled = rt_enabled;
    if (rc == 0) {
        if (r->device_wait_idle) r->device_wait_idle(r->device);
        r->rt_tlas_built = 0u; /* the new shaders may write other rows */
    }
    for (uint32_t i = count; i-- > 0u;) {
        const ReplacedHandle* h = &g_reload.list[i];
        const VkHandle64 dead = rc == 0 ? h->old : *h->at;
        if (rc != 0) *h->at = h->old;
        if (dead && h->is_layout) r->destroy_pipe_layout(r->device, dead, NULL);
        else if (dead) r->destroy_pipe(r->device, dead, NULL);
    }
    return rc;
}
