# Ship the transitive includes required by installed C headers

## Observed behavior

Three of 17 installed headers failed as standalone C11 includes. vk_bootstrap.h needs pal_bench.h, while vk_graph.h and vk_rt.h need vk_types.h. Adding both to a temporary copy allowed all 19 to compile.

## Acceptance criteria

1. Set PKG_CONFIG_PATH to the extracted lib/pkgconfig directory. Build one translation unit per header with cc -std=c11 -fsyntax-only and the flags from pkg-config --cflags malphas-abi.
2. Repeat in an environment without repository include directories. Check both standalone SDK headers and the full archive manifest. Omitting either required include in a test copy must fail verification.

## Source references

- [`scripts/package_dist.py`](../../scripts/package_dist.py)
- [`pal/vk_bootstrap.h`](../../pal/vk_bootstrap.h)
- [`pal/vk_graph.h`](../../pal/vk_graph.h)
- [`pal/vk_rt.h`](../../pal/vk_rt.h)
- [`pal/vk_types.h`](../../pal/vk_types.h)
- [`pal/pal_bench.h`](../../pal/pal_bench.h)
