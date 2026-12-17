# Verifying a contribution

Run the smallest check that can fail for your change. See [Contributing](../CONTRIBUTING.md) for reproductions and review. Before merging, check the exact revision in [Actions](https://github.com/calinrus-dev/malphas-engine/actions/workflows/ci.yml).

## Fast checks

From the repository root with Python 3.11 or later, run the following without a display, compiler or submodules.

```bash
python3 scripts/check_hygiene.py
python3 -m unittest discover -s tests -p 'test_contribution*.py'
python3 -m unittest discover -s tests -p test_new_project.py
```

Hygiene checks source budgets, import direction, freestanding code, names and documentation. Run `python3 scripts/check_docs.py` to isolate a documentation failure. Fix the file and line in the diagnostic and rerun. In a configured checkout `pixi run test-contributions` runs the contribution tests alone.

The [offline checker](../scripts/check_docs.py) reads root Markdown and guides under `docs/`, `bench/`, `sdk/` and `.github/`. It checks local destinations, ATX heading fragments, HTML anchors and simple `pixi run` examples in inline code and shell blocks. It skips external URLs, absent submodule contents, generated benchmark caches and commands for another manifest. It never runs examples. Follow the edited instructions yourself, including the first recovery step. Initialize submodules before checking links into their contents.

## Code metrics

Open a [main CI run](https://github.com/calinrus-dev/malphas-engine/actions/workflows/ci.yml?query=branch%3Amain) or a pull request's CI run. The **Source lines** summary in **Contribution checks** compares the checked-out commit with its first parent. On pull requests that is the tested merge against the destination. On main it is the change from the previous first-parent commit. Each run keeps its own report. The workflow never writes counts back to the branch.

Run the counter from a Git clone with Python 3.11 or later. No build or submodule checkout is required.

```bash
python3 scripts/code_metrics.py
pixi run metrics
python3 scripts/code_metrics.py --ref HEAD --base HEAD~5 --json > metrics.json
```

The first two commands are equivalent. The last compares five first-parent commits back and includes every source file. Both revisions must be available locally. Without a visible parent the default report shows totals only. Uncommitted edits and untracked output stay out of both snapshots.

- **Code** counts physical lines containing code, including mixed lines. A comment-only line counts once. Whitespace-only lines stay blank, even inside blocks. Density is `100 × code / (code + comments + blank)`. A change in density is expressed in percentage points.
- **Scope** covers tracked Mojo, C and headers, Slang, Rust, Python and shell files. Each table partitions the same total by area, module or language. Tests, benchmarks, examples and tooling have their own rows. Under `packages`, `modules`, `runtime`, `sdk`, `bench` and `.github`, each immediate subdirectory forms a module. Direct files and other paths use their top-level directory. Files at the repository root use `Root`.
- **Other files** have separate totals for Markdown, configuration and JSON data. Submodules, symlinks, lockfiles, binary content and unrecognized formats stay out of source totals. See the [extension list and lexical rules](../scripts/source_lines.py). Leading triple-quoted strings in Python and Mojo count as documentation. Shell here-documents and nested Rust comments can be misclassified.
- **Interpretation** · Use the delta to locate growth, then inspect the diff. Density is sensitive to formatting. Use [benchmarks](../bench/README.md) to compare elapsed time, memory use or throughput.

## Which checks should run?

[CI](../.github/workflows/ci.yml) checks a PR on open, push, reopen and transition to ready for review. A newer run on the same PR cancels superseded work. Pushes to `main` always run the full suite.

- **Contribution checks** verifies that the [GitHub test merge](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#pull_request) matches the run SHA and its second parent matches the proposed commit. It compares the merge with its first parent, checks added whitespace and runs the fast checks. The change set includes deleted paths and both sides of renames.
- **Documentation only** means every change is a Markdown file under `docs/` or `bench/`, or one of `CONTRIBUTING.md`, `AGENTS.md`, `SECURITY.md` and `.github/PULL_REQUEST_TEMPLATE.md`. Expect four skipped build jobs. Both READMEs ship in archives, so either README, an issue form, a workflow or a mixed change requires the full suite.
- **Revision check** requires the live destination branch to point at the first parent that was tested. It also checks the PR head and destination name. The event can record an older base after another merge. The Actions summary shows the tested commits, any difference from the recorded base, each job result and the run link. A cancelled run can lack a final report. Missing evidence is a reason to wait.

| Full-suite job ID | What it establishes |
| --- | --- |
| `verify-abi-and-gates` | Linux C gates, Android SPIR-V tests and an NDK ARM64 cross-build |
| `verify-mojo-shaders-and-dist` | Locked environment, test and distribution tasks, installed SDK, Android link, Player symbol isolation and restart |
| `verify-win64-pal` | Native MSVC PAL and extracted Win64 archive |
| `verify-macos-pal` | Native Apple Silicon PAL and C tests |

For local Linux verification, initialize recursive submodules, run `pixi install --locked`, then `pixi run --frozen test`, `pixi run --frozen dist` and `pixi run --frozen package-sdk` in order. They share build paths. A cross-build still needs a device run for any hardware claim.

## Inspect the candidate

In a clone of the upstream repository, substitute the PR number and open the linked run.

```bash
pr=186
gh pr view "$pr" --json headRefOid,baseRefName,baseRefOid
base=$(gh pr view "$pr" --json baseRefName --jq .baseRefName)
git ls-remote --refs origin "refs/heads/$base"
gh pr checks "$pr"
```

Compare the head, destination name and commit returned by `git ls-remote` with the run event and summary. If the branch is missing or its tip differs from the tested base, refresh the PR and run CI again. The synthetic merge commit differs from the contributor’s commit. Every required job must succeed, with explicit skips allowed only in the documentation case above.

After retargeting a draft, refresh it against the destination and trigger fresh checks by pushing the updated branch or marking it ready. Editing the PR description alone does not refresh CI. If checks failed, open the first failed step. If superseded, find the run for the new head. Rerunning an old event cannot validate a different revision. Repeat this comparison immediately before merging. Branch protection is configured separately.

When changing job IDs, update the workflow dependencies, [required results](../scripts/check_ci.py), [tests](../tests/test_contribution_ci.py) and this table together.
