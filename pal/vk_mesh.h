#ifndef MALPHAS_VK_MESH_H
#define MALPHAS_VK_MESH_H

/*
 * Cross-platform C11 MPAK0001 / MMSH0001 / MMAT0001 binary asset parser
 * and Vulkan 1.3 multi-mesh TLSF BDA geometry + PBR material pool.
 */
#include "malphas_abi.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_MPAK_MAGIC_U64    0x313030304B41504DULL /* "MPAK0001" */
#define MALPHAS_MBAK_MAGIC_U64    0x313030304B41424DULL /* "MBAK0001" */
#define MALPHAS_MMSH_MAGIC_U64    0x3130303048534D4DULL /* "MMSH0001" */
#define MALPHAS_MMAT_MAGIC_U64    0x3130303054414D4DULL /* "MMAT0001" */
#define MALPHAS_MINST_MAGIC_U64   0x3130303054534E49ULL /* "MINST001" */
#define MALPHAS_MSKIN_MAGIC_U64   0x313030304E494B53ULL /* "MSKIN001" */
#define MALPHAS_MANIM_MAGIC_U64   0x313030304D494E41ULL /* "MANIM001" */
#define MALPHAS_MMORP_MAGIC_U64   0x31303050524F4D4DULL /* "MMORP001" */
#define MALPHAS_ASSET_VERSION_U32 1u
#define MALPHAS_MAX_GPU_MATERIALS 512u
#define MALPHAS_MPAK_KIND_LIGHTS     10u
#define MALPHAS_MAT_FLAG_HAS_ALBEDO   1u
#define MALPHAS_MAT_FLAG_HAS_NRM_ARM  2u
#define MALPHAS_MAT_FLAG_ALPHA_MASK   4u
#define MALPHAS_MAT_FLAG_DOUBLE_SIDED 8u
#define MALPHAS_MAT_FLAG_ALPHA_BLEND  16u
#define MALPHAS_MAT_FLAG_RAW_ALBEDO   32u
#define MALPHAS_MAT_FLAG_TRANSMISSION 64u
#define MALPHAS_MAT_FLAG_EMPTY_ALPHA  128u /* Runtime proof from mip zero. */
#define MALPHAS_MAT_FORWARD (MALPHAS_MAT_FLAG_ALPHA_BLEND | MALPHAS_MAT_FLAG_TRANSMISSION)
#define MALPHAS_INST_FLAG_ALPHA_BLEND 2u

typedef struct GpuVertexAttr32 {
    float normal[3];
    float uv[2];
    float tangent[3];
} GpuVertexAttr32;
MALPHAS_STATIC_ASSERT(sizeof(GpuVertexAttr32) == 32, "GpuVertexAttr32 must be 32 bytes");

typedef struct GpuMaterial32 {
    float albedo[3];
    float roughness;
    float emissive[3];
    float metallic;
} GpuMaterial32;
MALPHAS_STATIC_ASSERT(sizeof(GpuMaterial32) == 32, "GpuMaterial32 must be 32 bytes");

#define MALPHAS_MESH_SPHERE_PROXY 4u
#define MALPHAS_MESH_SKYLIGHT     8u
#define MALPHAS_MESH_HULL         64u /* in open_faces: the box only encloses the mesh, so a ray inside it is free */

typedef struct GpuMeshBounds32 {
    float min_p[3];
    uint32_t proxy_flags;
    float max_p[3];
    uint32_t open_faces; /* faces of the bounds that a flat or open box lacks, as bits -x +x -y +y -z +z, or MALPHAS_MESH_HULL */
} GpuMeshBounds32;
MALPHAS_STATIC_ASSERT(sizeof(GpuMeshBounds32) == 32, "GpuMeshBounds32 must be 32 bytes");

typedef struct MpakHeaderC {
    uint64_t magic;
    uint32_t version;
    uint32_t flags;
    uint32_t entry_count;
    uint32_t reserved0;
    uint64_t toc_offset;
    uint64_t data_offset;
    uint64_t total_size;
    uint64_t toc_checksum;
    uint64_t reserved1;
} MpakHeaderC;
MALPHAS_STATIC_ASSERT(sizeof(MpakHeaderC) == 64, "MpakHeaderC must be 64 bytes");

