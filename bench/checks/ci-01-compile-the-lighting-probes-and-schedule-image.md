# Compile the lighting probes and schedule image regression checks

## Observed behavior

All 47 production shaders validated while the separate guide probe failed with an undefined resolve_inst_sirius call. The main test task did not build that probe.

## Acceptance criteria

1. Verify that a removed shader helper fails the compile job even on a runner without a GPU. Check the 47 production modules and all listed auxiliary entry points.
2. Run the guide layouts and the emission, normal, transmission and shadow checks on a supported device. Record the revision, driver and per-check outcome. Distinguish missing hardware from a pass.

## Source references

- [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)
- [`scripts/build_shaders.py`](../../scripts/build_shaders.py)
- [`tests/check_guide.sh`](../../tests/check_guide.sh)
- [`tests/guide_probe.slang`](../../tests/guide_probe.slang)
