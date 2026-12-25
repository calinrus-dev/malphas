#ifndef MALPHAS_PAL_GLB_MPAK_H
#define MALPHAS_PAL_GLB_MPAK_H

/*
 * Converts a parsed .glb into an MPAK0001 archive that pal/vk_mesh.c and packages/vfs load. The entries
 * and their order follow scripts/malphas_baker.py --instanced: each placed primitive is one mesh in local
 * space, and instances.minst holds one record per node and primitive.
 *
 * Textures are copied, never decoded. Only a KTX2 image that pal/vk_tex.c can upload is packed. A material
 * keeps its factors when a map is left out, except that a missing emission map also clears the emission.
 * The occlusion map has no slot in the renderer. Skins, morph targets, animations and lights are not in
 * PalGlbScene, so they are not packed.
 */
#include "pal_glb.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PalGlbMpakStats {
    uint32_t mesh_count;
    uint32_t instance_count;
    uint32_t material_count;        /* includes the glTF default material when a placed primitive needs it */
    uint32_t texture_count;
    uint32_t skipped_texture_count; /* base color, normal, metallic-roughness and emission maps left out */
    uint32_t vertex_count;
    uint32_t triangle_count;
} PalGlbMpakStats;

typedef struct PalGlbMpak {
    uint8_t*        data;
    size_t          size;
    PalGlbMpakStats stats;
} PalGlbMpak;

/*
 * Both functions return 1 on success. On failure they return 0 with *out or *stats zeroed and a message in
 * err_buf. The buffer given to pal_glb_parse must still be alive, because the scene points into it.
 */
int32_t pal_glb_to_mpak(const PalGlbScene* scene, PalGlbMpak* out, char* err_buf, size_t err_cap);

/* Replaces mpak_path only once the whole archive is written. Paths are UTF-8. */
int32_t pal_glb_file_to_mpak_file(
    const char* glb_path, const char* mpak_path, PalGlbMpakStats* stats, char* err_buf, size_t err_cap
);

/* Releases a converted or zeroed archive and zeroes it. */
void pal_glb_mpak_free(PalGlbMpak* mpak);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_GLB_MPAK_H */
