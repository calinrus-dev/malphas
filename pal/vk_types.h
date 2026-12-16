#ifndef MALPHAS_VK_TYPES_H
#define MALPHAS_VK_TYPES_H

/*
 * Minimal self-contained Vulkan 1.3 ABI definitions (zero external SDK dependency).
 * Strict <stdint.h> fixed-width types only (portable across Linux, macOS, Win64).
 */
#include "malphas_abi.h"

#if defined(_WIN32) && (defined(_MSC_VER) || defined(__MINGW32__))
  #define VK_CALL __stdcall
#else
  #define VK_CALL
#endif

typedef uint32_t VkFlags;
typedef uint64_t VkFlags64;
typedef uint32_t VkBool32;
typedef uint64_t VkDeviceSize;
typedef uint64_t VkDeviceAddress;
typedef int32_t  VkResult;
typedef void*    VkInstance;
typedef void*    VkPhysicalDevice;
typedef void*    VkDevice;
typedef void*    VkQueue;
typedef void*    VkCommandBuffer;
typedef uint64_t VkHandle64;
typedef VkHandle64 VkSurfaceKHR;
typedef VkHandle64 VkSwapchainKHR;
typedef VkHandle64 VkImage;
typedef VkHandle64 VkImageView;
typedef VkHandle64 VkDeviceMemory;
typedef VkHandle64 VkBuffer;
typedef VkHandle64 VkCommandPool;
typedef VkHandle64 VkSemaphore;
typedef VkHandle64 VkFence;
typedef VkHandle64 VkShaderModule;
typedef VkHandle64 VkDescriptorSetLayout;
typedef VkHandle64 VkDescriptorPool;
typedef VkHandle64 VkDescriptorSet;
typedef VkHandle64 VkPipelineLayout;
typedef VkHandle64 VkPipeline;
typedef VkHandle64 VkRenderPass;
typedef VkHandle64 VkPipelineCache;
typedef VkHandle64 VkSampler;
typedef VkHandle64 VkQueryPool;
typedef void (VK_CALL *PFN_vkVoidFunction)(void);

#define VK_SUCCESS 0
#define VK_SUBOPTIMAL_KHR 1000001003
#define VK_ERROR_OUT_OF_DATE_KHR (-1000001004)
#define VK_TRUE  1u
#define VK_FALSE 0u
#define VK_WHOLE_SIZE (~0ULL)
#define VK_QUEUE_FAMILY_IGNORED (~0u)
#define VK_MAKE_API_VERSION(variant, major, minor, patch) \
    ((((uint32_t)(variant)) << 29U) | (((uint32_t)(major)) << 22U) | (((uint32_t)(minor)) << 12U) | ((uint32_t)(patch)))

#define VK_STRUCTURE_TYPE_APPLICATION_INFO 0
#define VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO 1
#define VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO 2
#define VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO 3
#define VK_STRUCTURE_TYPE_SUBMIT_INFO 4
#define VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO 5
#define VK_STRUCTURE_TYPE_FENCE_CREATE_INFO 8
#define VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO 9
#define VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO 11
#define VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO 12
#define VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO 14
#define VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO 15
#define VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO 16
#define VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO 18
#define VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO 19
#define VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO 20
#define VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO 22
#define VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO 23
#define VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO 24
#define VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO 25
#define VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO 26
#define VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO 27
#define VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO 28
#define VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO 29
#define VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO 30
#define VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO 31
#define VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO 32
#define VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO 33
#define VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO 34
#define VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET 35
#define VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO 39
#define VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO 40
#define VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO 42
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES 49
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES 51
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES 53
#define VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR 1000001000
#define VK_STRUCTURE_TYPE_PRESENT_INFO_KHR 1000001001
#define VK_STRUCTURE_TYPE_XCB_SURFACE_CREATE_INFO_KHR 1000005000
#define VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR 1000006000
#define VK_STRUCTURE_TYPE_ANDROID_SURFACE_CREATE_INFO_KHR 1000008000
#define VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR 1000009000
#define VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT 1000217000
#define VK_STRUCTURE_TYPE_RENDERING_INFO 1000044000
#define VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO 1000044001
#define VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO 1000044002
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES_KHR 1000044003
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES_KHR 1000314001
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 1000059000
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 1000059001
#define VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO 1000060000
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES 1000094000
#define VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO 1000161000
#define VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO 1000244001
#define VK_STRUCTURE_TYPE_MEMORY_BARRIER_2 1000314000
#define VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2 1000314002
#define VK_STRUCTURE_TYPE_DEPENDENCY_INFO 1000314003

