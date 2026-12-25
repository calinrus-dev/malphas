#ifndef MALPHAS_VK_BOOTSTRAP_H
#define MALPHAS_VK_BOOTSTRAP_H

#include "malphas_abi.h"
#include "pal_bench.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasVkRuntime {
    void*    loader_module;
    void*    vk_instance;
    void*    vk_physical_device;
    char     device_name[256];
    uint32_t has_dynamic_rendering;
    uint32_t has_bda;
    uint32_t has_descriptor_indexing;
    uint32_t has_ray_query;
    uint32_t has_synchronization2;
    uint32_t has_xcb_surface;
    uint32_t has_wayland_surface;
    uint32_t has_win32_surface;
    uint32_t has_android_surface;
    uint32_t has_metal_surface;
    uint32_t has_portability_subset;
} MalphasVkRuntime;

/*
 * Dynamically loads the system Vulkan loader (vulkan-1.dll / libvulkan.so /
 * libMoltenVK.dylib), configures MoltenVK Metal Argument Buffers on macOS,
 * probes Vulkan 1.3+ capabilities, and populates MalphasVkCaps (Tier 1 vs Tier 0).
 * Returns 0 on success, negative error code if no Vulkan ICD is available.
 */
int32_t malphas_vk_probe(MalphasVkRuntime* out_rt, MalphasVkCaps* out_caps);
void    malphas_vk_unload(MalphasVkRuntime* rt);

/*
 * Vulkan 1.3 Dynamic Rendering + BDA + Synchronization2 Workbench renderer.
 * Renders Visibility Buffer (R32G32_UINT + D32_SFLOAT) with 0.00 ms GPU pick
 * readback, resolves Sirius GI into the swapchain, and composites 64B SDF UI quads.
 */
int32_t malphas_vk_renderer_create_xcb(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             xcb_conn,
    uint32_t          xcb_window,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
);
int32_t malphas_vk_renderer_create_wayland(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             wl_display,
    void*             wl_surface,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
);
int32_t malphas_vk_renderer_create_win32(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             hinstance,
    void*             hwnd,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
);
int32_t malphas_vk_renderer_create_android(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             anative_window,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
);
int32_t malphas_vk_renderer_create_android_pak(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             anative_window,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    const char*       pak_path,
    void**            out_renderer
);
/* Drops the surface and the swapchain. Do not draw or resize until malphas_vk_renderer_attach_android succeeds.
 * Both return -1 for a headless renderer. */
int32_t malphas_vk_renderer_detach_window(void* renderer);
int32_t malphas_vk_renderer_attach_android(void* renderer, void* anative_window, uint32_t width, uint32_t height);
int32_t malphas_vk_renderer_create_metal(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    const void*       metal_layer,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
);
int32_t malphas_vk_renderer_create_headless(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
);
int32_t malphas_vk_renderer_create_headless_pak(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    const char*       pak_path,
    void**            out_renderer
);
int32_t  malphas_vk_renderer_resize(void* renderer, uint32_t width, uint32_t height);
int32_t  malphas_vk_renderer_begin_frame(void* renderer, uint64_t frame_index, MalphasVkCaps* caps);
void*    malphas_vk_renderer_ui_buffer_ptr(void* renderer, uint64_t frame_index);
uint32_t malphas_vk_renderer_ui_capacity(void* renderer);
void*    malphas_vk_renderer_guides_buffer_ptr(void* renderer);
void*    malphas_vk_renderer_guides_readback_ptr(void* renderer, uint64_t frame_index);
void*    malphas_vk_renderer_upload_ring_ptr(void* renderer, uint64_t frame_index);
uint32_t malphas_vk_renderer_upload_ring_capacity(void* renderer);
void*    malphas_vk_renderer_camera_buffer_ptr(void* renderer, uint64_t frame_index);
void     malphas_vk_renderer_set_env(void* renderer, const MalphasBenchConfig* bench);
int32_t  malphas_vk_renderer_load_hdri(void* renderer, const char* shader_dir, const char* hdri_path);
int32_t  malphas_vk_renderer_set_skin_palette(void* renderer, uint32_t skin_slot, const float* mat3x4_12f, uint32_t bone_count);
void*    malphas_vk_renderer_render_table_ptr(void* renderer);
void*    malphas_vk_renderer_swarm_table_ptr(void* renderer);
double   malphas_vk_renderer_last_gpu_us(void* renderer);
int32_t  malphas_vk_renderer_upload_ui_atlas(
    void*       renderer,
    const void* rgba_ptr,
    uint32_t    w,
    uint32_t    h
);
int32_t  malphas_vk_renderer_draw_frame(
    void*              renderer,
    MalphasFrameState* frame,
    MalphasVkCaps*     caps,
    uint32_t           selected_entity_id,
    uint32_t           show_guides_overlay,
    uint32_t           vp_x,
    uint32_t           vp_y,
    uint32_t           vp_w,
    uint32_t           vp_h,
    const char*        capture_ppm_path
);
/* Region readback that never waits on the GPU. `pixels` is tightly packed 4-byte texels, or NULL on failure. */
typedef struct MalphasVkCapture {
    const uint8_t* pixels;
    uint32_t       ticket;
    uint32_t       x;
    uint32_t       y;
    uint32_t       width;
    uint32_t       height;
    uint32_t       bgra;
} MalphasVkCapture;
/* Copies the region from the next drawn frame. Returns -1 while another capture is in flight. */
int32_t  malphas_vk_renderer_request_capture(
    void* renderer, uint32_t ticket, uint32_t x, uint32_t y, uint32_t w, uint32_t h
);
/* Returns 1 once per capture, after begin_frame has seen its fence. `pixels` lasts until the next request. */
int32_t  malphas_vk_renderer_poll_capture(void* renderer, MalphasVkCapture* out);
int32_t  malphas_vk_renderer_load_pak(void* renderer, const char* pak_path);
/* Adds the meshes of a .glb to the live pool. Returns 0, or -1 with the pool unchanged and a message in out->message. */
int32_t  malphas_vk_renderer_import_glb(void* renderer, const char* path, MalphasGlbImport* out);
int32_t  malphas_vk_renderer_reload_shaders(void* renderer, const MalphasVkCaps* caps, const char* shader_dir);
int32_t  malphas_vk_renderer_set_swarm(void* renderer, uint32_t count, uint32_t mode);
int32_t  malphas_vk_renderer_write_swarm_voxels(
    void*                         renderer,
    uint32_t                      first_slot,
    const MalphasVoxelInstance32* voxels_ptr,
    uint32_t                      count
);
const MalphasGpuTelemetry* malphas_vk_renderer_telemetry_ptr(void* renderer);
void     malphas_vk_renderer_destroy(void* renderer);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_BOOTSTRAP_H */
