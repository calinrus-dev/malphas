"""Rebuild assets/foe.mpak, yard.mscene and vault.mscene through the baker and a headless Workbench, or compare them with --check.

Needs build-editor, build-pal and build-shaders.
"""

import argparse
import json
import math
import os
from pathlib import Path
import shutil
import struct
import sys
import tempfile

SAMPLE = Path(__file__).resolve().parent
ROOT = SAMPLE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from malphas_baker import bake_gltf_to_mpak  # noqa: E402
from playtest_runner import _editor, wait_for_play_state  # noqa: E402
from run_host import build_host_command  # noqa: E402

SCALE, MATERIAL = 3, 65
COLLIDER_BOX, COLLIDER_NONE = 1, 4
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
FOE_SIZE = (0.8, 1.8, 0.8)
# Seconds and radians of the upper half of a foe: it sways about Z while it walks, and leans back and then hits about X.
CLIPS = (
    (2, ((0, 0), (0.25, 0.1), (0.5, 0), (0.75, -0.1), (1, 0))),
    (0, ((0, 0), (0.25, -0.3), (0.42, 0.7), (0.6, 0.7), (1, 0))),
)
CUES = (
    {"clip": 0, "time": 0.26, "kind": "audio", "weight": 0.5},
    {"clip": 0, "time": 0.76, "kind": "audio", "weight": 0.5},
    {"clip": 1, "time": 0.42, "kind": "custom", "name": "blow", "value": 10},
)


def box(size, bottom):
    """Positions, normals and indices."""
    points, normals, indices = [], [], []
    for axis in range(3):
        for side in (-1, 1):
            first = len(points)
            for u, v in ((-1, -1), (side, -side), (1, 1), (-side, side)):
                corner = [0, 0, 0]
                corner[axis], corner[axis - 2], corner[axis - 1] = side, u, v
                x, y, z = (half * length / 2 for half, length in zip(corner, size))
                points.append((x, y + size[1] / 2 + bottom, z))
                normals.append(tuple(side if i == axis else 0 for i in range(3)))
            indices += [(first + i,) for i in (0, 1, 2, 0, 2, 3)]
    return points, normals, indices


def model() -> bytes:
    """A .glb with a unit cube and a foe: two boxes, the upper one on a joint between them."""
    parts, accessors = [], []

    def add(kind, code, component, rows):
        parts.append(struct.pack(f"<{len(rows) * len(rows[0])}{code}", *(value for row in rows for value in row)))
        accessors.append({"bufferView": len(parts) - 1, "componentType": component, "count": len(rows), "type": kind})
        return len(parts) - 1

    half = (FOE_SIZE[0], FOE_SIZE[1] / 2, FOE_SIZE[2])
    lower, upper = box(half, -half[1]), box(half, 0)
    count = len(lower[0])
    foe = (lower[0] + upper[0], lower[1] + upper[1], lower[2] + [(count + i,) for i, in upper[2]])
    meshes = []
    for points, normals, indices in (box((1, 1, 1), -0.5), foe):
        attributes = {"POSITION": add("VEC3", "f", 5126, points), "NORMAL": add("VEC3", "f", 5126, normals)}
        meshes.append({"primitives": [{"attributes": attributes, "indices": add("SCALAR", "H", 5123, indices), "material": 0}]})
    attributes["JOINTS_0"] = add("VEC4", "H", 5123, [(i // count, 0, 0, 0) for i in range(2 * count)])
    attributes["WEIGHTS_0"] = add("VEC4", "f", 5126, [(1, 0, 0, 0)] * (2 * count))
    animations = []
    for axis, keys in CLIPS:
        turns = [[math.sin(angle / 2) if i == axis else 0 for i in range(3)] + [math.cos(angle / 2)] for _, angle in keys]
        sampler = {"input": add("SCALAR", "f", 5126, [(time,) for time, _ in keys]), "output": add("VEC4", "f", 5126, turns)}
        animations.append({"channels": [{"sampler": 0, "target": {"node": 3, "path": "rotation"}}], "samplers": [sampler]})

    blob, views = b"", []
    for part in parts:
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(part)})
        blob += part + bytes(-len(part) % 4)
    text = json.dumps({
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1, 2]}],
        "nodes": [{"mesh": 0}, {"mesh": 1, "skin": 0}, {"children": [3]}, {}], "skins": [{"joints": [2, 3]}],
        "animations": animations, "meshes": meshes, "materials": [{"pbrMetallicRoughness": {"metallicFactor": 0}}],
        "accessors": accessors, "bufferViews": views, "buffers": [{"byteLength": len(blob)}],
    }).encode()
    text += b" " * (-len(text) % 4)
    header = struct.pack("<5I", 0x46546C67, 2, 28 + len(text) + len(blob), len(text), 0x4E4F534A)
    return header + text + struct.pack("<2I", len(blob), 0x4E4942) + blob


