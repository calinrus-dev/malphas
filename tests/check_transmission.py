"""Measure transmission against two backgrounds, an opaque depth control and a shadow receiver."""
from pathlib import Path
from statistics import median
import tempfile

from check_shadows import IDENTITY, baker, quad, render


def scene(path, factor, green=False, behind=False, glow=False, shadow=False):
    light = (0, 0, 0) if shadow else ((0, 1, 0) if green else (1, 0, 0))
    mats = [baker.BakedMaterial((.2, .7, .2) if shadow else (.01,)*3, .9, light, 0),
            baker.BakedMaterial((.22,)*3, .3, (0, 0, int(glow)), 0, transmission=max(0, factor))]
    records = [baker.BakedInstance(IDENTITY, 0, 1)]
    if factor >= 0:
        records.append(baker.BakedInstance(IDENTITY, 1, 2))
    baker.write_mpak([
        ("manifest.mbak", baker.MPAK_KIND_MANIFEST, baker.pack_manifest(2, 2)),
        ("materials.mmat", baker.MPAK_KIND_MMAT, baker.pack_mmat(mats)),
        ("materials_flags.bin", baker.MPAK_KIND_MAT_FLAGS, baker.pack_mat_flags(mats)),
        ("mesh/0.mmesh", baker.MPAK_KIND_MMESH, baker.pack_mmesh(quad(-1, 5, 1))),
        ("mesh/1.mmesh", baker.MPAK_KIND_MMESH, baker.pack_mmesh(quad(-2 if behind else 0, .63, 2))),
        ("instances.minst", baker.MPAK_KIND_MINST, baker.pack_minst(records)),
    ], path)


def check(folder, rt):
    def measure(name, factor, **kwargs):
        path = folder / f"{name}-{int(rt)}.mpak"
        scene(path, factor, **kwargs)
        samples = render(path, rt)
        pixels = path.with_suffix(".ppm").read_bytes().split(b"\n", 3)[-1]
        center = tuple(median(pixels[3*(640*y+x)+c] for y in range(175, 186)
                              for x in range(315, 326)) for c in range(3))
        print(rt, name, center, samples[1])
        return samples[1] if kwargs.get("shadow") else center

    ref = measure("reference", -1)
    red = measure("red", 1)
    green = measure("green", 1, green=True)
    dark = measure("opaque", 0)
    rear = measure("rear", 1, behind=True)
    blue = measure("emission", 1, glow=True)
    assert red[0] > max(red[1], dark[0]) + 50
    assert green[1] > max(green[0], dark[1]) + 50
    assert max(abs(a - b) for a, b in zip(ref, rear)) <= 5
    assert blue[2] > red[2] + 80
    # Current shadow rays use binary occlusion even when the visible surface transmits.
    lit, solid, glass = [measure(name, f, shadow=True) for name, f in (("lit", -1), ("solid", 0), ("glass", 1))]
    assert lit > solid + 30 and abs(glass - solid) <= 5


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        for hw in (False, True):
            check(Path(tmp), hw)
