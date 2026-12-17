# Synthetic emissive hall — headless Vulkan

2026-12-17 UTC · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

141 instances reference 4 packed meshes and 8 materials. The meshes contain 260 triangles. Counting every instance gives 11,896 triangles before culling. The loaded pool adds 2 reserve meshes and 2 reserve materials. Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 6.215 | 6.212 | 6.307 | 6.358 | 6.244 | 6.708 | 6.215, 6.147, 7.299 |
| `cam1_hall_hero` | SDF | 5.260 | 5.277 | 5.383 | 5.428 | 5.290 | 5.842 | 5.260, 5.242, 6.006 |
| `cam2_emissive_core` | RT | 6.149 | 6.098 | 6.320 | 6.350 | 6.176 | 6.624 | 6.225, 6.149, 6.086 |
| `cam2_emissive_core` | SDF | 5.231 | 5.220 | 5.378 | 5.440 | 5.255 | 5.791 | 5.161, 5.231, 5.382 |
| `cam3_gallery_wide` | RT | 6.103 | 6.067 | 6.256 | 6.299 | 6.137 | 7.035 | 6.103, 6.226, 6.074 |
| `cam3_gallery_wide` | SDF | 5.274 | 5.270 | 5.369 | 5.583 | 5.305 | 5.955 | 5.224, 5.590, 5.274 |
| `cam4_ring_open` | RT | 6.242 | 6.235 | 6.364 | 6.475 | 6.269 | 6.903 | 6.182, 6.242, 6.360 |
| `cam4_ring_open` | SDF | 5.380 | 5.338 | 5.600 | 5.663 | 5.408 | 6.178 | 5.380, 5.319, 5.477 |

The four source meshes include shared emitters. The studio reserves are unused by the packed instances.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
