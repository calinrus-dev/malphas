#ifndef MALPHAS_VK_INTERNAL_H
#define MALPHAS_VK_INTERNAL_H

/*
 * Internal Vulkan 1.3 pipeline/rendering structs, function pointer typedefs,
 * GPU BDA layouts, and MalphasVkRenderer shared across pal/vk_*.c.
 */
#include "vk_alloc.h"
#include "vk_bootstrap.h"
#include "vk_graph.h"
#include "vk_mesh.h"
#include "vk_rt.h"
#include "vk_sirius.h"
#include "vk_swarm.h"
#include "vk_tex.h"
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
typedef void     (VK_CALL *PFN_vkCmdDispatch)(VkCommandBuffer, uint32_t, uint32_t, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdFillBuffer)(VkCommandBuffer, VkBuffer, VkDeviceSize, VkDeviceSize, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdCopyBufferToImage)(VkCommandBuffer, VkBuffer, VkImage, uint32_t, uint32_t, const VkBufferImageCopy*);
typedef void     (VK_CALL *PFN_vkCmdCopyImageToBuffer)(VkCommandBuffer, VkImage, uint32_t, VkBuffer, uint32_t, const VkBufferImageCopy*);
typedef void     (VK_CALL *PFN_vkCmdBlitImage)(VkCommandBuffer, VkImage, uint32_t, VkImage, uint32_t, uint32_t, const VkImageBlit*, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdBindIndexBuffer)(VkCommandBuffer, VkBuffer, VkDeviceSize, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdDrawIndexedIndirectCount)(VkCommandBuffer, VkBuffer, VkDeviceSize, VkBuffer, VkDeviceSize, uint32_t, uint32_t);
typedef VkResult (VK_CALL *PFN_vkCreateQueryPool)(VkDevice, const VkQueryPoolCreateInfo*, const void*, VkQueryPool*);
typedef void     (VK_CALL *PFN_vkDestroyQueryPool)(VkDevice, VkQueryPool, const void*);
typedef void     (VK_CALL *PFN_vkCmdResetQueryPool)(VkCommandBuffer, VkQueryPool, uint32_t, uint32_t);
typedef void     (VK_CALL *PFN_vkCmdWriteTimestamp)(VkCommandBuffer, VkFlags, VkQueryPool, uint32_t);
typedef VkResult (VK_CALL *PFN_vkGetQueryPoolResults)(VkDevice, VkQueryPool, uint32_t, uint32_t, size_t, void*, VkDeviceSize, VkFlags);

/* GPU BDA shader structs matching shaders/visibility.slang, scene_scatter.slang & ui_sdf.slang */
typedef struct CameraDataGPU {
    float    view_proj[16];
    int32_t  cam_sector_km[3];
    uint32_t pad0;
    float    cam_local_m[3];
    float    pad1;
} CameraDataGPU;
MALPHAS_STATIC_ASSERT(sizeof(CameraDataGPU) == 96, "CameraDataGPU must be 96 bytes");

typedef struct GpuInstanceXform {
    float world_rel_cam[12];
    float bound_sphere[4];
} GpuInstanceXform;
MALPHAS_STATIC_ASSERT(sizeof(GpuInstanceXform) == 64, "GpuInstanceXform must be 64 bytes");

typedef struct GpuInstanceMeta {
    uint32_t mesh_asset_id;
    uint32_t material_id;
    uint32_t entity_id;
    uint32_t flags;
} GpuInstanceMeta;
MALPHAS_STATIC_ASSERT(sizeof(GpuInstanceMeta) == 16, "GpuInstanceMeta must be 16 bytes");

typedef struct GpuMeshAsset {
    uint64_t vertex_pos_bda;
    uint64_t vertex_attr_bda;
    uint64_t index_bda;
    uint64_t meshlet_desc_bda;
    uint64_t meshlet_bounds_bda;
    uint32_t index_count;
    uint32_t meshlet_count;
} GpuMeshAsset;
MALPHAS_STATIC_ASSERT(sizeof(GpuMeshAsset) == 48, "GpuMeshAsset must be 48 bytes");

typedef struct DirtyXformPacket {
    float    world_rel_cam[12];
    float    bound_sphere[4];
    uint32_t gpu_slot;
    uint32_t mesh_asset_id;
    uint32_t material_id;
    uint32_t entity_id;
} DirtyXformPacket;
MALPHAS_STATIC_ASSERT(sizeof(DirtyXformPacket) == 80, "DirtyXformPacket must be 80 bytes");