#define VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR 0x00000001u

#define VK_FORMAT_R8G8B8A8_UNORM 37
#define VK_FORMAT_R8G8B8A8_SRGB  43
#define VK_FORMAT_B8G8R8A8_UNORM 44
#define VK_FORMAT_B8G8R8A8_SRGB  50
#define VK_FORMAT_R32_SFLOAT     100
#define VK_FORMAT_R32G32_UINT    101
#define VK_FORMAT_D32_SFLOAT     126

#define VK_IMAGE_LAYOUT_UNDEFINED                        0
#define VK_IMAGE_LAYOUT_GENERAL                          1
#define VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL         2
#define VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL 3
#define VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL  4
#define VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL         5
#define VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL             6
#define VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL             7
#define VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL          1000241001
#define VK_IMAGE_LAYOUT_PRESENT_SRC_KHR                  1000001002

#define VK_IMAGE_ASPECT_COLOR_BIT 0x00000001u
#define VK_IMAGE_ASPECT_DEPTH_BIT 0x00000002u

#define VK_IMAGE_USAGE_TRANSFER_SRC_BIT             0x00000001u
#define VK_IMAGE_USAGE_TRANSFER_DST_BIT             0x00000002u
#define VK_IMAGE_USAGE_SAMPLED_BIT                  0x00000004u
#define VK_IMAGE_USAGE_STORAGE_BIT                  0x00000008u
#define VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT         0x00000010u
#define VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT 0x00000020u

#define VK_BUFFER_USAGE_TRANSFER_SRC_BIT           0x00000001u
#define VK_BUFFER_USAGE_TRANSFER_DST_BIT           0x00000002u
#define VK_BUFFER_USAGE_STORAGE_BUFFER_BIT         0x00000020u
#define VK_BUFFER_USAGE_INDEX_BUFFER_BIT           0x00000040u
#define VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT        0x00000100u
#define VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT  0x00020000u

#define VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT  0x00000001u
#define VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT  0x00000002u
#define VK_MEMORY_PROPERTY_HOST_COHERENT_BIT 0x00000004u
#define VK_MEMORY_PROPERTY_HOST_CACHED_BIT   0x00000008u
#define VK_MEMORY_HEAP_DEVICE_LOCAL_BIT      0x00000001u
#define VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT 0x00000002u

#define VK_QUEUE_GRAPHICS_BIT 0x00000001u
#define VK_QUEUE_COMPUTE_BIT  0x00000002u
#define VK_QUEUE_TRANSFER_BIT 0x00000004u

#define VK_PIPELINE_STAGE_2_NONE                           0ULL
#define VK_PIPELINE_STAGE_2_TOP_OF_PIPE_BIT                1ULL
#define VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT              2ULL
#define VK_PIPELINE_STAGE_2_VERTEX_INPUT_BIT               4ULL
#define VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT              8ULL
#define VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT            128ULL
#define VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT       256ULL
#define VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT        512ULL
#define VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT    1024ULL
#define VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT             2048ULL
#define VK_PIPELINE_STAGE_2_TRANSFER_BIT                   4096ULL
#define VK_PIPELINE_STAGE_2_BOTTOM_OF_PIPE_BIT             8192ULL
#define VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT                0x1000000000ULL

