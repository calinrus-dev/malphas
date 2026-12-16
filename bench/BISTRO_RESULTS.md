# Amazon Lumberyard Bistro — Live Vulkan 1.3 GPU Benchmark Results

Measured live on the **Amazon Lumberyard Bistro Exterior** scene (ORCA v5.2, CC-BY 4.0) using the **exact 3 official camera poses, 60° vertical FOV, and directional sun vector** from Bevy's `examples/large_scenes/bistro/src/main.rs`.

## Hardware & Scene Configuration

- **GPU:** `NVIDIA GeForce RTX 3070 Ti Laptop GPU` (Vulkan `1.4`, `8192 MiB` VRAM)
- **Host OS / Arch:** `Linux 7.3.9-1-cachyos (x86_64)`
- **Backend / Resolution:** `headless_vk` @ `1920x1080` (`--hide-ui`, pure fullscreen 3D viewport)
- **Scene (`bistro_exterior.mpak`):** `2,829,226` triangles, `2,920,583` vertices, `1591` unique meshes/BLASes, `1591` `MINST001` instances, `132` PBR materials, `264` mipmapped BC7 KTX2 bindless textures, `ALPHA_MASK` foliage cutout enabled
- **Measurement:** `120` hardware Vulkan timestamped frames per pose after 20 warmup frames. GPU FPS equivalents use the summed pass durations, excluding presentation.

## Per-Camera GPU Performance (3 Official Bevy Bistro Poses)

| Camera Pose | Ray Tier | Avg GPU (ms) | GPU FPS equiv. | p50 GPU (ms) | p99 GPU (ms) | 1% Low GPU FPS | Avg wall (ms) | p99 wall (ms) | Hi-Z P1+P2 Drawn | Frustum / Hi-Z Culled | TLSF VRAM (MiB) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | Tier 1 (HW RayQuery) | **6.06** | **164.9** | 6.06 | 6.17 | 161.8 | 6.097 | 6.937 | 821+0 | 650 / 120 | 799.2 |
| `cam2_boulevard` | Tier 1 (HW RayQuery) | **5.17** | **193.3** | 5.17 | 5.26 | 188.6 | 5.203 | 5.664 | 480+0 | 164 / 947 | 799.2 |
| `cam3_intersection` | Tier 1 (HW RayQuery) | **6.93** | **144.2** | 6.91 | 7.23 | 136.7 | 6.960 | 8.083 | 1020+1 | 493 / 78 | 799.2 |
| `cam1_street_t0` | Tier 0 (SDF Clipmap) | **7.01** | **142.6** | 6.99 | 7.24 | 137.2 | 7.042 | 7.422 | 821+0 | 650 / 120 | 624.2 |
| `cam2_boulevard_t0` | Tier 0 (SDF Clipmap) | **5.30** | **188.5** | 5.31 | 5.38 | 185.8 | 5.336 | 5.941 | 480+0 | 164 / 947 | 624.2 |
| `cam3_intersection_t0` | Tier 0 (SDF Clipmap) | **7.47** | **133.8** | 7.45 | 7.75 | 129.0 | 7.503 | 7.912 | 1020+1 | 493 / 78 | 624.2 |

## Per-Pass Render Graph GPU Breakdown (Last Completed Sample, us)

| Camera Pose | Tier | TlasBuild | HiZCull P1+P2 | VisRaster P1+P2 | HiZBuild P1+P2 | Sirius GI | Shadow/Spec | Resolve | Post (TAA/Bloom/Vol) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | T1 | 61.1 us | 11.2 us | 587.5 us | 167.9 us | 1395.7 us | 579.6 us | 2222.1 us | 992.2 us |
| `cam2_boulevard` | T1 | 64.1 us | 12.3 us | 431.7 us | 176.2 us | 1353.7 us | 313.4 us | 1846.3 us | 1016.8 us |
| `cam3_intersection` | T1 | 63.3 us | 13.3 us | 600.7 us | 172.0 us | 1847.3 us | 728.0 us | 2876.4 us | 1015.8 us |
| `cam1_street_t0` | T0 | 0.0 us | 14.7 us | 616.9 us | 178.2 us | 2558.0 us | 458.8 us | 2375.7 us | 929.7 us |
| `cam2_boulevard_t0` | T0 | 0.0 us | 14.5 us | 432.0 us | 172.0 us | 1552.3 us | 313.4 us | 1831.9 us | 946.1 us |
| `cam3_intersection_t0` | T0 | 0.0 us | 15.4 us | 619.0 us | 176.2 us | 2408.4 us | 478.3 us | 2875.4 us | 968.7 us |

## Reproducibility

```bash
# 1. Fetch & bake Amazon Lumberyard Bistro Exterior (CC-BY 4.0) into gitignored bench/.cache/bistro/
python3 scripts/fetch_bistro.py --bake --max-tex 1024

# 2. Run the 3-camera benchmark (works locally and headless on cloud GPUs such as Google Colab L4)
python3 bench/run_bistro_bench.py --width 1920 --height 1080 --frames 120 --warmup 20 --headless --include-tier0 --no-captures --write-md
```

> **Scope Note:** Malphas runs the Bistro Exterior (`2.83M` tris, `1,591` instances, `132` materials, `264` BC7 KTX2 textures) with the full Sirius Render Core pipeline: 2-phase Hi-Z indirect culling (`<= 2` CPU draws), Visibility Buffer + linear HDR (`B10G11R11`), Motion Vectors + Half-Res G-Buffer, Sirius RCPG + ReSTIR GI (Vose emissive table + 3-pass SVGF), Half-Res Area Sun Shadows + RTAO/GTAO, Heitz GGX VNDF Specular RT/SSR, 270p Volumetric Sun Shafts, 1080p Halton(2,3) Catmull-Rom TAA, 5-Mip Kawase Physical Bloom, 256-Bin Log-Luminance Auto-Exposure, and AgX Punchy filmic tonemapping.
