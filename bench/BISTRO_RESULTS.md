# Amazon Lumberyard Bistro Exterior — headless Vulkan

> Historical workload before restoring uniform emission. Rebuild the pack and rerun the suite before comparing with the current renderer.

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

1,591 packed instances. The loaded pool has 1,591 meshes, 2,829,226 triangles and 132 materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | RT | 12.644 | 12.642 | 12.848 | 12.894 | 12.674 | 13.657 | 12.131, 12.700, 12.644 |
| `cam1_street` | SDF | 8.512 | 8.504 | 8.724 | 8.790 | 8.540 | 9.452 | 8.248, 8.512, 8.556 |
| `cam2_boulevard` | RT | 10.853 | 10.844 | 11.040 | 11.121 | 10.891 | 11.803 | 10.424, 11.049, 10.853 |
| `cam2_boulevard` | SDF | 6.949 | 6.943 | 7.209 | 7.277 | 6.980 | 7.706 | 6.744, 6.949, 7.011 |
| `cam3_intersection` | RT | 14.058 | 14.043 | 14.448 | 14.651 | 14.097 | 15.266 | 13.683, 14.058, 14.150 |
| `cam3_intersection` | SDF | 9.056 | 9.057 | 9.248 | 9.299 | 9.087 | 10.097 | 8.838, 9.056, 9.112 |

Ten MASK materials cover 173 instances. Two BLEND materials cover ten instances. The pack still omits emissive texture maps.

Pack SHA-256 `ddc278274741966b02a51e5a581317aa603ecf1b2a7cbdc6d7905cd05f2c1cf0`.

To measure the current workload, run `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.
