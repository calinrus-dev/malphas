---
paths:
  - "docs/**"
  - "README.md"
  - "CONTRIBUTING.md"
  - "AGENTS.md"
  - "CHANGELOG.md"
  - "bench/**/*.md"
  - "tests/**"
  - ".claude/**"
---

# Prose, tests and claims

- Start from the mechanism, the failure or the command. Cut setup paragraphs, adjectives and closing summaries.
- Use idiomatic systems/engine English in titles and prose (`sphere contacts`, `non-ASCII paths`, `3D rotation`, `Android surface loss`), never dumbed-down lay paraphrases ("contacts of balls", "folders with any letters", "when its window goes away"). Keep titles imperative, single-clause, and without a trailing period.
- Plain ASCII only in commits, code comments, PR titles, and PR bodies (no em-dashes, en-dashes, arrows, ellipsis, emojis, or bold-lead-in bullet stacks). `scripts/check_pr_text.py` enforces this in CI and in the commit/PR hook.
- Let the content choose the shape. A small fix takes a paragraph, not a set of labelled bullets.
- Names follow `docs/NAMING_GUIDE.md`. Replace in place: no internal version labels, milestone labels or `_new` and `_old` siblings.
- Every number has a command, a revision and hardware behind it. Give tolerances instead of "identical", "exact" or "zero overhead" unless a test proves them.
- Update a doc when its behavior changes, and delete the sentence that stopped being true. After the last edit, compare counts, file lists and claims with the final diff.
- `docs/REPO_FOOTPRINT.md`, `docs/assets/repo_footprint.svg` and the marked README Status table are generated. Edit `docs/maturity.json` or the script, then run `pixi run update-status-charts` or `pixi run update-footprint`.

## Tests

- Assert observable results: outputs, error codes, bytes on disk, live allocation counts. A test that restates the implementation gets cut.
- A regression test fails on the code before the fix. Say so in the PR, with the command.
- Exercise the real error path. A mock that removes the failure proves nothing.
- Keep a test near the size of the change it covers. One-line wiring needs none.
- Name the file after the library or behavior it covers.

## Diffs

- Each hunk belongs to the request. Leave unrelated cleanup for its own change.
- Add no guard for a state that a caller, type or validated input already excludes.
- Comments explain a non-obvious invariant, a safety precondition, a hardware quirk or why the simpler version is wrong.
