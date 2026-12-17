# Scope Android asset pack selection to each app instance

## Observed behavior

Creating an Android app with first.mpak left MALPHAS_PAK set after destruction and a subsequent creation with no path. A failed creation with a missing core also left failed.mpak in the process environment.

## Acceptance criteria

1. Start with MALPHAS_PAK unset. Create and destroy an app using first.mpak, then create one with no path. Verify the first scene and the default scene by distinct mesh IDs and require the environment to remain unset.
2. Set MALPHAS_PAK to default.mpak, attempt creation with failed.mpak and a missing core, and require a null app and the unchanged default. Start a session with second.mpak, then another without a path and verify the second and default scenes respectively.

## Source references

- [`pal/pal_android.c`](../../pal/pal_android.c)
- [`pal/vk_surfaces.c`](../../pal/vk_surfaces.c)
- [`pal/vk_renderer.c`](../../pal/vk_renderer.c)
- [`pal/vk_mesh.c`](../../pal/vk_mesh.c)
- [`tests/test_android_lifecycle.c`](../../tests/test_android_lifecycle.c)
