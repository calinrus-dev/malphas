+++
id = "pal-c-source-manifests"
title = "Keep all four PAL C11 build manifests synchronized"
kind = "pitfall"
tags = [
    "pal",
    "c11",
    "build",
    "android",
    "win32",
]
paths = [
    "pal",
    "scripts/verify_abi.py",
    "scripts/build_android_pal.py",
    "android/CMakeLists.txt",
]
created = "2026-12-21T18:31:38Z"
updated = "2026-12-21T18:31:38Z"
+++

Adding or splitting any `pal/*.c` translation unit requires updating all 4 PAL build manifests in lockstep: `scripts/verify_abi.py` (MSVC direct list, MSVC `.bat` list, and POSIX `pal_posix` list), `scripts/build_android_pal.py` (`ANDROID_C_SOURCES`), and `android/CMakeLists.txt` (`MALPHAS_ANDROID_SOURCES`).
