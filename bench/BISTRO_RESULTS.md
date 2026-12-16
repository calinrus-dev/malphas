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
| `cam1_street` | Tier 1 (HW RayQuery) | **4.99** | **200.6** | 4.93 | 6.69 | 149.2 | 820+0 | 650 / 121 | 750.1 |
| `cam2_boulevard` | Tier 1 (HW RayQuery) | **4.24** | **236.1** | 4.24 | 4.27 | 234.0 | 479+0 | 164 / 948 | 750.1 |
| `cam3_intersection` | Tier 1 (HW RayQuery) | **5.86** | **170.8** | 5.86 | 6.03 | 163.2 | 1020+0 | 493 / 78 | 750.1 |
| `cam1_street_t0` | Tier 0 (SDF Clipmap) | **7.71** | **129.6** | 7.56 | 9.17 | 108.5 | 820+0 | 650 / 121 | 560.3 |
| `cam2_boulevard_t0` | Tier 0 (SDF Clipmap) | **6.15** | **162.5** | 6.16 | 6.20 | 161.1 | 479+0 | 164 / 948 | 560.3 |
| `cam3_intersection_t0` | Tier 0 (SDF Clipmap) | **8.20** | **121.9** | 8.14 | 8.54 | 117.0 | 1020+0 | 493 / 78 | 560.3 |

## Per-Pass Render Graph GPU Breakdown (Last Frame, us)

| Camera Pose | Tier | TlasBuild | HiZCull P1+P2 | VisRaster P1+P2 | HiZBuild P1+P2 | Sirius GI | Resolve |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | T1 | 58.4 us | 10.5 us | 596.0 us | 166.9 us | 429.1 us | 3691.5 us |
| `cam2_boulevard` | T1 | 58.8 us | 12.3 us | 406.4 us | 163.8 us | 379.9 us | 3247.1 us |
| `cam3_intersection` | T1 | 58.0 us | 10.2 us | 587.8 us | 163.8 us | 492.5 us | 4499.5 us |
| `cam1_street_t0` | T0 | 0.0 us | 12.2 us | 586.1 us | 163.8 us | 1554.4 us | 5255.2 us |
| `cam2_boulevard_t0` | T0 | 0.0 us | 12.7 us | 404.6 us | 166.9 us | 942.1 us | 4738.0 us |
| `cam3_intersection_t0` | T0 | 0.0 us | 13.2 us | 600.7 us | 166.9 us | 1550.3 us | 5937.2 us |

## Reproducibility

```bash
# 1. Fetch & bake Amazon Lumberyard Bistro Exterior (CC-BY 4.0) into gitignored bench/.cache/bistro/
python3 scripts/fetch_bistro.py --bake --max-tex 1024

# 2. Run the 3-camera benchmark (works locally and headless on cloud GPUs such as Google Colab L4)
python3 bench/run_bistro_bench.py --headless --frames 60 --write-md
```

> **Scope Note:** Malphas runs the Bistro Exterior (`2.83M` tris, `1,591` instances, `132` materials, `264` BC7 KTX2 textures) with a single directional sun + Sirius RCPG multi-bounce GI + hardware `VK_KHR_ray_query` shadows + 2-phase Hi-Z indirect culling (`<= 2` CPU draws) and no TAA/Bloom/IBL skybox yet. Multi-light BDA + emissive triangle ReSTIR DI + HDRI skybox IBL are scheduled for the next milestone.
