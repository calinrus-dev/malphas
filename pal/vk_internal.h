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
#include "vk_omm.h"
#include "vk_sirius.h"
#include "vk_post.h"
#include "vk_specular.h"
#include "vk_taa_post.h"
#include "vk_swarm.h"
#include "vk_particles.h"
#include "vk_tex.h"
#include "vk_ibl.h"
#include "vk_skin.h"
#include "vk_pipeline_types.h"

/* GPU BDA shader structs matching shaders/visibility.slang, scene_scatter.slang & ui_sdf.slang */
typedef struct CameraDataGPU {
    float    view_proj[16];
    int32_t  cam_sector_km[3];
    float    sun_azimuth_deg; /* Valid with ENV_FLAG_SUN_ANGLES. */
    float    cam_local_m[3];
    float    sun_elevation_deg;
} CameraDataGPU;
MALPHAS_STATIC_ASSERT(sizeof(CameraDataGPU) == 96, "CameraDataGPU must be 96 bytes");

typedef struct GpuLightEnvHeader32 {
    uint32_t light_count;
    uint32_t sky_mode;
    uint32_t tonemap_mode;
    uint32_t flags;
    float    exposure_ev100;
    float    ambient_intensity;
    float    sun_intensity;
    float    fog_density;
} GpuLightEnvHeader32;
MALPHAS_STATIC_ASSERT(sizeof(GpuLightEnvHeader32) == 32, "GpuLightEnvHeader32 must be 32 bytes");

typedef struct GpuLight64 {
    float pos_range[4];
    float color_intensity[4];
    float dir_inner[4];
    float outer_kind_flags[4];
} GpuLight64;
MALPHAS_STATIC_ASSERT(sizeof(GpuLight64) == 64, "GpuLight64 must be 64 bytes");

/* Private PAL allocation. The unsized ECS camera pointer still guarantees 256 slots. */
#define MAX_GPU_LIGHTS            1024u
#define CAMERA_LIGHT_BUFFER_BYTES (sizeof(CameraDataGPU) + sizeof(GpuLightEnvHeader32) + sizeof(GpuLight64) * MAX_GPU_LIGHTS)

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
    uint64_t volume_bda;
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
    uint64_t bda_sirius_globals;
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

/* Entity indices use the same domain as the editor and Player worlds. */
#define SURFACE_CAPACITY 65536u
#define SCENE_HAS_SURFACES 4u
#define SCENE_HAS_ENTITY_SLOTS 8u
typedef struct SurfaceDraw {
    uint32_t flags, slot, mesh;
    float x, y, z;
} SurfaceDraw;
typedef struct InstanceSurfaces {
    uint32_t mask[SURFACE_CAPACITY / 32u];
    float pbr[SURFACE_CAPACITY][12];
    SurfaceDraw draws[SURFACE_CAPACITY];
} InstanceSurfaces;
MALPHAS_STATIC_ASSERT(sizeof(InstanceSurfaces) == 8192u + 65536u * (48u + 24u), "Surface upload layout");
MALPHAS_STATIC_ASSERT(MALPHAS_SWARM_CPU_RESERVE == SURFACE_CAPACITY, "The swarm starts after the slots of the ECS");
MALPHAS_STATIC_ASSERT(MALPHAS_RT_MAX_TLAS_INSTANCES == SURFACE_CAPACITY, "Every ECS slot has a TLAS row");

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
MALPHAS_STATIC_ASSERT(offsetof(FramePushConstants128GPU, pad) == 116, "Sirius guide count and address");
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

/* The BLAS of a skinned instance, outside the rows until its list is accepted. */
typedef struct PosedBlas {
    GpuMeshAsset               asset;
    uint32_t                   vertex_count;
    uint32_t                   source_mesh; /* its coverage decides the geometry flags */
    VkAccelerationStructureKHR as;
    uint64_t                   bda;
    BdaBuffer                  buf;
} PosedBlas;

