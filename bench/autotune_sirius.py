#!/usr/bin/env python3
"""Moves one number of the Sirius shaders at a time and scores it against the Mitsuba 3 Golden Master suite.

It works on a copy in build/autotune, so the sources stay as they are. If a number is no longer where KNOBS looks for it,
the run ends before the first measurement. Run it after build-shaders, build-player and build-pal, with NumPy and with
slangc and spirv-opt on the PATH.
"""
from __future__ import annotations
import argparse
import contextlib
import io
import json
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "bench"), str(ROOT / "scripts")]
import build_shaders  # noqa: E402
import run_golden_master as gm  # noqa: E402

# Name: shader, text around the number, values to try.
KNOBS = {
    "initial_weight": ("sirius_restir", r"clamp\(w_tot / tp_(?:di|gi), 0\.0f, ([\d.]+)f\)", (16.0, 32.0, 128.0, 1024.0)),
    "temporal_weight": ("sirius_reuse", r"clamp\(w_sum / curr\.target_p, 0\.0f, ([\d.]+)f\)", (16.0, 64.0, 128.0)),
    "spatial_weight": ("sirius_reuse", r"clamp\(w_sum / acc\.target_p, 0\.0f, ([\d.]+)f\)", (16.0, 32.0, 128.0)),
    "history": ("sirius_reuse", r"uint pm = min\(prev\.m_and_flags & 0xFFFFu, (\d+)u\)", (8, 24, 32)),
    "neighbor_history": ("sirius_reuse", r"uint nm = min\(nb\.m_and_flags & 0xFFFFu, (\d+)u\)", (6, 20)),
    "jacobian": ("sirius_reuse", r"jac <= ([\d.]+)f", (4.0, 20.0)),
    "radius": ("sirius_reuse", r"float radius = ([\d.]+)f;", (5.0, 12.0, 16.0)),
    "denoise_blend": ("sirius_denoise", r"max\(1\.0f / hlen, ([\d.]+)f\)", (0.04, 0.12)),
    "denoise_edges": ("sirius_denoise", r"/ \(([\d.]+)f \* sigma_l \+ 0\.0\d+f\)", (2.0, 8.0)),
}
# Bounces, rough metals, a slit, a small light, a thin wall and high contrast. The other six stay out of the choice.
TUNE = ("01", "02", "03", "05", "07", "12")


def moved(text: str, pattern: str, value: float) -> str:
    """Puts value in every place that the pattern matches."""
    return re.sub(pattern, lambda m: m[0][: m.start(1) - m.start()] + str(value) + m[0][m.end(1) - m.start():], text)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--suite", type=Path, default=gm.DEFAULT_SUITE)
    ap.add_argument("--frames", type=int, default=128)
    ap.add_argument("--disable-rt", action="store_true")
    ap.add_argument("--knobs", nargs="*", choices=KNOBS, default=list(KNOBS))
    ap.add_argument("--all-scenes", action="store_true", help="Score all 12 scenes, not the six for tuning")
    ap.add_argument("--out-json", type=Path, default=ROOT / "build" / "sirius_autotune_report.json")
    args = ap.parse_args()

    sources = {f"shaders/{KNOBS[k][0]}.slang": (ROOT / f"shaders/{KNOBS[k][0]}.slang").read_text(encoding="utf-8") for k in args.knobs}
    lost = [k for k in args.knobs if not re.search(KNOBS[k][1], sources[f"shaders/{KNOBS[k][0]}.slang"])]
    if lost:
        print(f"error: not found in the shaders, update KNOBS: {', '.join(lost)}", file=sys.stderr)
        return 1

    work = ROOT / "build" / "autotune"
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(ROOT / "shaders", work / "shaders")
    shutil.copytree(ROOT / "build" / "shaders", work / "build" / "shaders")
    build_shaders.ROOT, build_shaders.OUT_DIR, build_shaders.PROBE_TARGETS = work, work / "build" / "shaders", ()
    every_target = build_shaders.TARGETS

    def build(file: str, text: str) -> None:
        (work / file).write_text(text, encoding="utf-8")
        build_shaders.TARGETS = tuple(t for t in every_target if t[0] == file)
        with contextlib.redirect_stdout(io.StringIO()) as log:
            if build_shaders.main() != 0:
                raise SystemExit(log.getvalue())

    scenes = json.loads((args.suite / "golden_master_manifest.json").read_text(encoding="utf-8"))["scenes"]
    names = [n for n in scenes if args.all_scenes or n.startswith(TUNE)]
    report: list[dict] = []

    def score(label: str) -> None:
        rows = [gm.eval_scene(n, scenes[n], args.suite, work, args.frames, args.disable_rt, shaders=work / "build" / "shaders") for n in names]
        mean = lambda key: sum(r[key] for r in rows) / len(rows)  # noqa: E731
        report.append({"name": label, "psnr_db": mean("roi_psnr_db"), "energy": mean("roi_energy_ratio"), "sirius_ms": mean("sirius_ms"),
                       "scenes": {r["scene"]: r["roi_psnr_db"] for r in rows}})
        gain = report[-1]["psnr_db"] - report[0]["psnr_db"]
        print(f"{label:28s} {report[-1]['psnr_db']:6.2f} dB  {gain:+.2f}  energy {report[-1]['energy']:.3f}  {report[-1]['sirius_ms']:.2f} ms", flush=True)

    score("as it is")
    score("as it is, again")  # what two runs of the same shaders differ by
    for knob in args.knobs:
        file = f"shaders/{KNOBS[knob][0]}.slang"
        for value in KNOBS[knob][2]:
            build(file, moved(sources[file], KNOBS[knob][1], value))
            score(f"{knob} = {value}")
        build(file, sources[file])
    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps({"frames": args.frames, "disable_rt": args.disable_rt, "runs": report}, indent=2) + "\n", encoding="utf-8")
    shutil.rmtree(work)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
