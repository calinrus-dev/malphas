"""Solar and local shadow regressions on a Vulkan RT device after building the Player, PAL and shaders."""
import math
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import malphas_baker as baker

BUILD = ROOT / "build"
IDENTITY = (1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0)


def quad(z, size, material):
    points = [(x * size, y * size, z) for x, y in ((-1, -1), (1, -1), (1, 1), (-1, 1))]
    return baker.BakedMesh(str(material), points, [(0, 0, 1)] * 4, [(0, 0), (1, 0), (1, 1), (0, 1)],
                           [(1, 0, 0)] * 4, [0, 1, 2, 2, 3, 0], material)


def scene(path, alpha, stripe=False, shared=False, empty=False, behind=False):
    mats = [baker.BakedMaterial((.2, .7, .2), .9, (0, 0, 0), 0),
            baker.BakedMaterial((.8, .1, .1), .9, (0, 0, 0), 0, alpha_blend=True, base_alpha=alpha or 0)]
    records = [baker.BakedInstance(IDENTITY, 0, 1)]
    if shared:
        records.append(baker.BakedInstance((1, 0, 0, 1.25, *IDENTITY[4:]), 1, 1))
    if alpha is not None:
        # Extend the ray from the receiver through the light at (1.5, 0.4, 1).
        world = (1, 0, 0, 2.25, 0, 1, 0, .6, 0, 0, 1, 1.5) if behind else IDENTITY
        records.append(baker.BakedInstance(world, 1, 2))
    entries = [
        ("manifest.mbak", baker.MPAK_KIND_MANIFEST, baker.pack_manifest(2, 2)),
        ("materials.mmat", baker.MPAK_KIND_MMAT, baker.pack_mmat(mats)),
        ("materials_flags.bin", baker.MPAK_KIND_MAT_FLAGS, baker.pack_mat_flags(mats)),
        ("mesh/0.mmesh", baker.MPAK_KIND_MMESH, baker.pack_mmesh(quad(-1, 5, 1))),
        ("mesh/1.mmesh", baker.MPAK_KIND_MMESH, baker.pack_mmesh(quad(0, .63, 1 if shared else 2))),
        ("instances.minst", baker.MPAK_KIND_MINST, baker.pack_minst(records)),
    ]
    if stripe or empty:
        pixels = b"".join(bytes((200, 30, 30, 255 if stripe and i % 4 == 0 else 0)) for i in range(16))
        entries.append(("tex/1_albedo.mtex", baker.MPAK_KIND_MTEX,
                        baker.pack_mtex(4, 4, baker.MTEX_FMT_RGBA8_SRGB, pixels)))
    baker.write_mpak(entries, path)


def render(path, rt, adapter=None, kind=1, flags=3, count=1, shadows=True, authored=False, sun="1.5,0.4,1"):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MALPHAS_")}
    if not rt:
        env["MALPHAS_DISABLE_RT"] = "1"
    image = path.with_suffix(".ppm")
    player = BUILD / "host-player/libmalphas_core.so"
    cmd = [BUILD / "verify/pal_posix", "--core", adapter or player,
           "--pak", path, "--shaders", BUILD / "shaders", "--cam-lookat", "0,0,4,0,0,0,60",
           "--max-frames", "24", "--width", "640", "--height", "360",
           "--screenshot", image, "--fixed-ev100", "0", "--hide-ui",
           "--swarm", "0", "--headless-render"]
    if not authored:
        cmd.extend(["--sun", sun])
        if not adapter:
            cmd.append("--no-local-lights")
    if adapter:
        env.update(LIGHT_PLAYER=str(player), LIGHT_COUNT=str(count), LIGHT_PROBE=f"{kind} {flags} {int(shadows)}",
                   MALPHAS_GPU_TELEMETRY="1")
    log = subprocess.check_output(cmd, env=env, stderr=subprocess.STDOUT, text=True, timeout=60)
    assert ("hardware BLASes" in log) == rt, log
    if adapter:
        active = rt and flags == 3 and shadows
        assert f"LOCAL_SHADOWS | resolve_rt={int(active)}" in log, log
    pixels = image.read_bytes().split(b"\n", 3)[-1]
    assert len(pixels) == 640 * 360 * 3
    return [median(pixels[3 * (640*y + x) + 1] for y in range(200, 211) for x in range(cx-5, cx+6))
            for cx in (202, 226, 470)]