#define VK_ACCESS_2_NONE                                   0ULL
#define VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT              1ULL
#define VK_ACCESS_2_INDEX_READ_BIT                         2ULL
#define VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT             256ULL
#define VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT      512ULL
#define VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT     1024ULL
#define VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_RW_BIT        1536ULL
#define VK_ACCESS_2_TRANSFER_READ_BIT                      2048ULL
#define VK_ACCESS_2_TRANSFER_WRITE_BIT                     4096ULL
#define VK_ACCESS_2_SHADER_SAMPLED_READ_BIT                4294967296ULL
#define VK_ACCESS_2_SHADER_STORAGE_READ_BIT                8589934592ULL
#define VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT               17179869184ULL

#define VK_SHADER_STAGE_VERTEX_BIT   0x00000001u
#define VK_SHADER_STAGE_FRAGMENT_BIT 0x00000010u
#define VK_SHADER_STAGE_COMPUTE_BIT  0x00000020u
#define VK_DESCRIPTOR_TYPE_SAMPLER                0u
#define VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER 1u
#define VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE          2u
#define VK_DESCRIPTOR_TYPE_STORAGE_IMAGE          3u
#define VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT           0x00000001u
#define VK_DESCRIPTOR_BINDING_UPDATE_UNUSED_WHILE_PENDING_BIT 0x00000002u
#define VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT             0x00000004u
#define VK_DESCRIPTOR_POOL_CREATE_UPDATE_AFTER_BIND_BIT       0x00000002u
#define VK_DESCRIPTOR_SET_LAYOUT_CREATE_UPDATE_AFTER_BIND_POOL_BIT 0x00000002u
#define VK_FILTER_NEAREST 0u
#define VK_FILTER_LINEAR  1u
#define VK_SAMPLER_MIPMAP_MODE_NEAREST 0u
#define VK_SAMPLER_MIPMAP_MODE_LINEAR  1u
#define VK_SAMPLER_ADDRESS_MODE_REPEAT        0u
#define VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE 2u
#define VK_INDEX_TYPE_UINT32 1u
#define VK_QUERY_TYPE_TIMESTAMP 2u
#define VK_QUERY_RESULT_64_BIT  1u
#define VK_QUERY_RESULT_WAIT_BIT 2u
#define VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT    0x00000001u
#define VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT 0x00002000u
#define VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK 0u
#define VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST 3u
#define VK_POLYGON_MODE_FILL 0u
#define VK_CULL_MODE_NONE 0u
#define VK_FRONT_FACE_COUNTER_CLOCKWISE 0u
#define VK_COMPARE_OP_LESS          1u
#define VK_COMPARE_OP_LESS_OR_EQUAL 3u
#define VK_BLEND_FACTOR_SRC_ALPHA 6u
#define VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA 7u
#define VK_BLEND_FACTOR_ONE 1u
#define VK_BLEND_OP_ADD 0u
#define VK_DYNAMIC_STATE_VIEWPORT 0u
#define VK_DYNAMIC_STATE_SCISSOR  1u
#define VK_ATTACHMENT_LOAD_OP_LOAD  0u
#define VK_ATTACHMENT_LOAD_OP_CLEAR 1u
#define VK_ATTACHMENT_STORE_OP_STORE     0u
#define VK_ATTACHMENT_STORE_OP_DONT_CARE 1u
#define VK_ATTACHMENT_STORE_OP_NONE      1000301000u
#define VK_PIPELINE_BIND_POINT_GRAPHICS 0u
#define VK_PIPELINE_BIND_POINT_COMPUTE  1u
#define VK_PRESENT_MODE_FIFO_KHR 2u
#define VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR 0x00000001u
#define VK_SHARING_MODE_EXCLUSIVE 0u
#define VK_IMAGE_TYPE_2D 1u
#define VK_IMAGE_VIEW_TYPE_2D 1u
#define VK_IMAGE_TILING_OPTIMAL 0u
#define VK_SAMPLE_COUNT_1_BIT 1u
#define VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT 0x00000002u
#define VK_COMMAND_BUFFER_LEVEL_PRIMARY 0u
#define VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT 0x00000001u
#define VK_FENCE_CREATE_SIGNALED_BIT 0x00000001u
#define VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT 0x00000400u

