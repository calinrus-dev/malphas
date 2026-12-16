# Intel Sponza 2022 (CC-BY 4.0) — Vulkan 1.3 Benchmark Results

- **GPU:** `NVIDIA GeForce RTX 3070 Ti Laptop GPU` (`headless_vk`)
- **Host:** `Linux x86_64`
- **Scene:** `intel_sponza_2022.mpak` — `401` meshes, `401` instances, `28` PBR materials, **`3,738,878` triangles**
- **Resolution:** `1920x1080` (AgX Filmic + Physical Rayleigh/Mie Sky + Sirius GI)

| Camera | Mode | Avg GPU (ms) | p99 (ms) | Avg FPS | 1% Low FPS | TLSF VRAM (MiB) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `cam1_atrium` | Tier-1 RT | **6.36** | 6.54 | **157.3** | 148.8 | 618.8 |
| `cam1_atrium` | Tier-0 SDF | **6.96** | 7.18 | **143.8** | 138.9 | 370.4 |
| `cam2_colonnade` | Tier-1 RT | **5.98** | 6.16 | **167.2** | 157.5 | 618.8 |
| `cam2_colonnade` | Tier-0 SDF | **6.69** | 6.99 | **149.5** | 142.4 | 370.4 |
| `cam3_balcony` | Tier-1 RT | **5.44** | 5.56 | **183.7** | 179.6 | 618.8 |
| `cam3_balcony` | Tier-0 SDF | **6.42** | 6.66 | **155.7** | 149.6 | 370.4 |
| `cam1_atrium_swarm` | Tier-1 RT + 10000 SWARM | **19.46** | 20.11 | **51.4** | 49.6 | 619.4 |

## Reproducing
```bash
pixi run bench-sponza2022
```
