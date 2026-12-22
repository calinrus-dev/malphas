# Synthetic emissive hall — headless Vulkan

2026-12-22 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

141 instances reference 4 packed meshes and 8 materials. The meshes contain 260 triangles. Counting every instance gives 11,896 triangles before culling. 0 packed vertices have negative tangent handedness. The loaded pool adds 2 reserve meshes and 2 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 6.701 | 5.874 | 10.403 | 10.849 | 6.740 | 10.871 | 6.701, 7.269, 5.971 |
| `cam1_hall_hero` | SDF | 4.884 | 4.666 | 6.366 | 6.496 | 4.919 | 6.886 | 4.742, 4.884, 6.493 |
| `cam2_emissive_core` | RT | 6.415 | 5.611 | 9.946 | 10.604 | 6.497 | 10.735 | 6.415, 6.971, 5.860 |
| `cam2_emissive_core` | SDF | 5.142 | 4.579 | 8.093 | 9.381 | 5.170 | 9.477 | 4.875, 5.142, 5.722 |
| `cam3_gallery_wide` | RT | 6.412 | 5.709 | 10.233 | 10.570 | 6.475 | 10.714 | 6.412, 7.290, 5.833 |
| `cam3_gallery_wide` | SDF | 4.823 | 4.683 | 6.102 | 6.399 | 4.867 | 6.621 | 4.779, 4.823, 6.472 |
| `cam4_ring_open` | RT | 6.655 | 5.808 | 9.958 | 11.148 | 6.782 | 11.194 | 6.655, 7.788, 6.019 |
| `cam4_ring_open` | SDF | 5.269 | 4.827 | 7.424 | 9.629 | 5.296 | 9.687 | 5.269, 5.115, 6.386 |

The four source meshes include shared emitters. The studio reserves are unused by the packed instances.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
