/* Exercise the Android PAL loader on Linux without probing host audio or Vulkan. */
#define _GNU_SOURCE
#define __ANDROID__ 1
#include "pal_android.c"
#include <assert.h>

int32_t __wrap_malphas_vk_probe(MalphasVkRuntime* rt, MalphasVkCaps* caps) {
    (void)rt; (void)caps;
    return -1;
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
    assert(host->frame_state->frame_index == 1);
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
    malphas_android_push_scroll(app, 1.0f, 0.0f);
    assert(malphas_android_step(app, 0.25f) == -2);
    tick_rc = 0;
    assert(malphas_android_step(app, 0.25f) == 0);
    malphas_android_destroy(app);
    assert(shutdown_count == 1);
    puts("PASS ANDROID LIFECYCLE | core selection, failed init, tick retry and shutdown");
    return 0;
}