typedef struct MpakTocEntryC {
    uint64_t path_hash;
    uint64_t data_offset;
    uint64_t data_size;
    uint32_t kind;
    uint32_t flags;
} MpakTocEntryC;
MALPHAS_STATIC_ASSERT(sizeof(MpakTocEntryC) == 32, "MpakTocEntryC must be 32 bytes");

typedef struct MbakManifestC {
    uint64_t magic;
    uint32_t version;
    uint32_t mesh_count;
    uint32_t material_count;
    uint32_t flags;
    uint32_t reserved[10];
} MbakManifestC;
MALPHAS_STATIC_ASSERT(sizeof(MbakManifestC) == 64, "MbakManifestC must be 64 bytes");

typedef struct MmeshHeaderC {
    uint64_t magic;
    uint32_t version;
    uint32_t flags;
    uint32_t vertex_count;
    uint32_t index_count;
    uint32_t meshlet_count;
    uint32_t material_index;
    float    aabb_min[3];
    float    bound_radius;
    float    aabb_max[3];
    uint32_t reserved0;
} MmeshHeaderC;
MALPHAS_STATIC_ASSERT(sizeof(MmeshHeaderC) == 64, "MmeshHeaderC must be 64 bytes");

typedef struct MmatHeaderC {
    uint64_t magic;
    uint32_t version;
    uint32_t material_count;
    uint32_t reserved[4];
} MmatHeaderC;
MALPHAS_STATIC_ASSERT(sizeof(MmatHeaderC) == 32, "MmatHeaderC must be 32 bytes");

typedef struct MinstHeaderC {
    uint64_t magic;
    uint32_t version;
    uint32_t instance_count;
    uint32_t reserved[4];
} MinstHeaderC;
MALPHAS_STATIC_ASSERT(sizeof(MinstHeaderC) == 32, "MinstHeaderC must be 32 bytes");

typedef struct MinstRecord64 {
    float    world[12];
    uint32_t mesh_id;
    uint32_t material_id;
    uint32_t flags;
    uint32_t pad0;
} MinstRecord64;
MALPHAS_STATIC_ASSERT(sizeof(MinstRecord64) == 64, "MinstRecord64 must be 64 bytes");

typedef struct MalphasMpakView {
    const uint8_t* base;
    uint64_t       total_size;
    uint64_t       toc_offset;
    uint64_t       data_offset;
    uint32_t       entry_count;
    uint32_t       flags;
} MalphasMpakView;

typedef struct MalphasMpakSlice {
    const uint8_t* data;
    uint64_t       size;
    uint32_t       kind;
    uint32_t       flags;
} MalphasMpakSlice;

typedef struct MalphasMmeshView {
    MmeshHeaderC           header;
    const float*           positions;
    const GpuVertexAttr32* attrs;
    const uint32_t*        indices;
    const uint32_t*        meshlets;
} MalphasMmeshView;

/* Pure C11 cross-platform asset parsing API */
uint64_t malphas_fnv1a_64(const void* data, size_t len);
int32_t  malphas_mpak_open_mem(const uint8_t* data, size_t size, MalphasMpakView* out);
int32_t  malphas_mpak_find_path(const MalphasMpakView* view, const char* path, MalphasMpakSlice* out);
/* The next three return typed pointers into `data`, which must be 4-byte aligned. malphas_mpak_open_mem checks that
 * payload offsets are multiples of 8, so slices of a pack in an 8-byte aligned buffer qualify. */
int32_t  malphas_mmesh_parse(const uint8_t* data, size_t size, MalphasMmeshView* out);
int32_t  malphas_mmat_parse(const uint8_t* data, size_t size, const GpuMaterial32** out_mats, uint32_t* out_count);
int32_t  malphas_minst_parse(const uint8_t* data, size_t size, const MinstRecord64** out_insts, uint32_t* out_count);
uint32_t malphas_default_pbr_materials(GpuMaterial32* out_mats, uint32_t max_count);

/* Internal Vulkan mesh pool helpers (Linux Vulkan backend) */
struct MalphasVkRenderer;
int32_t malphas_vk_mesh_pool_init(struct MalphasVkRenderer* r, const char* pak_path);
void    malphas_vk_mesh_pool_destroy(struct MalphasVkRenderer* r);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_VK_MESH_H */
