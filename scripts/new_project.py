"""Create a Malphas project in a new directory without building Workbench."""

from __future__ import annotations

import argparse
from contextlib import ExitStack
import hashlib
import json
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / "examples" / "project"
SANCTUM_TEMPLATE = ROOT / "examples" / "sanctum_demo"
SYSTEM_FILES = ("systems/__init__.mojo", "systems/gameplay.mojo")
FILES = ("malphas.project", "main.mscene", *SYSTEM_FILES)
BASELINE = ".malphas-template.json"
TEMPLATES = ("blank", "third-person", "voxel")

PROJECT_MANIFEST = (
    b"schema=1\n"
    b"scenes=main\n"
    b"assets=assets\n"
    b"systems=systems\n"
    b"width=1280\n"
    b"height=720\n"
)

THIRD_PERSON_INIT = '''"""Third-person gameplay systems wired to sim_runtime.gameplay patterns."""

from .gameplay import (
    ThirdPersonRuntimeState,
    sync_camera_and_avatar,
    tick,
)
'''

THIRD_PERSON_GAMEPLAY = '''"""Third-person starter systems following the Sanctum vertical-slice pattern."""

from ecs.archetype import INVALID_ENTITY, entity_index
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_resolve_role
from scene.scene_state import scene_state_get
from ecs.slab import (
    COL_YAW,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_mark_row_epoch,
)
from ecs.world import EcsWorld, ecs_get_pos_checked, ecs_is_alive, ecs_set_local_pos
from input import InputActionMap
from math.vec import Vec3f
from sim_runtime import (
    ThirdPersonCameraRig,
    ThirdPersonController,
    third_person_input_from_map,
)


struct ThirdPersonRuntimeState(Copyable, Movable):
    """Lightweight handle holding third-person camera rig and avatar controller."""

    var camera: ThirdPersonCameraRig
    var controller: ThirdPersonController

    def __init__(out self):
        self.camera = ThirdPersonCameraRig.default()
        self.controller = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)


def sync_camera_and_avatar(
    mut world: EcsWorld,
    controller: ThirdPersonController,
    camera: ThirdPersonCameraRig,
):
    """Applies controller position/facing and spring-arm camera state to the ECS world."""
    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    if avatar != INVALID_ENTITY and ecs_is_alive(world, avatar):
        var p = controller.body.position
        ecs_set_local_pos(world, avatar, p.x, p.y, p.z)
        var rec = world.entities()[unsafe_offset=Int(entity_index(avatar))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] = controller.facing_yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
    camera.sync_to_ecs_camera(world)


def tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    """Fixed-step third-person tick entrypoint for Workbench Play and standalone Player."""
    if dt <= Float32(0.0):
        return
    var inp = third_person_input_from_map(keys)
    var rig = ThirdPersonCameraRig.default()
    var cam_st = scene_state_get(world)
    rig.set_orbit_target(cam_st.cam_yaw + inp.orbit_yaw, cam_st.cam_pitch + inp.orbit_pitch)
    rig.yaw = rig.target_yaw
    rig.pitch = rig.target_pitch

    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    if avatar != INVALID_ENTITY and ecs_is_alive(world, avatar):
        var x: Float32 = 0.0
        var y: Float32 = 0.0
        var z: Float32 = 0.0
        if ecs_get_pos_checked(world, avatar, x, y, z):
            var fwd = rig.forward_xz()
            var right = rig.right_xz()
            var speed = Float32(6.5) if inp.sprint else Float32(3.5)
            var nx = x + (right.x * inp.move_x + fwd.x * inp.move_y) * speed * dt
            var nz = z + (right.z * inp.move_x + fwd.z * inp.move_y) * speed * dt
            ecs_set_local_pos(world, avatar, nx, y, nz)
            rig.pivot = Vec3f(nx, y, nz) + rig.pivot_offset
            rig.sync_to_ecs_camera(world)

    var relic = ecs_resolve_role(world, ROLE_SPIN)
    if relic != INVALID_ENTITY and ecs_is_alive(world, relic):
        var rec = world.entities()[unsafe_offset=Int(entity_index(relic))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.85)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
'''

THIRD_PERSON_README = """# Malphas Third-Person Project

Scaffolded with the `third-person` template (following the `sanctum_demo` architecture).

## Quick Commands

```bash
malphas doctor
malphas dev .
malphas play .
malphas pack . --profile release --out dist/game
```

## Layout

- `malphas.project` — Project manifest (`schema=1`).
- `main.mscene` — Authored scene with `ROLE_MOVE` avatar and `ROLE_SPIN` relic.
- `systems/gameplay.mojo` — Freestanding third-person controller & spring-arm camera rig wired to `sim_runtime`.
- `assets/` — Project meshes, textures, and audio assets.
"""

