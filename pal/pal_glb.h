#ifndef MALPHAS_PAL_GLB_H
#define MALPHAS_PAL_GLB_H

/*
 * Binary glTF 2.0 (.glb) parser. Input bytes are untrusted: a file either parses completely or is
 * rejected with a message. Accepts triangle lists whose buffer is the embedded BIN chunk. Rejects
 * sparse accessors, external buffers, other primitive modes and any extensionsRequired entry except
 * KHR_texture_basisu, EXT_texture_webp and KHR_materials_emissive_strength. Skins, morph targets,
 * animations, cameras and lights are not extracted.
 */
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define PAL_GLB_MAX_JSON_BYTES  0x04000000u /* 64 MiB */
#define PAL_GLB_MAX_ALLOC_BYTES 0x80000000u /* 2 GiB for the scene and every load table */
#define PAL_GLB_MAX_UV_SETS     2u

enum { PAL_GLB_ALPHA_OPAQUE = 0, PAL_GLB_ALPHA_MASK = 1, PAL_GLB_ALPHA_BLEND = 2 };

enum {
    PAL_GLB_IMAGE_NONE = 0, PAL_GLB_IMAGE_PNG = 1, PAL_GLB_IMAGE_JPEG = 2, PAL_GLB_IMAGE_KTX2 = 3, PAL_GLB_IMAGE_WEBP = 4
};

/* data is a slice of the buffer given to pal_glb_parse. Without a texture, image_index is -1 and data is NULL. A texture
 * with a PNG or JPEG image beside its KTX2 or WebP one gives the first. */
typedef struct PalGlbTextureRef {
    const uint8_t* data;
    size_t         size;
    int32_t        image_index;
    uint32_t       format;   /* PAL_GLB_IMAGE_* */
    uint32_t       uv_set;   /* index into PalGlbPrimitive.uvs, which is NULL if the primitive lacks that set */
    float          scale;    /* normal scale or occlusion strength, 1 for the other maps */
} PalGlbTextureRef;

typedef struct PalGlbMaterial {
    char*            name;
    float            base_color[4];
    float            emissive[3];
    float            emissive_strength;
    float            metallic;
    float            roughness;
    float            alpha_cutoff;
    uint32_t         alpha_mode; /* PAL_GLB_ALPHA_* */
    uint32_t         double_sided;
    PalGlbTextureRef base_color_texture;
    PalGlbTextureRef metallic_roughness_texture;
    PalGlbTextureRef normal_texture;
    PalGlbTextureRef occlusion_texture;
    PalGlbTextureRef emissive_texture;
} PalGlbMaterial;

typedef struct PalGlbPrimitive {
    float*    positions;                 /* xyz per vertex */
    float*    normals;                   /* xyz per vertex. Never NULL */
    float*    tangents;                  /* xyzw per vertex. NULL unless the file has both NORMAL and TANGENT */
    float*    uvs[PAL_GLB_MAX_UV_SETS];  /* uv per vertex. NULL without TEXCOORD_n */
    uint32_t* indices;                   /* index_count is a multiple of 3 and every index < vertex_count */
    uint32_t  vertex_count;
    uint32_t  index_count;
    int32_t   material_index;            /* -1 selects the glTF default material */
    uint32_t  normals_generated;         /* smooth across shared vertices, flat for non-indexed triangles */
} PalGlbPrimitive;

typedef struct PalGlbMesh {
    char*    name;
    uint32_t first_primitive;
    uint32_t primitive_count;
} PalGlbMesh;

typedef struct PalGlbNode {
    char*    name;
    int32_t  parent_index; /* -1 for a root */
    int32_t  mesh_index;   /* -1 without a mesh */
    uint32_t in_scene;     /* reachable from the default scene. 1 for every node of a file without scenes */
    float    local[16];    /* column-major */
    float    world[16];    /* column-major */
} PalGlbNode;

/* Names are UTF-8, and NULL when the file gives none. */
typedef struct PalGlbScene {
    PalGlbMesh*      meshes;
    PalGlbPrimitive* primitives;
    PalGlbMaterial*  materials;
    PalGlbNode*      nodes;
    uint32_t         mesh_count;
    uint32_t         primitive_count;
    uint32_t         material_count;
    uint32_t         node_count;
} PalGlbScene;

/*
 * Returns 1 on success. Returns 0 with *out zeroed and a message in err_buf on failure. The previous
 * contents of *out are overwritten without being freed. data must outlive the texture slices in *out.
 */
int32_t pal_glb_parse(const uint8_t* data, size_t size, PalGlbScene* out, char* err_buf, size_t err_cap);

/* Releases a parsed or zeroed scene and zeroes it. */
void pal_glb_free(PalGlbScene* scene);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_GLB_H */
