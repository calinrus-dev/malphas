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
| `cam1_street` | Tier 1 (HW RayQuery) | **5.81** | **172.1** | 5.81 | 5.99 | 166.2 | 819+1 | 649 / 123 | 814.0 |
| `cam2_boulevard` | Tier 1 (HW RayQuery) | **4.79** | **208.7** | 4.79 | 4.86 | 204.8 | 480+0 | 164 / 947 | 814.0 |
| `cam3_intersection` | Tier 1 (HW RayQuery) | **6.62** | **151.1** | 6.61 | 6.76 | 147.8 | 1020+0 | 493 / 78 | 814.0 |
| `cam1_street_t0` | Tier 0 (SDF Clipmap) | **6.58** | **151.9** | 6.57 | 6.77 | 147.5 | 819+1 | 649 / 123 | 624.2 |
| `cam2_boulevard_t0` | Tier 0 (SDF Clipmap) | **4.93** | **202.7** | 4.94 | 5.00 | 200.0 | 480+0 | 164 / 947 | 624.2 |
| `cam3_intersection_t0` | Tier 0 (SDF Clipmap) | **7.07** | **141.6** | 7.06 | 7.22 | 138.4 | 1020+0 | 493 / 78 | 624.2 |

## Per-Pass Render Graph GPU Breakdown (Last Frame, us)

| Camera Pose | Tier | TlasBuild | HiZCull P1+P2 | VisRaster P1+P2 | HiZBuild P1+P2 | Sirius GI | Shadow/Spec | Resolve | Post (TAA/Bloom/Vol) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cam1_street` | T1 | 57.4 us | 11.2 us | 613.7 us | 160.8 us | 1419.2 us | 575.5 us | 2116.6 us | 946.2 us |
| `cam2_boulevard` | T1 | 59.9 us | 11.2 us | 413.1 us | 164.8 us | 1197.1 us | 293.8 us | 1684.5 us | 956.3 us |
| `cam3_intersection` | T1 | 57.3 us | 10.9 us | 617.8 us | 161.8 us | 1566.7 us | 711.7 us | 2595.8 us | 953.3 us |
| `cam1_street_t0` | T0 | 0.0 us | 14.3 us | 595.0 us | 163.8 us | 2370.6 us | 437.3 us | 2185.2 us | 903.2 us |
| `cam2_boulevard_t0` | T0 | 0.0 us | 13.4 us | 412.0 us | 162.8 us | 1464.3 us | 301.0 us | 1672.2 us | 901.0 us |
| `cam3_intersection_t0` | T0 | 0.0 us | 12.9 us | 587.5 us | 165.8 us | 2267.2 us | 462.8 us | 2645.0 us | 912.4 us |

## Reproducibility

```bash
# 1. Fetch & bake Amazon Lumberyard Bistro Exterior (CC-BY 4.0) into gitignored bench/.cache/bistro/
python3 scripts/fetch_bistro.py --bake --max-tex 1024

# 2. Run the 3-camera benchmark (works locally and headless on cloud GPUs such as Google Colab L4)
python3 bench/run_bistro_bench.py --headless --frames 60 --write-md
```

> **Scope Note:** Malphas runs the Bistro Exterior (`2.83M` tris, `1,591` instances, `132` materials, `264` BC7 KTX2 textures) with the full Sirius Render Core pipeline: 2-phase Hi-Z indirect culling (`<= 2` CPU draws), Visibility Buffer + linear HDR (`B10G11R11`), Motion Vectors + Half-Res G-Buffer, Sirius RCPG + ReSTIR GI (Vose emissive table + 3-pass SVGF), Half-Res Area Sun Shadows + RTAO/GTAO, Heitz GGX VNDF Specular RT/SSR, 270p Volumetric Sun Shafts, 1080p Halton(2,3) Catmull-Rom TAA, 5-Mip Kawase Physical Bloom, 256-Bin Log-Luminance Auto-Exposure, and AgX Punchy filmic tonemapping.
