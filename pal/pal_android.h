#ifndef MALPHAS_PAL_ANDROID_H
#define MALPHAS_PAL_ANDROID_H

#include "malphas_abi.h"
#include "vk_bootstrap.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasAndroidApp MalphasAndroidApp;

#define MALPHAS_TOUCH_DOWN   0u
#define MALPHAS_TOUCH_UP     1u
#define MALPHAS_TOUCH_MOVE   2u
#define MALPHAS_TOUCH_CANCEL 3u

MALPHAS_EXPORT void malphas_android_init_host(
    MalphasHostTable*  host,
    MalphasVkCaps*     vk_caps,
    MalphasFrameState* frame,
    MalphasVkRuntime*  vk_rt
);

/* NULL or empty core_so_path selects the linked Player. An explicit path must load.
 * Returns NULL if init, tick or shutdown is missing or core initialization fails.
 * A non-NULL window requires an Android renderer. Failure is logged and returns NULL.
 * A NULL window permits simulation alone if headless rendering is unavailable. */
MALPHAS_EXPORT MalphasAndroidApp* malphas_android_create(
    void*       anative_window,
    uint32_t    width,
    uint32_t    height,
    const char* shader_dir,
    const char* pak_path,
    const char* core_so_path
);

/* Zero if a renderer was created, otherwise the PAL probe or creation error.
 * Returns -1 for a NULL app. A successful simulation step alone does not imply rendering. */
MALPHAS_EXPORT int32_t malphas_android_renderer_status(const MalphasAndroidApp* app);
MALPHAS_EXPORT void    malphas_android_push_touch(MalphasAndroidApp* app, uint32_t action, uint32_t pointer_id, float x, float y);
MALPHAS_EXPORT void    malphas_android_push_scroll(MalphasAndroidApp* app, float dx, float dy);
MALPHAS_EXPORT void    malphas_android_set_dpi(MalphasAndroidApp* app, float dpi_scale);
MALPHAS_EXPORT int32_t malphas_android_resize(MalphasAndroidApp* app, uint32_t width, uint32_t height);
/* Releases the surface and the swapchain. Call it before the window is destroyed. The core, its world and the
 * GPU scene stay. Until the next attach, malphas_android_step does nothing and returns 0.
 * Returns -1 if the app was created without a window. */
MALPHAS_EXPORT int32_t malphas_android_detach_window(MalphasAndroidApp* app);
/* Draws to a new window, and detaches the current one first. On failure the app stays detached and can try again. */
MALPHAS_EXPORT int32_t malphas_android_attach_window(MalphasAndroidApp* app, void* anative_window, uint32_t width, uint32_t height);
/* A failed tick returns its error without drawing, consuming input or advancing the frame. */
MALPHAS_EXPORT int32_t malphas_android_step(MalphasAndroidApp* app, float dt_seconds);
MALPHAS_EXPORT void    malphas_android_destroy(MalphasAndroidApp* app);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_ANDROID_H */