typedef struct TempMesh {
    float*           pos;
    GpuVertexAttr32* attr;
    uint32_t*        idx;
    uint32_t         vcount;
    uint32_t         icount;
    uint32_t         meshlet_count;
    uint32_t         mat_index;
    uint32_t         v_offset; /* first vertex and index in the pool */
    uint32_t         i_offset;
    uint32_t         in_host;  /* copied for the emissive table */
    GpuMeshBounds32  bounds;
} TempMesh;

typedef struct PoolTexture {
    VkImage          image;
    VkImageView      view;
    MalphasVramAlloc alloc;
    uint32_t         slot; /* bindless */
} PoolTexture;

typedef struct ImportMaterial {
    GpuMaterialTexInfo16 maps;
    uint32_t             emission_slot;
} ImportMaterial;

/* An imported .glb. Its meshes stay in host memory, because every load of the pool rebuilds the GPU copies. Its textures
 * outlive those loads. */
typedef struct MeshImport {
    struct MeshImport* next;
    struct MeshImport* replaces; /* while staged: the live import whose place it takes, or NULL */
    uint64_t           content_hash;
    uint32_t           mesh_count;
    uint32_t           material_count;
    uint32_t           texture_count;
    uint64_t           bytes;  /* of its vertices, indices and texture levels on the GPU */
    TempMesh*          meshes; /* attr is the block of all three streams */
    ImportMaterial*    materials;
    PoolTexture*       textures;
    MalphasGlbImport   result;
} MeshImport;

