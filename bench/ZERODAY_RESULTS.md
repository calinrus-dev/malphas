# Synthetic emissive hall — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

141 instances reference 4 packed meshes and 8 materials. The meshes contain 260 triangles. Counting every instance gives 11,896 triangles before culling. 0 packed vertices have negative tangent handedness. The loaded pool adds 2 reserve meshes and 2 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 6.265 | 6.259 | 6.334 | 6.361 | 6.296 | 6.820 | 6.067, 6.265, 6.373 |
| `cam1_hall_hero` | SDF | 5.421 | 5.422 | 5.494 | 5.509 | 5.444 | 5.792 | 5.423, 5.320, 5.421 |
| `cam2_emissive_core` | RT | 6.195 | 6.184 | 6.309 | 6.430 | 6.222 | 6.770 | 5.988, 6.195, 6.285 |
| `cam2_emissive_core` | SDF | 5.171 | 5.170 | 5.247 | 5.323 | 5.205 | 5.906 | 5.052, 5.171, 5.235 |
| `cam3_gallery_wide` | RT | 6.132 | 6.173 | 6.262 | 6.341 | 6.162 | 6.796 | 5.996, 6.132, 6.421 |
| `cam3_gallery_wide` | SDF | 5.358 | 5.396 | 5.507 | 5.522 | 5.387 | 5.971 | 5.358, 5.315, 5.576 |
| `cam4_ring_open` | RT | 6.454 | 6.437 | 6.626 | 6.689 | 6.481 | 7.231 | 6.669, 6.387, 6.454 |
| `cam4_ring_open` | SDF | 5.475 | 5.415 | 5.709 | 5.760 | 5.509 | 6.001 | 5.637, 5.475, 5.420 |

The four source meshes include shared emitters. The studio reserves are unused by the packed instances.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
