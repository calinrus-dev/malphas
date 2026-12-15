#ifndef MALPHAS_PAL_KEYS_H
#define MALPHAS_PAL_KEYS_H

/*
 * Thin forwarding adapter over deps/stolas/pal/stolas_keys.h.
 * Strictly <stdint.h> types only.
 */
#include "malphas_abi.h"
#include "stolas_keys.h"

#define malphas_evdev_to_key   stolas_evdev_to_key
#define malphas_evdev_to_ascii stolas_evdev_to_ascii
#define malphas_evdev_mod_bit  stolas_evdev_mod_bit

#endif /* MALPHAS_PAL_KEYS_H */
