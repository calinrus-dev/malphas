---
paths:
  - "pal/**"
  - "runtime/abi/**"
  - "sdk/**"
  - "android/**"
  - "scripts/verify_abi.py"
---

# PAL, ABI and SDK

- `pal/malphas_abi.h` and `runtime/abi/host.mojo` change in the same diff, with `MALPHAS_STATIC_ASSERT` and `comptime assert` covering size, alignment and any offset that moved. A matching `sizeof` does not prove matching offsets.
- Host entry points and callbacks take at most four integer or pointer arguments. Win64 and System V place the fifth differently.
- `mecs_*` and `mphys_*` are a separate public ABI. It grows with new symbols and new structs only. Clients allocate the structs, so a field added to one is written past the end of theirs.
- A new or split `pal/*.c` needs an entry in every source list: both MSVC lists and the POSIX list in `scripts/verify_abi.py`, `scripts/build_android_pal.py` and `android/CMakeLists.txt`.
- POSIX and Win32 implement the same contract. When you change one, read the other and either port the change or state why it does not apply.
- Treat file, archive, socket and HTTP bytes as hostile. Check `offset <= size && length <= size - offset` in unsigned 64-bit before any cast, allocation or pointer arithmetic, and reject before mutating live state. After validation, do not check again in inner loops.
- Every `VkResult`, `fread`, `mmap` and allocation return is either handled or explicitly unreachable. Release in reverse order on the error path.
- State shared with a worker, watcher or audio thread is atomic, guarded or owned by one thread. Name the owner where the field is declared.
- Linux binaries and bundles carry no `RPATH` or `RUNPATH`.

Check with `python3 scripts/verify_abi.py --compile-pal`. For allocator, job or stream changes, also run `tests/test_pal_stress.c` and `tests/test_pal_stream.c` under TSan.
