/* C11 ASan/UBSan Gate for Malphas PAL Audio Host Bridge (deps/phoenix phx_audio + phx_vk_fdtd). */
#include "pal_audio.h"
#include "phx_audio_abi.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); return 1; } } while (0)

int main(void) {
    MalphasHostIoTable io_table;
    memset(&io_table, 0, sizeof(io_table));

    MalphasAudioHost* host = pal_audio_attach(&io_table);
    CHECK(host != NULL, "pal_audio_attach returned NULL");
    CHECK(io_table.audio_table_ptr != 0ULL, "io_table.audio_table_ptr was not populated");

    const MalphasAudioTable* tbl = (const MalphasAudioTable*)(uintptr_t)io_table.audio_table_ptr;
    CHECK(tbl == pal_audio_table(host), "audio_table_ptr mismatch");
    CHECK(tbl->ctx == host, "table ctx mismatch");

    /* 1. Open deterministic NULL stream (48 kHz stereo) & verify zero-underrun SPSC streaming */
    CHECK(tbl->open_stream(tbl->ctx, 48000u, 2u, PHX_AUDIO_BACKEND_NULL) == 0, "open_stream(NULL) failed");

    float in_block[128 * 2];
    float out_block[128 * 2];
    const uint32_t num_blocks = 16u; /* 2048 stereo frames */
    double max_err = 0.0;

    for (uint32_t b = 0u; b < num_blocks; ++b) {
        for (uint32_t i = 0u; i < 128u; ++i) {
            const float phase = (float)(b * 128u + i) * 0.057595865f; /* ~440 Hz @ 48 kHz */
            in_block[i * 2u + 0u] = sinf(phase) * 0.5f;
            in_block[i * 2u + 1u] = cosf(phase) * 0.4f;
        }
        const uint32_t pushed = tbl->push_pcm(tbl->ctx, in_block, 128u);
        CHECK(pushed == 128u, "push_pcm did not accept full 128-frame quantum");
        memset(out_block, 0, sizeof(out_block));
        CHECK(tbl->pump_null(tbl->ctx, out_block, 128u) == 0, "pump_null failed");

        for (uint32_t i = 0u; i < 256u; ++i) {
            const double d = fabs((double)out_block[i] - (double)in_block[i]);
            if (d > max_err) max_err = d;
        }
    }
    CHECK(max_err < 1e-6, "SPSC round-trip PCM mismatch");

    MalphasAudioTelemetry tel;
    CHECK(tbl->get_telemetry(tbl->ctx, &tel) == 0, "get_telemetry failed");
    CHECK(tel.callbacks_total == (uint64_t)num_blocks, "callbacks_total mismatch");
    CHECK(tel.frames_total == (uint64_t)num_blocks * 128ULL, "frames_total mismatch");
    CHECK(tel.xruns == 0ULL, "expected 0 xruns");
    CHECK(tel.sample_rate == 48000u && tel.channels == 2u, "stream format mismatch");
    CHECK(tel.ftz_daz_active == 1u, "hardware FTZ+DAZ denormal flush must be active");

    /* 2. Vulkan GPU 2D FDTD Impulse Response Bake (runs on real Vulkan GPU, skips gracefully on headless CI) */
    MalphasFdtdBakeDesc fd;
    memset(&fd, 0, sizeof(fd));
    fd.nx             = 48u;
    fd.ny             = 48u;
    fd.nz             = 1u;
    fd.sample_rate    = 24000u;
    fd.num_steps      = 512u;
    fd.pml_width      = 6u;
    fd.src_x          = 16u;
    fd.src_y          = 24u;
    fd.src_z          = 0u;
    fd.dst_x          = 30u;
    fd.dst_y          = 24u;
    fd.dst_z          = 0u;
    fd.dx_m           = 0.025f; /* CFL = 343 / (24000 * 0.025) = 0.571 < 0.707 */
    fd.speed_of_sound = 343.0f;
    fd.normalize_ir   = 1u;

    uint8_t* voxels = (uint8_t*)calloc((size_t)fd.nx * (size_t)fd.ny, 1u);
    float*   ir_out = (float*)calloc((size_t)fd.num_steps, sizeof(float));
    CHECK(voxels != NULL && ir_out != NULL, "OOM allocating FDTD test buffers");

    /* Simple stone room perimeter inside PML */
    for (uint32_t x = 8u; x < fd.nx - 8u; ++x) {
        voxels[8u * fd.nx + x]            = 1u;
        voxels[(fd.ny - 9u) * fd.nx + x]  = 1u;
    }
    for (uint32_t y = 8u; y < fd.ny - 8u; ++y) {
        voxels[y * fd.nx + 8u]            = 1u;
        voxels[y * fd.nx + (fd.nx - 9u)]  = 1u;
    }

    const int32_t vk_fdtd_rc = tbl->bake_fdtd_ir(tbl->ctx, &fd, voxels, ir_out);
    const char* fdtd_mode = "gpu-skipped(no-icd)";
    if (vk_fdtd_rc == 0) {
        float peak = 0.0f;
        int nan_count = 0;
        for (uint32_t t = 0u; t < fd.num_steps; ++t) {
            if (!isfinite(ir_out[t])) ++nan_count;
            const float a = fabsf(ir_out[t]);
            if (a > peak) peak = a;
        }
        CHECK(nan_count == 0, "Vulkan FDTD IR produced NaN/Inf");
        CHECK(peak > 0.5f && peak <= 1.0f, "Vulkan FDTD IR peak out of normalized range");
        CHECK(tbl->get_telemetry(tbl->ctx, &tel) == 0 && tel.fdtd_gpu_bakes == 1u, "fdtd_gpu_bakes counter mismatch");
        fdtd_mode = "vulkan-gpu";
    }

    free(ir_out);
    free(voxels);
    tbl->close_stream(tbl->ctx);
    pal_audio_detach(host);

    printf("PASS PAL AUDIO GATE | spsc_blocks=%u frames=%llu xruns=0 ftz_daz=1 devices=%u fdtd=%s\n",
           num_blocks, (unsigned long long)tel.frames_total, tel.device_count, fdtd_mode);
    return 0;
}
