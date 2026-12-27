#ifndef MALPHAS_PAL_GAMEPAD_H
#define MALPHAS_PAL_GAMEPAD_H

/* Thin adapter over deps/stolas/pal/stolas_gamepad.h for the desktop hosts. */
#include "malphas_abi.h"
#include "stolas_gamepad.h"

#ifdef __cplusplus
extern "C" {
#endif

/* No pad wakes an idle wait: Stolas owns the evdev descriptors, and XInput has nothing to wait on. A host with a pad
 * caps the wait at one frame, or a button could pause the core but never resume it. */
#define MALPHAS_GAMEPAD_IDLE_POLL_MS 16

/* Applies the connection events of a frame to `connected`, which has one bit per pad. */
static inline uint32_t malphas_gamepad_connected(uint32_t connected, const MalphasInputEvent* events, uint32_t count) {
    for (uint32_t i = 0u; i < count; ++i) {
        if (events[i].kind != MALPHAS_EVENT_GAMEPAD_CONN) continue;
        const uint32_t bit = 1u << events[i].code;
        connected = events[i].x > 0.0f ? (connected | bit) : (connected & ~bit);
    }
    return connected;
}

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_GAMEPAD_H */
