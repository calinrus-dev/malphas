# Intel Sponza 2022: headless Vulkan

2026-12-26 UTC, NVIDIA GeForce RTX 3070 Ti Laptop GPU, commit `b4a43936`, driver 620.85.02, 1920 x 1080, Linux-7.4.0-3-cachyos-x86_64-with-glibc2.44

405 instances reference 405 packed meshes and 28 materials. The meshes contain 3,747,018 triangles. Counting every instance gives 3,747,018 triangles before culling. 134,935 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. The SDF path traces boxes, spheres and one distance volume per imported mesh.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_atrium` | RT | 9.125 | 8.819 | 9.434 | 17.056 | 9.146 | 17.040 | 8.903, 9.125, 9.212 |
| `cam1_atrium` | SDF | 9.659 | 9.354 | 10.226 | 17.042 | 9.684 | 17.053 | 9.659, 9.637, 9.673 |
| `cam2_colonnade` | RT | 8.436 | 8.295 | 8.922 | 15.472 | 8.467 | 15.607 | 8.253, 8.436, 8.509 |
| `cam2_colonnade` | SDF | 9.381 | 9.022 | 9.681 | 18.269 | 9.411 | 18.288 | 9.381, 9.212, 9.402 |
| `cam3_balcony` | RT | 7.217 | 7.197 | 7.677 | 9.999 | 7.275 | 12.508 | 7.224, 7.168, 7.217 |
| `cam3_balcony` | SDF | 8.404 | 8.080 | 8.779 | 17.204 | 8.455 | 17.265 | 8.222, 8.404, 8.449 |

The laptop ran on AC power with the `balanced` power profile and its desktop session open on the same GPU. Under load the GPU runs at its power limit, between 97 and 104 W. Each sample uses about 613 MiB of VRAM with ray queries and 414 MiB without.

On this GPU the SDF path is slower than ray queries in all three cameras. It takes 9.66, 9.38 and 8.40 ms where the run of 22 December took 7.36, 7.92 and 8.24 ms. Since then it traces distance volumes instead of the boxes of the meshes, reads the material at each bounce and finds occluders beyond the clipmap.

The four BLEND decal instances account for 8,140 of the packed triangles. The live Vose table indexed 8,098 light bulb triangles.

Pack SHA-256 `18359d19ccba358f70fedb1285f867abcfbd1fb8b7a0a7da21f035b4bf20e11e`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.
