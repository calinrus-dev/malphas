---
description: Review the branch as the maintainer would before a commit, push or PR
argument-hint: "[base branch, default main]"
---

Branch state:

!`git status --short --branch`

!`git diff --stat HEAD`

Base: $ARGUMENTS (use `main` if empty).

1. Delegate the diff to `maintainer-diff-reviewer`: committed work since the merge base with the base, plus staged and unstaged changes.
2. Run `git diff --check` and `gitleaks protect --staged`. List any claimed check that has no output from this session.
3. If PR text exists, compare its counts, file lists, benchmark figures and test claims with the final diff.
4. Confirm the PR is focused (`<= 600` lines where practical), targets `main`, links its issue and leaves no more than three open PRs.

Verify the reviewer's blocking points against the code before repeating them. Report what blocks, what to delete and which checks are missing. Do not commit, push or open the PR.
