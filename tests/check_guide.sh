#!/usr/bin/env bash
# Run from the repository root in Pixi. Use --compile-only without a Vulkan device.
set -eu
mkdir -p build
compile() { # source, entry point, output
  slangc "$1" -I shaders -target spirv -profile spirv_1_5 -capability spvGroupNonUniform+spvGroupNonUniformBallot -warnings-disable 41012 -emit-spirv-directly -fvk-use-scalar-layout -O0 -entry "$2" -stage compute -o "$3"
  spirv-opt -O --target-env=vulkan1.3 --scalar-block-layout "$3" -o "$3"
  spirv-val --target-env vulkan1.3 --scalar-block-layout "$3"
}
compile tests/guide_probe.slang cs_probe build/guide-probe.spv
compile shaders/sirius_guide.slang cs_sirius_invalidate build/sirius-invalidate.spv
compile tests/voxel_grid_probe.slang cs_probe build/voxel-grid-probe.spv
if [[ ${1:-} == --compile-only ]]; then exit 0; fi
build() { # test, output
  PATH=/usr/bin:/bin cc -std=c11 -O2 -Wall -Wextra -Werror -Ipal -Ideps/stolas/pal -Ideps/phoenix/pal "$1" tests/sdf_dispatch.c -lvulkan -lm -o "$2"
}
build tests/test_guide_bvh.c build/verify-guide
build/verify-guide build/guide-probe.spv
build tests/test_sirius_invalidate.c build/verify-sirius-invalidate
build/verify-sirius-invalidate build/sirius-invalidate.spv
build tests/test_voxel_grid.c build/verify-voxel-grid
build/verify-voxel-grid build/voxel-grid-probe.spv
