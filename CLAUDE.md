@AGENTS.md

# Claude Code in Malphas

`AGENTS.md` is the contract shared with every agent. This file adds only the Claude Code workflow. Layer rules in `.claude/rules/` load when you open a matching file.

## Workflow

1. **Locate.** With `bael` on `PATH`, start with `bael overview .`, then `bael outline . <file>`, `bael slice . <file> <symbol>` and `bael impact . <file>`. Without it, use `rg --files` and `rg -n`.
2. **Read narrowly.** Open the slice you need. Leave `pixi.lock`, `bench/baseline_*.json`, `docs/assets/`, `build/`, `dist/`, `.pixi/` and `deps/*/pal/third_party/` out of context.
3. **Check known pitfalls.** `.bael/memory/*.md` holds one invariant or pitfall per file. Search it with `bael memory search -q "<topic>"` or `rg` before changing an ABI, a PAL source list, a layout or a gate. Add an entry only for a fact the code cannot show.
4. **Edit, then verify** with the narrowest command below. Widen to `test` and `dist` once the change is complete.
5. **Before a commit,** read `git diff --cached` and run `gitleaks protect --staged`. The commit hook repeats the leak scan and the static gates.

## Commands

| Question | Command |
| --- | --- |
| Names, layers, file sizes, doc links | `pixi run test-hygiene` |
| Tracked-file inventory (after adding, removing or resizing files: `pixi run update-footprint`) | `pixi run test-footprint` |
| C and Mojo ABI, PAL build, C tests under ASan and UBSan | `python3 scripts/verify_abi.py --compile-pal` |
| Package isolation (`17/17`) | `python3 scripts/check_standalone_packages.py` |
| README status table and evidence probes | `python3 scripts/update_status_charts.py --check` |
| MCP server | `pixi run test-mcp` |
| Shaders | `pixi run build-shaders` |
| Aggregate suite | `pixi run --frozen test` |
| Release bundle, after `test` | `pixi run --frozen dist` |

`test`, `dist`, `verify_abi.py --compile-pal` and the `build-*` tasks write shared paths under `build/`. Run one at a time, including across subagents. The [check table](CONTRIBUTING.md#choose-a-check) maps each kind of change to its first check.

## Delegation

- `security-abi-auditor`, `mojo-ecs-auditor` and `vulkan-sirius-auditor` report defects in their layer and never edit.
- `maintainer-diff-reviewer` reviews a finished diff before it is committed or pushed.
- `/audit [area]`, `/gate [scope]` and `/pr-check [base]` wrap these agents and commands.

Treat an agent's finding as a lead. Reproduce it or read the cited lines before you repeat it.
