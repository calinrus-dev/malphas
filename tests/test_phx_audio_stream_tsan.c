/*
 * The worker thread of the Phoenix WAV streamer under ThreadSanitizer: a consumer pops the ring and a second thread
 * polls the info while the worker reads, reaches the end, fails, or is closed in the middle of a full ring.
 * The link wraps malloc so that the worker can run out of memory. scripts/verify_abi.py --tsan builds it.
 */
#define _POSIX_C_SOURCE 200809L
#include "phx_audio_abi.h"

#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(cond, msg)                                                      \
    do {                                                                      \
        if (!(cond)) {                                                        \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);   \
            return 1;                                                         \
        }                                                                     \
    } while (0)

#define CYCLES       20u
#define FRAMES       3000u
#define RING_FRAMES  256u
#define FRAME_BYTES  4u /* PCM16 stereo */
#define DECODE_BYTES (512u * 2u * sizeof(float)) /* the float buffer that the worker allocates */

static _Atomic uint32_t g_fail_decode_alloc;

void* __real_malloc(size_t size);
void* __wrap_malloc(size_t size);
void* __wrap_malloc(size_t size) {
    return size == DECODE_BYTES && atomic_load(&g_fail_decode_alloc) ? NULL : __real_malloc(size);
}

typedef struct Poller {
    const PhxAudioStreamer* streamer;
    _Atomic uint32_t        stop;
    uint32_t                went_back;
} Poller;

static void* poll_info(void* raw) {
    Poller* p = (Poller*)raw;
    PhxAudioStreamerInfo now, last = {0};
    while (!atomic_load(&p->stop)) {
        phx_audio_streamer_info(p->streamer, &now);
        p->went_back |= now.frames_pushed < last.frames_pushed || now.is_eof < last.is_eof || now.is_error < last.is_error;
        last = now;
        sched_yield();
    }
    return NULL;
}

/* The samples count up, so a lost or repeated frame shows. The header can promise more data than the file holds. */
static int write_wav(const char* path, uint32_t promised_frames) {
    struct { char riff[4]; uint32_t size; char wave[8]; uint32_t fmt_size; uint16_t format, channels; uint32_t rate, byte_rate; uint16_t align, bits; char data[4]; uint32_t data_size; int16_t samples[FRAMES][2]; } wav = {
        .riff = {'R', 'I', 'F', 'F'}, .size = 36u + promised_frames * FRAME_BYTES, .wave = {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '},
        .fmt_size = 16u, .format = 1u, .channels = 2u, .rate = 48000u, .byte_rate = 48000u * FRAME_BYTES, .align = FRAME_BYTES, .bits = 16u,
        .data = {'d', 'a', 't', 'a'}, .data_size = promised_frames * FRAME_BYTES
    };
    for (uint32_t i = 0u; i < FRAMES; ++i) wav.samples[i][0] = wav.samples[i][1] = (int16_t)i;
    FILE* f = fopen(path, "wb");
    if (!f) return 0;
    const size_t written = fwrite(&wav, sizeof(wav), 1u, f);
    return fclose(f) == 0 && written == 1u;
}

/* Pops until `want` frames arrive, or with a `want` of 0 until the stream ends. Returns the frames in order. */
static uint32_t consume(const PhxAudioStreamer* s, PhxAudioSpscView* ring, uint32_t want) {
    float    frames[64][2];
    uint32_t total = 0u;
    while (!want || total < want) {
        PhxAudioStreamerInfo info;
        phx_audio_streamer_info(s, &info); /* read before the pop: an empty ring after the end stays empty */
        const uint32_t n = phx_audio_spsc_pop(ring, frames, 64u);
        for (uint32_t i = 0u; i < n; ++i, ++total) {
            if (frames[i][0] != (float)(total % FRAMES) / 32768.0f || frames[i][1] != frames[i][0]) return UINT32_MAX;
        }
        if (n == 0u && (info.is_eof || info.is_error)) break;
        if (n == 0u) sched_yield();
    }
    return total;
}

static char g_path[] = "/tmp/malphas_stream_tsan_XXXXXX";

/* Runs at exit, so that a failed CHECK leaves no file behind. */
static void remove_wav(void) { (void)remove(g_path); }

int main(void) {
    static _Alignas(64) uint8_t memory[PHX_AUDIO_SPSC_HDR_BYTES + RING_FRAMES * 2u * sizeof(float)];
    static const struct { const char* name; uint32_t loop, promised, consumed, fails; } CASES[] = {
        {"end of file",          0u, FRAMES,      0u,          0u},
        {"file cut short",       0u, 2u * FRAMES, 0u,          0u},
        {"close a looping file", 1u, FRAMES,      FRAMES + 1u, 0u},
        {"close at the start",   1u, FRAMES,      1u,          0u},
        {"worker out of memory", 0u, FRAMES,      0u,          1u},
    };
    const char* const path = g_path;
    const int fd = mkstemp(g_path);
    CHECK(fd >= 0 && atexit(remove_wav) == 0 && close(fd) == 0, "create the WAV file");

    PhxAudioSpscView ring;
    PhxAudioStreamer* s = NULL;
    for (uint32_t c = 0u; c < sizeof(CASES) / sizeof(CASES[0]); ++c) {
        CHECK(write_wav(path, CASES[c].promised), "write the WAV file");
        for (uint32_t cycle = 0u; cycle < CYCLES; ++cycle) {
            CHECK(phx_audio_spsc_init(memory, RING_FRAMES, 2u * sizeof(float), &ring) == PHX_AUDIO_OK, "init the ring");
            const PhxAudioStreamerConfig cfg = {.path = path, .target_pcm_ring = &ring, .loop_playback = CASES[c].loop};
            atomic_store(&g_fail_decode_alloc, CASES[c].fails);
            CHECK(phx_audio_streamer_open(&cfg, &s) == PHX_AUDIO_OK, CASES[c].name);
            Poller poller = {.streamer = s};
            pthread_t thread;
            CHECK(pthread_create(&thread, NULL, poll_info, &poller) == 0, "start the poller");

            const uint32_t got = consume(s, &ring, CASES[c].consumed);
            PhxAudioStreamerInfo info;
            phx_audio_streamer_info(s, &info);
            atomic_store(&poller.stop, 1u);
            CHECK(pthread_join(thread, NULL) == 0 && !poller.went_back, "a counter or a flag went back");
            phx_audio_streamer_close(s);

            CHECK(info.is_error == CASES[c].fails, "wrong error flag");
            if (CASES[c].loop) {
                CHECK(got >= CASES[c].consumed && got != UINT32_MAX && !info.is_eof, "frames lost before the close");
            } else {
                const uint32_t frames = CASES[c].fails ? 0u : FRAMES;
                CHECK(got == frames && info.frames_pushed == frames && info.is_eof == !CASES[c].fails, "wrong frames at the end");
            }
        }
    }

    ring.slot_bytes = sizeof(float);
    const PhxAudioStreamerConfig mono = {.path = path, .target_pcm_ring = &ring};
    CHECK(phx_audio_streamer_open(&mono, &s) == PHX_AUDIO_ERR_INVALID && !s, "a ring with other channels is accepted");
    CHECK(remove(path) == 0, "remove the WAV file");
    CHECK(phx_audio_streamer_open(&mono, &s) == PHX_AUDIO_ERR_IO && !s, "a missing file is accepted");
    printf("PASS PHX_AUDIO_STREAM_TSAN | %u cycles of end, short file, close while streaming and worker error\n", CYCLES);
    return 0;
}
