#ifndef MALPHAS_VK_GRAPH_H
#define MALPHAS_VK_GRAPH_H

/*
 * Declarative Render Graph compiler, Vulkan 1.3 synchronization2 barrier
 * synthesizer, GPU timestamp profiler, Global Bindless slot table, and
 * 2-Phase Hi-Z indirect culling helpers in strict C11.
 */
#include "vk_types.h"

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_RG_MAX_PASSES    32u
#define MALPHAS_RG_MAX_RESOURCES 64u
#define MALPHAS_RG_MAX_ACCESSES  256u
#define MALPHAS_RG_MAX_BARRIERS  256u
#define MALPHAS_RG_TIMESTAMP_MAX 64u

/* Bindless global descriptor set 0 capacities (UPDATE_AFTER_BIND + PARTIALLY_BOUND) */
#define MALPHAS_BINDLESS_MAX_TEXTURES       4096u
#define MALPHAS_BINDLESS_MAX_SAMPLERS       16u
#define MALPHAS_BINDLESS_MAX_STORAGE_IMAGES 64u
#define MALPHAS_BINDLESS_INVALID_SLOT       UINT32_MAX

/* Built-in immutable/global sampler slot indices in binding 3 */
#define MALPHAS_SAMPLER_LINEAR_CLAMP   0u
#define MALPHAS_SAMPLER_LINEAR_REPEAT  1u
#define MALPHAS_SAMPLER_NEAREST_CLAMP  2u
#define MALPHAS_SAMPLER_NEAREST_REPEAT 3u

/* Hi-Z pyramid limits */
#define MALPHAS_HIZ_MAX_MIPS 12u

/* Render Graph resource kinds */
#define MALPHAS_RG_RES_BUFFER      0u
#define MALPHAS_RG_RES_IMAGE_COLOR 1u
#define MALPHAS_RG_RES_IMAGE_DEPTH 2u
#define MALPHAS_RG_RES_IMAGE_HIZ   3u
#define MALPHAS_RG_RES_SWAPCHAIN   4u

/* Render Graph resource usage states */
#define MALPHAS_RG_USAGE_NONE             0u
#define MALPHAS_RG_USAGE_TRANSFER_SRC     1u
#define MALPHAS_RG_USAGE_TRANSFER_DST     2u
#define MALPHAS_RG_USAGE_COMPUTE_READ     3u
#define MALPHAS_RG_USAGE_COMPUTE_WRITE    4u
#define MALPHAS_RG_USAGE_COMPUTE_RW       5u
#define MALPHAS_RG_USAGE_INDIRECT_READ    6u
#define MALPHAS_RG_USAGE_VERTEX_READ      7u
#define MALPHAS_RG_USAGE_FRAGMENT_SAMPLED 8u
#define MALPHAS_RG_USAGE_COLOR_WRITE      9u
#define MALPHAS_RG_USAGE_DEPTH_WRITE      10u
#define MALPHAS_RG_USAGE_DEPTH_READ       11u
#define MALPHAS_RG_USAGE_PRESENT          12u

/* Render Graph pass kinds */
#define MALPHAS_RG_PASS_TRANSFER 0u
#define MALPHAS_RG_PASS_COMPUTE  1u
#define MALPHAS_RG_PASS_GRAPHICS 2u

typedef struct MalphasRgResource {
    uint32_t kind;
    uint32_t imported;
    uint64_t size_bytes;
    uint64_t alignment;
    VkImage  vk_image;
    VkFlags  aspect_mask;
    uint32_t mip_levels;
    uint32_t initial_layout;
    uint32_t first_exec;
    uint32_t last_exec;
    uint64_t alias_offset;
    uint32_t is_live;
    uint32_t pad0;
} MalphasRgResource;

typedef struct MalphasRgAccess {
    uint32_t resource_id;
    uint32_t usage;
} MalphasRgAccess;

typedef struct MalphasRgBarrier {
    uint32_t  resource_id;
    uint32_t  is_image;
    VkFlags64 src_stage;
    VkFlags64 src_access;
    VkFlags64 dst_stage;
    VkFlags64 dst_access;
    uint32_t  old_layout;
    uint32_t  new_layout;
} MalphasRgBarrier;

typedef struct MalphasRgPass {
    const char* name;
    uint32_t    kind;
    uint32_t    side_effect;
    uint32_t    access_start;
    uint32_t    access_count;
    uint32_t    barrier_start;
    uint32_t    barrier_count;
    uint32_t    exec_order;
    uint32_t    is_live;
    uint32_t    ts_begin;
    uint32_t    ts_end;
} MalphasRgPass;

typedef struct MalphasRgPlan {
    MalphasRgResource resources[MALPHAS_RG_MAX_RESOURCES];
    MalphasRgAccess   accesses[MALPHAS_RG_MAX_ACCESSES];
    MalphasRgPass     passes[MALPHAS_RG_MAX_PASSES];
    MalphasRgBarrier  barriers[MALPHAS_RG_MAX_BARRIERS];
    uint32_t          exec_order[MALPHAS_RG_MAX_PASSES];
    uint32_t          resource_count;
    uint32_t          access_count;
    uint32_t          pass_count;
    uint32_t          live_pass_count;
    uint32_t          barrier_count;
    uint32_t          compiled;
    uint64_t          transient_peak_bytes;
    uint64_t          transient_unaliased_bytes;
} MalphasRgPlan;

