/*
 * Truncation at every byte and seeded mutation of KTX2, MTEX, minst, mskin, manim and WAV. Inputs are exact heap blocks
 * so that ASan reports any read past the end. The skin loader runs whole, with host memory for its GPU buffers. The WAV
 * reader is the Phoenix file streamer. The clips of a project go through the Mojo parser of phx_audio/wav_mem.mojo.
 */
#define _POSIX_C_SOURCE 200809L
#include <sched.h>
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
    return -2;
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

static int load_minst(const uint8_t* data, size_t size) {
    const MinstRecord64* records;
    uint32_t count;
    if (malphas_minst_parse(data, size, &records, &count) != 0) return 0;
    read_all(records, (size_t)count * sizeof(*records));
    return 1;
}

static uint8_t g_skin[sizeof(MskinHeader32) + JOINTS * (4u + 48u + 40u) + VERTICES * sizeof(GpuSkinVertex16)];

/* Loads a pack that ends at the last byte of the clip, or of the skin without one. */
static int load_pack(const uint8_t* skin, size_t skin_size, const uint8_t* anim, size_t anim_size) {
    static GpuMeshAsset asset;
    static uint32_t     vertices = VERTICES;
    static uint8_t      rest[VERTICES * sizeof(GpuVertexAttr32)];
    static MalphasVkRenderer r;
    r.mesh_count      = 1u;
    r.mesh_vcounts    = &vertices;
    r.buf_mesh_assets = (BdaBuffer){.mapped = &asset, .size = sizeof(asset)};
    r.buf_verts = r.buf_attrs = (BdaBuffer){.mapped = rest, .size = sizeof(rest)};

    MpakTocEntryC toc[2] = {
        {malphas_fnv1a_64("skin/0.mskin", 12u), sizeof(toc), skin_size, 0u, 0u},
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
            CHECK(ch->target_path <= 2u && ch->key_count - 1u < clip->keyframe_count
                && ch->key_offset <= clip->keyframe_count - ch->key_count, "channel out of range");
        }
        for (uint32_t step = 0u; step < 4u; ++step) {
            skin_eval_palette(m, clip, 0.4f * (float)step, (float*)m->buf_palette[0].mapped);
        }
    }
    malphas_vk_skin_destroy(&r);
    return anim ? clips == 1u : loaded;
}

static int load_mskin(const uint8_t* data, size_t size) { return load_pack(data, size, NULL, 0u); }
static int load_manim(const uint8_t* data, size_t size) { return load_pack(g_skin, sizeof(g_skin), data, size); }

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

static void put(uint8_t* out, uint64_t value, uint32_t bytes) {
    for (uint32_t i = 0u; i < bytes; ++i) out[i] = (uint8_t)(value >> (8u * i));
}

int main(void) {
    const uint32_t rounds = MUTATIONS * mutation_scale();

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

    struct { ManimHeader32 header; ManimChannel16 channels[2]; float times[KEYS]; float values[KEYS][4]; } manim = {
        {MALPHAS_MANIM_MAGIC_U64, MALPHAS_ASSET_VERSION_U32, 2u, KEYS, 1.0f, 1u, 0u},
        {{0u, 1u, 0u, 2u}, {1u, 0u, 2u, 2u}},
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

    if (mutate("KTX2", load_texture, ktx2, sizeof(ktx2), 128u, rounds)
        || mutate("MTEX", load_texture, mtex, sizeof(mtex), sizeof(MtexHeaderC), rounds)
        || mutate("minst", load_minst, minst, sizeof(minst), sizeof(MinstHeaderC), rounds)
        || mutate("mskin", load_mskin, g_skin, sizeof(g_skin), sizeof(MskinHeader32) + 4u * JOINTS, rounds)
        || mutate("manim", load_manim, (const uint8_t*)&manim, sizeof(manim), sizeof(manim.header) + sizeof(manim.channels), rounds)
        || mutate("WAV", load_wav, wav, sizeof(wav), 44u, rounds)) return 1;
    printf("PASS asset_mutations\n");
    return 0;
}
