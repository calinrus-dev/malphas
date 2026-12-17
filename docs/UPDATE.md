# Update Malphas Engine

Run from the root of a Git clone. Check the engine first. After rebuilding it, [compare each game with the installed template](PROJECT_UPDATES.md). Keep your games in separate directories outside the engine clone. Commit or copy work you want to keep.

## Find a release

```bash
pixi run --frozen update
```

With just Git and Python 3.11 or later, use `python3 scripts/update.py` with the same arguments. This route also works before installing Pixi. The default check looks up the [latest published release](https://docs.github.com/en/rest/releases/releases#get-the-latest-release) and resolves its tag against [the upstream repository](https://github.com/calinrus-dev/malphas-engine/releases). It leaves the checkout and Git references alone. It never uploads game files.

| Result | Next step |
| --- | --- |
| `CURRENT` | This commit already contains the release. A development checkout can be ahead of it. |
| `AVAILABLE` | Compare the revisions and read the release notes. The final history and dependency checks happen during application. |
| `MANUAL` | Read the warning. Keep a PR, a fork with local changes or a detached test checkout intact. Use a separate updatable clone. |
| `UPDATED` | Rebuild, reopen a project and verify Play and Stop. |
| `ERROR` | Check the network and Git diagnostics. Offline operation and service errors do not establish that the engine is current. |

A missing stable release leaves the engine unchanged. To follow development explicitly, use `pixi run --frozen update --channel main`. Repeat with `--channel main --apply` only when you want that branch. Neither channel publishes a release or changes your remotes.

## Apply and verify

Save your work, close Workbench and stop builds in this checkout. Only a clean local `main` can advance automatically. Check `git status --short --ignore-submodules=none` first. Untracked files, modified submodules and unfinished Git operations can block an update. The updater fetches the selected revision, checks for a moving target, verifies ancestry, fast-forwards and synchronizes pinned submodules. It never resets or stashes work. An upstream change to `.gitmodules` requires manual review.

```bash
python3 scripts/update.py --apply
git status --short --ignore-submodules=none
git submodule status --recursive
```

Continue after `UPDATED` or `CURRENT` and a clean checkout. Use the environment and build instructions shipped with the new revision. For this Linux checkout, run the following in sequence.

```bash
pixi install --locked
pixi run --frozen update --project "../My Game"
```

Read [project updates and recovery](PROJECT_UPDATES.md) before applying changes to the game. To rebuild and open a trusted project, run `pixi run --frozen project-editor "../My Game"`. A manual step in a release note, such as a toolchain or data conversion, still needs a person.

If a submodule download fails after the fast-forward, the new engine commit remains checked out. Inspect local changes before running `git submodule update --init --recursive` again. Verify every dependency before rebuilding. To compare with the previous version, check out the earlier commit in a separate clone and use a copy of the game.

## Automation and publishing

Add `--json` to read `status`, `changes` and `warnings`. JSON status names are lowercase. A successful engine lookup includes `current`, `latest` and the resolved `target` when available. A completed project write includes its `backup` path.

- A preview can return `manual` with exit code 0. Check `status` before proceeding.
- `error` and a blocked `--apply` return exit code 1. A failure during submodule setup can leave the engine itself updated.
- With `MALPHAS_OFFLINE=1`, the engine CLI returns `error` without making a network request. Workbench shows `offline`. Project comparisons still work locally.

Maintainers should publish a stable GitHub Release from a tested commit with an `X.Y.Z` or `vX.Y.Z` tag. Keep the tag fixed. List required manual steps, supported schema, environment changes and recovery instructions. Check from an older clean clone, update once and repeat the check. Test a customized project separately. A commit to `main` alone does not publish a stable update.
