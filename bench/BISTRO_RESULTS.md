# Amazon Lumberyard Bistro Exterior — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

1,591 instances reference 1,591 packed meshes and 132 materials. The meshes contain 2,829,226 triangles. Counting every instance gives 2,829,226 triangles before culling. 550,768 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | RT | 16.623 | 16.618 | 17.056 | 17.392 | 16.670 | 17.656 | 16.152, 16.623, 16.736 |
| `cam1_street` | SDF | 10.022 | 9.997 | 10.243 | 10.345 | 10.051 | 10.570 | 9.775, 10.043, 10.022 |
| `cam2_boulevard` | RT | 14.292 | 14.248 | 14.651 | 14.921 | 14.320 | 15.328 | 13.939, 14.292, 14.718 |
| `cam2_boulevard` | SDF | 8.286 | 8.283 | 8.511 | 8.617 | 8.315 | 8.860 | 8.044, 8.286, 9.053 |
| `cam3_intersection` | RT | 18.038 | 18.037 | 18.667 | 18.822 | 18.068 | 19.139 | 18.038, 18.159, 17.540 |
| `cam3_intersection` | SDF | 10.646 | 10.647 | 10.884 | 11.013 | 10.674 | 11.554 | 10.127, 10.646, 10.780 |

Ten MASK materials cover 173 instances. Two BLEND materials cover ten instances. The live Vose table indexed 20,638 triangles from eight uniform maps and two textured shop signs. Six materials use scalar transmission on 46 instances (896 triangles).

Pack SHA-256 `d722998ecefa10d6f15683bc134799b7707b1277ed052845026de77350c1b097`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.
