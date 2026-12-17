"""Check packed tangent signs on a tilted normal map through the headless Player."""
from pathlib import Path
from statistics import median
import tempfile

from check_shadows import IDENTITY, baker, quad, render


def panel(path, sign, curved, mirror):
    mesh = quad(-1, 5, 1)
    scale = 1 if sign > 0 else .5
    # Unit tangents 120 degrees apart interpolate to half length at the center.
    if curved:
        mesh.tangents = [(.5 * scale, .75**.5 * scale * (1 if x > 0 else -1), 0)
                         for x, _, _ in mesh.positions]
    else:
        mesh.tangents = [(scale, 0, 0)] * 4
    mat = baker.BakedMaterial((.45,) * 3, .8, (0, 0, 0), 0)
    world = (-2, 0, 0, 0, 0, .75, 0, 0, 0, 0, 1, 0) if mirror else IDENTITY
    tex = baker.pack_ktx2(16, 16, False, bytes((128, 235, 204, 0)) * 256, compress_bc7=False)
    baker.write_mpak([
        ("manifest.mbak", baker.MPAK_KIND_MANIFEST, baker.pack_manifest(1, 1)),
        ("materials.mmat", baker.MPAK_KIND_MMAT, baker.pack_mmat([mat])),
        ("mesh/0.mmesh", baker.MPAK_KIND_MMESH, baker.pack_mmesh(mesh)),
        ("tex/0_nrm_arm.ktx2", baker.MPAK_KIND_MTEX, tex),
        ("instances.minst", baker.MPAK_KIND_MINST, baker.pack_minst([baker.BakedInstance(world, 0, 1)])),
    ], path)


def check(folder, rt):
    for sun_y in (1, -1):
        for sign in (1, -1):
            values = []
            for curved, mirror in ((False, False), (True, False), (True, True)):
                path = folder / "panel.mpak"
                panel(path, sign, curved, mirror)
                render(path, rt, sun=f"0,{sun_y},.55")
                pixels = path.with_suffix(".ppm").read_bytes().split(b"\n", 3)[-1]
                values.append(median(pixels[3*(640*y+x)+1] for y in range(175, 186) for x in range(315, 326)))
            print("Normal map", rt, sun_y, sign, values)
            assert max(values) - min(values) <= 5
            if sign == sun_y:
                lit = values[0]
            else:
                dark = values[0]
        assert lit > dark + 50


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        for hw in (False, True):
            check(Path(tmp), hw)
