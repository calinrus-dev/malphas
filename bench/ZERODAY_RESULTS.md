# Synthetic emissive hall — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

141 packed instances. The loaded pool has 6 meshes, 260 triangles and 10 materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 5.671 | 5.669 | 5.742 | 5.786 | 5.694 | 6.397 | 5.560, 5.671, 5.787 |
| `cam1_hall_hero` | SDF | 5.142 | 5.142 | 5.217 | 5.253 | 5.175 | 5.876 | 5.105, 5.142, 5.453 |
| `cam2_emissive_core` | RT | 5.676 | 5.648 | 5.788 | 5.810 | 5.704 | 6.605 | 5.554, 5.676, 5.698 |
| `cam2_emissive_core` | SDF | 5.054 | 5.053 | 5.225 | 5.411 | 5.080 | 5.719 | 5.412, 5.009, 5.054 |
| `cam3_gallery_wide` | RT | 5.586 | 5.550 | 5.942 | 5.974 | 5.627 | 6.823 | 5.586, 5.561, 5.821 |
| `cam3_gallery_wide` | SDF | 5.171 | 5.161 | 5.277 | 5.389 | 5.198 | 5.816 | 5.107, 5.171, 5.265 |
| `cam4_ring_open` | RT | 5.750 | 5.745 | 5.849 | 5.889 | 5.779 | 6.597 | 5.692, 5.750, 5.796 |
| `cam4_ring_open` | SDF | 5.183 | 5.174 | 5.291 | 5.365 | 5.208 | 5.795 | 5.149, 5.183, 5.239 |

The synthetic source contains four meshes and eight materials. The loaded pool includes additional studio resources.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
