# Correct perspective UV gradients in the visibility resolve

## Observed behavior

The resolve corrects the UV coordinates for perspective but feeds affine derivatives to SampleGrad. With clip-space w values of 2, 16 and 2, a GPU probe measured a texture footprint 5.93 times smaller than the central difference of the reconstructed UVs.

## Acceptance criteria

1. Use a 1024 × 1024 viewport, NDC vertices (-0.5,-0.5), (0.5,-0.5), (-0.5,0.5), UVs (0,0), (1,0), (0,1) and w = (2,16,2). At pixel center (742.5,276.5), require each gradient to agree within 1% with the one-pixel central differences (0.008592,0.002408) and (0,0.011586).
2. Repeat with w = (2,2,2). Expect gradients (1/512,0) and (0,1/512) within 0.000001 in both resolve variants.

## Source references

- [`shaders/visibility_resolve.slang`](../../shaders/visibility_resolve.slang)
- [`scripts/build_shaders.py`](../../scripts/build_shaders.py)
- [`tests/sdf_dispatch.c`](../../tests/sdf_dispatch.c)
