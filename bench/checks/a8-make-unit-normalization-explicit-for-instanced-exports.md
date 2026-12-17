# Make unit normalization explicit for instanced exports

## Observed behavior

A translated triangle spans X = [3, 4]. A flattened unit bake yields [-0.5, 0.5]. Combining --instanced and --normalize-unit silently produces the same file as --instanced alone.

## Acceptance criteria

1. Compare world-space bounds of the translated triangle after flat and instanced normalization. Require matching bounds or a specific incompatibility error and unchanged output.
2. Use repeated geometry under two transforms and a point light. Verify that relative placements survive and the single-option paths remain unchanged.

## Source references

- [`scripts/malphas_baker.py`](../../scripts/malphas_baker.py)
- [`tests/test_punctual_bench.py`](../../tests/test_punctual_bench.py)
