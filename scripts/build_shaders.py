#!/usr/bin/env python3
"""Compiles Slang shaders to optimized Vulkan 1.3 SPIR-V and validates with spirv-val."""

from __future__ import annotations

import shutil
import subprocess
import sys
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
    ("shaders/sirius_reuse.slang", "cs_sirius_spatial", "compute", "sirius_spatial.comp.spv", (), False),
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


def main() -> int:
    slangc = shutil.which("slangc")
    if not slangc:
        print("error: 'slangc' not found in PATH (install via pixi).", file=sys.stderr)
        return 1

    spirv_opt = shutil.which("spirv-opt")
    spirv_val = shutil.which("spirv-val")
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    use_external_opt = False
    opt_mode = "slangc -O2"

    for src_rel, entry, stage, out_name, extra_args, needs_rq in (*TARGETS, *PROBE_TARGETS):
        src = ROOT / src_rel
        dst = OUT_DIR / out_name
        caps = "spvGroupNonUniform+spvGroupNonUniformBallot" + ("+spvRayQueryKHR" if needs_rq else "")
        base_cmd = [
            slangc,
            str(src),
            "-I", str(ROOT / "shaders"),
            "-target", "spirv",
            "-profile", "spirv_1_5",
            "-capability", caps,
            "-warnings-disable", "41012",
            *extra_args,
            "-emit-spirv-directly",
            "-fvk-use-scalar-layout",
        ]
        tail_cmd = [
            "-entry", entry,
            "-stage", stage,
            "-o", str(dst),
        ]

        if not use_external_opt:
            cmd = [*base_cmd, "-O2", *tail_cmd]
            print("+", " ".join(cmd))
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                if "failed to load downstream compiler 'spirv-opt'" in res.stderr:
                    use_external_opt = True
                    opt_mode = "spirv-opt -O" if spirv_opt else "slangc -O0 (no spirv-opt)"
                else:
                    if res.stdout:
                        sys.stdout.write(res.stdout)
                    if res.stderr:
                        sys.stderr.write(res.stderr)
                    return res.returncode

        if use_external_opt:
            cmd = [*base_cmd, "-O0", *tail_cmd]
            print("+", " ".join(cmd))
            subprocess.run(cmd, check=True)
            if spirv_opt:
                opt_cmd = [
                    spirv_opt,
                    "-O",
                    "--target-env=vulkan1.3",
                    "--scalar-block-layout",
                    str(dst),
                    "-o", str(dst),
                ]
                print("+", " ".join(opt_cmd))
                subprocess.run(opt_cmd, check=True)

        if spirv_val:
            subprocess.run(
                [spirv_val, "--target-env", "vulkan1.3", "--scalar-block-layout", str(dst)],
                check=True,
            )

    print(
        f"PASS SHADERS | compiled {len(TARGETS)} SPIR-V modules ({opt_mode}) "
        f"into {OUT_DIR.relative_to(ROOT)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
