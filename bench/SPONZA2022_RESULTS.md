# Intel Sponza 2022 (CC-BY 4.0) — Vulkan 1.3 Benchmark Results

- **GPU:** `NVIDIA GeForce RTX 3070 Ti Laptop GPU` (`headless_vk`)
- **Host:** `Linux x86_64`
- **Scene:** `intel_sponza_2022.mpak` — `401` meshes, `401` instances, `28` PBR materials, **`3,738,878` triangles**
- **Resolution:** `1920x1080` (AgX Filmic + Physical Rayleigh/Mie Sky + Sirius GI)

| Camera | Mode | Avg GPU (ms) | p99 (ms) | Avg FPS | 1% Low FPS | TLSF VRAM (MiB) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `cam1_atrium` | Tier-1 RT | **4.57** | 6.24 | **219.0** | 160.3 | 554.7 |
| `cam1_atrium` | Tier-0 SDF | **5.73** | 5.88 | **174.5** | 169.8 | 306.3 |
| `cam2_colonnade` | Tier-1 RT | **4.09** | 4.13 | **244.2** | 241.8 | 554.7 |
| `cam2_colonnade` | Tier-0 SDF | **5.52** | 5.63 | **181.1** | 177.1 | 306.3 |
| `cam3_balcony` | Tier-1 RT | **3.31** | 3.32 | **302.4** | 300.9 | 554.7 |
| `cam3_balcony` | Tier-0 SDF | **6.59** | 6.71 | **151.7** | 148.8 | 306.3 |

## Reproducing
```bash
pixi run bench-sponza2022
```
