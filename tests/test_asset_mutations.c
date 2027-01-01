/*
 * Truncation at every byte and seeded mutation of mpak, mmesh, mmat, KTX2, MTEX, minst, mskin, mmorph, manim and WAV,
 * and a version one above the current one for each Malphas format. Inputs are exact heap blocks so that ASan reports any
 * read past the end. The skin loader runs whole, with host memory for its GPU buffers. The WAV reader is the Phoenix file
 * streamer. The clips of a project go through the Mojo parser of phx_audio/wav_mem.mojo.
 */
#define _POSIX_C_SOURCE 200809L
#include <sched.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const uint8_t* g_wav;
static size_t         g_wav_size;
#define fopen(path, mode) ((void)(path), fmemopen((void*)(uintptr_t)g_wav, g_wav_size, mode))
#include "../deps/phoenix/pal/phx_audio_stream.c"
#undef fopen

#undef MALPHAS_RG_STANDALONE /* the pure parsers link without Vulkan, the skin loader is in the other half */
#include "vk_internal.h"
#define fprintf(...) ((void)0) /* one line for each accepted skin */
#include "../pal/vk_skin.c"
#undef fprintf
#include "../pal/vk_skin_instances.c"
#include "vk_tex.h"
#include "mutation.h"

#define CHECK(cond, msg)                                                             \
    do {                                                                             \
        if (!(cond)) {                                                               \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);          \
            return -1;                                                               \
        }                                                                            \
    } while (0)

#define MUTATIONS 6000u
#define VERTICES  3u
#define JOINTS    2u
#define KEYS      4u

/* ---- Stand-ins for the renderer and the audio ring ---- */

int32_t malphas_vk_create_bda_buffer_ex(
    MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, VkFlags preferred_props,
    VkFlags fallback_props, uint32_t map_it, BdaBuffer* out
) {
    (void)r; (void)usage; (void)preferred_props; (void)fallback_props; (void)map_it;
    out->mapped = malloc((size_t)size);
    out->size   = size;
    return out->mapped ? 0 : -1;
}
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) { (void)r; free(b->mapped); memset(b, 0, sizeof(*b)); }
VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file) { (void)r; (void)dir; (void)file; return 0; }
void malphas_vk_rt_refit_blases(MalphasVkRenderer* r, VkCommandBuffer cb, const uint32_t* meshes, uint32_t count) {
    (void)r; (void)cb; (void)meshes; (void)count;
}
int32_t malphas_vk_rt_build_posed(MalphasVkRenderer* r, VkCommandBuffer cb, PosedBlas* blas, uint32_t count, BdaBuffer* scratch) {
    (void)r; (void)cb; (void)blas; (void)count; (void)scratch;
    return 0;
}
void malphas_vk_rt_swap_posed(MalphasVkRenderer* r, uint32_t mesh, PosedBlas* blas) { (void)r; (void)mesh; (void)blas; }
void malphas_vk_rt_destroy_posed(MalphasVkRenderer* r, PosedBlas* blas) { (void)r; (void)blas; }

uint32_t phx_audio_spsc_push(PhxAudioSpscView* ring, const void* items, uint32_t count) { (void)ring; (void)items; return count; }

/* ---- One loader for each format: 1 accepted, 0 rejected, -1 broken contract ---- */

static volatile uint32_t g_sink;

static void read_all(const void* data, size_t size) {
    for (size_t i = 0u; i < size; ++i) g_sink += ((const uint8_t*)data)[i];
}

static int load_texture(const uint8_t* data, size_t size) {
    MalphasMtexView v;
    if (malphas_mtex_parse(data, size, &v) != 0) return 0;
    CHECK(v.header.mip_count - 1u < MALPHAS_MTEX_MAX_MIPS, "mip count out of range");
    for (uint32_t m = 0u; m < v.header.mip_count; ++m) {
        CHECK(v.mip_widths[m] - 1u < MALPHAS_MTEX_MAX_DIM && v.mip_heights[m] - 1u < MALPHAS_MTEX_MAX_DIM, "mip size out of range");
        CHECK(v.mip_sizes[m] == malphas_mtex_mip_bytes(v.header.format, v.mip_widths[m], v.mip_heights[m]), "mip bytes differ from its size");
        read_all(v.mip_data + v.mip_offsets[m], (size_t)v.mip_sizes[m]);
    }
    return 1;
}

