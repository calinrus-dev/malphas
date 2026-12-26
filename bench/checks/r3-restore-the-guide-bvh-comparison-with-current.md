# Restore the guide BVH comparison with current entity mapping

## Observed behavior

The guide probe fails to compile with E30015 because it calls the removed resolve_inst_sirius function. The fixture also assigns entity 123456 to a slot in a 4,097-entry dense scene without supplying an entity map.

## Acceptance criteria

1. Run tests/check_guide.sh on Vulkan. Require all eleven scene configurations to match the linear scan across 256 rays each, including ignored geometry and empty coverage.
2. Resolve dense ID 4097 to slot 4096 with 4097 seeded slots and reject it with 4096. Map ECS ID 7 to slot 140, require that slot, then change its owner to 8 and require rejection.

## Source references

- [`tests/guide_probe.slang`](../../tests/guide_probe.slang)
- [`tests/test_guide_bvh.c`](../../tests/test_guide_bvh.c)
- [`tests/check_guide.sh`](../../tests/check_guide.sh)
- [`shaders/scene_common.slang`](../../shaders/scene_common.slang)
- [`shaders/sirius_guide.slang`](../../shaders/sirius_guide.slang)
- [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)