VOXEL_INIT = '''"""GPU-first voxel gameplay systems for external Malphas projects."""

from .gameplay import (
    CHUNK_EDGE,
    CHUNK_VOXELS,
    VOXEL_DAMAGE_FRACTURED,
    VOXEL_DAMAGE_INTACT,
    VoxelInstance,
    pack_argb,
    voxel_index,
    tick,
)
'''

VOXEL_GAMEPLAY = '''"""Freestanding voxel starter systems for GPU Swarm & Visibility Buffer external repos."""

from ecs.archetype import INVALID_ENTITY, entity_index
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_has_role_binding, ecs_resolve_role
from ecs.slab import (
    COL_YAW,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_mark_row_epoch,
)
from ecs.world import EcsWorld, ecs_get_pos_checked, ecs_is_alive, ecs_set_local_pos
from input import InputActionMap


comptime CHUNK_EDGE: Int = 16
comptime CHUNK_VOXELS: Int = CHUNK_EDGE * CHUNK_EDGE * CHUNK_EDGE
comptime VOXEL_DAMAGE_INTACT: UInt32 = 0
comptime VOXEL_DAMAGE_FRACTURED: UInt32 = 255
comptime LEGACY_FOCUS_BLOCK: UInt64 = 2
comptime LEGACY_PLAYER_NODE: UInt64 = 3


struct VoxelInstance(Copyable, Movable):
    """Compact 32-byte voxel instance payload matching GPU Swarm external-voxel layout."""

    var pos_x: Float32
    var pos_y: Float32
    var pos_z: Float32
    var scale: Float32
    var color_argb: UInt32
    var damage_packed: UInt32
    var mesh_id: UInt32
    var flags: UInt32

    def __init__(
        out self,
        pos_x: Float32,
        pos_y: Float32,
        pos_z: Float32,
        scale: Float32,
        color_argb: UInt32,
        damage_u8: UInt32 = VOXEL_DAMAGE_INTACT,
        mesh_id: UInt32 = 0,
        flags: UInt32 = 1,
    ):
        self.pos_x = pos_x
        self.pos_y = pos_y
        self.pos_z = pos_z
        self.scale = scale
        self.color_argb = color_argb
        self.damage_packed = damage_u8 & UInt32(0xFF)
        self.mesh_id = mesh_id
        self.flags = flags


def pack_argb(a: UInt32, r: UInt32, g: UInt32, b: UInt32) -> UInt32:
    """Packs 8-bit ARGB channels into a 32-bit voxel color word."""
    return (
        ((a & UInt32(0xFF)) << UInt32(24))
        | ((r & UInt32(0xFF)) << UInt32(16))
        | ((g & UInt32(0xFF)) << UInt32(8))
        | (b & UInt32(0xFF))
    )


def voxel_index(x: Int, y: Int, z: Int) -> Int:
    """Returns flat 16x16x16 chunk cell index in Y-major Morton-friendly order."""
    return (y * CHUNK_EDGE + z) * CHUNK_EDGE + x


def _resolve_role_or_legacy(world: EcsWorld, role: UInt64, fallback: UInt64) -> UInt64:
    if ecs_has_role_binding(world, role):
        return ecs_resolve_role(world, role)
    return fallback if ecs_is_alive(world, fallback) else INVALID_ENTITY


def tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    """Fixed-step voxel world tick compatible with Workbench Play and standalone Player."""
    if dt <= Float32(0.0):
        return

    # Rotate focus voxel marker so live systems activity is immediately visible.
    var focus = _resolve_role_or_legacy(world, ROLE_SPIN, LEGACY_FOCUS_BLOCK)
    if focus != INVALID_ENTITY and ecs_is_alive(world, focus):
        var rec = world.entities()[unsafe_offset=Int(entity_index(focus))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.75)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )

    # Move explorer rig along XZ via WASD / axis_2d.
    var move = keys.axis_2d(0, 1, True)
    if move[0] != Float32(0.0) or move[1] != Float32(0.0):
        var explorer = _resolve_role_or_legacy(world, ROLE_MOVE, LEGACY_PLAYER_NODE)
        if explorer != INVALID_ENTITY and ecs_is_alive(world, explorer):
            var x: Float32 = 0.0
            var y: Float32 = 0.0
            var z: Float32 = 0.0
            if ecs_get_pos_checked(world, explorer, x, y, z):
                var speed = Float32(4.0) * dt
                ecs_set_local_pos(world, explorer, x + speed * move[0], y, z - speed * move[1])
'''