static int load_mmesh(const uint8_t* data, size_t size) {
    MalphasMmeshView v;
    if (malphas_mmesh_parse(data, size, &v) != 0) return 0;
    read_all(v.positions, (size_t)v.header.vertex_count * 3u * sizeof(float));
    read_all(v.attrs, (size_t)v.header.vertex_count * sizeof(*v.attrs));
    if (v.meshlets) read_all(v.meshlets, (size_t)v.header.meshlet_count * 16u);
    for (uint32_t i = 0u; i < v.header.index_count; ++i) CHECK(v.indices[i] < v.header.vertex_count, "index out of range");
    return 1;
}

static int load_mmat(const uint8_t* data, size_t size) {
    const GpuMaterial32* materials;
    uint32_t count;
    if (malphas_mmat_parse(data, size, &materials, &count) != 0) return 0;
    CHECK(count <= MALPHAS_MAX_GPU_MATERIALS, "too many materials");
    read_all(materials, (size_t)count * sizeof(*materials));
    return 1;
}

static int open_mpak(const uint8_t* data, size_t size) {
    MalphasMpakView v;
    MalphasMpakSlice mesh, mats;
    if (malphas_mpak_open_mem(data, size, &v) != 0) return 0;
    const int has_mesh = malphas_mpak_find_path(&v, "mesh/0.mmesh", &mesh) == 0;
    const int has_mats = malphas_mpak_find_path(&v, "materials.mmat", &mats) == 0;
    CHECK(malphas_mpak_find_path(&v, "missing", &(MalphasMpakSlice){0}) != 0, "found a missing path");
    if (has_mesh) read_all(mesh.data, (size_t)mesh.size);
    if (has_mats) read_all(mats.data, (size_t)mats.size);
    const int mesh_loaded = has_mesh ? load_mmesh(mesh.data, (size_t)mesh.size) : 0;
    const int mats_loaded = has_mats ? load_mmat(mats.data, (size_t)mats.size) : 0;
    return mesh_loaded < 0 || mats_loaded < 0 ? -1 : mesh_loaded && mats_loaded;
}

/* Opens the file as it is, and with a checksum that matches, so that damaged TOC entries get past it. */
static int load_mpak(const uint8_t* data, size_t size) {
    MpakHeaderC h;
    const int as_is = open_mpak(data, size);
    if (as_is < 0 || size < sizeof(h)) return as_is;
    memcpy(&h, data, sizeof(h));
    const uint64_t toc_bytes = (uint64_t)h.entry_count * sizeof(MpakTocEntryC);
    if (h.toc_offset > size || toc_bytes > size - h.toc_offset) return as_is;
    uint8_t* sealed = (uint8_t*)malloc(size);
    CHECK(sealed != NULL, "out of memory");
    memcpy(sealed, data, size);
    h.toc_checksum = malphas_fnv1a_64(data + h.toc_offset, (size_t)toc_bytes);
    memcpy(sealed, &h, sizeof(h));
    const int result = open_mpak(sealed, size);
    free(sealed);
    return result;
}

static int load_minst(const uint8_t* data, size_t size) {
    const MinstRecord64* records;
    uint32_t count;
    if (malphas_minst_parse(data, size, &records, &count) != 0) return 0;
    read_all(records, (size_t)count * sizeof(*records));
    return 1;
}

static uint8_t g_skin[sizeof(MskinHeader32) + JOINTS * (4u + 48u + 40u) + VERTICES * sizeof(GpuSkinVertex16)];

