# Getting Started with Malphas

Get from download to a running Malphas project in two minutes — no Pixi required for prebuilt release bundles, and one unified `malphas` CLI whether you install a release archive or work from a source checkout.

## 1. Two-Minute Zero-Pixi Install

Every x86-64 build of the engine cores, prebuilt or from source, targets `x86-64-v3`, so the CPU needs AVX2, FMA and BMI2. `malphas doctor` does not check for them.

### Linux x86-64

Download `malphas-0.10.0-linux-x86_64.tar.gz` from the [releases](https://github.com/calinrus-dev/malphas/releases), extract it into a new directory and run the POSIX installer. There is no prebuilt macOS archive.

```bash
mkdir malphas-0.10.0
tar -xzf malphas-0.10.0-linux-x86_64.tar.gz -C malphas-0.10.0 --strip-components=1
cd malphas-0.10.0
./install.sh
```

`install.sh` installs the relocatable bundle into `${PREFIX:-$HOME/.local}/lib/malphas` and links `malphas`, `malphas-editor`, `malphas-player`, `malphas-baker`, and `malphas-ctl` into `${PREFIX:-$HOME/.local}/bin`.

```bash
# Custom install prefix
./install.sh --prefix "$HOME/.local"

# Uninstall cleanly without touching unrelated binaries
./install.sh --uninstall --prefix "$HOME/.local"
```

If `~/.local/bin` is not yet on your `PATH`, add:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

### Windows (x64)

There is no prebuilt Windows download. From a source checkout, [build the Win64 Player ZIP](../README.md#reference-details), then run [scripts/install.ps1](../scripts/install.ps1) in PowerShell:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 `
  -ZipPath .\dist\malphas-player-0.11.0-win64-x86_64.zip -AddToPath
```

To uninstall:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -Uninstall
```

### From a Source Checkout (Contributors & Engine Developers)

If you are building from Git, see [Setup from a Clone](SETUP.md) or run:

```bash
git clone --recurse-submodules https://github.com/calinrus-dev/malphas.git
cd malphas
pixi install --locked
pixi run build-shaders
pixi run build-pal
pixi run build-editor
pixi run build-player
python3 scripts/malphas_cli.py doctor
```

A checkout installs no `malphas` command. Use `python3 scripts/malphas_cli.py` wherever this guide says `malphas`.

---

## 2. Verify Your Environment (`malphas doctor`)

Run `malphas doctor` to inspect your OS/architecture, Vulkan loader and ICDs (hardware GPUs and Mesa Lavapipe), compiled SPIR-V shaders, host PAL/core binaries, and optional Mojo/C11 toolchains:

```bash
malphas doctor
```

For CI scripts or automated tooling, emit machine-readable JSON:

```bash
malphas doctor --json
```

`malphas doctor` prints green (`[OK]`), yellow (`[WARN]`), and red (`[FAIL]`) diagnostics with actionable hints and never crashes when optional tools are absent.

---

## 3. Create a Project (`malphas new`)

Scaffold a ready-to-run external project outside the engine directory:

```bash
malphas new ~/games/my-game
```

Choose from two starter templates via `--template`:

| Template | Command | Best for |
| --- | --- | --- |
| `blank` (default) | `malphas new my-game --template blank` | Minimal `malphas.project` + `main.mscene` + basic spin/move systems |
| `third-person` | `malphas new my-game --template third-person` | Kinematic character controller with wall collision, sprint and jump, plus a spring-arm camera, as in the [playable slice](../samples/README.md) |

---

## 4. Develop and Play (`malphas dev` & `malphas play`)

Go to the project, open it in **Malphas Workbench** (editor) or run it in **Malphas Player** (zero-editor runtime):

```bash
cd ~/games/my-game
malphas dev      # opens at once, builds the systems and builds them again after every save
malphas play     # builds the systems if something changed, then runs the game
malphas build    # only builds
malphas check    # builds, loads the first scene and runs one tick without a window
malphas test     # runs tests/test_*.mojo without a host
malphas playtest walk.json    # builds, then runs a scripted playtest without a window
```

Each command also takes the project folder, as in `malphas play ~/games/my-game`. `malphas dev --demo` and `malphas play --demo` open the Sanctum showcase. Both pass other options on to the host, as in `malphas play --headless-render --max-frames 60`.

The systems compile against the engine sources, which release archives ship from `v0.3.0`. There, all these commands and `malphas pack` need the exact Mojo version in `mojo_version` of `manifest.json`: they use `mojo` from `PATH`, or let [Pixi](https://pixi.sh/) install the pinned one, and stop with both versions in the error if they differ. Without `mojo` and Pixi, the error names the version to install. `malphas dev` still opens the scene then, and shows the error in the Console. From a release it keeps the layout of Workbench in the `.malphas` folder of the project, lists recent projects per project in `.malphas-recent`, and has no [Update panel](WORKBENCH_UPDATE.md). `malphas playtest` needs Linux. To use a [source checkout](SETUP.md) instead, build its PAL, shaders and cores and set `MALPHAS_HOME` to it.

A build error names the file and line in the project, in the terminal and in the Console of Workbench. `malphas play`, `build` and `check` keep the last four libraries in `.malphas/systems`, one for each version of the project, the engine and the compiler. `build --json` and `check --json` print the result for tools:

```json
{"schema": 1, "ok": false, "generation": 5, "compile_s": 3.9, "diagnostics": [
  {"file": "systems/gameplay.mojo", "line": 51, "col": 18, "level": "error", "text": "use of unknown declaration 'yawn'"}]}
```

`generation` counts the libraries built for the project, and stays at the last good one after an error. `compile_s` is 0 when nothing had to be compiled. `file` is empty for a problem outside the sources, such as a missing scene.

See the [Workbench guide](WORKBENCH.md) for scene authoring, live Play/Stop iteration, [playtest scripts](WORKBENCH.md#test-a-project-with-a-script), and IPC automation.

### Write systems

`tick` in `systems/gameplay.mojo` runs 60 times per second at any frame rate, so `dt` is always 1/60 s. These calls of `sim_runtime` take the `Entity` that `find_role` returns, and positions and angles are relative to the parent:

| Call | Effect |
| --- | --- |
| `find_role(world, "move")` | The object bound to a role of the scene, or `None`. With `starter` and `mesh`, an object by index stands in until the scene binds one. |
| `get_position(world, entity)`, `set_position(world, entity, at)`, `translate(world, entity, delta)` | Read, set or shift the position. |
| `rotate_y(world, entity, radians)`, `set_yaw(world, entity, radians)` | Turn about Y, and stand upright at an angle. |
| `set_scale(world, entity, scale)` | Set the size along each axis. |
| `sim_spawn(world, "foe", at, yaw)` | [Copy the object](WORKBENCH.md#create-objects-while-the-game-runs) bound to a role, or return `None`. |

`World` keeps the rest: `world.insert(entity, component)`, `world.despawn(entity)`, and state between ticks with `world.insert_resource(state)` and `world.resource[State]()`. The state can own memory, such as a `List`. A system that changes it and the world takes it out with `world.take_resource[State]()` and puts it back with `world.insert_resource(state^)`, which returns `False` without memory or with 64 other types in the world. A restart clears that state. A [change of scene](WORKBENCH.md#change-the-scene) also does, unless `State` has the `SessionState` trait. So does a live reload that changes the fields of `State`, and every live reload if `State` owns memory.

```mojo
from ecs import World
from input import InputActionMap
from sim_runtime import find_role, rotate_y


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    var door = find_role(world, "door")
    if door:
        rotate_y(world, door.value(), 0.5 * dt)
```

### Test systems

`malphas test` compiles and runs each `tests/test_*.mojo` in name order, from the project folder. New projects start with `test_gameplay.mojo` there, which runs `tick` over a small world. A test imports the systems folder by its name, as in `from systems import tick`, and any engine module, but no other folder of the project.

```bash
malphas test                      # every test at -O3 for the host CPU
malphas test --only gameplay      # only tests/test_gameplay.mojo
malphas test --profile debug      # at -O1
malphas test --json
```

The exit code is 0 if all tests pass, 1 if one fails or does not compile, if there are none or if Mojo is missing or of another version, and 2 for wrong arguments. `--json` prints the same kind of diagnostics as `build --json`, one list per test. The output of the tests goes to stderr:

```json
{"schema": 1, "ok": true, "passed": 1, "failed": 0, "tests": [
  {"file": "tests/test_gameplay.mojo", "ok": true, "seconds": 9.5, "diagnostics": []}]}
```

---

## 5. Package for Distribution (`malphas pack`)

Build a verified, zero-editor standalone Player bundle from your project. It needs `llvm-nm` or `nm` on `PATH` to check the bundle for editor code:

```bash
# Fast debug bundle (loose assets, O1 systems)
malphas pack ~/games/my-game --profile debug --out ~/games/my-game/dist/debug

# Shipping release bundle (assets in a compressed MPAK archive, O3 systems, SHA256SUMS)
malphas pack ~/games/my-game --profile release --out ~/games/my-game/dist/release

# The same bundle in one file, under a top folder named game
malphas pack ~/games/my-game -o game.tar.gz
```

Inside the project folder, `malphas pack` alone writes the release bundle to `dist/<project>-release`.

In a source checkout, build the PAL, shaders and Player first, and run `pixi run --frozen python3 scripts/malphas_cli.py pack` with the same arguments.

`--out` must be a new or empty directory, or an earlier bundle, which is replaced. A name that ends in `.tar.gz`, or in `.zip` with `--target win64`, writes an archive and replaces an earlier file only after the new bundle passes its checks. Other archive suffixes are an error. `v0.6.0` and earlier write a directory with that name instead, which `malphas pack` does not delete.

`malphas pack` validates `malphas.project`, verifies zero editor leakage, writes `manifest.json`, `MANIFEST.txt`, and `SHA256SUMS`, and verifies archive integrity before returning. To ship your own scene pack, add `pak=level` to `malphas.project` and put `level.mpak` in the assets folder ([manifest fields](WORKBENCH.md#project-files-and-startup-order)). The Player opens that pack, other packs and WAV files where they are, and never unpacks the archive with the other assets.

When a packed game draws, its host logs `WORKBENCH LIVE` at the start and `WORKBENCH EXIT` at the end, although the bundle has no editor code. The Player and Workbench share the host, and the benchmarks read those two lines.

The launcher creates a folder for saved games outside the bundle, so an installed game can be read-only. Set `MALPHAS_SAVE_DIR` to choose another one. `<project>` is the project folder name, with `_` and two hex digits for each byte that is not a letter, a digit, a space or one of `.-~`. The launcher also escapes the first letter of a Windows device name such as `con` and a dot or space at the end, and shortens a name of more than 64 characters to its start and a hash.

| System | Default folder |
| --- | --- |
| Linux | `${XDG_DATA_HOME:-~/.local/share}/malphas/<project>/saves`, without a relative `XDG_DATA_HOME` |
| macOS | `~/Library/Application Support/malphas/<project>/saves` |
| Windows | `%LOCALAPPDATA%\malphas\<project>\saves` |

### Windows bundles

`--target win64` packs the same project for Windows x64, by default into `dist/<project>-<profile>-win64`:

```bash
malphas pack ~/games/my-game --target win64 --out ~/games/my-game/dist/win64
```

Copy the folder to Windows and start `bin\malphas-project-player.bat`. The command cross-compiles the systems from Linux with Mojo, `clang` 23 or later and `lld-link` on `PATH`. It also needs two files that it does not build:

| File | In a checkout, below `build/` | In an extracted release, below `share/malphas/cross/` |
| --- | --- | --- |
| Windows host, which only MSVC on Windows builds | `verify/pal_win32.exe` | `pal_win32.exe` |
| Player core, from `pixi run build-win64-player` | `win64-player/malphas_core.dll` | `malphas_core_win64_player.dll` |

The Linux archive has the two Windows cores in that folder, the Player one and `malphas_core_win64_editor.dll`, but no Windows host. `cross_artifacts` in `manifest.json` lists what an archive holds. Copy `pal_win32.exe` into the folder from the `malphas-player-<version>-win64-x86_64.zip` of the same release, or build it on Windows from the same tag with `python3 scripts/verify_abi.py --compile-pal`. Instead of copying it, you can pass `--build-dir` with a folder that has the two paths of the checkout column and `shaders/`. The host and the core must come from the same revision.

The systems link without a C runtime, so any runtime or libm symbol that the freestanding shim does not provide fails to link for Windows. Examples are heap allocation, which `List`, `Dict` and `String` use, and `tan`. CI checks the core of a packed project on Windows, not its systems, and nobody has played one on a Windows GPU yet.

---

## 6. External-Repository Consumption

Keep your game in its own Git repository and reference Malphas via `MALPHAS_HOME` — no engine vendoring required:

```bash
# Point to an installed release bundle (or a local Malphas checkout)
export MALPHAS_HOME="$HOME/.local/lib/malphas"

# Scaffold an external repo
malphas new ~/projects/my-game --template third-person
cd ~/projects/my-game

# Check runtime & Vulkan readiness
malphas doctor

# Import precompiled standalone Mojo packages (.mojoc)
mojo run -I "$MALPHAS_HOME/packages" -I systems my_entry.mojo
```

For C11, Python, or Rust host integration against the installed engine headers and libraries:

```bash
export PKG_CONFIG_PATH="$MALPHAS_HOME/lib/pkgconfig"
pkg-config --cflags malphas-abi
```

See [the C11 SDK guide](../sdk/README.md) for standalone `malphas_ecs` and `malphas_physics` usage, and [README.md](../README.md) for the full platform matrix and repository layout.
