"""Check red, dark and green regions in the actual Player after building PAL, shaders and Player."""
from pathlib import Path
from statistics import median
import tempfile

from check_shadows import render
from test_emission_bench import baker, panel


def check(folder):
    for blend in (False, True):
        for kind in ("png", "ktx2"):
            path = panel(folder, kind, blend)
            pak = folder / f"{kind}-{blend}.mpak"
            baker.bake_gltf_to_mpak(path, pak, instanced=blend)
            for rt in (False, True):
                render(pak, rt)
                rgb = pak.with_suffix(".ppm").read_bytes().split(b"\n", 3)[-1]
                left, center, right = [tuple(median(rgb[3*(640*y+x)+c] for y in range(175, 186)
                                                     for x in range(cx-5, cx+6)) for c in range(3))
                                       for cx in (150, 320, 490)]
                print(kind, "blend", blend, "RT", rt, left, center, right)
                assert left[0] > max(center[0], left[1], left[2]) + 50
                assert right[1] > max(center[1], right[0], right[2]) + 50


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
