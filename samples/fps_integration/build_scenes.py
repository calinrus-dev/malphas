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
DRIED = (0.12, 0.02, 0.02)  # Of a corpse, which does not glow

# Center, size and color
ROOM = (
    ((0, -0.15, 0), (20, 0.3, 20), STONE),
    ((10, 1.5, 0), (0.4, 3, 20), SLATE),
    ((-10, 1.5, 0), (0.4, 3, 20), SLATE),
    ((0, 1.5, -10), (20, 3, 0.4), SLATE),
    ((0, 1.5, 10), (20, 3, 0.4), SLATE),
)
START = (0, 0.915, 8)  # Where the capsule of CharacterConfig.humanoid() rests
TEMPLATE = (8, 0.9, 8)  # Of the foe, which is hidden. The systems say where its copies stand.
FALLEN = (8, 0.9, 5)  # Template of a corpse, hidden too
SCENES = {"yard": {"cover": (3, 1, 1), "exit": (0, 0.03, 0)}, "vault": {"cover": (3, 1, -3)}}
FOE_SIZE = (0.8, 1.8, 0.8)  # Of its collider while it lives
# A foe is one box per bone. Parent, joint, center and size of the box, then mass in kg and the range of the hinge about X of
# its body. The joint and the center are in the foe, whose origin is that of its pelvis. `combat.mojo` knows the chest.
BONES = (
    (None, (0, 0, 0), (0, 0, 0), (0.44, 0.3, 0.28), 12, None),
    (0, (0, 0.15, 0), (0, 0.375, 0), (0.5, 0.42, 0.28), 20, (-0.5, 0.9)),
    (1, (0, 0.6, 0), (0, 0.76, 0), (0.24, 0.28, 0.24), 5, (-0.6, 0.6)),
    (1, (-0.33, 0.53, 0), (-0.33, 0.245, 0), (0.14, 0.65, 0.16), 4, (-2.5, 0.8)),
    (1, (0.33, 0.53, 0), (0.33, 0.245, 0), (0.14, 0.65, 0.16), 4, (-2.5, 0.8)),
    (0, (-0.12, -0.15, 0), (-0.12, -0.53, 0), (0.18, 0.74, 0.2), 9, (-1.4, 0.4)),
    (0, (0.12, -0.15, 0), (0.12, -0.53, 0), (0.18, 0.74, 0.2), 9, (-1.4, 0.4)),
)
CHEST, LEGS = 1, (5, 6)
# Axis, and seconds and radians, of each bone that a clip turns. The chest sways about Z in a walk, leans back and then hits
# about X in a strike, and breathes in the last clip, which a foe that stands still plays, and a corpse until its bodies take over.
CLIPS = (
    {CHEST: (2, ((0, 0), (0.25, 0.1), (0.5, 0), (0.75, -0.1), (1, 0))),
     LEGS[0]: (0, ((0, 0), (0.25, 0.35), (0.5, 0), (0.75, -0.35), (1, 0))),
     LEGS[1]: (0, ((0, 0), (0.25, -0.35), (0.5, 0), (0.75, 0.35), (1, 0)))},
    {CHEST: (0, ((0, 0), (0.25, -0.3), (0.42, 0.7), (0.6, 0.7), (1, 0)))},
    {CHEST: (0, ((0, 0), (1, 0.03), (2, 0)))},
)
CUES = (
    {"clip": 0, "time": 0.26, "kind": "audio", "weight": 0.5},
    {"clip": 0, "time": 0.76, "kind": "audio", "weight": 0.5},
    {"clip": 1, "time": 0.42, "kind": "custom", "name": "blow", "value": 10},
)


def minus(a, b):
    return tuple(round(x - y, 6) for x, y in zip(a, b))


def box(size, center):
    """Positions, normals and indices."""
    points, normals, indices = [], [], []
    for axis in range(3):
        for side in (-1, 1):
            first = len(points)
            for u, v in ((-1, -1), (side, -side), (1, 1), (-side, side)):
                corner = [0, 0, 0]
                corner[axis], corner[axis - 2], corner[axis - 1] = side, u, v
                points.append(tuple(half * length / 2 + middle for half, length, middle in zip(corner, size, center)))
                normals.append(tuple(side if i == axis else 0 for i in range(3)))
            indices += [(first + i,) for i in (0, 1, 2, 0, 2, 3)]
    return points, normals, indices


