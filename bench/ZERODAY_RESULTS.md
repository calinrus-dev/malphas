# Synthetic emissive hall — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

141 instances reference 4 packed meshes and 8 materials. The meshes contain 260 triangles. Counting every instance gives 11,896 triangles before culling. 0 packed vertices have negative tangent handedness. The loaded pool adds 2 reserve meshes and 2 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 6.727 | 6.669 | 6.998 | 7.028 | 6.751 | 7.469 | 6.430, 6.757, 6.727 |
| `cam1_hall_hero` | SDF | 5.591 | 5.539 | 5.770 | 5.791 | 5.617 | 5.980 | 5.425, 5.591, 5.701 |
| `cam2_emissive_core` | RT | 6.515 | 6.487 | 6.782 | 6.824 | 6.541 | 7.215 | 6.421, 6.515, 6.751 |
| `cam2_emissive_core` | SDF | 5.515 | 5.463 | 5.716 | 5.775 | 5.539 | 6.065 | 5.332, 5.515, 5.684 |
| `cam3_gallery_wide` | RT | 6.607 | 6.650 | 6.832 | 6.942 | 6.633 | 7.311 | 6.388, 6.717, 6.607 |
| `cam3_gallery_wide` | SDF | 5.572 | 5.570 | 5.685 | 5.731 | 5.600 | 6.141 | 5.562, 5.590, 5.572 |
| `cam4_ring_open` | RT | 6.761 | 6.741 | 6.911 | 6.946 | 6.788 | 7.300 | 6.589, 6.761, 6.793 |
| `cam4_ring_open` | SDF | 5.778 | 5.789 | 5.891 | 5.918 | 5.803 | 6.290 | 5.559, 5.798, 5.778 |

The four source meshes include shared emitters. The studio reserves are unused by the packed instances.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
