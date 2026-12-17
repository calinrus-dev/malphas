# Amazon Lumberyard Bistro Exterior — headless Vulkan

2026-12-16 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

1,591 packed instances. The loaded pool has 1,591 meshes, 2,829,226 triangles and 132 materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | RT | 13.496 | 13.460 | 13.857 | 14.053 | 13.539 | 14.319 | 13.496, 13.607, 13.362 |
| `cam1_street` | SDF | 8.978 | 8.980 | 9.195 | 9.242 | 9.011 | 9.728 | 8.818, 9.618, 8.978 |
| `cam2_boulevard` | RT | 11.496 | 11.473 | 11.813 | 11.895 | 11.527 | 12.136 | 11.762, 11.496, 11.460 |
| `cam2_boulevard` | SDF | 7.403 | 7.399 | 7.650 | 7.718 | 7.429 | 8.085 | 7.591, 7.403, 7.337 |
| `cam3_intersection` | RT | 15.459 | 15.478 | 16.064 | 16.377 | 15.490 | 16.448 | 15.527, 15.451, 15.459 |
| `cam3_intersection` | SDF | 9.695 | 9.695 | 9.959 | 9.988 | 9.727 | 10.293 | 9.634, 9.695, 9.712 |

The ten MASK materials cover 173 instances. The importer treats the two BLEND materials as opaque. The pack omits emissive texture maps.

Pack SHA-256 `0751d0c0576a2cc230147321deb629f22216dbd08a388382241b223b6cb6e1db`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.