def model() -> bytes:
    """A .glb with a unit cube and a foe, whose bones are the nodes from 2 on."""
    parts, accessors = [], []

    def add(kind, code, component, rows):
        parts.append(struct.pack(f"<{len(rows) * len(rows[0])}{code}", *(value for row in rows for value in row)))
        accessors.append({"bufferView": len(parts) - 1, "componentType": component, "count": len(rows), "type": kind})
        return len(parts) - 1

    foe, owners = ([], [], []), []
    for bone, (_, _, center, size, *_) in enumerate(BONES):
        points, normals, indices = box(size, center)
        foe[2].extend((len(foe[0]) + i,) for i, in indices)
        foe[0].extend(points)
        foe[1].extend(normals)
        owners += [(bone, 0, 0, 0)] * len(points)
    meshes = []
    for points, normals, indices in (box((1, 1, 1), (0, 0, 0)), foe):
        attributes = {"POSITION": add("VEC3", "f", 5126, points), "NORMAL": add("VEC3", "f", 5126, normals)}
        meshes.append({"primitives": [{"attributes": attributes, "indices": add("SCALAR", "H", 5123, indices), "material": 0}]})
    attributes["JOINTS_0"] = add("VEC4", "H", 5123, owners)
    attributes["WEIGHTS_0"] = add("VEC4", "f", 5126, [(1, 0, 0, 0)] * len(owners))
    bones = []
    for bone, (parent, joint, *_) in enumerate(BONES):
        bones.append({"translation": joint if parent is None else minus(joint, BONES[parent][1])})
        if children := [2 + i for i, (above, *_) in enumerate(BONES) if above == bone]:
            bones[-1]["children"] = children
    inverses = add("MAT4", "f", 5126, [(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -x, -y, -z, 1) for _, (x, y, z), *_ in BONES])
    animations = []
    for clip in CLIPS:
        channels, samplers = [], []
        for bone, (axis, keys) in clip.items():
            turns = [[math.sin(angle / 2) if i == axis else 0 for i in range(3)] + [math.cos(angle / 2)] for _, angle in keys]
            channels.append({"sampler": len(samplers), "target": {"node": 2 + bone, "path": "rotation"}})
            samplers.append({
                "input": add("SCALAR", "f", 5126, [(time,) for time, _ in keys]), "output": add("VEC4", "f", 5126, turns)})
        animations.append({"channels": channels, "samplers": samplers})

    blob, views = b"", []
    for part in parts:
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(part)})
        blob += part + bytes(-len(part) % 4)
    text = json.dumps({
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1, 2]}],
        "nodes": [{"mesh": 0}, {"mesh": 1, "skin": 0}, *bones],
        "skins": [{"joints": [2 + i for i in range(len(BONES))], "inverseBindMatrices": inverses}],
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

    def fields(entity, component, **values):
        for field, value in values.items():
            send("set_field", entity_id=entity, component=component, field=field, value=value)

    def collide(entity, size, **values):
        """A box of `size`. The scale of the entity is 1."""
        send("add_collider", entity_id=entity)
        send("set_scene_choice", entity_id=entity, field="shape", value=COLLIDER_BOX)
        fields(entity, "Collider", size_x=size[0], size_y=size[1], size_z=size[2], **values)

    def ragdoll():
        """A drawn foe whose bones are bodies. Each body below the pelvis hangs from that of the parent of its bone."""
        bodies = []
        for bone, (parent, joint, center, size, mass, hinge) in enumerate(BONES):
            if parent is None:
                body = spawn(FALLEN, (1, 1, 1), DRIED, role="fallen", mesh="second")
                send("add_animation", entity_id=body)
            else:
                x, y, z = minus(center, BONES[parent][2])
                body = send("spawn_primitive", kind="group", x=x, y=y, z=z)["entity_id"]
                send("reparent", entity_id=body, parent_id=bodies[parent])
            bodies.append(body)
            send("toggle_velocity", entity_id=body)
            collide(body, size, mass=mass)
            at = minus(joint, center)
            send("add_component", entity_id=body, component="RagdollBone")
            fields(body, "RagdollBone", bone=bone, x=at[0], y=at[1], z=at[2])
            if hinge:
                held = minus(joint, BONES[parent][2])
                send("add_component", entity_id=body, component="Joint")
                fields(body, "Joint", anchor_ax=held[0], anchor_ay=held[1], anchor_az=held[2], anchor_bx=at[0], anchor_by=at[1],
                       anchor_bz=at[2], axis_x=1, axis_y=0, axis_z=0, low_limit=hinge[0], high_limit=hinge[1])
        for body in bodies:
            send("set_visibility", entity_id=body, visible=0)

    scene = SCENES[name]
    send("new_scene")
    for part in ROOM:
        spawn(*part)
    spawn(scene["cover"], (1.5, 2, 1.5), CLAY)
    spawn(START, (0.01, 0.01, 0.01), STONE, role="player", solid=False)  # A role needs an object that is drawn.
    foe = spawn(TEMPLATE, (1, 1, 1), RED, 0.6, "foe", mesh="second")
    collide(foe, FOE_SIZE)
    send("add_animation", entity_id=foe)
    for cue in CUES:
        send("add_cue", entity_id=foe, **cue)
    send("set_visibility", entity_id=foe, visible=0)
    ragdoll()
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
