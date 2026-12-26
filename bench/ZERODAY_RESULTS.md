# Synthetic emissive hall: headless Vulkan

2026-12-26 UTC, NVIDIA GeForce RTX 3070 Ti Laptop GPU, commit `dcb7fe74`, driver 620.85.02, 1920 x 1080, Linux-7.4.0-3-cachyos-x86_64-with-glibc2.44

141 instances reference 4 packed meshes and 8 materials. The meshes contain 260 triangles. Counting every instance gives 11,896 triangles before culling. 0 packed vertices have negative tangent handedness. The loaded pool adds 2 reserve meshes and 2 reserve materials. Automatic exposure. Player lights and swarm disabled. The SDF path traces boxes, spheres and one distance volume per imported mesh.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 5.583 | 5.602 | 5.895 | 8.222 | 5.637 | 10.611 | 5.473, 5.583, 5.671 |
| `cam1_hall_hero` | SDF | 7.550 | 7.348 | 7.886 | 13.825 | 7.584 | 14.046 | 7.473, 7.578, 7.550 |
| `cam2_emissive_core` | RT | 5.554 | 5.499 | 5.775 | 10.539 | 5.586 | 10.974 | 5.448, 5.554, 5.580 |
| `cam2_emissive_core` | SDF | 7.788 | 7.556 | 8.148 | 16.589 | 7.818 | 16.591 | 7.718, 7.838, 7.788 |
| `cam3_gallery_wide` | RT | 5.416 | 5.423 | 5.661 | 9.052 | 5.467 | 10.871 | 5.416, 5.414, 5.500 |
| `cam3_gallery_wide` | SDF | 7.381 | 7.216 | 7.734 | 13.488 | 7.413 | 14.535 | 7.381, 7.379, 7.459 |
| `cam4_ring_open` | RT | 5.639 | 5.633 | 5.889 | 9.214 | 5.721 | 10.660 | 5.583, 5.639, 5.725 |
| `cam4_ring_open` | SDF | 7.780 | 7.555 | 8.235 | 13.085 | 7.814 | 13.314 | 7.674, 7.782, 7.780 |

The laptop ran on AC power with the `balanced` power profile and its desktop session open on the same GPU. Under load the GPU runs at its power limit, between 97 and 104 W. On this GPU the SDF path is slower than ray queries in all four cameras, at 7.38 to 7.79 ms against 5.42 to 5.64 ms. With [#528](https://github.com/calinrus-dev/malphas/pull/528) its means drop by 6 to 7% from the `v0.2.0` run of the same day (`b4a43936`). On 22 December it took 4.82 to 5.27 ms.

The four source meshes include shared emitters. The studio reserves are unused by the packed instances.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