typedef struct MalphasRgTimings {
    float    pass_us[MALPHAS_RG_MAX_PASSES];
    float    total_gpu_us;
    float    span_gpu_us;
    uint32_t pass_count;
    uint32_t draw_p1_count;
    uint32_t draw_p2_count;
    uint32_t frustum_culled;
    uint32_t hiz_occluded;
} MalphasRgTimings;

/* Push constants for shaders/hiz_build.slang (32 B) */
typedef struct HizBuildPushGPU {
    uint32_t src_slot;
    uint32_t dst_slot;
    uint32_t src_w;
    uint32_t src_h;
    uint32_t dst_w;
    uint32_t dst_h;
    uint32_t is_depth_src;
    uint32_t pad0;
} HizBuildPushGPU;
MALPHAS_STATIC_ASSERT(sizeof(HizBuildPushGPU) == 32, "HizBuildPushGPU must be 32 bytes");

/* Push constants for shaders/cull_hiz.slang (112 B <= 128 B) */
typedef struct CullHizPushGPU {
    uint64_t bda_camera;
    uint64_t bda_instances;
    uint64_t bda_inst_meta;
    uint64_t bda_mesh_assets;
    uint64_t bda_indirect_cmds;
    uint64_t bda_draw_counts;
    uint64_t bda_vis_flags;
    uint32_t instance_count;
    uint32_t max_draws;
    uint32_t hiz_tex_slot;
    uint32_t hiz_width;
    uint32_t hiz_height;
    uint32_t hiz_mip_count;
    uint32_t hiz_valid;
    uint32_t phase;
    uint32_t vp_x;
    uint32_t vp_y;
    uint32_t vp_w;
    uint32_t vp_h;
    uint32_t fb_width;
    uint32_t fb_height;
} CullHizPushGPU;
MALPHAS_STATIC_ASSERT(sizeof(CullHizPushGPU) == 112, "CullHizPushGPU must be 112 bytes");

/* Pure C11 Render Graph builder/compiler (zero Vulkan runtime dependency; unit-testable) */
void     malphas_rg_reset(MalphasRgPlan* plan);
uint32_t malphas_rg_add_resource(
    MalphasRgPlan* plan,
    uint32_t       kind,
    uint32_t       imported,
    uint64_t       size_bytes,
    uint64_t       alignment,
    VkImage        vk_image,
    VkFlags        aspect_mask,
    uint32_t       mip_levels,
    uint32_t       initial_layout
);
uint32_t malphas_rg_add_pass(MalphasRgPlan* plan, const char* name, uint32_t kind, uint32_t side_effect);
int32_t  malphas_rg_pass_use(MalphasRgPlan* plan, uint32_t pass_id, uint32_t resource_id, uint32_t usage);
int32_t  malphas_rg_compile(MalphasRgPlan* plan);

/* Renderer integration (implemented in pal/vk_graph.c and pal/vk_hiz.c) */
struct MalphasVkRenderer;
int32_t  malphas_vk_bindless_init(struct MalphasVkRenderer* r);
void     malphas_vk_bindless_destroy(struct MalphasVkRenderer* r);
uint32_t malphas_vk_bindless_register_texture(struct MalphasVkRenderer* r, VkImageView view, uint32_t layout);
void     malphas_vk_bindless_update_texture(struct MalphasVkRenderer* r, uint32_t slot, VkImageView view, uint32_t layout);
void     malphas_vk_bindless_free_texture(struct MalphasVkRenderer* r, uint32_t slot);
uint32_t malphas_vk_bindless_register_storage_image(struct MalphasVkRenderer* r, VkImageView view);
void     malphas_vk_bindless_free_storage_image(struct MalphasVkRenderer* r, uint32_t slot);

int32_t  malphas_vk_hiz_create(struct MalphasVkRenderer* r, uint32_t width, uint32_t height);
void     malphas_vk_hiz_destroy(struct MalphasVkRenderer* r);
void     malphas_vk_hiz_record_build(struct MalphasVkRenderer* r, VkCommandBuffer cb);
void     malphas_vk_hiz_record_cull(
    struct MalphasVkRenderer* r,
    VkCommandBuffer           cb,
    uint32_t                  fi,
    uint32_t                  draw_instances,
    uint32_t                  phase,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h
);

void malphas_vk_rg_emit_pass_barriers(struct MalphasVkRenderer* r, VkCommandBuffer cb, const MalphasRgPlan* plan, uint32_t pass_id);
void malphas_vk_rg_record_submitted_plan(struct MalphasVkRenderer* r, uint32_t fi, uint32_t pass_count);
void malphas_vk_rg_begin_timestamps(struct MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t fi);
void malphas_vk_rg_write_timestamp(struct MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t fi, uint32_t query_idx, uint32_t is_end);
void malphas_vk_rg_read_timestamps(struct MalphasVkRenderer* r, uint32_t fi, uint32_t pass_count);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_GRAPH_H */
