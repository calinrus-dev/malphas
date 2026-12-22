# Sirius GI Calibration, Sampling Bank, and Acoustic Tables

Reference data, physical tables, and headless Vulkan calibration benchmarks produced for Malphas rendering (`packages/sirius`, `shaders/`) and spatial acoustics (`modules/audio`, `assets/acoustics/`). All binary tables are GPU-agnostic once baked and run identically on local hardware without cloud compute.

## Sampling and Energy Conservation Bank (`assets/luts/`)

Baked on NVIDIA A100-SXM4-80GB (`15 MiB` raw, `0` AI context tokens under `binary_assets` in [REPO_FOOTPRINT.md](REPO_FOOTPRINT.md)). Manifest and SHA-256 hashes live in [`assets/luts/sampling_energy_manifest.json`](../assets/luts/sampling_energy_manifest.json); freestanding binary header parsing and analytical multi-scattering functions live in [`packages/sirius/sampling_bank.mojo`](../packages/sirius/sampling_bank.mojo).

| File | Dimensions & format | Key verified metrics |
| --- | --- | --- |
| `stbn_128x128x64_scalar_r8.bin` | `128×128×64` `R8_UNORM` (`1.0 MiB`) | `low_2d=0.0003%` (white `~4.9%`), `corr_t1=-0.8541`, `8f_var=0.01152`, `16f_var=0.00175` |
| `stbn_128x128x64_vec2_rg8.bin` | `128×128×64` `RG8_UNORM` (`2.0 MiB`) | `uv_cross_corr=0.00284`, `low_2d=0.0003%`, `16f_var=0.00170` |
| `stbn_128x128x64_hemi_rgb8.bin` | `128×128×64` `RGB8_UNORM` (`3.0 MiB`) | Cosine-weighted hemisphere `mean_z=0.66671` (exact `2/3 = 0.66667`) |
| `ggx_kulla_conty_128.bin` | `128×128` + `128` `R16F` (`32.3 KiB`) | `2,097,152` VNDF spp/texel, `dfg_err=1.19e-7`, white-furnace `max_err=6.06e-4`, `E_avg=[1.0, 0.8796, 0.4126]` |
| `ggx_fresnel_dfg_128.bin` | `128×128` `RG16F` (`64 KiB`) | `2,097,152` spp/texel split-sum environment BRDF (`identity_max_err=1.19e-7`) |
| `charlie_sheen_64.bin` | `64×64` `R16F` (`8.0 KiB`) | `1,048,576` spp/texel Estevez-Kulla fabric sheen directional albedo |
| `ltc_ggx_64.bin` | `64×64×2` `RGBA16F` (`64 KiB`) | Heitz Linearly Transformed Cosines inverse matrix + magnitude fit for analytic area lights |
| `curl_worley_128x128x128_rgba8.bin` | `128³` `RGBA8_UNORM` (`8.0 MiB`) | Tileable 3D Perlin-Worley density + divergence-free Curl velocity (`div_rms=2.77e-7`) |

In [`shaders/scene_common.slang`](../shaders/scene_common.slang) and [`packages/sirius/sampling_bank.mojo`](../packages/sirius/sampling_bank.mojo), `eval_ggx_ms_compensation` now uses a Smith-slope polynomial fitted directly to the 2M-spp Kulla-Conty LUT (`RMSE=0.00397` across `N·V × roughness`, down from `0.1657` on the previous approximation) with no extra texture fetch.

## Phoenix Physical Acoustic Bank (`assets/acoustics/`)

Baked on NVIDIA A100-SXM4-80GB (`4.2 MiB` raw). Manifest lives in [`assets/acoustics/phoenix_acoustics_manifest.json`](../assets/acoustics/phoenix_acoustics_manifest.json).

