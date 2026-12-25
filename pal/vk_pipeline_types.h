#ifndef MALPHAS_VK_PIPELINE_TYPES_H
#define MALPHAS_VK_PIPELINE_TYPES_H

/*
 * Internal Vulkan 1.3 pipeline, dynamic rendering, and instance/device
 * dispatch function pointer typedefs shared across pal/vk_*.c.
 */
#include "vk_types.h"

typedef struct VkPushConstantRange { VkFlags stageFlags; uint32_t offset; uint32_t size; } VkPushConstantRange;

typedef struct VkPipelineLayoutCreateInfo {
    int32_t                      sType;
    const void*                  pNext;
    VkFlags                      flags;
    uint32_t                     setLayoutCount;
    const VkDescriptorSetLayout* pSetLayouts;
    uint32_t                     pushConstantRangeCount;
    const VkPushConstantRange*   pPushConstantRanges;
} VkPipelineLayoutCreateInfo;

typedef struct VkPipelineShaderStageCreateInfo {
    int32_t        sType;
    const void*    pNext;
    VkFlags        flags;
    VkFlags        stage;
    VkShaderModule module;
    const char*    pName;
    const void*    pSpecializationInfo;
} VkPipelineShaderStageCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkPipelineShaderStageCreateInfo) == 48, "ShaderStage size");

typedef struct VkPipelineVertexInputStateCreateInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    uint32_t    vertexBindingDescriptionCount;
    const void* pVertexBindingDescriptions;
    uint32_t    vertexAttributeDescriptionCount;
    const void* pVertexAttributeDescriptions;
} VkPipelineVertexInputStateCreateInfo;

typedef struct VkPipelineInputAssemblyStateCreateInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    uint32_t    topology;
    VkBool32    primitiveRestartEnable;
    uint32_t    pad0;
} VkPipelineInputAssemblyStateCreateInfo;

typedef struct VkPipelineViewportStateCreateInfo {
    int32_t           sType;
    const void*       pNext;
    VkFlags           flags;
    uint32_t          viewportCount;
    const VkViewport* pViewports;
    uint32_t          scissorCount;
    const VkRect2D*   pScissors;
} VkPipelineViewportStateCreateInfo;

typedef struct VkPipelineRasterizationStateCreateInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    VkBool32    depthClampEnable;
    VkBool32    rasterizerDiscardEnable;
    uint32_t    polygonMode;
    VkFlags     cullMode;
    uint32_t    frontFace;
    VkBool32    depthBiasEnable;
    float       depthBiasConstantFactor;
    float       depthBiasClamp;
    float       depthBiasSlopeFactor;
    float       lineWidth;
} VkPipelineRasterizationStateCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkPipelineRasterizationStateCreateInfo) == 64, "Rasterization size");

typedef struct VkPipelineMultisampleStateCreateInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    uint32_t    rasterizationSamples;
    VkBool32    sampleShadingEnable;
    float       minSampleShading;
    const void* pSampleMask;
    VkBool32    alphaToCoverageEnable;
    VkBool32    alphaToOneEnable;
} VkPipelineMultisampleStateCreateInfo;

typedef struct VkStencilOpState { uint32_t v[7]; } VkStencilOpState;
typedef struct VkPipelineDepthStencilStateCreateInfo {
    int32_t          sType;
    const void*      pNext;
    VkFlags          flags;
    VkBool32         depthTestEnable;
    VkBool32         depthWriteEnable;
    uint32_t         depthCompareOp;
    VkBool32         depthBoundsTestEnable;
    VkBool32         stencilTestEnable;
    VkStencilOpState front;
    VkStencilOpState back;
    float            minDepthBounds;
    float            maxDepthBounds;
} VkPipelineDepthStencilStateCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkPipelineDepthStencilStateCreateInfo) == 104, "DepthStencil size");