typedef struct DirtyWorldAabb {
    float    min_x;
    float    min_y;
    float    min_z;
    uint32_t gpu_slot;
    float    max_x;
    float    max_y;
    float    max_z;
    uint32_t flags;
} DirtyWorldAabb;
MALPHAS_STATIC_ASSERT(sizeof(DirtyWorldAabb) == 32, "DirtyWorldAabb must be 32 bytes");

typedef struct ScatterPushConstantsGPU {
    uint64_t bda_upload_ring;
    uint64_t bda_inst_xform;
    uint64_t bda_inst_meta;
    uint64_t bda_dirty_aabbs;
    uint64_t bda_mesh_assets;
    uint32_t packet_count;
    uint32_t max_instances;
    uint32_t max_mesh_assets;
    uint32_t max_dirty_aabbs;
    uint32_t pad[2];
} ScatterPushConstantsGPU;
MALPHAS_STATIC_ASSERT(sizeof(ScatterPushConstantsGPU) == 64, "ScatterPushConstantsGPU must be 64 bytes");

typedef struct SiriusGlobalsGPU {
    uint64_t bda_dirty_aabbs;
    uint64_t bda_guide_readback;
    uint64_t bda_radiance_staging;
    uint64_t bda_materials;
    float    base_cell_size;
    float    inv_base_cell_size;
    float    ema_min_alpha;
    float    defensive_bsdf_prob;
    uint32_t dirty_aabb_count;
    uint32_t active_instance_count;
    uint32_t total_cell_count;
    uint32_t bucket_mask;
    uint32_t invalidation_sample_cap;
    uint32_t ema_warmup_samples;
    uint32_t min_guide_samples;
    uint32_t lru_evict_age;
    float    origin_x;
    float    origin_y;
    float    origin_z;
    uint32_t cascade_count;
    uint32_t selected_entity_id;
    uint32_t frame_index;
    uint32_t flags;
    uint32_t staging_count;
    uint32_t pad[4];
} SiriusGlobalsGPU;
MALPHAS_STATIC_ASSERT(sizeof(SiriusGlobalsGPU) == 128, "SiriusGlobalsGPU must be 128 bytes");

typedef struct FramePushConstants128GPU {
    uint64_t bda_camera;
    uint64_t bda_instances;
    uint64_t bda_inst_meta;
    uint64_t bda_light_guides;
    uint64_t bda_mesh_assets;
    uint64_t bda_sdf_clipmap;
    uint64_t bda_sirius_globals;
    uint64_t bda_pick_readback;
    uint32_t fb_width;
    uint32_t fb_height;
    uint32_t frame_index;
    uint32_t ui_primitive_count;
    uint32_t light_guide_bucket_mask;
    uint32_t ray_tier;
    uint32_t sirius_guiding_enabled;
    uint32_t cursor_packed_xy;
    float    sun_dir[3];
    float    sun_illuminance_lux;
    float    exposure_ev100;
    uint32_t pad[3];
} FramePushConstants128GPU;
MALPHAS_STATIC_ASSERT(sizeof(FramePushConstants128GPU) == 128, "FramePushConstants128GPU must be 128 bytes");

typedef struct UIPushGPU {
    uint64_t bda_ui_primitives;
    float    inv_fb_w;
    float    inv_fb_h;
    float    mouse_x;
    float    mouse_y;
    float    dpi_scale;
    uint32_t backdrop_tex_slot;
} UIPushGPU;
MALPHAS_STATIC_ASSERT(sizeof(UIPushGPU) == 32, "UIPushGPU must be 32 bytes");

typedef struct BdaBuffer {
    VkBuffer         buf;
    MalphasVramAlloc alloc;
    void*            mapped;
    VkDeviceAddress  bda;
    VkDeviceSize     size;
} BdaBuffer;

#define FRAMES_IN_FLIGHT     2u
#define MAX_SWAPCHAIN_IMAGES 8u
#define UI_BUFFER_CAPACITY   16384u
#define GUIDE_BUFFER_CAP     65536u
#define GUIDE_READBACK_CAP   4u
#define MAX_SCENE_INSTANCES  65536u
#define MAX_MESH_ASSETS      2048u
#define UPLOAD_RING_CAPACITY 4096u
#define DIRTY_AABB_CAPACITY  (UPLOAD_RING_CAPACITY * 2u)
#define UI_ATLAS_DEFAULT_W   256u
#define UI_ATLAS_DEFAULT_H   128u

