---
description: Audit Malphas or one area with the specialized read-only agents and write .claude/audit-report.md
argument-hint: "[path or area]"
disable-model-invocation: true
---

Audit target: $ARGUMENTS (the whole engine if empty).

1. Record `git rev-parse --short HEAD` and `git status --short`. Run `bael audit .` if available.
2. Start only the agents whose layer the target touches, in parallel: `security-abi-auditor`, `mojo-ecs-auditor`, `vulkan-sirius-auditor`. Give each the target, the known limits in `docs/ROADMAP.md` and `docs/SIRIUS_CALIBRATION.md`, and its own temporary directory.
3. While they run, execute the matching gates yourself. Agents do not run them, because the gates share `build/`.
4. Check every P0 and P1 before you report it: reproduce it, or read the cited lines and the callers. Downgrade or drop what does not hold, and merge duplicates.
5. Write `.claude/audit-report.md` (ignored by Git) with the revision, commands and exit codes, findings by severity under **Verified**, **Confirmed in code** and **Hypothesis**, areas found sound, checks not run, and a remediation order in small batches.

Do not change engine code. Reply with the top findings and the path to the report.
