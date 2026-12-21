+++
id = "planar-ecs-and-sirius-layouts"
title = "Planar ECS and Sirius GI binary layout invariants"
kind = "invariant"
tags = [
    "ecs",
    "sirius",
    "simd",
    "gpu-layout",
]
paths = [
    "packages/ecs",
    "packages/sirius",
    "pal/vk_sirius.c",
    "shaders",
]
created = "2026-12-21T18:31:38Z"
updated = "2026-12-21T18:31:38Z"
+++

Planar ECS: 64B column alignment, `W = 8` SIMD tile width, `STORAGE_TABLE_PLANAR_SOA` parity with `GpuPlanarLayoutDesc`, `depth_level`-partitioned `HierarchyNode`, 32B `Aabb32` `SpatialGrid`, 4-channel dirty masks. Sirius GI: 32B `LightGuideCell` (128B 4-slot `LightGuideBucket128`), 32B `SiriusReservoir`, lossless invertible 64-bit spatial key (`bit 0 = 1`), 2-choice `fmix64` hashing, Clarberg equal-area mapping, zero-cost `SPEC_SIRIUS_GUIDING = 0` parity.
