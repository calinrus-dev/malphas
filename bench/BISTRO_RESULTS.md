# Amazon Lumberyard Bistro Exterior — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

1,591 instances reference 1,591 packed meshes and 132 materials. The meshes contain 2,829,226 triangles. Counting every instance gives 2,829,226 triangles before culling. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | RT | 16.740 | 16.704 | 17.339 | 17.611 | 16.778 | 18.101 | 15.504, 17.228, 16.740 |
| `cam1_street` | SDF | 10.001 | 9.999 | 10.232 | 10.334 | 10.032 | 11.065 | 10.001, 10.519, 9.958 |
| `cam2_boulevard` | RT | 13.897 | 13.886 | 14.342 | 14.515 | 13.929 | 15.109 | 13.769, 13.897, 14.315 |
| `cam2_boulevard` | SDF | 8.277 | 8.281 | 8.510 | 8.638 | 8.308 | 9.066 | 8.277, 8.099, 8.304 |
| `cam3_intersection` | RT | 18.326 | 18.292 | 19.104 | 19.428 | 18.357 | 19.756 | 17.559, 18.326, 19.176 |
| `cam3_intersection` | SDF | 10.420 | 10.428 | 10.657 | 10.740 | 10.445 | 11.069 | 10.420, 10.271, 11.163 |

Ten MASK materials cover 173 instances. Two BLEND materials cover ten instances. The live Vose table indexed 20,638 triangles from eight uniform maps and two textured shop signs. Six materials use scalar transmission on 46 instances (896 triangles).

Pack SHA-256 `bb999d99cc5594db6cdfc9a02c1df5647945148ac2861f9b6bc7baa2a67ef898`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.