/* Instance and physical device structs */
typedef struct VkApplicationInfo {
    int32_t     sType;
    const void* pNext;
    const char* pApplicationName;
    uint32_t    applicationVersion;
    const char* pEngineName;
    uint32_t    engineVersion;
    uint32_t    apiVersion;
} VkApplicationInfo;

typedef struct VkInstanceCreateInfo {
    int32_t                  sType;
    const void*              pNext;
    VkFlags                  flags;
    const VkApplicationInfo* pApplicationInfo;
    uint32_t                 enabledLayerCount;
    const char* const*       ppEnabledLayerNames;
    uint32_t                 enabledExtensionCount;
    const char* const*       ppEnabledExtensionNames;
} VkInstanceCreateInfo;

typedef struct VkExtensionProperties {
    char     extensionName[256];
    uint32_t specVersion;
} VkExtensionProperties;

typedef struct VkPhysicalDeviceLimitsPad {
    uint64_t pad[63];
} VkPhysicalDeviceLimitsPad;

typedef struct VkPhysicalDeviceSparsePad {
    uint32_t pad[5];
} VkPhysicalDeviceSparsePad;

typedef struct VkPhysicalDeviceProperties {
    uint32_t                  apiVersion;
    uint32_t                  driverVersion;
    uint32_t                  vendorID;
    uint32_t                  deviceID;
    uint32_t                  deviceType;
    char                      deviceName[256];
    uint8_t                   pipelineCacheUUID[16];
    VkPhysicalDeviceLimitsPad limits;
    VkPhysicalDeviceSparsePad sparseProperties;
} VkPhysicalDeviceProperties;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceProperties) == 824, "VkPhysicalDeviceProperties must be 824 bytes");

typedef struct VkPhysicalDeviceSubgroupProperties {
    int32_t  sType;
    void*    pNext;
    uint32_t subgroupSize;
    VkFlags  supportedStages;
    VkFlags  supportedOperations;
    VkBool32 quadOperationsInAllStages;
} VkPhysicalDeviceSubgroupProperties;

typedef struct VkPhysicalDeviceProperties2 {
    int32_t                    sType;
    void*                      pNext;
    VkPhysicalDeviceProperties properties;
} VkPhysicalDeviceProperties2;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceProperties2) == 840, "VkPhysicalDeviceProperties2 must be 840 bytes");

/* Device, surface, swapchain, memory, buffer, image, command, sync, descriptor structs */
typedef struct VkExtent2D { uint32_t width; uint32_t height; } VkExtent2D;
typedef struct VkExtent3D { uint32_t width; uint32_t height; uint32_t depth; } VkExtent3D;
typedef struct VkOffset2D { int32_t x; int32_t y; } VkOffset2D;
typedef struct VkOffset3D { int32_t x; int32_t y; int32_t z; } VkOffset3D;
typedef struct VkRect2D   { VkOffset2D offset; VkExtent2D extent; } VkRect2D;
typedef struct VkViewport { float x, y, width, height, minDepth, maxDepth; } VkViewport;

typedef struct VkXcbSurfaceCreateInfoKHR {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    void*       connection;
    uint32_t    window;
    uint32_t    pad0;
} VkXcbSurfaceCreateInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkXcbSurfaceCreateInfoKHR) == 40, "VkXcbSurfaceCreateInfoKHR size");

typedef struct VkWaylandSurfaceCreateInfoKHR {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    void*       display;
    void*       surface;
} VkWaylandSurfaceCreateInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkWaylandSurfaceCreateInfoKHR) == 40, "VkWaylandSurfaceCreateInfoKHR size");

typedef struct VkSamplerCreateInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    uint32_t    magFilter;
    uint32_t    minFilter;
    uint32_t    mipmapMode;
    uint32_t    addressModeU;
    uint32_t    addressModeV;
    uint32_t    addressModeW;
    float       mipLodBias;
    VkBool32    anisotropyEnable;
    float       maxAnisotropy;
    VkBool32    compareEnable;
    uint32_t    compareOp;
    float       minLod;
    float       maxLod;
    uint32_t    borderColor;
    VkBool32    unnormalizedCoordinates;
} VkSamplerCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkSamplerCreateInfo) == 80, "VkSamplerCreateInfo size");