#if defined(_MSC_VER)
#pragma warning(push)
#pragma warning(disable: 4324) /* intentional 64B cache-line alignment of embedded MalphasGpuTelemetry */
#endif
typedef struct MalphasVkRenderer {
    MalphasVkRuntime* rt;
    VkInstance        instance;
    VkPhysicalDevice  phys;
    VkSurfaceKHR      surface;
    VkDevice          device;
    VkQueue           queue;
    uint32_t          queue_family;

    VkPhysicalDeviceMemoryProperties mem_props;
    MalphasVramAllocator             vram;
    float                            timestamp_period_ns;
    uint32_t                         timestamps_supported;
    VkQueryPool                      timestamp_pool[FRAMES_IN_FLIGHT];
    MalphasRgPlan                    rg_plan;
    MalphasRgTimings                 rg_timings;
    MalphasGpuTelemetry              gpu_telemetry;
    uint32_t                         rg_pass_count_submitted[FRAMES_IN_FLIGHT];

    VkSwapchainKHR    swapchain;
    int32_t           swap_format;
    uint32_t          swap_can_transfer_src;
    uint32_t          headless;
    uint32_t          width;
    uint32_t          height;
    uint32_t          swap_count;
    VkImage           swap_images[MAX_SWAPCHAIN_IMAGES];
    MalphasVramAlloc  swap_allocs[MAX_SWAPCHAIN_IMAGES];
    VkImageView       swap_views[MAX_SWAPCHAIN_IMAGES];

    VkImage           vis_image;
    MalphasVramAlloc  vis_alloc;
    VkImageView       vis_view;

    VkImage           depth_image;
    MalphasVramAlloc  depth_alloc;
    VkImageView       depth_view;
    uint32_t          depth_bindless_slot;

    VkImage           hiz_image;
    MalphasVramAlloc  hiz_alloc;
    VkImageView       hiz_view_full;
    VkImageView       hiz_mip_views[MALPHAS_HIZ_MAX_MIPS];
    uint32_t          hiz_w;
    uint32_t          hiz_h;
    uint32_t          hiz_mips;
    uint32_t          hiz_valid;
    uint32_t          hiz_tex_slot;
    uint32_t          hiz_mip_slots[MALPHAS_HIZ_MAX_MIPS];

    VkImage           ui_atlas_image;
    MalphasVramAlloc  ui_atlas_alloc;
    VkImageView       ui_atlas_view;
    VkSampler         ui_atlas_sampler;
    uint32_t          ui_atlas_w;
    uint32_t          ui_atlas_h;
    uint32_t          ui_atlas_initialized;
    uint32_t          ui_atlas_upload_pending;
    BdaBuffer         buf_ui_atlas_staging;
    VkImage           ui_blur_src_img;
    MalphasVramAlloc  ui_blur_src_alloc;
    VkImageView       ui_blur_src_view;
    uint32_t          ui_blur_src_slot;
    VkImage           ui_blur_dst_img;
    MalphasVramAlloc  ui_blur_dst_alloc;
    VkImageView       ui_blur_dst_view;
    uint32_t          ui_blur_dst_tex_slot;
    uint32_t          ui_blur_dst_img_slot;
    uint32_t          ui_blur_w;
    uint32_t          ui_blur_h;

    VkSampler         bindless_samplers[4];
    uint32_t          bindless_tex_bitmap[MALPHAS_BINDLESS_MAX_TEXTURES / 32u];
    uint64_t          bindless_img_bitmap;

    VkCommandPool     cmd_pool[FRAMES_IN_FLIGHT];
    VkCommandBuffer   cmd_buf[FRAMES_IN_FLIGHT];
    VkSemaphore       sem_acquire[FRAMES_IN_FLIGHT];
    VkSemaphore       sem_render[MAX_SWAPCHAIN_IMAGES];
    VkFence           fence[FRAMES_IN_FLIGHT];
    uint32_t          frame_submitted[FRAMES_IN_FLIGHT];
    uint32_t          slot_waited[FRAMES_IN_FLIGHT];
    uint32_t          scene_buffers_cleared;
    uint32_t          scene_seeded;

    VkDescriptorSetLayout desc_layout;
    VkDescriptorPool      desc_pool;
    VkDescriptorSet       desc_set;

    VkPipelineLayout  vis_layout;
    VkPipelineLayout  resolve_layout;
    VkPipelineLayout  ui_layout;
    VkPipelineLayout  sirius_layout;
    VkPipelineLayout  scatter_layout;
    VkPipelineLayout  hiz_build_layout;
    VkPipelineLayout  cull_hiz_layout;
    VkPipelineLayout  swarm_layout;
    VkPipelineLayout  ui_blur_layout;
    VkPipeline        vis_pipe;
    VkPipeline        resolve_pipe;
    VkPipeline        ui_pipe;
    VkPipeline        ui_blur_pipe;
    VkPipeline        sirius_pipe_on;
    VkPipeline        sirius_pipe_off;
    VkPipeline        sirius_invalidate_pipe;
    VkPipeline        scatter_pipe;
    VkPipeline        hiz_build_pipe;
    VkPipeline        cull_hiz_p1_pipe;
    VkPipeline        cull_hiz_p2_pipe;
    VkPipeline        swarm_init_pipe;
    VkPipeline        swarm_step_pipe;

    BdaBuffer         buf_verts;
    BdaBuffer         buf_attrs;
    BdaBuffer         buf_indices;
    BdaBuffer         buf_mesh_bounds;
    BdaBuffer         buf_materials;
    BdaBuffer         buf_mesh_assets;
    uint32_t          mesh_count, material_count, pak_inst_count, pak_insts_seeded, outdoor_sky, sun_override_active;
    uint32_t*         mesh_vcounts;
    GpuMeshBounds32*  mesh_bounds;
    MinstRecord64*    pak_insts;
    float             sun_override_dir[3];
    uint32_t          rt_enabled;
    uint32_t          rt_blas_count;
    uint32_t          rt_tlas_capacity;
    uint32_t          rt_tlas_valid;
    VkPipelineLayout  rt_tlas_inst_layout;
    VkPipeline        rt_tlas_inst_pipe;
    VkAccelerationStructureKHR* rt_blas;
    uint64_t*         rt_blas_bda;
    BdaBuffer*        buf_rt_blas;
    BdaBuffer         buf_rt_blas_table;
    VkAccelerationStructureKHR rt_tlas;
    BdaBuffer         buf_rt_tlas;
    BdaBuffer         buf_rt_tlas_scratch;
    BdaBuffer         buf_rt_tlas_instances;
    uint32_t          instance_capacity;
    uint32_t          swarm_count;
    uint32_t          swarm_base_slot;
    uint32_t          swarm_mode;
    uint32_t          swarm_needs_init;
    BdaBuffer         buf_swarm_pos;
    BdaBuffer         buf_swarm_vel;
    BdaBuffer         buf_swarm_meta;
    VkImage*          pbr_tex_images;
    MalphasVramAlloc* pbr_tex_allocs;
    VkImageView*      pbr_tex_views;
    uint32_t*         pbr_tex_slots;
    uint32_t          pbr_tex_count;
    BdaBuffer         buf_inst_xform;
    BdaBuffer         buf_inst_meta;
    BdaBuffer         buf_dirty_aabbs;
    BdaBuffer         buf_guides;
    BdaBuffer         buf_indirect_p1;
    BdaBuffer         buf_indirect_p2;
    BdaBuffer         buf_vis_flags;
    BdaBuffer         buf_draw_counts[FRAMES_IN_FLIGHT];
    BdaBuffer         buf_camera[FRAMES_IN_FLIGHT];
    BdaBuffer         buf_ui[FRAMES_IN_FLIGHT];
    BdaBuffer         buf_upload_ring[FRAMES_IN_FLIGHT];
    BdaBuffer         buf_pick[FRAMES_IN_FLIGHT];
    BdaBuffer         buf_sirius_globals[FRAMES_IN_FLIGHT];
    BdaBuffer         buf_guide_readback[FRAMES_IN_FLIGHT];
    struct MalphasVkSirius*   sirius_p3;
    struct MalphasVkSwarmExt* swarm_ext;
    PFN_vkDestroySurfaceKHR                      destroy_surface;
    PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR get_surf_caps;
    PFN_vkGetPhysicalDeviceSurfaceFormatsKHR     get_surf_fmts;
    PFN_vkDestroyDevice                          destroy_device;
    PFN_vkDeviceWaitIdle                         device_wait_idle;
    PFN_vkCreateSwapchainKHR                     create_swapchain;
    PFN_vkDestroySwapchainKHR                    destroy_swapchain;
    PFN_vkGetSwapchainImagesKHR                  get_swap_images;
    PFN_vkAcquireNextImageKHR                    acquire_next_image;
    PFN_vkQueuePresentKHR                        queue_present;
    PFN_vkCreateImage                            create_image;
    PFN_vkDestroyImage                           destroy_image;
    PFN_vkGetImageMemoryRequirements             get_img_mem_req;
    PFN_vkBindImageMemory                        bind_img_mem;
    PFN_vkCreateImageView                        create_image_view;
    PFN_vkDestroyImageView                       destroy_image_view;
    PFN_vkCreateSampler                          create_sampler;
    PFN_vkDestroySampler                         destroy_sampler;
    PFN_vkCreateBuffer                           create_buffer;
    PFN_vkDestroyBuffer                          destroy_buffer;
    PFN_vkGetBufferMemoryRequirements            get_buf_mem_req;
    PFN_vkBindBufferMemory                       bind_buf_mem;
    PFN_vkGetBufferDeviceAddress                 get_buf_bda;
    PFN_vkAllocateMemory                         alloc_mem;
    PFN_vkFreeMemory                             free_mem;
    PFN_vkMapMemory                              map_mem;
    PFN_vkUnmapMemory                            unmap_mem;
    PFN_vkCreateCommandPool                      create_cmd_pool;
    PFN_vkDestroyCommandPool                     destroy_cmd_pool;
    PFN_vkAllocateCommandBuffers                 alloc_cmd_bufs;
    PFN_vkResetCommandBuffer                     reset_cmd_buf;
    PFN_vkBeginCommandBuffer                     begin_cmd_buf;
    PFN_vkEndCommandBuffer                       end_cmd_buf;
    PFN_vkCreateSemaphore                        create_semaphore;
    PFN_vkDestroySemaphore                       destroy_semaphore;
    PFN_vkCreateFence                            create_fence;
    PFN_vkDestroyFence                           destroy_fence;
    PFN_vkWaitForFences                          wait_fences;
    PFN_vkResetFences                            reset_fences;
    PFN_vkQueueSubmit                            queue_submit;
    PFN_vkCreateShaderModule                     create_shader_module;
    PFN_vkDestroyShaderModule                    destroy_shader_module;
    PFN_vkCreateDescriptorSetLayout              create_desc_layout;
    PFN_vkDestroyDescriptorSetLayout             destroy_desc_layout;
    PFN_vkCreateDescriptorPool                   create_desc_pool;
    PFN_vkDestroyDescriptorPool                  destroy_desc_pool;
    PFN_vkAllocateDescriptorSets                 alloc_desc_sets;
    PFN_vkUpdateDescriptorSets                   update_desc_sets;
    PFN_vkCreatePipelineLayout                   create_pipe_layout;
    PFN_vkDestroyPipelineLayout                  destroy_pipe_layout;
    PFN_vkCreateGraphicsPipelines                create_gfx_pipes;
    PFN_vkCreateComputePipelines                 create_comp_pipes;
    PFN_vkDestroyPipeline                        destroy_pipe;
    PFN_vkCmdPipelineBarrier2                    cmd_barrier2;
    PFN_vkCmdBeginRendering                      cmd_begin_rendering;
    PFN_vkCmdEndRendering                        cmd_end_rendering;
    PFN_vkCmdBindPipeline                        cmd_bind_pipe;
    PFN_vkCmdBindDescriptorSets                  cmd_bind_desc;
    PFN_vkCmdPushConstants                       cmd_push_constants;
    PFN_vkCmdSetViewport                         cmd_set_viewport;
    PFN_vkCmdSetScissor                          cmd_set_scissor;
    PFN_vkCmdDraw                                cmd_draw;
    PFN_vkCmdDispatch                            cmd_dispatch;
    PFN_vkCmdFillBuffer                          cmd_fill_buffer;
    PFN_vkCmdCopyBufferToImage                   cmd_copy_buf_to_img;
    PFN_vkCmdCopyImageToBuffer                   cmd_copy_img_to_buf;
    PFN_vkCmdBlitImage                           cmd_blit_img;
    PFN_vkCmdBindIndexBuffer                     cmd_bind_index_buf;
    PFN_vkCmdDrawIndexedIndirectCount            cmd_draw_indexed_indirect_count;
    PFN_vkCreateQueryPool                        create_query_pool;
    PFN_vkDestroyQueryPool                       destroy_query_pool;
    PFN_vkCmdResetQueryPool                      cmd_reset_query_pool;
    PFN_vkCmdWriteTimestamp                      cmd_write_timestamp;
    PFN_vkGetQueryPoolResults                    get_query_pool_results;
    PFN_vkCreateAccelerationStructureKHR         create_as;
    PFN_vkDestroyAccelerationStructureKHR        destroy_as;
    PFN_vkGetAccelerationStructureBuildSizesKHR  get_as_sizes;
    PFN_vkGetAccelerationStructureDeviceAddressKHR get_as_bda;
    PFN_vkCmdBuildAccelerationStructuresKHR      cmd_build_as;
} MalphasVkRenderer;
#if defined(_MSC_VER)
#pragma warning(pop)
#endif

