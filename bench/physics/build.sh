#!/usr/bin/env bash
# Builds the scenes and the named engines, all of them by default, into bench/build/physics.
#
#   bench/physics/build.sh [malphas] [box3d] [jolt] [rapier] [mujoco] [physx]
#
# The revisions are fixed below. Sources go to bench/.cache/physics. Needs a C and C++ compiler, CMake and Git, Cargo
# for Rapier and Mojo for Malphas. JOBS limits the compilers that run at once.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$here/../..
src=$here/../.cache/physics; out=$here/../build/physics
mkdir -p "$src" "$out"; src=$(cd "$src" && pwd); out=$(cd "$out" && pwd)
cpu=-march=x86-64-v3; jobs=${JOBS:-$(nproc)}

fetch() { # folder, repository, revision
  [ -e "$src/$1/.fetched" ] && return
  rm -rf "${src:?}/$1"
  git init -q "$src/$1"
  git -C "$src/$1" fetch -q --depth 1 "https://github.com/$2" "$3"
  git -C "$src/$1" checkout -q FETCH_HEAD
  touch "$src/$1/.fetched"
}

make_static() { # folder of the sources, target, options
  local from=$1 target=$2; shift 2
  cmake -S "$from" -B "$src/build-$target" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_C_FLAGS=$cpu -DCMAKE_CXX_FLAGS=$cpu "$@" >/dev/null
  cmake --build "$src/build-$target" --config Release --target "$target" -j "$jobs" >/dev/null
}

library() { find "$src/$1" -name "$2" | head -1; }
adapter() { local name=$1 compiler=$2; shift 2; $compiler -O2 $cpu -fPIC -shared -I "$here" -o "$out/$name.so" "$@"; }

build_malphas() {
  gcc -O2 $cpu -fPIC -shared -o "$out/libpool.so" "$root/deps/stolas/pal/stolas_jobs.c" -lpthread
  mojo build -O3 --target-cpu x86-64-v3 --emit shared-lib -I "${PACKAGES:-$root/packages}" -Xlinker "-L$out" -Xlinker -lpool \
    -Xlinker -lm -Xlinker -rpath -Xlinker "$out" "$here/malphas.mojo" -o "$out/malphas.so"
}

build_box3d() {
  fetch box3d erincatto/box3d 804557eb957ae77454c33f09b34a23bd4ffb0708
  make_static "$src/box3d" box3d -DBOX3D_SAMPLES=OFF -DBOX3D_UNIT_TESTS=OFF -DBOX3D_VALIDATE=OFF
  adapter box3d gcc "$here/box3d.c" -I "$src/box3d/include" "$(library build-box3d libbox3d.a)" -lm -lpthread
}

build_jolt() {
  fetch jolt jrouwe/JoltPhysics v5.7.0
  make_static "$src/jolt/Build" Jolt -DCMAKE_BUILD_TYPE=Distribution -DENABLE_ALL_WARNINGS=OFF -DGENERATE_DEBUG_SYMBOLS=OFF \
    -DINTERPROCEDURAL_OPTIMIZATION=OFF -DJPH_USE_VK=OFF -DTARGET_UNIT_TESTS=OFF -DTARGET_HELLO_WORLD=OFF \
    -DTARGET_PERFORMANCE_TEST=OFF -DTARGET_SAMPLES=OFF -DTARGET_VIEWER=OFF
  # The adapter has to see the same settings as the library
  local flags; flags=$(grep -h "CXX_DEFINES" "$src/build-Jolt/CMakeFiles/Jolt.dir/flags.make" | cut -d= -f2-)
  adapter jolt "g++ -std=c++17 -mavx2 -mbmi -mpopcnt -mlzcnt -mf16c -mfma -fno-rtti -fno-exceptions" $flags "$here/jolt.cpp" \
    -I "$src/jolt" "$(library build-Jolt libJolt.a)" -lpthread
}

build_rapier() {
  fetch rapier dimforge/rapier v0.36.1
  RUSTFLAGS="-C target-cpu=x86-64-v3" make_static "$src/rapier/bindings/c" rapier_cargo_build -DRAPIER_ENABLE_PARALLEL=ON -DRAPIER_SHARED=OFF \
    -DRAPIER_SIMD_LANES=8
  adapter rapier gcc "$here/rapier.c" -DRAPIER_DIM3 -DRAPIER_F32 -DRAPIER_PARALLEL -I "$src/rapier/bindings/c/include" \
    "$(library build-rapier_cargo_build "librapier*.a")" -lm -lpthread -ldl
}

build_mujoco() {
  mkdir -p "$src/mujoco"
  [ -d "$src/mujoco/include" ] || curl -sSfL \
    https://github.com/google-deepmind/mujoco/releases/download/4.2.0/mujoco-4.2.0-linux-x86_64.tar.gz | tar xz --strip-components 1 -C "$src/mujoco"
  adapter mujoco gcc "$here/mujoco.c" -I "$src/mujoco/include" -L "$src/mujoco/lib" -lmujoco -Wl,-rpath,"$src/mujoco/lib"
}

build_physx() {
  fetch physx NVIDIA-Omniverse/PhysX 110.3-omni-and-physx-5.9.1
  # The snippets need OpenGL
  sed -i '/PX_BUILDSNIPPETS\|PX_BUILDPVDRUNTIME/s/value="True"/value="False"/' "$src/physx/physx/buildtools/presets/public/linux-gcc-cpu-only.xml"
  (cd "$src/physx/physx" && ./generate_projects.sh linux-gcc-cpu-only >/dev/null && make -C compiler/linux-gcc-cpu-only-release -j "$jobs" >/dev/null)
  local lib; lib=$(dirname "$(library physx/physx/bin libPhysX_static_64.a)")
  adapter physx "g++ -std=c++17 -DNDEBUG -DPX_PHYSX_STATIC_LIB" "$here/physx.cpp" -I "$src/physx/physx/include" -Wl,--start-group \
    "$lib"/libPhysXExtensions_static_64.a "$lib"/libPhysX_static_64.a "$lib"/libPhysXCooking_static_64.a \
    "$lib"/libPhysXCommon_static_64.a "$lib"/libPhysXFoundation_static_64.a "$lib"/libPhysXPvdSDK_static_64.a -Wl,--end-group -lpthread -ldl
}

gcc -std=c11 -O2 -Wall -Wextra -o "$out/scenes" "$here/scenes.c" -lm -ldl
for engine in "${@:-malphas box3d jolt rapier mujoco physx}"; do
  for one in $engine; do "build_$one"; echo "$out/$one.so"; done
done
