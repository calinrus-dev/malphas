# Synthetic emissive hall — headless Vulkan

2026-12-16 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

141 packed instances. The loaded pool has 6 meshes, 260 triangles and 10 materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 6.126 | 6.050 | 6.171 | 6.226 | 6.153 | 6.850 | 6.126, 5.851, 6.153 |
| `cam1_hall_hero` | SDF | 5.449 | 5.450 | 5.605 | 5.632 | 5.476 | 6.005 | 5.516, 5.441, 5.449 |
| `cam2_emissive_core` | RT | 6.349 | 6.349 | 6.422 | 6.576 | 6.372 | 6.971 | 6.349, 6.246, 6.358 |
| `cam2_emissive_core` | SDF | 5.629 | 5.630 | 5.706 | 5.721 | 5.663 | 6.105 | 5.629, 5.333, 5.669 |
| `cam3_gallery_wide` | RT | 5.960 | 5.966 | 6.008 | 6.017 | 5.991 | 6.395 | 5.886, 5.960, 5.988 |
| `cam3_gallery_wide` | SDF | 5.545 | 5.551 | 5.677 | 5.725 | 5.571 | 6.174 | 5.545, 5.761, 5.457 |
| `cam4_ring_open` | RT | 6.166 | 6.162 | 6.238 | 6.292 | 6.201 | 6.844 | 6.166, 6.044, 6.353 |
| `cam4_ring_open` | SDF | 5.503 | 5.473 | 5.688 | 5.755 | 5.537 | 6.098 | 5.503, 5.534, 5.473 |

The synthetic source contains four meshes and eight materials. The loaded pool includes additional studio resources.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
