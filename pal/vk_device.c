#if !defined(__APPLE__) && !defined(__ANDROID__)

#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint32_t find_mem_type(const VkPhysicalDeviceMemoryProperties* mp, uint32_t type_bits, VkFlags req) {
    for (uint32_t i = 0; i < mp->memoryTypeCount; ++i) {
        if ((type_bits & (1u << i)) && ((mp->memoryTypes[i].propertyFlags & req) == req)) {
            return i;
        }
    }
    return UINT32_MAX;
}

static int32_t vk_vram_alloc_cb(void* ctx, uint32_t mem_type, uint64_t size, uint32_t bda, uint64_t* out_mem) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    VkMemoryAllocateFlagsInfo mafi;
    memset(&mafi, 0, sizeof(mafi));
    mafi.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO;
    mafi.flags = VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT;

    VkMemoryAllocateInfo mai;
    memset(&mai, 0, sizeof(mai));
    mai.sType           = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    mai.pNext           = bda ? &mafi : NULL;
    mai.allocationSize  = size;
    mai.memoryTypeIndex = mem_type;
    VkDeviceMemory mem = 0;
    if (r->alloc_mem(r->device, &mai, NULL, &mem) != VK_SUCCESS || mem == 0) return -1;
    *out_mem = mem;
    return 0;
}

static void vk_vram_free_cb(void* ctx, uint64_t mem) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    if (r && r->device && mem) r->free_mem(r->device, (VkDeviceMemory)mem, NULL);
}

static int32_t vk_vram_map_cb(void* ctx, uint64_t mem, uint64_t size, void** out_ptr) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    return r->map_mem(r->device, (VkDeviceMemory)mem, 0ULL, size, 0u, out_ptr) == VK_SUCCESS ? 0 : -1;
}

static void vk_vram_unmap_cb(void* ctx, uint64_t mem) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)ctx;
    if (r && r->device && mem) r->unmap_mem(r->device, (VkDeviceMemory)mem);
}

void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) {
    if (b->buf) { r->destroy_buffer(r->device, b->buf, NULL); b->buf = 0; }
    malphas_vram_free(&r->vram, &b->alloc);
    b->mapped = NULL;
    b->bda    = 0ULL;
    b->size   = 0ULL;
}

int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r,
    VkDeviceSize       size,
    VkFlags            usage,
    VkFlags            preferred_props,
    VkFlags            required_props,
    uint32_t           map_cpu,
    BdaBuffer*         out
) {
    memset(out, 0, sizeof(*out));
    out->size = size;

    VkBufferCreateInfo bci;
    memset(&bci, 0, sizeof(bci));
    bci.sType       = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bci.size        = size;
    bci.usage       = usage | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (r->create_buffer(r->device, &bci, NULL, &out->buf) != VK_SUCCESS) {
        out->size = 0ULL;
        return -1;
    }

    VkMemoryRequirements req;
    r->get_buf_mem_req(r->device, out->buf, &req);
    uint32_t mtype = find_mem_type(&r->mem_props, req.memoryTypeBits, preferred_props);
    if (mtype == UINT32_MAX) mtype = find_mem_type(&r->mem_props, req.memoryTypeBits, required_props);
    if (mtype == UINT32_MAX && !map_cpu) mtype = find_mem_type(&r->mem_props, req.memoryTypeBits, 0u);
    if (mtype == UINT32_MAX) { malphas_vk_destroy_bda_buffer(r, out); return -2; }

    uint32_t rclass = map_cpu ? MALPHAS_VRAM_CLASS_LINEAR_HOST : MALPHAS_VRAM_CLASS_LINEAR_DEV;
    uint32_t aflags = MALPHAS_VRAM_ALLOC_FLAG_BDA | (map_cpu ? MALPHAS_VRAM_ALLOC_FLAG_HOST_VIS : 0u);
    if (malphas_vram_alloc(&r->vram, mtype, rclass, req.size, req.alignment, aflags, &out->alloc) != 0) {
        malphas_vk_destroy_bda_buffer(r, out);
        return -3;
    }
    if (r->bind_buf_mem(r->device, out->buf, (VkDeviceMemory)out->alloc.device_memory, out->alloc.offset) != VK_SUCCESS) {
        malphas_vk_destroy_bda_buffer(r, out);
        return -4;
    }
    if (map_cpu) {
        out->mapped = out->alloc.mapped;
        if (!out->mapped) { malphas_vk_destroy_bda_buffer(r, out); return -5; }
        memset(out->mapped, 0, (size_t)size);
    }

    VkBufferDeviceAddressInfo bdai = { VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO, NULL, out->buf };
    out->bda = r->get_buf_bda(r->device, &bdai);
    if (out->bda == 0ULL) { malphas_vk_destroy_bda_buffer(r, out); return -6; }
    return 0;
}

int32_t malphas_vk_create_bda_buffer(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, BdaBuffer* out
) {
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    return malphas_vk_create_bda_buffer_ex(r, size, usage, host_vis, host_vis, 1u, out);
}

