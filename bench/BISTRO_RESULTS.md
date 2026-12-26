# Amazon Lumberyard Bistro Exterior: headless Vulkan

## NVIDIA GeForce RTX 3070 Ti Laptop GPU

2026-12-26 UTC, commit `dcb7fe74`, driver 620.85.02, 1920 x 1080, Linux-7.4.0-3-cachyos-x86_64-with-glibc2.44

1,591 instances reference 1,591 packed meshes and 132 materials. The meshes contain 2,829,226 triangles. Counting every instance gives 2,829,226 triangles before culling. 550,768 packed vertices have negative tangent handedness. The loaded pool adds 0 reserve meshes and 0 reserve materials. Automatic exposure. Player lights and swarm disabled. The SDF path traces boxes, spheres and one distance volume per imported mesh.

Median of 3 runs per camera and path. Each run measured 120 frames after 20 warmup frames. All times are milliseconds. GPU sums timed passes. Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | RT | 11.187 | 10.931 | 11.394 | 21.255 | 11.226 | 22.241 | 10.917, 11.187, 11.204 |
| `cam1_street` | SDF | 8.596 | 8.461 | 8.892 | 13.641 | 8.636 | 14.688 | 8.307, 8.596, 8.748 |
| `cam2_boulevard` | RT | 10.003 | 9.731 | 10.468 | 17.689 | 9.999 | 17.480 | 9.733, 10.094, 10.003 |
| `cam2_boulevard` | SDF | 7.400 | 7.179 | 7.681 | 11.968 | 7.432 | 12.888 | 7.088, 7.466, 7.400 |
| `cam3_intersection` | RT | 12.067 | 11.948 | 12.383 | 19.744 | 12.058 | 19.516 | 11.779, 12.067, 12.081 |
| `cam3_intersection` | SDF | 8.435 | 8.285 | 8.762 | 13.595 | 8.502 | 13.840 | 8.212, 8.435, 8.555 |

The laptop ran on AC power with the `balanced` power profile and its desktop session open on the same GPU. Under load the GPU runs at its power limit, between 97 and 104 W. Each sample uses about 824 MiB of VRAM with ray queries and 697 MiB without.

Against the `v0.2.0` run of the same day (`b4a43936`), the SDF means drop by 13 to 16%, from 10.19, 8.53 and 10.02 ms in camera order, and the ray query means stay within 1%. Between the two, [#528](https://github.com/calinrus-dev/malphas/pull/528) made that path refill the SDF clipmap only after a change, skip the spatial reuse pass, which only copied its input without ray queries, take march steps of at least half a voxel and end the BVH walk of a World Cache ray at the first mesh with a distance volume.

Against the run of 22 December on the same laptop, the ray query means drop by 23 to 28% and the SDF means by 5 to 29%, although that path now traces distance volumes instead of the boxes of the meshes and reads the material at each bounce.

Ten MASK materials cover 173 instances. Two BLEND materials cover ten instances. The live Vose table indexed 20,638 triangles from eight uniform maps and two textured shop signs. Six materials use scalar transmission on 46 instances (896 triangles).

Pack SHA-256 `d722998ecefa10d6f15683bc134799b7707b1277ed052845026de77350c1b097`.

Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). Earlier partial RT timings are withdrawn.

The captures come from a separate run of the same build, encoded as WebP at quality 88. T0 differs visibly from T1 in contact shadows, foliage, reflections and the archway, because its distance volumes approximate the triangles. On that path imported meshes do not occlude beyond 30 m from the camera, and the far street comes out too bright. In `cam1_street` it leaves in shadow most of the pavement that the sun reaches with ray queries.

```sh
python3 bench/run_bistro_bench.py --headless --include-tier0 --frames 120 --warmup 20
```

| Camera | T1 ray query | T0 SDF |
| --- | --- | --- |
| `cam1_street` | ![Bistro cam1_street at 1920 x 1080 with ray queries](../docs/assets/bistro/cam1_street_rt.webp) | ![Bistro cam1_street at 1920 x 1080 with the SDF path](../docs/assets/bistro/cam1_street_sdf.webp) |
| `cam2_boulevard` | ![Bistro cam2_boulevard at 1920 x 1080 with ray queries](../docs/assets/bistro/cam2_boulevard_rt.webp) | ![Bistro cam2_boulevard at 1920 x 1080 with the SDF path](../docs/assets/bistro/cam2_boulevard_sdf.webp) |
| `cam3_intersection` | ![Bistro cam3_intersection at 1920 x 1080 with ray queries](../docs/assets/bistro/cam3_intersection_rt.webp) | ![Bistro cam3_intersection at 1920 x 1080 with the SDF path](../docs/assets/bistro/cam3_intersection_sdf.webp) |

