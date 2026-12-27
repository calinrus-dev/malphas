#ifndef MALPHAS_PAL_ARGS_H
#define MALPHAS_PAL_ARGS_H

/* Command-line rules that the POSIX and Win32 hosts share. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* Takes an argument that is not a known option. Returns the exit code of the host, or -1 for a core path. */
static inline int32_t pal_unclaimed_arg(const char* arg) {
    if (arg[0] != '-') return -1;
    if (strcmp(arg, "-h") != 0 && strcmp(arg, "--help") != 0) {
        fprintf(stderr, "error: unknown option or missing value: %s (see --help)\n", arg);
        return 2;
    }
    fputs(
        "usage: malphas_pal [options] [core library]\n"
        "\n"
        "  --core FILE          core library to run, Workbench or Player\n"
        "  --project DIR        folder with malphas.project\n"
        "  --shaders DIR        compiled SPIR-V modules\n"
        "  --pak FILE           scene pack, or @builtin\n"
        "  --resource-dir DIR   folder that holds assets/\n"
        "  --width N            window or image width\n"
        "  --height N           window or image height\n"
        "  --fullscreen         open the window in fullscreen\n"
        "  --max-frames N       exit after N frames\n"
        "  --headless-render    draw without a window\n"
        "  --screenshot FILE    write the last frame as PPM\n"
        "  --headless-check     print the Vulkan device and exit\n"
        "  --check-player       run init, one tick and shutdown, then exit\n"
        "  -h, --help           print this text and exit\n",
        stdout
    );
    return 0;
}

/* The Player core is libmalphas_player.* in a bundle and host-player/libmalphas_core.* in a checkout.
 * Folders above those two names belong to the user and may contain the word too. */
static inline int32_t pal_core_is_player(const char* core_path) {
    const char* tail = core_path;
    const char* name = core_path;
    for (const char* p = core_path; *p != '\0'; ++p) {
        if (*p != '/' && *p != '\\') continue;
        tail = name;
        name = p + 1;
    }
    return strstr(tail, "player") != NULL;
}

static inline const char* pal_window_title(const char* core_path) {
    return pal_core_is_player(core_path) ? "Malphas Player" : "Malphas Workbench";
}

#endif
