# Native Hot-Reload & `AssetWatcher` Architecture

Malphas provides a zero-Python, strict C11 filesystem watcher and live reload subsystem in `pal/` so rebuilt shaders, asset packs and project systems wake the native workbench cleanly out of idle sleep with zero polling CPU.

## Components

| File | Role |
| :--- | :--- |
| [pal_watcher.h](../pal/pal_watcher.h) / [pal_watcher.c](../pal/pal_watcher.c) | Cross-platform C11 `MalphasAssetWatcher` (`inotify` on Linux, `ReadDirectoryChangesW` on Windows, `posix-stat` snapshot fallback on macOS/BSD), multi-directory registry, path classification, editor swap/temp filtering, and deterministic debounce/coalescing. |
| [pal_asset_reload.h](../pal/pal_asset_reload.h) | Header-only C11 `MalphasAssetReloader` wiring `MalphasAssetWatcher` into the host event loop (`epoll` on Linux), pre-flight SPIR-V and `MPAK0001` partial-write validation, and reload telemetry. |
| [vk_pipelines.c](../pal/vk_pipelines.c) / [vk_bootstrap.h](../pal/vk_bootstrap.h) | `malphas_vk_renderer_reload_shaders()` — validates required `.spv` binaries before waiting idle, destroying old pipelines, and rebuilding Vulkan 1.3 pipelines safely. |
| [pal_posix.c](../pal/pal_posix.c) | Integrates `MalphasAssetReloader` into the Linux `wake_mux_fd` `epoll` multiplexer alongside Wayland/XCB input, core `.so` hot-reload, project update sockets, and AI IPC. |
| [test_pal_watcher.c](../tests/test_pal_watcher.c) | Native ASan/UBSan test suite covering classification, temp-file filtering, multi-directory watches, burst debouncing, `epoll` wakeup, and partial-write guards. |

## Event Classification & Filtering

`malphas_watcher_classify_path()` maps filenames (case-insensitively) to portable `<stdint.h>` category constants:

- `MALPHAS_WATCH_KIND_SHADER` (`2u`): `.spv`, `.slang`
- `MALPHAS_WATCH_KIND_ASSET` (`3u`): `.mpak`, `.mscene`, `.glb`, `.gltf`, `.png`, `.ktx2`, `.hdr`, `.exr`, `.wav`, `.ogg`, `.mui`. A changed `.mui` wakes the core, but the font atlas is not read again until the host restarts.
- `MALPHAS_WATCH_KIND_SYSTEM` (`1u`): `.mojo`
- `MALPHAS_WATCH_KIND_OTHER` (`0u`): unrecognized files (ignored by reload dispatchers)

`malphas_watcher_should_ignore_name()` filters editor noise before events enter the pending queue: dotfiles (`.swp`, `.#file`), Emacs autosaves (`#file#`), backup tildes (`file~`), Vim probe files (`4913`), atomic save intermediates (`*.tmp`, `*.tmp.*`, `*.part`, `*.new`), and lock/backup suffixes (`*.bak`, `*.orig`, `*.lock`).

## Zero-CPU Idle Wake & Debouncing

On Linux, `pal_posix.c` registers `malphas_reloader_wake_fd()` (the non-blocking `inotify` descriptor) into its `epoll` wake multiplexer (`wake_mux_fd`):

1. **Idle state**: When no debounced events are pending, `malphas_reloader_idle_timeout_ms(&reloader, -1, now_ms)` returns `-1`, so the host blocks indefinitely in `poll(-1)` with zero CPU usage.
2. **Wake & drain**: Modifying a file in a watched directory wakes `epoll`. `malphas_reloader_note_wake()` drains `inotify` into the watcher's internal debounce queue so level-triggered `epoll` does not spin.
3. **Coalesced debounce window**: While rapid writes arrive within the debounce window (`MALPHAS_WATCH_DEFAULT_DEBOUNCE_MS`, 40 ms), duplicate events for the same `(watch_id, filename)` coalesce their change bitmasks (`CREATED | MODIFIED | DELETED | RENAMED`) and extend the deadline. `malphas_reloader_idle_timeout_ms()` supplies the exact remaining wait time to `poll()`.
4. **Validated reload dispatch**: Once the burst settles, `malphas_reloader_poll()` validates modified `.spv` headers (SPIR-V magic `0x07230203`, 4-byte alignment, minimum 5 words) and `.mpak` headers (`MPAK0001` magic, version 1, TOC bounds <= actual file size) before invoking `malphas_vk_renderer_reload_shaders()` or `malphas_vk_renderer_load_pak()`. Truncated or in-flight writes are safely deferred (`shader_reloads_deferred` / `pak_reloads_deferred`) without touching live GPU resources.

## Watched Directories in the Native Host

When launching the workbench (`pal_posix`), `MalphasAssetReloader` automatically registers existing directories from host flags:

- `--shaders <dir>` (default `./build/shaders`) -> `MALPHAS_WATCH_KIND_SHADER`
- `--pak <file>` / `MALPHAS_PAK` parent directory and `--resource-dir <dir>` -> `MALPHAS_WATCH_KIND_ASSET`
- `--project <root>` -> watches `<root>`, `<root>/systems` (`MALPHAS_WATCH_KIND_SYSTEM`), `<root>/scenes`, and `<root>/assets` (`MALPHAS_WATCH_KIND_ASSET`)

The macOS host watches nothing. It checks the project launcher for new systems every 12 frames and after an idle wait, and loads `--systems-lib` once. Restart it after rebuilding shaders, a pack or the core.

