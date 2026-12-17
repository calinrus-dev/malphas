# Stop silently omitting non-triangle glTF primitives

## Observed behavior

A file containing a triangle and a four-vertex triangle strip produced a successful pack with a single triangle. The mixed file passed the empty-mesh check.

## Acceptance criteria

1. Bake one triangle plus a four-vertex strip. Check that the output contains three triangles with the expected winding or that the original file survives a failed conversion.
2. Repeat with an indexed strip under a mirrored transform and with a file containing only unsupported primitives. Verify a useful error when conversion is unavailable.

## Source references

- [`scripts/malphas_baker.py`](../../scripts/malphas_baker.py)
- [`tests/check_tangents.py`](../../tests/check_tangents.py)
