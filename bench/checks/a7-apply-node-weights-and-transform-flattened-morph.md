# Apply node weights and transform flattened morph deltas

## Observed behavior

A vertex at X = 1 with delta 1, mesh weight 0.25 and node weight 0.75 was flattened under scale 2. The base reached X = 2 but the stored delta and weight remained 1 and 0.25.

## Acceptance criteria

1. At scale 2, require base X = 2, delta X = 2 and weight 0.75. The deformed vertex must end at X = 3.5. Adding translation 3 must move it to 6.5.
2. Use two nodes of the same mesh with different weights. Compare transformed vertices against a reference with rotation and nonuniform scaling. Verify that missing node weights still use mesh defaults.

## Source references

- [`scripts/malphas_baker.py`](../../scripts/malphas_baker.py)
- [`pal/vk_skin.c`](../../pal/vk_skin.c)
- [`shaders/skinning.slang`](../../shaders/skinning.slang)
