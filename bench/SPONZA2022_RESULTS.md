# Intel Sponza 2022 — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

405 instances reference 405 packed meshes and 28 materials. The meshes contain 3,747,018 triangles. Counting every instance gives 3,747,018 triangles before culling. 134,935 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 10.785 | 10.744 | 11.092 | 11.162 | 10.816 | 12.120 | 10.386, 11.028, 10.785 |
| `cam1_atrium` | SDF | 7.908 | 7.871 | 8.303 | 8.344 | 7.934 | 8.794 | 7.619, 8.392, 7.908 |
| `cam2_colonnade` | RT | 10.078 | 10.034 | 10.332 | 10.385 | 10.111 | 10.835 | 9.714, 11.493, 10.078 |
| `cam2_colonnade` | SDF | 7.705 | 7.637 | 8.059 | 8.153 | 7.735 | 8.353 | 7.234, 8.490, 7.705 |
| `cam3_balcony` | RT | 8.503 | 8.475 | 8.754 | 8.826 | 8.535 | 9.188 | 7.977, 9.402, 8.503 |
| `cam3_balcony` | SDF | 7.170 | 7.158 | 7.520 | 7.603 | 7.201 | 7.905 | 6.812, 7.871, 7.170 |

The four BLEND decal instances account for 8,140 of the packed triangles. The live Vose table indexed 8,098 light bulb triangles.

Pack SHA-256 `18359d19ccba358f70fedb1285f867abcfbd1fb8b7a0a7da21f035b4bf20e11e`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
