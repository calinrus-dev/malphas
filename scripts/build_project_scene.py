"""Rebuild main.mscene via a fresh Workbench in an empty directory without a pack."""

import argparse
from math import cos, sin

from malphas_ctl import _ipc_request


def build(ipc: str) -> None:
    def send(tool, **args):
        reply = _ipc_request(ipc, dict(tool=tool, **args))
        if not reply.get("ok"):
            raise SystemExit(f"{tool} failed: {reply}")
        return reply

    def spawn(kind, x, y, z):
        return send("spawn_primitive", kind=kind, x=x, y=y, z=z)["entity_id"]

    def fields(entity, component, values):
        for index, value in values.items():
            send("set_field", entity_id=entity, comp_id=component, field_idx=index, value=value)

    if send("inspect_scene")["mesh_kinds"][:2] != ["cube", "sphere"]:
        raise SystemExit("Start Workbench with built-in meshes and no asset pack.")
    send("new_scene")
    cube = spawn("cube", -1.35, 0.65, 0)
    sphere = spawn("sphere", 1.35, 0.65, 0)
    if (cube, sphere) != (2, 3):
        raise SystemExit("Expected Cube #2 and Sphere #3 for the game systems.")
    floor = spawn("cube", 0, -0.1, 0)
    for entity, scale, material in (
        (cube, (1.3, 1.3, 1.3), (0.95, 0.36, 0.08, 0.32, 0.36)),
        (sphere, (1.3, 1.3, 1.3), (0.04, 0.58, 0.47, 0.23, 0.38)),
        (floor, (12, 0.2, 9), (0.15, 0.18, 0.23, 0.48, 0.12)),
    ):
        fields(entity, 3, dict(enumerate(scale)))
        fields(entity, 65, dict(enumerate(material)))
    fields(spawn("point", 0, 3.2, 2), 64, {4: 24, 5: 9})

    yaw, pitch, distance = -0.19, 0.29, 7
    radius = distance * cos(pitch)
    camera = spawn("camera", radius * sin(yaw), 0.62 + distance * sin(pitch), radius * cos(yaw))
    fields(camera, 66, {1: 45, 6: yaw, 7: pitch, 8: distance})
    send("set_camera", yaw=yaw, pitch=pitch, dist=distance, target_x=0, target_y=0.62, target_z=0)
    send("save_scene", name="main")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ipc", required=True, help="Socket of the dedicated Workbench session")
    build(parser.parse_args().ipc)
