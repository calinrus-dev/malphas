# Local light cost on Linux

This microbenchmark measures the GPU cost of evaluating unshadowed point lights in `ResolveOpaque`. The [emissive hall](ZERODAY_RESULTS.md) exercises the Sirius triangle sampling table separately.

## Run

Build the PAL, Player, shaders and Sanctum scene in the same checkout. Use a 64-bit Linux Vulkan host with timestamp support, Python 3.11+ and a C11 compiler.

~~~sh
pixi run build-pal
pixi run build-player
pixi run build-shaders
pixi run bake-showcase
python3 bench/run_lights.py . --out bench/.cache/lights.json
python3 bench/run_lights.py . --disable-rt --out bench/.cache/lights-sdf.json
~~~

For a short check append `--width 640 --height 360 --counts 0 1 --frames 4 --warmup 2 --trials 1`. Inspect `profile.rt` in the JSON to identify the actual rendering path. On a device without ray queries both runs can use SDF.

## Scope

The [test adapter](lights_player.c) delegates to the Player. After each tick it replaces the default spot in the mapped camera buffer with a fixed subset of a 16 × 16 grid. The sun, ambient light, scene, camera and environment settings stay constant. The adapter checks current private PAL layouts and rejects 257 lights before loading the Player. Production ECS packing takes the first 256 enabled lights. The adapter bypasses ECS packing and asset import.

The runner checks that the first frame differs from a zero-light control by more pixels than a repeated control. It then measures without screenshots. Animation and exposure remain live. Timings use the completed frame from two slots earlier, checked against the PAL GPU total. Each of four trials discards 30 frames and measures 120. Trials alternate ascending and descending counts. Each result below is the median of the four trial medians.

## Reference run

RTX 3070 Ti Laptop GPU, Vulkan 1.4, Linux, 1920 × 1080 offscreen. Each pair is ResolveOpaque / total GPU time in milliseconds. The RT column describes the scene path. Both paths use the same local light shader without local shadows.

| Point lights | RT scene (ms) | SDF scene (ms) |
| ---: | ---: | ---: |
| 0 | 1.265 / 4.672 | 1.255 / 4.663 |
| 1 | 1.293 / 4.713 | 1.297 / 4.731 |
| 16 | 1.738 / 5.215 | 1.735 / 5.196 |
| 64 | 3.604 / 7.145 | 3.543 / 7.027 |
| 256 | 11.385 / 14.896 | 11.668 / 15.227 |

The 256-light case adds about 10 ms to the opaque pass in this dense grid. The single-light difference is too small to interpret here. This test excludes display presentation and other engines.