typedef struct VkQueueFamilyProperties {
    VkFlags    queueFlags;
    uint32_t   queueCount;
    uint32_t   timestampValidBits;
    VkExtent3D minImageTransferGranularity;
} VkQueueFamilyProperties;
MALPHAS_STATIC_ASSERT(sizeof(VkQueueFamilyProperties) == 24, "VkQueueFamilyProperties size");

typedef struct VkDeviceQueueCreateInfo {
    int32_t      sType;
    const void*  pNext;
    VkFlags      flags;
    uint32_t     queueFamilyIndex;
    uint32_t     queueCount;
    const float* pQueuePriorities;
} VkDeviceQueueCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkDeviceQueueCreateInfo) == 40, "VkDeviceQueueCreateInfo size");

typedef struct VkDeviceCreateInfo {
    int32_t                        sType;
    const void*                    pNext;
    VkFlags                        flags;
    uint32_t                       queueCreateInfoCount;
    const VkDeviceQueueCreateInfo* pQueueCreateInfos;
    uint32_t                       enabledLayerCount;
    const char* const*             ppEnabledLayerNames;
    uint32_t                       enabledExtensionCount;
    const char* const*             ppEnabledExtensionNames;
    const void*                    pEnabledFeatures;
} VkDeviceCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkDeviceCreateInfo) == 72, "VkDeviceCreateInfo size");

typedef struct VkPhysicalDeviceFeatures2 {
    int32_t  sType;
    void*    pNext;
    VkBool32 features[55];
} VkPhysicalDeviceFeatures2;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceFeatures2) == 240, "PhysicalDeviceFeatures2 size");

typedef struct VkPhysicalDeviceVulkan11Features {
    int32_t  sType;
    void*    pNext;
    VkBool32 fields[12];
} VkPhysicalDeviceVulkan11Features;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceVulkan11Features) == 64, "Vulkan11Features size");

typedef struct VkPhysicalDeviceVulkan12Features {
    int32_t  sType;
    void*    pNext;
    VkBool32 fields[48];
} VkPhysicalDeviceVulkan12Features;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceVulkan12Features) == 208, "Vulkan12Features size");

typedef struct VkPhysicalDeviceVulkan13Features {
    int32_t  sType;
    void*    pNext;
    VkBool32 fields[16];
} VkPhysicalDeviceVulkan13Features;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceVulkan13Features) == 80, "Vulkan13Features size");

typedef struct VkSurfaceCapabilitiesKHR {
    uint32_t   minImageCount;
    uint32_t   maxImageCount;
    VkExtent2D currentExtent;
    VkExtent2D minImageExtent;
    VkExtent2D maxImageExtent;
    uint32_t   maxImageArrayLayers;
    VkFlags    supportedTransforms;
    VkFlags    currentTransform;
    VkFlags    supportedCompositeAlpha;
    VkFlags    supportedUsageFlags;
} VkSurfaceCapabilitiesKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkSurfaceCapabilitiesKHR) == 52, "VkSurfaceCapabilitiesKHR size");

typedef struct VkSurfaceFormatKHR {
    int32_t format;
    int32_t colorSpace;
} VkSurfaceFormatKHR;

typedef struct VkSwapchainCreateInfoKHR {
    int32_t         sType;
    const void*     pNext;
    VkFlags         flags;
    VkSurfaceKHR    surface;
    uint32_t        minImageCount;
    int32_t         imageFormat;
    int32_t         imageColorSpace;
    VkExtent2D      imageExtent;
    uint32_t        imageArrayLayers;
    VkFlags         imageUsage;
    uint32_t        imageSharingMode;
    uint32_t        queueFamilyIndexCount;
    const uint32_t* pQueueFamilyIndices;
    VkFlags         preTransform;
    VkFlags         compositeAlpha;
    uint32_t        presentMode;
    VkBool32        clipped;
    VkSwapchainKHR  oldSwapchain;
} VkSwapchainCreateInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkSwapchainCreateInfoKHR) == 104, "VkSwapchainCreateInfoKHR size");