int32_t malphas_vk_create_image_2d_mips(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, uint32_t mips, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
) {
    *out_img  = 0;
    *out_view = 0;
    memset(out_alloc, 0, sizeof(*out_alloc));
    if (mips == 0u) mips = 1u;

    VkImageCreateInfo ici;
    memset(&ici, 0, sizeof(ici));
    ici.sType         = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    ici.imageType     = VK_IMAGE_TYPE_2D;
    ici.format        = fmt;
    ici.extent.width  = w;
    ici.extent.height = h;
    ici.extent.depth  = 1u;
    ici.mipLevels     = mips;
    ici.arrayLayers   = 1u;
    ici.samples       = VK_SAMPLE_COUNT_1_BIT;
    ici.tiling        = VK_IMAGE_TILING_OPTIMAL;
    ici.usage         = usage;
    ici.sharingMode   = VK_SHARING_MODE_EXCLUSIVE;
    ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    if (r->create_image(r->device, &ici, NULL, out_img) != VK_SUCCESS) return -1;

    VkMemoryRequirements req;
    r->get_img_mem_req(r->device, *out_img, &req);
    uint32_t mtype = find_mem_type(&r->mem_props, req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (mtype == UINT32_MAX) mtype = find_mem_type(&r->mem_props, req.memoryTypeBits, 0u);
    if (mtype == UINT32_MAX) { r->destroy_image(r->device, *out_img, NULL); *out_img = 0; return -2; }

    if (malphas_vram_alloc(&r->vram, mtype, MALPHAS_VRAM_CLASS_OPTIMAL, req.size, req.alignment, 0u, out_alloc) != 0) {
        r->destroy_image(r->device, *out_img, NULL); *out_img = 0;
        return -3;
    }
    if (r->bind_img_mem(r->device, *out_img, (VkDeviceMemory)out_alloc->device_memory, out_alloc->offset) != VK_SUCCESS) {
        r->destroy_image(r->device, *out_img, NULL); *out_img = 0;
        malphas_vram_free(&r->vram, out_alloc);
        return -4;
    }

    VkImageViewCreateInfo vci;
    memset(&vci, 0, sizeof(vci));
    vci.sType                       = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
    vci.image                       = *out_img;
    vci.viewType                    = VK_IMAGE_VIEW_TYPE_2D;
    vci.format                      = fmt;
    vci.subresourceRange.aspectMask = aspect;
    vci.subresourceRange.levelCount = mips;
    vci.subresourceRange.layerCount = 1u;
    if (r->create_image_view(r->device, &vci, NULL, out_view) != VK_SUCCESS) {
        r->destroy_image(r->device, *out_img, NULL); *out_img = 0;
        malphas_vram_free(&r->vram, out_alloc);
        return -5;
    }
    return 0;
}

int32_t malphas_vk_create_image_2d(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
) {
    return malphas_vk_create_image_2d_mips(r, w, h, 1u, fmt, usage, aspect, out_img, out_alloc, out_view);
}

void malphas_vk_destroy_swapchain_resources(MalphasVkRenderer* r) {
    malphas_vk_sirius_destroy_screen(r);
    malphas_vk_ui_backdrop_destroy(r);
    malphas_vk_hiz_destroy(r);
    if (r->depth_bindless_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, r->depth_bindless_slot);
        r->depth_bindless_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    if (r->vis_view)    { r->destroy_image_view(r->device, r->vis_view, NULL); r->vis_view = 0; }
    if (r->vis_image)   { r->destroy_image(r->device, r->vis_image, NULL); r->vis_image = 0; }
    malphas_vram_free(&r->vram, &r->vis_alloc);
    if (r->depth_view)  { r->destroy_image_view(r->device, r->depth_view, NULL); r->depth_view = 0; }
    if (r->depth_image) { r->destroy_image(r->device, r->depth_image, NULL); r->depth_image = 0; }
    malphas_vram_free(&r->vram, &r->depth_alloc);
    for (uint32_t i = 0; i < MAX_SWAPCHAIN_IMAGES; ++i) {
        if (r->sem_render[i]) { r->destroy_semaphore(r->device, r->sem_render[i], NULL); r->sem_render[i] = 0; }
        if (r->swap_views[i]) { r->destroy_image_view(r->device, r->swap_views[i], NULL); r->swap_views[i] = 0; }
        if (r->headless && r->swap_images[i]) { r->destroy_image(r->device, r->swap_images[i], NULL); r->swap_images[i] = 0; malphas_vram_free(&r->vram, &r->swap_allocs[i]); }
    }
    r->swap_count = 0u;
    if (r->swapchain) { r->destroy_swapchain(r->device, r->swapchain, NULL); r->swapchain = 0; }
}

int32_t malphas_vk_build_swapchain_resources(MalphasVkRenderer* r, uint32_t req_w, uint32_t req_h) {
    r->device_wait_idle(r->device);
    malphas_vk_destroy_swapchain_resources(r);
    uint32_t w = req_w > 0u ? req_w : 1920u;
    uint32_t h = req_h > 0u ? req_h : 1080u;
    if (r->headless) {
        r->swap_format = VK_FORMAT_B8G8R8A8_UNORM; r->width = w; r->height = h;
        r->swap_can_transfer_src = 1u; r->swap_count = FRAMES_IN_FLIGHT;
        const VkFlags u = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
            if (malphas_vk_create_image_2d(r, w, h, r->swap_format, u, VK_IMAGE_ASPECT_COLOR_BIT, &r->swap_images[i], &r->swap_allocs[i], &r->swap_views[i]) != 0) return -3;
        }
    } else {
    VkSurfaceCapabilitiesKHR caps;
    if (r->get_surf_caps(r->phys, r->surface, &caps) != VK_SUCCESS) return -1;
    uint32_t fmt_count = 0u;
    if (r->get_surf_fmts(r->phys, r->surface, &fmt_count, NULL) != VK_SUCCESS || fmt_count == 0u) return -2;
    VkSurfaceFormatKHR fmts[32];
    if (fmt_count > 32u) fmt_count = 32u;
    r->get_surf_fmts(r->phys, r->surface, &fmt_count, fmts);
    VkSurfaceFormatKHR chosen = fmts[0];
    for (uint32_t i = 0; i < fmt_count; ++i) {
        if (fmts[i].format == VK_FORMAT_B8G8R8A8_UNORM || fmts[i].format == VK_FORMAT_R8G8B8A8_UNORM) { chosen = fmts[i]; break; }
    }
    r->swap_format = chosen.format;
    w = (caps.currentExtent.width != 0xFFFFFFFFu) ? caps.currentExtent.width : req_w;
    h = (caps.currentExtent.height != 0xFFFFFFFFu) ? caps.currentExtent.height : req_h;
    if (w < caps.minImageExtent.width)  w = caps.minImageExtent.width;
    if (h < caps.minImageExtent.height) h = caps.minImageExtent.height;
    if (w > caps.maxImageExtent.width)  w = caps.maxImageExtent.width;
    if (h > caps.maxImageExtent.height) h = caps.maxImageExtent.height;
    if (w == 0u) w = 1u;
    if (h == 0u) h = 1u;
    r->width = w; r->height = h;
    uint32_t img_count = caps.minImageCount + 1u;
    if (caps.maxImageCount > 0u && img_count > caps.maxImageCount) img_count = caps.maxImageCount;
    if (img_count > MAX_SWAPCHAIN_IMAGES) img_count = MAX_SWAPCHAIN_IMAGES;
    r->swap_can_transfer_src = (caps.supportedUsageFlags & VK_IMAGE_USAGE_TRANSFER_SRC_BIT) ? 1u : 0u;
    VkFlags swap_usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | (r->swap_can_transfer_src ? VK_IMAGE_USAGE_TRANSFER_SRC_BIT : 0u);
    VkSwapchainCreateInfoKHR sci;
    memset(&sci, 0, sizeof(sci));
    sci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR; sci.surface = r->surface;
    sci.minImageCount = img_count; sci.imageFormat = chosen.format; sci.imageColorSpace = chosen.colorSpace;
    sci.imageExtent.width = w; sci.imageExtent.height = h; sci.imageArrayLayers = 1u;
    sci.imageUsage = swap_usage; sci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
    sci.preTransform = caps.currentTransform; sci.compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
    sci.presentMode = VK_PRESENT_MODE_FIFO_KHR; sci.clipped = VK_TRUE;
    if (r->create_swapchain(r->device, &sci, NULL, &r->swapchain) != VK_SUCCESS) return -3;
    uint32_t sc_count = MAX_SWAPCHAIN_IMAGES;
    if (r->get_swap_images(r->device, r->swapchain, &sc_count, r->swap_images) != VK_SUCCESS) return -4;
    r->swap_count = sc_count;
    VkSemaphoreCreateInfo smi = { VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, NULL, 0u, 0u };
    for (uint32_t i = 0; i < sc_count; ++i) {
        VkImageViewCreateInfo vci;
        memset(&vci, 0, sizeof(vci));
        vci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO; vci.image = r->swap_images[i];
        vci.viewType = VK_IMAGE_VIEW_TYPE_2D; vci.format = chosen.format;
        vci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT; vci.subresourceRange.levelCount = 1u; vci.subresourceRange.layerCount = 1u;
        if (r->create_image_view(r->device, &vci, NULL, &r->swap_views[i]) != VK_SUCCESS) return -5;
        if (r->create_semaphore(r->device, &smi, NULL, &r->sem_render[i]) != VK_SUCCESS) return -5;
    }
    }

    if (malphas_vk_create_image_2d(
            r, w, h, VK_FORMAT_R32G32_UINT,
            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->vis_image, &r->vis_alloc, &r->vis_view) != 0) {
        return -6;
    }
    if (malphas_vk_create_image_2d(
            r, w, h, VK_FORMAT_D32_SFLOAT,
            VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_DEPTH_BIT,
            &r->depth_image, &r->depth_alloc, &r->depth_view) != 0) {
        return -7;
    }
    r->depth_bindless_slot = malphas_vk_bindless_register_texture(
        r, r->depth_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    if (malphas_vk_hiz_create(r, w, h) != 0) return -8;
    (void)malphas_vk_ui_backdrop_create(r, w, h);
    (void)malphas_vk_sirius_resize(r, w, h);

    /* Update single global descriptor binding 0 = g_vis_buffer */
    VkDescriptorImageInfo dii;
    memset(&dii, 0, sizeof(dii));
    dii.imageView   = r->vis_view;
    dii.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkWriteDescriptorSet wds;
    memset(&wds, 0, sizeof(wds));
    wds.sType           = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wds.dstSet          = r->desc_set;
    wds.dstBinding      = 0u;
    wds.descriptorCount = 1u;
    wds.descriptorType  = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
    wds.pImageInfo      = &dii;
    r->update_desc_sets(r->device, 1u, &wds, 0u, NULL);
    return 0;
}

void malphas_vk_fill_image_barrier2(
    VkImageMemoryBarrier2* out,
    VkImage                image,
    VkFlags                aspect_mask,
    VkFlags64              src_stage,
    VkFlags64              src_access,
    VkFlags64              dst_stage,
    VkFlags64              dst_access,
    uint32_t               old_layout,
    uint32_t               new_layout
) {
    memset(out, 0, sizeof(*out));
    out->sType                       = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2;
    out->srcStageMask                = src_stage;
    out->srcAccessMask               = src_access;
    out->dstStageMask                = dst_stage;
    out->dstAccessMask               = dst_access;
    out->oldLayout                   = old_layout;
    out->newLayout                   = new_layout;
    out->srcQueueFamilyIndex         = VK_QUEUE_FAMILY_IGNORED;
    out->dstQueueFamilyIndex         = VK_QUEUE_FAMILY_IGNORED;
    out->image                       = image;
    out->subresourceRange.aspectMask = aspect_mask;
    out->subresourceRange.levelCount = 1u;
    out->subresourceRange.layerCount = 1u;
}

static int32_t load_device_dispatch(MalphasVkRenderer* r, PFN_vkGetDeviceProcAddr gdpa, uint32_t chosen_q) {
#define LOAD_DEV(field, pfn_type, name) \
    do { r->field = (pfn_type)gdpa(r->device, name); if (!r->field) return -8; } while (0)

    PFN_vkGetDeviceQueue get_queue = (PFN_vkGetDeviceQueue)gdpa(r->device, "vkGetDeviceQueue");
    r->destroy_device = (PFN_vkDestroyDevice)gdpa(r->device, "vkDestroyDevice");
    LOAD_DEV(device_wait_idle,      PFN_vkDeviceWaitIdle,             "vkDeviceWaitIdle");
    if (!r->headless) {
        LOAD_DEV(create_swapchain,      PFN_vkCreateSwapchainKHR,         "vkCreateSwapchainKHR");
        LOAD_DEV(destroy_swapchain,     PFN_vkDestroySwapchainKHR,        "vkDestroySwapchainKHR");
        LOAD_DEV(get_swap_images,       PFN_vkGetSwapchainImagesKHR,      "vkGetSwapchainImagesKHR");
        LOAD_DEV(acquire_next_image,    PFN_vkAcquireNextImageKHR,        "vkAcquireNextImageKHR");
        LOAD_DEV(queue_present,         PFN_vkQueuePresentKHR,            "vkQueuePresentKHR");
    }
    LOAD_DEV(create_image,          PFN_vkCreateImage,                "vkCreateImage");
    LOAD_DEV(destroy_image,         PFN_vkDestroyImage,               "vkDestroyImage");
    LOAD_DEV(get_img_mem_req,       PFN_vkGetImageMemoryRequirements, "vkGetImageMemoryRequirements");
    LOAD_DEV(bind_img_mem,          PFN_vkBindImageMemory,            "vkBindImageMemory");
    LOAD_DEV(create_image_view,     PFN_vkCreateImageView,            "vkCreateImageView");
    LOAD_DEV(destroy_image_view,    PFN_vkDestroyImageView,           "vkDestroyImageView");
    LOAD_DEV(create_sampler,        PFN_vkCreateSampler,              "vkCreateSampler");
    LOAD_DEV(destroy_sampler,       PFN_vkDestroySampler,             "vkDestroySampler");
    LOAD_DEV(create_buffer,         PFN_vkCreateBuffer,               "vkCreateBuffer");
    LOAD_DEV(destroy_buffer,        PFN_vkDestroyBuffer,              "vkDestroyBuffer");
    LOAD_DEV(get_buf_mem_req,       PFN_vkGetBufferMemoryRequirements,"vkGetBufferMemoryRequirements");
    LOAD_DEV(bind_buf_mem,          PFN_vkBindBufferMemory,           "vkBindBufferMemory");
    LOAD_DEV(alloc_mem,             PFN_vkAllocateMemory,             "vkAllocateMemory");
    LOAD_DEV(free_mem,              PFN_vkFreeMemory,                 "vkFreeMemory");
    LOAD_DEV(map_mem,               PFN_vkMapMemory,                  "vkMapMemory");
    LOAD_DEV(unmap_mem,             PFN_vkUnmapMemory,                "vkUnmapMemory");
    LOAD_DEV(create_cmd_pool,       PFN_vkCreateCommandPool,          "vkCreateCommandPool");
    LOAD_DEV(destroy_cmd_pool,      PFN_vkDestroyCommandPool,         "vkDestroyCommandPool");
    LOAD_DEV(alloc_cmd_bufs,        PFN_vkAllocateCommandBuffers,     "vkAllocateCommandBuffers");
    LOAD_DEV(reset_cmd_buf,         PFN_vkResetCommandBuffer,         "vkResetCommandBuffer");
    LOAD_DEV(begin_cmd_buf,         PFN_vkBeginCommandBuffer,         "vkBeginCommandBuffer");
    LOAD_DEV(end_cmd_buf,           PFN_vkEndCommandBuffer,           "vkEndCommandBuffer");
    LOAD_DEV(create_semaphore,      PFN_vkCreateSemaphore,            "vkCreateSemaphore");
    LOAD_DEV(destroy_semaphore,     PFN_vkDestroySemaphore,           "vkDestroySemaphore");
    LOAD_DEV(create_fence,          PFN_vkCreateFence,                "vkCreateFence");
    LOAD_DEV(destroy_fence,         PFN_vkDestroyFence,               "vkDestroyFence");
    LOAD_DEV(wait_fences,           PFN_vkWaitForFences,              "vkWaitForFences");
    LOAD_DEV(reset_fences,          PFN_vkResetFences,                "vkResetFences");
    LOAD_DEV(queue_submit,          PFN_vkQueueSubmit,                "vkQueueSubmit");
    LOAD_DEV(create_shader_module,  PFN_vkCreateShaderModule,         "vkCreateShaderModule");
    LOAD_DEV(destroy_shader_module, PFN_vkDestroyShaderModule,        "vkDestroyShaderModule");
    LOAD_DEV(create_desc_layout,    PFN_vkCreateDescriptorSetLayout,  "vkCreateDescriptorSetLayout");
    LOAD_DEV(destroy_desc_layout,   PFN_vkDestroyDescriptorSetLayout, "vkDestroyDescriptorSetLayout");
    LOAD_DEV(create_desc_pool,      PFN_vkCreateDescriptorPool,       "vkCreateDescriptorPool");
    LOAD_DEV(destroy_desc_pool,     PFN_vkDestroyDescriptorPool,      "vkDestroyDescriptorPool");
    LOAD_DEV(alloc_desc_sets,       PFN_vkAllocateDescriptorSets,     "vkAllocateDescriptorSets");
    LOAD_DEV(update_desc_sets,      PFN_vkUpdateDescriptorSets,       "vkUpdateDescriptorSets");
    LOAD_DEV(create_pipe_layout,    PFN_vkCreatePipelineLayout,       "vkCreatePipelineLayout");
    LOAD_DEV(destroy_pipe_layout,   PFN_vkDestroyPipelineLayout,      "vkDestroyPipelineLayout");
    LOAD_DEV(create_gfx_pipes,      PFN_vkCreateGraphicsPipelines,    "vkCreateGraphicsPipelines");
    LOAD_DEV(create_comp_pipes,     PFN_vkCreateComputePipelines,     "vkCreateComputePipelines");
    LOAD_DEV(destroy_pipe,          PFN_vkDestroyPipeline,            "vkDestroyPipeline");
    LOAD_DEV(cmd_bind_pipe,         PFN_vkCmdBindPipeline,            "vkCmdBindPipeline");
    LOAD_DEV(cmd_bind_desc,         PFN_vkCmdBindDescriptorSets,      "vkCmdBindDescriptorSets");
    LOAD_DEV(cmd_push_constants,    PFN_vkCmdPushConstants,           "vkCmdPushConstants");
    LOAD_DEV(cmd_set_viewport,      PFN_vkCmdSetViewport,             "vkCmdSetViewport");
    LOAD_DEV(cmd_set_scissor,       PFN_vkCmdSetScissor,              "vkCmdSetScissor");
    LOAD_DEV(cmd_draw,              PFN_vkCmdDraw,                    "vkCmdDraw");
    LOAD_DEV(cmd_dispatch,          PFN_vkCmdDispatch,                "vkCmdDispatch");
    LOAD_DEV(cmd_fill_buffer,       PFN_vkCmdFillBuffer,              "vkCmdFillBuffer");
    LOAD_DEV(cmd_copy_buf_to_img,   PFN_vkCmdCopyBufferToImage,       "vkCmdCopyBufferToImage");
    LOAD_DEV(cmd_copy_img_to_buf,   PFN_vkCmdCopyImageToBuffer,       "vkCmdCopyImageToBuffer");
    LOAD_DEV(cmd_blit_img,          PFN_vkCmdBlitImage,               "vkCmdBlitImage");
    LOAD_DEV(cmd_bind_index_buf,    PFN_vkCmdBindIndexBuffer,         "vkCmdBindIndexBuffer");
    LOAD_DEV(create_query_pool,     PFN_vkCreateQueryPool,            "vkCreateQueryPool");
    LOAD_DEV(destroy_query_pool,    PFN_vkDestroyQueryPool,           "vkDestroyQueryPool");
    LOAD_DEV(cmd_reset_query_pool,  PFN_vkCmdResetQueryPool,          "vkCmdResetQueryPool");
    LOAD_DEV(cmd_write_timestamp,   PFN_vkCmdWriteTimestamp,          "vkCmdWriteTimestamp");
    LOAD_DEV(get_query_pool_results,PFN_vkGetQueryPoolResults,        "vkGetQueryPoolResults");
#undef LOAD_DEV

    r->cmd_draw_indexed_indirect_count = (PFN_vkCmdDrawIndexedIndirectCount)gdpa(r->device, "vkCmdDrawIndexedIndirectCount");
    if (!r->cmd_draw_indexed_indirect_count) {
        r->cmd_draw_indexed_indirect_count = (PFN_vkCmdDrawIndexedIndirectCount)gdpa(r->device, "vkCmdDrawIndexedIndirectCountKHR");
    }
    r->get_buf_bda         = (PFN_vkGetBufferDeviceAddress)gdpa(r->device, "vkGetBufferDeviceAddress");
    if (!r->get_buf_bda)     r->get_buf_bda = (PFN_vkGetBufferDeviceAddress)gdpa(r->device, "vkGetBufferDeviceAddressKHR");
    r->cmd_barrier2        = (PFN_vkCmdPipelineBarrier2)gdpa(r->device, "vkCmdPipelineBarrier2");
    if (!r->cmd_barrier2)    r->cmd_barrier2 = (PFN_vkCmdPipelineBarrier2)gdpa(r->device, "vkCmdPipelineBarrier2KHR");
    r->cmd_begin_rendering = (PFN_vkCmdBeginRendering)gdpa(r->device, "vkCmdBeginRendering");
    if (!r->cmd_begin_rendering) r->cmd_begin_rendering = (PFN_vkCmdBeginRendering)gdpa(r->device, "vkCmdBeginRenderingKHR");
    r->cmd_end_rendering   = (PFN_vkCmdEndRendering)gdpa(r->device, "vkCmdEndRendering");
    if (!r->cmd_end_rendering)   r->cmd_end_rendering = (PFN_vkCmdEndRendering)gdpa(r->device, "vkCmdEndRenderingKHR");

    if (!get_queue || !r->get_buf_bda || !r->cmd_barrier2 || !r->cmd_begin_rendering ||
        !r->cmd_end_rendering || !r->cmd_draw_indexed_indirect_count) {
        return -9;
    }
    get_queue(r->device, chosen_q, 0u, &r->queue);
    return 0;
}

int32_t malphas_vk_device_init_common(
    MalphasVkRenderer* r, MalphasVkCaps* caps, PFN_vkGetInstanceProcAddr gipa
) {
    PFN_vkGetPhysicalDeviceQueueFamilyProperties get_qfp =
        (PFN_vkGetPhysicalDeviceQueueFamilyProperties)gipa(r->instance, "vkGetPhysicalDeviceQueueFamilyProperties");
    PFN_vkGetPhysicalDeviceSurfaceSupportKHR get_surf_sup =
        (PFN_vkGetPhysicalDeviceSurfaceSupportKHR)gipa(r->instance, "vkGetPhysicalDeviceSurfaceSupportKHR");
    PFN_vkGetPhysicalDeviceMemoryProperties get_mp =
        (PFN_vkGetPhysicalDeviceMemoryProperties)gipa(r->instance, "vkGetPhysicalDeviceMemoryProperties");
    PFN_vkGetPhysicalDeviceProperties get_props =
        (PFN_vkGetPhysicalDeviceProperties)gipa(r->instance, "vkGetPhysicalDeviceProperties");
    PFN_vkCreateDevice create_dev = (PFN_vkCreateDevice)gipa(r->instance, "vkCreateDevice");
    PFN_vkGetDeviceProcAddr gdpa  = (PFN_vkGetDeviceProcAddr)gipa(r->instance, "vkGetDeviceProcAddr");

    r->destroy_surface = (PFN_vkDestroySurfaceKHR)gipa(r->instance, "vkDestroySurfaceKHR");
    r->get_surf_caps   = (PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR)gipa(r->instance, "vkGetPhysicalDeviceSurfaceCapabilitiesKHR");
    r->get_surf_fmts   = (PFN_vkGetPhysicalDeviceSurfaceFormatsKHR)gipa(r->instance, "vkGetPhysicalDeviceSurfaceFormatsKHR");
    if (!get_qfp || !get_mp || !create_dev || !gdpa) return -4;
    if (!r->headless && (!get_surf_sup || !r->destroy_surface || !r->get_surf_caps || !r->get_surf_fmts)) return -4;

    uint32_t qcount = 0u;
    get_qfp(r->phys, &qcount, NULL);
    VkQueueFamilyProperties qfps[16];
    if (qcount > 16u) qcount = 16u;
    get_qfp(r->phys, &qcount, qfps);

    uint32_t chosen_q = UINT32_MAX;
    for (uint32_t i = 0; i < qcount; ++i) {
        VkBool32 present_ok = r->headless ? VK_TRUE : VK_FALSE;
        if (!r->headless) get_surf_sup(r->phys, i, r->surface, &present_ok);
        if ((qfps[i].queueFlags & 0x1u) && present_ok) { chosen_q = i; break; }
    }
    if (chosen_q == UINT32_MAX) return -6;
    r->queue_family = chosen_q;
    get_mp(r->phys, &r->mem_props);
    r->timestamp_period_ns  = 1.0f;
    r->timestamps_supported = (qfps[chosen_q].timestampValidBits >= 32u) ? 1u : 0u;
    if (get_props) {
        VkPhysicalDeviceProperties pdp;
        memset(&pdp, 0, sizeof(pdp));
        get_props(r->phys, &pdp);
        float ts_ns = 0.0f;
        memcpy(&ts_ns, ((const uint8_t*)&pdp) + 720u, sizeof(float));
        if (ts_ns > 0.0f) r->timestamp_period_ns = ts_ns;
        else r->timestamps_supported = 0u;
    }

    uint64_t vram = 0ULL;
    for (uint32_t i = 0; i < r->mem_props.memoryHeapCount; ++i) {
        if (r->mem_props.memoryHeaps[i].flags & 0x1u) vram += r->mem_props.memoryHeaps[i].size;
    }
    if (caps) caps->vram_bytes = vram;

    float qprio = 1.0f;
    VkDeviceQueueCreateInfo dqci;
    memset(&dqci, 0, sizeof(dqci));
    dqci.sType            = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    dqci.queueFamilyIndex = chosen_q;
    dqci.queueCount       = 1u;
    dqci.pQueuePriorities = &qprio;

    VkPhysicalDeviceVulkan13Features f13;
    memset(&f13, 0, sizeof(f13));
    f13.sType      = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES;
    f13.fields[9]  = VK_TRUE; /* synchronization2 */
    f13.fields[12] = VK_TRUE; /* dynamicRendering */

    /* Probe hardware VK_KHR_acceleration_structure + VK_KHR_ray_query (Tier 1) */
    uint32_t want_rt = (caps && caps->hw_ray_query != 0u && getenv("MALPHAS_DISABLE_RT") == NULL) ? 1u : 0u;
    if (want_rt) {
        PFN_vkEnumerateDeviceExtensionProperties enum_dexts =
            (PFN_vkEnumerateDeviceExtensionProperties)gipa(r->instance, "vkEnumerateDeviceExtensionProperties");
        uint32_t cnt = 0u, h_as = 0u, h_rq = 0u, h_dh = 0u;
        if (enum_dexts && enum_dexts(r->phys, NULL, &cnt, NULL) == VK_SUCCESS && cnt > 0u) {
            VkExtensionProperties* exts = (VkExtensionProperties*)malloc((size_t)cnt * sizeof(VkExtensionProperties));
            if (exts) {
                if (enum_dexts(r->phys, NULL, &cnt, exts) == VK_SUCCESS) {
                    for (uint32_t i = 0u; i < cnt; ++i) {
                        if (strcmp(exts[i].extensionName, "VK_KHR_acceleration_structure") == 0) h_as = 1u;
                        else if (strcmp(exts[i].extensionName, "VK_KHR_ray_query") == 0) h_rq = 1u;
                        else if (strcmp(exts[i].extensionName, "VK_KHR_deferred_host_operations") == 0) h_dh = 1u;
                    }
                }
                free(exts);
            }
        }
        want_rt = (h_as && h_rq && h_dh) ? 1u : 0u;
    }

    VkPhysicalDeviceRayQueryFeaturesKHR f_rq;
    memset(&f_rq, 0, sizeof(f_rq));
    f_rq.sType    = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_QUERY_FEATURES_KHR;
    f_rq.rayQuery = VK_TRUE;

    VkPhysicalDeviceAccelerationStructureFeaturesKHR f_as;
    memset(&f_as, 0, sizeof(f_as));
    f_as.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR;
    f_as.pNext = &f_rq;
    f_as.accelerationStructure = VK_TRUE;
    f_as.descriptorBindingAccelerationStructureUpdateAfterBind = VK_TRUE;
    if (want_rt) {
        f13.pNext = &f_as;
        r->rt_enabled = 1u;
    }

    VkPhysicalDeviceVulkan12Features f12;
    memset(&f12, 0, sizeof(f12));
    f12.sType      = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
    f12.pNext      = &f13;
    f12.fields[1]  = VK_TRUE; /* drawIndirectCount */
    f12.fields[9]  = VK_TRUE; /* descriptorIndexing */
    f12.fields[14] = VK_TRUE; /* shaderSampledImageArrayNonUniformIndexing */
    f12.fields[16] = VK_TRUE; /* shaderStorageImageArrayNonUniformIndexing */
    f12.fields[21] = VK_TRUE; /* descriptorBindingSampledImageUpdateAfterBind */
    f12.fields[22] = VK_TRUE; /* descriptorBindingStorageImageUpdateAfterBind */
    f12.fields[26] = VK_TRUE; /* descriptorBindingUpdateUnusedWhilePending */
    f12.fields[27] = VK_TRUE; /* descriptorBindingPartiallyBound */
    f12.fields[29] = VK_TRUE; /* runtimeDescriptorArray */
    f12.fields[31] = VK_TRUE; /* scalarBlockLayout */
    f12.fields[38] = VK_TRUE; /* bufferDeviceAddress */

    VkPhysicalDeviceVulkan11Features f11;
    memset(&f11, 0, sizeof(f11));
    f11.sType      = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES;
    f11.pNext      = &f12;
    f11.fields[11] = VK_TRUE; /* shaderDrawParameters (BaseInstance/BaseVertex) */

    uint32_t supp_f10[55];
    uint32_t want_f10[55];
    memset(supp_f10, 0, sizeof(supp_f10));
    memset(want_f10, 0, sizeof(want_f10));
    typedef void (*PFN_vkGetPhysicalDeviceFeaturesLocal)(VkPhysicalDevice, void*);
    PFN_vkGetPhysicalDeviceFeaturesLocal get_f10 = NULL;
    {
        PFN_vkVoidFunction vf = gipa(r->instance, "vkGetPhysicalDeviceFeatures");
        memcpy(&get_f10, &vf, sizeof(get_f10));
    }
    if (get_f10) {
        get_f10(r->phys, supp_f10);
        if (supp_f10[26]) want_f10[26] = VK_TRUE; /* textureCompressionASTC_LDR */
        if (supp_f10[27]) want_f10[27] = VK_TRUE; /* textureCompressionBC (BC7) */
        if (supp_f10[51]) want_f10[51] = VK_TRUE; /* shaderInt64 */
    }

    const char* dev_exts[4];
    uint32_t dev_ext_cnt = 0u;
    if (!r->headless) dev_exts[dev_ext_cnt++] = "VK_KHR_swapchain";
    if (r->rt_enabled) {
        dev_exts[dev_ext_cnt++] = "VK_KHR_acceleration_structure";
        dev_exts[dev_ext_cnt++] = "VK_KHR_ray_query";
        dev_exts[dev_ext_cnt++] = "VK_KHR_deferred_host_operations";
    }
    VkDeviceCreateInfo dci;
    memset(&dci, 0, sizeof(dci));
    dci.sType                   = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    dci.pNext                   = &f11;
    dci.queueCreateInfoCount    = 1u;
    dci.pQueueCreateInfos       = &dqci;
    dci.enabledExtensionCount   = dev_ext_cnt;
    dci.ppEnabledExtensionNames = dev_ext_cnt ? dev_exts : NULL;
    dci.pEnabledFeatures        = get_f10 ? want_f10 : NULL;

    if (create_dev(r->phys, &dci, NULL, &r->device) != VK_SUCCESS || !r->device) return -7;

    int32_t rc = load_device_dispatch(r, gdpa, chosen_q);
    if (rc != 0) return rc;
    if (r->rt_enabled) (void)malphas_vk_rt_load_dispatch(r, gdpa);

    MalphasVkMemBackend vram_be = { vk_vram_alloc_cb, vk_vram_free_cb, vk_vram_map_cb, vk_vram_unmap_cb, r };
    if (malphas_vram_init(&r->vram, &vram_be, MALPHAS_VRAM_DEFAULT_DEVICE_BLOCK, MALPHAS_VRAM_DEFAULT_HOST_BLOCK) != 0) {
        return -9;
    }

    VkCommandPoolCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType            = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
    cpci.flags            = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
    cpci.queueFamilyIndex = chosen_q;

    VkSemaphoreCreateInfo smi = { VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, NULL, 0u, 0u };
    VkFenceCreateInfo     fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, VK_FENCE_CREATE_SIGNALED_BIT, 0u };
    VkQueryPoolCreateInfo qpi = {
        VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO, NULL, 0u, VK_QUERY_TYPE_TIMESTAMP, MALPHAS_RG_TIMESTAMP_MAX, 0u
    };

    for (uint32_t i = 0; i < FRAMES_IN_FLIGHT; ++i) {
        if (r->create_cmd_pool(r->device, &cpci, NULL, &r->cmd_pool[i]) != VK_SUCCESS) return -10;
        VkCommandBufferAllocateInfo cbai;
        memset(&cbai, 0, sizeof(cbai));
        cbai.sType              = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        cbai.commandPool        = r->cmd_pool[i];
        cbai.level              = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        cbai.commandBufferCount = 1u;
        if (r->alloc_cmd_bufs(r->device, &cbai, &r->cmd_buf[i]) != VK_SUCCESS) return -11;
        if (r->create_semaphore(r->device, &smi, NULL, &r->sem_acquire[i]) != VK_SUCCESS ||
            r->create_fence(r->device, &fci, NULL, &r->fence[i]) != VK_SUCCESS) {
            return -12;
        }
        if (r->timestamps_supported) {
            if (r->create_query_pool(r->device, &qpi, NULL, &r->timestamp_pool[i]) != VK_SUCCESS) {
                r->timestamps_supported = 0u;
            }
        }
    }
    return 0;
}

