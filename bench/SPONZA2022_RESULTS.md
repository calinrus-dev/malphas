# Intel Sponza 2022: headless Vulkan

2026-12-26 UTC, NVIDIA GeForce RTX 3070 Ti Laptop GPU, commit `dcb7fe74`, driver 620.85.02, 1920 x 1080, Linux-7.4.0-3-cachyos-x86_64-with-glibc2.44

405 instances reference 405 packed meshes and 28 materials. The meshes contain 3,747,018 triangles. Counting every instance gives 3,747,018 triangles before culling. 134,935 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. The SDF path traces boxes, spheres and one distance volume per imported mesh.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 9.158 | 8.885 | 9.472 | 14.148 | 9.188 | 14.498 | 8.936, 9.231, 9.158 |
| `cam1_atrium` | SDF | 8.478 | 8.312 | 8.781 | 14.143 | 8.512 | 14.498 | 8.339, 8.478, 8.631 |
| `cam2_colonnade` | RT | 8.335 | 8.239 | 8.819 | 18.203 | 8.323 | 18.273 | 8.267, 8.335, 8.631 |
| `cam2_colonnade` | SDF | 8.132 | 7.820 | 8.414 | 14.959 | 8.209 | 14.972 | 8.010, 8.132, 8.187 |
| `cam3_balcony` | RT | 7.165 | 7.013 | 7.585 | 9.414 | 7.199 | 11.692 | 7.017, 7.165, 7.313 |
| `cam3_balcony` | SDF | 7.318 | 7.023 | 7.668 | 11.855 | 7.349 | 12.773 | 7.252, 7.318, 7.407 |

The laptop ran on AC power with the `balanced` power profile and its desktop session open on the same GPU. Under load the GPU runs at its power limit, between 97 and 104 W. Each sample uses about 613 MiB of VRAM with ray queries and 414 MiB without.

On this GPU the SDF path is 7% faster than ray queries in `cam1_atrium` and 2% faster in `cam2_colonnade`. In `cam3_balcony` it is 2% slower, and the trials of both paths overlap. In the `v0.2.0` run of the same day (`b4a43936`) it was slower in all three. With [#528](https://github.com/calinrus-dev/malphas/pull/528) its means drop by 12 to 13%, from 9.66, 9.38 and 8.40 ms in camera order, and the ray query means stay within 2%.

The run of 22 December took 7.36, 7.92 and 8.24 ms on the SDF path, which then traced the boxes of the meshes instead of distance volumes. `cam1_atrium` still costs 15% more than that.

The four BLEND decal instances account for 8,140 of the packed triangles. The live Vose table indexed 8,098 light bulb triangles.

Pack SHA-256 `18359d19ccba358f70fedb1285f867abcfbd1fb8b7a0a7da21f035b4bf20e11e`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
