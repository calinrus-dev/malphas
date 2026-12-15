#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif
#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
  #define WIN32_LEAN_AND_MEAN
  #include <windows.h>
#else
  #include <dlfcn.h>
#endif

static uint64_t fnv1a_64_cstr(const char* s) {
    uint64_t h = 14695981039346656037ULL;
    while (*s) {
        h ^= (uint8_t)(*s++);
        h *= 1099511628211ULL;
    }
    return h;
}

static void* open_vk_library(void) {
#if defined(_WIN32)
    return (void*)LoadLibraryA("vulkan-1.dll");
#elif defined(__APPLE__)
    setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", 1);
    void* h = dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!h) h = dlopen("libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);
    return h;
#else
    void* h = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!h) h = dlopen("libvulkan.so", RTLD_NOW | RTLD_LOCAL);
    return h;
#endif
}

PFN_vkGetInstanceProcAddr malphas_vk_load_gipa(void* mod) {
#if defined(_WIN32)
    return (PFN_vkGetInstanceProcAddr)(void*)GetProcAddress((HMODULE)mod, "vkGetInstanceProcAddr");
#else
    void* sym = dlsym(mod, "vkGetInstanceProcAddr");
    PFN_vkGetInstanceProcAddr fn = NULL;
    memcpy(&fn, &sym, sizeof(fn));
    return fn;
#endif
}

