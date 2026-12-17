# Contributing to Malphas Engine

You can help with a failing example, a clearer instruction, a test, a capture from a device we lack, a review or a patch. Pick one result a second person can check.

[Find an open task](#find-an-open-task) · [Use a fork](#send-a-change-from-a-fork) · [Choose a check](#choose-a-check) · [Write the PR](#write-the-pr) · [Using an agent](#using-an-agent)

## Find an open task

| What you can do | Where to start | Useful first result |
| --- | --- | --- |
| Read or translate a problem into steps | [Open issues](https://github.com/calinrus-dev/malphas-engine/issues) and [documentation reports](https://github.com/calinrus-dev/malphas-engine/issues/new/choose) | The first unclear step, your working directory and what you expected to see. |
| Implement a missing behavior | [Drafts marked “Implementation pending”](https://github.com/calinrus-dev/malphas-engine/pulls?q=is%3Apr+is%3Aopen+draft%3Atrue+in%3Abody+%22Implementation+pending%22) | One failing case from the proposed acceptance checks. |
| Reproduce or review a change | [Open PRs](https://github.com/calinrus-dev/malphas-engine/pulls?q=is%3Apr+is%3Aopen) | The tested commit, platform and actual result. A negative result is useful too. |
| Report a new problem | [Search first](https://github.com/calinrus-dev/malphas-engine/issues?q=is%3Aissue), then [open a report](https://github.com/calinrus-dev/malphas-engine/issues/new/choose) | A small input, one command or click sequence and the observed difference. For private reports follow [SECURITY.md](SECURITY.md). |

**A draft can be a specification or working code.** Read the description, Files changed, recent comments, linked PRs and assignees. A file under `bench/checks/` describes an observable contract. Look for an implementation and a regression test before assuming that work is available.

For example, [buffered input](https://github.com/calinrus-dev/malphas-engine/pull/153) asks whether two consumers can spend the same press. One useful contribution is a test where the first read succeeds, the second fails and the ordinary pressed flag remains visible. [Wide colliders](https://github.com/calinrus-dev/malphas-engine/pull/144) illustrates a different task. Review the implementation by changing the grid size or swapping the order in which bodies are created.

### Coordinate in the existing thread

1. Search both open and closed PRs by symbol or symptom. Check the latest commit before writing a patch. A reproduction or a review needs no reservation.
2. For implementation work, leave one short comment on the existing PR or issue. Name the case, files and check. If another person owns the same slice, offer a complementary case or agree a split before editing shared code.
3. Keep the latest handoff in that thread. When you pause, link the branch or commit, say which check passed or failed, and leave the next concrete step. If you stop, release the task there. Avoid parallel tracking issues.

> I can cover the second read in `consume_buffered`. I’ll start in `tests/test_input_standalone.mojo`. Is anyone changing the same input path?

### Pick the destination

| Situation | Start from | Where the change goes |
| --- | --- | --- |
| You own the draft branch or agreed to share it | Latest draft head | Push a normal commit to that branch. The existing PR updates. |
| You have a fork and the draft branch belongs to this project | Latest draft head | Agree on a small follow-up PR targeting that **head branch**. Link the parent in its description. |
| The draft lives on another contributor’s fork | Their current head | Coordinate with that owner. Offer a branch or patch, or target their branch in their fork by agreement. |
| New independent work | Current `main` | One focused PR to `main` when a slot is available. |

Keep at most **three open PRs per base branch**, including drafts. Count against the actual destination. If it is full, work on your branch and share the commit in the thread. A `queue/` branch groups planning drafts. Never merge that branch into `main`. A maintainer refreshes and retargets the parent PR when it is ready for integration.

## Send a change from a fork

[Fork the project on GitHub](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/proposing-changes-to-your-work-with-pull-requests/creating-a-pull-request-from-a-fork). Replace `YOUR-LOGIN` with your account. In this example `origin` is your fork and `upstream` is this project. For an existing clone, check `git remote` before reusing its remotes. The commands below use Bash, Git and an authenticated GitHub CLI.

```bash
repo=calinrus-dev/malphas-engine
git clone https://github.com/YOUR-LOGIN/malphas-engine.git
cd malphas-engine
git remote add upstream https://github.com/calinrus-dev/malphas-engine.git
git fetch upstream main
```

Choose **one** starting point.

**Independent change.** Choose a descriptive branch name.

```bash
target=main
git switch -c fix/short-description upstream/main
```

**Agreed follow-up to a project-owned draft.** Replace `153` with the parent number. Check that the PR is open, its head belongs to this project and `FETCH_HEAD` matches `headRefOid`. Inspect the files before running any code.

```bash
pr=153
gh pr view "$pr" -R "$repo" --json state,isDraft,headRepositoryOwner,headRefName,headRefOid,baseRefName,files
git fetch upstream "refs/pull/$pr/head"
git rev-parse FETCH_HEAD
```

If the commits differ, refresh the PR and fetch it again. Once they match, start at that commit.

```bash
target=$(gh pr view "$pr" -R "$repo" --json headRefName --jq .headRefName)
git switch -c fix/buffered-press FETCH_HEAD
```

**Both routes.** If the change uses Stolas or Phoenix, run `git submodule update --init --recursive` after switching branches. Follow [setup](docs/SETUP.md) for a local build. After editing and [checking the change](#choose-a-check), inspect `git status --short` and `git diff`. Stage only the intended paths. Read `git diff --cached` and run `git diff --cached --check`. Commit with a subject that names the observable fix.

```bash
git fetch upstream "$target"
git rev-parse FETCH_HEAD
git diff --stat FETCH_HEAD...HEAD
gh pr list -R "$repo" --state open --base "$target" --limit 4
```

If the target moved, reconcile the changes and repeat the checks. For a follow-up, confirm the parent is still open on that branch. Once the destination and diff are correct, publish your branch with `git push -u origin HEAD`. With a free slot, use **Compare across forks**. Set the base to `calinrus-dev/malphas-engine` and `$target`, and the head to your fork and branch. Verify the diff contains only your changes. You can also open the draft with GitHub CLI.

```bash
gh pr create -R "$repo" --draft --base "$target" --head "YOUR-LOGIN:$(git branch --show-current)"
```

Use `Refs #153` for the parent in this example. Keep the parent open. Use `Closes #…` only for an issue the final change resolves. Continue review by pushing to the same branch. Avoid rewriting another contributor’s commits.


## Choose a check

### A first check with Python

From the repository root, use Python 3.11 or later. These commands exercise repository conventions and project creation without starting the engine or requiring a GPU.

```bash
python3 scripts/check_hygiene.py
python3 -m unittest discover -s tests -p 'test_contribution*.py'
python3 -m unittest discover -s tests -p test_new_project.py
```

For a documentation change, follow the edited steps as a newcomer would. The [CI guide](docs/CI.md#which-checks-should-run) explains why changes to either shipped README require the full build. Check relative paths, anchor links, expected output and failure recovery. Initialize the submodules before verifying their contents. For an importer example, `python3 scripts/malphas_baker.py --self-test` exercises the offline path.

### Build and test a change

Follow [Quick Start](README.md#quick-start) for the Linux x86-64 environment. Use the same compiler build for compiled Mojo packages.

```bash
git submodule update --init --recursive
pixi install --locked
pixi run --frozen mojo --version
```

| Change | First check | Compare |
| --- | --- | --- |
| Importer or archive | `pixi run test-baker` | Source and output counts, plus the old file after a rejected import. |
| Standalone package | `pixi run test-standalone` then `pixi run test-packages` | Ten isolated imports, compiled packages and external consumption. |
| SDK or C ABI | `pixi run test-abi`, `pixi run test-sdk` and `pixi run package-sdk` | Layout, installed examples and the language paths that ran. |
| Projects or Workbench | `pixi run test-project`, `pixi run test-project-systems` and `pixi run test-workbench` | Save, reopen, Play, failed reload and Stop. |
| Buffered input example | `pixi run test-standalone` | Read the result of `tests/test_input_standalone.mojo` in the isolated input package. |
| Physics, animation or audio | `pixi run test-subsystems` and `pixi run test-audio` | Public outputs over multiple steps, ordering, limits and restart. |
| Renderer or shader | `pixi run test-render-graph` and `pixi run build-shaders` | Barrier coverage, compiler and validator. Check a frame on a device separately. |
| Benchmark harness | `pixi run test-bench` | Fixture behavior. Follow the [benchmark protocol](bench/README.md) for measurements. |

For a fix, make the smallest regression test fail on the original code and pass on the patch. Cover a boundary case and a normal case. If you lack hardware or a toolchain, submit the partial result as a draft and identify the missing check. A Windows build, an extracted archive and a rendered frame answer different questions.

### Full verification

For code changes, verify the release candidate on the supported build host. Run the two tasks **in sequence** because they write shared build paths.

```bash
pixi run --frozen test
pixi run --frozen dist
```

[Pixi](pixi.toml) defines the aggregate. [CI](.github/workflows/ci.yml) also runs native platform checks, packaged SDK consumers, Android linking, Player symbol isolation and restart. `python3 scripts/verify_abi.py --compile-pal` exercises native compilation. A static check alone cannot establish that the host builds.

## Keep the patch focused

- Put standalone algorithms in `packages/`, integration in `modules/`, entry points in `runtime/`, C11 platform code in `pal/` and offline tools in `scripts/`. Runtime code uses Mojo and C11. Keep Workbench imports out of Player and shared modules.
- Preserve the [dependency graph and ABI](docs/ARCHITECTURE.md), fixed-width layouts, 64-byte alignment and eight-lane Planar ECS tiles. Keep host callbacks within four scalar integer or pointer arguments. Avoid allocations and pointer chasing in hot loops.
- Follow the [naming guide](docs/NAMING_GUIDE.md) and [engineering standards](docs/ENGINEERING_STANDARDS.md). Aim for 800 lines per monitored source file. The hard limit is 850. Split at a real ownership boundary. Keep tests compact and table-driven when that improves clarity.
- For Sirius changes preserve key parity, normalized PDFs, finite outputs and behavior with guiding disabled. Require relative white-furnace bias below 0.001% for stratified Hammersley and 0.01% for R2. Keep the workload and raw evidence in `bench/`.

### Keep documentation current

Write in concise technical English. Lead with the task, show a command or action, state what success looks like and give the first recovery step. Keep the rule in one place and link to it. Remove stale examples when behavior changes.

| If you change | Update in the same PR |
| --- | --- |
| Installation, prerequisites, package or platform support | [Setup](docs/SETUP.md), [README](README.md), affected CLI help and the matching build check. |
| Engine or project upgrades | [Engine update](docs/UPDATE.md), [project update](docs/PROJECT_UPDATES.md) or [Workbench panel](docs/WORKBENCH_UPDATE.md). Exercise preview, apply and recovery on disposable files. |
| Asset conversion or supported formats | [Asset guide](docs/ASSETS.md) and a small importer fixture. |
| Controls, saved data or Play | [Workbench guide](docs/WORKBENCH.md) with a reproducible round trip. |
| Public interfaces, memory ownership or a boundary | [SDK guide](sdk/README.md) or [architecture](docs/ARCHITECTURE.md), plus a consumer or layout test. |
| Performance, visual quality or device claims | [Benchmark reports](bench/README.md) with revision, workload, hardware, settings and limitations. |
| Contributor rules or checks | This guide, the relevant template, [agent instructions](AGENTS.md) and workflow where the rule applies. |

For an internal fix with unchanged usage, a regression test and a short explanation in the PR are sufficient. Keep implementation history in Git. Exclude unrelated formatting, generated builds, local paths and private data.

## Write the PR

State the behavior, the proposed result and the check that distinguishes them. Link the existing discussion. Include the command, platform and outcome. List skipped checks and why. Add a before/after capture for a visual change or matching measurements for a speed claim.

> **Problem** · Two readers consume one Space press in the same frame.
>
> **Expected** · Only the first succeeds. The ordinary pressed flag stays visible.
>
> **Check** · Run the input fixture with a single press, a delayed read and a second press.

This is an example of a test plan. Replace it with actual results when available. Keep large logs out of the description. Reviewers can report a failing input, observed output and the affected line directly in the thread.

### Using an agent

Give your agent the [project instructions](AGENTS.md), the issue or PR link and one result you can verify. Specify which branch it may edit and whether it may publish. Before submitting, inspect the diff and reproduce the result on the proposed commit. If you write the PR yourself, use the usual template.

### Before merging

The maintainer checks the destination, resolves dependencies and brings the branch up to date. Recheck the PR head, base and test results after the last push or base change. Only mark a specification implemented once the actual fix and regression test are in the diff. Open the workflow run for this revision and compare its recorded commits with the PR. Keep cancellations, failures and pending jobs visible. Merge an agreed follow-up into its parent’s working branch, then review the combined change against `main`. If a child must land separately, preserve its parent’s ancestry when merging or transplant only the child’s changes onto the updated base. Check the resulting diff and rerun CI. Update the original checklist when the result is verified.

## Licensing

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in Malphas Engine is dual-licensed under `MIT OR Apache-2.0` ([LICENSE-MIT](LICENSE-MIT) and [LICENSE-APACHE](LICENSE-APACHE)), without additional terms or conditions.
