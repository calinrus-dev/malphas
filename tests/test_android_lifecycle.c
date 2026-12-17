/* Exercise the Android PAL loader on Linux without probing host audio or Vulkan. */
#define _GNU_SOURCE
#define __ANDROID__ 1
#include "pal_android.h"
static int32_t probe_rc = -5, headless_rc = -7;
static int headless_calls;
#define malphas_vk_renderer_create_headless(...) (++headless_calls, headless_rc)
#include "pal_android.c"
#include <assert.h>

int32_t __wrap_malphas_vk_probe(MalphasVkRuntime* rt, MalphasVkCaps* caps) {
    (void)rt; (void)caps;
    return probe_rc;
}

MalphasAudioHost* __wrap_pal_audio_attach(MalphasHostIoTable* io) {
    (void)io;
    return NULL;
}

static int init_rc = -7, tick_rc = -2, init_count, shutdown_count;
MALPHAS_EXPORT int32_t malphas_init(MalphasHostTable* host) {
    assert(host->platform_id == MALPHAS_PLATFORM_ANDROID);
    ++init_count;
    return init_rc;
}
MALPHAS_EXPORT int32_t malphas_tick(MalphasHostTable* host) {
    assert(host->frame_state->frame_index == 0 && host->frame_state->input_count == 1);
    assert(host->frame_state->time_seconds == 0.25f);
    return tick_rc;
}
MALPHAS_EXPORT void malphas_shutdown(MalphasHostTable* host) {
    assert(host->frame_state->frame_index == (shutdown_count == 0 ? 1u : 0u));
    ++shutdown_count;
}

int main(void) {
    assert(!malphas_android_create(NULL, 640, 360, NULL, NULL, "/dev/null/no-player.so"));
    assert(!malphas_android_create(NULL, 640, 360, NULL, NULL, "libc.so.6"));
    assert(init_count == 0);
    assert(!malphas_android_create(NULL, 640, 360, NULL, NULL, ""));
    assert(init_count == 1 && shutdown_count == 0);
    init_rc = 0;
    MalphasAndroidApp* app = malphas_android_create(NULL, 640, 360, NULL, NULL, NULL);
    assert(app && init_count == 2);
    assert(malphas_android_renderer_status(app) == -5 && headless_calls == 0);
    malphas_android_push_scroll(app, 1.0f, 0.0f);
    assert(malphas_android_step(app, 0.25f) == -2);
    tick_rc = 0;
    assert(malphas_android_step(app, 0.25f) == 0);
    malphas_android_destroy(app);
    assert(shutdown_count == 1);
    /* A window must never fall back to headless, even without Android surface support. */
    assert(!malphas_android_create(&init_count, 640, 360, NULL, NULL, NULL));
    probe_rc = 0;
    assert(!malphas_android_create(&init_count, 640, 360, NULL, NULL, NULL));
    assert(shutdown_count == 3 && headless_calls == 0);
    app = malphas_android_create(NULL, 640, 360, NULL, NULL, NULL);
    assert(app && malphas_android_renderer_status(app) == -7 && headless_calls == 1);
    malphas_android_destroy(app);
    headless_rc = 0; /* A missing handle is never a successful renderer. */
    app = malphas_android_create(NULL, 640, 360, NULL, NULL, NULL);
    assert(app && malphas_android_renderer_status(app) != 0 && headless_calls == 2);
    malphas_android_destroy(app);
    assert(shutdown_count == 5 && malphas_android_renderer_status(NULL) != 0);
    puts("PASS ANDROID LIFECYCLE | core selection, failed init, tick retry, renderer status and shutdown");
    return 0;
}
