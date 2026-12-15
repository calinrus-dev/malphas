#!/usr/bin/env bash
# Headless Amazon Lumberyard Bistro Vulkan 1.3 Benchmark Runner
# Designed for Google Colab (NVIDIA L4 24 GB / A100 / T4) or any headless Linux Vulkan GPU host.
#
# Usage in a Colab cell:
#   !git clone --recursive https://github.com/calinrus-dev/malphas-engine.git
#   !cd malphas-engine && bash bench/colab_l4_bistro.sh

set -euo pipefail

export PATH="$HOME/.pixi/bin:$HOME/.local/bin:$PATH"

if ! command -v pixi >/dev/null 2>&1; then
    echo "Installing pixi..."
    curl -fsSL https://pixi.sh/install.sh | bash
    export PATH="$HOME/.pixi/bin:$PATH"
fi

if ! command -v git-lfs >/dev/null 2>&1; then
    echo "Installing git-lfs..."
    sudo apt-get update -qq && sudo apt-get install -y -qq git-lfs libvulkan1 vulkan-tools >/dev/null
    git lfs install --skip-repo >/dev/null
fi

pixi install
pixi run build-shaders
pixi run build-player
pixi run build-pal

python3 scripts/fetch_bistro.py --bake --max-tex "${MALPHAS_BISTRO_TEX:-1024}"

echo "=== 1080p Headless Bistro Benchmark (Tier-1 HW RayQuery + Tier-0 SDF) ==="
python3 bench/run_bistro_bench.py \
    --headless --width 1920 --height 1080 \
    --frames 120 --warmup 20 --include-tier0 \
    --out-json bench/.cache/bistro/results_1080p.json --write-md

echo "=== 4K (3840x2160) Headless Bistro Benchmark (Tier-1 HW RayQuery) ==="
python3 bench/run_bistro_bench.py \
    --headless --width 3840 --height 2160 \
    --frames 120 --warmup 20 \
    --out-json bench/.cache/bistro/results_4k.json

echo "Done! Results saved to bench/BISTRO_RESULTS.md and captures in bench/.cache/bistro/captures/."
