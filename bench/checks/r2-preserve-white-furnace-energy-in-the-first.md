# Preserve white-furnace energy in the first Sirius reservoir

## Observed behavior

A GPU probe of 1,048,576 stratified two-candidate reservoirs with unit incoming radiance and no learned guide measured a mean of 0.994704329. Removing only the weight cap raised it to 0.999894557, still outside the 0.001% stratified bias target for this isolated stage.

## Acceptance criteria

1. Set the normal to +Z, emission and history to zero, and use two cosine samples per reservoir. Stratify the first random coordinate over 1,048,576 midpoints and reverse the 20 index bits for the second candidate. Require absolute relative bias below 0.001% against a mean of 1 at the first reservoir.
2. Feed two equal white candidates with cosine 1/16, then repeat at 1/128. In the cosine-sampled path, require finite normalized radiance of 1 within 0.00001 in both cases. The first isolates weight clipping and the second also exercises grazing-angle rejection.

## Source references

- [`shaders/sirius_restir.slang`](../../shaders/sirius_restir.slang)
- [`shaders/sirius_denoise.slang`](../../shaders/sirius_denoise.slang)
- [`tests/test_abi_and_furnace.c`](../../tests/test_abi_and_furnace.c)
- [`tests/sdf_dispatch.c`](../../tests/sdf_dispatch.c)
