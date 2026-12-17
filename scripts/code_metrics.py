#!/usr/bin/env python3
"""Measure committed source files using the same counting rules on both revisions."""

import argparse
import collections
import html
import io
import json
import subprocess
from pathlib import PurePosixPath

from source_lines import count_lines, language

CONFIG = {"YAML", "TOML", "CMake", "Malphas Project"}
AREAS = {"tests": "Tests", "scripts": "Tooling", "bench": "Benchmarks", "examples": "Examples"}


def git(*args, data=None):
    return subprocess.run(["git", *args], input=data, capture_output=True, check=True).stdout


def revision(name):
    return git("rev-parse", "--verify", "--end-of-options", name + "^{commit}").decode().strip()


def module(path):
    parts = PurePosixPath(path).parts
    if len(parts) == 1:
        return "Root"
    if len(parts) > 2 and parts[0] in ("packages", "modules", "runtime", "sdk", "bench", ".github"):
        return "/".join(parts[:2])
    return parts[0]


def area(path):
    if path.startswith("sdk/examples/"):
        return "Examples"
    return AREAS.get(path.partition("/")[0], "Engine and SDK")


def snapshot(commit, cache):
    entries = []
    skipped = collections.Counter()
    other = collections.Counter()
    for entry in git("ls-tree", "-r", "-z", "--full-tree", commit).split(b"\0"):
        if not entry:
            continue
        meta, raw = entry.split(b"\t", 1)
        mode, _, oid = meta.split()
        path = raw.decode("utf-8", "replace")
        if mode not in (b"100644", b"100755"):
            skipped["submodules" if mode == b"160000" else "symlinks"] += 1
            continue
        kind = language(path)
        if path.endswith(".md"):
            kind = "Markdown"
        if not kind:
            skipped["other files"] += 1
            continue
        entries.append((path, kind, oid))

    # Request only missing blobs. A change of extension can change the lexer.
    missing = dict.fromkeys((oid, kind) for _, kind, oid in entries if (oid, kind) not in cache)
    if missing:
        blobs = git("cat-file", "--batch", data=b"".join(oid + b"\n" for oid, _ in missing))
        cursor = 0
        for oid, kind in missing:
            header = blobs.index(b"\n", cursor)
            name, obj_type, size = blobs[cursor:header].split()
            if name != oid or obj_type != b"blob":
                raise ValueError(f"Unexpected Git object {name!r}")
            cursor = header + 1 + int(size)
            content = blobs[header + 1:cursor]
            cursor += 1
            if b"\0" in content:
                cache[oid, kind] = None
                continue
            text = content.decode("utf-8-sig", "replace")
            counts = ((0, 0, sum(1 for _ in io.StringIO(text, newline=None))) if kind == "Markdown"
                      else count_lines(text, kind))
            cache[oid, kind] = counts

    files = []
    for path, kind, oid in entries:
        counts = cache[oid, kind]
        if counts is None:
            skipped["binary files"] += 1
        elif kind in CONFIG or kind in {"Markdown", "JSON"}:
            other["Configuration" if kind in CONFIG else kind] += sum(counts)
        else:
            code, comments, blank = counts
            files.append(dict(path=path, module=module(path), area=area(path), language=kind,
                              code=code, comments=comments, blank=blank))
    return dict(commit=commit, source=files, other_lines=dict(other), excluded=dict(skipped))


def totals(files):
    code = sum(f["code"] for f in files)
    comments = sum(f["comments"] for f in files)
    blank = sum(f["blank"] for f in files)
    lines = code + comments + blank
    return dict(files=len(files), lines=lines, code=code, comments=comments, blank=blank,
                density_pct=round(100 * code / lines, 2) if lines else 0)


def group(files, key):
    groups = collections.defaultdict(list)
    for row in files:
        groups[row[key]].append(row)
    return {name: totals(rows) for name, rows in groups.items()}


def report(ref, base=None):
    head = revision(ref)
    if base is None:
        parents = git("rev-list", "--parents", "-1", head).decode().split()
        base = parents[1] if len(parents) > 1 else None
    cache = {}
    current = snapshot(head, cache)
    previous = snapshot(revision(base), cache) if base else None
    before = previous["source"] if previous else []
    groups = {}
    for key in ("area", "module", "language"):
        new, old = group(current["source"], key), group(before, key)
        groups[key] = {}
        for name in sorted(new.keys() | old.keys()):
            row = new.get(name, totals([]))
            row["delta"] = row["code"] - old.get(name, {}).get("code", 0) if previous else None
            groups[key][name] = row
    return dict(**current, base=previous["commit"] if previous else None,
                totals=totals(current["source"]), previous=totals(before) if previous else None,
                groups=groups)


def density_delta(before, after):
    return 100 * (after["code"] / max(1, after["lines"]) - before["code"] / max(1, before["lines"]))


def markdown(data):
    t = data["totals"]
    print(f"## Source lines · `{data['commit'][:10]}`\n")
    print(f"**{t['code']:,} code lines** in {t['files']:,} files · {t['lines']:,} physical lines · "
          f"{t['comments']:,} comment lines · {t['blank']:,} blank lines · {t['density_pct']:.2f}% code")
    old = data["previous"]
    if old:
        print(f"\nChange from `{data['base'][:10]}` · {t['code'] - old['code']:+,} code lines · "
              f"{density_delta(old, t):+.2f} percentage points")
    print("\nDensity is the share of physical source lines containing code. It does not measure performance.")
    for key, rows in data["groups"].items():
        print(f"\n| {key.title()} | Files | Lines | Code | Δ code | Comments | Blank | Density |")
        print("|---|---:|---:|---:|---:|---:|---:|---:|")
        for name, row in sorted(rows.items(), key=lambda item: -item[1]["code"]):
            label = html.escape(name).replace("|", "&#124;").replace("`", "&#96;")
            label = " ".join(label.splitlines())
            change = "—" if row["delta"] is None else f"{row['delta']:+,}"
            print(f"| `{label}` | {row['files']} | {row['lines']:,} | {row['code']:,} | {change} "
                  f"| {row['comments']:,} | {row['blank']:,} | {row['density_pct']:.2f}% |")
    for title, key in [("Other physical lines", "other_lines"), ("Excluded entries", "excluded")]:
        print(f"\n{title} · " + " · ".join(f"{k} {v:,}" for k, v in sorted(data[key].items())))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD", help="commit to measure (default HEAD)")
    parser.add_argument("--base", help="comparison commit (default first parent, if available)")
    parser.add_argument("--json", action="store_true", help="include per-file counts as JSON")
    args = parser.parse_args()
    try:
        result = report(args.ref, args.base)
    except subprocess.CalledProcessError as error:
        parser.error(error.stderr.decode(errors="replace").strip())
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        markdown(result)
