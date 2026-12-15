# Amazon Lumberyard Bistro — Live Vulkan 1.3 GPU Benchmark Results

Measured live on the **Amazon Lumberyard Bistro Exterior** scene (ORCA v5.2, CC-BY 4.0) using the **exact 3 official camera poses, 60° vertical FOV, and directional sun vector** from Bevy's `examples/large_scenes/bistro/src/main.rs`.

## Hardware & Scene Configuration

- **GPU:** `NVIDIA GeForce RTX 3070 Ti Laptop GPU` (Vulkan `1.4`, `8192 MiB` VRAM)
- **Host OS / Arch:** `Linux 7.3.8-1-cachyos (x86_64)`
- **Backend / Resolution:** `headless_vk` @ `1920x1080` (`--hide-ui`, pure fullscreen 3D viewport)
- **Scene (`bistro_exterior.mpak`):** `2,829,226` triangles, `2,920,583` vertices, `1591` unique meshes/BLASes, `1591` `MINST001` instances, `132` PBR materials, `264` mipmapped BC7 KTX2 bindless textures, `ALPHA_MASK` foliage cutout enabled
- **Measurement:** `120` hardware Vulkan timestamped frames per pose after warmup (`1% low FPS = 1000 / mean(worst 1% GPU frame ms)`)

## Per-Camera GPU Performance (3 Official Bevy Bistro Poses)

| Camera Pose | Ray Tier | Avg GPU (ms) | Avg FPS | p50 (ms) | p99 (ms) | 1% Low FPS | Hi-Z P1+P2 Drawn | Frustum / Hi-Z Culled | TLSF VRAM (MiB) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | Tier 1 (HW RayQuery) | **4.75** | **210.5** | 4.70 | 4.95 | 201.3 | 820+0 | 650 / 121 | 750.1 |
| `cam2_boulevard` | Tier 1 (HW RayQuery) | **4.17** | **239.6** | 4.08 | 4.42 | 225.7 | 479+0 | 164 / 948 | 750.1 |
| `cam3_intersection` | Tier 1 (HW RayQuery) | **5.50** | **181.8** | 5.30 | 7.26 | 136.7 | 1020+0 | 493 / 78 | 750.1 |
| `cam1_street_t0` | Tier 0 (SDF Clipmap) | **7.50** | **133.4** | 7.49 | 7.72 | 129.4 | 820+0 | 650 / 121 | 560.3 |
| `cam2_boulevard_t0` | Tier 0 (SDF Clipmap) | **6.32** | **158.2** | 6.12 | 8.22 | 121.4 | 479+0 | 164 / 948 | 560.3 |
| `cam3_intersection_t0` | Tier 0 (SDF Clipmap) | **8.13** | **123.0** | 8.10 | 8.50 | 117.4 | 1020+0 | 493 / 78 | 560.3 |

## Per-Pass Render Graph GPU Breakdown (Last Frame, us)

| Camera Pose | Tier | TlasBuild | HiZCull P1+P2 | VisRaster P1+P2 | HiZBuild P1+P2 | Sirius GI | Resolve |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | T1 | 58.2 us | 12.3 us | 586.7 us | 163.8 us | 421.8 us | 3481.6 us |
| `cam2_boulevard` | T1 | 57.8 us | 12.3 us | 411.5 us | 162.8 us | 379.9 us | 3097.6 us |
| `cam3_intersection` | T1 | 57.4 us | 12.3 us | 628.9 us | 164.8 us | 493.5 us | 3900.4 us |
| `cam1_street_t0` | T0 | 0.0 us | 13.1 us | 590.4 us | 167.9 us | 1597.4 us | 5323.8 us |
| `cam2_boulevard_t0` | T0 | 0.0 us | 12.1 us | 404.3 us | 162.8 us | 925.7 us | 4599.8 us |
| `cam3_intersection_t0` | T0 | 0.0 us | 12.2 us | 595.8 us | 170.0 us | 1585.2 us | 5987.3 us |

## Reproducibility

```bash
# 1. Fetch & bake Amazon Lumberyard Bistro Exterior (CC-BY 4.0) into gitignored bench/.cache/bistro/
python3 scripts/fetch_bistro.py --bake --max-tex 1024

# 2. Run the 3-camera benchmark (works locally and headless on cloud GPUs such as Google Colab L4)
python3 bench/run_bistro_bench.py --headless --frames 60 --write-md
```

> **Scope Note:** Malphas runs the Bistro Exterior (`2.83M` tris, `1,591` instances, `132` materials, `264` BC7 KTX2 textures) with a single directional sun + Sirius RCPG multi-bounce GI + hardware `VK_KHR_ray_query` shadows + 2-phase Hi-Z indirect culling (`<= 2` CPU draws) and no TAA/Bloom/IBL skybox yet. Multi-light BDA + emissive triangle ReSTIR DI + HDRI skybox IBL are scheduled for the next milestone.
