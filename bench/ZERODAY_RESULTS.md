# Synthetic emissive hall: headless Vulkan

2027-01-02 UTC, NVIDIA GeForce RTX 3070 Ti Laptop GPU, commit `a7b8ba3f`, driver 620.85.02, 1920 x 1080, Linux-7.4.0-3-cachyos-x86_64-with-glibc2.44

141 instances reference 4 packed meshes and 8 materials. The meshes contain 260 triangles. Counting every instance gives 11,896 triangles before culling. 0 packed vertices have negative tangent handedness. The loaded pool adds 2 reserve meshes and 2 reserve materials. Automatic exposure. Player lights and swarm disabled. The SDF path traces boxes, spheres and one distance volume per imported mesh.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_hall_hero` | RT | 4.711 | 4.659 | 5.024 | 5.387 | 4.745 | 5.375 | 4.779, 4.687, 4.711 |
| `cam1_hall_hero` | SDF | 6.916 | 6.850 | 7.357 | 7.508 | 6.949 | 7.473 | 6.697, 6.916, 6.963 |
| `cam2_emissive_core` | RT | 4.690 | 4.587 | 5.097 | 5.308 | 4.725 | 5.362 | 4.629, 4.696, 4.690 |
| `cam2_emissive_core` | SDF | 7.029 | 6.954 | 7.511 | 7.689 | 7.059 | 7.795 | 7.029, 6.981, 7.100 |
| `cam3_gallery_wide` | RT | 4.579 | 4.577 | 4.653 | 4.670 | 4.610 | 4.816 | 4.541, 4.732, 4.579 |
| `cam3_gallery_wide` | SDF | 6.726 | 6.614 | 7.252 | 7.348 | 6.756 | 7.473 | 6.726, 6.616, 6.816 |
| `cam4_ring_open` | RT | 4.744 | 4.735 | 4.805 | 4.865 | 4.774 | 4.994 | 4.704, 4.826, 4.744 |
| `cam4_ring_open` | SDF | 7.099 | 7.022 | 7.674 | 7.815 | 7.123 | 7.933 | 7.099, 7.080, 7.162 |

The SDF path is slower than ray queries in all four cameras, at 6.73 to 7.10 ms against 4.58 to 4.74 ms. Against the run of 26 December 2026 on the same laptop (`dcb7fe74`), the ray query means drop by 15 to 16% and the SDF means by 8 to 10%. The two runs were not interleaved.

The four source meshes include shared emitters. The studio reserves are unused by the packed instances.

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

`cam2_emissive_core` retains the historical pillar occlusion control. `cam4_ring_open` views the ring from the side with the same target and vertical FOV.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