int32_t malphas_vk_device_init_xcb(
    MalphasVkRenderer* r, MalphasVkRuntime* rt, MalphasVkCaps* caps,
    void* xcb_conn, uint32_t xcb_window
) {
    PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(rt->loader_module);
    if (!gipa) return -2;

    r->rt       = rt;
    r->instance = rt->vk_instance;
    r->phys     = rt->vk_physical_device;
    r->destroy_surface = (PFN_vkDestroySurfaceKHR)gipa(r->instance, "vkDestroySurfaceKHR");

    PFN_vkCreateXcbSurfaceKHR create_xcb = (PFN_vkCreateXcbSurfaceKHR)gipa(r->instance, "vkCreateXcbSurfaceKHR");
    if (!create_xcb) return -4;

    VkXcbSurfaceCreateInfoKHR xsci;
    memset(&xsci, 0, sizeof(xsci));
    xsci.sType      = VK_STRUCTURE_TYPE_XCB_SURFACE_CREATE_INFO_KHR;
    xsci.connection = xcb_conn;
    xsci.window     = xcb_window;
    if (create_xcb(r->instance, &xsci, NULL, &r->surface) != VK_SUCCESS) return -5;
    return malphas_vk_device_init_common(r, caps, gipa);
}

int32_t malphas_vk_device_init_wayland(
    MalphasVkRenderer* r, MalphasVkRuntime* rt, MalphasVkCaps* caps,
    void* wl_display, void* wl_surface
) {
    PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(rt->loader_module);
    if (!gipa) return -2;

    r->rt       = rt;
    r->instance = rt->vk_instance;
    r->phys     = rt->vk_physical_device;
    r->destroy_surface = (PFN_vkDestroySurfaceKHR)gipa(r->instance, "vkDestroySurfaceKHR");

    PFN_vkCreateWaylandSurfaceKHR create_wl =
        (PFN_vkCreateWaylandSurfaceKHR)gipa(r->instance, "vkCreateWaylandSurfaceKHR");
    if (!create_wl) return -4;

    VkWaylandSurfaceCreateInfoKHR wsci;
    memset(&wsci, 0, sizeof(wsci));
    wsci.sType   = VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR;
    wsci.display = wl_display;
    wsci.surface = wl_surface;
    if (create_wl(r->instance, &wsci, NULL, &r->surface) != VK_SUCCESS) return -5;
    return malphas_vk_device_init_common(r, caps, gipa);
}

