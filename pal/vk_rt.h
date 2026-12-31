#ifndef MALPHAS_VK_RT_H
#define MALPHAS_VK_RT_H

/*
 * Freestanding C11 Vulkan 1.3 VK_KHR_acceleration_structure & VK_KHR_ray_query
 * types and BLAS/TLAS acceleration-structure manager (zero Vulkan SDK headers).
 * Automatically bypassed on Tier 0 (non-RT) GPUs and non-Linux targets.
 */
#include "malphas_abi.h"
#include "vk_types.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_RT_MAX_BLAS            2048u
#define MALPHAS_RT_MAX_TLAS_INSTANCES  65536u

/* Exact Khronos Vulkan 1.3 KHR Ray Tracing constants */
#define VK_FORMAT_R32G32B32_SFLOAT                                         106
#define VK_INDEX_TYPE_UINT32                                               1u
#define VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR                      1000150000u
#define VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR 0x00080000u
#define VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR             0x00100000u
#define VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR           0x02000000ULL
#define VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR                    0x00200000ULL
#define VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR                   0x00400000ULL

#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR   1000150000u
#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_DEVICE_ADDRESS_INFO_KHR   1000150002u
#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR 1000150004u
#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_TRIANGLES_DATA_KHR 1000150005u
#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR              1000150006u
#define VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR  1000150007u
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR 1000150013u
#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR           1000150017u
#define VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR      1000150020u
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_QUERY_FEATURES_KHR           1000348013u

#define VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR                       0u
#define VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR                    1u
#define VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR                    1u
#define VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR                     0u
#define VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR                    1u
#define VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR               0x00000001u
#define VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR          0x00000004u
#define VK_GEOMETRY_TYPE_TRIANGLES_KHR                                     0u
#define VK_GEOMETRY_TYPE_INSTANCES_KHR                                     2u
#define VK_GEOMETRY_OPAQUE_BIT_KHR                                         0x00000001u

typedef uint64_t VkAccelerationStructureKHR;

typedef union VkDeviceOrHostAddressConstKHR {
    VkDeviceAddress deviceAddress;
    const void*     hostAddress;
} VkDeviceOrHostAddressConstKHR;

typedef union VkDeviceOrHostAddressKHR {
    VkDeviceAddress deviceAddress;
    void*           hostAddress;
} VkDeviceOrHostAddressKHR;

typedef struct VkPhysicalDeviceAccelerationStructureFeaturesKHR {
    uint32_t sType;
    uint32_t pad0;
    void*    pNext;
    VkBool32 accelerationStructure;
    VkBool32 accelerationStructureCaptureReplay;
    VkBool32 accelerationStructureIndirectBuild;
    VkBool32 accelerationStructureHostCommands;
    VkBool32 descriptorBindingAccelerationStructureUpdateAfterBind;
    uint32_t pad1;
} VkPhysicalDeviceAccelerationStructureFeaturesKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceAccelerationStructureFeaturesKHR) == 40, "ASFeaturesKHR must be 40B");

typedef struct VkPhysicalDeviceRayQueryFeaturesKHR {
    uint32_t sType;
    uint32_t pad0;
    void*    pNext;
    VkBool32 rayQuery;
    uint32_t pad1;
} VkPhysicalDeviceRayQueryFeaturesKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkPhysicalDeviceRayQueryFeaturesKHR) == 24, "RayQueryFeaturesKHR must be 24B");

typedef struct VkAccelerationStructureGeometryTrianglesDataKHR {
    uint32_t                      sType;
    uint32_t                      pad0;
    const void*                   pNext;
    int32_t                       vertexFormat;
    uint32_t                      pad1;
    VkDeviceOrHostAddressConstKHR vertexData;
    VkDeviceSize                  vertexStride;
    uint32_t                      maxVertex;
    uint32_t                      indexType;
    VkDeviceOrHostAddressConstKHR indexData;
    VkDeviceOrHostAddressConstKHR transformData;
} VkAccelerationStructureGeometryTrianglesDataKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureGeometryTrianglesDataKHR) == 64, "ASTrianglesData must be 64B");

typedef struct VkAccelerationStructureGeometryInstancesDataKHR {
    uint32_t                      sType;
    uint32_t                      pad0;
    const void*                   pNext;
    VkBool32                      arrayOfPointers;
    uint32_t                      pad1;
    VkDeviceOrHostAddressConstKHR data;
} VkAccelerationStructureGeometryInstancesDataKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureGeometryInstancesDataKHR) == 32, "ASInstancesData must be 32B");

typedef union VkAccelerationStructureGeometryDataKHR {
    VkAccelerationStructureGeometryTrianglesDataKHR triangles;
    VkAccelerationStructureGeometryInstancesDataKHR instances;
} VkAccelerationStructureGeometryDataKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureGeometryDataKHR) == 64, "ASGeometryData must be 64B");

typedef struct VkAccelerationStructureGeometryKHR {
    uint32_t                               sType;
    uint32_t                               pad0;
    const void*                            pNext;
    uint32_t                               geometryType;
    uint32_t                               pad1;
    VkAccelerationStructureGeometryDataKHR geometry;
    VkFlags                                flags;
    uint32_t                               pad2;
} VkAccelerationStructureGeometryKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureGeometryKHR) == 96, "ASGeometryKHR must be 96B");

