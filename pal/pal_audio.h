/* Malphas PAL Audio Host Bridge (C11, powered by deps/phoenix phx_audio + phx_vk_fdtd).
 * Strictly freestanding <stdint.h> contract, <= 4 args per export.
 */
#ifndef MALPHAS_PAL_AUDIO_H
#define MALPHAS_PAL_AUDIO_H

#include "malphas_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasAudioHost MalphasAudioHost;

/* Allocates audio host bridge (64B-aligned wait-free SPSC ring) and binds io_table->audio_table_ptr. */
MalphasAudioHost* pal_audio_attach(MalphasHostIoTable* io_table);

/* Closes any active hardware audio stream and frees all audio host memory cleanly (0 leaks). */
void pal_audio_detach(MalphasAudioHost* host);

/* Returns the bound 64-byte MalphasAudioTable pointer for direct C tests. */
const MalphasAudioTable* pal_audio_table(const MalphasAudioHost* host);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_AUDIO_H */