#define FRAMES_IN_FLIGHT     2u
#define MAX_SWAPCHAIN_IMAGES 8u
#define UI_BUFFER_CAPACITY   16384u
/* Keep the scene address ahead of the UI stream, outside Core-owned primitives. */
#define UI_FRAME_HEADER_BYTES 64u
#define GUIDE_BUFFER_CAP     65536u
#define GUIDE_MAX_PROBES     4096u
#define GUIDE_STAGE_BYTES    (sizeof(MalphasLightGuideCell) * GUIDE_MAX_PROBES + sizeof(uint32_t) * (GUIDE_MAX_PROBES + GUIDE_BUFFER_CAP))
#define GUIDE_READBACK_CAP   4u
#define MALPHAS_VK_CAPTURE_IDLE      0u
#define MALPHAS_VK_CAPTURE_REQUESTED 1u
#define MALPHAS_VK_CAPTURE_SUBMITTED 2u
#define MALPHAS_VK_CAPTURE_DONE      3u
#define MAX_SCENE_INSTANCES  65536u
#define MAX_MESH_ASSETS      2048u
#define FIRST_POSED_MESH     (MAX_MESH_ASSETS - MALPHAS_SKIN_MAX_INSTANCES) /* imports end here; a pack may not */
#define MAX_IMPORT_BYTES     (2048ULL * 1024ULL * 1024ULL) /* sum of MeshImport.bytes */
#define UPLOAD_RING_CAPACITY 65536u
MALPHAS_STATIC_ASSERT(UPLOAD_RING_CAPACITY == SURFACE_CAPACITY, "One frame can move the whole world");
#define DIRTY_AABB_CAPACITY  8192u /* cs_sirius_invalidate takes more boxes than these as the whole scene */
#define UI_ATLAS_DEFAULT_W   256u
#define UI_ATLAS_DEFAULT_H   128u
#define VK_FORMAT_R8_UNORM      9
#define VK_COMPONENT_SWIZZLE_R  3u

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
    const char*                      rg_pass_names_submitted[FRAMES_IN_FLIGHT][MALPHAS_RG_MAX_PASSES];

    VkSwapchainKHR    swapchain;
    int32_t           swap_format;
    uint32_t          swap_is_srgb;
    uint32_t          swap_can_transfer_src;
    uint32_t          swap_rotated;           /* 1 = the compositor rotates, so every present is suboptimal */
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
    int32_t           ui_atlas_format;
    uint32_t          ui_atlas_initialized;
    uint32_t          ui_atlas_upload_pending;
    BdaBuffer         buf_ui_atlas_staging;
    uint32_t          ui_atlas_copy_slot; /* Frame slot + 1 whose commands read the staging buffer, or 0 */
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
    MalphasVkCapture  capture;
    uint32_t          capture_state;
    uint32_t          capture_slot;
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
    VkPipeline        resolve_rt_pipe;
    VkPipeline        resolve_voxel_pipe[2]; /* voxels stop local lights, [1] with ray queries for the meshes */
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
    VkPipeline        voxel_grid_pipe;

    BdaBuffer         buf_verts;
    BdaBuffer         buf_attrs;
    BdaBuffer         buf_indices;
    BdaBuffer         buf_mesh_bounds;
    BdaBuffer         buf_guide_nodes;
    BdaBuffer         buf_solid_nodes;
    BdaBuffer         buf_mesh_volumes;
    BdaBuffer         buf_materials;
    BdaBuffer         buf_mesh_assets;
    uint32_t          mesh_count, material_count, pak_inst_count, pak_insts_seeded, outdoor_sky, sun_override_active, no_sun;
    uint32_t*         mesh_vcounts;
    uint8_t*          mesh_alpha_mask;
    MeshImport*       imports;
    MeshImport*       staged; /* imports that the next rebuild of the pool adds */
    char              pack_path[1024]; /* pack of the live pool, empty for the built-in meshes */
    GpuMeshBounds32*  mesh_bounds;
    MinstRecord64*    pak_insts;
    GpuLight64*       pak_lights;
    uint32_t          pak_light_count;
    float             sun_override_dir[3];
    uint32_t          rt_enabled;
    uint32_t          shader_int8;
    uint32_t          rt_blas_count;
    uint32_t          rt_tlas_capacity;
    uint32_t          rt_tlas_instances;
    uint32_t          rt_tlas_built;    /* instances of the last full TLAS build, 0 when the next one must be full */
    uint32_t          rt_tlas_updates;  /* frames since the first update after that build */
    uint32_t          rt_tlas_slot;     /* frame slot that last recorded the TLAS pass */
    uint32_t          rt_blas_refitted; /* a BLAS moved after the TLAS last read it */
    uint32_t          sdf_instances, scene_frames, last_partial_frame;
    uint32_t          no_local_lights, last_light_count, local_shadow_rt;
    uint32_t          voxel_boxes[FRAMES_IN_FLIGHT]; /* of dirty_aabb_count, those of external voxels, which no TLAS holds */
    uint8_t           voxel_cache_reset; /* set when an external voxel pool is dropped or replaced */
    MalphasBenchExposure exposure;
    VkPipelineLayout  rt_tlas_inst_layout;
    VkPipeline        rt_tlas_inst_pipe;
    VkAccelerationStructureKHR* rt_blas;
    uint64_t*         rt_blas_bda;
    BdaBuffer*        buf_rt_blas;
    BdaBuffer         buf_rt_blas_table;
    VkMicromapEXT     rt_omm;     /* shared by the masked BLASes, which it outlives */
    BdaBuffer         buf_rt_omm;
    const MalphasOmmSet* rt_omm_set; /* set by the mesh loader only while it rebuilds the BLASes */
    VkAccelerationStructureKHR rt_tlas;
    BdaBuffer         buf_rt_tlas;
    BdaBuffer         buf_rt_tlas_scratch;
    BdaBuffer         buf_rt_tlas_instances;
    uint32_t          instance_capacity;
    uint32_t          max_draw_indirect_count;
    uint32_t          swarm_count;
    uint32_t          swarm_base_slot;
    uint32_t          swarm_mode;
    uint32_t          swarm_needs_init;
    BdaBuffer         buf_swarm_pos;
    BdaBuffer         buf_swarm_vel;
    BdaBuffer         buf_swarm_meta;
    PoolTexture*      pbr_tex; /* of the pack */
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
    BdaBuffer         buf_capture;
    struct MalphasVkSirius*   sirius;
    struct MalphasVkPost*     post;
    struct MalphasVkSpecular* specular;
    struct MalphasVkTaaPost*  taa_post;
    struct MalphasVkSwarmExt* swarm_ext;
    struct MalphasVkIbl*      ibl;
    struct MalphasVkSkin*     skin;
    MalphasHostRenderTable    render_table;
    struct MalphasVkParticles* particles;
    MalphasSwarmTable         swarm_table;
    MalphasParticleTable      particle_table;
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
    PFN_vkCmdDrawIndirectCount                   cmd_draw_indirect_count;
    PFN_vkCmdDispatch                            cmd_dispatch;
    PFN_vkCmdFillBuffer                          cmd_fill_buffer;
    PFN_vkCmdCopyBuffer                          cmd_copy_buf;
    PFN_vkCmdCopyBufferToImage                   cmd_copy_buf_to_img;
    PFN_vkCmdCopyImageToBuffer                   cmd_copy_img_to_buf;
    PFN_vkCmdBlitImage                           cmd_blit_img;
    PFN_vkCmdBindIndexBuffer                     cmd_bind_index_buf;
    PFN_vkCmdDrawIndexed                         cmd_draw_indexed;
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
    PalVkOmmCaps                                 omm;
} MalphasVkRenderer;
#if defined(_MSC_VER)
#pragma warning(pop)
#endif

