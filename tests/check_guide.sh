#!/usr/bin/env bash
# Run from the repository root in Pixi. Use --compile-only without a Vulkan device.
set -eu
mkdir -p build
slangc tests/guide_probe.slang -I shaders -target spirv -profile spirv_1_5 -capability spvGroupNonUniform+spvGroupNonUniformBallot -warnings-disable 41012 -emit-spirv-directly -fvk-use-scalar-layout -O0 -entry cs_probe -stage compute -o build/guide-probe.spv
spirv-opt -O --target-env=vulkan1.3 --scalar-block-layout build/guide-probe.spv -o build/guide-probe.spv
spirv-val --target-env vulkan1.3 --scalar-block-layout build/guide-probe.spv
if [[ ${1:-} == --compile-only ]]; then exit 0; fi
PATH=/usr/bin:/bin cc -std=c11 -O2 -Wall -Wextra -Werror -Ipal -Ideps/stolas/pal -Ideps/phoenix/pal tests/test_guide_bvh.c tests/sdf_dispatch.c -lvulkan -lm -o build/verify-guide
build/verify-guide build/guide-probe.spv
