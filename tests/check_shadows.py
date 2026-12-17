"""Solar shadow regression on a Vulkan RT device after building the Player, PAL and shaders."""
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


def scene(path, alpha, stripe=False, shared=False, empty=False):
    mats = [baker.BakedMaterial((.2, .7, .2), .9, (0, 0, 0), 0),
            baker.BakedMaterial((.8, .1, .1), .9, (0, 0, 0), 0, alpha_blend=True, base_alpha=alpha or 0)]
    records = [baker.BakedInstance(IDENTITY, 0, 1)]
    if shared:
        records.append(baker.BakedInstance((1, 0, 0, 1.25, *IDENTITY[4:]), 1, 1))
    if alpha is not None:
        records.append(baker.BakedInstance(IDENTITY, 1, 2))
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


def render(path, rt):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MALPHAS_")}
    if not rt:
        env["MALPHAS_DISABLE_RT"] = "1"
    image = path.with_suffix(".ppm")
    cmd = [BUILD / "verify/pal_posix", "--core", BUILD / "host-player/libmalphas_core.so",
           "--pak", path, "--shaders", BUILD / "shaders", "--cam-lookat", "0,0,4,0,0,0,60",
           "--sun", "1.5,0.4,1", "--max-frames", "24", "--width", "640", "--height", "360",
           "--screenshot", image, "--fixed-ev100", "0", "--no-local-lights", "--hide-ui",
           "--swarm", "0", "--headless-render"]
    log = subprocess.check_output(cmd, env=env, stderr=subprocess.STDOUT, text=True, timeout=60)
    assert ("hardware BLASes" in log) == rt, log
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


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        for hw in (False, True):
            check(Path(tmp), hw)
