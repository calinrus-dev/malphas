# Amazon Lumberyard Bistro Exterior — headless Vulkan

2026-12-22 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

1,591 instances reference 1,591 packed meshes and 132 materials. The meshes contain 2,829,226 triangles. Counting every instance gives 2,829,226 triangles before culling. 550,768 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | RT | 14.569 | 13.332 | 20.352 | 25.594 | 14.618 | 25.364 | 14.182, 14.835, 14.569 |
| `cam1_street` | SDF | 9.072 | 8.738 | 10.598 | 11.922 | 9.118 | 11.453 | 8.873, 9.072, 9.153 |
| `cam2_boulevard` | RT | 13.166 | 12.520 | 18.032 | 20.647 | 13.183 | 21.414 | 13.166, 14.600, 12.356 |
| `cam2_boulevard` | SDF | 9.203 | 8.695 | 12.549 | 13.208 | 9.211 | 13.039 | 9.203, 10.084, 7.813 |
| `cam3_intersection` | RT | 16.646 | 15.508 | 22.304 | 26.895 | 16.720 | 26.868 | 16.646, 16.095, 16.726 |
| `cam3_intersection` | SDF | 11.957 | 10.624 | 17.124 | 18.244 | 11.981 | 18.534 | 11.996, 11.957, 10.268 |

Ten MASK materials cover 173 instances. Two BLEND materials cover ten instances. The live Vose table indexed 20,638 triangles from eight uniform maps and two textured shop signs. Six materials use scalar transmission on 46 instances (896 triangles).

Pack SHA-256 `d722998ecefa10d6f15683bc134799b7707b1277ed052845026de77350c1b097`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.
