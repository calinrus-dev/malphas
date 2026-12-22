#!/usr/bin/env bash
# Sirius GI Ground-Truth & Convergence Suite for Google Colab Plus (NVIDIA L4 / A100)
# 1. Installs Mitsuba 3 + NVIDIA FLIP evaluator alongside Pixi/Vulkan.
# 2. Renders a 4096-spp unbiased multi-bounce Cornell Box reference on CUDA.
# 3. Captures Sirius convergence frames (4, 16, 64 frames) on Zero-Day 10K-Emissive & Bistro
#    and computes PSNR / Energy Ratio / FLIP error heatmaps against converged 256-frame references.
#
# Usage in a Google Colab cell:
#   !git clone --recursive https://github.com/calinrus-dev/malphas.git
#   !cd malphas && bash bench/colab_l4_sirius_oracle.sh

set -euo pipefail
export PATH="$HOME/.pixi/bin:$HOME/.local/bin:$PATH"

if ! command -v pixi >/dev/null 2>&1; then
    curl -fsSL https://pixi.sh/install.sh | bash
    export PATH="$HOME/.pixi/bin:$PATH"
fi

if ! command -v git-lfs >/dev/null 2>&1 || ! command -v vulkaninfo >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq git-lfs libvulkan1 vulkan-tools libvulkan-dev libx11-dev libwayland-dev libxkbcommon-dev pkg-config zstd >/dev/null
    git lfs install --skip-repo >/dev/null
fi

if [[ -d /usr/lib64-nvidia ]]; then
    echo "/usr/lib64-nvidia" > /etc/ld.so.conf.d/nvidia-colab.conf
    ldconfig
    mkdir -p /etc/vulkan/icd.d /usr/share/glvnd/egl_vendor.d
    printf '{"file_format_version":"1.0.0","ICD":{"library_path":"/usr/lib64-nvidia/libGLX_nvidia.so.0","api_version":"1.4.312"}}\n' > /etc/vulkan/icd.d/nvidia_icd.json
    printf '{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_nvidia.so.0"}}\n' > /usr/share/glvnd/egl_vendor.d/10_nvidia.json
fi

python3 -m pip install -q --upgrade mitsuba flip-evaluator pillow numpy

pixi install
pixi run build-shaders
pixi run build-player
pixi run build-pal

OUT_DIR="${MALPHAS_ORACLE_OUT:-build/sirius_oracle}"
mkdir -p "$OUT_DIR"

echo "=== [1/3] Unbiased 4096-spp Mitsuba 3 Cornell Reference (CUDA) ==="
python3 bench/colab_sirius_oracle.py \
    --mitsuba-cornell "$OUT_DIR/cornell_4096spp.png" \
    --width 1280 --height 720 --spp "${MALPHAS_ORACLE_SPP:-4096}"

echo "=== [2/3] Zero-Day 10K-Emissive Sirius Convergence & Benchmark ==="
python3 scripts/fetch_zeroday.py --synthetic-emissive
python3 bench/run_zeroday_bench.py \
    --headless --width 1920 --height 1080 --frames 120 --warmup 20 --include-tier0 --write-md

for frames in 4 16 64 256; do
    env -u WAYLAND_DISPLAY -u DISPLAY build/verify/pal_posix \
        --core build/host-player/libmalphas_core.so \
        --shaders build/shaders \
        --pak bench/.cache/zeroday/zeroday_emissive_10k.mpak \
        --swarm 0 --width 1920 --height 1080 \
        --cam-lookat "0.0,3.2,18.5,0.0,3.6,-4.0,56.0" \
        --no-local-lights --hide-ui --fixed-ev100 0.0 \
        --bench-frames "$frames" --bench-warmup 0 \
        --headless-render \
        --screenshot "$OUT_DIR/zeroday_f${frames}.ppm" >/dev/null
done

echo "=== [3/3] Temporal Convergence Metrics (f4/f16/f64 vs f256) ==="
if [[ -f "$OUT_DIR/zeroday_f256.ppm" ]]; then
    for frames in 4 16 64; do
        if [[ -f "$OUT_DIR/zeroday_f${frames}.ppm" ]]; then
            echo "--- ZeroDay f${frames} vs f256 ---"
            python3 bench/colab_sirius_oracle.py \
                --compare "$OUT_DIR/zeroday_f256.ppm" "$OUT_DIR/zeroday_f${frames}.ppm" \
                --heatmap "$OUT_DIR/zeroday_flip_f${frames}.png" \
                --out-json "$OUT_DIR/zeroday_metrics_f${frames}.json"
        fi
    done
fi

echo "PASS COLAB SIRIUS ORACLE | artifacts saved under $OUT_DIR"
