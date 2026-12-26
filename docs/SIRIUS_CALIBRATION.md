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
5. **GPU LUT bank wiring ([`pal/vk_lut_bank.h`](../pal/vk_lut_bank.h), [`pal/vk_post.c`](../pal/vk_post.c), [`shaders/lut_bank.slang`](../shaders/lut_bank.slang)):** Packs the validated `assets/luts/` tables into one ReBAR-preferred BDA buffer exposed via a 64-byte `LutBankHeaderGPU` appended to `FrameExt320GPU` (`0` C ABI or descriptor-set changes, aligned 32-bit BDA loads with no `VK_KHR_8bit_storage` requirement). [`shaders/sirius_restir.slang`](../shaders/sirius_restir.slang) and [`shaders/sirius_reuse.slang`](../shaders/sirius_reuse.slang) now draw toroidal STBN `128×128×64` samples, and [`shaders/volumetrics.slang`](../shaders/volumetrics.slang) uses STBN ray-march jitter plus `128³` divergence-free Curl-Worley volumetric density modulation.
6. **Off-screen bounce-2 emissive NEE, single-sided emitter flags & Tier-0 SDF parity ([`shaders/sirius_light_tiles.slang`](../shaders/sirius_light_tiles.slang), [`shaders/sirius_common.slang`](../shaders/sirius_common.slang), [`shaders/sirius_guide.slang`](../shaders/sirius_guide.slang), [`shaders/sirius_restir.slang`](../shaders/sirius_restir.slang)):** Packed `MAT_FLAG_DOUBLE_SIDED` into `SiriusLightSample32::flags` bit 1 so single-sided area emitters no longer illuminate behind their backface; added unbiased Light-Tile NEE on World Cache misses at secondary hits (opaque shadow ray) so off-screen slit/baffle surfaces no longer drop 2nd/3rd-bounce transport; fixed Tier-0 SDF clipmap self-occlusion (`t >= max(1.15 * v0, 0.14)`), step-exhaustion leak (`return false`), 4-tap tetrahedron SDF normals, and multi-cascade cache lookup.

### 12-Scene Golden Master Baseline (RTX 3070 Ti Laptop, `960×540`)

Measured with [`bench/run_golden_master.py`](../bench/run_golden_master.py), mean of three runs (two for the first value): `--frames 128` for Tier 1 (ray query) and `--frames 64 --disable-rt` for Tier 0 (SDF). Each cell holds three values:

