# Intel Sponza 2022 — headless Vulkan

2026-12-22 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

405 instances reference 405 packed meshes and 28 materials. The meshes contain 3,747,018 triangles. Counting every instance gives 3,747,018 triangles before culling. 134,935 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 11.274 | 10.212 | 17.076 | 18.338 | 11.292 | 18.713 | 11.274, 11.066, 12.336 |
| `cam1_atrium` | SDF | 7.364 | 7.005 | 8.441 | 14.372 | 7.388 | 14.560 | 6.962, 8.018, 7.364 |
| `cam2_colonnade` | RT | 16.324 | 14.818 | 28.660 | 34.235 | 16.722 | 34.452 | 9.774, 16.324, 17.436 |
| `cam2_colonnade` | SDF | 7.919 | 7.127 | 11.345 | 11.845 | 7.938 | 11.669 | 7.919, 6.887, 13.298 |
| `cam3_balcony` | RT | 9.244 | 7.944 | 15.019 | 16.274 | 9.292 | 16.274 | 8.902, 18.324, 9.244 |
| `cam3_balcony` | SDF | 8.239 | 6.875 | 14.369 | 14.975 | 8.245 | 15.016 | 6.206, 17.646, 8.239 |

The four BLEND decal instances account for 8,140 of the packed triangles. The live Vose table indexed 8,098 light bulb triangles.

Pack SHA-256 `18359d19ccba358f70fedb1285f867abcfbd1fb8b7a0a7da21f035b4bf20e11e`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
