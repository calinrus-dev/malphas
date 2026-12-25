"""Rebuild main.mscene through a headless Workbench. Needs build-editor, build-pal and build-shaders."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

SAMPLE = Path(__file__).resolve().parent
ROOT = SAMPLE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from malphas_ctl import _ipc_request  # noqa: E402
from run_host import build_host_command  # noqa: E402

SCALE, MATERIAL, CAMERA = 3, 65, 66
COLLIDER_NONE = 4
STONE, SLATE, TEAL, CLAY = (0.42, 0.43, 0.46), (0.16, 0.18, 0.22), (0.02, 0.42, 0.46), (0.50, 0.30, 0.18)

# Center, size and color. The inner face of the teal wall, x = 4.8, is what tests/test_playable_slice.py walks into.
BOXES = (
    ((0, -0.15, 0), (10.4, 0.3, 10.4), STONE),
    ((5, 1.25, 0), (0.4, 2.5, 10), TEAL),
    ((-5, 1.25, 0), (0.4, 2.5, 10), SLATE),
    ((0, 1.25, -5), (10.4, 2.5, 0.4), SLATE),
    ((0, 0.3, 5), (10.4, 0.6, 0.4), SLATE),
    ((-2.6, 0.15, -2.4), (2.4, 0.3, 2.4), CLAY),
    ((-2.6, 0.7, -2.9), (1.0, 1.4, 1.0), CLAY),
    ((1.8, 0.9, -2.6), (0.8, 1.8, 0.8), CLAY),
)

# Role, primitive, center, size, color and emissive strength. The test walks along z = 0 over the pad and into beacon_0.
VIOLET, GREEN, BLUE = (0.80, 0.03, 0.75), (0.05, 0.75, 0.20), (0.08, 0.10, 0.90)
REACTIVE = (
    ("beacon_0", "sphere", (3.0, 0.9, 0), (0.4, 0.4, 0.4), VIOLET, 3.0),
    ("beacon_1", "sphere", (-1.9, 1.2, -1.8), (0.4, 0.4, 0.4), VIOLET, 3.0),
    ("beacon_2", "sphere", (1.8, 0.9, -3.9), (0.4, 0.4, 0.4), VIOLET, 3.0),
    ("checkpoint", "cube", (1.2, 0.05, 0), (1.1, 0.1, 1.1), GREEN, 0.5),
    ("drone", "sphere", (-4.1, 1.0, -3.0), (0.5, 0.35, 0.5), BLUE, 0.9),
)


def author(ipc: str) -> None:
    def send(tool, **args):
        reply = _ipc_request(ipc, dict(tool=tool, **args))
        if not reply.get("ok"):
            raise SystemExit(f"{tool} failed: {reply}")
        return reply

    def spawn(kind, at):
        return send("spawn_primitive", kind=kind, x=at[0], y=at[1], z=at[2])["entity_id"]

    def fields(entity, component, values):
        for index, value in values.items():
            send("set_field", entity_id=entity, comp_id=component, field_idx=index, value=value)

    def solid(kind, at, size, color, roughness=0.7):
        entity = spawn(kind, at)
        fields(entity, SCALE, dict(enumerate(size)))
        fields(entity, MATERIAL, dict(enumerate((*color, roughness, 0.0))))
        return entity

    send("new_scene")
    for at, size, color in BOXES:
        solid("cube", at, size, color)
    send("toggle_velocity", entity_id=solid("cube", (2.9, 2.0, -2.2), (0.7, 0.7, 0.7), CLAY))

    # The character controller sweeps its own capsule, so the avatar has no body that it could hit. It starts in the air
    # and falls to the floor.
    avatar = solid("sphere", (0, 1.4, 0), (0.7, 1.8, 0.7), (0.95, 0.20, 0.02), 0.45)
    send("add_collider", entity_id=avatar)
    send("set_scene_choice", entity_id=avatar, field="shape", value=COLLIDER_NONE)
    send("bind_role", entity_id=avatar, role="move")

    # systems/arena.mojo and systems/drone.mojo find these by role. They have no collider, so the player walks into them.
    for role, kind, at, size, color, strength in REACTIVE:
        entity = solid(kind, at, size, color)
        fields(entity, MATERIAL, dict(zip(range(6, 10), (*color, strength))))
        send("add_collider", entity_id=entity)
        send("set_scene_choice", entity_id=entity, field="shape", value=COLLIDER_NONE)
        send("bind_role", entity_id=entity, role=role)

    camera = spawn("camera", (0, 2.3, 4.1))
    fields(camera, CAMERA, {1: 55, 7: 0.22, 8: 4.2})
    send("set_camera", yaw=0, pitch=0.22, dist=4.2, target_x=0, target_y=1.37, target_z=0)
    send("save_scene", name="main")


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        ipc = f"{directory}/ipc.sock"
        cmd = build_host_command("editor", [
            "--shaders", str(ROOT / "build/shaders"), "--pak", "@builtin", "--headless-render",
            "--width", "320", "--height", "180", "--max-frames", "100000", "--ai-ipc", ipc,
        ], root=ROOT)
        with subprocess.Popen(cmd, cwd=directory, stdout=subprocess.DEVNULL) as workbench:
            try:
                while not Path(ipc).exists() and workbench.poll() is None:
                    time.sleep(0.05)
                author(ipc)
            finally:
                workbench.terminate()
        shutil.copyfile(f"{directory}/main.mscene", SAMPLE / "main.mscene")


if __name__ == "__main__":
    main()