int32_t malphas_vk_probe(MalphasVkRuntime* out_rt, MalphasVkCaps* out_caps) {
    memset(out_rt, 0, sizeof(*out_rt));
    memset(out_caps, 0, sizeof(*out_caps));

    out_rt->loader_module = open_vk_library();
    if (!out_rt->loader_module) {
        return -1;
    }

    PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(out_rt->loader_module);
    if (!gipa) {
        malphas_vk_unload(out_rt);
        return -2;
    }

    PFN_vkEnumerateInstanceVersion enum_ver =
        (PFN_vkEnumerateInstanceVersion)gipa(NULL, "vkEnumerateInstanceVersion");
    uint32_t loader_ver = VK_MAKE_API_VERSION(0, 1, 0, 0);
    if (enum_ver) {
        enum_ver(&loader_ver);
    }

    PFN_vkCreateInstance create_inst = (PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance");
    if (!create_inst) {
        malphas_vk_unload(out_rt);
        return -3;
    }

    VkApplicationInfo app_info;
    memset(&app_info, 0, sizeof(app_info));
    app_info.sType              = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app_info.pApplicationName   = "MalphasEngine";
    app_info.applicationVersion = 1u;
    app_info.pEngineName        = "Malphas";
    app_info.engineVersion      = 1u;
    app_info.apiVersion         = loader_ver >= VK_MAKE_API_VERSION(0, 1, 3, 0)
                                    ? VK_MAKE_API_VERSION(0, 1, 3, 0)
                                    : VK_MAKE_API_VERSION(0, 1, 2, 0);

    const char* inst_exts[4] = { NULL, NULL, NULL, NULL };
    uint32_t inst_ext_count = 0u;

    VkInstanceCreateInfo ci;
    memset(&ci, 0, sizeof(ci));
    ci.sType            = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ci.pApplicationInfo = &app_info;

#if defined(__APPLE__)
    inst_exts[inst_ext_count++] = "VK_KHR_portability_enumeration";
    ci.flags = VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
#elif defined(_WIN32)
    PFN_vkEnumerateInstanceExtensionProperties enum_iexts =
        (PFN_vkEnumerateInstanceExtensionProperties)gipa(NULL, "vkEnumerateInstanceExtensionProperties");
    uint32_t avail_iext_count = 0u;
    uint32_t has_khr_surface = 0u;
    uint32_t has_khr_win32 = 0u;
    if (enum_iexts && enum_iexts(NULL, &avail_iext_count, NULL) == VK_SUCCESS && avail_iext_count > 0u) {
        VkExtensionProperties* iexts =
            (VkExtensionProperties*)malloc((size_t)avail_iext_count * sizeof(VkExtensionProperties));
        if (iexts) {
            if (enum_iexts(NULL, &avail_iext_count, iexts) == VK_SUCCESS) {
                for (uint32_t i = 0; i < avail_iext_count; ++i) {
                    if (strcmp(iexts[i].extensionName, "VK_KHR_surface") == 0) has_khr_surface = 1u;
                    else if (strcmp(iexts[i].extensionName, "VK_KHR_win32_surface") == 0) has_khr_win32 = 1u;
                }
            }
            free(iexts);
        }
    }
    if (has_khr_surface && has_khr_win32) {
        inst_exts[inst_ext_count++] = "VK_KHR_surface";
        inst_exts[inst_ext_count++] = "VK_KHR_win32_surface";
        out_rt->has_win32_surface = 1u;
    }
#elif !defined(__ANDROID__)
    PFN_vkEnumerateInstanceExtensionProperties enum_iexts =
        (PFN_vkEnumerateInstanceExtensionProperties)gipa(NULL, "vkEnumerateInstanceExtensionProperties");
    uint32_t avail_iext_count = 0u;
    uint32_t has_khr_surface = 0u;
    uint32_t has_khr_xcb = 0u;
    uint32_t has_khr_wayland = 0u;
    if (enum_iexts && enum_iexts(NULL, &avail_iext_count, NULL) == VK_SUCCESS && avail_iext_count > 0u) {
        VkExtensionProperties* iexts =
            (VkExtensionProperties*)malloc((size_t)avail_iext_count * sizeof(VkExtensionProperties));
        if (iexts) {
            if (enum_iexts(NULL, &avail_iext_count, iexts) == VK_SUCCESS) {
                for (uint32_t i = 0; i < avail_iext_count; ++i) {
                    if (strcmp(iexts[i].extensionName, "VK_KHR_surface") == 0) has_khr_surface = 1u;
                    else if (strcmp(iexts[i].extensionName, "VK_KHR_xcb_surface") == 0) has_khr_xcb = 1u;
                    else if (strcmp(iexts[i].extensionName, "VK_KHR_wayland_surface") == 0) has_khr_wayland = 1u;
                }
            }
            free(iexts);
        }
    }
    if (has_khr_surface && (has_khr_wayland || has_khr_xcb)) {
        inst_exts[inst_ext_count++] = "VK_KHR_surface";
        if (has_khr_wayland) {
            inst_exts[inst_ext_count++] = "VK_KHR_wayland_surface";
            out_rt->has_wayland_surface = 1u;
        }
        if (has_khr_xcb) {
            inst_exts[inst_ext_count++] = "VK_KHR_xcb_surface";
            out_rt->has_xcb_surface = 1u;
        }
    }
#endif

    ci.enabledExtensionCount   = inst_ext_count;
    ci.ppEnabledExtensionNames = inst_ext_count > 0u ? inst_exts : NULL;

    VkInstance inst = NULL;
    if (create_inst(&ci, NULL, &inst) != VK_SUCCESS || !inst) {
        malphas_vk_unload(out_rt);
        return -4;
    }
    out_rt->vk_instance = inst;

    PFN_vkEnumeratePhysicalDevices enum_devs =
        (PFN_vkEnumeratePhysicalDevices)gipa(inst, "vkEnumeratePhysicalDevices");
    PFN_vkGetPhysicalDeviceProperties get_props =
        (PFN_vkGetPhysicalDeviceProperties)gipa(inst, "vkGetPhysicalDeviceProperties");
    PFN_vkGetPhysicalDeviceProperties2 get_props2 =
        (PFN_vkGetPhysicalDeviceProperties2)gipa(inst, "vkGetPhysicalDeviceProperties2");
    PFN_vkEnumerateDeviceExtensionProperties enum_exts =
        (PFN_vkEnumerateDeviceExtensionProperties)gipa(inst, "vkEnumerateDeviceExtensionProperties");
    PFN_vkGetPhysicalDeviceMemoryProperties get_mem_props =
        (PFN_vkGetPhysicalDeviceMemoryProperties)gipa(inst, "vkGetPhysicalDeviceMemoryProperties");
    PFN_vkGetPhysicalDeviceQueueFamilyProperties get_qfp =
        (PFN_vkGetPhysicalDeviceQueueFamilyProperties)gipa(inst, "vkGetPhysicalDeviceQueueFamilyProperties");

    uint32_t dev_count = 0;
    if (!enum_devs || enum_devs(inst, &dev_count, NULL) != VK_SUCCESS || dev_count == 0) {
        malphas_vk_unload(out_rt);
        return -5;
    }

    VkPhysicalDevice devs[16];
    if (dev_count > 16u) dev_count = 16u;
    enum_devs(inst, &dev_count, devs);

    /* Prefer discrete GPU (deviceType == 2), fallback to integrated (deviceType == 1) */
    VkPhysicalDevice best_dev = devs[0];
    VkPhysicalDeviceProperties best_props;
    memset(&best_props, 0, sizeof(best_props));
    for (uint32_t i = 0; i < dev_count; ++i) {
        VkPhysicalDeviceProperties p;
        get_props(devs[i], &p);
        if (i == 0 || p.deviceType == 2u) {
            best_dev   = devs[i];
            best_props = p;
            if (p.deviceType == 2u) break;
        }
    }

    out_rt->vk_physical_device = best_dev;
    memcpy(out_rt->device_name, best_props.deviceName, sizeof(out_rt->device_name) - 1u);

    uint32_t subgroup_size = 32u;
    if (get_props2) {
        VkPhysicalDeviceSubgroupProperties sg;
        VkPhysicalDeviceProperties2 p2;
        memset(&sg, 0, sizeof(sg));
        memset(&p2, 0, sizeof(p2));
        sg.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES;
        p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
        p2.pNext = &sg;
        get_props2(best_dev, &p2);
        if (sg.subgroupSize != 0u) subgroup_size = sg.subgroupSize;
    }

    const uint32_t is_vk13 = best_props.apiVersion >= VK_MAKE_API_VERSION(0, 1, 3, 0);
    out_rt->has_dynamic_rendering   = is_vk13;
    out_rt->has_bda                 = is_vk13;
    out_rt->has_descriptor_indexing = is_vk13;
    out_rt->has_synchronization2    = is_vk13;

    uint32_t ext_count = 0;
    if (enum_exts && enum_exts(best_dev, NULL, &ext_count, NULL) == VK_SUCCESS && ext_count > 0) {
        VkExtensionProperties* exts =
            (VkExtensionProperties*)malloc((size_t)ext_count * sizeof(VkExtensionProperties));
        if (exts) {
            if (enum_exts(best_dev, NULL, &ext_count, exts) == VK_SUCCESS) {
                for (uint32_t i = 0; i < ext_count; ++i) {
                    const char* n = exts[i].extensionName;
                    if (strcmp(n, "VK_KHR_ray_query") == 0) out_rt->has_ray_query = 1u;
                    else if (strcmp(n, "VK_KHR_dynamic_rendering") == 0) out_rt->has_dynamic_rendering = 1u;
                    else if (strcmp(n, "VK_KHR_buffer_device_address") == 0) out_rt->has_bda = 1u;
                    else if (strcmp(n, "VK_EXT_descriptor_indexing") == 0) out_rt->has_descriptor_indexing = 1u;
                    else if (strcmp(n, "VK_KHR_synchronization2") == 0) out_rt->has_synchronization2 = 1u;
                }
            }
            free(exts);
        }
    }

    uint64_t vram_bytes = 0ULL;
    uint32_t transfer_caps = 0u;
    const uint32_t is_uma = (best_props.deviceType == 1u) ? 1u : 0u;

    if (get_mem_props) {
        VkPhysicalDeviceMemoryProperties mp;
        memset(&mp, 0, sizeof(mp));
        get_mem_props(best_dev, &mp);
        for (uint32_t i = 0; i < mp.memoryHeapCount && i < 16u; ++i) {
            if (mp.memoryHeaps[i].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) {
                vram_bytes += mp.memoryHeaps[i].size;
            }
        }
        const VkFlags rebar_req = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        const VkFlags uma_req   = rebar_req | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const uint64_t rebar_min_bytes = 256ULL * 1024ULL * 1024ULL;
        for (uint32_t i = 0; i < mp.memoryTypeCount && i < 32u; ++i) {
            const VkFlags pf = mp.memoryTypes[i].propertyFlags;
            const uint32_t hi = mp.memoryTypes[i].heapIndex;
            if (is_uma && ((pf & uma_req) == uma_req)) {
                transfer_caps |= MALPHAS_VK_CAP_UMA_COHERENT;
            }
            if (((pf & rebar_req) == rebar_req) && hi < mp.memoryHeapCount &&
                mp.memoryHeaps[hi].size >= rebar_min_bytes) {
                transfer_caps |= MALPHAS_VK_CAP_REBAR;
            }
        }
    }

    if (get_qfp) {
        uint32_t qcount = 0u;
        get_qfp(best_dev, &qcount, NULL);
        if (qcount > 16u) qcount = 16u;
        if (qcount > 0u) {
            VkQueueFamilyProperties qfps[16];
            memset(qfps, 0, sizeof(qfps));
            get_qfp(best_dev, &qcount, qfps);
            for (uint32_t i = 0; i < qcount; ++i) {
                if ((qfps[i].queueFlags & VK_QUEUE_TRANSFER_BIT) != 0u &&
                    (qfps[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) == 0u) {
                    transfer_caps |= MALPHAS_VK_CAP_ASYNC_TRANSFER;
                    break;
                }
            }
        }
    }

    out_caps->api_version       = best_props.apiVersion;
    out_caps->hw_ray_query      = out_rt->has_ray_query;
    out_caps->subgroup_size     = subgroup_size;
    out_caps->unified_memory    = is_uma;
    out_caps->vram_bytes        = vram_bytes;
    out_caps->device_name_hash  = fnv1a_64_cstr(out_rt->device_name);
    out_caps->transfer_caps     = transfer_caps;
    out_caps->max_gpu_instances = MAX_SCENE_INSTANCES;
    return 0;
}

void malphas_vk_unload(MalphasVkRuntime* rt) {
    if (!rt) return;
    if (rt->vk_instance && rt->loader_module) {
        PFN_vkGetInstanceProcAddr gipa = malphas_vk_load_gipa(rt->loader_module);
        if (gipa) {
            PFN_vkDestroyInstance destroy_inst =
                (PFN_vkDestroyInstance)gipa(rt->vk_instance, "vkDestroyInstance");
            if (destroy_inst) destroy_inst(rt->vk_instance, NULL);
        }
        rt->vk_instance = NULL;
    }
    if (rt->loader_module) {
#if defined(_WIN32)
        FreeLibrary((HMODULE)rt->loader_module);
#else
        dlclose(rt->loader_module);
#endif
        rt->loader_module = NULL;
    }
}

#if defined(__APPLE__) || defined(__ANDROID__)

int32_t malphas_vk_renderer_create_xcb(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, void* xcb_conn, uint32_t xcb_window,
    uint32_t width, uint32_t height, const char* shader_dir, void** out_renderer
) {
    (void)rt; (void)caps; (void)xcb_conn; (void)xcb_window;
    (void)width; (void)height; (void)shader_dir; (void)out_renderer;
    return -1;
}

int32_t malphas_vk_renderer_create_wayland(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, void* wl_display, void* wl_surface,
    uint32_t width, uint32_t height, const char* shader_dir, void** out_renderer
) {
    (void)rt; (void)caps; (void)wl_display; (void)wl_surface;
    (void)width; (void)height; (void)shader_dir; (void)out_renderer;
    return -1;
}

int32_t malphas_vk_renderer_resize(void* renderer, uint32_t width, uint32_t height) {
    (void)renderer; (void)width; (void)height;
    return -1;
}

int32_t malphas_vk_renderer_begin_frame(void* renderer, uint64_t frame_index, MalphasVkCaps* caps) {
    (void)renderer; (void)frame_index; (void)caps;
    return -1;
}

void*    malphas_vk_renderer_ui_buffer_ptr(void* renderer, uint64_t frame_index)   { (void)renderer; (void)frame_index; return NULL; }
uint32_t malphas_vk_renderer_ui_capacity(void* renderer)                           { (void)renderer; return 0u; }
void*    malphas_vk_renderer_guides_buffer_ptr(void* renderer)                     { (void)renderer; return NULL; }
void*    malphas_vk_renderer_guides_readback_ptr(void* renderer, uint64_t frame_index) { (void)renderer; (void)frame_index; return NULL; }
void*    malphas_vk_renderer_upload_ring_ptr(void* renderer, uint64_t frame_index) { (void)renderer; (void)frame_index; return NULL; }
uint32_t malphas_vk_renderer_upload_ring_capacity(void* renderer)                  { (void)renderer; return 0u; }
void*    malphas_vk_renderer_camera_buffer_ptr(void* renderer, uint64_t frame_index) { (void)renderer; (void)frame_index; return NULL; }
int32_t  malphas_vk_renderer_upload_ui_atlas(void* renderer, const void* rgba_ptr, uint32_t w, uint32_t h) {
    (void)renderer; (void)rgba_ptr; (void)w; (void)h;
    return -1;
}

int32_t malphas_vk_renderer_draw_frame(
    void* renderer, MalphasFrameState* frame, MalphasVkCaps* caps, uint32_t selected_entity_id,
    uint32_t show_guides_overlay, uint32_t vp_x, uint32_t vp_y, uint32_t vp_w, uint32_t vp_h,
    const char* capture_ppm_path
) {
    (void)renderer; (void)frame; (void)caps; (void)selected_entity_id; (void)show_guides_overlay;
    (void)vp_x; (void)vp_y; (void)vp_w; (void)vp_h; (void)capture_ppm_path;
    return -1;
}

const MalphasGpuTelemetry* malphas_vk_renderer_telemetry_ptr(void* renderer) { (void)renderer; return NULL; }
void malphas_vk_renderer_destroy(void* renderer) { (void)renderer; }

#endif /* __APPLE__ || __ANDROID__ */
