/* Malphas PAL Real-Time Audio & Vulkan FDTD Host Bridge (deps/phoenix).
 * Wait-free 64B-aligned SPSC stereo PCM ring -> PipeWire/ALSA/WASAPI/Null hardware RT callback
 * + Vulkan 1.1+ SPIR-V compute 2D/3D acoustic FDTD impulse response baker.
 */
#include "pal_audio.h"
#include "phx_audio_abi.h"
#include "phx_vk_fdtd.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define MALPHAS_AUDIO_RING_FRAMES 8192u
#define MALPHAS_AUDIO_MAX_CH      2u
#define MALPHAS_AUDIO_SLOT_BYTES  (MALPHAS_AUDIO_MAX_CH * (uint32_t)sizeof(float))

MALPHAS_STATIC_ASSERT(sizeof(MalphasFdtdBakeDesc) == sizeof(PhxFdtdBakeDesc),
                      "MalphasFdtdBakeDesc must binary-match PhxFdtdBakeDesc");

struct MalphasAudioHost {
    MalphasAudioTable  table;
    PhxAudioStream*    stream;
    PhxAudioSpscView   pcm_ring;
    uint8_t*           ring_raw;
    uint32_t           sample_rate;
    uint32_t           channels;
    uint32_t           backend_pref;
    uint32_t           device_count;
    _Atomic uint64_t   soft_xruns;
    _Atomic uint32_t   primed;
    _Atomic uint32_t   fdtd_gpu_bakes;
};

static const float g_default_fdtd_absorb[16] = {
    0.00f, /* 0: air */
    0.08f, /* 1: granite / concrete */
    0.14f, /* 2: plaster / drywall */
    0.22f, /* 3: wood */
    0.06f, /* 4: glass */
    0.45f, /* 5: acoustic panel / carpet */
    0.10f, /* 6: metal */
    0.18f, /* 7: brick */
    0.15f, 0.15f, 0.15f, 0.15f, 0.15f, 0.15f, 0.15f, 0.15f
};

/* Real-time hardware audio callback: strictly wait-free, zero allocations, runs under FTZ+DAZ. */
static void malphas_audio_rt_cb(
    const float* in_interleaved,
    float*       out_interleaved,
    uint32_t     num_frames,
    void*        user_ctx
) {
    (void)in_interleaved;
    MalphasAudioHost* h = (MalphasAudioHost*)user_ctx;
    if (!out_interleaved || num_frames == 0u) return;
    const uint32_t ch = (h && h->channels >= 1u && h->channels <= MALPHAS_AUDIO_MAX_CH) ? h->channels : 2u;
    if (!h || !h->pcm_ring.base_64b) {
        memset(out_interleaved, 0, (size_t)num_frames * (size_t)ch * sizeof(float));
        return;
    }

    const uint32_t popped = phx_audio_spsc_pop(&h->pcm_ring, out_interleaved, num_frames);
    if (popped < num_frames) {
        const size_t rem_samples = (size_t)(num_frames - popped) * (size_t)ch;
        memset(out_interleaved + (size_t)popped * (size_t)ch, 0, rem_samples * sizeof(float));
        if (atomic_load_explicit(&h->primed, memory_order_relaxed) != 0u) {
            atomic_fetch_add_explicit(&h->soft_xruns, 1ULL, memory_order_relaxed);
        }
    }
}

static uint32_t pal_audio_env_backend(uint32_t requested) {
    if (requested != 0u) return requested;
    const char* env = getenv("MALPHAS_AUDIO_BACKEND");
    if (!env || env[0] == '\0') return PHX_AUDIO_BACKEND_AUTO;
    if (strcmp(env, "null") == 0) return PHX_AUDIO_BACKEND_NULL;
    if (strcmp(env, "pipewire") == 0) return PHX_AUDIO_BACKEND_PIPEWIRE;
    if (strcmp(env, "alsa") == 0) return PHX_AUDIO_BACKEND_ALSA;
    if (strcmp(env, "wasapi") == 0) return PHX_AUDIO_BACKEND_WASAPI;
    if (strcmp(env, "coreaudio") == 0) return PHX_AUDIO_BACKEND_COREAUDIO;
    if (strcmp(env, "aaudio") == 0) return PHX_AUDIO_BACKEND_AAUDIO;
    return PHX_AUDIO_BACKEND_AUTO;
}

