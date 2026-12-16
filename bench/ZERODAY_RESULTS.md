# Synthetic emissive hall — headless Vulkan

2026-12-16 · NVIDIA GeForce RTX 3070 Ti Laptop GPU · 1920 × 1080 · Linux-7.3.9-1-cachyos-x86_64-with-glibc2.44

141 packed instances, 260 triangles across 6 unique meshes, 10 materials. Player lights and swarm disabled. RT rows cover the entire pack.

**Historical SDF rows.** These runs predate signed volume decoding and [regional SDF selection](SCENES.md#sdf-coverage). They used at most 48 instances.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_hall_hero` | RT | 5.659 | 5.652 | 5.733 | 5.767 | 5.689 | 6.429 |
| `cam1_hall_hero` | SDF | 5.254 | 5.249 | 5.332 | 5.450 | 5.282 | 5.929 |
| `cam2_emissive_core` | RT | 5.550 | 5.542 | 5.602 | 5.643 | 5.577 | 6.180 |
| `cam2_emissive_core` | SDF | 5.096 | 5.090 | 5.140 | 5.187 | 5.122 | 5.796 |
| `cam3_gallery_wide` | RT | 5.530 | 5.524 | 5.605 | 5.623 | 5.563 | 6.223 |
| `cam3_gallery_wide` | SDF | 5.242 | 5.241 | 5.314 | 5.345 | 5.271 | 6.072 |

Pack SHA-256 `2f722aff161e94f04c6f377a2fe27e3fa59571f29d5d5043c39ff220e8a160ca`.

This historical run has three views. The [current suite](SCENES.md#hall-sight-lines) preserves the obstructed `cam2_emissive_core` pose and adds `cam4_ring_open` separately. Earlier partial RT timings are withdrawn.

The live Vose table indexed 10,240 emissive triangles. The synthetic scene is separate from the external Zero-Day asset.
