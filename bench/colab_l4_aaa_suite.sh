#!/usr/bin/env bash
# Unified Headless AAA Vulkan 1.3 Benchmark Suite for Google Colab (NVIDIA L4 24 GB) or Linux GPU Hosts
# Runs Amazon Bistro Exterior + Intel Sponza 2022 + Zero-Day 10K-Emissive completely headless (--headless-render).
#
# Usage in a Google Colab cell:
#   !git clone --recursive https://github.com/calinrus-dev/malphas-engine.git
#   !cd malphas-engine && bash bench/colab_l4_aaa_suite.sh

set -euo pipefail
export PATH="$HOME/.pixi/bin:$HOME/.local/bin:$PATH"

if ! command -v pixi >/dev/null 2>&1; then
    curl -fsSL https://pixi.sh/install.sh | bash
    export PATH="$HOME/.pixi/bin:$PATH"
fi

if ! command -v git-lfs >/dev/null 2>&1; then
    sudo apt-get update -qq && sudo apt-get install -y -qq git-lfs libvulkan1 vulkan-tools >/dev/null
    git lfs install --skip-repo >/dev/null
fi

pixi install
pixi run build-shaders
pixi run build-player
pixi run build-pal

echo "=== [1/3] Amazon Lumberyard Bistro Exterior (2.83M tris, 264 BC7 KTX2) ==="
python3 scripts/fetch_bistro.py --bake --max-tex "${MALPHAS_BISTRO_TEX:-1024}"
python3 bench/run_bistro_bench.py --headless --width 1920 --height 1080 --frames 120 --warmup 20 --include-tier0 --write-md

echo "=== [2/3] Intel Sponza 2022 (HTTP-Range RemoteZip glTF + BC7 KTX2 + 100k GPU_SWARM) ==="
python3 scripts/fetch_sponza2022.py --bake --max-tex "${MALPHAS_SPONZA_TEX:-1024}"
python3 bench/run_sponza2022_bench.py --headless --width 1920 --height 1080 --frames 120 --warmup 20 --include-tier0 --write-md

echo "=== [3/3] Zero-Day 10K-Emissive Stress Scene ==="
python3 scripts/fetch_zeroday.py --synthetic-emissive
python3 bench/run_zeroday_bench.py --headless --width 1920 --height 1080 --frames 120 --warmup 20 --include-tier0 --write-md

echo "All 3 AAA benchmarks complete! Reports written to bench/{BISTRO,SPONZA2022,ZERODAY}_RESULTS.md"
