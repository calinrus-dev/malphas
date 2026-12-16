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

MALPHAS_EXPORT MalphasAndroidApp* malphas_android_create(
    void*       anative_window,
    uint32_t    width,
    uint32_t    height,
    const char* shader_dir,
    const char* pak_path,
    const char* core_so_path
);

MALPHAS_EXPORT void    malphas_android_push_touch(MalphasAndroidApp* app, uint32_t action, uint32_t pointer_id, float x, float y);
MALPHAS_EXPORT void    malphas_android_push_scroll(MalphasAndroidApp* app, float dx, float dy);
MALPHAS_EXPORT void    malphas_android_set_dpi(MalphasAndroidApp* app, float dpi_scale);
MALPHAS_EXPORT int32_t malphas_android_resize(MalphasAndroidApp* app, uint32_t width, uint32_t height);
MALPHAS_EXPORT int32_t malphas_android_step(MalphasAndroidApp* app, float dt_seconds);
MALPHAS_EXPORT void    malphas_android_destroy(MalphasAndroidApp* app);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_ANDROID_H */