/* Internal cross-TU helpers (implemented in vk_bootstrap.c / vk_device.c) */
PFN_vkGetInstanceProcAddr malphas_vk_load_gipa(void* loader_module);

int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r,
    VkDeviceSize       size,
    VkFlags            usage,
    VkFlags            preferred_props,
    VkFlags            required_props,
    uint32_t           map_cpu,
    BdaBuffer*         out
);
int32_t malphas_vk_create_bda_buffer(MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, BdaBuffer* out);
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b);
void malphas_vk_destroy_renderer_buffers(MalphasVkRenderer* r);
void malphas_vk_destroy_sync_and_cmds(MalphasVkRenderer* r);
int32_t malphas_vk_create_image_2d(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
);
int32_t malphas_vk_create_image_2d_mips(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, uint32_t mips, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
);
void malphas_vk_destroy_swapchain_resources(MalphasVkRenderer* r);
int32_t malphas_vk_build_swapchain_resources(MalphasVkRenderer* r, uint32_t req_w, uint32_t req_h);
int32_t malphas_vk_device_init_xcb(MalphasVkRenderer* r, MalphasVkRuntime* rt, MalphasVkCaps* caps, void* xcb_conn, uint32_t xcb_window);
int32_t malphas_vk_device_init_wayland(MalphasVkRenderer* r, MalphasVkRuntime* rt, MalphasVkCaps* caps, void* wl_display, void* wl_surface);
int32_t malphas_vk_device_init_headless(MalphasVkRenderer* r, MalphasVkRuntime* rt, MalphasVkCaps* caps);
int32_t malphas_vk_create_descriptors(MalphasVkRenderer* r);
int32_t malphas_vk_alloc_renderer_buffers(MalphasVkRenderer* r, MalphasVkCaps* caps);
int32_t malphas_vk_create_ui_atlas(MalphasVkRenderer* r, uint32_t w, uint32_t h);
void    malphas_vk_destroy_ui_atlas(MalphasVkRenderer* r);
int32_t malphas_vk_create_pipelines(MalphasVkRenderer* r, const MalphasVkCaps* caps, const char* shader_dir);
void    malphas_vk_destroy_pipelines(MalphasVkRenderer* r);
VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file);
void malphas_vk_fill_image_barrier2(
    VkImageMemoryBarrier2* out, VkImage image, VkFlags aspect_mask,
    VkFlags64 src_stage, VkFlags64 src_access, VkFlags64 dst_stage, VkFlags64 dst_access,
    uint32_t old_layout, uint32_t new_layout
);
int32_t malphas_vk_device_init_common(MalphasVkRenderer* r, MalphasVkCaps* caps, PFN_vkGetInstanceProcAddr gipa);
int32_t malphas_vk_renderer_create_finish(MalphasVkRenderer* r, MalphasVkCaps* caps, uint32_t width, uint32_t height, const char* shader_dir, void** out_renderer);
void    malphas_vk_mesh_seed_pak_instances(MalphasVkRenderer* r, uint32_t fi, uint32_t* io_dirty, uint32_t* io_draw);
#endif /* MALPHAS_VK_INTERNAL_H */