int32_t malphas_vk_device_init_headless(MalphasVkRenderer* r, MalphasVkRuntime* rt, MalphasVkCaps* caps) {
    PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(rt->loader_module);
    if (!gipa) return -2;
    r->rt = rt; r->instance = rt->vk_instance; r->phys = rt->vk_physical_device; r->headless = 1u;
    return malphas_vk_device_init_common(r, caps, gipa);
}

int32_t malphas_vk_alloc_renderer_buffers(MalphasVkRenderer* r, MalphasVkCaps* caps) {
    r->mesh_vcounts   = (uint32_t*)calloc(MAX_MESH_ASSETS, sizeof(uint32_t));
    r->mesh_bounds    = (GpuMeshBounds32*)calloc(MAX_MESH_ASSETS, sizeof(GpuMeshBounds32));
    r->rt_blas        = (VkAccelerationStructureKHR*)calloc(MALPHAS_RT_MAX_BLAS, sizeof(VkAccelerationStructureKHR));
    r->rt_blas_bda    = (uint64_t*)calloc(MALPHAS_RT_MAX_BLAS, sizeof(uint64_t));
    r->buf_rt_blas    = (BdaBuffer*)calloc(MALPHAS_RT_MAX_BLAS, sizeof(BdaBuffer));
    r->pbr_tex_images = (VkImage*)calloc(MALPHAS_MAX_PBR_TEXTURES, sizeof(VkImage));
    r->pbr_tex_allocs = (MalphasVramAlloc*)calloc(MALPHAS_MAX_PBR_TEXTURES, sizeof(MalphasVramAlloc));
    r->pbr_tex_views  = (VkImageView*)calloc(MALPHAS_MAX_PBR_TEXTURES, sizeof(VkImageView));
    r->pbr_tex_slots  = (uint32_t*)calloc(MALPHAS_MAX_PBR_TEXTURES, sizeof(uint32_t));
    if (!r->mesh_vcounts || !r->mesh_bounds || !r->rt_blas || !r->rt_blas_bda || !r->buf_rt_blas ||
        !r->pbr_tex_images || !r->pbr_tex_allocs || !r->pbr_tex_views || !r->pbr_tex_slots) return -15;
    const VkFlags ssbo       = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags ssbo_clr   = ssbo | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const VkFlags ind_usage  = ssbo_clr | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT;
    const VkFlags dev_local  = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags host_vis   = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkFlags host_rebar = dev_local | host_vis;
    const VkFlags host_read  = host_vis | VK_MEMORY_PROPERTY_HOST_CACHED_BIT;

    if (malphas_vk_create_bda_buffer_ex(r, sizeof(GpuMeshAsset) * MAX_MESH_ASSETS, ssbo, host_rebar, host_vis, 1u, &r->buf_mesh_assets) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizeof(GpuInstanceXform) * MAX_SCENE_INSTANCES, ssbo_clr, dev_local, dev_local, 0u, &r->buf_inst_xform) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizeof(GpuInstanceMeta) * MAX_SCENE_INSTANCES, ssbo_clr, dev_local, dev_local, 0u, &r->buf_inst_meta) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizeof(DirtyWorldAabb) * DIRTY_AABB_CAPACITY, ssbo_clr, dev_local, dev_local, 0u, &r->buf_dirty_aabbs) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizeof(MalphasLightGuideCell) * GUIDE_BUFFER_CAP, ssbo_clr, dev_local, dev_local, 0u, &r->buf_guides) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizeof(VkDrawIndexedIndirectCommand) * MAX_SCENE_INSTANCES, ind_usage, dev_local, dev_local, 0u, &r->buf_indirect_p1) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizeof(VkDrawIndexedIndirectCommand) * MAX_SCENE_INSTANCES, ind_usage, dev_local, dev_local, 0u, &r->buf_indirect_p2) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizeof(uint32_t) * MAX_SCENE_INSTANCES, ssbo_clr, dev_local, dev_local, 0u, &r->buf_vis_flags) != 0) {
        return -15;
    }

    for (uint32_t i = 0; i < FRAMES_IN_FLIGHT; ++i) {
        if (malphas_vk_create_bda_buffer_ex(r, sizeof(CameraDataGPU), ssbo, host_vis, host_vis, 1u, &r->buf_camera[i]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, sizeof(MalphasUIPrimitive) * UI_BUFFER_CAPACITY, ssbo, host_vis, host_vis, 1u, &r->buf_ui[i]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, sizeof(DirtyXformPacket) * UPLOAD_RING_CAPACITY, ssbo, host_rebar, host_vis, 1u, &r->buf_upload_ring[i]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, 64u, ssbo, host_read, host_vis, 1u, &r->buf_pick[i]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, sizeof(SiriusGlobalsGPU), ssbo, host_vis, host_vis, 1u, &r->buf_sirius_globals[i]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, sizeof(MalphasLightGuideCell) * GUIDE_READBACK_CAP, ssbo, host_read, host_vis, 1u, &r->buf_guide_readback[i]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, 64u, ind_usage, host_read, host_vis, 1u, &r->buf_draw_counts[i]) != 0) {
            return -15;
        }
    }

    r->instance_capacity = MAX_SCENE_INSTANCES;
    if (caps) {
        caps->bda_ui_primitives = r->buf_ui[0].bda;
        caps->bda_light_guides  = r->buf_guides.bda;
        caps->max_gpu_instances = r->instance_capacity;
    }
    return 0;
}

