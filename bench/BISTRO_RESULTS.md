# Amazon Lumberyard Bistro Exterior — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

1,591 instances reference 1,591 packed meshes and 132 materials. The meshes contain 2,829,226 triangles. Counting every instance gives 2,829,226 triangles before culling. 550,768 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | RT | 17.483 | 17.556 | 17.915 | 18.081 | 17.499 | 18.226 | 16.858, 17.518, 17.483 |
| `cam1_street` | SDF | 10.491 | 10.448 | 10.963 | 11.116 | 10.516 | 11.416 | 10.285, 10.491, 10.566 |
| `cam2_boulevard` | RT | 15.381 | 15.434 | 15.870 | 16.023 | 15.403 | 16.897 | 14.689, 15.791, 15.381 |
| `cam2_boulevard` | SDF | 8.652 | 8.620 | 8.864 | 9.049 | 8.678 | 9.259 | 8.535, 8.711, 8.652 |
| `cam3_intersection` | RT | 19.056 | 19.097 | 19.526 | 19.598 | 19.077 | 20.224 | 18.477, 19.056, 19.486 |
| `cam3_intersection` | SDF | 10.916 | 10.905 | 11.206 | 11.298 | 10.944 | 13.215 | 10.763, 10.916, 11.107 |

Ten MASK materials cover 173 instances. Two BLEND materials cover ten instances. The live Vose table indexed 20,638 triangles from eight uniform maps and two textured shop signs. Six materials use scalar transmission on 46 instances (896 triangles).

Pack SHA-256 `d722998ecefa10d6f15683bc134799b7707b1277ed052845026de77350c1b097`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.
