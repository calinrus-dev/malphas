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

`scripts/visual_diff.py` uses only the Python 3.11+ standard library and supports three CLI modes:

- **Single-frame sanity gate (`--check-frame`)**: validates P6 PPM structure, exact dimensions, spatial RMS channel standard deviation (`--min-stddev`), and distinct RGB color count (`--min-distinct`) to catch black, blank, or solid-fill renders.
- **Perceptual regression gate (`--compare`)**: computes MAE, RMSE, PSNR (dB), and channel-wise 8x8 block SSIM between an actual and reference P6 PPM frame, with optional amplified diff heatmap output (`--diff-out`).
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

## Gate thresholds

| Metric | CI gate threshold | Purpose |
| --- | --- | --- |
| Spatial RMS `stddev` | `>= 5.0` | Rejects blank, black, white, or solid-color frames |
| Distinct RGB colors | `>= 2` (`>= 32` in live test) | Confirms shaded scene detail rather than flat clear color |
| PSNR | `>= 35.0 dB` | Bounds overall pixel error while allowing minor stochastic GI noise |
| Mean 8x8 SSIM | `>= 0.98` | Detects structural, lighting, projection, or material regressions |
| MAE | `<= 5.0` (0–255 scale) | Caps average per-channel drift across the framebuffer |

## Automated tests and CI workflow

Run the full unit and live headless suite locally:

```bash
python3 -m unittest -v tests/test_visual_regression.py
```

Live Vulkan tests execute automatically when `build/verify/pal_posix`, `build/host-player/libmalphas_core.so`, `build/shaders/`, and `build/assets/showcase.mpak` are present, and also run explicitly against Lavapipe whenever an `lvp_icd*.json` manifest is installed under `/usr/share/vulkan/icd.d/` or `/etc/vulkan/icd.d/`.

The dedicated workflow [`.github/workflows/visual-ci.yml`](../.github/workflows/visual-ci.yml) triggers on `workflow_dispatch` and pushes to `main` and pull requests touching `pal/**`, `shaders/**`, `packages/**`, `modules/**`, `runtime/**`, `deps/**`, `scripts/**`, `pixi.toml`, `pixi.lock`, `tests/test_visual_regression.py` or the workflow itself. Every run uploads both raw PPM frames and PNG previews (including the amplified diff heatmap) as the `lavapipe-visual-frames` workflow artifact.