typedef struct VkPipelineColorBlendAttachmentState {
    VkBool32 blendEnable;
    uint32_t srcColorBlendFactor;
    uint32_t dstColorBlendFactor;
    uint32_t colorBlendOp;
    uint32_t srcAlphaBlendFactor;
    uint32_t dstAlphaBlendFactor;
    uint32_t alphaBlendOp;
    VkFlags  colorWriteMask;
} VkPipelineColorBlendAttachmentState;

typedef struct VkPipelineColorBlendStateCreateInfo {
    int32_t                                    sType;
    const void*                                pNext;
    VkFlags                                    flags;
    VkBool32                                   logicOpEnable;
    uint32_t                                   logicOp;
    uint32_t                                   attachmentCount;
    const VkPipelineColorBlendAttachmentState* pAttachments;
    float                                      blendConstants[4];
} VkPipelineColorBlendStateCreateInfo;

typedef struct VkPipelineDynamicStateCreateInfo {
    int32_t         sType;
    const void*     pNext;
    VkFlags         flags;
    uint32_t        dynamicStateCount;
    const uint32_t* pDynamicStates;
} VkPipelineDynamicStateCreateInfo;

typedef struct VkPipelineRenderingCreateInfo {
    int32_t        sType;
    const void*    pNext;
    uint32_t       viewMask;
    uint32_t       colorAttachmentCount;
    const int32_t* pColorAttachmentFormats;
    int32_t        depthAttachmentFormat;
    int32_t        stencilAttachmentFormat;
} VkPipelineRenderingCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkPipelineRenderingCreateInfo) == 40, "PipelineRendering size");

typedef struct VkGraphicsPipelineCreateInfo {
    int32_t                                       sType;
    const void*                                   pNext;
    VkFlags                                       flags;
    uint32_t                                      stageCount;
    const VkPipelineShaderStageCreateInfo*        pStages;
    const VkPipelineVertexInputStateCreateInfo*   pVertexInputState;
    const VkPipelineInputAssemblyStateCreateInfo* pInputAssemblyState;
    const void*                                   pTessellationState;
    const VkPipelineViewportStateCreateInfo*      pViewportState;
    const VkPipelineRasterizationStateCreateInfo* pRasterizationState;
    const VkPipelineMultisampleStateCreateInfo*   pMultisampleState;
    const VkPipelineDepthStencilStateCreateInfo*  pDepthStencilState;
    const VkPipelineColorBlendStateCreateInfo*    pColorBlendState;
    const VkPipelineDynamicStateCreateInfo*       pDynamicState;
    VkPipelineLayout                              layout;
    VkRenderPass                                  renderPass;
    uint32_t                                      subpass;
    VkPipeline                                    basePipelineHandle;
    int32_t                                       basePipelineIndex;
} VkGraphicsPipelineCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkGraphicsPipelineCreateInfo) == 144, "GraphicsPipeline size");

typedef union VkClearColorValue {
    float    float32[4];
    int32_t  int32[4];
    uint32_t uint32[4];
} VkClearColorValue;

typedef struct VkClearDepthStencilValue { float depth; uint32_t stencil; } VkClearDepthStencilValue;
typedef union VkClearValue { VkClearColorValue color; VkClearDepthStencilValue depthStencil; } VkClearValue;

typedef struct VkRenderingAttachmentInfo {
    int32_t      sType;
    const void*  pNext;
    VkImageView  imageView;
    uint32_t     imageLayout;
    uint32_t     resolveMode;
    VkImageView  resolveImageView;
    uint32_t     resolveImageLayout;
    uint32_t     loadOp;
    uint32_t     storeOp;
    VkClearValue clearValue;
    uint32_t     pad0;
} VkRenderingAttachmentInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkRenderingAttachmentInfo) == 72, "RenderingAttachment size");

typedef struct VkRenderingInfo {
    int32_t                          sType;
    const void*                      pNext;
    VkFlags                          flags;
    VkRect2D                         renderArea;
    uint32_t                         layerCount;
    uint32_t                         viewMask;
    uint32_t                         colorAttachmentCount;
    const VkRenderingAttachmentInfo* pColorAttachments;
    const VkRenderingAttachmentInfo* pDepthAttachment;
    const VkRenderingAttachmentInfo* pStencilAttachment;
} VkRenderingInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkRenderingInfo) == 72, "RenderingInfo size");

