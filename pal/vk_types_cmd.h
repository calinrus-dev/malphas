#ifndef MALPHAS_VK_TYPES_CMD_H
#define MALPHAS_VK_TYPES_CMD_H

#include "vk_types.h"

/* Command submission, descriptors, synchronization2 barriers, queries, and WSI surface types. */

typedef struct VkSemaphoreCreateInfo { int32_t sType; const void* pNext; VkFlags flags; uint32_t pad0; } VkSemaphoreCreateInfo;
typedef struct VkFenceCreateInfo     { int32_t sType; const void* pNext; VkFlags flags; uint32_t pad0; } VkFenceCreateInfo;

typedef struct VkSubmitInfo {
    int32_t                sType;
    const void*            pNext;
    uint32_t               waitSemaphoreCount;
    const VkSemaphore*     pWaitSemaphores;
    const VkFlags*         pWaitDstStageMask;
    uint32_t               commandBufferCount;
    const VkCommandBuffer* pCommandBuffers;
    uint32_t               signalSemaphoreCount;
    const VkSemaphore*     pSignalSemaphores;
} VkSubmitInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkSubmitInfo) == 72, "VkSubmitInfo size");

typedef struct VkPresentInfoKHR {
    int32_t               sType;
    const void*           pNext;
    uint32_t              waitSemaphoreCount;
    const VkSemaphore*    pWaitSemaphores;
    uint32_t              swapchainCount;
    const VkSwapchainKHR* pSwapchains;
    const uint32_t*       pImageIndices;
    VkResult*             pResults;
} VkPresentInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkPresentInfoKHR) == 64, "VkPresentInfoKHR size");

typedef struct VkShaderModuleCreateInfo {
    int32_t         sType;
    const void*     pNext;
    VkFlags         flags;
    size_t          codeSize;
    const uint32_t* pCode;
} VkShaderModuleCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkShaderModuleCreateInfo) == 40, "VkShaderModuleCreateInfo size");

typedef struct VkDescriptorSetLayoutBinding {
    uint32_t    binding;
    uint32_t    descriptorType;
    uint32_t    descriptorCount;
    VkFlags     stageFlags;
    const void* pImmutableSamplers;
} VkDescriptorSetLayoutBinding;

typedef struct VkDescriptorSetLayoutCreateInfo {
    int32_t                             sType;
    const void*                         pNext;
    VkFlags                             flags;
    uint32_t                            bindingCount;
    const VkDescriptorSetLayoutBinding* pBindings;
} VkDescriptorSetLayoutCreateInfo;

typedef struct VkDescriptorPoolSize { uint32_t type; uint32_t descriptorCount; } VkDescriptorPoolSize;
typedef struct VkDescriptorPoolCreateInfo {
    int32_t                     sType;
    const void*                 pNext;
    VkFlags                     flags;
    uint32_t                    maxSets;
    uint32_t                    poolSizeCount;
    const VkDescriptorPoolSize* pPoolSizes;
} VkDescriptorPoolCreateInfo;

typedef struct VkDescriptorSetAllocateInfo {
    int32_t                      sType;
    const void*                  pNext;
    VkDescriptorPool             descriptorPool;
    uint32_t                     descriptorSetCount;
    const VkDescriptorSetLayout* pSetLayouts;
} VkDescriptorSetAllocateInfo;

typedef struct VkDescriptorImageInfo {
    VkHandle64  sampler;
    VkImageView imageView;
    uint32_t    imageLayout;
    uint32_t    pad0;
} VkDescriptorImageInfo;

typedef struct VkWriteDescriptorSet {
    int32_t                      sType;
    const void*                  pNext;
    VkDescriptorSet              dstSet;
    uint32_t                     dstBinding;
    uint32_t                     dstArrayElement;
    uint32_t                     descriptorCount;
    uint32_t                     descriptorType;
    const VkDescriptorImageInfo* pImageInfo;
    const void*                  pBufferInfo;
    const void*                  pTexelBufferView;
} VkWriteDescriptorSet;
MALPHAS_STATIC_ASSERT(sizeof(VkWriteDescriptorSet) == 64, "VkWriteDescriptorSet size");

typedef struct VkMemoryBarrier2 {
    int32_t     sType;
    const void* pNext;
    VkFlags64   srcStageMask;
    VkFlags64   srcAccessMask;
    VkFlags64   dstStageMask;
    VkFlags64   dstAccessMask;
} VkMemoryBarrier2;
MALPHAS_STATIC_ASSERT(sizeof(VkMemoryBarrier2) == 48, "MemoryBarrier2 size");

typedef struct VkImageMemoryBarrier2 {
    int32_t                 sType;
    const void*             pNext;
    VkFlags64               srcStageMask;
    VkFlags64               srcAccessMask;
    VkFlags64               dstStageMask;
    VkFlags64               dstAccessMask;
    uint32_t                oldLayout;
    uint32_t                newLayout;
    uint32_t                srcQueueFamilyIndex;
    uint32_t                dstQueueFamilyIndex;
    VkImage                 image;
    VkImageSubresourceRange subresourceRange;
    uint32_t                pad0;
} VkImageMemoryBarrier2;
MALPHAS_STATIC_ASSERT(sizeof(VkImageMemoryBarrier2) == 96, "ImageMemoryBarrier2 size");

