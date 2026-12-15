#ifndef MALPHAS_PAL_KEYS_H
#define MALPHAS_PAL_KEYS_H

/*
 * Shared Linux evdev keycode -> cross-platform MALPHAS_KEY_* and ASCII text
 * normalization helpers (used by both native Wayland and XCB fallback).
 * Strictly <stdint.h> types only.
 */
#include "malphas_abi.h"

static inline uint32_t malphas_evdev_to_key(uint32_t ev) {
    switch (ev) {
        case 1u:   return MALPHAS_KEY_ESC;
        case 2u:   return (uint32_t)'1';
        case 3u:   return (uint32_t)'2';
        case 4u:   return (uint32_t)'3';
        case 5u:   return (uint32_t)'4';
        case 6u:   return (uint32_t)'5';
        case 7u:   return (uint32_t)'6';
        case 8u:   return (uint32_t)'7';
        case 9u:   return (uint32_t)'8';
        case 10u:  return (uint32_t)'9';
        case 11u:  return (uint32_t)'0';
        case 14u:  return MALPHAS_KEY_BACKSPACE;
        case 15u:  return MALPHAS_KEY_TAB;
        case 16u:  return (uint32_t)'Q';
        case 17u:  return (uint32_t)'W';
        case 18u:  return (uint32_t)'E';
        case 19u:  return (uint32_t)'R';
        case 20u:  return (uint32_t)'T';
        case 21u:  return (uint32_t)'Y';
        case 22u:  return (uint32_t)'U';
        case 23u:  return (uint32_t)'I';
        case 24u:  return (uint32_t)'O';
        case 25u:  return (uint32_t)'P';
        case 28u:  return MALPHAS_KEY_ENTER;
        case 30u:  return (uint32_t)'A';
        case 31u:  return (uint32_t)'S';
        case 32u:  return (uint32_t)'D';
        case 33u:  return (uint32_t)'F';
        case 34u:  return (uint32_t)'G';
        case 35u:  return (uint32_t)'H';
        case 36u:  return (uint32_t)'J';
        case 37u:  return (uint32_t)'K';
        case 38u:  return (uint32_t)'L';
        case 41u:  return (uint32_t)'`';
        case 44u:  return (uint32_t)'Z';
        case 45u:  return (uint32_t)'X';
        case 46u:  return (uint32_t)'C';
        case 47u:  return (uint32_t)'V';
        case 48u:  return (uint32_t)'B';
        case 49u:  return (uint32_t)'N';
        case 50u:  return (uint32_t)'M';
        case 57u:  return MALPHAS_KEY_SPACE;
        case 59u:  return MALPHAS_KEY_F1;
        case 71u:  return (uint32_t)'7';
        case 72u:  return (uint32_t)'8';
        case 73u:  return (uint32_t)'9';
        case 75u:  return (uint32_t)'4';
        case 76u:  return (uint32_t)'5';
        case 77u:  return (uint32_t)'6';
        case 79u:  return (uint32_t)'1';
        case 80u:  return (uint32_t)'2';
        case 81u:  return (uint32_t)'3';
        case 82u:  return (uint32_t)'0';
        case 87u:  return MALPHAS_KEY_F11;
        case 88u:  return MALPHAS_KEY_F12;
        case 96u:  return MALPHAS_KEY_ENTER;
        case 102u: return MALPHAS_KEY_HOME;
        case 103u: return MALPHAS_KEY_UP;
        case 105u: return MALPHAS_KEY_LEFT;
        case 106u: return MALPHAS_KEY_RIGHT;
        case 107u: return MALPHAS_KEY_END;
        case 108u: return MALPHAS_KEY_DOWN;
        case 111u: return MALPHAS_KEY_DELETE;
        default:   return MALPHAS_KEY_NONE;
    }
}

static inline uint32_t malphas_evdev_to_ascii(uint32_t ev, uint32_t shift_down) {
    static const uint8_t num_lo[10] = { '1','2','3','4','5','6','7','8','9','0' };
    static const uint8_t num_hi[10] = { '!','@','#','$','%','^','&','*','(',')' };
    if (ev >= 2u && ev <= 11u) {
        return shift_down ? (uint32_t)num_hi[ev - 2u] : (uint32_t)num_lo[ev - 2u];
    }
    uint32_t k = malphas_evdev_to_key(ev);
    if (k >= (uint32_t)'A' && k <= (uint32_t)'Z') {
        return shift_down ? k : (k + 32u);
    }
    switch (ev) {
        case 12u: return shift_down ? (uint32_t)'_' : (uint32_t)'-';
        case 13u: return shift_down ? (uint32_t)'+' : (uint32_t)'=';
        case 26u: return shift_down ? (uint32_t)'{' : (uint32_t)'[';
        case 27u: return shift_down ? (uint32_t)'}' : (uint32_t)']';
        case 39u: return shift_down ? (uint32_t)':' : (uint32_t)';';
        case 40u: return shift_down ? (uint32_t)'"' : (uint32_t)'\'';
        case 41u: return shift_down ? (uint32_t)'~' : (uint32_t)'`';
        case 43u: return shift_down ? (uint32_t)'|' : (uint32_t)'\\';
        case 51u: return shift_down ? (uint32_t)'<' : (uint32_t)',';
        case 52u: return shift_down ? (uint32_t)'>' : (uint32_t)'.';
        case 53u: return shift_down ? (uint32_t)'?' : (uint32_t)'/';
        case 57u: return (uint32_t)' ';
        case 74u: return (uint32_t)'-';
        case 78u: return (uint32_t)'+';
        case 83u: return (uint32_t)'.';
        default:
            if (ev >= 71u && ev <= 82u && k >= (uint32_t)'0' && k <= (uint32_t)'9') {
                return k;
            }
            return 0u;
    }
}

static inline uint32_t malphas_evdev_mod_bit(uint32_t ev) {
    if (ev == 42u || ev == 54u) return MALPHAS_MOD_SHIFT;
    if (ev == 29u || ev == 97u) return MALPHAS_MOD_CTRL;
    if (ev == 56u || ev == 100u) return MALPHAS_MOD_ALT;
    return 0u;
}

#endif /* MALPHAS_PAL_KEYS_H */
