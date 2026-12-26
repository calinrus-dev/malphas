/* What the temporal passes hand from one frame to the next: the resolved color and the clock of the fog. */
#include "../pal/vk_taa_post.c"
#include <stdio.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, #cond);     \
            return 1;                                                             \
        }                                                                         \
    } while (0)

enum { RawHdrSlot = 3000 };
static uint32_t g_next = 1u;
static TaaPostPush128GPU g_push;

int32_t malphas_vk_create_image_2d(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
) {
    (void)r; (void)w; (void)h; (void)fmt; (void)usage; (void)aspect; (void)out_alloc;
    *out_img = ++g_next;
    *out_view = ++g_next;
    return 0;
}
int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, VkFlags pref, VkFlags req, uint32_t map_cpu, BdaBuffer* out
) {
    (void)r; (void)size; (void)usage; (void)pref; (void)req; (void)map_cpu;
    out->buf = ++g_next;
    return 0;
}
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) { (void)r; (void)b; }
uint32_t malphas_vk_bindless_register_texture(MalphasVkRenderer* r, VkImageView view, uint32_t layout) { (void)r; (void)view; (void)layout; return ++g_next; }
void malphas_vk_bindless_free_texture(MalphasVkRenderer* r, uint32_t slot) { (void)r; (void)slot; }
uint32_t malphas_vk_bindless_register_storage_image(MalphasVkRenderer* r, VkImageView view) { (void)r; (void)view; return ++g_next; }
void malphas_vk_bindless_free_storage_image(MalphasVkRenderer* r, uint32_t slot) { (void)r; (void)slot; }
void malphas_vk_fill_image_barrier2(
    VkImageMemoryBarrier2* out, VkImage image, VkFlags aspect, VkFlags64 src_stage, VkFlags64 src_access,
    VkFlags64 dst_stage, VkFlags64 dst_access, uint32_t old_layout, uint32_t new_layout
) {
    (void)out; (void)image; (void)aspect; (void)src_stage; (void)src_access; (void)dst_stage; (void)dst_access; (void)old_layout; (void)new_layout;
}
VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file) { (void)r; (void)dir; (void)file; return 0; }
int32_t malphas_vk_build_gfx_pipeline(
    MalphasVkRenderer* r, VkShaderModule vs, VkShaderModule fs, VkPipelineLayout layout, int32_t color_fmt, int32_t depth_fmt,
    uint32_t depth_enable, uint32_t alpha_blend, VkPipeline* out_pipe
) {
    (void)r; (void)vs; (void)fs; (void)layout; (void)color_fmt; (void)depth_fmt; (void)depth_enable; (void)alpha_blend; (void)out_pipe;
    return -1;
}
int32_t malphas_vk_post_hdr_format(const MalphasVkRenderer* r) { (void)r; return VK_FORMAT_B10G11R11_UFLOAT_PACK32; }
uint32_t malphas_vk_post_motion_slot(const MalphasVkRenderer* r) { (void)r; return 1u; }
uint32_t malphas_vk_post_raw_hdr_slot(const MalphasVkRenderer* r) { (void)r; return RawHdrSlot; }
uint64_t malphas_vk_sirius_sdf_bda(const MalphasVkRenderer* r) { (void)r; return 0ULL; }

static void destroy_handle(VkDevice d, VkHandle64 h, const void* a) { (void)d; (void)h; (void)a; }
static void barrier(VkCommandBuffer cb, const VkDependencyInfo* dep) { (void)cb; (void)dep; }
static void begin_rendering(VkCommandBuffer cb, const VkRenderingInfo* ri) { (void)cb; (void)ri; }
static void end_rendering(VkCommandBuffer cb) { (void)cb; }
static void set_viewport(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkViewport* vp) { (void)cb; (void)first; (void)n; (void)vp; }
static void set_scissor(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkRect2D* sc) { (void)cb; (void)first; (void)n; (void)sc; }
static void bind_pipe(VkCommandBuffer cb, uint32_t point, VkPipeline pipe) { (void)cb; (void)point; (void)pipe; }
static void bind_desc(
    VkCommandBuffer cb, uint32_t point, VkPipelineLayout layout, uint32_t first, uint32_t n, const VkDescriptorSet* sets, uint32_t dn, const uint32_t* offs
) {
    (void)cb; (void)point; (void)layout; (void)first; (void)n; (void)sets; (void)dn; (void)offs;
}
static void push_constants(VkCommandBuffer cb, VkPipelineLayout layout, VkFlags stages, uint32_t off, uint32_t size, const void* data) {
    (void)cb; (void)layout; (void)stages; (void)off;
    memcpy(&g_push, data, size);
}
static void draw(VkCommandBuffer cb, uint32_t v, uint32_t i, uint32_t fv, uint32_t fi) { (void)cb; (void)v; (void)i; (void)fv; (void)fi; }
static void dispatch(VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z) { (void)cb; (void)x; (void)y; (void)z; }

int main(void) {
    static MalphasVkRenderer r = {
        .width = 64u, .height = 64u, .destroy_image = destroy_handle, .destroy_image_view = destroy_handle, .cmd_barrier2 = barrier,
        .cmd_begin_rendering = begin_rendering, .cmd_end_rendering = end_rendering, .cmd_set_viewport = set_viewport,
        .cmd_set_scissor = set_scissor, .cmd_bind_pipe = bind_pipe, .cmd_bind_desc = bind_desc, .cmd_push_constants = push_constants,
        .cmd_draw = draw, .cmd_dispatch = dispatch, .destroy_pipe = destroy_handle,
    };
    r.device = (VkDevice)0x1;
    CHECK(malphas_vk_taa_history_slot(&r, 7u) == RawHdrSlot); /* no TAA: that target keeps the last frame */
    CHECK(malphas_vk_taa_resize(&r, 64u, 64u) == 0);
    r.taa_post->taa_pipe = r.taa_post->vol_pipe = 1u;

    /* The fourth frame follows a resize. The third is short: a clock of frames times dt would run back there. */
    static const float dt[] = { 0.016f, 0.1f, 0.002f, 0.033f, 0.016f };
    double seconds = 0.0;
    for (uint32_t i = 0u; i < sizeof(dt) / sizeof(dt[0]); ++i) {
        const MalphasFrameState frame = { .frame_index = 7u + i, .dt_seconds = dt[i] };
        const FramePushConstants128GPU pc = { .frame_index = 7u + i };
        if (i == 3u) CHECK(malphas_vk_taa_resize(&r, 64u, 64u) == 0);
        const uint32_t history = malphas_vk_taa_history_slot(&r, frame.frame_index);
        CHECK(history == (i == 0u || i == 3u ? MALPHAS_BINDLESS_INVALID_SLOT : malphas_vk_taa_out_slot(&r, frame.frame_index - 1u)));
        CHECK(history != malphas_vk_taa_out_slot(&r, frame.frame_index));
        malphas_vk_taa_record_volumetrics(&r, (void*)1, &pc, &frame, 0u, 0u, 64u, 64u);
        CHECK(g_push.dt_seconds == (float)seconds);
        seconds += (double)dt[i];
        malphas_vk_taa_record_taa(&r, (void*)1, &pc, &frame, 0u, 0u, 64u, 64u);
    }
    malphas_vk_taa_destroy(&r);
    puts("PASS VK TAA POST | history of the last frame, invalid until written, and a steady fog clock");
    return 0;
}