/* Internal cross-TU helpers (implemented in vk_bootstrap.c / vk_device.c) */
PFN_vkGetInstanceProcAddr malphas_vk_load_gipa(void* loader_module);

int32_t malphas_vk_rt_build_posed(MalphasVkRenderer* r, VkCommandBuffer cb, PosedBlas* blas, uint32_t count, BdaBuffer* scratch);
void malphas_vk_rt_swap_posed(MalphasVkRenderer* r, uint32_t mesh, PosedBlas* blas);
void malphas_vk_rt_destroy_posed(MalphasVkRenderer* r, PosedBlas* blas);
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
int32_t malphas_vk_create_ui_atlas(MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt);
void    malphas_vk_destroy_ui_atlas(MalphasVkRenderer* r);
int32_t malphas_vk_build_gfx_pipeline(
    MalphasVkRenderer* r, VkShaderModule vs, VkShaderModule fs,
    VkPipelineLayout layout, int32_t color_fmt, int32_t depth_fmt,
    uint32_t depth_enable, uint32_t alpha_blend, VkPipeline* out_pipe
);
int32_t malphas_vk_create_pipelines(MalphasVkRenderer* r, const MalphasVkCaps* caps, const char* shader_dir);
void    malphas_vk_destroy_pipelines(MalphasVkRenderer* r);
VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file);
void malphas_vk_fill_image_barrier2(
    VkImageMemoryBarrier2* out, VkImage image, VkFlags aspect_mask,
    VkFlags64 src_stage, VkFlags64 src_access, VkFlags64 dst_stage, VkFlags64 dst_access,
    uint32_t old_layout, uint32_t new_layout
);
int32_t malphas_vk_device_init_common(MalphasVkRenderer* r, MalphasVkCaps* caps, PFN_vkGetInstanceProcAddr gipa);
int32_t malphas_vk_renderer_create_finish(MalphasVkRenderer* r, MalphasVkCaps* caps, uint32_t width, uint32_t height, const char* shader_dir, const char* pak_path, void** out_renderer);
uint8_t* malphas_vk_read_file(const char* path, size_t* out_size); /* free() the result */
void    malphas_vk_imports_free(MalphasVkRenderer* r, MeshImport* first);
int32_t malphas_vk_tex_upload(MalphasVkRenderer* r, const MalphasMtexView* views, uint32_t count, PoolTexture* out); /* -1 leaves none */
void    malphas_vk_tex_release(MalphasVkRenderer* r, PoolTexture* texture);
void    malphas_vk_mesh_apply_lights(const MalphasVkRenderer* r, GpuLightEnvHeader32* env);
void    malphas_vk_mesh_seed_pak_instances(MalphasVkRenderer* r, uint32_t fi, uint32_t* io_dirty, uint32_t* io_draw);
uint32_t malphas_vk_find_mem_type(const VkPhysicalDeviceMemoryProperties* mp, uint32_t type_bits, VkFlags req);
void     malphas_vk_make_camera_view_proj(float aspect, float eye_x, float eye_y, float eye_z, float out_m[16]);
void     malphas_vk_begin_surfaces(MalphasVkRenderer* r, uint32_t fi);
uint32_t malphas_vk_surface_flags(const MalphasVkRenderer* r, uint32_t fi);
void     malphas_vk_fill_dirty_packet(DirtyXformPacket* pkt, float tx, float ty, float tz, float sx, float sy, float sz, float yaw_rad, uint32_t gpu_slot, uint32_t entity_id);
int32_t  malphas_vk_write_ppm(const char* path, const uint8_t* px, uint32_t w, uint32_t h, int32_t fmt);
uint32_t malphas_vk_capture_prepare(MalphasVkRenderer* r);
void     malphas_vk_capture_record(MalphasVkRenderer* r, VkCommandBuffer cb, VkImage image);
void     malphas_vk_capture_submitted(MalphasVkRenderer* r, uint32_t fi);
void     malphas_vk_capture_slot_completed(MalphasVkRenderer* r, uint32_t fi);
typedef struct MalphasVkFramePasses {
    uint32_t post_ready;
    uint32_t spec_ready;
    uint32_t taa_ready;
    uint32_t p_scatter;
    uint32_t p_swarm;
    uint32_t p_voxel_grid;
    uint32_t p_tlas;
    uint32_t p_cull1;
    uint32_t p_vis1;
    uint32_t p_hiz1;
    uint32_t p_cull2;
    uint32_t p_vis2;
    uint32_t p_hiz2;
    uint32_t p_motion;
    uint32_t p_halfgb;
    uint32_t p_sir_inv;
    uint32_t p_sir_upd;
    uint32_t p_shadow_ao;
    uint32_t p_specular;
    uint32_t p_particles;
    uint32_t p_resolve;
    uint32_t p_vol;
    uint32_t p_taa;
    uint32_t p_bloom;
    uint32_t p_exp;
    uint32_t p_tonemap;
    uint32_t p_present;
} MalphasVkFramePasses;

