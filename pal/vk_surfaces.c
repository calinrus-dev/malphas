#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif

#include "vk_internal.h"
#include <stdlib.h>
#include <string.h>

static int32_t malphas_vk_device_init_android(
    MalphasVkRenderer* r,
    MalphasVkRuntime*  rt,
    MalphasVkCaps*     caps,
    void*              anative_window
) {
    PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(rt->loader_module);
    if (!gipa) return -2;

    r->rt       = rt;
    r->instance = rt->vk_instance;
    r->phys     = rt->vk_physical_device;
    r->destroy_surface = (PFN_vkDestroySurfaceKHR)gipa(r->instance, "vkDestroySurfaceKHR");

    PFN_vkCreateAndroidSurfaceKHR create_and =
        (PFN_vkCreateAndroidSurfaceKHR)gipa(r->instance, "vkCreateAndroidSurfaceKHR");
    if (!create_and) return -4;

    VkAndroidSurfaceCreateInfoKHR asci;
    memset(&asci, 0, sizeof(asci));
    asci.sType  = VK_STRUCTURE_TYPE_ANDROID_SURFACE_CREATE_INFO_KHR;
    asci.window = anative_window;
    if (create_and(r->instance, &asci, NULL, &r->surface) != VK_SUCCESS) return -5;
    return malphas_vk_device_init_common(r, caps, gipa);
}

int32_t malphas_vk_renderer_create_android_pak(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             anative_window,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    const char*       pak_path,
    void**            out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device ||
        !rt->has_android_surface || !anative_window || !out_renderer) {
        return -1;
    }
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;
    int32_t rc = malphas_vk_device_init_android(r, rt, caps, anative_window);
    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, pak_path, out_renderer);
}

int32_t malphas_vk_renderer_create_android(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    void*             anative_window,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
) {
    return malphas_vk_renderer_create_android_pak(
        rt, caps, anative_window, width, height, shader_dir, NULL, out_renderer
    );
}

int32_t malphas_vk_renderer_create_headless_pak(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    const char*       pak_path,
    void**            out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device || !out_renderer) {
        return -1;
    }
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;
    int32_t rc = malphas_vk_device_init_headless(r, rt, caps);
    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, pak_path, out_renderer);
}

static int32_t malphas_vk_device_init_metal(
    MalphasVkRenderer* r,
    MalphasVkRuntime*  rt,
    MalphasVkCaps*     caps,
    const void*        metal_layer
) {
    PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(rt->loader_module);
    if (!gipa) return -2;

    r->rt       = rt;
    r->instance = rt->vk_instance;
    r->phys     = rt->vk_physical_device;
    r->destroy_surface = (PFN_vkDestroySurfaceKHR)gipa(r->instance, "vkDestroySurfaceKHR");

    PFN_vkCreateMetalSurfaceEXT create_mtl =
        (PFN_vkCreateMetalSurfaceEXT)gipa(r->instance, "vkCreateMetalSurfaceEXT");
    if (!create_mtl) return -4;

    VkMetalSurfaceCreateInfoEXT msci;
    memset(&msci, 0, sizeof(msci));
    msci.sType  = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT;
    msci.pLayer = metal_layer;
    if (create_mtl(r->instance, &msci, NULL, &r->surface) != VK_SUCCESS) return -5;
    return malphas_vk_device_init_common(r, caps, gipa);
}

int32_t malphas_vk_renderer_create_metal(
    MalphasVkRuntime* rt,
    MalphasVkCaps*    caps,
    const void*       metal_layer,
    uint32_t          width,
    uint32_t          height,
    const char*       shader_dir,
    void**            out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device ||
        !rt->has_metal_surface || !metal_layer || !out_renderer) {
        return -1;
    }
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;
    int32_t rc = malphas_vk_device_init_metal(r, rt, caps, metal_layer);
    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, NULL, out_renderer);
}
