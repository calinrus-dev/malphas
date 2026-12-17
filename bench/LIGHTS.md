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

For a short check append `--width 640 --height 360 --counts 0 1 257 1024 --frames 4 --warmup 2 --trials 1`. Inspect `profile.rt` in the JSON to identify the actual rendering path. On a device without ray queries both runs can use SDF.

## Equal-duration trials

Use the same minimum wall time for warmup and measurement when comparing CPU cost across loads. Keep background activity low. Run both spacing factors for each rendering path, then repeat in reverse order to check for thermal drift.

~~~sh
python3 bench/run_lights.py . --seconds 4 --out bench/.cache/dense.json
python3 bench/run_lights.py . --seconds 4 --spread --out bench/.cache/spread.json
~~~

Add `--disable-rt` and use separate output paths to repeat on SDF. With `--spread` the XZ spacing grows fourfold about the first point. Count, range, intensity, order and the tail control stay fixed. This changes how many lights reach a surface. The loop still scans the entire list.

`--seconds` replaces `--warmup` and `--frames`. The runner checks each PAL total before selecting two consecutive intervals from the tick clock. Each ends at the first whole frame reaching its own target. Excess warmup time does not count toward measurement. Short runs trigger a fresh process with a larger frame budget. The JSON records discarded budgets, the measured half-open frame range, both durations and the selected samples. The PAL field `avg_wall_ms` covers its full post-warmup budget. Use `wall_us` for the selected window.

`thread_cpu_us` counts CPU time on the Player tick thread. `process_cpu_cores` divides summed process CPU time by elapsed time over the selected interval. It can exceed one when workers run concurrently. `temperature_c` contains GPU readings before and after the process, or nulls without a unique matching NVIDIA device. Keep trial medians separate when checking their spread. Short checks with fewer than 100 frames cannot resolve the upper percentile reliably.

## Scope

The [test adapter](lights_player.c) delegates to the Player. After each tick it replaces the default spot in the mapped camera buffer with 0, 1, 16, 64, 256, 257 or 1024 enabled points. The first 256 keep their original 16 × 16 grid. Three more grids interleave at half-cell offsets. Counts use nested subsets of distinct positions with fixed range, color and intensity. The sun, ambient light, scene, camera and environment stay constant.

The adapter checks the private PAL buffer size and rejects 1025 lights before loading the Player. It bypasses ECS packing and asset import. ECS sync still takes the first 256 enabled lights because the host camera pointer carries no capacity. The PAL owns the larger allocation for packed lights. Rebuild the PAL and shaders together.

The runner checks that the first frame differs from a zero-light control by more pixels than a repeated control. For each count above 256 a separate frame enables only the last slot, using the first point’s position. This catches a stale shader that truncates the list. The JSON records changed pixels under `pixels.tail_only`. Timed runs enable the full grid subset and take no screenshots. Animation remains live. Exposure is fixed at EV100 0. Timings use the completed frame from two slots earlier, checked against the PAL GPU total. In the default fixed-frame mode, each of four trials discards 30 frames and measures 120. Trials alternate ascending and descending counts. The JSON gives the median of four trial medians and the median of four nearest-rank p99 values. At 120 frames the p99 is the second slowest frame.

`process_cpu_us` measures CPU consumed by all process threads between consecutive Player tick entries. It includes the adapter, driver threads and host work. It excludes time asleep. CPU and GPU intervals can overlap. The wall mean from the PAL remains separate. Two in-flight camera buffers each reserve 65,536 bytes for lights, an increase of 98,304 bytes in total.

## Local shadow check

Run `python3 tests/check_shadows.py` from the repository root on Linux with a ray-query device after the builds above. The test renders a receiver and a striped panel at 640 × 360 with fixed exposure. The local fixture sets sun intensity to zero, places the light at (1.5, 0.4, 1) and samples the same 11 × 11 receiver patch at frame 24. It checks the selected pipeline using `LOCAL_SHADOWS | resolve_rt` in the final telemetry. The adapter bypasses ECS packing.

Median display green on an RTX 3070 Ti Laptop, Linux. The light stays on when its shadow flag is cleared.

| Light | Shadows off | Panel in front | Panel past the source | Hole in panel |
| --- | ---: | ---: | ---: | ---: |
| Point | 188 | 34 | 189 | 189 |
| Spot | 188 | 34 | 189 | 189 |
| Directional | 180 | 34 | 36 | 180 |