def check(folder, rt):
    samples = {}
    for name, args in (("absent", (None,)), ("zero", (0,)), ("empty", (1, False, False, True)), ("full", (1,)),
                       ("stripe", (1, True)), ("shared", (1, True, True))):
        path = folder / (name + ".mpak")
        scene(path, *args)
        samples[name] = render(path, rt)
    print("RT" if rt else "SDF", samples)
    for i in (0, 1):
        lit, dark = samples["absent"][i], samples["full"][i]
        assert lit - dark > 30
        for name in ("zero", "empty", "stripe", "shared"):
            expected = lit if name in ("zero", "empty") or (rt and i == 1) else dark
            assert abs(samples[name][i] - expected) <= 8, (name, i, samples)
    assert max(abs(s[2] - samples["absent"][2]) for s in samples.values()) <= 4


def check_local(folder):
    adapter = folder / "lights.so"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-O2", "-fPIC", "-shared",
                    "-Wall", "-Wextra", "-Werror", "-DMALPHAS_SHADOW_PROBE", "-I", ROOT / "pal",
                    "-I", ROOT / "deps/stolas/pal", "-I", ROOT / "deps/phoenix/pal",
                    ROOT / "bench/lights_player.c", "-o", adapter, "-ldl"], check=True)
    solid = folder / "full.mpak"
    behind = folder / "behind.mpak"
    scene(behind, 1, behind=True)
    for kind in (0, 1, 2):
        lit = render(solid, True, adapter, kind, flags=1)[1]
        dark = render(solid, True, adapter, kind)[1]
        far = render(behind, True, adapter, kind)[1]
        edge, hole, _ = render(folder / "stripe.mpak", True, adapter, kind)
        print("Local", kind, lit, dark, far, edge, hole)
        assert lit - dark > 30 and abs(edge - dark) <= 8 and abs(hole - lit) <= 8
        assert abs(far - (dark if kind == 0 else lit)) <= 8
        for args, expected in ((dict(count=6), dark), (dict(count=7), lit), (dict(shadows=False), lit)):
            assert abs(render(solid, True, adapter, kind, **args)[1] - expected) <= 8
    assert abs(render(solid, False, adapter)[1] - render(solid, False, adapter, flags=1)[1]) <= 4


def check_import(folder):
    from test_punctual_bench import fixture, node
    # Rotate local -Z toward the receiver. The point and spot share a position.
    q = (-.4, 1.5, 0, math.hypot(1.5, .4, 1) + 1)
    parent = {"translation": [1.5, .4, 1], "rotation": [v/math.hypot(*q) for v in q], "children": [2]}
    cases = {"point": {"type": "point", "intensity": 100},
             "spot": {"type": "spot", "intensity": 100, "spot": {"innerConeAngle": .2, "outerConeAngle": .33}},
             "sun": {"type": "directional", "intensity": 6},
             "dark": {"type": "point", "intensity": 0},
             "short": {"type": "point", "intensity": 100, "range": 2}}
    for name, light in cases.items():
        path = fixture(folder, [light], [parent, node(0)])
        baker.bake_gltf_to_mpak(path, folder / (name + ".mpak"), instanced=name != "sun")
    # The last light must survive the glTF, pack and PAL path without the benchmark adapter.
    lights = [cases["dark"], cases["point"]]
    for count in (257, 1024):
        nodes = [dict(parent, children=list(range(2, count + 2))), *([node(0)] * (count - 1)), node(1)]
        path = fixture(folder, lights, nodes)
        baker.bake_gltf_to_mpak(path, folder / f"tail-{count}.mpak", instanced=True)
    for rt in (True, False):
        samples = {k: render(folder / (k + ".mpak"), rt, authored=True) for k in cases}
        print("Imported lights", rt, samples)
        dark = samples["dark"][1]
        assert dark < 90 and abs(samples["short"][1] - dark) <= 5
        assert min(samples[k][1] for k in ("point", "spot", "sun")) > dark + 50
        assert samples["point"][2] > samples["spot"][2] + 50
        for count in (257, 1024):
            tail = render(folder / f"tail-{count}.mpak", rt, authored=True)
            print("Imported tail", rt, count, tail)
            assert max(abs(a - b) for a, b in zip(tail, samples["point"])) <= 5


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        for hw in (False, True):
            check(Path(tmp), hw)
        check_local(Path(tmp))
        check_import(Path(tmp))