- **18 rooms simulated with 3D FDTD Wave Equation:** 48 kHz stereo PCM WAV impulse responses under `assets/acoustics/ir_wavs/*_48k.wav` (RT60 ranging from `0.909 s` `tight_closet` to `3.767 s` `gothic_cathedral`, including corridors, alcoves, pillars, trusses, cathedral nave, courtyard, and forest clearing) plus early-reflection tap table `phoenix_early_reflections.bin` (`3.4 KiB`).
- **72 3D Hex8 linear-elasticity FEM modal objects (`phoenix_fem_modal_72.bin`, `13.8 KiB`):** Generalized eigenproblem $K\Phi = \omega^2 M\Phi$ solved across 12 materials (`steel`, `bronze_bell`, `aluminum`, `iron_cast`, `oak_wood`, `pine_wood`, `granite_stone`, `glass`, `ceramic`, `terracotta`, `crystal`, `bone`) × 6 canonical geometries (`bar_beam`, `thin_plate`, `hollow_cylinder`, `solid_block`, `hollow_box`, `disk_gong`), storing `16` eigenmodes (frequency, Rayleigh damping decay) and `4` spatial contact-zone gains (`center`, `edge`, `corner`, `mid_span`).
- **Mojo SIMD-16 resonator bank and runtime wiring:** [`modules/audio/modal_synth.mojo`](../modules/audio/modal_synth.mojo) parses both `phoenix_fem_modal_72.bin` (`ModalBank`) and `phoenix_early_reflections.bin` (`EarlyReflectionBank`), advances all 16 damped complex-exponential modes in a single `SIMD[DType.float32, 16]` vector, and exposes `audio_apply_fem_modal_bank` and `audio_apply_fdtd_room_reflections` to load solved FEM eigenmodes and 3D FDTD early reflections directly into `MalphasAudioWorld`. Verified end-to-end through `audio_trigger_modal_impact` and `audio_render_block` in [`tests/test_modal_synth.mojo`](../tests/test_modal_synth.mojo) (`pixi run test-modal-synth`).

## Mitsuba 3 Golden Master Suite and Sirius GI Calibration

A permanent local reference battery lives under `bench/.cache/golden_master/` (gitignored, `70 MiB`): 12 torture scenes (`960×540`, `4096–8192 spp`, linear FP16 EXRs split into `beauty`, `direct`, `indirect`, `albedo`, `normal` plus AgX previews and matched `.mpak` archives) and a 12-frame moving-camera disocclusion pan (`640×360`, `2048 spp`).

### Engine and Shader Fixes Verified Against Mitsuba 3 and Validation Layers

1. **Vulkan frame-boundary sync hazard ([`pal/vk_graph.c`](../pal/vk_graph.c)):** Imported non-swapchain render targets (`vis_image`, `depth_image`) now use `src_stage = FRAGMENT_SHADER | COMPUTE_SHADER | TRANSFER` with `src_access = NONE` on the first transition of each frame. Verified with `VK_LAYER_KHRONOS_validation` + `VK_LAYER_VALIDATE_SYNC=1` on RTX 3070 Ti: `0` `VUID-*` and `0` `SYNC-HAZARD-*` errors on both `showcase.mpak` and `01_cornell_classic.mpak`.
2. **World-cache emitter NEE placement ([`shaders/sirius_guide.slang`](../shaders/sirius_guide.slang)):** Moved `sirius_guide_emissive_nee` from hit-point `h_p` (16 shadow rays/cell) to probe center `p_v` on `bin_idx == 0` (1 shadow ray/cell, `16×` fewer cache shadow rays) with exact complement MIS and no double counting. On `01_cornell_classic`, FLIP dropped from `0.455` to `0.240` (`−47%`), PSNR rose from `16.55` to `21.82 dB` (`+5.27 dB`), and interior energy ratio rose from `0.540` to `0.799`.
3. **Indirect resolve energy & RTAO decoupling ([`shaders/visibility_resolve.slang`](../shaders/visibility_resolve.slang)):** Removed screen-space RTAO double-occlusion on raytraced ReSTIR GI, suppressed synthetic studio reflection fallback when Sirius GI is active without an HDRI, and routed rough specular / metallic lobes cleanly without double-applying `ms_comp` over hemispherical `gi_irrad`.
4. **ReSTIR reservoir weight clamp ([`shaders/sirius_restir.slang`](../shaders/sirius_restir.slang), [`shaders/sirius_reuse.slang`](../shaders/sirius_reuse.slang)):** [`bench/autotune_sirius.py`](../bench/autotune_sirius.py) swept 8 hyperparameter candidates across 6 diverse scenes (`01`, `02`, `03`, `05`, `07`, `12`, 96 frames). Raising the reservoir `weight_W` clamp from `32.0 / 16.0` to `64.0` was the best candidate (`mean FLIP 0.31987 -> 0.31738`, `|E-1| 0.2808 -> 0.2766`, `GPU 1.226 -> 1.228 ms`, `SPIR-V 229,968 -> 229,952 B`).
5. **GPU LUT bank wiring ([`pal/vk_lut_bank.h`](../pal/vk_lut_bank.h), [`pal/vk_post.c`](../pal/vk_post.c), [`shaders/lut_bank.slang`](../shaders/lut_bank.slang)):** Packs the validated `assets/luts/` tables into one ReBAR-preferred BDA buffer exposed via a 64-byte `LutBankHeaderGPU` appended to `FrameExt320GPU` (`0` C ABI or descriptor-set changes, aligned 32-bit BDA loads with no `VK_KHR_8bit_storage` requirement). [`shaders/sirius_restir.slang`](../shaders/sirius_restir.slang) and [`shaders/sirius_reuse.slang`](../shaders/sirius_reuse.slang) now draw toroidal STBN `128×128×64` samples (improving 12-scene `f128` FLIP from `0.2989` to `0.2978`, PSNR `19.63 -> 19.67 dB`, `Sirius=0.47 ms`), and [`shaders/volumetrics.slang`](../shaders/volumetrics.slang) uses STBN ray-march jitter plus `128³` divergence-free Curl-Worley volumetric density modulation.

