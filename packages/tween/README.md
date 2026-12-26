# `malphas_tween` (`packages/tween`)

Standalone freestanding Mojo 1.3.0 motion library (depends only on `math`): easing curves, closed-form damped springs, fixed-capacity `TweenPool`, timelines, hit stop, and slow-motion time scaling.

## Quick Start

```mojo
from tween import Ease, Spring, SpringFloat, TweenDesc, TweenPool

var pool = TweenPool[64]()
var door = pool.play(TweenDesc(0.0, 2.4, duration_s=0.8, ease=Ease.CUBIC_OUT))
pool.tick(dt_s)
var height = pool.value(door).or_else(2.4)

var recoil = SpringFloat(0.0)
recoil.velocity += 40.0
recoil.advance(0.0, Spring(frequency_hz=6.0, damping_ratio=0.5).step(dt_s))
```

## Main Exports

- Easing (`ease.mojo`): `Ease`, `CubicBezier`, `ease`, `ease_tile`.
- Pools and timelines (`pool.mojo`): `TweenPool[capacity]`, `TweenDesc`, `TweenHandle`, `TweenEvent`, `Timeline` (`append[capacity]`, `join[capacity]`), `TimeScaleController`, `REPEAT_FOREVER`.
- Damped springs (`spring.mojo`): `Spring`, `SpringStep`, `SpringFloat`, `SpringVec3`, `SpringQuat`, `springs_advance`.

## Test and Build

```bash
pixi run test-standalone
```

Verified at `-O0` and `-O3` with `--Werror` (`tests/test_tween_standalone.mojo`), and wired into `samples/playable_slice/`.

## Limits

- Uses explicit `fma` in math expressions so `-O0` and `-O3` produce identical floating-point bits.
- `TweenPool[capacity]` has fixed inline capacity with zero heap allocation; playing past capacity returns an invalid handle.