1. The engine lit by a sun and the default sky, as the runner did before. The references contain area emitters only.
2. The same engine in the black environment of the references (`--no-sun` and a black HDRI).
3. The engine of that date in the same environment. [Later changes](#world-cache-probes-off-the-screen) have their own table.

The step from 1 to 2 is the correction of the comparison. The step from 2 to 3 is the change in the engine. Numbers elsewhere on this page that predate the black environment, such as the FLIP and PSNR gains in the list above, include the extra light.

| Scene | Tier 1 energy | Tier 1 PSNR (dB) | Tier 1 FLIP | Tier 0 energy | Tier 0 PSNR (dB) | Tier 0 FLIP |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `01_cornell_classic` † | 0.829 → 0.797 → 0.925 | 22.79 → 21.40 → 27.42 | 0.217 → 0.219 → 0.149 | 0.813 → 0.675 → 0.677 | 20.54 → 18.02 → 18.07 | 0.291 → 0.334 → 0.332 |
| `02_cornell_glossy_boxes` † | 0.878 → 0.845 → 0.938 | 20.97 → 21.72 → 24.89 | 0.258 → 0.230 → 0.176 | 0.817 → 0.749 → 0.720 | 20.15 → 18.45 → 17.15 | 0.337 → 0.350 → 0.363 |
| `03_slit_aperture_indirect` † | 0.840 → 0.802 → 0.852 | 21.13 → 20.00 → 20.57 | 0.303 → 0.336 → 0.316 | 1.636 → 0.809 → 0.810 | 17.67 → 18.69 → 18.69 | 0.382 → 0.345 → 0.346 |
| `04_rough_metallic_gallery` | 0.743 → 0.718 → 0.987 | 16.48 → 16.56 → 24.76 | 0.330 → 0.316 → 0.162 | 0.878 → 0.677 → 0.646 | 19.82 → 15.98 → 14.66 | 0.282 → 0.377 → 0.379 |
| `05_small_area_contact` † | 0.649 → 0.590 → 0.809 | 21.05 → 19.66 → 27.38 | 0.231 → 0.272 → 0.180 | 1.590 → 0.641 → 0.631 | 21.11 → 21.07 → 20.94 | 0.314 → 0.291 → 0.294 |
| `06_color_bleed_corridor` | 0.630 → 0.007 → 0.008 | 28.03 → 26.53 → 26.55 | 0.074 → 0.084 → 0.084 | 9.516 → 0.012 → 0.011 | 17.25 → 26.44 → 26.44 | 0.350 → 0.083 → 0.083 |
| `07_thin_wall_leak_test` † | 0.799 → 0.793 → 0.908 | 20.89 → 20.51 → 27.75 | 0.254 → 0.260 → 0.176 | 0.976 → 0.935 → 0.949 | 13.09 → 12.99 → 13.01 | 0.577 → 0.566 → 0.565 |
| `08_emissive_grid_16` | 0.885 → 0.875 → 0.939 | 22.09 → 21.71 → 24.68 | 0.228 → 0.239 → 0.189 | 1.005 → 0.689 → 0.697 | 22.40 → 17.29 → 17.43 | 0.258 → 0.373 → 0.366 |
| `09_grazing_floor_reflections` | 0.873 → 0.870 → 1.045 | 21.75 → 21.70 → 26.41 | 0.275 → 0.276 → 0.203 | 0.847 → 0.836 → 0.923 | 21.35 → 20.56 → 21.82 | 0.291 → 0.301 → 0.276 |
| `10_double_sided_baffles` | 0.695 → 0.681 → 0.807 | 18.98 → 18.28 → 22.08 | 0.338 → 0.355 → 0.268 | 0.906 → 0.608 → 0.612 | 19.86 → 15.18 → 15.26 | 0.302 → 0.434 → 0.432 |
| `11_white_furnace_room` | 0.776 → 0.762 → 0.849 | 20.95 → 20.21 → 25.29 | 0.247 → 0.263 → 0.192 | 0.631 → 0.571 → 0.574 | 16.16 → 14.50 → 14.56 | 0.376 → 0.423 → 0.420 |
| `12_high_contrast_alcove` † | 0.919 → 0.916 → 0.994 | 22.53 → 22.37 → 26.00 | 0.179 → 0.185 → 0.145 | 1.131 → 1.011 → 1.013 | 21.74 → 23.54 → 23.51 | 0.261 → 0.202 → 0.202 |
| **Mean, 12 scenes** | 0.793 → 0.721 → 0.838 | 21.47 → 20.89 → 25.32 | 0.244 → 0.253 → 0.187 | 1.729 → 0.684 → 0.689 | 19.26 → 18.56 → 18.46 | 0.335 → 0.340 → 0.338 |
| Mean, tuning scenes † | 0.819 → 0.791 → 0.904 | 21.56 → 20.94 → 25.67 | 0.240 → 0.250 → 0.190 | 1.161 → 0.803 → 0.800 | 19.05 → 18.79 → 18.56 | 0.360 → 0.348 → 0.350 |
| Mean, held-out scenes | 0.767 → 0.652 → 0.772 | 21.38 → 20.83 → 24.96 | 0.249 → 0.255 → 0.183 | 2.297 → 0.565 → 0.577 | 19.47 → 18.33 → 18.36 | 0.310 → 0.332 → 0.326 |

† Scene used by [`bench/autotune_sirius.py`](../bench/autotune_sirius.py). Runs differ by at most `±0.006` in energy (`±0.011` in the first Tier 0 value), `±0.08 dB` and `±0.0034` in FLIP.

- **Tier 1** improved because emissive shadow rays now end at the light sample. They ended up to 3 cm behind the emitter, which then shadowed its own sample.
- **Tier 0** loses most of its apparent energy in step 2: the old values contained sky that leaked through the SDF (`06_color_bleed_corridor`, `9.516`). Step 3 has two parts. Direct light keeps its full weight, because SDF hits return no emission to complement it (`09_grazing_floor_reflections` gains `1.26 dB`). A specular ray that leaves the screen reads the bound HDRI, black here, where it used to add a fixed studio gradient. That gradient had hidden missing light, so `02_cornell_glossy_boxes` and `04_rough_metallic_gallery` lose `1.3 dB`.
- **Position.** Both tiers now give the same result anywhere in the world. Scene 11 in Tier 0 has a linear energy of `0.457`, `0.459` and `0.454` at `X = 0`, `40 m` and `10 km`; it was `0.459` and `0.358` at the first two. A shift of less than one `0.125 m` voxel still changes Tier 0, because the shader reads the nearest voxel.
- **Tier 0 by distance.** Voxels measure `0.125`, `0.25` and `0.5 m` up to `7.6`, `15` and `30 m` from the camera. Beyond that, and in the last two voxels before a light, rays test the instances of the scene pack that a box or a sphere describes in full (and meshes too large for a distance volume as exterior shells, `MESH_HULL`), through their own BVH ([`shaders/sdf_surface.slang`](../shaders/sdf_surface.slang)). On an RTX PRO 6000 Blackwell, open ground with boxes under a uniform sky reads `1.01` of Tier 1 at 31 to 45 m and `1.00` at 46 to 70 m, where it read `1.09` and `1.19`. The end of a closed hall, 45 m away, reads `0.000` instead of `0.369`.
- **Known limits.** The energy column includes bloom, which the references do not have: without it, Tier 1 reads up to `0.15` lower (`03_slit_aperture_indirect`). In `06_color_bleed_corridor` the vertex normals and the winding of the emitter disagree, and light follows the winding. Tier 0 uses one constant albedo at bounce hits.
- **Temporal disocclusion pan (`temporal_pan_seq`, 5 keyframes `00, 03, 06, 09, 11`, `640×360`, 64f vs 2048-spp Mitsuba 3):** mean FLIP `0.4251` (`0.3970–0.4432`, stable across camera motion).

### World Cache Probes Off the Screen

The World Cache held light only for visible surfaces and for the faces of the box around each instance. In Tier 1, 44 to 71 % of the bounce rays found a cell where they landed, and the others lost every further bounce. Every other screen probe now follows a path from its visible point, half of them for one more bounce each time, and fills the cell where the path ends. A path that leaves the scene fills the cell of its last surface.

`--frames 128` in both tiers, black environment, before → after, same GPU:

| Scene | Tier 1 PSNR (dB) | Tier 1 energy | Tier 0 PSNR (dB) | Tier 0 energy |
| --- | ---: | ---: | ---: | ---: |
| `01_cornell_classic` | 27.58 → 29.22 | 0.924 → 1.026 | 18.98 → 20.56 | 0.703 → 0.763 |
| `02_cornell_glossy_boxes` | 24.83 → 27.38 | 0.938 → 1.031 | 17.12 → 18.08 | 0.707 → 0.764 |
| `03_slit_aperture_indirect` | 20.50 → 23.75 | 0.843 → 1.228 | 19.61 → 22.47 | 0.824 → 0.981 |
| `04_rough_metallic_gallery` | 25.02 → 23.35 | 0.986 → 1.139 | 17.34 → 17.77 | 0.788 → 0.852 |
| `05_small_area_contact` | 28.40 → 34.04 | 0.819 → 1.004 | 22.26 → 22.87 | 0.688 → 0.708 |
| `06_color_bleed_corridor` | 26.63 → 31.18 | 0.012 → 0.557 | 26.43 → 30.16 | 0.002 → 1.235 |
| `07_thin_wall_leak_test` | 27.77 → 29.50 | 0.908 → 1.091 | 20.52 → 24.34 | 0.773 → 0.861 |
| `08_emissive_grid_16` | 24.75 → 25.61 | 0.942 → 1.011 | 20.23 → 21.39 | 0.796 → 0.853 |
| `09_grazing_floor_reflections` | 26.99 → 25.76 | 1.046 → 1.081 | 25.37 → 25.90 | 1.030 → 1.059 |
| `10_double_sided_baffles` | 21.79 → 27.55 | 0.804 → 0.999 | 15.62 → 16.88 | 0.581 → 0.631 |
| `11_white_furnace_room` | 25.34 → 36.83 | 0.851 → 1.022 | 15.00 → 16.41 | 0.578 → 0.629 |
| `12_high_contrast_alcove` | 26.63 → 26.76 | 0.993 → 1.048 | 22.66 → 22.59 | 1.096 → 1.136 |
| **Mean, 12 scenes** | 25.52 → 28.41 | 0.839 → 1.020 | 20.10 → 21.62 | 0.714 → 0.873 |

- **The gallery (`04`) and the grazing floor (`09`) lose PSNR in Tier 1.** The references use a GGX metal without multiple scattering, which darkens as it gets rougher. The engine keeps that energy, and missing cache light used to hide the difference. In `09` the loss is bloom: without it the error falls.
- **The references stop at 8 path segments.** The engine does not. A path without a limit carries 1 % more light in scenes `01` and `05`, 3 % in `03`, `06`, `07` and `10`, and 8 % in `11`.

### Whole Direction Bins

A probe sends one ray into each of 16 bins of directions, and its light is their plain mean. The rays covered the middle 49 % of each bin, so light near a border was missed and light in the middle counted twice. They now cover the whole bin. Linear energy and relative rms error against the references after 700 frames, mean of 12 scenes:

| Tier | Energy, before | Energy, after | Error, before | Error, after |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1.031 | 0.994 | 0.323 | 0.319 |
| 0 | 1.005 | 0.961 | 0.370 | 0.362 |

At 128 frames the mean PSNR goes from 28.68 to 28.64 dB in Tier 1 and from 25.97 to 26.29 dB in Tier 0. `07_thin_wall_leak_test` gains 2.4 and 2.3 dB. In Tier 1, `11_white_furnace_room` loses 2.9 dB: many bounces build up its light, and after 128 frames they are not all there. Its energy is `0.92` then, `1.00` after 512 frames, and it was `1.08` before.

### How Fast the World Cache Settles

Three things held it back:

- In a scene of imported meshes, 1,536 of the 3,840 probes of a frame sat on the sides of the boxes of the meshes, most of them in the air. They now follow paths from the screen. Built-in shapes and the selected object keep theirs.
- An update counts as four samples, and its step was that of one. The first estimate of a cell, from 16 rays, weighed as much as the next 16 together. The step is now that of a running mean, and it weighs as much as the next 5.
- A probe took any pixel. It now takes, of four, the one whose cell has the fewest samples.

Same GPU, before -> after. Intel Sponza is in plain grey under a sky of radiance 1, against a path tracer:

| Frames | Sponza, Tier 1 energy | Relative rms error | Sponza, Tier 0 energy | Relative rms error |
| ---: | ---: | ---: | ---: | ---: |
| 16 | 0.62 -> 0.68 | 0.53 -> 0.47 | 0.50 -> 0.53 | 0.67 -> 0.64 |
| 32 | 0.71 -> 0.76 | 0.44 -> 0.39 | 0.57 -> 0.60 | 0.60 -> 0.56 |
| 64 | 0.81 -> 0.87 | 0.36 -> 0.31 | 0.65 -> 0.69 | 0.53 -> 0.49 |
| 128 | 0.88 -> 0.93 | 0.31 -> 0.29 | 0.70 -> 0.75 | 0.49 -> 0.45 |
| 512 | 0.96 -> 0.99 | 0.28 -> 0.27 | 0.78 -> 0.80 | 0.43 -> 0.41 |

| Golden Master, mean PSNR | Tier 1 | Tier 0 |
| --- | ---: | ---: |
| 16 frames | 25.75 -> 26.11 dB | 21.98 -> 22.38 dB |
| 32 frames | 26.53 -> 27.00 dB | 23.43 -> 23.95 dB |
| 128 frames | 28.65 -> 28.69 dB | 26.30 -> 26.32 dB |

- At 128 frames, `07_thin_wall_leak_test` loses 0.6 dB in Tier 1 and 0.4 dB in Tier 0, and `03_slit_aperture_indirect` 0.2 and 0.5 dB. Both were already brighter than their references. At 512 frames the mean of the 12 scenes is 0.1 dB lower in both tiers, because `03` reaches its excess of light sooner. After 3,000 frames, `03`, `09`, `10` and `11` are within 0.4 dB of the earlier version.
- The pass takes 1.60 ms in Sponza at 1280x720 in Tier 1, where it took 1.57, and 3.47 instead of 3.27 ms in Tier 0. In Bistro it goes from 2.54 to 2.57 and from 4.10 to 4.46 ms.
- A cell took a longer step when an update differed much from it, to follow a light that is switched. In Sponza that added about 3 % of energy. [Slits and Baffles](#slits-and-baffles) ends that.

### Constants of the Reuse and the Denoiser

[`bench/autotune_sirius.py`](../bench/autotune_sirius.py) moves one number at a time: the three weight limits, both history lengths, the Jacobian limit, the search radius and two of the denoiser. The weight limit of item 4 above was chosen with a sun and a sky that the references do not have, so the sweep was repeated in the black environment, 128 frames and six scenes per run. Two runs of the same shaders differ by up to 0.03 dB.

| | Tier 1 | Tier 0 |
| --- | ---: | ---: |
| As it is | 29.37 dB | 25.57 dB |
| Any weight limit from 16 to 1024 | -0.05 to +0.06 dB | -0.04 to +0.03 dB |
| History of 8 to 32 frames, neighbors of 6 to 20 | -0.06 to +0.02 dB | -0.07 to +0.09 dB |
| Radius of 12 and 16 pixels instead of 8 | +0.07 and -0.01 dB | -0.54 and -0.98 dB |
| Edge stop of the denoiser at 2 instead of 4 | +0.14 dB | +0.03 dB |

The constants stay. A tighter edge stop leaves more grain, which a still image does not punish.

### Distance Volumes in Tier 0

Tier 0 stood in for every imported mesh with its box, so the inside of a building was solid. A mesh now has a volume of distances to its surface. Measured without ray queries on the same GPU:

| Scene | Before | After |
| --- | ---: | ---: |
| Golden Master, mean PSNR of 12 scenes | 21.61 dB | 24.29 dB |
| Intel Sponza in plain grey under a sky of radiance 1, energy against a path tracer | 0.004 | 0.70 |
| The same, relative rms error | 1.40 | 0.53 |
| Intel Sponza, frame at 1280x720 | 4.1 ms | 6.3 ms |

- The volumes of Sponza take 15 MB and those of Bistro (exterior) 42 MB. They are built on the job pool while the pack loads.
- A reflection that leaves the screen now ends at the wall that the clipmap shows, lit by the World Cache. That gives `04_rough_metallic_gallery` 1.9 dB and `02_cornell_glossy_boxes` 1.2 dB.
- World Cache rays took the normal of a box from where they hit it, and on a flat wall that gave a direction along the wall. They now take the face that they cross. `11_white_furnace_room` gains 10.8 dB, `07_thin_wall_leak_test` 8.0 dB and `10_double_sided_baffles` 5.4 dB.
- `09_grazing_floor_reflections` loses 3.0 dB and `12_high_contrast_alcove` 2.7 dB. Every bounce in Tier 0 had an albedo of `0.72`, and the walls of those scenes are darker. The [next section](#materials-in-tier-0-bounces) ends that.
- An instance can stretch its mesh, and then the point that was closest is another one. The volumes of stretched instances, and of meshes that only entities use, also hold how far the surface is along each axis. That gives a plane its distance at any scale. In the showcase, whose walls are meshes of one metre stretched up to 9 m, the sun now comes in through the window. Its frame at 1280x720 goes from 2.9 to 3.3 ms.
- Openings below about two cells close. Beyond the clipmap, `30 m` from the camera, meshes with a volume block nothing.

### Materials in Tier 0 Bounces

A voxel of the SDF clipmap now names its closest instance. Without ray queries, a bounce or a reflection takes the color of what it meets, where it took a grey of `0.72`. Measured on the same GPU, with cache keys that ignore noise in both columns:

| Scene | Before | After |
| --- | ---: | ---: |
| Golden Master, mean PSNR of 12 scenes | 24.35 dB | 25.99 dB |
| Golden Master, mean energy | 0.943 | 0.963 |
| Intel Sponza in plain grey, relative rms error against a path tracer | 0.515 | 0.473 |
| Intel Sponza, frame at 1280×720 | 6.3 ms | 6.2 ms |

- The box or sphere that the voxel names gives the exact point and normal. The field rounds the corners of a room, so bounces there found no cell of the World Cache.
- Rays start one and a half voxels above their surface, where they skipped the first `0.2 m`. A ray that starts beside a wall and leaves it is no longer stopped by it. Walls are no longer dark near their edges.
- `12` gains 5.1 dB, `11` 4.3, `10` 4.1 and `09` 3.6. `07_thin_wall_leak_test` loses 4.1: more light gets to its brighter room, and some of it past the foot of the thin wall.

### Slits and Baffles

Light that arrives through a slit or past a baffle is rare and bright, and three steps answered to that noise. They now do not:

- **World Cache.** A cell took a longer step for an update that differed much from it, which favored rare bright rays. The step no longer looks at the light: it is a running mean of the last ten updates.
- **Denoiser.** Every dark sample counted as a change of the light and shortened the history, which lost energy. A change now has to exceed three standard deviations. The filter also took the variance of one sample for that of a mean of 12 frames, and blurred the edges of shadows.
- **Spatial reuse.** A sample gave MIS weight to neighbors whose shift back was rejected. A shift must now exist both ways. Tier 0 has no ray to check a reused sample, so it no longer takes samples from neighbors.

In Tier 0, rays of ReSTIR also stopped at voxels. A box in the scene pack now decides itself where a ray meets it. Voxels of `0.125 m` had widened the `0.22 m` slit of `03`, darkened walls near a ceiling light and let light past the thin wall of `07`. Direct light in Tier 0 has `0.97` of the energy of the reference in `10`, where it had `0.80`, and Tier 1 has `0.97`. Cache rays keep emitters up to a radiance of 1,024 instead of 64, which dimmed `05`.

RTX PRO 6000 Blackwell, `--frames 128`, mean of three runs, before -> after:

| Scene | Tier 1 PSNR (dB) | Tier 1 energy | Tier 1 FLIP | Tier 0 PSNR (dB) | Tier 0 energy | Tier 0 FLIP |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `01_cornell_classic` | 29.18 -> 29.26 | 1.006 -> 1.025 | 0.093 -> 0.082 | 24.94 -> 27.71 | 0.897 -> 0.976 | 0.178 -> 0.118 |
| `02_cornell_glossy_boxes` | 27.41 -> 27.39 | 1.014 -> 1.032 | 0.127 -> 0.127 | 23.19 -> 25.30 | 0.892 -> 0.988 | 0.220 -> 0.160 |
| `03_slit_aperture_indirect` | 24.56 -> 24.38 | 1.143 -> 1.165 | 0.117 -> 0.115 | 23.22 -> 23.97 | 1.238 -> 1.185 | 0.180 -> 0.154 |
| `04_rough_metallic_gallery` | 23.84 -> 23.29 | 1.118 -> 1.139 | 0.160 -> 0.169 | 22.24 -> 21.70 | 1.024 -> 1.054 | 0.162 -> 0.174 |
| `05_small_area_contact` | 34.09 -> 34.14 | 0.981 -> 1.001 | 0.078 -> 0.074 | 23.76 -> 28.86 | 0.718 -> 0.926 | 0.242 -> 0.123 |
| `06_color_bleed_corridor` | 31.35 -> 31.27 | 0.586 -> 0.563 | 0.043 -> 0.045 | 29.77 -> 30.85 | 0.382 -> 0.482 | 0.057 -> 0.050 |
| `07_thin_wall_leak_test` | 33.42 -> 33.31 | 1.051 -> 1.057 | 0.116 -> 0.102 | 31.36 -> 33.77 | 1.033 -> 1.049 | 0.124 -> 0.102 |
| `08_emissive_grid_16` | 25.55 -> 25.67 | 0.992 -> 1.003 | 0.148 -> 0.138 | 24.45 -> 25.43 | 0.939 -> 0.982 | 0.189 -> 0.154 |
| `09_grazing_floor_reflections` | 26.75 -> 26.06 | 1.031 -> 1.046 | 0.188 -> 0.193 | 25.54 -> 25.49 | 0.973 -> 1.043 | 0.216 -> 0.201 |
| `10_double_sided_baffles` | 27.22 -> 27.57 | 0.966 -> 1.005 | 0.115 -> 0.080 | 25.54 -> 27.57 | 0.950 -> 0.989 | 0.138 -> 0.089 |
| `11_white_furnace_room` | 34.14 -> 37.62 | 0.957 -> 0.999 | 0.095 -> 0.055 | 30.32 -> 34.03 | 0.955 -> 0.961 | 0.112 -> 0.093 |
| `12_high_contrast_alcove` | 26.94 -> 26.88 | 1.039 -> 1.048 | 0.111 -> 0.115 | 25.54 -> 27.27 | 0.992 -> 1.042 | 0.150 -> 0.107 |
| **Mean, 12 scenes** | 28.71 -> 28.90 | 0.991 -> 1.007 | 0.116 -> 0.108 | 25.82 -> 27.66 | 0.916 -> 0.973 | 0.164 -> 0.127 |

The references have no bloom. Without it, on the same GPU, mean of two runs:

| Scene, PSNR without bloom | Tier 1 | Tier 0 |
| --- | ---: | ---: |
| `03_slit_aperture_indirect` | 32.10 -> 32.21 dB | 26.70 -> 29.15 dB |
| `07_thin_wall_leak_test` | 35.86 -> 39.71 dB | 32.33 -> 39.46 dB |
| `10_double_sided_baffles` | 31.63 -> 33.31 dB | 28.06 -> 33.67 dB |
| `11_white_furnace_room` | 34.59 -> 40.24 dB | 30.69 -> 34.35 dB |
| Mean, 12 scenes | 30.88 -> 31.83 dB | 26.66 -> 29.99 dB |

Bistro at 1920x1080, median frame of four interleaved runs per camera:

| Camera | Tier 1 | Tier 0 |
| --- | ---: | ---: |
| `cam1_street` | 3.236 -> 3.237 ms | 3.837 -> 3.834 ms |
| `cam2_boulevard` | 2.634 -> 2.633 ms | 2.939 -> 2.926 ms |
| `cam3_intersection` | 3.460 -> 3.461 ms | 3.819 -> 3.811 ms |

- `03` in Tier 1 gains nothing with bloom, which adds to an image that is already bright enough.
- `06_color_bleed_corridor` in Tier 1 goes from `0.72` to `0.65` of the linear energy after 400 to 680 frames. The longer steps had hidden part of a loss in the World Cache that remains.
- `04` and `09` lose PSNR for the reason given [above](#world-cache-probes-off-the-screen): their references darken rough metal.
- In Tier 0, `03` starts darker: after 32 frames it has `0.65` of the energy without bloom, where it had `0.79`. It still ends too bright, `1.14` after 2,500 frames, because its turned box is a distance volume that rounds the normals at its edges.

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
2. Startup mounting of `assets/acoustics/phoenix_fem_modal_72.bin` and `phoenix_early_reflections.bin` is now live in `runtime/player/entry_player.mojo` and `runtime/workbench/app.mojo` via `audio_mount_default_acoustics` (`modules/audio/modal_synth.mojo`).
3. Evaluate finer cells for thin occluders in the distance volumes, or `VK_KHR_opacity_micromap` (`06_color_bleed_corridor` Tier-0 SDF).
