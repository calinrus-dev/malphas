# Amazon Lumberyard Bistro Exterior — headless Vulkan

2026-12-16 · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

1,591 packed instances, 2,829,226 triangles across 1,591 unique meshes, 132 materials. Player lights and swarm disabled. RT rows cover the entire pack.

**Historical SDF rows.** These runs predate signed volume decoding and [regional SDF selection](SCENES.md#sdf-coverage). They used at most 48 instances.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | RT | 12.330 | 12.301 | 12.529 | 12.586 | 12.359 | 13.468 |
| `cam1_street` | SDF | 6.843 | 6.831 | 7.014 | 7.082 | 6.873 | 7.887 |
| `cam2_boulevard` | RT | 10.566 | 10.567 | 10.765 | 10.839 | 10.599 | 11.837 |
| `cam2_boulevard` | SDF | 5.121 | 5.123 | 5.173 | 5.188 | 5.155 | 6.012 |
| `cam3_intersection` | RT | 13.512 | 13.485 | 13.747 | 13.860 | 13.542 | 14.725 |
| `cam3_intersection` | SDF | 7.318 | 7.308 | 7.427 | 7.520 | 7.354 | 8.139 |

Pack SHA-256 `2ecd00c2b996a55ccfdec695d261036f4a9b152651b15c19bf4991d5f64beb18`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.
