"""Rebuild yard.mscene and vault.mscene through a headless Workbench, or compare them with --check.

Needs build-editor, build-pal and build-shaders.
"""

import argparse
import os
from pathlib import Path
import shutil
import struct
import sys
import tempfile

SAMPLE = Path(__file__).resolve().parent
ROOT = SAMPLE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from playtest_runner import _editor, wait_for_play_state  # noqa: E402
from run_host import build_host_command  # noqa: E402

SCALE, MATERIAL = 3, 65
COLLIDER_NONE = 4
STONE, SLATE, CLAY = (0.42, 0.43, 0.46), (0.16, 0.18, 0.22), (0.50, 0.30, 0.18)
RED, GREEN = (0.90, 0.02, 0.02), (0.05, 0.75, 0.20)

# Center, size and color
ROOM = (
    ((0, -0.15, 0), (20, 0.3, 20), STONE),
    ((10, 1.5, 0), (0.4, 3, 20), SLATE),
    ((-10, 1.5, 0), (0.4, 3, 20), SLATE),
    ((0, 1.5, -10), (20, 3, 0.4), SLATE),
    ((0, 1.5, 10), (20, 3, 0.4), SLATE),
)
START = (0, 0.915, 8)  # Where the capsule of CharacterConfig.humanoid() rests
# tests/test_fps_integration.py turns 0 or 45 degrees to each foe, as seen from START.
SCENES = {
    "yard": {"cover": (3, 1, 1), "exit": (0, 0.03, 0), "foes": ((0, 0.9, 2.5), (-6.72, 0.9, 1.28))},
    "vault": {"cover": (3, 1, -3), "foes": ((0, 0.9, 1), (-6.36, 0.9, 1.64), (7.07, 0.9, 0.93))},
}


def author(ask, name: str) -> None:
    def send(tool, **args):
        reply = ask(dict(tool=tool, **args))
        if not reply.get("ok"):
            raise SystemExit(f"{tool} failed: {reply}")
        return reply

    def cube(at, size, color, glow=0.0, role="", solid=True):
        entity = send("spawn_primitive", kind="cube", x=at[0], y=at[1], z=at[2])["entity_id"]
        surface = dict(enumerate((*color, 0.7, 0.0))) | dict(enumerate((*color, glow), 6))
        for component, values in ((SCALE, dict(enumerate(size))), (MATERIAL, surface)):
            for index, value in values.items():
                send("set_field", entity_id=entity, comp_id=component, field_idx=index, value=value)
        if not solid:
            send("add_collider", entity_id=entity)
            send("set_scene_choice", entity_id=entity, field="shape", value=COLLIDER_NONE)
        if role:
            send("bind_role", entity_id=entity, role=role)

    scene = SCENES[name]
    send("new_scene")
    for box in ROOM:
        cube(*box)
    cube(scene["cover"], (1.5, 2, 1.5), CLAY)
    cube(START, (0.01, 0.01, 0.01), STONE, role="player", solid=False)  # A role needs an object that is drawn.
    for i, at in enumerate(scene["foes"]):
        cube(at, (0.8, 1.8, 0.8), RED, 0.6, f"foe_{i}")
    if "exit" in scene:
        cube(scene["exit"], (1.6, 0.06, 1.6), GREEN, 0.5, "exit", solid=False)
    send("set_camera", yaw=0, pitch=0, dist=0.2, target_x=0, target_y=START[1] + 0.65, target_z=START[2] - 0.2)
    send("save_scene", name=name)


def content(file: Path) -> bytes:
    """The bytes of a scene without the change epoch, which counts the frames of the editor, and the checksums over it."""
    data = bytearray(file.read_bytes())
    snapshot = struct.unpack_from("<Q", data, 72)[0]  # MsceneHeader.payload_offset
    for start, size in ((88, 8), (snapshot + 20, 4), (len(data) - 8, 8)):
        data[start:start + size] = bytes(size)
    return bytes(data)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if a committed scene differs, and write nothing")
    check = parser.parse_args().check
    command = build_host_command("editor", [
        "--shaders", str(ROOT / "build/shaders"), "--pak", "@builtin", "--headless-render",
        "--width", "320", "--height", "180", "--max-frames", "100000",
    ], root=ROOT)
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        with _editor(command, dict(os.environ), Path(directory)) as ask:
            wait_for_play_state(ask)
            for name in SCENES:
                author(ask, name)
        built = {SAMPLE / f"{name}.mscene": Path(directory, f"{name}.mscene") for name in SCENES}
        if check:
            stale = [file.name for file, new in built.items() if content(file) != content(new)]
            if stale:
                raise SystemExit(f"{', '.join(stale)}: not what build_scenes.py writes. Run it without --check")
            return
        for file, new in built.items():
            shutil.copyfile(new, file)


if __name__ == "__main__":
    main()