typedef struct VkSpecializationMapEntry {
    uint32_t constantID;
    uint32_t offset;
    size_t   size;
} VkSpecializationMapEntry;
MALPHAS_STATIC_ASSERT(sizeof(VkSpecializationMapEntry) == 16, "SpecializationMapEntry size");

typedef struct VkSpecializationInfo {
    uint32_t                        mapEntryCount;
    uint32_t                        pad0;
    const VkSpecializationMapEntry* pMapEntries;
    size_t                          dataSize;
    const void*                     pData;
} VkSpecializationInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkSpecializationInfo) == 32, "SpecializationInfo size");

typedef struct VkComputePipelineCreateInfo {
    int32_t                         sType;
    const void*                     pNext;
    VkFlags                         flags;
    uint32_t                        pad0;
    VkPipelineShaderStageCreateInfo stage;
    VkPipelineLayout                layout;
    VkPipeline                      basePipelineHandle;
    int32_t                         basePipelineIndex;
    uint32_t                        pad1;
} VkComputePipelineCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkComputePipelineCreateInfo) == 96, "ComputePipelineCreateInfo size");

/* Vulkan instance and device dispatch function pointers */
typedef PFN_vkVoidFunction (VK_CALL *PFN_vkGetInstanceProcAddr)(VkInstance, const char*);
typedef PFN_vkVoidFunction (VK_CALL *PFN_vkGetDeviceProcAddr)(VkDevice, const char*);
typedef VkResult (VK_CALL *PFN_vkEnumerateInstanceVersion)(uint32_t*);
typedef VkResult (VK_CALL *PFN_vkEnumerateInstanceExtensionProperties)(const char*, uint32_t*, VkExtensionProperties*);
typedef VkResult (VK_CALL *PFN_vkCreateInstance)(const VkInstanceCreateInfo*, const void*, VkInstance*);
typedef void     (VK_CALL *PFN_vkDestroyInstance)(VkInstance, const void*);
typedef VkResult (VK_CALL *PFN_vkEnumeratePhysicalDevices)(VkInstance, uint32_t*, VkPhysicalDevice*);
typedef void     (VK_CALL *PFN_vkGetPhysicalDeviceProperties)(VkPhysicalDevice, VkPhysicalDeviceProperties*);
typedef void     (VK_CALL *PFN_vkGetPhysicalDeviceProperties2)(VkPhysicalDevice, VkPhysicalDeviceProperties2*);
typedef VkResult (VK_CALL *PFN_vkEnumerateDeviceExtensionProperties)(VkPhysicalDevice, const char*, uint32_t*, VkExtensionProperties*);
typedef VkResult (VK_CALL *PFN_vkCreateXcbSurfaceKHR)(VkInstance, const VkXcbSurfaceCreateInfoKHR*, const void*, VkSurfaceKHR*);
typedef VkResult (VK_CALL *PFN_vkCreateWaylandSurfaceKHR)(VkInstance, const VkWaylandSurfaceCreateInfoKHR*, const void*, VkSurfaceKHR*);
typedef void     (VK_CALL *PFN_vkDestroySurfaceKHR)(VkInstance, VkSurfaceKHR, const void*);
typedef void     (VK_CALL *PFN_vkGetPhysicalDeviceQueueFamilyProperties)(VkPhysicalDevice, uint32_t*, VkQueueFamilyProperties*);
typedef VkResult (VK_CALL *PFN_vkGetPhysicalDeviceSurfaceSupportKHR)(VkPhysicalDevice, uint32_t, VkSurfaceKHR, VkBool32*);
typedef VkResult (VK_CALL *PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR)(VkPhysicalDevice, VkSurfaceKHR, VkSurfaceCapabilitiesKHR*);
typedef VkResult (VK_CALL *PFN_vkGetPhysicalDeviceSurfaceFormatsKHR)(VkPhysicalDevice, VkSurfaceKHR, uint32_t*, VkSurfaceFormatKHR*);
typedef void     (VK_CALL *PFN_vkGetPhysicalDeviceMemoryProperties)(VkPhysicalDevice, VkPhysicalDeviceMemoryProperties*);
typedef VkResult (VK_CALL *PFN_vkCreateDevice)(VkPhysicalDevice, const VkDeviceCreateInfo*, const void*, VkDevice*);
typedef void     (VK_CALL *PFN_vkDestroyDevice)(VkDevice, const void*);
typedef void     (VK_CALL *PFN_vkGetDeviceQueue)(VkDevice, uint32_t, uint32_t, VkQueue*);
typedef VkResult (VK_CALL *PFN_vkDeviceWaitIdle)(VkDevice);
typedef VkResult (VK_CALL *PFN_vkCreateSwapchainKHR)(VkDevice, const VkSwapchainCreateInfoKHR*, const void*, VkSwapchainKHR*);
typedef void     (VK_CALL *PFN_vkDestroySwapchainKHR)(VkDevice, VkSwapchainKHR, const void*);
typedef VkResult (VK_CALL *PFN_vkGetSwapchainImagesKHR)(VkDevice, VkSwapchainKHR, uint32_t*, VkImage*);
typedef VkResult (VK_CALL *PFN_vkAcquireNextImageKHR)(VkDevice, VkSwapchainKHR, uint64_t, VkSemaphore, VkFence, uint32_t*);
typedef VkResult (VK_CALL *PFN_vkQueuePresentKHR)(VkQueue, const VkPresentInfoKHR*);
typedef VkResult (VK_CALL *PFN_vkCreateImage)(VkDevice, const VkImageCreateInfo*, const void*, VkImage*);
typedef void     (VK_CALL *PFN_vkDestroyImage)(VkDevice, VkImage, const void*);
typedef void     (VK_CALL *PFN_vkGetImageMemoryRequirements)(VkDevice, VkImage, VkMemoryRequirements*);
typedef VkResult (VK_CALL *PFN_vkBindImageMemory)(VkDevice, VkImage, VkDeviceMemory, VkDeviceSize);
typedef VkResult (VK_CALL *PFN_vkCreateImageView)(VkDevice, const VkImageViewCreateInfo*, const void*, VkImageView*);
typedef void     (VK_CALL *PFN_vkDestroyImageView)(VkDevice, VkImageView, const void*);
typedef VkResult (VK_CALL *PFN_vkCreateSampler)(VkDevice, const VkSamplerCreateInfo*, const void*, VkSampler*);
typedef void     (VK_CALL *PFN_vkDestroySampler)(VkDevice, VkSampler, const void*);
typedef VkResult (VK_CALL *PFN_vkCreateBuffer)(VkDevice, const VkBufferCreateInfo*, const void*, VkBuffer*);
typedef void     (VK_CALL *PFN_vkDestroyBuffer)(VkDevice, VkBuffer, const void*);
typedef void     (VK_CALL *PFN_vkGetBufferMemoryRequirements)(VkDevice, VkBuffer, VkMemoryRequirements*);
typedef VkResult (VK_CALL *PFN_vkBindBufferMemory)(VkDevice, VkBuffer, VkDeviceMemory, VkDeviceSize);
typedef VkDeviceAddress (VK_CALL *PFN_vkGetBufferDeviceAddress)(VkDevice, const VkBufferDeviceAddressInfo*);
typedef VkResult (VK_CALL *PFN_vkAllocateMemory)(VkDevice, const VkMemoryAllocateInfo*, const void*, VkDeviceMemory*);
typedef void     (VK_CALL *PFN_vkFreeMemory)(VkDevice, VkDeviceMemory, const void*);
typedef VkResult (VK_CALL *PFN_vkMapMemory)(VkDevice, VkDeviceMemory, VkDeviceSize, VkDeviceSize, VkFlags, void**);
typedef void     (VK_CALL *PFN_vkUnmapMemory)(VkDevice, VkDeviceMemory);
typedef VkResult (VK_CALL *PFN_vkCreateCommandPool)(VkDevice, const VkCommandPoolCreateInfo*, const void*, VkCommandPool*);
typedef void     (VK_CALL *PFN_vkDestroyCommandPool)(VkDevice, VkCommandPool, const void*);
typedef VkResult (VK_CALL *PFN_vkAllocateCommandBuffers)(VkDevice, const VkCommandBufferAllocateInfo*, VkCommandBuffer*);
typedef VkResult (VK_CALL *PFN_vkResetCommandBuffer)(VkCommandBuffer, VkFlags);
typedef VkResult (VK_CALL *PFN_vkBeginCommandBuffer)(VkCommandBuffer, const VkCommandBufferBeginInfo*);
typedef VkResult (VK_CALL *PFN_vkEndCommandBuffer)(VkCommandBuffer);
typedef VkResult (VK_CALL *PFN_vkCreateSemaphore)(VkDevice, const VkSemaphoreCreateInfo*, const void*, VkSemaphore*);
typedef void     (VK_CALL *PFN_vkDestroySemaphore)(VkDevice, VkSemaphore, const void*);
typedef VkResult (VK_CALL *PFN_vkCreateFence)(VkDevice, const VkFenceCreateInfo*, const void*, VkFence*);
typedef void     (VK_CALL *PFN_vkDestroyFence)(VkDevice, VkFence, const void*);
typedef VkResult (VK_CALL *PFN_vkWaitForFences)(VkDevice, uint32_t, const VkFence*, VkBool32, uint64_t);
typedef VkResult (VK_CALL *PFN_vkResetFences)(VkDevice, uint32_t, const VkFence*);
typedef VkResult (VK_CALL *PFN_vkQueueSubmit)(VkQueue, uint32_t, const VkSubmitInfo*, VkFence);
typedef VkResult (VK_CALL *PFN_vkCreateShaderModule)(VkDevice, const VkShaderModuleCreateInfo*, const void*, VkShaderModule*);
typedef void     (VK_CALL *PFN_vkDestroyShaderModule)(VkDevice, VkShaderModule, const void*);
typedef VkResult (VK_CALL *PFN_vkCreateDescriptorSetLayout)(VkDevice, const VkDescriptorSetLayoutCreateInfo*, const void*, VkDescriptorSetLayout*);
typedef void     (VK_CALL *PFN_vkDestroyDescriptorSetLayout)(VkDevice, VkDescriptorSetLayout, const void*);
typedef VkResult (VK_CALL *PFN_vkCreateDescriptorPool)(VkDevice, const VkDescriptorPoolCreateInfo*, const void*, VkDescriptorPool*);
typedef void     (VK_CALL *PFN_vkDestroyDescriptorPool)(VkDevice, VkDescriptorPool, const void*);
typedef VkResult (VK_CALL *PFN_vkAllocateDescriptorSets)(VkDevice, const VkDescriptorSetAllocateInfo*, VkDescriptorSet*);
typedef void     (VK_CALL *PFN_vkUpdateDescriptorSets)(VkDevice, uint32_t, const VkWriteDescriptorSet*, uint32_t, const void*);
typedef VkResult (VK_CALL *PFN_vkCreatePipelineLayout)(VkDevice, const VkPipelineLayoutCreateInfo*, const void*, VkPipelineLayout*);
typedef void     (VK_CALL *PFN_vkDestroyPipelineLayout)(VkDevice, VkPipelineLayout, const void*);
typedef VkResult (VK_CALL *PFN_vkCreateGraphicsPipelines)(VkDevice, VkPipelineCache, uint32_t, const VkGraphicsPipelineCreateInfo*, const void*, VkPipeline*);
typedef VkResult (VK_CALL *PFN_vkCreateComputePipelines)(VkDevice, VkPipelineCache, uint32_t, const VkComputePipelineCreateInfo*, const void*, VkPipeline*);
typedef void     (VK_CALL *PFN_vkDestroyPipeline)(VkDevice, VkPipeline, const void*);
typedef void     (VK_CALL *PFN_vkCmdPipelineBarrier2)(VkCommandBuffer, const VkDependencyInfo*);
typedef void     (VK_CALL *PFN_vkCmdBeginRendering)(VkCommandBuffer, const VkRenderingInfo*);
typedef void     (VK_CALL *PFN_vkCmdEndRendering)(VkCommandBuffer);
typedef void     (VK_CALL *PFN_vkCmdBindPipeline)(VkCommandBuffer, uint32_t, VkPipeline);
typedef void     (VK_CALL *PFN_vkCmdBindDescriptorSets)(VkCommandBuffer, uint32_t, VkPipelineLayout, uint32_t, uint32_t, const VkDescriptorSet*, uint32_t, const uint32_t*);
typedef void     (VK_CALL *PFN_vkCmdPushConstants)(VkCommandBuffer, VkPipelineLayout, VkFlags, uint32_t, uint32_t, const void*);
typedef void     (VK_CALL *PFN_vkCmdSetViewport)(VkCommandBuffer, uint32_t, uint32_t, const VkViewport*);
typedef void     (VK_CALL *PFN_vkCmdSetScissor)(VkCommandBuffer, uint32_t, uint32_t, const VkRect2D*);
typedef void     (VK_CALL *PFN_vkCmdDraw)(VkCommandBuffer, uint32_t, uint32_t, uint32_t, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdDrawIndirectCount)(VkCommandBuffer, VkBuffer, VkDeviceSize, VkBuffer, VkDeviceSize, uint32_t, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdDispatch)(VkCommandBuffer, uint32_t, uint32_t, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdFillBuffer)(VkCommandBuffer, VkBuffer, VkDeviceSize, VkDeviceSize, uint32_t);
typedef struct VkBufferCopy { VkDeviceSize srcOffset, dstOffset, size; } VkBufferCopy;
typedef void     (VK_CALL *PFN_vkCmdCopyBuffer)(VkCommandBuffer, VkBuffer, VkBuffer, uint32_t, const VkBufferCopy*);
typedef void     (VK_CALL *PFN_vkCmdCopyBufferToImage)(VkCommandBuffer, VkBuffer, VkImage, uint32_t, uint32_t, const VkBufferImageCopy*);
typedef void     (VK_CALL *PFN_vkCmdCopyImageToBuffer)(VkCommandBuffer, VkImage, uint32_t, VkBuffer, uint32_t, const VkBufferImageCopy*);
typedef void     (VK_CALL *PFN_vkCmdBlitImage)(VkCommandBuffer, VkImage, uint32_t, VkImage, uint32_t, uint32_t, const VkImageBlit*, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdBindIndexBuffer)(VkCommandBuffer, VkBuffer, VkDeviceSize, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdDrawIndexed)(VkCommandBuffer, uint32_t, uint32_t, uint32_t, int32_t, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdDrawIndexedIndirectCount)(VkCommandBuffer, VkBuffer, VkDeviceSize, VkBuffer, VkDeviceSize, uint32_t, uint32_t);
typedef VkResult (VK_CALL *PFN_vkCreateQueryPool)(VkDevice, const VkQueryPoolCreateInfo*, const void*, VkQueryPool*);
typedef void     (VK_CALL *PFN_vkDestroyQueryPool)(VkDevice, VkQueryPool, const void*);
typedef void     (VK_CALL *PFN_vkCmdResetQueryPool)(VkCommandBuffer, VkQueryPool, uint32_t, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdWriteTimestamp)(VkCommandBuffer, VkFlags, VkQueryPool, uint32_t);
typedef VkResult (VK_CALL *PFN_vkGetQueryPoolResults)(VkDevice, VkQueryPool, uint32_t, uint32_t, size_t, void*, VkDeviceSize, VkFlags);

#endif /* MALPHAS_VK_PIPELINE_TYPES_H */
