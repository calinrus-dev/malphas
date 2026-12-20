#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif

#include "vk_internal.h"
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)

static int32_t malphas_vk_device_init_win32(
    MalphasVkRenderer* r,
    MalphasVkRuntime*  rt,
    MalphasVkCaps*     caps,
    void*              hinstance,
    void*              hwnd
) {
    PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(rt->loader_module);
    if (!gipa) return -2;

    r->rt       = rt;
    r->instance = rt->vk_instance;
    r->phys     = rt->vk_physical_device;
    r->destroy_surface = (PFN_vkDestroySurfaceKHR)gipa(r->instance, "vkDestroySurfaceKHR");

    PFN_vkCreateWin32SurfaceKHR create_win32 =
        (PFN_vkCreateWin32SurfaceKHR)gipa(r->instance, "vkCreateWin32SurfaceKHR");
    if (!create_win32) return -4;

    VkWin32SurfaceCreateInfoKHR wsci;
    memset(&wsci, 0, sizeof(wsci));
    wsci.sType     = VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR;
    wsci.hinstance = hinstance;
    wsci.hwnd      = hwnd;
    if (create_win32(r->instance, &wsci, NULL, &r->surface) != VK_SUCCESS) return -5;
    return malphas_vk_device_init_common(r, caps, gipa);
}

int32_t malphas_vk_renderer_create_win32(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             hinstance,
    void*             hwnd,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device || !rt->has_win32_surface) {
        return -1;
    }
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;

    int32_t rc = malphas_vk_device_init_win32(r, rt, caps, hinstance, hwnd);
    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, NULL, out_renderer);
}

#else

int32_t malphas_vk_renderer_create_win32(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             hinstance,
    void*             hwnd,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
) {
    (void)rt; (void)caps; (void)hinstance; (void)hwnd;
    (void)width; (void)height; (void)shader_dir; (void)out_renderer;
    return -1;
}

#endif /* _WIN32 */