The directional ray continues past the point light position. The SDF path has no local shadows. The RT shader traces up to six eligible lights per pixel in buffer order. The test places a bright light after five or six dim lights to distinguish these cases. Lights beyond the budget still contribute without shadowing. These are image checks, separate from the timings below.

## Static glTF lights

The same `tests/check_shadows.py` command also bakes glTF files and renders the resulting packs through the unmodified Player. This part uses neither the adapter nor a sun override. The [glTF extension](https://github.com/KhronosGroup/glTF/tree/main/extensions/2.0/Khronos/KHR_lights_punctual) specifies candela for point and spot lights and lux for directional lights. The baker preserves those numeric values and linear RGB, transforms local −Z through the node hierarchy, and stores cone cosines. An omitted range uses the largest finite float. Node scale affects positions and orientation but leaves light properties unchanged. Flattened unit normalization also rescales positions and finite ranges into the normalized scene.

On the same GPU at 640 × 360, the point light at 100 cd gave median display green 190 at the receiver. It fell to 126 at 25 cd and 38 with a 2 m range or zero intensity. A spot gave 190 inside its cone and 38 at the side. The directional light at 6 lux gave 180 at the receiver. These samples check direction and falloff. The engine's exposure and output are not calibrated for absolute photometry.

The general baker rejects a 1025th referenced light before writing the pack. Zero intensity or black color leaves the node disabled. Active lights request shadows subject to the budget above. Use `--no-local-lights` to suppress the imported list, including directional entries. Light animation, editable light imports and the separate scene-specific importers are outside this path.

## Packed light reference through 1,024 lights

RTX 3070 Ti Laptop GPU, Vulkan 1.4, Linux, 1920 × 1080 offscreen at EV100 0. The scene uses RT or SDF. Both cases use the unshadowed opaque light loop. Each cell reports milliseconds. The three GPU values are ResolveOpaque, total and total p99. CPU is the median process time across all threads per tick interval. It can exceed wall time.

| Points | RT GPU | RT CPU | SDF GPU | SDF CPU |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 1.31 / 4.82 / 5.07 | 3.49 | 1.31 / 4.72 / 4.86 | 2.34 |
| 1 | 1.34 / 4.82 / 4.99 | 3.21 | 1.35 / 4.76 / 4.91 | 2.40 |
| 16 | 1.79 / 5.31 / 5.56 | 3.26 | 1.84 / 5.34 / 5.42 | 2.49 |
| 64 | 3.72 / 7.29 / 7.62 | 3.11 | 3.85 / 7.38 / 7.57 | 3.43 |
| 256 | 11.94 / 15.48 / 15.96 | 3.39 | 12.44 / 15.99 / 16.45 | 3.83 |
| 257 | 12.04 / 15.62 / 15.98 | 3.32 | 12.29 / 15.81 / 16.25 | 5.87 |
| 1,024 | 46.47 / 50.02 / 53.66 | 79.19 | 47.75 / 51.30 / 53.07 | 75.90 |

The 1,024th point alone changed 74,358 pixels on the RT path and 100,698 on SDF. Repeating the zero-light control changed 4,939 and 3,555 pixels respectively. The threshold is five display codes in any channel. These checks detect truncation. They do not measure shading accuracy.

The reference scans every entry for each shaded pixel. At 1,024 lights the process CPU time also rises sharply. Isolate that cost before attributing it to light preparation.

## Earlier reference run through 256 lights

These historical runs used live exposure. Repeat the series with fixed exposure before comparing costs.

RTX 3070 Ti Laptop GPU, Vulkan 1.4, Linux, 1920 × 1080 offscreen. Each pair is ResolveOpaque / total GPU time in milliseconds. The RT column describes the scene path. Both paths use the same local light shader without local shadows.

| Point lights | RT scene (ms) | SDF scene (ms) |
| ---: | ---: | ---: |
| 0 | 1.265 / 4.672 | 1.255 / 4.663 |
| 1 | 1.293 / 4.713 | 1.297 / 4.731 |
| 16 | 1.738 / 5.215 | 1.735 / 5.196 |
| 64 | 3.604 / 7.145 | 3.543 / 7.027 |
| 256 | 11.385 / 14.896 | 11.668 / 15.227 |

The 256-light case adds about 10 ms to the opaque pass in this dense grid. The single-light difference is too small to interpret here. This test excludes display presentation and other engines.
