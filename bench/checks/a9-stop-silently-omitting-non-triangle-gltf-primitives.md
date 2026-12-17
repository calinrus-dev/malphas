# Stop silently omitting non-triangle glTF primitives

## Original behavior

A file containing a triangle and a four-vertex triangle strip produced a successful pack with a single triangle. The mixed file passed the empty-mesh check.

## Reproduction

Run `python3 -m unittest discover -s tests -p test_primitive_bench.py` from the repository root.

The baker accepts `TRIANGLES` (mode 4, also the default). A different mode in the selected scene stops the bake before replacing the output. Use the zero-based mesh and primitive indices in the error to re-export the geometry as triangles.

1. Bake a triangle and a four-vertex strip on repeated nodes, including a mirror. Both flattened and instanced exports must report mesh 1, primitive 1, mode 5 and preserve the previous archive byte for byte.
2. Repeat with an indexed strip. A strip alone must identify primitive 0 and preserve the archive as well.

## Source references

- [`scripts/malphas_baker.py`](../../scripts/malphas_baker.py)
- [`tests/test_primitive_bench.py`](../../tests/test_primitive_bench.py)
