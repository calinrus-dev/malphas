cmake_minimum_required(VERSION 3.22)
project(malphas_android_pal C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

get_filename_component(MALPHAS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
set(STOLAS_PAL  "${MALPHAS_ROOT}/deps/stolas/pal")
set(PHOENIX_PAL "${MALPHAS_ROOT}/deps/phoenix/pal")

set(MALPHAS_ANDROID_SOURCES
    "${MALPHAS_ROOT}/pal/pal_android.c"
    "${MALPHAS_ROOT}/pal/pal_audio.c"
    "${MALPHAS_ROOT}/pal/pal_bench.c"
    "${MALPHAS_ROOT}/pal/pal_stream.c"
    "${STOLAS_PAL}/stolas_os.c"
    "${STOLAS_PAL}/stolas_jobs.c"
    "${STOLAS_PAL}/stolas_kgen_shim.c"
    "${STOLAS_PAL}/stolas_vk_alloc.c"
    "${PHOENIX_PAL}/phx_audio_io.c"
    "${PHOENIX_PAL}/phx_audio_backends.c"
    "${PHOENIX_PAL}/phx_vk_fdtd.c"
    "${MALPHAS_ROOT}/pal/vk_bootstrap.c"
    "${MALPHAS_ROOT}/pal/vk_graph.c"
    "${MALPHAS_ROOT}/pal/vk_hiz.c"
    "${MALPHAS_ROOT}/pal/vk_device.c"
    "${MALPHAS_ROOT}/pal/vk_swapchain.c"
    "${MALPHAS_ROOT}/pal/vk_surfaces.c"
    "${MALPHAS_ROOT}/pal/vk_capture.c"
    "${MALPHAS_ROOT}/pal/vk_mesh.c"
    "${MALPHAS_ROOT}/pal/vk_tex.c"
    "${MALPHAS_ROOT}/pal/vk_rt.c"
    "${MALPHAS_ROOT}/pal/vk_sirius.c"
    "${MALPHAS_ROOT}/pal/vk_post.c"
    "${MALPHAS_ROOT}/pal/vk_specular.c"
    "${MALPHAS_ROOT}/pal/vk_ibl.c"
    "${MALPHAS_ROOT}/pal/vk_skin.c"
    "${MALPHAS_ROOT}/pal/vk_skin_instances.c"
    "${MALPHAS_ROOT}/pal/vk_taa_post.c"
    "${MALPHAS_ROOT}/pal/vk_swarm.c"
    "${MALPHAS_ROOT}/pal/vk_particles.c"
    "${MALPHAS_ROOT}/pal/vk_pipelines.c"
    "${MALPHAS_ROOT}/pal/vk_renderer.c"
    "${MALPHAS_ROOT}/pal/vk_frame_passes.c"
)

add_library(malphas_android_pal SHARED ${MALPHAS_ANDROID_SOURCES})
target_include_directories(malphas_android_pal PRIVATE
    "${MALPHAS_ROOT}/pal"
    "${STOLAS_PAL}"
    "${PHOENIX_PAL}"
)
target_compile_options(malphas_android_pal PRIVATE -Wall -Wextra -Werror -O2)
target_link_options(malphas_android_pal PRIVATE "-Wl,-z,max-page-size=16384" "-Wl,-z,common-page-size=16384")
target_link_libraries(malphas_android_pal PRIVATE log m dl)

# Optional static link of freestanding Mojo AArch64 core object when built via `pixi run build-android`
set(MALPHAS_CORE_OBJ "${MALPHAS_ROOT}/build/android-arm64-player/malphas_core_android.o")
if(EXISTS "${MALPHAS_CORE_OBJ}")
    target_sources(malphas_android_pal PRIVATE "${MALPHAS_CORE_OBJ}")
else()
    message(WARNING "No core linked: ${MALPHAS_CORE_OBJ} is missing. Run `pixi run build-android` and configure again, "
                    "or pass core_so_path to malphas_android_create. Otherwise it returns NULL.")
endif()