void malphas_vk_destroy_renderer_buffers(MalphasVkRenderer* r) {
    malphas_vk_rt_destroy(r);
    malphas_vk_swarm_destroy(r);
    malphas_vk_mesh_pool_destroy(r);
    malphas_vk_destroy_bda_buffer(r, &r->buf_mesh_assets);
    malphas_vk_destroy_bda_buffer(r, &r->buf_inst_xform);
    malphas_vk_destroy_bda_buffer(r, &r->buf_inst_meta);
    malphas_vk_destroy_bda_buffer(r, &r->buf_dirty_aabbs);
    malphas_vk_destroy_bda_buffer(r, &r->buf_guides);
    malphas_vk_destroy_bda_buffer(r, &r->buf_indirect_p1);
    malphas_vk_destroy_bda_buffer(r, &r->buf_indirect_p2);
    malphas_vk_destroy_bda_buffer(r, &r->buf_vis_flags);
    for (uint32_t i = 0; i < FRAMES_IN_FLIGHT; ++i) {
        malphas_vk_destroy_bda_buffer(r, &r->buf_camera[i]);
        malphas_vk_destroy_bda_buffer(r, &r->buf_ui[i]);
        malphas_vk_destroy_bda_buffer(r, &r->buf_upload_ring[i]);
        malphas_vk_destroy_bda_buffer(r, &r->buf_pick[i]);
        malphas_vk_destroy_bda_buffer(r, &r->buf_sirius_globals[i]);
        malphas_vk_destroy_bda_buffer(r, &r->buf_guide_readback[i]);
        malphas_vk_destroy_bda_buffer(r, &r->buf_draw_counts[i]);
    }
    free(r->mesh_vcounts);   r->mesh_vcounts   = NULL;
    free(r->mesh_bounds);    r->mesh_bounds    = NULL;
    free(r->pak_insts);      r->pak_insts      = NULL;
    free(r->rt_blas);        r->rt_blas        = NULL;
    free(r->rt_blas_bda);    r->rt_blas_bda    = NULL;
    free(r->buf_rt_blas);    r->buf_rt_blas    = NULL;
    free(r->pbr_tex_images); r->pbr_tex_images = NULL;
    free(r->pbr_tex_allocs); r->pbr_tex_allocs = NULL;
    free(r->pbr_tex_views);  r->pbr_tex_views  = NULL;
    free(r->pbr_tex_slots);  r->pbr_tex_slots  = NULL;
}

void malphas_vk_destroy_sync_and_cmds(MalphasVkRenderer* r) {
    for (uint32_t i = 0; i < FRAMES_IN_FLIGHT; ++i) {
        if (r->timestamp_pool[i]) { r->destroy_query_pool(r->device, r->timestamp_pool[i], NULL); r->timestamp_pool[i] = 0; }
        if (r->fence[i])          { r->destroy_fence(r->device, r->fence[i], NULL); r->fence[i] = 0; }
        if (r->sem_acquire[i])    { r->destroy_semaphore(r->device, r->sem_acquire[i], NULL); r->sem_acquire[i] = 0; }
        if (r->cmd_pool[i])       { r->destroy_cmd_pool(r->device, r->cmd_pool[i], NULL); r->cmd_pool[i] = 0; }
    }
}

#else

typedef int malphas_vk_device_nonempty_tu;

#endif /* !__APPLE__ && !__ANDROID__ */
