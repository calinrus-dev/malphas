# Headless scene measurements

The earlier RT runs built the top-level acceleration structure from the Player entity count. Rasterization submitted the packed scene. Retire those RT numbers. The old synthetic hall also indexed 5,120 emissive triangles despite reporting 10,240.

Use a Linux Vulkan device with timestamp support. Fetch the data once, outside measurement. Retain the original attribution and usage terms with the local cache.

~~~sh
pixi run python3 scripts/fetch_bistro.py --bake --max-tex 1024
pixi run python3 scripts/fetch_sponza2022.py --bake
pixi run python3 scripts/fetch_zeroday.py --synthetic-emissive
pixi run bench-scenes --require-rt
~~~

Omit `--require-rt` to allow a device with only the SDF path. Run `pixi run test-bench` for log fixtures and geometry checks without a GPU. For a built checkout, run `python3 bench/run_scene_suite.py --trials 1 --frames 8 --warmup 4 --out bench/.cache/smoke.json` for a short functional check.

| Workload | Packed instances | Verification |
| --- | ---: | --- |
| [Amazon Lumberyard Bistro Exterior](BISTRO_RESULTS.md) | 1,591 | Three quaternion cameras, 60° vertical FOV |
| [Intel Sample Library, Sponza 2022](SPONZA2022_RESULTS.md) | 401 | Three look-at cameras. The optional swarm runs separately |
| [Synthetic hall](ZERODAY_RESULTS.md) | 141 | 80 panels × 32 cells × 4 triangles, verified against the packed geometry and the live Vose table |

## Reading a run

The default `bench/.cache/scene-suite.json` contains three independent process runs per camera and path, rotating scene and camera order and reversing the tier order on alternate trials. Each sample measures 120 frames after 20 warmup frames at 1920 × 1080 without presentation, screenshots, local Player lights or swarm. For RT-capable devices the suite collects 54 samples. On SDF-only devices it collects 27. The summary takes the median of each per-run metric, including each run's p99. Keep the samples when publishing a comparison.

The runner checks device, extent, pass list, instance counts, frame counts, and scene and executable hashes. The PAL reports the last submitted TLAS count after capacity clamping. The runner also budgets 4,096 uploads per frame for initial seeding. A partial scene, an unexpected light, missing trial or inconsistent fallback aborts publication. The output file is replaced only after validation. GPU times sum timestamped passes. Wall times measure intervals between frame starts. Individual pass entries describe the last completed sample only.

Use [the separate light test](LIGHTS.md) for 0–256 unshadowed points. A count of emissive triangles is neither a count of local lights nor a measure of samples per pixel.

## Cross-engine comparison

Camera poses and resolution alone cannot establish equal work. Match the input geometry, masks, PBR maps, samplers, sun, exposure, ambient lighting, antialiasing and output path first. Check a reference shadow and neutral material before timing. A failed feature match belongs in a separate native-renderer comparison.

Malphas currently uses a fixed solar color scaled by the environment, automatic exposure and temporal filtering. The sun metadata alone does not calibrate output. Local lights in the active opaque pass lack local shadows. Record missing features, shader variants, import losses and the original screenshots alongside release builds, repeated timings, frame tails and memory on the same device. Keep slow and inconclusive views in the report.
