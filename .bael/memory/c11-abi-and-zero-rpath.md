+++
id = "c11-abi-and-zero-rpath"
title = "C11 ABI layouts and zero-RPATH relocatable bundles"
kind = "invariant"
tags = [
    "abi",
    "c11",
    "rpath",
    "packaging",
]
paths = [
    "pal/malphas_abi.h",
    "runtime/abi",
    "scripts/package_dist.py",
]
created = "2026-12-21T18:31:38Z"
updated = "2026-12-21T18:31:38Z"
+++

C11 ABI entry points and callbacks take at most 4 integer/pointer args; avoid `long`, `bool`, raw enums, bitfields. Preserve exact byte sizes: 64B host/audio/render tables, 32B I/O table, 96B skin descriptor, 192B (64B-aligned) frame state, 128B GPU telemetry. Linux dist bundles must stay zero-RPATH and relocatable. Verify with `python3 scripts/verify_abi.py --compile-pal`.
