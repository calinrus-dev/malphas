/*
 * pal_resource.h: where a host looks for an asset that is not at its own path.
 */
#ifndef PAL_RESOURCE_H
#define PAL_RESOURCE_H

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define MALPHAS_RESOURCE_PATH_CAP 4096u

typedef struct MalphasResourceRoots {
    const char* pak; /* --pak or MALPHAS_PAK: the showcase pack. */
    const char* dir; /* --resource-dir or MALPHAS_RESOURCE_DIR: the parent of assets/. */
} MalphasResourceRoots;

/* Writes place n (0 or 1) to try for a relative path. Returns 0 when that place does not apply. */
static inline int32_t malphas_resource_candidate(const MalphasResourceRoots* roots, const char* path, uint32_t n, char* out) {
    int len = -1;
    if (path[0] == '/' || path[0] == '\\' || (path[0] != '\0' && path[1] == ':')) return 0;
    if (n == 0u && roots->pak && roots->pak[0] != '\0' &&
        (strcmp(path, "build/assets/showcase.mpak") == 0 ||
         strcmp(path, "assets/showcase.mpak") == 0 ||
         strcmp(path, "showcase.mpak") == 0)) {
        len = snprintf(out, MALPHAS_RESOURCE_PATH_CAP, "%s", roots->pak);
    } else if (n == 1u && roots->dir && roots->dir[0] != '\0') {
        if (strstr(path, "ui_atlas.mui") != NULL) {
            len = snprintf(out, MALPHAS_RESOURCE_PATH_CAP, "%s/assets/ui_atlas.mui", roots->dir);
        } else if (strncmp(path, "assets/", 7u) == 0) {
            len = snprintf(out, MALPHAS_RESOURCE_PATH_CAP, "%s/%s", roots->dir, path);
        }
    }
    return len > 0 && (uint32_t)len < MALPHAS_RESOURCE_PATH_CAP;
}

#endif /* PAL_RESOURCE_H */
