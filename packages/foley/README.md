# `malphas_foley` (`packages/foley`)

Standalone freestanding Mojo 1.3.0 procedural foley synthesizer (depends only on `math`). Provides a zero-heap 64-voice mono bank for footsteps, jumps, landings, wall thuds, and pickup chimes with per-voice wall-occlusion filtering.

## Quick Start

```mojo
from math import TILE_WIDTH
from foley import FOLEY_CONTROL_FRAMES, FoleyBank, FoleyKind

var bank = FoleyBank(48000)
var signals = List[Float32](length=TILE_WIDTH * (4 * FOLEY_CONTROL_FRAMES), fill=0.0)
var slot = bank.free_slot()
if slot:
    _ = bank.start(slot.value(), FoleyKind.footstep, intensity=0.6, seed=7, occlusion=0.5)
_ = bank.render_tile(0, Span(signals))  # Slots 0..7, 128 mono frames per lane
```

## Main Exports

- Voice bank (`bank.mojo`): `FOLEY_MAX_VOICES` (`64`), `FoleyBank` (`__init__`, `active_voices`, `free_slot`, `loudness`, `start`, `render_tile`).
- Foley synthesis (`foley.mojo`): `FOLEY_CONTROL_FRAMES` (`32`), `FoleyKind` (`footstep`, `jump`, `land`, `wall_thud`, `pickup_chime`), `FoleyPatch`, `FoleyTile`.

## Test and Build

```bash
pixi run test-standalone
pixi run test-audio
```

Verified at `-O0` and `-O3` with `--Werror` (`tests/test_foley_standalone.mojo`), and integrated into `modules/audio` (`audio_play_foley`) and `samples/playable_slice/`.

## Limits

- Synthesizes dry mono voices only; spatialization (FOA/HRTF), distance attenuation (`1 / (0.6 + d)`), room reverb, and limiting live in `modules/audio` over Phoenix.
- `render_tile` requires a planar signal span whose length is a multiple of `TILE_WIDTH * FOLEY_CONTROL_FRAMES` (`8 * 32 = 256` floats, i.e. blocks that are multiples of 32 frames per voice).
- `FoleyBank` is ~11 KiB inline with zero heap allocation; embed it in an arena rather than on tiny stacks.
