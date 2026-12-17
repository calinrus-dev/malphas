# Give primitives without a material the glTF default

## Observed behavior

A glTF primitive with no material inherited the first explicit material. A red primitive followed by an unassigned primitive produced two mesh references to material 1 and a single MMAT record.

## Acceptance criteria

1. Bake a red triangle and an unassigned triangle in both orders. The explicit one must stay red. The other must use the same material values as a file with no materials array.
2. Reference 512 explicit materials and one unassigned primitive. Either represent every reference or reject the bake before replacing a known good pack.

## Source references

- [`scripts/malphas_baker.py`](../../scripts/malphas_baker.py)
- [`pal/vk_mesh.c`](../../pal/vk_mesh.c)