void malphas_vk_build_frame_graph(
    MalphasVkRenderer* r, uint32_t img_idx, uint32_t has_capture, MalphasVkFramePasses* out
);
void malphas_vk_record_geometry_passes(
    MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t fi, const MalphasFrameState* frame,
    const FramePushConstants128GPU* pc, const MalphasVkFramePasses* fp,
    uint32_t dirty_count, uint32_t draw_instances, uint32_t ray_slots, uint32_t inst_cap,
    uint32_t vp_x, uint32_t vp_y, uint32_t vp_w, uint32_t vp_h
);
void malphas_vk_record_shading_and_ui_passes(
    MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t fi, uint32_t img_idx,
    const MalphasFrameState* frame, const GpuLightEnvHeader32* env,
    const FramePushConstants128GPU* pc, const MalphasVkFramePasses* fp,
    uint32_t dirty_count, uint32_t ray_slots, uint32_t vp_x, uint32_t vp_y, uint32_t vp_w, uint32_t vp_h,
    VkBuffer capture_buf, uint32_t capture_region
);

static inline uint32_t malphas_vk_effective_max_draws(const MalphasVkRenderer* r, uint32_t requested) {
    uint32_t cap = requested > 0u ? requested : MAX_SCENE_INSTANCES;
    if (r && r->max_draw_indirect_count > 0u && cap > r->max_draw_indirect_count) {
        cap = r->max_draw_indirect_count;
    }
    return cap;
}

#endif /* MALPHAS_VK_INTERNAL_H */