typedef struct VkImageCreateInfo {
    int32_t         sType;
    const void*     pNext;
    VkFlags         flags;
    uint32_t        imageType;
    int32_t         format;
    VkExtent3D      extent;
    uint32_t        mipLevels;
    uint32_t        arrayLayers;
    uint32_t        samples;
    uint32_t        tiling;
    VkFlags         usage;
    uint32_t        sharingMode;
    uint32_t        queueFamilyIndexCount;
    const uint32_t* pQueueFamilyIndices;
    uint32_t        initialLayout;
    uint32_t        pad0;
} VkImageCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkImageCreateInfo) == 88, "VkImageCreateInfo size");

typedef struct VkComponentMapping { uint32_t r, g, b, a; } VkComponentMapping;
typedef struct VkImageSubresourceRange {
    VkFlags  aspectMask;
    uint32_t baseMipLevel;
    uint32_t levelCount;
    uint32_t baseArrayLayer;
    uint32_t layerCount;
} VkImageSubresourceRange;

typedef struct VkImageViewCreateInfo {
    int32_t                 sType;
    const void*             pNext;
    VkFlags                 flags;
    VkImage                 image;
    uint32_t                viewType;
    int32_t                 format;
    VkComponentMapping      components;
    VkImageSubresourceRange subresourceRange;
    uint32_t                pad0;
} VkImageViewCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkImageViewCreateInfo) == 80, "VkImageViewCreateInfo size");

typedef struct VkMemoryRequirements {
    VkDeviceSize size;
    VkDeviceSize alignment;
    uint32_t     memoryTypeBits;
    uint32_t     pad0;
} VkMemoryRequirements;

typedef struct VkMemoryType { VkFlags propertyFlags; uint32_t heapIndex; } VkMemoryType;
typedef struct VkMemoryHeap { VkDeviceSize size; VkFlags flags; uint32_t pad0; } VkMemoryHeap;
typedef struct VkPhysicalDeviceMemoryProperties {
    uint32_t     memoryTypeCount;
    VkMemoryType memoryTypes[32];
    uint32_t     memoryHeapCount;
    VkMemoryHeap memoryHeaps[16];
} VkPhysicalDeviceMemoryProperties;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceMemoryProperties) == 520, "MemoryProperties size");

typedef struct VkMemoryAllocateFlagsInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    uint32_t    deviceMask;
} VkMemoryAllocateFlagsInfo;

typedef struct VkMemoryAllocateInfo {
    int32_t      sType;
    const void*  pNext;
    VkDeviceSize allocationSize;
    uint32_t     memoryTypeIndex;
    uint32_t     pad0;
} VkMemoryAllocateInfo;

typedef struct VkBufferCreateInfo {
    int32_t         sType;
    const void*     pNext;
    VkFlags         flags;
    VkDeviceSize    size;
    VkFlags         usage;
    uint32_t        sharingMode;
    uint32_t        queueFamilyIndexCount;
    const uint32_t* pQueueFamilyIndices;
} VkBufferCreateInfo;
MALPHAS_STATIC_ASSERT(sizeof(VkBufferCreateInfo) == 56, "VkBufferCreateInfo size");

typedef struct VkBufferDeviceAddressInfo {
    int32_t     sType;
    const void* pNext;
    VkBuffer    buffer;
} VkBufferDeviceAddressInfo;

typedef struct VkCommandPoolCreateInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    uint32_t    queueFamilyIndex;
} VkCommandPoolCreateInfo;

typedef struct VkCommandBufferAllocateInfo {
    int32_t       sType;
    const void*   pNext;
    VkCommandPool commandPool;
    uint32_t      level;
    uint32_t      commandBufferCount;
} VkCommandBufferAllocateInfo;

typedef struct VkCommandBufferBeginInfo {
    int32_t     sType;
    const void* pNext;
    VkFlags     flags;
    const void* pInheritanceInfo;
} VkCommandBufferBeginInfo;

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

#endif /* MALPHAS_VK_TYPES_H */
