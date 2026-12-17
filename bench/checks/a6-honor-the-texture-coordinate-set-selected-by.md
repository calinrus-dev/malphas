# Honor the texture coordinate set selected by glTF materials

## Observed behavior

When every map requested TEXCOORD_1, the first packed vertex used (0, 0) from TEXCOORD_0 instead of (0.25, 0.25). The current vertex layout holds one pair.

## Acceptance criteria

1. Provide both sets and select set 1 on color and metallic-roughness maps. Read back (0.25, 0.25) from the first vertex. Repeat with the selector omitted and require set 0.
2. Request a missing set and then two different sets in the same primitive. Require an actionable diagnostic and an unchanged previous pack for each unsupported case.

## Source references

- [`scripts/malphas_baker.py`](../../scripts/malphas_baker.py)
- [`pal/vk_mesh.c`](../../pal/vk_mesh.c)
