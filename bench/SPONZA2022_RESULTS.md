# Intel Sponza 2022 — headless Vulkan

2026-12-16 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

401 packed instances. The loaded pool has 401 meshes, 3,738,878 triangles and 28 materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 10.591 | 10.536 | 10.963 | 11.069 | 10.615 | 11.408 | 10.591, 10.638, 10.104 |
| `cam1_atrium` | SDF | 7.975 | 7.950 | 8.324 | 8.436 | 8.004 | 8.801 | 8.045, 7.975, 7.955 |
| `cam2_colonnade` | RT | 9.563 | 9.518 | 10.035 | 10.177 | 9.595 | 10.424 | 9.506, 9.563, 9.852 |
| `cam2_colonnade` | SDF | 7.652 | 7.596 | 8.018 | 8.067 | 7.677 | 8.435 | 7.652, 7.670, 7.476 |
| `cam3_balcony` | RT | 7.527 | 7.485 | 7.780 | 7.864 | 7.561 | 8.256 | 7.803, 7.527, 7.516 |
| `cam3_balcony` | SDF | 7.123 | 7.067 | 7.486 | 7.522 | 7.153 | 7.843 | 7.127, 7.123, 6.962 |

The importer skips geometry using the translucent BLEND material. Counts describe the resulting pack.

Pack SHA-256 `f06da89700031d54496fe0b44ba1a35b40a2174882874de77ed1f126a3f654fd`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
