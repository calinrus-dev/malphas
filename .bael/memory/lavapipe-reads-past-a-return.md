+++
id = "lavapipe-reads-past-a-return"
title = "Lavapipe runs the pointer reads that an early return or && should skip"
kind = "pitfall"
tags = [
    "vulkan",
    "slang",
    "lavapipe",
]
paths = [
    "shaders",
]
created = "2026-12-23T21:50:00Z"
updated = "2026-12-23T21:50:00Z"
+++

A shader can pass on NVIDIA and end the process with a segmentation fault on Lavapipe. It runs lanes together, and a read through a buffer address can go ahead in lanes that already took an early `return`, or whose first `&&` operand was false. A zero address then faults. Put the read inside the body of the `if` that checks its pointer, or read from a valid address and discard the value. Run `tests/test_visual_regression.py` on Lavapipe after a change to a Tier 0 shader.