def author(ask, name: str) -> None:
    def send(tool, **args):
        reply = ask(dict(tool=tool, **args))
        if not reply.get("ok"):
            raise SystemExit(f"{tool} failed: {reply}")
        return reply

    def spawn(at, size, color, glow=0.0, role="", solid=True, mesh="first"):
        entity = send("spawn_primitive", kind=mesh, x=at[0], y=at[1], z=at[2])["entity_id"]
        surface = dict(enumerate((*color, 0.7, 0.0))) | dict(enumerate((*color, glow), 6))
        for component, values in ((SCALE, dict(enumerate(size))), (MATERIAL, surface)):
            for index, value in values.items():
                send("set_field", entity_id=entity, comp_id=component, field_idx=index, value=value)
        if not solid:
            send("add_collider", entity_id=entity)
            send("set_scene_choice", entity_id=entity, field="shape", value=COLLIDER_NONE)
        if role:
            send("bind_role", entity_id=entity, role=role)
        return entity

    scene = SCENES[name]
    send("new_scene")
    for part in ROOM:
        spawn(*part)
    spawn(scene["cover"], (1.5, 2, 1.5), CLAY)
    spawn(START, (0.01, 0.01, 0.01), STONE, role="player", solid=False)  # A role needs an object that is drawn.
    for i, at in enumerate(scene["foes"]):
        foe = spawn(at, (1, 1, 1), RED, 0.6, f"foe_{i}", mesh="second")
        send("add_collider", entity_id=foe)
        send("set_scene_choice", entity_id=foe, field="shape", value=COLLIDER_BOX)
        for axis, size in zip("xyz", FOE_SIZE):  # The mesh has its size, so the scale is 1.
            send("set_field", entity_id=foe, component="Collider", field=f"size_{axis}", value=size)
        send("add_animation", entity_id=foe)
        for cue in CUES:
            send("add_cue", entity_id=foe, **cue)
    if "exit" in scene:
        spawn(scene["exit"], (1.6, 0.06, 1.6), GREEN, 0.5, "exit", solid=False)
    send("set_camera", yaw=0, pitch=0, dist=0.2, target_x=0, target_y=START[1] + 0.65, target_z=START[2] - 0.2)
    send("save_scene", name=name)


def content(file: Path) -> bytes:
    """The bytes of a file. Those of a scene go without the change epoch, which counts the frames of the editor, and the
    checksums over it."""
    data = bytearray(file.read_bytes())
    if file.suffix != ".mscene":
        return bytes(data)
    snapshot = struct.unpack_from("<Q", data, 72)[0]  # MsceneHeader.payload_offset
    for start, size in ((88, 8), (snapshot + 20, 4), (len(data) - 8, 8)):
        data[start:start + size] = bytes(size)
    return bytes(data)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if a committed file differs, and write nothing")
    check = parser.parse_args().check
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        pack = Path(directory, "foe.mpak")
        Path(directory, "foe.glb").write_bytes(model())
        bake_gltf_to_mpak(Path(directory, "foe.glb"), pack)
        command = build_host_command("editor", [
            "--shaders", str(ROOT / "build/shaders"), "--pak", str(pack), "--headless-render",
            "--width", "320", "--height", "180", "--max-frames", "100000",
        ], root=ROOT)
        with _editor(command, dict(os.environ), Path(directory)) as ask:
            wait_for_play_state(ask)
            for name in SCENES:
                author(ask, name)
        built = {SAMPLE / f"{name}.mscene": Path(directory, f"{name}.mscene") for name in SCENES}
        built[SAMPLE / "assets" / pack.name] = pack
        if check:
            stale = [file.name for file, new in built.items() if not file.is_file() or content(file) != content(new)]
            if stale:
                raise SystemExit(f"{', '.join(stale)}: not what build_scenes.py writes. Run it without --check")
            return
        (SAMPLE / "assets").mkdir(exist_ok=True)
        for file, new in built.items():
            shutil.copyfile(new, file)


if __name__ == "__main__":
    main()