/* Loads a pack that ends at the last byte of the clip, or without one of the skin or morph targets at `path`. */
static int load_pack(const char* path, const uint8_t* skin, size_t skin_size, const uint8_t* anim, size_t anim_size) {
    static GpuMeshAsset asset;
    static uint32_t     vertices = VERTICES;
    static uint8_t      rest[VERTICES * sizeof(GpuVertexAttr32)];
    static MalphasVkRenderer r;
    r.mesh_count      = 1u;
    r.mesh_vcounts    = &vertices;
    r.buf_mesh_assets = (BdaBuffer){.mapped = &asset, .size = sizeof(asset)};
    r.buf_verts = r.buf_attrs = (BdaBuffer){.mapped = rest, .size = sizeof(rest)};

    MpakTocEntryC toc[2] = {
        {malphas_fnv1a_64(path, strlen(path)), sizeof(toc), skin_size, 0u, 0u},
        {malphas_fnv1a_64("anim/0.manim", 12u), sizeof(toc) + skin_size, anim_size, 0u, 0u}
    };
    const size_t total = sizeof(toc) + skin_size + anim_size;
    uint8_t* pack = (uint8_t*)malloc(total);
    CHECK(pack != NULL, "out of memory");
    memcpy(pack + sizeof(toc), skin, skin_size);
    if (anim) memcpy(pack + sizeof(toc) + skin_size, anim, anim_size);
    if (toc[0].path_hash > toc[1].path_hash) {
        const MpakTocEntryC first = toc[0];
        toc[0] = toc[1];
        toc[1] = first;
    }
    memcpy(pack, toc, sizeof(toc));
    const MalphasMpakView view = {.base = pack, .total_size = total, .entry_count = 2u};
    const int32_t loaded = malphas_vk_skin_load_from_mpak(&r, &view);
    free(pack);
    CHECK(loaded == 0 || loaded == 1, "the skin loader failed");

    const struct MalphasVkSkin* sk = r.skin;
    const uint32_t clips = sk->clip_count;
    if (loaded) {
        const SkinnedMeshSlot* m = &sk->meshes[0];
        const SkinClipData* clip = clips ? &sk->clips[0] : NULL;
        for (uint32_t j = 0u; j < m->joint_count; ++j) {
            CHECK(m->parents[j] >= -1 && m->parents[j] < (int32_t)m->joint_count, "parent out of range");
        }
        for (uint32_t c = 0u; clip && c < clip->channel_count; ++c) {
            const ManimChannel16* ch = &clip->channels[c];
            CHECK(ch->target_path <= 4u && ch->key_count - 1u < clip->keyframe_count
                && ch->key_offset <= clip->keyframe_count - ch->key_count, "channel out of range");
        }
        CHECK(m->morph_target_count <= MALPHAS_SKIN_MAX_MORPHS, "too many morph targets");
        for (uint32_t t = 0u; t < m->morph_target_count; ++t) {
            const float shown = m->morph_weights[t], baked = m->baked_weights[t];
            CHECK(shown >= -2.0f && shown <= 2.0f, "a weight of the pack is out of range");
            CHECK(shown == baked || !(baked >= -2.0f && baked <= 2.0f), "a valid weight of the pack changed");
        }
        r.skin->pipe = 1u; /* no slot is described without a pipeline */
        MalphasSkinDesc desc;
        CHECK(render_skin_describe(&r, 0u, &desc) == 0 && desc.morph_target_count == m->morph_target_count, "the slot is not described");
        CHECK((desc.morph_weights_ptr != 0u) == (m->morph_target_count > 0u), "only morph targets have weights");
        if (m->morph_target_count) {
            read_all(m->buf_morph_pos.mapped, (size_t)m->morph_target_count * VERTICES * 12u);
            read_all(m->buf_morph_nrm.mapped, (size_t)m->morph_target_count * VERTICES * 12u);
            const float upload[MALPHAS_SKIN_MAX_MORPHS] = {1.25f, 1.25f, 1.25f, 1.25f, 1.25f, 1.25f, 1.25f, 1.25f};
            CHECK(malphas_vk_skin_set_morph_weights(&r, 0u, upload, m->morph_target_count) == 0
                && memcmp(m->morph_weights, upload, m->morph_target_count * sizeof(float)) == 0, "the weights are not uploaded");
            CHECK(memcmp((const void*)(uintptr_t)desc.morph_weights_ptr, skin + sizeof(MmorphHeader32),
                m->morph_target_count * sizeof(float)) == 0, "the described weights are not those of the pack");
        }
        for (uint32_t step = 0u; m->joint_count && step < 4u; ++step) {
            skin_eval_palette(m, clip, 0.4f * (float)step, (float*)m->buf_palette[0].mapped);
        }
    }
    malphas_vk_skin_destroy(&r);
    return anim ? clips == 1u : loaded;
}