typedef struct VkAccelerationStructureBuildGeometryInfoKHR {
    uint32_t                                  sType;
    uint32_t                                  pad0;
    const void*                               pNext;
    uint32_t                                  type;
    VkFlags                                   flags;
    uint32_t                                  mode;
    uint32_t                                  pad1;
    VkAccelerationStructureKHR                srcAccelerationStructure;
    VkAccelerationStructureKHR                dstAccelerationStructure;
    uint32_t                                  geometryCount;
    uint32_t                                  pad2;
    const VkAccelerationStructureGeometryKHR* pGeometries;
    const VkAccelerationStructureGeometryKHR* const* ppGeometries;
    VkDeviceOrHostAddressKHR                  scratchData;
} VkAccelerationStructureBuildGeometryInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureBuildGeometryInfoKHR) == 80, "ASBuildGeoInfoKHR must be 80B");

typedef struct VkAccelerationStructureBuildSizesInfoKHR {
    uint32_t     sType;
    uint32_t     pad0;
    const void*  pNext;
    VkDeviceSize accelerationStructureSize;
    VkDeviceSize updateScratchSize;
    VkDeviceSize buildScratchSize;
} VkAccelerationStructureBuildSizesInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureBuildSizesInfoKHR) == 40, "ASBuildSizesKHR must be 40B");

typedef struct VkAccelerationStructureBuildRangeInfoKHR {
    uint32_t primitiveCount;
    uint32_t primitiveOffset;
    uint32_t firstVertex;
    uint32_t transformOffset;
} VkAccelerationStructureBuildRangeInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureBuildRangeInfoKHR) == 16, "ASBuildRangeKHR must be 16B");

typedef struct VkAccelerationStructureCreateInfoKHR {
    uint32_t        sType;
    uint32_t        pad0;
    const void*     pNext;
    VkFlags         createFlags;
    uint32_t        pad1;
    VkBuffer        buffer;
    VkDeviceSize    offset;
    VkDeviceSize    size;
    uint32_t        type;
    uint32_t        pad2;
    VkDeviceAddress deviceAddress;
} VkAccelerationStructureCreateInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureCreateInfoKHR) == 64, "ASCreateInfoKHR must be 64B");

typedef struct VkAccelerationStructureDeviceAddressInfoKHR {
    uint32_t                   sType;
    uint32_t                   pad0;
    const void*                pNext;
    VkAccelerationStructureKHR accelerationStructure;
} VkAccelerationStructureDeviceAddressInfoKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkAccelerationStructureDeviceAddressInfoKHR) == 24, "ASDeviceAddrInfoKHR must be 24B");

typedef struct VkWriteDescriptorSetAccelerationStructureKHR {
    uint32_t                          sType;
    uint32_t                          pad0;
    const void*                       pNext;
    uint32_t                          accelerationStructureCount;
    uint32_t                          pad1;
    const VkAccelerationStructureKHR* pAccelerationStructures;
} VkWriteDescriptorSetAccelerationStructureKHR;
MALPHAS_STATIC_ASSERT(sizeof(VkWriteDescriptorSetAccelerationStructureKHR) == 32, "WriteDescASKHR must be 32B");

typedef struct TlasBuildPushConstantsGPU {
    uint64_t bda_inst_xform;
    uint64_t bda_inst_meta;
    uint64_t bda_blas_table;
    uint64_t bda_tlas_instances;
    uint32_t instance_count;
    uint32_t mesh_count;
    uint32_t pad0;
    uint32_t pad1;
} TlasBuildPushConstantsGPU;
MALPHAS_STATIC_ASSERT(sizeof(TlasBuildPushConstantsGPU) == 48, "TlasBuildPushConstantsGPU must be 48B");

typedef VkResult (VK_CALL *PFN_vkCreateAccelerationStructureKHR)(
    VkDevice, const VkAccelerationStructureCreateInfoKHR*, const void*, VkAccelerationStructureKHR*
);
typedef void (VK_CALL *PFN_vkDestroyAccelerationStructureKHR)(
    VkDevice, VkAccelerationStructureKHR, const void*
);
typedef void (VK_CALL *PFN_vkGetAccelerationStructureBuildSizesKHR)(
    VkDevice, uint32_t, const VkAccelerationStructureBuildGeometryInfoKHR*, const uint32_t*,
    VkAccelerationStructureBuildSizesInfoKHR*
);
typedef VkDeviceAddress (VK_CALL *PFN_vkGetAccelerationStructureDeviceAddressKHR)(
    VkDevice, const VkAccelerationStructureDeviceAddressInfoKHR*
);
typedef void (VK_CALL *PFN_vkCmdBuildAccelerationStructuresKHR)(
    VkCommandBuffer, uint32_t, const VkAccelerationStructureBuildGeometryInfoKHR*,
    const VkAccelerationStructureBuildRangeInfoKHR* const*
);

struct MalphasVkRenderer;

int32_t malphas_vk_rt_load_dispatch(
    struct MalphasVkRenderer* r,
    PFN_vkVoidFunction (VK_CALL *gdpa)(VkDevice, const char*)
);
int32_t malphas_vk_rt_create_pipeline(struct MalphasVkRenderer* r, const char* shader_dir);
void    malphas_vk_rt_destroy_pipeline(struct MalphasVkRenderer* r);
int32_t malphas_vk_rt_rebuild_blas(struct MalphasVkRenderer* r);
void    malphas_vk_rt_refit_blases(struct MalphasVkRenderer* r, VkCommandBuffer cb, const uint32_t* meshes, uint32_t count);
int32_t malphas_vk_rt_ensure_tlas(struct MalphasVkRenderer* r, uint32_t max_instances);
void    malphas_vk_rt_record_tlas_build(struct MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t active_instances);
void    malphas_vk_rt_destroy_blas(struct MalphasVkRenderer* r);
void    malphas_vk_rt_destroy(struct MalphasVkRenderer* r);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_RT_H */