### 12-Scene Golden Master Baseline (RTX 3070 Ti, 128 frames, `960×540`, STBN active)

Measured with [`bench/run_golden_master.py`](../bench/run_golden_master.py) (`--frames 128`; early convergence aggregates: `f4 FLIP=0.3411 / 18.29 dB`, `f16 FLIP=0.3297 / 18.75 dB`):

| Scene | Ref spp | FLIP | FLIP p95 | ROI PSNR (dB) | ROI Energy | GPU (ms) | Sirius (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `01_cornell_classic` | 4096 | 0.2410 | 0.4797 | 21.90 | 0.798 | 1.49 | 0.39 |
| `02_cornell_glossy_boxes` | 4096 | 0.2801 | 0.6858 | 20.35 | 0.851 | 1.42 | 0.37 |
| `03_slit_aperture_indirect` | 8192 | 0.4978 | 0.7105 | 15.79 | 0.591 | 1.19 | 0.45 |
| `04_rough_metallic_gallery` | 4096 | 0.3780 | 0.7501 | 14.78 | 0.659 | 1.63 | 0.42 |
| `05_small_area_contact` | 8192 | 0.2462 | 0.6252 | 20.62 | 0.627 | 1.22 | 0.72 |
| `06_color_bleed_corridor` | 4096 | 0.0692 | 0.1597 | 29.07 | 0.778 | 1.29 | 0.45 |
| `07_thin_wall_leak_test` | 4096 | 0.3701 | 0.7395 | 16.49 | 0.654 | 1.35 | 0.46 |
| `08_emissive_grid_16` | 4096 | 0.2521 | 0.5456 | 21.21 | 0.864 | 1.41 | 0.49 |
| `09_grazing_floor_reflections` | 4096 | 0.3016 | 0.4868 | 20.37 | 0.843 | 1.64 | 0.47 |
| `10_double_sided_baffles` | 4096 | 0.4183 | 0.6603 | 16.50 | 0.595 | 1.27 | 0.49 |
| `11_white_furnace_room` | 4096 | 0.2722 | 0.5031 | 19.85 | 0.746 | 1.22 | 0.46 |
| `12_high_contrast_alcove` | 8192 | 0.2470 | 0.5705 | 19.15 | 0.845 | 1.57 | 0.44 |
| **Aggregate (12 scenes)** | — | **0.2978** | — | **19.67** | **0.738** | **1.39** | **0.47** |

- **Temporal disocclusion pan (`temporal_pan_seq`, 5 keyframes `00, 03, 06, 09, 11`, `640×360`, 64f vs 2048-spp Mitsuba 3):** mean FLIP `0.4251` (`0.3970–0.4432`, stable across camera motion).
- **Known remaining gaps:** narrow-slit multi-bounce transport (`03_slit_aperture_indirect`, `ROI_E=0.592`) and double-sided baffle multi-bounce (`10_double_sided_baffles`, `ROI_E=0.594`) still lose energy after the second bounce because ReSTIR GI is single-bounce plus world-cache lookup.

## Headless NVIDIA L4 (24 GB Ada) Reference Benchmarks

Measured on Colab NVIDIA L4 (`24 GB`, driver `580.82.07`, Vulkan `1.4.312` + `VK_KHR_ray_query`) via [`bench/colab_l4_aaa_suite.sh`](../bench/colab_l4_aaa_suite.sh) and [`bench/colab_l4_bistro.sh`](../bench/colab_l4_bistro.sh):

- **Amazon Bistro Exterior (`2.83M` tris, `20,638` emissives, 266 BC7 KTX2):**
  - 1080p RT: `7.99–10.03 ms` (`99.7–125.1 FPS`, Sirius `2.70–3.25 ms`); Tier-0 SDF: `5.76–7.30 ms` (`137.0–173.5 FPS`).
  - 4K (`3840×2160`) RT: `28.33–33.50 ms` (`29.8–35.3 FPS`, `1,247 MiB` TLSF).
  - Native 2K BC7 textures (`--max-tex 2048`, `1.33 GiB` `.mpak`, `1,689 MiB` VRAM): `8.34–10.38 ms` (`96.3–119.9 FPS`).
  - NVIDIA FLIP vs 64-frame converged reference (`cam1_street`): `f4=0.0461` (`35.65 dB`), `f16=0.0334` (`40.26 dB`), `f64=0.0144` (`44.64 dB`, `energy=1.0020`).
- **Intel Sponza 2022 (`3.75M` tris, `8,098` emissives):**
  - 1080p RT: `5.55–7.04 ms` (`142.0–180.2 FPS`); Tier-0 SDF: `4.79–5.25 ms`.
  - 4K RT: `19.91–24.71 ms` (`40.5–50.2 FPS`).
  - NVIDIA FLIP (`cam1_atrium`): `f4=0.0273` (`39.76 dB`), `f16=0.0221` (`42.29 dB`), `f64=0.0074` (`50.55 dB`, `energy=1.0062`); Tier-0 SDF vs Tier-1 RT: `FLIP=0.0363`, `PSNR=31.86 dB`.
- **Synthetic 10K-Emissive Hall (1080p):**
  - Tier-1 RT: `3.93–4.10 ms` (`~250 FPS`, `p99 <= 4.19 ms`); Tier-0 SDF: `3.45–3.71 ms`.
  - 1,000-frame soak: `avg=4.049 ms` (`246.9 FPS`, `1% low=239.4 FPS`), TLSF `177.00 MiB` (`0.00 MiB` leak), `0.000%` non-finite/saturated pixels.
- **4K GPU Swarm (`3840×2160` RT):** `0` entities `15.68 ms` (`63.8 FPS`), `100k` `17.69 ms` (`56.5 FPS`), `250k` `20.06 ms` (`49.9 FPS`), `1,000,000` `32.67 ms` (`30.6 FPS`, `SwarmStep=0.66 ms` = `1.52B steps/s`, `Sirius=4.79–5.42 ms`).

## Next Integration Steps

1. Wire `ltc_ggx_64.bin` (already uploaded via `LutBankHeaderGPU::bda_ltc_ggx`) into area-light specular evaluation in `shaders/visibility_resolve.slang` once rectangular/polygonal emitters are exposed as analytic area lights.
2. Add an offline/runtime asset-mount hook in `runtime/player` and `runtime/workbench` to load `assets/acoustics/phoenix_fem_modal_72.bin` and `phoenix_early_reflections.bin` at startup and call `audio_apply_fem_modal_bank` / `audio_apply_fdtd_room_reflections` per scene.
3. Close multi-bounce energy loss on `03_slit_aperture_indirect` and `10_double_sided_baffles`, and calibrate Tier-0 SDF parity against the same 12-scene Golden Master suite.
