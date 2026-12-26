# Synthetic emissive hall: headless Vulkan

2026-12-26 UTC, NVIDIA GeForce RTX 3070 Ti Laptop GPU, commit `b4a43936`, driver 620.85.02, 1920 x 1080, Linux-7.4.0-3-cachyos-x86_64-with-glibc2.44

141 instances reference 4 packed meshes and 8 materials. The meshes contain 260 triangles. Counting every instance gives 11,896 triangles before culling. 0 packed vertices have negative tangent handedness. The loaded pool adds 2 reserve meshes and 2 reserve materials. Automatic exposure. Player lights and swarm disabled. The SDF path traces boxes, spheres and one distance volume per imported mesh.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 5.627 | 5.531 | 5.826 | 11.285 | 5.597 | 12.115 | 5.681, 5.511, 5.627 |
| `cam1_hall_hero` | SDF | 8.097 | 7.824 | 8.487 | 15.483 | 8.048 | 16.227 | 7.968, 8.097, 8.158 |
| `cam2_emissive_core` | RT | 5.532 | 5.500 | 5.803 | 9.736 | 5.572 | 11.369 | 5.532, 5.611, 5.507 |
| `cam2_emissive_core` | SDF | 8.326 | 8.108 | 8.767 | 15.556 | 8.390 | 15.595 | 8.301, 8.326, 8.439 |
| `cam3_gallery_wide` | RT | 5.546 | 5.397 | 5.714 | 11.190 | 5.592 | 11.556 | 5.515, 5.547, 5.546 |
| `cam3_gallery_wide` | SDF | 7.883 | 7.708 | 8.342 | 13.504 | 7.950 | 13.723 | 7.881, 7.952, 7.883 |
| `cam4_ring_open` | RT | 5.694 | 5.608 | 5.904 | 9.520 | 5.766 | 10.891 | 5.728, 5.671, 5.694 |
| `cam4_ring_open` | SDF | 8.308 | 8.082 | 8.905 | 13.786 | 8.356 | 13.924 | 8.308, 8.278, 8.351 |

The laptop ran on AC power with the `balanced` power profile and its desktop session open on the same GPU. Under load the GPU runs at its power limit, between 97 and 104 W. On this GPU the SDF path is slower than ray queries in all four cameras, at 7.88 to 8.33 ms against 4.82 to 5.27 ms on 22 December.

The four source meshes include shared emitters. The studio reserves are unused by the packed instances.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
