# Malphas ECS and Physics SDK for Linux

This alpha targets Linux with glibc and an x86-64-v3 CPU. It contains two
shared libraries with a C11 ABI. Applications can use them independently
without Mojo, Vulkan, the editor, or a Malphas checkout. The ABI may change.

Verify the archive with `sha256sum --check <archive>.sha256` in the download
directory. Extract it and run the following commands from its root.

```sh
sha256sum --check SHA256SUMS
export PKG_CONFIG_PATH="$PWD/lib/pkgconfig"
export LD_LIBRARY_PATH="$PWD/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# C11 with pkg-config
cc -std=c11 -O2 examples/test_sdk_c11.c $(pkg-config --cflags --libs malphas-ecs malphas-physics) -o test_c
./test_c

# Python 3 with ctypes, optionally NumPy
python3 examples/example_numpy_zerocopy.py "$PWD/lib"

# Rust
rustc -O examples/example_rust.rs -L native=lib -l dylib=malphas_ecs -l dylib=malphas_physics -o test_rust
./test_rust
```

Use a path without spaces for the shell command substitution above.
For individual APIs, see `include/malphas/malphas_ecs.h` and
`include/malphas/malphas_physics.h`.

* Query `mphys_world_required_bytes` from the loaded library. Keep caller
  storage writable and exclusive until destruction. Passing a null buffer
  requests internal allocation.
* Size the view array with a null-output `mecs_iter_slabs` query. Its result
  counts all matching slabs, including those that did not fit. Reacquire
  views after structural changes and discard them before destroying the world.

Distributed under MIT or Apache-2.0. Both license texts are included.
