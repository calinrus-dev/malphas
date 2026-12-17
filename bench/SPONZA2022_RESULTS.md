# Intel Sponza 2022 — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

405 instances reference 405 packed meshes and 28 materials. The meshes contain 3,747,018 triangles. Counting every instance gives 3,747,018 triangles before culling. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 10.742 | 10.711 | 11.010 | 11.110 | 10.775 | 11.639 | 10.686, 10.742, 10.849 |
| `cam1_atrium` | SDF | 7.849 | 7.810 | 8.210 | 8.284 | 7.885 | 8.693 | 7.751, 7.849, 7.934 |
| `cam2_colonnade` | RT | 9.934 | 9.897 | 10.210 | 10.268 | 9.968 | 10.957 | 9.934, 9.914, 10.238 |
| `cam2_colonnade` | SDF | 7.482 | 7.477 | 7.815 | 7.865 | 7.508 | 8.357 | 7.482, 7.409, 7.516 |
| `cam3_balcony` | RT | 8.264 | 8.226 | 8.506 | 8.585 | 8.292 | 8.982 | 8.155, 8.265, 8.264 |
| `cam3_balcony` | SDF | 7.119 | 7.074 | 7.494 | 7.567 | 7.147 | 7.708 | 6.933, 7.125, 7.119 |

The four BLEND decal instances account for 8,140 of the packed triangles. The live Vose table indexed 8,098 light bulb triangles.

Pack SHA-256 `33a86632693e37c244a080b4af8612468ee4ec9a3fb2d10f509ecf6a51898377`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
