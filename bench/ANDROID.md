# Android Vulkan smoke test

This is a rendering check, not a frame-rate benchmark. The executable runs without an Android window.

## Build

Use the Android NDK for API 31 and install SPIRV-Tools on the build host.

~~~sh
pixi run build-android
python3 scripts/build_android_pal.py --api 31 --require-ndk
pixi run build-android-shaders
pixi run bake-showcase
~~~

Use the shared library and the shaders in `build/android-arm64-player/` with `build/assets/showcase.mpak`. The desktop shaders remain in `build/shaders/`. The Android build rejects recursive type graphs and validates all modules before copying them into place.

## Device check

The test host linked the combined ARM64 library, set `MALPHAS_GPU_TELEMETRY=1` and exercised `malphas_android_create` with a null window and linked core. It called `malphas_android_step` eight times at a fixed 1/60 s, captured one additional draw using `malphas_vk_renderer_draw_frame`, then called `malphas_android_destroy`. Each process repeated the cycle twice. Run the second process with `MALPHAS_DISABLE_RT=1`. Confirm a populated scene, completed GPU work and nonblank readback in both modes.

On Android 17 (API 37), Adreno 830, Vulkan 1.3.284, the 1280 × 720 showcase loaded 11 meshes and 20 textures. Telemetry reported 20 passes with ray queries and 19 with the SDF fallback. Each cycle produced a nonblank image. These checks cover one device and driver. They do not measure display latency, sustained performance or app lifecycle behavior.

## Failure signatures

The original visibility pipeline crashed during graphics pipeline creation on this device. Ordering the SPIR-V types resolved that failure. Pipeline creation still failed for the Sirius guide update until the shader converted the guide address explicitly. Neither failure was detected by offline validation alone.
