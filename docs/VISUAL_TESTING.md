# Visual regression testing (Lavapipe)

Malphas validates headless Vulkan rendering deterministically on CPU-only Linux hosts using Mesa Lavapipe and the zero-dependency perceptual diff tool [`scripts/visual_diff.py`](../scripts/visual_diff.py).

## Local setup

Install Mesa's Vulkan software driver on Debian/Ubuntu to reproduce the CI environment locally:

```bash
sudo apt-get update
sudo apt-get install -y mesa-vulkan-drivers vulkan-tools
LVP_ICD="$(ls /usr/share/vulkan/icd.d/lvp_icd*.json /etc/vulkan/icd.d/lvp_icd*.json 2>/dev/null | head -n 1)"
VK_ICD_FILENAMES="$LVP_ICD" vulkaninfo --summary
```

Build the POSIX PAL host, SPIR-V shaders, Player core, and showcase archive:

```bash
pixi run --frozen build-pal
pixi run --frozen build-shaders
pixi run --frozen build-player
pixi run --frozen bake-showcase
```

## Capturing headless frames

Run `pal_posix` in headless mode against either your hardware GPU or Lavapipe (`VK_ICD_FILENAMES` + `MALPHAS_DISABLE_RT=1`):

```bash
mkdir -p build/visual-local
LVP_ICD="$(ls /usr/share/vulkan/icd.d/lvp_icd*.json /etc/vulkan/icd.d/lvp_icd*.json 2>/dev/null | head -n 1)"
VK_ICD_FILENAMES="$LVP_ICD" MALPHAS_DISABLE_RT=1 \
  ./build/verify/pal_posix \
  --core build/host-player/libmalphas_core.so \
  --shaders build/shaders \
  --pak build/assets/showcase.mpak \
  --headless-render --width 640 --height 360 --max-frames 3 \
  --swarm 0 --hide-ui \
  --screenshot build/visual-local/run_a.ppm
```

Repeat with `--screenshot build/visual-local/run_b.ppm` to verify run-to-run stability.

## Comparing frames with `scripts/visual_diff.py`

`scripts/visual_diff.py` uses only the Python 3.11+ standard library and supports five CLI modes:

- **Single-frame sanity gate (`--check-frame`)**: validates P6 PPM structure, exact dimensions, spatial RMS channel standard deviation (`--min-stddev`), and distinct RGB color count (`--min-distinct`) to catch black, blank, or solid-fill renders.
- **Perceptual regression gate (`--compare`)**: computes MAE, RMSE, PSNR (dB), and channel-wise 8x8 block SSIM between an actual and reference P6 PPM frame, with optional amplified diff heatmap output (`--diff-out`).
- **Golden reference gate (`--golden`)**: reduces a P6 PPM frame to a quarter per axis and compares it with a committed PNG by MAE, SSIM and the MAE of the worst 10x10 tile.
- **Golden update (`--update-golden`)**: writes that PNG from a P6 PPM frame.
- **PNG export (`--to-png`)**: converts a P6 PPM frame into a lossless 8-bit RGB PNG for inspection.

```bash
python3 scripts/visual_diff.py \
  --check-frame build/visual-local/run_a.ppm --min-red-minus-blue 8.0 \
  --width 640 --height 360 --min-stddev 5.0 --json

python3 scripts/visual_diff.py \
  --compare build/visual-local/run_a.ppm build/visual-local/run_b.ppm \
  --min-psnr 35.0 --min-ssim 0.98 --max-mae 5.0 \
  --diff-out build/visual-local/diff.ppm --json

python3 scripts/visual_diff.py \
  --to-png build/visual-local/diff.ppm build/visual-local/diff.png
```

## Golden references

Two runs of one build cannot show that the image changed since the last commit. `tests/golden/showcase_front.png` and `tests/golden/showcase_side.png` (160x90, 43 KB together) hold the expected Lavapipe image of the showcase from two cameras. CI renders both and fails when either differs.

The golden frames use 16 frames and a fixed exposure. Automatic exposure adapts with wall-clock time, so its result depends on how fast the runner is. Reproduce the check with:

```bash
mkdir -p build/visual-local
export VK_ICD_FILENAMES="$(ls /usr/share/vulkan/icd.d/lvp_icd*.json /etc/vulkan/icd.d/lvp_icd*.json 2>/dev/null | head -n 1)"
export MALPHAS_DISABLE_RT=1
render() {
  ./build/verify/pal_posix \
    --core build/host-player/libmalphas_core.so \
    --shaders build/shaders \
    --pak build/assets/showcase.mpak \
    --headless-render --width 640 --height 360 --max-frames 16 \
    --fixed-ev100 0 --swarm 0 --hide-ui "$@"
}
render --screenshot build/visual-local/golden_front.ppm
render --cam-lookat "3.5,2.2,4.5,0.0,0.8,0.0" --screenshot build/visual-local/golden_side.ppm
for view in front side; do
  python3 scripts/visual_diff.py \
    --golden "build/visual-local/golden_${view}.ppm" "tests/golden/showcase_${view}.png" \
    --diff-out "build/visual-local/golden_${view}_diff.ppm"
done
```