typedef struct VkDependencyInfo {
    int32_t                      sType;
    const void*                  pNext;
    VkFlags                      dependencyFlags;
    uint32_t                     memoryBarrierCount;
    const void*                  pMemoryBarriers;
    uint32_t                     bufferMemoryBarrierCount;
    const void*                  pBufferMemoryBarriers;
    uint32_t                     imageMemoryBarrierCount;
    const VkImageMemoryBarrier2* pImageMemoryBarriers;
} VkDependencyInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkDependencyInfo) == 64, "DependencyInfo size");

typedef struct VkImageSubresourceLayers {
    VkFlags  aspectMask;
    uint32_t mipLevel;
    uint32_t baseArrayLayer;
    uint32_t layerCount;
} VkImageSubresourceLayers;

typedef struct VkBufferImageCopy {
    VkDeviceSize             bufferOffset;
    uint32_t                 bufferRowLength;
    uint32_t                 bufferImageHeight;
    VkImageSubresourceLayers imageSubresource;
    VkOffset3D               imageOffset;
    VkExtent3D               imageExtent;
} VkBufferImageCopy;
MALPHAS_STATIC_ASSERT(sizeof(VkBufferImageCopy) == 56, "BufferImageCopy size");

typedef struct VkImageBlit {
    VkImageSubresourceLayers srcSubresource;
    VkOffset3D               srcOffsets[2];
    VkImageSubresourceLayers dstSubresource;
    VkOffset3D               dstOffsets[2];
} VkImageBlit;
MALPHAS_STATIC_ASSERT(sizeof(VkImageBlit) == 80, "ImageBlit size");

typedef struct VkDescriptorSetLayoutBindingFlagsCreateInfo {
    int32_t        sType;
    const void*    pNext;
    uint32_t       bindingCount;
    const VkFlags* pBindingFlags;
} VkDescriptorSetLayoutBindingFlagsCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkDescriptorSetLayoutBindingFlagsCreateInfo) == 32, "BindingFlagsCreateInfo size");

typedef struct VkQueryPoolCreateInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    uint32_t    queryType;
    uint32_t    queryCount;
    VkFlags     pipelineStatistics;
} VkQueryPoolCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkQueryPoolCreateInfo) == 32, "QueryPoolCreateInfo size");

typedef struct VkDrawIndirectCommand {
    uint32_t vertexCount;
    uint32_t instanceCount;
    uint32_t firstVertex;
    uint32_t firstInstance;
} VkDrawIndirectCommand;
MALPHAS_STATIC_ASSERT(sizeof(VkDrawIndirectCommand) == 16, "DrawIndirectCommand size");

typedef struct VkDrawIndexedIndirectCommand {
    uint32_t indexCount;
    uint32_t instanceCount;
    uint32_t firstIndex;
    int32_t  vertexOffset;
    uint32_t firstInstance;
} VkDrawIndexedIndirectCommand;
MALPHAS_STATIC_ASSERT(sizeof(VkDrawIndexedIndirectCommand) == 20, "DrawIndexedIndirectCommand size");

typedef struct VkWin32SurfaceCreateInfoKHR {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    void*       hinstance;
    void*       hwnd;
} VkWin32SurfaceCreateInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkWin32SurfaceCreateInfoKHR) == 40 || sizeof(void*) != 8, "Win32SurfaceCreateInfo size");

typedef VkResult (VK_CALL *PFN_vkCreateWin32SurfaceKHR)(
    VkInstance, const VkWin32SurfaceCreateInfoKHR*, const void*, VkSurfaceKHR*
);

typedef struct VkAndroidSurfaceCreateInfoKHR {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    void*       window;
} VkAndroidSurfaceCreateInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAndroidSurfaceCreateInfoKHR) == 32 || sizeof(void*) != 8, "AndroidSurfaceCreateInfo size");

typedef VkResult (VK_CALL *PFN_vkCreateAndroidSurfaceKHR)(
    VkInstance, const VkAndroidSurfaceCreateInfoKHR*, const void*, VkSurfaceKHR*
);

typedef struct VkMetalSurfaceCreateInfoEXT {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    const void* pLayer;
} VkMetalSurfaceCreateInfoEXT;
MALPHAS_STATIC_ASSERT(sizeof(VkMetalSurfaceCreateInfoEXT) == 32 || sizeof(void*) != 8, "MetalSurfaceCreateInfo size");

typedef VkResult (VK_CALL *PFN_vkCreateMetalSurfaceEXT)(
    VkInstance, const VkMetalSurfaceCreateInfoEXT*, const void*, VkSurfaceKHR*
);

#endif /* MALPHAS_VK_TYPES_CMD_H */
