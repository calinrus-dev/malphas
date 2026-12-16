# Beeple Zero-Day / 10K-Emissive Stress — Vulkan 1.3 Benchmark Results

- **GPU:** `NVIDIA GeForce RTX 3070 Ti Laptop GPU` (`headless_vk`)
- **Host:** `Linux x86_64`
- **Scene:** `zeroday_emissive_10k.mpak` — `6` meshes, `141` instances, `10` PBR materials, **`196` triangles** (`10,240` emissive triangles in synthetic stress mode)
- **Resolution:** `1920x1080` (AgX Filmic + Multi-Light BDA + Sirius ReSTIR PT & Denoiser)

| Camera | Mode | Avg GPU (ms) | p99 (ms) | Avg FPS | 1% Low FPS | TLSF VRAM (MiB) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `cam1_hall_hero` | Tier-1 RT | **5.21** | 5.30 | **192.1** | 179.1 | 174.2 |
| `cam1_hall_hero` | Tier-0 SDF | **5.08** | 5.20 | **196.7** | 185.5 | 176.3 |
| `cam2_emissive_core` | Tier-1 RT | **5.13** | 5.27 | **194.8** | 186.2 | 174.2 |
| `cam2_emissive_core` | Tier-0 SDF | **4.96** | 5.01 | **201.5** | 188.5 | 176.3 |
| `cam3_gallery_wide` | Tier-1 RT | **5.17** | 5.24 | **193.4** | 189.7 | 174.2 |
| `cam3_gallery_wide` | Tier-0 SDF | **5.08** | 5.14 | **197.0** | 193.7 | 176.3 |

## Reproducing
```bash
# Instant 10,240-emissive-triangle stress benchmark (no 1.1 GB download required):
pixi run bench-zeroday

# Official NVIDIA ORCA Beeple Zero-Day Measure One (CC-BY 4.0, requires Blender for FBX->glTF):
python3 scripts/fetch_zeroday.py && python3 bench/run_zeroday_bench.py --pak bench/.cache/zeroday/zeroday_measure_one.mpak --headless --include-tier0 --write-md
```
