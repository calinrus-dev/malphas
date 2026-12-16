# Beeple Zero-Day / 10K-Emissive Stress — Vulkan 1.3 Benchmark Results

- **GPU:** `NVIDIA GeForce RTX 3070 Ti Laptop GPU` (`headless_vk`)
- **Host:** `Linux x86_64`
- **Scene:** `zeroday_emissive_10k.mpak` — `6` meshes, `141` instances, `10` PBR materials, **`196` triangles** (`10,240` emissive triangles in synthetic stress mode)
- **Resolution:** `1920x1080` (AgX Filmic + Multi-Light BDA + Sirius ReSTIR PT & Denoiser)

| Camera | Mode | Avg GPU (ms) | p99 (ms) | Avg FPS | 1% Low FPS | TLSF VRAM (MiB) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `cam1_hall_hero` | Tier-1 RT | **3.15** | 3.65 | **317.2** | 273.6 | 110.2 |
| `cam1_hall_hero` | Tier-0 SDF | **3.56** | 3.60 | **280.7** | 277.5 | 112.3 |
| `cam2_emissive_core` | Tier-1 RT | **2.46** | 2.49 | **406.9** | 401.1 | 110.2 |
| `cam2_emissive_core` | Tier-0 SDF | **2.86** | 2.88 | **350.2** | 346.6 | 112.3 |
| `cam3_gallery_wide` | Tier-1 RT | **2.34** | 2.35 | **427.9** | 425.1 | 110.2 |
| `cam3_gallery_wide` | Tier-0 SDF | **2.93** | 2.97 | **341.4** | 335.5 | 112.3 |

## Reproducing
```bash
# Instant 10,240-emissive-triangle stress benchmark (no 1.1 GB download required):
pixi run bench-zeroday

# Official NVIDIA ORCA Beeple Zero-Day Measure One (CC-BY 4.0, requires Blender for FBX->glTF):
python3 scripts/fetch_zeroday.py && python3 bench/run_zeroday_bench.py --pak bench/.cache/zeroday/zeroday_measure_one.mpak --headless --include-tier0 --write-md
```