static int load_mskin(const uint8_t* data, size_t size) { return load_pack("skin/0.mskin", data, size, NULL, 0u); }
static int load_mmorph(const uint8_t* data, size_t size) { return load_pack("morph/0.mmorph", data, size, NULL, 0u); }
static int load_manim(const uint8_t* data, size_t size) { return load_pack("skin/0.mskin", g_skin, sizeof(g_skin), data, size); }

static int check_morph_limit(void) {
    const float weights[4] = {3.0f, -3.0f, NAN, 0.5f};
    for (uint32_t targets = MALPHAS_SKIN_MAX_MORPHS; targets <= MALPHAS_SKIN_MAX_MORPHS + 1u; ++targets) {
        const MmorphHeader32 header = {
            .magic = MALPHAS_MMORP_MAGIC_U64, .version = MALPHAS_ASSET_VERSION_U32, .target_count = targets, .vertex_count = VERTICES
        };
        const size_t size = sizeof(header) + (size_t)targets * (4u + 2u * VERTICES * 12u);
        uint8_t* file = (uint8_t*)calloc(1u, size);
        CHECK(file != NULL, "out of memory");
        memcpy(file, &header, sizeof(header));
        memcpy(file + sizeof(header), weights, sizeof(weights));
        const int loaded = load_mmorph(file, size);
        free(file);
        CHECK(loaded == (targets == MALPHAS_SKIN_MAX_MORPHS), "the limit of morph targets moved");
    }
    return 0;
}

static int load_wav(const uint8_t* data, size_t size) {
    PhxAudioSpscView ring = {.slot_bytes = 2u * sizeof(float)};
    const PhxAudioStreamerConfig cfg = {.path = "", .target_pcm_ring = &ring};
    PhxAudioStreamer* s;
    PhxAudioStreamerInfo info;
    g_wav      = data;
    g_wav_size = size;
    if (phx_audio_streamer_open(&cfg, &s) != PHX_AUDIO_OK) return 0;
    do {
        sched_yield();
        phx_audio_streamer_info(s, &info);
    } while (!info.is_eof && !info.is_error);
    phx_audio_streamer_close(s);
    CHECK(!info.is_error && info.channels == 2u && info.sample_rate > 0u, "a result breaks the contract");
    CHECK(info.frames_pushed * 4u <= size, "more frames than the file holds");
    return 1;
}

/* ---- Mutation ---- */

static int mutate(const char* name, int (*load)(const uint8_t*, size_t), const uint8_t* seed, uint32_t size, uint32_t header, uint32_t rounds) {
    uint32_t accepted = 0u;
    CHECK(load(seed, size) == 1, name);
    for (uint32_t i = 1u; i < size + rounds; ++i) {
        const uint32_t cut = i < size ? i : size; /* every prefix, then the whole file with random bytes */
        uint8_t* file = (uint8_t*)malloc(cut);
        CHECK(file != NULL, "out of memory");
        memcpy(file, seed, cut);
        for (uint32_t edits = i < size ? 0u : 1u + random_below(4u); edits > 0u; --edits) {
            const uint32_t at = random_below(random_below(4u) ? header : size);
            file[at] = random_below(4u) ? (uint8_t)random_below(256u) : 0xFFu;
        }
        const int result = load(file, cut);
        free(file);
        if (result < 0) {
            fprintf(stderr, "%s, round %u\n", name, i);
            return 1;
        }
        CHECK(!result || i >= size || load == load_wav, "a cut file is accepted"); /* a cut WAV plays what is left */
        accepted += (uint32_t)result;
    }
    CHECK(accepted > 0u && accepted < size + rounds - 1u, "every input has the same result");
    printf("%s: %u inputs, %u accepted\n", name, size + rounds - 1u, accepted);
    return 0;
}

