# Intel Sponza 2022 — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

405 packed instances. The loaded pool has 405 meshes, 3,747,018 triangles and 28 materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 10.802 | 10.770 | 11.166 | 11.280 | 10.829 | 11.733 | 9.975, 10.802, 11.111 |
| `cam1_atrium` | SDF | 7.625 | 7.590 | 7.968 | 8.020 | 7.646 | 8.424 | 7.491, 7.625, 7.678 |
| `cam2_colonnade` | RT | 9.422 | 9.405 | 9.606 | 9.683 | 9.441 | 10.423 | 9.357, 9.422, 9.851 |
| `cam2_colonnade` | SDF | 7.103 | 7.066 | 7.405 | 7.485 | 7.129 | 8.018 | 7.063, 7.103, 7.266 |
| `cam3_balcony` | RT | 7.656 | 7.633 | 7.891 | 7.971 | 7.680 | 8.415 | 7.586, 7.656, 7.817 |
| `cam3_balcony` | SDF | 6.732 | 6.712 | 7.066 | 7.156 | 6.757 | 7.664 | 6.673, 6.732, 6.850 |

The four BLEND decal instances account for 8,140 of the packed triangles.

Pack SHA-256 `33a86632693e37c244a080b4af8612468ee4ec9a3fb2d10f509ecf6a51898377`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
