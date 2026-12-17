# Bound and test SIMD trigonometric range reduction

## Observed behavior

Both SIMD sine paths return -2.3783002 at 123456792 radians. The documented absolute error bound of 2e-7 across the Float32 range fails for this representable input.

## Acceptance criteria

1. Sweep 4097 evenly spaced angles from -2π to 2π, rounding each input to Float32 before evaluating a Float64 reference. Require both implementations to agree within the documented 2e-7 absolute error on this interval.
2. Test ±100000000 and ±123456792 radians in mixed SIMD lanes. Require finite sine and cosine within [-1, 1], agreement between ECS and math, and error against the Float64 reference within the stated large-angle tolerance.

## Source references

- [`packages/math/xform.mojo`](../../packages/math/xform.mojo)
- [`packages/ecs/query.mojo`](../../packages/ecs/query.mojo)
- [`tests/test_ecs_standalone.mojo`](../../tests/test_ecs_standalone.mojo)