/* Every Malphas header holds its version after the magic of eight bytes. */
static int reject_newer(const char* name, int (*load)(const uint8_t*, size_t), const uint8_t* seed, size_t size) {
    const uint32_t newer = MALPHAS_ASSET_VERSION_U32 + 1u;
    uint8_t* file = (uint8_t*)malloc(size);
    CHECK(file != NULL, "out of memory");
    memcpy(file, seed, size);
    memcpy(file + 8u, &newer, sizeof(newer));
    const int result = load(file, size);
    free(file);
    if (result) fprintf(stderr, "%s: a newer version is not rejected\n", name);
    return result != 0;
}

static void put(uint8_t* out, uint64_t value, uint32_t bytes) {
    for (uint32_t i = 0u; i < bytes; ++i) out[i] = (uint8_t)(value >> (8u * i));
}

/* A rejected clip stays empty in its place, so the next one keeps its index. One after the last valid clip does not count. */
static int check_clip_index(const uint8_t* clip, size_t size) {
    static GpuMeshAsset asset;
    static uint32_t     vertices = VERTICES;
    static uint8_t      rest[VERTICES * sizeof(GpuVertexAttr32)];
    static const char* const paths[4] = {"skin/0.mskin", "anim/0.manim", "anim/1.manim", "anim/2.manim"};
    for (uint32_t bad_size = 8u; bad_size <= size; bad_size += (uint32_t)size - 8u) { /* shorter than a header, and a newer version */
        static MalphasVkRenderer r;
        r.mesh_count      = 1u;
        r.mesh_vcounts    = &vertices;
        r.buf_mesh_assets = (BdaBuffer){.mapped = &asset, .size = sizeof(asset)};
        r.buf_verts = r.buf_attrs = (BdaBuffer){.mapped = rest, .size = sizeof(rest)};
        const uint8_t* const parts[4] = {g_skin, clip, clip, clip};
        const size_t sizes[4] = {sizeof(g_skin), bad_size, size, bad_size};
        MpakTocEntryC toc[4];
        size_t at = sizeof(toc);
        uint8_t* pack = (uint8_t*)malloc(at + sizeof(g_skin) + 3u * size);
        CHECK(pack != NULL, "out of memory");
        for (uint32_t i = 0u; i < 4u; ++i) {
            const MpakTocEntryC entry = {malphas_fnv1a_64(paths[i], strlen(paths[i])), at, sizes[i], 0u, 0u};
            uint32_t k = i;
            for (; k > 0u && toc[k - 1u].path_hash > entry.path_hash; --k) toc[k] = toc[k - 1u];
            toc[k] = entry;
            memcpy(pack + at, parts[i], sizes[i]);
            if ((i == 1u || i == 3u) && bad_size == size) put(pack + at + 8u, MALPHAS_ASSET_VERSION_U32 + 1u, 4u);
            at += sizes[i];
        }
        memcpy(pack, toc, sizeof(toc));
        const MalphasMpakView view = {.base = pack, .total_size = at, .entry_count = 4u};
        const int32_t loaded = malphas_vk_skin_load_from_mpak(&r, &view);
        free(pack);
        CHECK(loaded == 1 && r.skin->clip_count == 2u, "the clips of a pack moved");
        const MalphasAnimClipDesc* descs = r.skin->clip_descs;
        CHECK(descs[0].channel_count == 0u && descs[0].channels_ptr == 0u && descs[0].duration == 0.0f, "a rejected clip is not empty");
        CHECK(descs[1].channel_count == 2u && descs[1].channels_ptr != 0u, "the clip after a rejected one is not at its index");
        skin_eval_palette(&r.skin->meshes[0], &r.skin->clips[0], 0.4f, (float*)r.skin->meshes[0].buf_palette[0].mapped);
        malphas_vk_skin_destroy(&r);
    }
    return 0;
}

