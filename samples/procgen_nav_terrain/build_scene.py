"""Rebuild main.mscene through a headless Workbench. Needs build-editor, build-pal and build-shaders."""

import os
from pathlib import Path
import shutil
import sys
import tempfile

SAMPLE = Path(__file__).resolve().parent
ROOT = SAMPLE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from playtest_runner import _editor, wait_for_play_state  # noqa: E402
from run_host import build_host_command  # noqa: E402

SCALE, MATERIAL = 3, 65
SOIL = (0.11, 0.05, 0.02)
# CORNER, CHUNK_SIDE and LAYER of systems/terrain.mojo. A chunk starts at its object, whose scale is the size of a voxel.
CHUNKS = ((-16, -16), (0, -16), (-16, 0), (0, 0))
VOXEL = (1, 0.5, 1)
FRAGMENT = (0.4, 0.4, 0.4)


def author(ask) -> None:
    def send(tool, **args):
        reply = ask(dict(tool=tool, **args))
        if not reply.get("ok"):
            raise SystemExit(f"{tool} failed: {reply}")
        return reply

    def spawn(role, at, size):
        entity = send("spawn_primitive", kind="cube", x=at[0], y=at[1], z=at[2])["entity_id"]
        for component, values in ((SCALE, size), (MATERIAL, (*SOIL, 0.8, 0.0))):
            for index, value in enumerate(values):
                send("set_field", entity_id=entity, comp_id=component, field_idx=index, value=value)
        send("bind_role", entity_id=entity, role=role)
        return entity

    send("new_scene")
    for i, (x, z) in enumerate(CHUNKS):
        spawn(f"ground_{i}", (x, 0, z), VOXEL)
    fragment = spawn("fragment", (0, 1, 0), FRAGMENT)
    send("toggle_velocity", entity_id=fragment)
    send("set_visibility", entity_id=fragment, visible=0)
    send("set_camera", yaw=0.6, pitch=0.65, dist=34, target_x=0, target_y=3, target_z=0)
    send("save_scene", name="main")


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        command = build_host_command("editor", [
            "--shaders", str(ROOT / "build/shaders"), "--pak", "@builtin", "--headless-render",
            "--width", "320", "--height", "180", "--max-frames", "100000",
        ], root=ROOT)
        with _editor(command, dict(os.environ), Path(directory)) as ask:
            wait_for_play_state(ask)
            author(ask)
        shutil.copyfile(Path(directory, "main.mscene"), SAMPLE / "main.mscene")


if __name__ == "__main__":
    main()
