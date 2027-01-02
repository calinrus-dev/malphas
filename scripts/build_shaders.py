#!/usr/bin/env python3
"""Compiles Slang shaders to optimized Vulkan 1.3 SPIR-V and validates with spirv-val.

Modules build in parallel. `build/shaders.json` records what each one was built from, and a module whose
sources, output and toolchain still match is kept. `--force` rebuilds all of them.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "build" / "shaders"

TARGETS = (
    ("deps/stolas/shaders/ui_sdf.slang", "vs_ui", "vertex", "ui_sdf.vert.spv", (), False),
    ("shaders/workbench_ui.slang", "fs_workbench", "fragment", "ui_sdf.frag.spv", (), False),
    ("deps/stolas/shaders/ui_blur.slang", "cs_ui_backdrop_blur", "compute", "ui_blur.comp.spv", (), False),
    ("shaders/visibility.slang", "vs_main", "vertex", "visibility.vert.spv", (), False),
    ("shaders/visibility.slang", "fs_main", "fragment", "visibility.frag.spv", (), False),
    ("shaders/visibility_resolve.slang", "vs_resolve", "vertex", "visibility_resolve.vert.spv", (), False),
    ("shaders/visibility_resolve.slang", "fs_resolve", "fragment", "visibility_resolve.frag.spv", (), False),
    ("shaders/visibility_resolve.slang", "fs_resolve", "fragment", "visibility_resolve_rt.frag.spv", ("-DUSE_HW_RAY_QUERY=1",), True),
    ("shaders/visibility_resolve.slang", "fs_resolve", "fragment", "visibility_resolve_voxel.frag.spv", ("-DVOXEL_SHADOWS=1",), False),
    ("shaders/visibility_resolve.slang", "fs_resolve", "fragment", "visibility_resolve_voxel_rt.frag.spv", ("-DVOXEL_SHADOWS=1", "-DUSE_HW_RAY_QUERY=1"), True),
    ("shaders/motion_gbuf.slang", "vs_motion", "vertex", "motion_gbuf.vert.spv", (), False),
    ("shaders/motion_gbuf.slang", "fs_motion", "fragment", "motion_gbuf.frag.spv", (), False),
    ("shaders/motion_gbuf.slang", "cs_build_half_gbuf", "compute", "half_gbuf.comp.spv", (), False),
    ("shaders/tonemap_post.slang", "vs_tonemap", "vertex", "tonemap_post.vert.spv", (), False),
    ("shaders/tonemap_post.slang", "fs_tonemap", "fragment", "tonemap_post.frag.spv", (), False),
    ("shaders/taa.slang", "vs_taa", "vertex", "taa.vert.spv", (), False),
    ("shaders/taa.slang", "fs_taa", "fragment", "taa.frag.spv", (), False),
    ("shaders/bloom.slang", "vs_bloom", "vertex", "bloom.vert.spv", (), False),
    ("shaders/bloom.slang", "fs_bloom_down", "fragment", "bloom_down.frag.spv", (), False),
    ("shaders/bloom.slang", "fs_bloom_up", "fragment", "bloom_up.frag.spv", (), False),
    ("shaders/exposure.slang", "cs_exposure_hist", "compute", "exposure_hist.comp.spv", (), False),
    ("shaders/exposure.slang", "cs_exposure_adapt", "compute", "exposure_adapt.comp.spv", (), False),
    ("shaders/volumetrics.slang", "cs_volumetrics", "compute", "volumetrics.comp.spv", (), False),
    ("shaders/volumetrics.slang", "cs_volumetrics", "compute", "volumetrics_rt.comp.spv", ("-DUSE_HW_RAY_QUERY=1",), True),
    ("shaders/scene_scatter.slang", "cs_apply_dirty_instances", "compute", "scene_scatter.comp.spv", (), False),
    ("shaders/hiz_build.slang", "cs_hiz_downsample", "compute", "hiz_build.comp.spv", (), False),
    ("shaders/cull_hiz.slang", "cs_cull_phase1", "compute", "cull_hiz_p1.comp.spv", (), False),
    ("shaders/cull_hiz.slang", "cs_cull_phase2", "compute", "cull_hiz_p2.comp.spv", (), False),
    ("shaders/sirius_guide.slang", "cs_sirius_update", "compute", "sirius_guide.comp.spv", (), False),
    ("shaders/sirius_guide.slang", "cs_sirius_update", "compute", "sirius_guide_rt.comp.spv", ("-DUSE_HW_RAY_QUERY=1",), True),
    ("shaders/sirius_guide.slang", "cs_sirius_commit", "compute", "sirius_guide_commit.comp.spv", (), False),
    ("shaders/sirius_guide.slang", "cs_sirius_invalidate", "compute", "sirius_invalidate.comp.spv", (), False),
    ("shaders/sdf_clipmap.slang", "cs_sdf_clipmap_update", "compute", "sdf_clipmap.comp.spv", (), False),
    ("shaders/sirius_light_tiles.slang", "cs_sirius_light_tiles", "compute", "sirius_light_tiles.comp.spv", (), False),
    ("shaders/sirius_restir.slang", "cs_sirius_restir", "compute", "sirius_restir.comp.spv", (), False),
    ("shaders/sirius_restir.slang", "cs_sirius_restir", "compute", "sirius_restir_rt.comp.spv", ("-DUSE_HW_RAY_QUERY=1",), True),
    ("shaders/sirius_reuse.slang", "cs_sirius_temporal", "compute", "sirius_temporal.comp.spv", (), False),
    ("shaders/sirius_reuse.slang", "cs_sirius_spatial", "compute", "sirius_spatial_rt.comp.spv", ("-DUSE_HW_RAY_QUERY=1",), True),
    ("shaders/sirius_denoise.slang", "cs_sirius_denoise", "compute", "sirius_denoise.comp.spv", (), False),
    ("shaders/shadow_ao.slang", "cs_shadow_ao_trace", "compute", "shadow_ao.comp.spv", (), False),
    ("shaders/shadow_ao.slang", "cs_shadow_ao_trace", "compute", "shadow_ao_rt.comp.spv", ("-DUSE_HW_RAY_QUERY=1",), True),
    ("shaders/shadow_ao.slang", "cs_shadow_ao_filter", "compute", "shadow_ao_filter.comp.spv", (), False),
    ("shaders/specular_rt.slang", "cs_specular_trace", "compute", "specular_ssr.comp.spv", (), False),
    ("shaders/specular_rt.slang", "cs_specular_trace", "compute", "specular_rt.comp.spv", ("-DUSE_HW_RAY_QUERY=1",), True),
    ("shaders/specular_rt.slang", "cs_specular_denoise", "compute", "specular_denoise.comp.spv", (), False),
    ("shaders/forward_alpha.slang", "vs_forward_alpha", "vertex", "forward_alpha.vert.spv", (), False),
    ("shaders/forward_alpha.slang", "fs_forward_alpha", "fragment", "forward_alpha.frag.spv", (), False),
    ("shaders/gpu_swarm.slang", "cs_swarm_init", "compute", "gpu_swarm_init.comp.spv", (), False),
    ("shaders/gpu_swarm.slang", "cs_swarm_step", "compute", "gpu_swarm_step.comp.spv", (), False),
    ("shaders/voxel_grid.slang", "cs_voxel_grid", "compute", "voxel_grid.comp.spv", ("-DVOXEL_GRID_BUILD=1",), False),
    ("shaders/particles_vfx.slang", "cs_particles_emit", "compute", "particles_emit.comp.spv", (), False),
    ("shaders/particles_vfx.slang", "cs_particles_step", "compute", "particles_step.comp.spv", (), False),
    ("shaders/particles_vfx.slang", "vs_particles", "vertex", "particles.vert.spv", (), False),
    ("shaders/particles_vfx.slang", "fs_particles", "fragment", "particles.frag.spv", (), False),
    ("shaders/rt_tlas_instances.slang", "cs_build_tlas_instances", "compute", "rt_tlas_instances.comp.spv", (), False),
    ("shaders/ibl_prefilter.slang", "cs_ibl_prefilter", "compute", "ibl_prefilter.comp.spv", (), False),
    ("shaders/skinning.slang", "cs_skin_mesh", "compute", "skinning.comp.spv", (), False),
)

PROBE_TARGETS = (
    ("tests/guide_probe.slang", "cs_probe", "compute", "guide_probe.comp.spv", (), False),
)


class Module:
    """One SPIR-V output, with the text its commands printed and the record that keeps it."""

    def __init__(self, slangc: str, src_rel: str, entry: str, stage: str, out_name: str, extra_args: tuple[str, ...], needs_rq: bool):
        self.name = out_name
        self.dst = OUT_DIR / out_name
        caps = "spvGroupNonUniform+spvGroupNonUniformBallot" + ("+spvRayQueryKHR" if needs_rq else "")
        self.base_cmd = [
            slangc,
            str(ROOT / src_rel),
            "-I", str(ROOT / "shaders"),
            "-target", "spirv",
            "-profile", "spirv_1_5",
            "-capability", caps,
            "-warnings-disable", "41012",
            *extra_args,
            "-emit-spirv-directly",
            "-fvk-use-scalar-layout",
        ]
        self.tail_cmd = [
            "-entry", entry,
            "-stage", stage,
            "-o", str(self.dst),
        ]
        self.log: list[tuple[str, str]] = []
        self.record: dict[str, object] | None = None

    def _run(self, cmd: list[str], *unlogged: str, echo: bool = True) -> None:
        res = subprocess.run([*cmd, *unlogged], capture_output=True, text=True)
        self.log.append(((f"+ {' '.join(cmd)}\n" if echo else "") + res.stdout, res.stderr))
        if res.returncode:
            raise subprocess.CalledProcessError(res.returncode, cmd)

    def compile(self, opt_level: str, spirv_opt: str | None, spirv_val: str | None) -> None:
        started = time.time_ns()
        with tempfile.TemporaryDirectory(prefix="malphas_shader_") as tmp:
            depfile = Path(tmp) / "deps.d"
            self._run([*self.base_cmd, opt_level, *self.tail_cmd], "-depfile", str(depfile))
            # Make syntax: "output: source include...", with blanks escaped and `$` doubled.
            deps = shlex.split(depfile.read_text(encoding="utf-8").replace("$$", "$"))[1:]
        if opt_level == "-O0" and spirv_opt:
            self._run([
                spirv_opt,
                "-O",
                "--target-env=vulkan1.3",
                "--scalar-block-layout",
                str(self.dst),
                "-o", str(self.dst),
            ])
        if spirv_val:
            self._run([spirv_val, "--target-env", "vulkan1.3", "--scalar-block-layout", str(self.dst)], echo=False)
        # slangc may have missed the last edit of a source saved during the build. Hash first, so that an
        # edit after the check no longer matches the record.
        record = {"cmd": [*self.base_cmd, *self.tail_cmd], "deps": deps, "sha256": self._digest(deps)}
        if all(os.stat(dep).st_mtime_ns < started for dep in deps):
            self.record = record

    def _digest(self, deps: list[str]) -> str:
        files = hashlib.sha256()
        for path in (*deps, self.dst):
            files.update(hashlib.sha256(Path(path).read_bytes()).digest())
        return files.hexdigest()

    def is_current(self, record: dict[str, object] | None) -> bool:
        if record is None or record["cmd"] != [*self.base_cmd, *self.tail_cmd]:
            return False
        try:
            return record["sha256"] == self._digest(record["deps"])
        except FileNotFoundError:
            return False


def find_opt_level(module: Module) -> str:
    """Returns -O2, or -O0 when slangc cannot load its own spirv-opt and the external one has to run."""
    cmd = [*module.base_cmd, "-O2", *module.tail_cmd]
    if "failed to load downstream compiler 'spirv-opt'" not in subprocess.run(cmd, capture_output=True, text=True).stderr:
        return "-O2"
    print("+", " ".join(cmd))
    return "-O0"


def toolchain_id(slangc: str, *tools: str | None) -> list[list[object]]:
    libs = sorted((Path(slangc).resolve().parent.parent / "lib").glob("libslang*"))
    paths = [Path(p).resolve() for p in (__file__, slangc, *tools, *libs) if p]
    return [[str(p), p.stat().st_size, p.stat().st_mtime_ns] for p in paths]


def main(force: bool = False) -> int:
    slangc = shutil.which("slangc")
    if not slangc:
        print("error: 'slangc' not found in PATH (install via pixi).", file=sys.stderr)
        return 1

    spirv_opt = shutil.which("spirv-opt")
    spirv_val = shutil.which("spirv-val")
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    cache_path = OUT_DIR.with_suffix(".json")
    try:
        cache = json.loads(cache_path.read_bytes()) if cache_path.is_file() and not force else {}
    except ValueError:  # Truncated or overwritten: rebuild every module
        cache = {}
    toolchain = toolchain_id(slangc, spirv_opt, spirv_val)
    if cache.get("toolchain") != toolchain:
        cache = {"toolchain": toolchain, "opt_level": None, "modules": {}}
    records = cache["modules"]

    modules = [Module(slangc, *target) for target in (*TARGETS, *PROBE_TARGETS)]
    stale = [m for m in modules if not m.is_current(records.get(m.name))]
    if stale and cache["opt_level"] is None:
        cache["opt_level"] = find_opt_level(stale[0])
    opt_level = cache["opt_level"]

    with ThreadPoolExecutor(getattr(os, "process_cpu_count", os.cpu_count)()) as pool:
        jobs = [pool.submit(m.compile, opt_level, spirv_opt, spirv_val) for m in stale]
        for module, job in zip(stale, jobs):
            error = job.exception()
            for stdout, stderr in module.log:
                print(stdout, end="", flush=True)
                print(stderr, end="", file=sys.stderr)
            records[module.name] = module.record
            if error:
                pool.shutdown(cancel_futures=True)
                break

    partial = cache_path.with_suffix(".json.tmp")
    partial.write_text(json.dumps(cache), encoding="utf-8")
    partial.replace(cache_path)
    if stale and error:
        if isinstance(error, subprocess.CalledProcessError) and opt_level == "-O2" and error.cmd[0] == slangc:
            return error.returncode
        raise error

    compiled = sum(target[3] in {m.name for m in stale} for target in TARGETS)
    kept = f", kept {len(TARGETS) - compiled}" if compiled < len(TARGETS) else ""
    opt_mode = "slangc -O2" if opt_level == "-O2" else "spirv-opt -O" if spirv_opt else "slangc -O0 (no spirv-opt)"
    print(
        f"PASS SHADERS | compiled {compiled} SPIR-V modules{kept} ({opt_mode}) "
        f"into {OUT_DIR.relative_to(ROOT)}"
    )
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Compile the SPIR-V modules whose sources changed.")
    parser.add_argument("--force", action="store_true", help="Rebuild every module")
    raise SystemExit(main(force=parser.parse_args().force))
