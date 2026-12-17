# Preserve glTF defaults for metallic and roughness factors

## Observed behavior

A metallic-roughness map with green 128 and blue 192 baked to channels 70 and 0 when both factors were omitted. The generic importer applied 0.55 and 0.

## Acceptance criteria

1. Compare a material with both factors omitted to one with both set to 1. Require equal material records and matching packed green and blue contributions at every mip level.
2. Repeat with roughness 0.5 and metallic 0, and with no map. Verify that explicit zero is preserved and the untextured case receives the declared defaults.

## Source references

- [`scripts/malphas_baker.py`](../../scripts/malphas_baker.py)
- [`tests/test_albedo_bench.py`](../../tests/test_albedo_bench.py)
