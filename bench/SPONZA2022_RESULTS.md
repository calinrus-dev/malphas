# Intel Sponza 2022 — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

405 instances reference 405 packed meshes and 28 materials. The meshes contain 3,747,018 triangles. Counting every instance gives 3,747,018 triangles before culling. 134,935 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 11.223 | 11.197 | 11.567 | 11.633 | 11.250 | 12.075 | 11.063, 11.223, 11.684 |
| `cam1_atrium` | SDF | 8.203 | 8.178 | 8.605 | 8.683 | 8.229 | 9.192 | 8.203, 8.074, 8.445 |
| `cam2_colonnade` | RT | 10.525 | 10.448 | 10.954 | 11.000 | 10.554 | 11.766 | 10.378, 10.525, 10.888 |
| `cam2_colonnade` | SDF | 7.725 | 7.702 | 8.098 | 8.148 | 7.755 | 8.514 | 7.717, 7.725, 8.037 |
| `cam3_balcony` | RT | 8.494 | 8.467 | 8.788 | 8.847 | 8.525 | 9.266 | 8.474, 8.494, 8.684 |
| `cam3_balcony` | SDF | 7.334 | 7.305 | 7.725 | 7.789 | 7.363 | 8.395 | 7.295, 7.334, 7.415 |

The four BLEND decal instances account for 8,140 of the packed triangles. The live Vose table indexed 8,098 light bulb triangles.

Pack SHA-256 `18359d19ccba358f70fedb1285f867abcfbd1fb8b7a0a7da21f035b4bf20e11e`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