static void pal_audio_close_cb(void* ctx) {
    MalphasAudioHost* h = (MalphasAudioHost*)ctx;
    if (!h) return;
    if (h->stream) {
        (void)phx_audio_stop(h->stream);
        phx_audio_close(h->stream);
        h->stream = NULL;
    }
    atomic_store_explicit(&h->primed, 0u, memory_order_release);
}

static int32_t pal_audio_open_cb(
    void*    ctx,
    uint32_t sample_rate,
    uint32_t channels,
    uint32_t backend_pref
) {
    MalphasAudioHost* h = (MalphasAudioHost*)ctx;
    if (!h) return PHX_AUDIO_ERR_INVALID;

    pal_audio_close_cb(ctx);

    const uint32_t sr = (sample_rate >= 8000u && sample_rate <= 192000u) ? sample_rate : 48000u;
    const uint32_t ch = (channels == 1u || channels == 2u) ? channels : 2u;
    const uint32_t pref = pal_audio_env_backend(backend_pref);

    /* Reset SPSC ring cleanly before starting the RT thread */
    const uintptr_t aligned = ((uintptr_t)h->ring_raw + 63u) & ~(uintptr_t)63u;
    const uint32_t slot_b = ch * (uint32_t)sizeof(float);
    if (phx_audio_spsc_init((void*)aligned, MALPHAS_AUDIO_RING_FRAMES, slot_b, &h->pcm_ring) != PHX_AUDIO_OK) {
        return PHX_AUDIO_ERR_INIT;
    }
    atomic_store_explicit(&h->soft_xruns, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&h->primed, 0u, memory_order_release);

    h->sample_rate  = sr;
    h->channels     = ch;
    h->backend_pref = pref;

    PhxAudioConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.backend_pref   = pref;
    cfg.sample_rate    = sr;
    cfg.channels       = ch;
    cfg.quantum_frames = 128u;
    cfg.flags          = PHX_AUDIO_FLAG_PLAYBACK;
    cfg.app_name       = "Malphas Engine";

    int32_t rc = phx_audio_open(&cfg, malphas_audio_rt_cb, h, &h->stream);
    if (rc != PHX_AUDIO_OK || !h->stream) {
        /* Guaranteed fallback to deterministic null backend when running headless/CI */
        cfg.backend_pref = PHX_AUDIO_BACKEND_NULL;
        rc = phx_audio_open(&cfg, malphas_audio_rt_cb, h, &h->stream);
        if (rc != PHX_AUDIO_OK || !h->stream) return rc;
    }
    rc = phx_audio_start(h->stream);
    if (rc != PHX_AUDIO_OK) {
        phx_audio_close(h->stream);
        h->stream = NULL;
        return rc;
    }
    return PHX_AUDIO_OK;
}

static uint32_t pal_audio_push_pcm_cb(
    void*        ctx,
    const float* interleaved_f32,
    uint32_t     num_frames
) {
    MalphasAudioHost* h = (MalphasAudioHost*)ctx;
    if (!h || !interleaved_f32 || num_frames == 0u || !h->pcm_ring.base_64b) return 0u;
    const uint32_t pushed = phx_audio_spsc_push(&h->pcm_ring, interleaved_f32, num_frames);
    if (pushed > 0u) {
        atomic_store_explicit(&h->primed, 1u, memory_order_release);
    }
    return pushed;
}

