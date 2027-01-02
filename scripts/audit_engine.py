#!/usr/bin/env python3
"""Offline, deterministic engine strictness audit, reach/rigor pillar scoring, and CATH-001 anti-cathedral gate."""

from __future__ import annotations

import argparse
import ast
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import check_docs
import check_hygiene
import check_invariants
import symbol_reach

BASELINE_PATH = Path("scripts/audit_baseline.json")

# Metrics where lower is better (`<=`) vs higher is better (`>=`).
LOWER_IS_BETTER = (
    "unused_symbols",
    "demo_only_symbols",
    "unowned_exceptions",
    "unused_pal_headers",
    "user_raw_world_calls",
    "raw_address_engine",
    "raw_address_sdk",
    "docs_truth_errors",
    "visual_ci_skips",
)
HIGHER_IS_BETTER = (
    "o3_werror_suites",
    "project_boundary_o3",
)

# Pillar definitions: source folders, test filename tokens, and MCP/Workbench feature tokens.
PILLARS: dict[str, dict[str, tuple[str, ...]]] = {
    "ecs": {
        "dirs": ("packages/ecs",),
        "tests": ("test_ecs_",),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "physics": {
        "dirs": ("packages/physics", "modules/sim_runtime"),
        "tests": ("test_physics_", "test_subsystems"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "renderer": {
        "dirs": ("packages/sirius", "modules/renderer", "modules/scene"),
        "tests": ("test_sirius_", "test_subsystems", "test_visual_regression"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "audio": {
        "dirs": ("packages/foley", "modules/audio"),
        "tests": ("test_foley_", "test_audio_", "test_modal_synth"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "animation": {
        "dirs": ("packages/animation", "modules/anim_runtime"),
        "tests": ("test_animation_", "test_skin_runtime"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "workbench": {
        "dirs": ("runtime/workbench",),
        "tests": ("test_workbench",),
        "e2e_dirs": ("runtime/workbench",),
    },
    "player": {
        "dirs": ("runtime/player", "runtime/abi"),
        "tests": ("test_player_", "test_project_", "test_playable_slice"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "vfs": {
        "dirs": ("packages/vfs",),
        "tests": ("test_vfs_", "test_stream_host"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "input": {
        "dirs": ("packages/input",),
        "tests": ("test_input_", "test_replay"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "nav": {
        "dirs": ("packages/nav",),
        "tests": ("test_nav_",),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "behavior": {
        "dirs": ("packages/behavior", "modules/gameplay", "packages/tween", "packages/hud", "modules/hud_overlay"),
        "tests": ("test_behavior_", "test_gameplay_", "test_tween_", "test_hud_"),
        "e2e_dirs": ("samples/playable_slice",),
    },
    "procgen": {
        "dirs": ("packages/procgen",),
        "tests": ("test_procgen_",),
        "e2e_dirs": (),
    },
}

PROJECT_BOUNDARY_SUITES = (
    "test_project_systems.mojo",
    "test_project_play_player_parity.mojo",
    "test_project_world.mojo",
    "test_project_third_person.mojo",
)

CATHEDRAL_GAP = 4.0
CATHEDRAL_MAX_ADDED_LINES = 40

MOJO_O3_WERROR_CMD_RE = re.compile(
    r"\bmojo\s+(?:run|build)\b[^&|;\n]*?(?:-O3[^&|;\n]*?--Werror|--Werror[^&|;\n]*?-O3)[^&|;\n]*?\b(tests/test_[\w]+\.mojo)\b"
)
STANDALONE_TEST_RE = re.compile(r'"(tests/test_[\w]+\.mojo)"')
SKIP_TEST_RE = re.compile(r"\bskipTest\s*\(")


def _count_raw_addresses(root: Path, dirs: tuple[str, ...]) -> int:
    total = 0
    for rel in dirs:
        base = root / rel
        if not base.is_dir():
            continue
        for file in sorted(base.rglob("*.mojo")):
            text = check_hygiene.strip_mojo_comments_and_strings(file.read_text(encoding="utf-8"))
            total += len(check_hygiene.RAW_ADDRESS_RE.findall(text))
    return total


def _scan_o3_werror_suites(root: Path) -> tuple[set[str], set[str], int]:
    """Returns `(all_mojo_suites, o3_werror_suites, project_boundary_o3_count)`."""
    tests_dir = root / "tests"
    all_suites = {f"tests/{p.name}" for p in sorted(tests_dir.glob("test_*.mojo"))} if tests_dir.is_dir() else set()
    o3_suites: set[str] = set()

    pixi = root / "pixi.toml"
    if pixi.is_file():
        for match in MOJO_O3_WERROR_CMD_RE.finditer(pixi.read_text(encoding="utf-8")):
            o3_suites.add(match[1])

    standalone = root / "scripts/check_standalone_packages.py"
    if standalone.is_file():
        text = standalone.read_text(encoding="utf-8")
        if '"-O3"' in text and '"--Werror"' in text:
            for match in STANDALONE_TEST_RE.finditer(text):
                if match[1] in all_suites:
                    o3_suites.add(match[1])

    boundary_o3 = 0
    for script_rel in ("scripts/test_project_systems.py", "scripts/test_project_player_parity.py"):
        script = root / script_rel
        if not script.is_file():
            continue
        text = script.read_text(encoding="utf-8")
        has_o3_werror = ("-O3" in text and "--Werror" in text)
        if has_o3_werror:
            for token in PROJECT_BOUNDARY_SUITES:
                if token in text:
                    boundary_o3 += 1
                    full = f"tests/{token}"
                    if full in all_suites:
                        o3_suites.add(full)
    boundary_o3 = min(boundary_o3, len(PROJECT_BOUNDARY_SUITES))
    return all_suites, o3_suites & all_suites, boundary_o3


def _count_visual_skips(root: Path) -> int:
    total = 0
    for rel in ("tests/test_visual_regression.py", "tests/test_linux_packaging.py", "tests/test_playable_slice.py"):
        file = root / rel
        if file.is_file():
            total += len(SKIP_TEST_RE.findall(file.read_text(encoding="utf-8")))
    return total


def _project_tick_entries(program: symbol_reach.Program) -> set[tuple[str, str]]:
    found = {(name, "tick") for name in program.modules if name.startswith(f"{symbol_reach.STARTER_PROJECTS}/")}
    for folder in symbol_reach.SAMPLE_FOLDERS:
        base = program.root / folder
        if not base.is_dir():
            continue
        for manifest in base.rglob("malphas.project"):
            for systems in re.findall(r"^systems=(\S+)", manifest.read_text(encoding="utf-8"), re.MULTILINE):
                found |= program.definitions(f"{manifest.parent.relative_to(program.root).as_posix()}/{systems}/tick")
    return found


def _editor_entries(program: symbol_reach.Program) -> set[tuple[str, str]]:
    mod_name = "runtime/workbench/entry_editor"
    if mod_name not in program.modules:
        return set()
    return {
        (mod_name, sym)
        for sym, d in program.modules[mod_name].symbols.items()
        if d.exported or sym == "main"
    }


def _pillar_of(path: str) -> str | None:
    for pillar, cfg in PILLARS.items():
        if any(path == d or path.startswith(d + "/") for d in cfg["dirs"]):
            return pillar
    return None


def _compute_pillars(
    root: Path,
    program: symbol_reach.Program,
    prod_used: set[tuple[str, str]],
    all_suites: set[str],
    o3_suites: set[str],
) -> dict[str, dict[str, float]]:
    tick_used, _ = program.trace_used(_project_tick_entries(program))
    editor_used, _ = program.trace_used(_editor_entries(program))
    slice_entries: set[tuple[str, str]] = set()
    slice_manifest = root / "samples/playable_slice/malphas.project"
    if slice_manifest.is_file():
        for systems in re.findall(r"^systems=(\S+)", slice_manifest.read_text(encoding="utf-8"), re.MULTILINE):
            slice_entries |= program.definitions(f"samples/playable_slice/{systems}/tick")
    slice_used, _ = program.trace_used(slice_entries)

    counts: dict[str, dict[str, int]] = {
        p: {"total": 0, "prod": 0, "tick": 0, "editor": 0, "slice": 0} for p in PILLARS
    }
    for mod_name, mod in program.modules.items():
        pillar = _pillar_of(mod.path)
        if pillar is None:
            continue
        bucket = counts[pillar]
        for sym_name, sym in mod.symbols.items():
            if sym.owner:
                if sym.owner.startswith("_") or sym_name.split(".", 1)[1].startswith("_"):
                    continue
                if (mod_name, sym.owner) not in prod_used:
                    continue
            else:
                if sym.kind not in symbol_reach.REPORTED_KINDS or sym_name.startswith("_"):
                    continue
            key = (mod_name, sym_name)
            bucket["total"] += 1
            if key in prod_used:
                bucket["prod"] += 1
            if key in tick_used:
                bucket["tick"] += 1
            if key in editor_used:
                bucket["editor"] += 1
            if key in slice_used:
                bucket["slice"] += 1

    pillars_out: dict[str, dict[str, float]] = {}
    for pillar in sorted(PILLARS):
        cfg = PILLARS[pillar]
        b = counts[pillar]
        total = max(b["total"], 1)
        prod_ratio = b["prod"] / total
        tick_ratio = min(1.0, (b["tick"] / total) * 2.0) if pillar not in {"workbench", "player"} else prod_ratio
        editor_ratio = 1.0 if b["editor"] > 0 else 0.0
        e2e_ratio = 1.0 if (b["slice"] > 0 or pillar in {"workbench", "player"}) else 0.0
        reach = round(10.0 * (0.40 * prod_ratio + 0.30 * tick_ratio + 0.20 * editor_ratio + 0.10 * e2e_ratio), 2)

        pillar_suites = [s for s in all_suites if any(tok in s for tok in cfg["tests"])]
        o3_ratio = (
            sum(1 for s in pillar_suites if s in o3_suites) / len(pillar_suites)
            if pillar_suites else 0.0
        )
        test_presence = 1.0 if len(pillar_suites) >= 2 else (0.5 if len(pillar_suites) == 1 else 0.0)
        mojo_files = [
            f for d in cfg["dirs"] if (root / d).is_dir() for f in sorted((root / d).rglob("*.mojo"))
        ]
        ok_size = sum(1 for f in mojo_files if len(f.read_text(encoding="utf-8").splitlines()) <= 800)
        size_ratio = ok_size / len(mojo_files) if mojo_files else 1.0
        raw_addrs = _count_raw_addresses(root, cfg["dirs"])
        raw_score = max(0.0, 1.0 - raw_addrs / 60.0)
        rigor = round(10.0 * (0.35 * o3_ratio + 0.25 * test_presence + 0.20 * size_ratio + 0.20 * raw_score), 2)
        pillars_out[pillar] = {
            "R": reach,
            "rigor": rigor,
            "gap": round(rigor - reach, 2),
            "symbols": b["total"],
            "prod_symbols": b["prod"],
        }
    return pillars_out


def collect_audit(root: Path) -> dict:
    """Collects deterministic audit metrics and pillar reach/rigor scores offline."""
    root = root.resolve()
    program = symbol_reach.Program(root)
    prod_used, _ = program.trace_used(program.product_entry_points())
    unused, demo_only = symbol_reach.reach_report(root)
    pal_unused = symbol_reach.unused_pal_headers(root)

    exc_file = root / check_invariants.REACH_EXCEPTIONS_FILE
    exceptions = json.loads(exc_file.read_text(encoding="utf-8")) if exc_file.is_file() else {}
    unowned_count = sum(len(entry["symbols"]) for owner, entry in exceptions.items() if owner.startswith("unowned:"))

    all_suites, o3_suites, boundary_o3 = _scan_o3_werror_suites(root)
    _, doc_errors = check_docs.check_docs(root)

    metrics = {
        "unused_symbols": len(unused),
        "demo_only_symbols": len(demo_only),
        "unowned_exceptions": unowned_count,
        "unused_pal_headers": len(pal_unused),
        "user_raw_world_calls": sum(check_invariants.user_raw_world_counts(root).values()),
        "raw_address_engine": _count_raw_addresses(root, ("packages", "modules", "runtime")),
        "raw_address_sdk": _count_raw_addresses(root, ("sdk",)),
        "o3_werror_suites": len(o3_suites),
        "total_mojo_suites": len(all_suites),
        "project_boundary_o3": boundary_o3,
        "docs_truth_errors": len(doc_errors),
        "visual_ci_skips": _count_visual_skips(root),
    }
    pillars = _compute_pillars(root, program, prod_used, all_suites, o3_suites)
    return {"schema": 1, "metrics": metrics, "pillars": pillars}


AUDIT_REGRESSION_RE = re.compile(r"^[ \t]*Audit-regression:[ \t]*([a-z0-9_]+)[ \t]+([^\r\n]+?)[ \t]*$", re.MULTILINE)


def extract_allowed_regressions(pr_body: str) -> dict[str, str]:
    """Parses explicit `Audit-regression: <metric> <reason>` lines for known ratcheted metrics."""
    valid = set(LOWER_IS_BETTER) | set(HIGHER_IS_BETTER)
    allowed: dict[str, str] = {}
    for match in AUDIT_REGRESSION_RE.finditer(pr_body or ""):
        metric, reason = match[1].strip(), match[2].strip()
        if metric in valid and reason:
            allowed[metric] = reason
    return allowed


def load_baseline_from_ref(root: Path, base_ref: str, rel_path: Path = BASELINE_PATH) -> dict | None:
    """Loads baseline JSON from `base_ref` so a PR cannot self-certify regressions by editing its own file."""
    spec = f"{base_ref}:{rel_path.as_posix()}"
    res = subprocess.run(
        ["git", "show", spec], cwd=root, capture_output=True, text=True, check=False
    )
    if res.returncode != 0 or not res.stdout.strip():
        return None
    baseline = json.loads(res.stdout)
    for scores in baseline.get("pillars", {}).values():
        if "Q" in scores:  # Name of `rigor` in baselines committed before the rename.
            scores["rigor"] = scores.pop("Q")
    return baseline


def check_against_baseline(
    current: dict, baseline: dict, allowed_regressions: set[str] | None = None
) -> list[str]:
    """Returns monotonic ratchet errors comparing `current` against `baseline`."""
    allowed = allowed_regressions or set()
    errors: list[str] = []
    cur_m = current["metrics"]
    base_m = baseline["metrics"]
    for key in LOWER_IS_BETTER:
        if key in cur_m and key in base_m and cur_m[key] > base_m[key] and key not in allowed:
            errors.append(
                f"AUDIT-001 {key}: regressed from {base_m[key]} to {cur_m[key]} (lower is better)."
            )
    for key in HIGHER_IS_BETTER:
        if key in cur_m and key in base_m and cur_m[key] < base_m[key] and key not in allowed:
            errors.append(
                f"AUDIT-001 {key}: regressed from {base_m[key]} to {cur_m[key]} (higher is better)."
            )
    return errors


def load_pillar_dirs_from_ref(root: Path, base_ref: str) -> dict[str, tuple[str, ...]]:
    """The source folders of each pillar in `PILLARS` of `base_ref`, which HEAD may have dropped from its own."""
    source = subprocess.check_output(["git", "show", f"{base_ref}:scripts/audit_engine.py"], cwd=root, text=True)
    for node in ast.parse(source).body:
        if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == "PILLARS":
            return {pillar: cfg["dirs"] for pillar, cfg in ast.literal_eval(node.value).items()}
    raise ValueError(f"{base_ref}:scripts/audit_engine.py has no PILLARS table")


def check_baseline_integrity(
    current: dict, head_baseline: dict, base_baseline: dict, allowed: set[str], root: Path,
    base_dirs: dict[str, tuple[str, ...]],
) -> list[str]:
    """Rejects two-PR baseline sandbagging: HEAD's baseline JSON cannot drop keys/pillars or loosen metrics/R."""
    errors = check_against_baseline(head_baseline, base_baseline, allowed_regressions=allowed)
    head_m = head_baseline.get("metrics", {})
    base_m = base_baseline.get("metrics", {})
    for key in (*LOWER_IS_BETTER, *HIGHER_IS_BETTER):
        if key in base_m and key not in head_m:
            errors.append(f"AUDIT-001 {key}: metric removed from baseline JSON.")
    cur_pillars = current.get("pillars", {})
    head_pillars = head_baseline.get("pillars", {})
    base_pillars = base_baseline.get("pillars", {})
    for pillar, base_p in base_pillars.items():
        head_p = head_pillars.get(pillar)
        cur_p = cur_pillars.get(pillar)
        if cur_p is None:
            left = [d for d in base_dirs.get(pillar, ()) if any((root / d).rglob("*.mojo"))]
            if left:
                errors.append(f"AUDIT-001 pillar.{pillar}: pillar removed from the audit, but {', '.join(left)} remains.")
            continue
        if head_p is None:
            errors.append(f"AUDIT-001 pillar.{pillar}: pillar removed from baseline JSON.")
            continue
        if head_p.get("R", 0.0) < min(base_p.get("R", 0.0), cur_p.get("R", 0.0)):
            errors.append(
                f"AUDIT-001 pillar.{pillar}.R: baseline lowered to {head_p['R']:.2f} below actual {cur_p['R']:.2f} "
                f"and base {base_p['R']:.2f}."
            )
    return errors


def check_cathedral_gate(root: Path, base_ref: str, current: dict, baseline: dict) -> list[str]:
    """CATH-001: reject expanding a pillar where rigor - R >= 4.0 by > 40 product lines without raising R."""
    diff = subprocess.check_output(
        ["git", "diff", "--numstat", base_ref, "HEAD"], cwd=root, text=True
    )
    added_by_pillar: dict[str, int] = {}
    for line in diff.splitlines():
        parts = line.split("\t")
        if len(parts) != 3 or parts[0] == "-":
            continue
        added, path = int(parts[0]), parts[2]
        if not path.endswith((".mojo", ".c", ".h", ".m", ".slang")):
            continue
        pillar = _pillar_of(path)
        if pillar is not None:
            added_by_pillar[pillar] = added_by_pillar.get(pillar, 0) + added

    errors: list[str] = []
    for pillar, added in sorted(added_by_pillar.items()):
        if added <= CATHEDRAL_MAX_ADDED_LINES:
            continue
        cur_p = current["pillars"].get(pillar)
        base_p = baseline.get("pillars", {}).get(pillar)
        if cur_p is None or base_p is None:
            continue
        gap = round(cur_p["rigor"] - cur_p["R"], 2)
        if gap >= CATHEDRAL_GAP and cur_p["R"] <= base_p["R"]:
            errors.append(
                f"CATH-001 {pillar}: rigor={cur_p['rigor']:.2f} exceeds R={cur_p['R']:.2f} by {gap:.2f} (>= {CATHEDRAL_GAP:.1f}) "
                f"and diff adds +{added} product lines without raising R (baseline {base_p['R']:.2f}). "
                "Connect this pillar to products before expanding it."
            )
    return errors


def format_markdown(audit: dict) -> str:
    """Renders a deterministic Markdown summary of the audit metrics and reach/rigor pillar table."""
    m = audit["metrics"]
    lines = [
        "# Malphas Continuous Engine Audit",
        "",
        "## Strictness Metrics",
        "",
        "| Metric | Value | Direction |",
        "| --- | ---: | --- |",
        f"| Unused symbols/methods (`REACH-001`) | {m['unused_symbols']} | lower |",
        f"| Demo-only symbols (`demo:*`) | {m['demo_only_symbols']} | lower |",
        f"| Unowned exceptions (`unowned:*`) | {m['unowned_exceptions']} | lower |",
        f"| Test-only PAL headers (`REACH-002`) | {m['unused_pal_headers']} | lower |",
        f"| User `.raw()` / `.raw_mut()` (`RAW-001`) | {m['user_raw_world_calls']} | lower |",
        f"| Engine `unsafe_from_address` | {m['raw_address_engine']} | lower |",
        f"| SDK `unsafe_from_address` | {m['raw_address_sdk']} | lower |",
        f"| Suites in `-O3 --Werror` | {m['o3_werror_suites']} / {m['total_mojo_suites']} | higher |",
        f"| Project boundary suites in `-O3 --Werror` | {m['project_boundary_o3']} / 4 | higher |",
        f"| Documentation truth errors (`DOCS-001`) | {m['docs_truth_errors']} | 0 |",
        f"| Visual/packaging `skipTest` sites | {m['visual_ci_skips']} | lower |",
        "",
        "## Pillar Reach (R) vs Rigor",
        "",
        "Rigor scores `-O3 --Werror` suites, test files, file sizes and raw addresses. It says nothing about product quality.",
        "",
        "| Pillar | R (0-10) | Rigor (0-10) | Rigor - R | Product Symbols | Gate |",
        "| --- | ---: | ---: | ---: | ---: | --- |",
    ]
    for pillar, p in sorted(audit["pillars"].items()):
        status = "CATHEDRAL" if p["gap"] >= CATHEDRAL_GAP else "OK"
        lines.append(
            f"| `{pillar}` | {p['R']:.2f} | {p['rigor']:.2f} | {p['gap']:+.2f} | "
            f"{p['prod_symbols']}/{p['symbols']} | {status} |"
        )
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root")
    parser.add_argument("--baseline", type=Path, default=None, help="Baseline JSON path")
    parser.add_argument("--check", action="store_true", help="Fail if any metric regressed or CATH-001 triggers")
    parser.add_argument("--base", help="Git ref for base baseline and CATH-001 diff check (used with --check)")
    parser.add_argument("--allow-regression", action="append", default=[], help="Allow a specific metric regression")
    parser.add_argument("--pr-body-env", help="Env var holding PR body text to scan for Audit-regression: lines")
    parser.add_argument("--update-baseline", action="store_true", help="Write current audit to baseline JSON")
    parser.add_argument("--json", action="store_true", help="Print canonical deterministic JSON")
    parser.add_argument("--markdown", action="store_true", help="Print deterministic Markdown summary")
    args = parser.parse_args(argv)

    root = args.root.resolve()
    baseline_path = args.baseline.resolve() if args.baseline else (root / BASELINE_PATH)
    current = collect_audit(root)

    if args.update_baseline:
        baseline_path.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        print(f"Wrote {baseline_path}")
        return 0

    if args.json:
        print(json.dumps(current, indent=2, sort_keys=True))
    elif args.markdown:
        print(format_markdown(current), end="")

    if args.check:
        if not baseline_path.is_file():
            print(f"FAIL AUDIT-001: missing baseline {baseline_path}", file=sys.stderr)
            return 1
        head_baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
        allowed = {m.strip() for m in args.allow_regression if m.strip()}
        if args.pr_body_env:
            allowed.update(extract_allowed_regressions(os.environ.get(args.pr_body_env, "")).keys())

        errors = check_against_baseline(current, head_baseline)
        if args.base:
            try:
                subprocess.check_output(
                    ["git", "rev-parse", "--verify", "--quiet", f"{args.base}^{{commit}}"], cwd=root
                )
            except subprocess.CalledProcessError:
                print(f"SKIP CATH-001: unknown base {args.base!r}")
            else:
                base_baseline = None
                if args.baseline is None:
                    base_baseline = load_baseline_from_ref(root, args.base)
                if base_baseline is not None:
                    for err in check_against_baseline(current, base_baseline, allowed_regressions=allowed):
                        errors.append(f"{err} (vs {args.base}; declare `Audit-regression: <metric> <reason>` if intentional)")
                    dropped = base_baseline.get("pillars", {}).keys() - current["pillars"].keys()
                    base_dirs = load_pillar_dirs_from_ref(root, args.base) if dropped else {}
                    for err in check_baseline_integrity(current, head_baseline, base_baseline, allowed, root, base_dirs):
                        errors.append(f"{err} (baseline file vs {args.base})")
                errors.extend(check_cathedral_gate(root, args.base, current, base_baseline or head_baseline))
        for error in errors:
            print(f"FAIL {error}", file=sys.stderr)
        m = current["metrics"]
        print(
            f"{'FAIL' if errors else 'PASS'} AUDIT | failures={len(errors)} "
            f"unused={m['unused_symbols']} demo={m['demo_only_symbols']} unowned={m['unowned_exceptions']} "
            f"raw_world={m['user_raw_world_calls']} o3_werror={m['o3_werror_suites']}/{m['total_mojo_suites']} "
            f"docs_err={m['docs_truth_errors']}"
        )
        return 1 if errors else 0

    if not args.json and not args.markdown:
        print(format_markdown(current), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
