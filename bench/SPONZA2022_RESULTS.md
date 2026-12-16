# Intel Sponza 2022 — headless Vulkan

2026-12-16 · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

401 packed instances, 3,738,878 triangles across 401 unique meshes, 28 materials. Player lights and swarm disabled. RT rows cover the entire pack.

**Historical SDF rows.** These runs predate signed volume decoding and [regional SDF selection](SCENES.md#sdf-coverage). They used at most 48 instances.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_atrium` | RT | 9.602 | 9.590 | 9.813 | 9.937 | 9.631 | 10.545 |
| `cam1_atrium` | SDF | 7.178 | 7.179 | 7.337 | 7.413 | 7.211 | 8.187 |
| `cam2_colonnade` | RT | 8.962 | 8.954 | 9.209 | 9.256 | 8.989 | 10.080 |
| `cam2_colonnade` | SDF | 6.859 | 6.850 | 6.980 | 7.060 | 6.895 | 7.677 |
| `cam3_balcony` | RT | 7.164 | 7.155 | 7.356 | 7.439 | 7.188 | 7.998 |
| `cam3_balcony` | SDF | 6.601 | 6.597 | 6.757 | 6.832 | 6.627 | 7.537 |

Pack SHA-256 `3622dddb8a1302c69c8da9fd02a6c5011530057e696736148777d907dcc0862e`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