static int32_t pal_audio_get_telemetry_cb(void* ctx, void* out_telemetry_64b) {
    MalphasAudioHost* h = (MalphasAudioHost*)ctx;
    MalphasAudioTelemetry* out = (MalphasAudioTelemetry*)out_telemetry_64b;
    if (!h || !out) return PHX_AUDIO_ERR_INVALID;

    memset(out, 0, sizeof(*out));
    out->device_count     = h->device_count;
    out->ring_fill_frames = h->pcm_ring.base_64b ? phx_audio_spsc_avail(&h->pcm_ring) : 0u;
    out->fdtd_gpu_bakes   = atomic_load_explicit(&h->fdtd_gpu_bakes, memory_order_relaxed);

    if (h->stream) {
        PhxAudioStats st;
        memset(&st, 0, sizeof(st));
        if (phx_audio_get_stats(h->stream, &st) == PHX_AUDIO_OK) {
            out->callbacks_total = st.callbacks_total;
            out->frames_total    = st.frames_total;
            out->xruns           = st.xruns + atomic_load_explicit(&h->soft_xruns, memory_order_relaxed);
            out->sample_rate     = st.sample_rate;
            out->channels        = st.channels;
            out->latency_frames  = st.latency_frames;
            out->backend_id      = st.backend_id;
            out->cpu_load_x100   = st.cpu_load_x100;
            out->is_running      = st.is_running;
            out->ftz_daz_active  = st.ftz_daz_active;
        }
    }
    return PHX_AUDIO_OK;
}

static int32_t pal_audio_bake_fdtd_cb(
    void*          ctx,
    const void*    desc_64b,
    const uint8_t* voxel_mat,
    float*         out_ir
) {
    MalphasAudioHost* h = (MalphasAudioHost*)ctx;
    if (!desc_64b || !out_ir) return PHX_AUDIO_ERR_INVALID;
    PhxFdtdBakeDesc phx_desc;
    memcpy(&phx_desc, desc_64b, sizeof(phx_desc));
    const int32_t rc = phx_vk_fdtd_bake(&phx_desc, voxel_mat, g_default_fdtd_absorb, out_ir);
    if (rc == 0 && h) {
        atomic_fetch_add_explicit(&h->fdtd_gpu_bakes, 1u, memory_order_relaxed);
    }
    return rc;
}

static int32_t pal_audio_pump_null_cb(
    void*    ctx,
    float*   out_interleaved_f32,
    uint32_t num_frames
) {
    MalphasAudioHost* h = (MalphasAudioHost*)ctx;
    if (!h || !h->stream || !out_interleaved_f32 || num_frames == 0u) return PHX_AUDIO_ERR_INVALID;
    return phx_audio_null_render(h->stream, NULL, out_interleaved_f32, num_frames);
}

MalphasAudioHost* pal_audio_attach(MalphasHostIoTable* io_table) {
    MalphasAudioHost* h = (MalphasAudioHost*)calloc(1u, sizeof(MalphasAudioHost));
    if (!h) return NULL;

    const size_t ring_bytes = (size_t)PHX_AUDIO_SPSC_HDR_BYTES +
                              (size_t)MALPHAS_AUDIO_RING_FRAMES * (size_t)MALPHAS_AUDIO_SLOT_BYTES + 64u;
    h->ring_raw = (uint8_t*)calloc(1u, ring_bytes);
    if (!h->ring_raw) {
        free(h);
        return NULL;
    }

    const uintptr_t aligned = ((uintptr_t)h->ring_raw + 63u) & ~(uintptr_t)63u;
    (void)phx_audio_spsc_init((void*)aligned, MALPHAS_AUDIO_RING_FRAMES, MALPHAS_AUDIO_SLOT_BYTES, &h->pcm_ring);

    PhxAudioDeviceList devs;
    memset(&devs, 0, sizeof(devs));
    if (phx_audio_probe_devices(&devs) == PHX_AUDIO_OK) {
        h->device_count = devs.device_count;
    }

    h->table.ctx           = h;
    h->table.open_stream   = pal_audio_open_cb;
    h->table.close_stream  = pal_audio_close_cb;
    h->table.push_pcm      = pal_audio_push_pcm_cb;
    h->table.get_telemetry = pal_audio_get_telemetry_cb;
    h->table.bake_fdtd_ir  = pal_audio_bake_fdtd_cb;
    h->table.pump_null     = pal_audio_pump_null_cb;
    h->table.reserved0     = 0ULL;

    if (io_table) {
        io_table->audio_table_ptr = (uint64_t)(uintptr_t)&h->table;
    }
    return h;
}

void pal_audio_detach(MalphasAudioHost* host) {
    if (!host) return;
    pal_audio_close_cb(host);
    free(host->ring_raw);
    free(host);
}

const MalphasAudioTable* pal_audio_table(const MalphasAudioHost* host) {
    return host ? &host->table : NULL;
}