int main(void) {
    const uint32_t rounds = MUTATIONS * mutation_scale();

    struct { MmeshHeaderC header; float positions[16]; GpuVertexAttr32 attrs[4]; uint32_t indices[16]; uint32_t meshlets[16]; } mmesh = {
        .header  = {.magic = MALPHAS_MMSH_MAGIC_U64, .version = MALPHAS_ASSET_VERSION_U32, .vertex_count = VERTICES, .index_count = 3u, .meshlet_count = 1u},
        .indices = {0u, 1u, 2u}
    };
    struct { MmatHeaderC header; GpuMaterial32 materials[2]; } mmat = {
        .header = {.magic = MALPHAS_MMAT_MAGIC_U64, .version = MALPHAS_ASSET_VERSION_U32, .material_count = 2u}
    };

    /* The payload of the mesh is last, so its end is the end of the file. */
    struct { MpakHeaderC header; MpakTocEntryC toc[2]; uint8_t mmat[sizeof(mmat)]; uint8_t mmesh[sizeof(mmesh)]; } mpak = {
        .header = {
            .magic = MALPHAS_MPAK_MAGIC_U64, .version = MALPHAS_ASSET_VERSION_U32, .entry_count = 2u,
            .toc_offset = sizeof(MpakHeaderC), .data_offset = sizeof(mpak) - sizeof(mmesh) - sizeof(mmat), .total_size = sizeof(mpak)
        },
        .toc = {
            {malphas_fnv1a_64("materials.mmat", 14u), sizeof(mpak) - sizeof(mmesh) - sizeof(mmat), sizeof(mmat), 0u, 0u},
            {malphas_fnv1a_64("mesh/0.mmesh", 12u), sizeof(mpak) - sizeof(mmesh), sizeof(mmesh), 0u, 0u}
        }
    };
    if (mpak.toc[0].path_hash > mpak.toc[1].path_hash) {
        const MpakTocEntryC first = mpak.toc[0];
        mpak.toc[0] = mpak.toc[1];
        mpak.toc[1] = first;
    }
    mpak.header.toc_checksum = malphas_fnv1a_64(mpak.toc, sizeof(mpak.toc));
    memcpy(mpak.mmat, &mmat, sizeof(mmat));
    memcpy(mpak.mmesh, &mmesh, sizeof(mmesh));

    /* The same pack with the mesh one byte later, where its indices are not aligned. */
    _Alignas(8) uint8_t shifted[sizeof(mpak) + 1u] = {0};
    const size_t mesh_at = sizeof(mpak) - sizeof(mmesh);
    memcpy(shifted, &mpak, mesh_at);
    memcpy(shifted + mesh_at + 1u, &mmesh, sizeof(mmesh));
    put(shifted + offsetof(MpakHeaderC, total_size), sizeof(shifted), 8u);
    for (uint32_t i = 0u; i < 2u; ++i) {
        if (mpak.toc[i].data_offset == mesh_at) {
            put(shifted + sizeof(MpakHeaderC) + i * sizeof(MpakTocEntryC) + offsetof(MpakTocEntryC, data_offset), mesh_at + 1u, 8u);
        }
    }
    CHECK(load_mpak(shifted, sizeof(shifted)) == 0, "a payload off its alignment is accepted");

    /* BC7, 8 x 8 and 4 x 4 */
    uint8_t ktx2[80u + 48u + 80u] = {0xABu, 0x4Bu, 0x54u, 0x58u, 0x20u, 0x32u, 0x30u, 0xBBu, 0x0Du, 0x0Au, 0x1Au, 0x0Au};
    put(ktx2 + 12u, 146u, 4u);
    put(ktx2 + 20u, 8u, 4u);
    put(ktx2 + 24u, 8u, 4u);
    put(ktx2 + 40u, 2u, 4u);
    put(ktx2 + 80u, 128u, 8u);
    put(ktx2 + 88u, 64u, 8u);
    put(ktx2 + 104u, 192u, 8u);
    put(ktx2 + 112u, 16u, 8u);

    uint8_t mtex[sizeof(MtexHeaderC) + 84u] = {0};
    const MtexHeaderC mtex_header = {MALPHAS_MTEX_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, 4u, 4u, 3u, MALPHAS_MTEX_FMT_RGBA8_SRGB, 0u, 84u, {0u}};
    memcpy(mtex, &mtex_header, sizeof(mtex_header));

    uint8_t minst[sizeof(MinstHeaderC) + 2u * sizeof(MinstRecord64)] = {0};
    const MinstHeaderC minst_header = {MALPHAS_MINST_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, 2u, {0u}};
    memcpy(minst, &minst_header, sizeof(minst_header));

    const MskinHeader32 skin_header = {MALPHAS_MSKIN_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, 0u, JOINTS, VERTICES, 0u, 0u};
    memcpy(g_skin, &skin_header, sizeof(skin_header));
    put(g_skin + sizeof(skin_header), 0xFFFFFFFFu, 4u); /* the first joint is the root, the second is its child */

    struct { MmorphHeader32 header; float weights[2]; float deltas[2][2][VERTICES][3]; } mmorph = {
        .header = {.magic = MALPHAS_MMORP_MAGIC_U64, .version = MALPHAS_ASSET_VERSION_U32, .target_count = 2u, .vertex_count = VERTICES}
    };

    struct { ManimHeader32 header; ManimChannel16 channels[2]; float times[KEYS]; float values[KEYS][4]; } manim = {
        {MALPHAS_MANIM_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, 2u, KEYS, 1.0f, 1u, 0u},
        {{0u, 1u, 0u, 2u}, {1u, 4u, 2u, 2u}},
        {0.0f, 1.0f, 0.0f, 1.0f},
        {{0.0f, 0.0f, 0.0f, 1.0f}, {0.0f, 1.0f, 0.0f, 0.0f}, {0.0f}, {1.0f, 2.0f, 3.0f, 0.0f}}
    };

    uint8_t wav[44u + 64u] = "RIFF\0\0\0\0WAVEfmt ";
    put(wav + 4u, sizeof(wav) - 8u, 4u);
    put(wav + 16u, 16u, 4u);
    put(wav + 20u, 1u, 2u);
    put(wav + 22u, 2u, 2u);
    put(wav + 24u, 48000u, 4u);
    put(wav + 28u, 192000u, 4u);
    put(wav + 32u, 4u, 2u);
    put(wav + 34u, 16u, 2u);
    memcpy(wav + 36u, "data", 4u);
    put(wav + 40u, 64u, 4u);

    if (mutate("mpak", load_mpak, (const uint8_t*)&mpak, sizeof(mpak), sizeof(mpak.header) + sizeof(mpak.toc), rounds)
        || mutate("mmesh", load_mmesh, (const uint8_t*)&mmesh, sizeof(mmesh), sizeof(mmesh.header), rounds)
        || mutate("mmat", load_mmat, (const uint8_t*)&mmat, sizeof(mmat), sizeof(mmat.header), rounds)
        || mutate("mmorph", load_mmorph, (const uint8_t*)&mmorph, sizeof(mmorph), sizeof(mmorph.header), rounds)
        || mutate("KTX2", load_texture, ktx2, sizeof(ktx2), 128u, rounds)
        || mutate("MTEX", load_texture, mtex, sizeof(mtex), sizeof(MtexHeaderC), rounds)
        || mutate("minst", load_minst, minst, sizeof(minst), sizeof(MinstHeaderC), rounds)
        || mutate("mskin", load_mskin, g_skin, sizeof(g_skin), sizeof(MskinHeader32) + 4u * JOINTS, rounds)
        || mutate("manim", load_manim, (const uint8_t*)&manim, sizeof(manim), sizeof(manim.header) + sizeof(manim.channels), rounds)
        || mutate("WAV", load_wav, wav, sizeof(wav), 44u, rounds)) return 1;
    if (check_morph_limit() != 0 || check_clip_index((const uint8_t*)&manim, sizeof(manim)) != 0) return 1;
    if (reject_newer("mpak", load_mpak, (const uint8_t*)&mpak, sizeof(mpak))
        || reject_newer("mmesh", load_mmesh, (const uint8_t*)&mmesh, sizeof(mmesh))
        || reject_newer("mmat", load_mmat, (const uint8_t*)&mmat, sizeof(mmat))
        || reject_newer("mmorph", load_mmorph, (const uint8_t*)&mmorph, sizeof(mmorph))
        || reject_newer("mtex", load_texture, mtex, sizeof(mtex))
        || reject_newer("minst", load_minst, minst, sizeof(minst))
        || reject_newer("mskin", load_mskin, g_skin, sizeof(g_skin))
        || reject_newer("manim", load_manim, (const uint8_t*)&manim, sizeof(manim))) return 1;
    printf("PASS asset_mutations\n");
    return 0;
}