## What a Change Reloads

The host loads results and compiles nothing:

- A rebuilt `.spv` rebuilds the pipelines. After editing a `.slang` file, run `pixi run build-shaders`.
- A new version of the `--pak` archive replaces the loaded pack.
- Project systems reload once `malphas dev` or `pixi run project-editor` has compiled them.

- A `.glb` or `.wav` of the project that the open scene shows or plays reloads in Workbench and the Player, as described below.

A change to a scene or another source asset wakes the editor and does nothing else. Open the scene again, or bake the pack.

## Live `.glb` and `.wav` Files

The host only wakes the core, which finds the file itself: it lists the folders in use and compares the size and time of each file. Workbench does this after a wake, after a scene load or an import, and every 0.5 s while it draws. The Player does it after a wake, a new scene or a new sound. A version loads once two checks 0.1 s apart see the same file. The Console and the log then say `Reloaded assets/model.glb`.

- The new version of a `.glb` takes the slots of the last one, in a single rebuild of the mesh pool, and the old meshes and textures are freed. Objects find their nodes as when a scene opens. They follow the size and place of the node on top of what you did to them.
- The change is no step of its own in Undo. Every Undo step, checkpoint and restart shows the new version. If an object changed its size or place, the scene counts as unsaved. So does any other scene with that object that Undo or Redo opens again.
- During Play the running scene and the one behind it both change. Bodies that took their shape from the mesh are built again and keep their velocity.
- Voices of a `.wav` go on at the same second. A clip in an `.mpak` follows the pack.
- Music that plays from disk opens the new version at the same second, after a gap of two frames or more. It keeps no older version in memory, so a damaged file silences the track until the next good one. The log says `Reloaded` when it opens the file, and then names the file if it cannot be read.
- Any other damaged or half-written file is refused before anything changes. One error, such as `assets/model.glb keeps its last version`, gives the reason, and the file is not tried again until it changes. The same holds if the mesh pool cannot be rebuilt. An empty or locked file waits, and a deleted one stays live.

Known limits:

- A node that the file gains gets no object. New color factors, a new alpha mode, skins and animations are not followed.
- Children that inherit the scale of an object scale with it when its size changes in the file.
- An object whose flat mesh became a box collider keeps that box until Play starts again.
- A mesh slot that project code stores can belong to another mesh after the mesh count changes.
- The rebuild restarts the clips of skinned meshes from the scene pack.
- The old version of a `.glb` stays in the pool until exit while another file with the same bytes, or an entity without a file, shows it.
- Folders reached through a link do not reload, and `malphas playtest` uses links. A check sees the first 4096 files of a folder by name, and up to 256 files of a project, with paths of at most 63 bytes.
- The Player does not see changes in subfolders, or any on macOS. Workbench sees both while it draws.
- A file saved while its scene is still loading needs one more save.
- Music that is overwritten with another format while it plays can sound wrong until the reload.
- Each change of a sound between two sample rates other than that of the mixer (for example 44.1 and 48 kHz) leaves a filter of 8 KiB in the clip memory until Stop when no other clip uses it.

## Observers and Hooks of Project Systems

`world.observe`, `ecs_register_world_hook` and the lifecycle functions of `ecs_register_component` put addresses of the systems library into the world. In the first tick after the next build has loaded, Workbench and the Player first clear every observer, world hook and component hook of the running world, and call none of them. They then attach the hooks of the engine again, which live in the core and keep the GPU instance slots and the scene state. A build that fails changes nothing.

The systems of the new build register their callbacks themselves:

- Call `world.observe` in every tick. It does not add a callback twice, and after a reload it adds the one of the new build. `ecs_register_world_hook` replaces the hook with the same tag.
- Do not skip the call because a resource says that it was made. The resource can survive the reload and the callback does not.
- Use observers instead of lifecycle functions. A component keeps its id through a reload, and nothing can register functions for it a second time.
- Store no other address of the library in a component or an event, such as a function or a `StaticString`. It would go on pointing into the old build. Everything else in the world survives, queries and event readers in resources included, except [state that owns memory](#state-of-project-systems).

## State of Project Systems

A resource can own memory, such as a `List` or pages that its `__deinit__` frees. The world destroys it once: when another value replaces it, on Stop, on a restart, when another scene loads and on exit. A type with the `SessionState` trait moves to [the next scene of the project](WORKBENCH.md#change-the-scene) instead.

- Plain state, whose type needs no destructor, goes on in the new build if the type name and the fields are the same.
- State that owns memory, such as a type with a `List`, a `String` or a `__deinit__`, starts anew at every reload, even if its type did not change. The check of the fields does not cover what it points to, such as the elements of a `List`.
- Plain state with a raw pointer survives, and nothing checks the memory behind it. Restart Play after a change to the layout of that memory.
- Where the new build does not find the old value, its first `insert_resource` of that type destroys the old value with the code of the old build and takes its slot.
- After a rename, the old value stays until the world ends and counts as one of the 64 types that a world can hold.

The code of the old build has to be there for this, so a host closes no library that a new one replaces. Each reload leaves one more library mapped until the process ends.

On exit, the host closes the live library after the core has destroyed the world.

## Verification

Run the C11 PAL ABI audit, host compilation, and ASan/UBSan `test_pal_watcher` gate:

```bash
pixi run test-abi
```

Run the repository hygiene and documentation link gate:

```bash
pixi run test-hygiene
```