After an intended change to the image, look at the new frames, then replace the references and commit them with the change that caused it:

```bash
for view in front side; do
  python3 scripts/visual_diff.py \
    --update-golden "build/visual-local/golden_${view}.ppm" "tests/golden/showcase_${view}.png"
done
```

Always render the references on Lavapipe: the startup line must name `llvmpipe`, not a hardware GPU. The `golden_front.ppm` and `golden_side.ppm` files in the CI artifact also work as input.

The limits leave room for driver updates. Mesa 25.2.8 and 26.3.3, 128-bit and 256-bit vectors, and 1 to 32 cores stay within MAE 0.75, tile MAE 4.8 and SSIM 0.985. Mesa 25.0.7 and older cannot create the pipelines. Removing sun shadows, sun specular, rough specular or metalness, desaturating albedo, scaling GI by 0.7 or exposure by 0.8 or 1.2 fails in both views, from MAE 1.27 up. Removing only ambient occlusion or only bloom stays within the noise of these views and passes. The gate does not cover automatic exposure. It renders without ray query; the [golden master gate](#golden-master-gate-on-the-rtx-3070-ti) covers that tier.

## Golden master gate on the RTX 3070 Ti

[`bench/run_golden_master.py`](../bench/run_golden_master.py) renders 12 scenes and compares them with Mitsuba 3 references. With `--check` it exits with 1 when a scene or the mean of a tier is worse than [`bench/golden_master_rtx3070ti.json`](../bench/golden_master_rtx3070ti.json). The file holds both tiers: T1 (ray query) and T0 (`MALPHAS_DISABLE_RT=1`). Run it after a change to the renderer, the shaders or the RHI:

```bash
pixi run --frozen build-pal && pixi run --frozen build-shaders && pixi run --frozen build-player
python3 bench/run_golden_master.py --both-tiers --check bench/golden_master_rtx3070ti.json
```

The script renders whatever is in `build/`, so without the first line it can check an old build.

It needs an RTX 3070 Ti Laptop GPU, Python with `numpy` and `Pillow`, and the references (70 MiB, not in Git) in `bench/.cache/golden_master/`. The 24 renders take about 20 s. CI has neither the GPU nor the references: there [test_golden_gate.py](../tests/test_golden_gate.py) tests the gate with recorded metrics and a stand-in for `pal_posix`, and nothing renders the 12 scenes.

| Metric | Tolerance per scene | Tolerance of the mean of all scenes | Fails on |
| --- | --- | --- | --- |
| `roi_psnr_db` | 0.25 dB | 0.1 dB | a drop |
| `roi_energy_ratio` | 0.02 | 0.01 | a change in either direction |
| `flip_mean` | 0.005 | 0.002 | a rise |

The tolerance of the mean applies only when all 12 scenes run. With a subset in `--scenes` each scene is checked on its own. A metric that is not finite always fails. FLIP needs `flip_evaluator`: if this run or the baseline has no value for a scene, the gate prints a `WARN` line with the count and does not compare FLIP there.

Repeated runs of one build with driver 620.85.02 give the same three decimals. The gate also fails on a blank frame, a scene that is missing, another GPU, a frame rendered on the wrong tier, or a T1 frame with `blas=0`, which has ray query on but no geometry to trace. It reads the tier from `rt=` in the `GPU_TELEMETRY` line, because `TIER=` in the startup line is what the device supports and stays 1 with `MALPHAS_DISABLE_RT=1`.

`--sync-validation` turns on `VK_LAYER_KHRONOS_validation` with synchronization validation and fails on any `VUID-` or `SYNC-HAZARD` message, counted once each. If the layer is not installed it says so and goes on. `--require-validation` fails instead. The layer comes from the package `vulkan-validationlayers` on Debian and Ubuntu, and `vulkan-validation-layers` on Arch.

```bash
python3 bench/run_golden_master.py --both-tiers --require-validation --check bench/golden_master_rtx3070ti.json
```

`--inject-fault` breaks the render on purpose, to see that the gate still fails:

```bash
for fault in exposure wrong-scene tier-swap; do
  python3 bench/run_golden_master.py --both-tiers --check bench/golden_master_rtx3070ti.json --inject-fault "$fault" \
    && echo "error: $fault passed"
done
```

`exposure` renders at 0.7 times the exposure, `wrong-scene` loads the next scene behind the same camera, and `tier-swap` runs T0 where T1 is expected and the reverse. Each one fails in all 12 scenes on both tiers.

After an intended change to the image, replace the baseline and commit it with the change. Install `flip_evaluator` first, or the new file has no FLIP values:

```bash
python3 bench/run_golden_master.py --frames 64 --write-baseline bench/golden_master_rtx3070ti.json
```

## Ray query on Lavapipe

Mesa 25.2.8 on Ubuntu 24.04 has `VK_KHR_acceleration_structure`, `VK_KHR_deferred_host_operations` and `VK_KHR_ray_query`, so Lavapipe can render T1. The workflow fails if one of them or the validation layer is missing. `test_live_lavapipe_renders_with_ray_query_and_no_validation_errors` then renders three frames of the showcase at 320x180 with ray query and synchronization validation. It checks the tier, that at least one BLAS was built, the validation output and that the frame is neither blank nor miscolored. It does not compare the image with a reference, so a subtle change in T1 only fails in the local gate above. The rest of the workflow runs on T0.

## Gate thresholds

| Metric | CI gate threshold | Purpose |
| --- | --- | --- |
| Spatial RMS `stddev` | `>= 5.0` | Rejects blank, black, white, or solid-color frames |
| Distinct RGB colors | `>= 2` (`>= 32` in live test) | Confirms shaded scene detail rather than flat clear color |
| PSNR | `>= 35.0 dB` | Bounds overall pixel error while allowing minor stochastic GI noise |
| Mean 8x8 SSIM | `>= 0.98` | Detects structural, lighting, projection, or material regressions |
| Golden MAE | `<= 1.1` | Catches shading, material and exposure changes against the committed reference |
| Golden worst 10x10 tile MAE | `<= 8.0` | Catches a small missing or misplaced object |
| Golden SSIM | `>= 0.975` | Catches structural changes against the committed reference |
| MAE | `<= 5.0` (0–255 scale) | Caps average per-channel drift across the framebuffer |

## Automated tests and CI workflow

With `CI=true` or `MALPHAS_STRICT=1`, `test_visual_regression.py`, `test_glb_textures.py`, `test_text_latin1.py`, `test_editor_recovery.py` and `test_linux_packaging.py` fail when a build product or a Vulkan driver is missing. Elsewhere they skip the live cases.

Run the full unit and live headless suite locally:

```bash
python3 -m unittest -v tests/test_visual_regression.py tests/test_particles.py tests/test_glb_textures.py tests/test_glb_persist.py
```

Live Vulkan tests execute automatically when `build/verify/pal_posix`, `build/host-player/libmalphas_core.so`, `build/shaders/`, and `build/assets/showcase.mpak` are present, and also run explicitly against Lavapipe whenever an `lvp_icd*.json` manifest is installed under `/usr/share/vulkan/icd.d/` or `/etc/vulkan/icd.d/`. [test_glb_textures.py](../tests/test_glb_textures.py) needs `pixi run --frozen build-editor` instead of the Player and the showcase. It imports a `.glb` into the live Workbench and compares each map with the same values as factors. [test_glb_persist.py](../tests/test_glb_persist.py) needs both cores. It imports a `.glb` into a project, compares the saved scene in Workbench and in the Player, and checks where a ball comes to rest on the model, also after a change of its scale. [test_text_latin1.py](../tests/test_text_latin1.py) needs both cores. It compiles a project that writes accents in its HUD and compares each letter with its cell in `ui_atlas.mui`, and it reads the folder name of a project in the Workbench. [test_editor_recovery.py](../tests/test_editor_recovery.py) needs `build-editor` and a C compiler. It stops the Workbench with unsaved edits in several ways and opens the recovery copies.

`pixi run test-slice` plays [the vertical slice](../samples/README.md#verify-it) in an Xvfb window with real key events. `pixi run test-fps` plays the [first-person sample](../samples/fps_integration/README.md) the same way, from the title through a save and a second process to the win, and compares the state of repeated ticks in Workbench. `pixi run test-journey` creates a project, plays it and breaks it through the `malphas` command, and fails if the host or a core is missing.

The dedicated workflow [`.github/workflows/visual-ci.yml`](../.github/workflows/visual-ci.yml) triggers on `workflow_dispatch` and pushes to `main` and pull requests touching `pal/**`, `shaders/**`, `packages/**`, `modules/**`, `runtime/**`, `deps/**`, `samples/**`, `scripts/**`, `pixi.toml`, `pixi.lock`, `bench/run_golden_master.py`, `bench/golden_master_rtx3070ti.json`, `tests/golden/**`, `tests/test_golden_gate.py`, `tests/live_requirements.py`, `tests/test_glb_textures.py`, `tests/test_glb_persist.py`, `tests/test_text_latin1.py`, `tests/test_editor_recovery.py`, `tests/test_playable_slice.py`, `tests/test_fps_integration.py`, `tests/test_visual_regression.py`, `tests/test_particles.py` or the workflow itself. Every run uploads both raw PPM frames and PNG previews (including the amplified diff heatmap) as the `lavapipe-visual-frames` workflow artifact.