VOXEL_README = """# Malphas Voxel Project

Scaffolded with the `voxel` template for GPU-first external repositories (Goetia-style chunk streaming, GPU Swarm instances, Visibility Buffer + Hi-Z occlusion culling).

## Quick Commands

```bash
malphas doctor
malphas dev .
malphas play .
malphas pack . --profile release --out dist/voxel-game
```

## External Engine Consumption

Point `MALPHAS_HOME` to an installed Malphas release bundle (or source checkout) to import standalone Mojo `.mojoc` packages or link C11 ABI headers without vendoring the engine:

```bash
export MALPHAS_HOME="$HOME/.local/lib/malphas"
mojo run -I "$MALPHAS_HOME/packages" -I systems systems/gameplay.mojo
```

## Layout

- `malphas.project` — Project manifest (`schema=1`).
- `main.mscene` — Starter scene ready for Workbench and Player.
- `systems/gameplay.mojo` — Freestanding 32-byte `VoxelInstance`, `16x16x16` chunk indexing, ARGB/damage helpers, and fixed-step `tick`.
- `assets/` — Voxel palettes, textures, and audio banks.
"""


def _resolve_blank_template_dir() -> Path:
    if TEMPLATE.is_dir():
        return TEMPLATE
    bundled = ROOT / "share" / "malphas" / "templates" / "blank"
    if bundled.is_dir():
        return bundled
    # When scripts/new_project.py lives under <bundle>/share/malphas/scripts/
    sibling_bundle = Path(__file__).resolve().parents[1] / "templates" / "blank"
    if sibling_bundle.is_dir():
        return sibling_bundle
    return TEMPLATE


def system_hashes(contents: dict[str, bytes]) -> dict[str, str]:
    return {name: hashlib.sha256(contents[name]).hexdigest() for name in SYSTEM_FILES}


def template_baseline(hashes: dict[str, str], template: str = "blank") -> bytes:
    name = {} if template == "blank" else {"template": template}
    return (json.dumps({"schema": 1, **name, "files": hashes}, indent=2) + "\n").encode()


def template_contents(template: str) -> dict[str, bytes]:
    if template not in TEMPLATES:
        raise ValueError(f"Unsupported template {template!r}; expected one of {', '.join(TEMPLATES)}")

    blank_dir = _resolve_blank_template_dir()
    if template == "blank":
        contents = {name: (blank_dir / name).read_bytes() for name in FILES}
        contents[BASELINE] = template_baseline(system_hashes(contents))
        return contents

    scene_bytes = (blank_dir / "main.mscene").read_bytes()
    if template == "third-person":
        contents = {
            "malphas.project": PROJECT_MANIFEST,
            "main.mscene": scene_bytes,
            "systems/__init__.mojo": THIRD_PERSON_INIT.encode("utf-8"),
            "systems/gameplay.mojo": THIRD_PERSON_GAMEPLAY.encode("utf-8"),
            "README.md": THIRD_PERSON_README.encode("utf-8"),
        }
        contents[BASELINE] = template_baseline(system_hashes(contents), template)
        return contents

    contents = {
        "malphas.project": PROJECT_MANIFEST,
        "main.mscene": scene_bytes,
        "systems/__init__.mojo": VOXEL_INIT.encode("utf-8"),
        "systems/gameplay.mojo": VOXEL_GAMEPLAY.encode("utf-8"),
        "README.md": VOXEL_README.encode("utf-8"),
    }
    contents[BASELINE] = template_baseline(system_hashes(contents), template)
    return contents


def create_project(path: Path, template: str = "blank") -> None:
    contents = template_contents(template)
    with ExitStack() as cleanup:
        path.mkdir(parents=True)
        cleanup.callback(path.rmdir)
        for folder in ("assets", "systems"):
            (path / folder).mkdir()
            cleanup.callback((path / folder).rmdir)
        for name, data in contents.items():
            dest = path / name
            with dest.open("xb") as file:
                cleanup.callback(dest.unlink)
                file.write(data)
        cleanup.pop_all()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path, help="New project directory")
    parser.add_argument(
        "--template",
        choices=TEMPLATES,
        default="blank",
        help="Starter project template (default: blank)",
    )
    args = parser.parse_args(argv)
    try:
        create_project(args.path, template=args.template)
    except FileExistsError as error:
        parser.error(f"destination already exists: {error.filename}")
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(f"Created {args.path / 'malphas.project'} (template={args.template})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