## NVIDIA RTX PRO 6000 Blackwell Server Edition

2026-12-25 UTC, commit `0b969b8`, driver 580.82.07 (Vulkan 1.4, 97,887 MiB), AMD EPYC 9B45 (48 logical CPUs, KVM guest), Linux 6.6.159+, 1920 x 1080 headless.

Same pack, cameras, exposure mode and counts as above. T1 traces hardware ray queries against 1,591 BLAS. T0 sets `MALPHAS_DISABLE_RT=1` and uses the SDF path. The table gives the median of three runs per camera and path, each with 120 frames after 20 warmup frames, and all times are milliseconds. The 1% low column converts the slowest 1% of summed GPU times to FPS and excludes presentation. The runs held an exclusive GPU lock.

| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | 1% low (FPS) | Wall mean | Wall p99 | VRAM used (MiB) | GPU means by trial |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cam1_street` | T1 ray query | 1.869 | 1.870 | 1.899 | 1.907 | 521.4 | 1.921 | 2.504 | 817.7 | 1.869, 1.868, 1.871 |
| `cam1_street` | T0 SDF | 2.555 | 2.546 | 2.700 | 2.722 | 365.7 | 2.586 | 2.770 | 696.8 | 2.555, 2.555, 2.559 |
| `cam2_boulevard` | T1 ray query | 1.603 | 1.601 | 1.634 | 1.652 | 603.7 | 1.644 | 1.696 | 817.7 | 1.602, 1.605, 1.603 |
| `cam2_boulevard` | T0 SDF | 1.886 | 1.879 | 1.975 | 1.997 | 496.4 | 1.914 | 2.038 | 696.8 | 1.886, 1.886, 1.886 |
| `cam3_intersection` | T1 ray query | 1.976 | 1.973 | 2.002 | 2.010 | 494.8 | 2.002 | 2.052 | 817.7 | 1.976, 1.977, 1.971 |
| `cam3_intersection` | T0 SDF | 2.464 | 2.461 | 2.626 | 2.655 | 376.0 | 2.490 | 2.692 | 696.8 | 2.463, 2.464, 2.467 |

GPU means repeat within 0.4% across trials. Wall times are noisier because other CPU jobs shared the host: one `cam1_street` T0 trial averaged 3.720 ms of wall time against 2.584 and 2.586 in the other two, with the same GPU mean.

Visibility counts come from the last completed frame and match on both paths.

| Camera | Drawn P1 + P2 | Frustum culled | Hi-Z occluded |
| --- | ---: | ---: | ---: |
| `cam1_street` | 625 + 1 | 806 | 160 |
| `cam2_boulevard` | 332 + 0 | 233 | 1026 |
| `cam3_intersection` | 887 + 0 | 613 | 91 |

Pass timings below are microseconds from the last completed sample, as the median of the three runs. `SiriusUpdate` also times the shadow, specular and fog dispatches that run beside it. Post sums `MotionVecs`, `HalfGBuf`, `TemporalAA`, `Bloom`, `AutoExposure` and `TonemapAndUI`.

| Camera | Path | Hi-Z cull | Vis raster | Hi-Z build | SiriusInvalidate | SiriusUpdate | ResolveOpaque | Post |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | T1 | 18.8 | 273.8 | 33.5 | 0.5 | 1054.4 | 300.8 | 160.8 |
| `cam1_street` | T0 | 16.6 | 278.4 | 33.3 | 553.3 | 1329.2 | 305.3 | 160.8 |
| `cam2_boulevard` | T1 | 16.7 | 168.7 | 36.0 | 0.5 | 986.7 | 245.4 | 161.7 |
| `cam2_boulevard` | T0 | 16.6 | 167.1 | 35.0 | 167.3 | 1057.8 | 241.0 | 157.1 |
| `cam3_intersection` | T1 | 17.0 | 309.4 | 34.3 | 0.5 | 1128.0 | 303.8 | 163.8 |
| `cam3_intersection` | T0 | 16.8 | 309.2 | 34.0 | 363.9 | 1181.6 | 305.2 | 162.6 |

`TlasBuild` and `SceneScatter` stay at or below 0.3 us in this static scene.

After [scene preparation](SCENES.md) and the shader, Player and PAL builds, reproduce one trial with:

```sh
python3 bench/run_bistro_bench.py --headless --include-tier0 --frames 120 --warmup 20 \
  --no-captures --out-json bench/.cache/bistro/blackwell.json
```
