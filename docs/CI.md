# Verifying a contribution

Run the smallest check that can fail for your change. See [Contributing](../CONTRIBUTING.md) for reproductions and review. Before merging, check the exact revision in [Actions](https://github.com/calinrus-dev/malphas/actions/workflows/ci.yml).

## Fast checks

From the repository root with Python 3.11 or later, run the following without a display, compiler or submodules.

```bash
python3 scripts/check_hygiene.py
python3 scripts/check_invariants.py
python3 -m unittest discover -s tests -p 'test_contribution*.py'
python3 -m unittest discover -s tests -p test_hygiene_metrics.py
python3 -m unittest discover -s tests -p test_check_invariants.py
python3 -m unittest discover -s tests -p test_new_project.py
python3 -m unittest discover -s tests -p test_malphas_mcp.py
python3 -m unittest discover -s tests -p test_win64_zip.py
python3 -m unittest discover -s tests -p test_build_tools.py
python3 -m unittest discover -s tests -p test_compare_traces.py
python3 -m unittest discover -s tests -p test_native_core_launch.py
python3 -m unittest discover -s tests -p test_malphas_cli.py
python3 -m unittest discover -s tests -p test_playtest_runner.py
python3 -m unittest discover -s tests -p test_mutation_check.py
python3 scripts/update_status_charts.py --check
python3 -m unittest discover -s tests -p test_status_charts.py
python3 scripts/repo_footprint.py --check
python3 -m unittest discover -s tests -p test_repo_footprint.py
python3 scripts/audit_engine.py --check
python3 -m unittest discover -s tests -p test_audit_engine.py
python3 -m unittest discover -s tests -p test_preflight.py
```

Hygiene checks source budgets, import direction, freestanding code, names and documentation, and prints non-blocking code line and density metrics by module/area (`[6/6]`; pass `--metrics-json <path>` for machine-readable JSON). Run `python3 scripts/check_docs.py` to isolate a documentation failure. Fix the file and line in the diagnostic and rerun. In a configured checkout `pixi run test-contributions` runs the contribution tests alone.

[check_invariants.py](../scripts/check_invariants.py) compares hot-reload and C ABI layouts with the merge base of `origin/main` (CI passes `--base HEAD^1`) and requires a new schema hash or `MALPHAS_ABI_VERSION` when one changes. It also rejects a stack local passed as an untracked Mojo pointer, directly or through an alias, and read on a path without `keep`, a PAL CPU count that ignores affinity, and a package outside the core list. When an export of `packages/*/__init__.mojo` or a declaration in the C SDK headers is removed or changed, it requires a note under `docs/migration.d/`; the [API policy](API_POLICY.md) defines what counts. Every `tests/test_*.mojo` must be named by a task in `pixi.toml`, a script, a workflow, a Python test or `tests/test_workbench.mojo`. The version constants of the tools, `docs/maturity.json` and the archive names in the guides must match `version` in `pixi.toml`. Its allowlists hold sites that predate the rules, and a stale entry fails the check.

`REACH-001` asks for a product behind every public function, type, and live-struct method in `packages/`, `modules/` and `runtime/`. [symbol_reach.py](../scripts/symbol_reach.py) follows references from the exports of the Player, Workbench and the SDK, from the `tick` of each project under `samples/` and `examples/` (`malphas.project`), and from the starter templates in `scripts/new_project.py`. An import, a re-export, a test or a bench does not count. A console sample program that CI runs counts only as a demo consumer and must be listed under a `demo:<owner>` entry in [reach_exceptions.json](../scripts/reach_exceptions.json) rather than as product reachability. Struct methods are tracked individually as `Struct.method` on product-live structs (alive when special `__x__`, declared by a trait, or referenced via `.method` from a live body). Run `python3 scripts/symbol_reach.py --why <path:symbol>` to print the shortest reference chain from an entry point. `REACH-002` checks that every header under `pal/` is transitively included by a product PAL source rather than only by `tests/`. `RAW-001` enforces per-file ratchet budgets on `.raw()` and `.raw_mut()` calls in `samples/`, `examples/`, and `scripts/new_project.py`. An `unowned:` entry fails the check. A symbol that waits for its consumer goes in [reach_exceptions.json](../scripts/reach_exceptions.json) under the task that will use it, with a reason and the release in which the entry starts to fail. The change that uses or deletes the symbol also removes it there.

The [offline checker](../scripts/check_docs.py) reads root Markdown and guides under `docs/`, `bench/`, `sdk/` and `.github/`. It checks local destinations, ATX heading fragments, HTML anchors and simple `pixi run` examples in inline code and shell blocks. It skips external URLs, absent submodule contents, generated benchmark caches and commands for another manifest. It never runs examples. Follow the edited instructions yourself, including the first recovery step. Initialize submodules before checking links into their contents.

To see whether a test covers the lines you changed, commit them and run the mutation check with that test. It is not a CI gate.

```bash
python3 scripts/mutation_check.py --base origin/main \
  --test-cmd "python3 -m unittest discover -s tests -p test_pack_project.py"
```

It changes up to ten added lines, one at a time, in temporary clones of `HEAD` and prints the `file:line` of each change the test misses. Some survivors are equivalent code. `--min-kill-rate 80` turns the result into an exit code; mutants that do not fit in `--budget`, or whose run something else ends with SIGKILL, count against it. Submodules and `.pixi` are linked into the clones, so do not pass a command that writes to them.

## Which checks should run?

[CI](../.github/workflows/ci.yml) checks a PR on open, push, reopen and transition to ready for review. A newer run on the same PR cancels superseded work. Pushes to `main` always run the full suite.

- **Contribution checks** verifies that the [GitHub test merge](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#pull_request) matches the run SHA and its second parent matches the proposed commit. It compares the merge with its first parent, checks added whitespace, runs `scripts/check_pr_text.py --ci` on PR titles, bodies, commits, and diff comments, and runs the fast checks. The change set includes deleted paths and both sides of renames. [PR text hygiene](../.github/workflows/pr-hygiene.yml) also runs `scripts/check_pr_text.py --ci` on PR edits (`edited`) without re-running full builds.
- **Documentation only** means every change is a Markdown file under `docs/` or `bench/`, or one of `CONTRIBUTING.md`, `AGENTS.md`, `SECURITY.md` and `.github/PULL_REQUEST_TEMPLATE.md`. Expect four skipped build jobs.
- **Gates only** (`gates`) means every change is in the documentation set above or in the closed gate allowlist in [check_ci.py](../scripts/check_ci.py) (`scripts/check_docs.py`, `scripts/check_hygiene.py`, `scripts/check_invariants.py`, `scripts/check_pr_text.py`, `scripts/api_surface.py`, `scripts/audit_engine.py`, `scripts/audit_baseline.json`, `scripts/symbol_reach.py`, `scripts/repo_footprint.py`, `scripts/update_status_charts.py`, `scripts/mutation_check.py`, `scripts/reach_exceptions.json`, `docs/maturity.json`, `docs/assets/repo_footprint.svg`, `README.md`, `CHANGELOG.md`, and their unit tests), all verified directly by **Contribution checks**. Expect four skipped build jobs and no Lavapipe run. Changing `scripts/check_ci.py`, `sdk/README.md`, a workflow, or any engine source requires the full suite.

A `feat`, `fix` or `perf` PR that changes product files must have one `Oracle: <command>` line in its description, or `Oracle: none (<reason>)` when no behavior changes, as in a deletion. [preflight.py](../scripts/preflight.py) accepts `python3 -m unittest tests/test_<name>.py`, `mojo run [-O<n>] [--Werror] [-I <dir>] tests/test_<name>.mojo`, `pixi run --frozen <task>` and a closed list of scripts. It runs the command three times. The clean base must pass, the base with the tests of the PR must fail, and `HEAD` must pass with at least one test run and without skipping the test that failed. A missing module, tool or submodule on the base is not a failing test. A test that does not compile there counts only if the compiler names something the PR adds. If the PR changes no test, the clean base itself must fail. Commands that need only Python run in **Contribution checks**, the rest in `pr-oracle`.

Try it on a committed branch. The base goes to `build/oracle/` with its own submodule commits and the Pixi environment of the checkout, and is deleted at the end.

```bash
python3 scripts/preflight.py --base origin/main --oracle-only --oracle "python3 -m unittest tests/test_preflight.py"
```

[audit_engine.py](../scripts/audit_engine.py) tracks monotonic strictness metrics against [audit_baseline.json](../scripts/audit_baseline.json) and enforces `CATH-001` (rejecting diffs that add more than 40 product lines to a pillar where quality `Q` exceeds reach `R` by 4.0 points or more without raising `R`). [Daily Self-Audit](../.github/workflows/self-audit.yml) runs the audit and inspects `nightly-o3.yml`, `macos.yml`, and `visual-ci.yml` on `main`.
- **Revision check** requires the live destination branch to point at the first parent that was tested. It also checks the PR head and destination name. The event can record an older base after another merge. The Actions summary shows the tested commits, any difference from the recorded base, each job result and the run link. A cancelled run can lack a final report. Missing evidence is a reason to wait.

| Full-suite job ID | What it establishes |
| --- | --- |
| `pr-oracle` | The oracle of the PR when it needs a compiler, submodules or built products. Skipped otherwise, in any scope |
| `verify-abi-and-gates` | Linux C gates, Android SPIR-V tests and an NDK ARM64 cross-build |
| `verify-mojo-tests` | `test-tools`, `test-engine` and `test-standalone`, the three shards of `pixi run test`, on separate machines |
| `verify-mojo-shaders-and-dist` | Locked environment, distribution tasks, installed SDK, Android link, Player symbol isolation and restart |
| `verify-win64-pal` | Native MSVC PAL, Win32 PAL loader/bench gates, and complete extracted Win64 Player archive (`malphas_core.dll`, `.spv` shaders, `showcase.mpak`, and `run-player.bat --check-player`) |

Hosted macOS runners are not always assigned, so no pull request waits for one. A [separate workflow](../.github/workflows/macos.yml) builds the Cocoa and MoltenVK PAL and runs the C gates on pushes to `main`, every night and on demand. On a Mac, run `python3 scripts/verify_abi.py --compile-pal`.

For local Linux verification, initialize recursive submodules, run `pixi install --locked`, then `pixi run --frozen test`, `pixi run --frozen dist` and `pixi run --frozen package-sdk` in order. They share build paths. A cross-build still needs a device run for any hardware claim.

After core shutdown, the POSIX and Win32 hosts print `LEAK PAL PAGES` if any page is still allocated. With `MALPHAS_STRICT=1` they also exit with code 6, so every host run doubles as a leak test. Visual CI sets it for the whole job.

## Inspect the candidate

From an upstream clone in Bash, enter the open PR number and follow the run link from the checks.

```bash
read -r -p "Open PR number: " pr
gh pr view "$pr" --json headRefOid,baseRefName,baseRefOid
base=$(gh pr view "$pr" --json baseRefName --jq .baseRefName)
git ls-remote --refs origin "refs/heads/$base"
gh pr checks "$pr"
```

Compare the head, destination name and commit returned by `git ls-remote` with the run event and summary. If the branch is missing or its tip differs from the tested base, refresh the PR and run CI again. The synthetic merge commit differs from the contributor’s commit. Every required job must succeed, with explicit skips allowed only in the documentation case above.

After retargeting a draft, refresh it against the destination and trigger fresh checks by pushing the updated branch or marking it ready. Editing the PR description alone does not refresh CI. Repeat the comparison immediately before merging. Branch protection is configured separately.

| What you see | Next check |
| --- | --- |
| A platform job was cancelled before its first step | Confirm that the head and destination still match the run. [One automatic retry](../.github/workflows/retry-unassigned.yml) runs first. If it is cancelled again, retry the job and check the dependent revision result. |
| A test or build step failed | Read the first failing step. Reproduce its command on the tested revision with the same compiler and flags. Record any difference before changing the code. |
| The run was superseded or its base moved | Find the run for the current pair of commits. Rerunning an old event cannot validate a different revision. |
| A follow-up passed on a working branch | Verify that its changes reached the parent. Run checks on the combined change against the intended destination. |

When changing job IDs, update the workflow dependencies, [required results](../scripts/check_ci.py), [tests](../tests/test_contribution_ci.py) and this table together.
