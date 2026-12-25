"""Standalone Malphas motion library (`malphas_tween`, depends only on `math`).

Quick-start:
    from tween import Ease, Spring, SpringFloat, TweenDesc, TweenPool
    var pool = TweenPool[64]()
    var door = pool.play(TweenDesc(0.0, 2.4, duration_s=0.8, ease=Ease.CUBIC_OUT))
    pool.tick(dt_s)
    var height = pool.value(door).or_else(2.4)

    var recoil = SpringFloat(0.0)
    recoil.velocity += 40.0
    recoil.advance(0.0, Spring(frequency_hz=6.0, damping_ratio=0.5).step(dt_s))

A sum of products goes through an explicit `fma`: -O3 contracts `a * b + c` and -O0 does not, so the plain form
gives different bits at each level.
"""

from .ease import CubicBezier, Ease, ease, ease_tile
from .pool import (
    REPEAT_FOREVER,
    TimeScaleController,
    Timeline,
    TweenDesc,
    TweenEvent,
    TweenHandle,
    TweenPool,
)
from .spring import Spring, SpringFloat, SpringQuat, SpringStep, SpringVec3, springs_advance
