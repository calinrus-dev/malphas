# Start Malphas Workbench on Linux

Use a Linux x86-64 desktop with a CPU that has AVX2, FMA and BMI2 (`x86-64-v3`), a Vulkan 1.3 driver and Wayland or X11. Have Git, Python 3.11 or later and [Pixi](https://pixi.sh/) on your `PATH`. The [setup script](../scripts/setup_workbench.py) uses the Python standard library. The first build needs network access to fetch the pinned submodules and the Pixi environment. It installs no global tools.

## Start a project

Run these commands from a directory where you can create both the engine checkout and a project. The example creates `My Game` beside the engine. Keeping the game outside the clone avoids untracked files that block [engine updates](UPDATE.md). If the folder exists, choose another name or [reopen it](#choose-a-different-starting-point).

```bash
git clone https://github.com/calinrus-dev/malphas.git
cd malphas
python3 scripts/setup_workbench.py --new "../My Game"
```

Setup initializes missing Git submodules recursively, runs `pixi install --locked` and builds the shaders, editor core and Linux host. The host build also runs native checks. After the build succeeds, setup creates a project from [the template](../examples/project/) and launches Workbench with the built-in meshes.

Look for `main.mscene` in the status bar and wait until **Compiling systems** becomes **Systems ready**. Press **Play** to spin the orange cube. Use WASD to move the green sphere. **Stop** returns to the authored scene. Save changes before closing the window. To check for new starter systems, open [Update in Workbench](WORKBENCH_UPDATE.md).

## Choose a different starting point

Run one command from the engine root. Project paths are relative to the directory you run the command from. Only pass trusted projects to `--project`. Workbench compiles their Mojo systems and loads native code into the editor process.

| Goal | Command |
| --- | --- |
| Preview the plan without installing, building or writing files | `python3 scripts/setup_workbench.py --check` |
| Open Workbench without a project | `python3 scripts/setup_workbench.py` |
| Reopen the project with its systems | `python3 scripts/setup_workbench.py --project "../My Game"` |
| Prepare the checkout without opening a window | `python3 scripts/setup_workbench.py --no-launch` |

Without a project, Workbench shows a built-in scene. Press **Ctrl+N** for a blank scene with a single root, or use **File > Open Project** to load a folder in **Data only** mode. See the [Workbench guide](WORKBENCH.md) for scene names, saving, playback and recovery.

Combine `--check` or `--no-launch` with `--new` or `--project`. A check inspects local prerequisites and prints the commands. It does not test the network, resolve packages or probe the GPU. With `--no-launch --new`, a successful build still creates the project. Relaunch with `--project` to compile its systems. If you also specify `--check`, setup only prints the plan.

## Try a pull request in isolation

First review the changed files, including scripts, submodules and project systems. Use a separate clone to keep the test away from your project and existing build outputs. A clone does not sandbox code. Only execute code you trust, including setup itself.

From the pull request, copy the number and the **full commit SHA of its latest head**. Run the following in Bash. Keep the same shell for both blocks.

```bash
read -rp "Pull request number " pr
review=$(mktemp -d) &&
  git clone --no-checkout https://github.com/calinrus-dev/malphas.git "$review/engine" &&
  cd "$review/engine" &&
  git fetch origin "refs/pull/$pr/head" &&
  git rev-parse FETCH_HEAD
```

Compare the printed SHA with the one you reviewed. If they differ, stop and review the new head. Once they match, check out that commit and review the plan.

```bash
git switch --detach FETCH_HEAD && git rev-parse HEAD &&
if test -f scripts/setup_workbench.py; then
    python3 scripts/setup_workbench.py --check --new "$review/Review Game"
else
    echo "Use the instructions in this revision's README.md."
fi
```

For a trusted head with a successful setup check, run `python3 scripts/setup_workbench.py --new "$review/Review Game"`. The project lives alongside the clone in the temporary directory. Save work you want to keep elsewhere. Follow the PR's reproduction steps and report the tested SHA, platform, expected and actual result. See [Contributing](../CONTRIBUTING.md) for focused checks.

## Recover and retry

| Symptom | Next step |
| --- | --- |
| Missing Git, Pixi or lockfile | Check `git --version` and `pixi --version` in the same terminal. Use a Git clone with the committed `pixi.lock`. |
| Local dependency changes or an occupied submodule folder | Inspect `git status --ignore-submodules=none` and `git submodule status --recursive`. Preserve any local work. For a different revision, a fresh clone keeps your existing checkout intact. |
| A download or build stopped | Read the first error under the last printed command. Fix that cause and rerun setup. It reuses existing downloads. If the lockfile disagrees with the manifest, check that both came from the same commit. |
| Destination already exists | Choose another name or use `--project` with a trusted folder containing `malphas.project`. This also applies if the first launch failed after project creation. Keep the absolute path within 240 bytes. |
| No window opens | The host prints an `error:` line with the reason and exits with code 3. Use a desktop terminal with a working Vulkan driver. On a headless machine use `--no-launch` to build only. A successful host build does not verify presentation. |
| **Systems failed** | Check the terminal and Workbench Console for the first Mojo compiler or loader error. Correct the project's systems and reopen with `--project`. |
