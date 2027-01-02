# Intel Sponza 2022: headless Vulkan

2027-01-02 UTC, NVIDIA GeForce RTX 3070 Ti Laptop GPU, commit `a7b8ba3f`, driver 620.85.02, 1920 x 1080, Linux-7.4.0-3-cachyos-x86_64-with-glibc2.44

405 instances reference 405 packed meshes and 28 materials. The meshes contain 3,747,018 triangles. Counting every instance gives 3,747,018 triangles before culling. 134,935 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. The SDF path traces boxes, spheres and one distance volume per imported mesh.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 7.964 | 7.923 | 8.548 | 8.628 | 7.987 | 8.685 | 7.964, 8.005, 7.924 |
| `cam1_atrium` | SDF | 7.840 | 7.789 | 8.075 | 8.096 | 7.864 | 8.188 | 7.788, 7.840, 8.126 |
| `cam2_colonnade` | RT | 7.439 | 7.372 | 8.029 | 8.300 | 7.475 | 8.304 | 7.439, 7.467, 7.436 |
| `cam2_colonnade` | SDF | 7.488 | 7.418 | 7.794 | 7.989 | 7.518 | 8.037 | 7.396, 7.488, 7.635 |
| `cam3_balcony` | RT | 6.307 | 6.223 | 6.711 | 6.823 | 6.334 | 6.982 | 6.314, 6.307, 6.238 |
| `cam3_balcony` | SDF | 6.622 | 6.593 | 6.849 | 6.870 | 6.645 | 6.936 | 6.602, 6.622, 6.884 |

Each sample uses about 658 MiB of VRAM with ray queries and 432 MiB without.

The SDF mean is 2% below the ray query mean in `cam1_atrium`, 1% above in `cam2_colonnade` and 5% above in `cam3_balcony`. In the first two the trials of both paths overlap. Against the run of 26 December 2026 on the same laptop (`dcb7fe74`), the ray query means drop by 11 to 13% and the SDF means by 8 to 10%. The two runs were not interleaved.

The four BLEND decal instances account for 8,140 of the packed triangles. The live Vose table indexed 8,098 light bulb triangles.

Pack SHA-256 `18359d19ccba358f70fedb1285f867abcfbd1fb8b7a0a7da21f035b4bf20e11e`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
