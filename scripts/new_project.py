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

# What Workbench and the `malphas` commands write into a project.
GITIGNORE = b""".malphas/
.malphas-recent
.malphas-backup-*/
*.mscene.recovery
/dist/
"""

QUICK_COMMANDS = """## Quick Commands

```bash
malphas dev      # open Workbench, which builds the systems again after every save
malphas play     # build the systems and run the game
malphas check    # build, load the first scene and run one tick, with --json for tools
malphas pack . --profile release --out dist/game
```

Run them in this folder. The systems compile against the engine sources, so they need a source checkout of Malphas, where `malphas` is `python3 scripts/malphas_cli.py`.
"""

BLANK_README = f"""# Malphas Project

An orange cube turns, and WASD, the left stick or the D-pad moves a green sphere.

{QUICK_COMMANDS}
## Layout

- `malphas.project`: project manifest (`schema=1`).
- `main.mscene`: starter scene. Edit it in Workbench.
- `systems/gameplay.mojo`: `tick`, which the host calls after the physics step of each frame.
- `assets/`: project meshes, textures and audio.
"""

THIRD_PERSON_INIT = '''"""Third-person character controller and spring-arm camera."""

from .gameplay import ThirdPersonPlayer, tick
'''

THIRD_PERSON_GAMEPLAY = '''"""Third-person starter: a kinematic character controller and a spring-arm camera swept against the physics world."""

from std.math import cos, sin
from std.sys import size_of
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import COL_YAW, DIRTY_CH_EDITOR, DIRTY_CH_RENDER, DIRTY_CH_XFORM, slab_col_f32, slab_mark_row_epoch
from ecs import Entity, World
from ecs.world import ecs_get_pos_checked, ecs_register_resource, ecs_set_local_pos
from gameplay import SpringArmCamera
from input import InputActionMap
from math.vec import Vec3f
from physics import PhysicsWorld, body_handle_index, physics_get_velocity, physics_sweep_capsule
from scene.gpu_slots import scene_resource
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_has_role_binding, ecs_resolve_role
from scene.scene_state import scene_set_camera
from sim_runtime import (
    ThirdPersonController, sim_apply_impulse, sim_body_of, sim_physics, sim_set_velocity, third_person_input_from_map,
)

# Used while the scene binds no `spin` or `move` role. main.mscene ships without bindings.
comptime STARTER_RELIC: UInt64 = 2
comptime STARTER_AVATAR: UInt64 = 3
# Character capsule, sized for the starter sphere. `CharacterConfig.humanoid()` uses 0.35 and 0.55.
comptime AVATAR_RADIUS: Float32 = 0.65
comptime AVATAR_HALF_HEIGHT: Float32 = 0.0
comptime RELIC_TURN_RATE: Float32 = 0.85  # rad/s
comptime TOUCH: Float32 = 0.05  # Largest gap in meters to an object that the avatar pushes.
comptime KICK_MASS: Float32 = 1.5  # kg. A lighter object leaves faster than the avatar runs.
comptime PLAYER_RESOURCE_HASH: UInt64 = 0x5448495244504552  # "THIRDPER"


struct ThirdPersonPlayer(Copyable, Movable):
    """Controller and camera state between ticks. Stored as a world resource, so a restart resets it."""

    var controller: ThirdPersonController
    var camera: SpringArmCamera

    def __init__(out self, position: Vec3f):
        self.controller = ThirdPersonController.spawn(position, grounded=False)
        self.controller.cfg.char_cfg.radius = AVATAR_RADIUS
        self.controller.cfg.char_cfg.half_height = AVATAR_HALF_HEIGHT
        self.camera = SpringArmCamera(position)


def _resolve(world: World, role: UInt64, starter: UInt64) -> UInt64:
    if ecs_has_role_binding(world, role):
        return ecs_resolve_role(world, role)
    return starter if world.is_alive(Entity.from_raw(starter)) else INVALID_ENTITY


def _yaw(world: World, entity: UInt64) -> Float32:
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(entity))]
    return slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)]


def _set_yaw(mut world: World, entity: UInt64, yaw: Float32):
    ref raw = world.raw_mut()
    var rec = raw.entities()[unsafe_offset=Int(entity_index(entity))]
    var row = Int(rec.row_in_slab)
    slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] = yaw
    slab_mark_row_epoch(rec.slab_ptr, row, raw.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)


def _push(mut world: World, physics: PhysicsWorld, avatar: ThirdPersonController, own: UInt64, running: Bool):
    """Slides the object that the avatar walks into, or kicks it away at a run. One without Velocity stays where it is."""
    var way = Vec3f(avatar.body.velocity.x, 0.0, avatar.body.velocity.z)
    var speed = way.length()
    if speed < 0.1:
        return
    var at = avatar.body.position
    var hit = physics_sweep_capsule(physics, at, at + way * (TOUCH / speed), AVATAR_RADIUS, AVATAR_HALF_HEIGHT, own)
    if hit.hit == 0:
        return
    var into = Vec3f(-hit.normal.x, 0.0, -hit.normal.z)
    var velocity = physics_get_velocity(physics, hit.body)
    var closing = (way - velocity).dot(into)
    if closing <= 0.0:
        return
    var entity = physics.u64_col(physics.off_entity)[unsafe_offset=body_handle_index(hit.body)]
    if running:
        _ = sim_apply_impulse(world, entity, into * (KICK_MASS * closing))
    else:
        _ = sim_set_velocity(world, entity, velocity + into * closing)


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    """Runs after the physics step of each frame, in Workbench Play and in the Player."""
    if dt <= 0.0:
        return
    var relic = _resolve(world, ROLE_SPIN, STARTER_RELIC)
    if relic != INVALID_ENTITY:
        comptime turn = Float32(6.28318530718)
        var yaw = _yaw(world, relic) + dt * RELIC_TURN_RATE
        _set_yaw(world, relic, yaw - turn if yaw >= turn else yaw)

    var avatar = _resolve(world, ROLE_MOVE, STARTER_AVATAR)
    var physics = sim_physics(world)
    guard avatar != INVALID_ENTITY and physics else:
        return
    if not scene_resource[ThirdPersonPlayer](world, PLAYER_RESOURCE_HASH):
        var start = Vec3f(0.0, 0.0, 0.0)
        _ = ecs_get_pos_checked(world.raw(), avatar, start.x, start.y, start.z)
        _ = ecs_register_resource(world.raw_mut(), PLAYER_RESOURCE_HASH, size_of[ThirdPersonPlayer]())
        scene_resource[ThirdPersonPlayer](world, PLAYER_RESOURCE_HASH).value()[] = ThirdPersonPlayer(start)

    var player = scene_resource[ThirdPersonPlayer](world, PLAYER_RESOURCE_HASH).value()[].copy()
    var inp = third_person_input_from_map(keys)
    player.camera.orbit(inp.orbit_yaw, inp.orbit_pitch)
    var s = sin(player.camera.yaw)
    var c = cos(player.camera.yaw)
    # The host spawns a body for the avatar too, and every sweep starts inside it.
    var own = sim_body_of(physics.value()[], avatar)
    player.controller.step(physics.value()[], Vec3f(-s, 0.0, -c), Vec3f(c, 0.0, -s), inp, dt, own)
    _push(world, physics.value()[], player.controller, own, inp.sprint)
    var at = player.controller.body.position
    player.camera.update(physics.value()[], at, dt, own)

    ecs_set_local_pos(world.raw_mut(), avatar, at.x, at.y, at.z)
    var focus, distance = player.camera.orbit_view()
    var facing = player.controller.facing_yaw
    scene_set_camera(world, player.camera.view_yaw, player.camera.view_pitch, distance, focus.x, focus.y, focus.z)
    scene_resource[ThirdPersonPlayer](world, PLAYER_RESOURCE_HASH).value()[] = player^
    _set_yaw(world, avatar, facing)
'''

THIRD_PERSON_README = f"""# Malphas Third-Person Project

Scaffolded with the `third-person` template: a kinematic character controller and a spring-arm camera, both swept against the physics world. The [playable slice](https://github.com/calinrus-dev/malphas/tree/main/samples/playable_slice) builds a small game on the same controller and camera.

WASD, the left stick or the D-pad moves. Space, J or gamepad A jumps, Shift sprints and the mouse orbits the camera. In the Player, R restarts from the authored scene.

The avatar slides an object that it walks into, and kicks it away at a sprint. Only objects with Velocity move: select one in Workbench and press V.

{QUICK_COMMANDS}
## Layout

- `malphas.project`: project manifest (`schema=1`).
- `main.mscene`: starter scene. Its sphere is the avatar and its cube the relic until you bind the `move` and `spin` roles to other entities.
- `systems/gameplay.mojo`: `ThirdPersonController` and `SpringArmCamera`, stepped against the host physics world.
- `assets/`: project meshes, textures and audio.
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
from ecs import Entity, World
from ecs.world import ecs_get_pos_checked, ecs_is_alive, ecs_set_local_pos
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


def _resolve_role_or_legacy(world: World, role: UInt64, fallback: UInt64) -> UInt64:
    if ecs_has_role_binding(world, role):
        return ecs_resolve_role(world, role)
    return fallback if world.is_alive(Entity.from_raw(fallback)) else INVALID_ENTITY


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    """Fixed-step voxel world tick compatible with Workbench Play and standalone Player."""
    if dt <= Float32(0.0):
        return

    # Rotate focus voxel marker so live systems activity is immediately visible.
    var focus = _resolve_role_or_legacy(world, ROLE_SPIN, LEGACY_FOCUS_BLOCK)
    ref raw = world.raw_mut()
    if focus != INVALID_ENTITY and ecs_is_alive(raw, focus):
        var rec = raw.entities()[unsafe_offset=Int(entity_index(focus))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.75)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, raw.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )

    # Move explorer rig along XZ via WASD / axis_2d.
    var move = keys.axis_2d(0, 1, True)
    if move[0] != Float32(0.0) or move[1] != Float32(0.0):
        var explorer = _resolve_role_or_legacy(world, ROLE_MOVE, LEGACY_PLAYER_NODE)
        if explorer != INVALID_ENTITY and ecs_is_alive(raw, explorer):
            var x: Float32 = 0.0
            var y: Float32 = 0.0
            var z: Float32 = 0.0
            if ecs_get_pos_checked(raw, explorer, x, y, z):
                var speed = Float32(4.0) * dt
                ecs_set_local_pos(raw, explorer, x + speed * move[0], y, z - speed * move[1])
'''

VOXEL_README = f"""# Malphas Voxel Project

Scaffolded with the `voxel` template for GPU-first external repositories (Goetia-style chunk streaming, GPU Swarm instances, Visibility Buffer + Hi-Z occlusion culling).

{QUICK_COMMANDS}
## External Engine Consumption

Point `MALPHAS_HOME` to an installed Malphas release bundle (or source checkout) to import standalone Mojo `.mojoc` packages or link C11 ABI headers without vendoring the engine:

```bash
export MALPHAS_HOME="$HOME/.local/lib/malphas"
```

The systems module has no `main` and imports engine modules outside those packages, so only the commands above build it.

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
        contents |= {"README.md": BLANK_README.encode("utf-8"), ".gitignore": GITIGNORE}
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
            ".gitignore": GITIGNORE,
        }
        contents[BASELINE] = template_baseline(system_hashes(contents), template)
        return contents

    contents = {
        "malphas.project": PROJECT_MANIFEST,
        "main.mscene": scene_bytes,
        "systems/__init__.mojo": VOXEL_INIT.encode("utf-8"),
        "systems/gameplay.mojo": VOXEL_GAMEPLAY.encode("utf-8"),
        "README.md": VOXEL_README.encode("utf-8"),
        ".gitignore": GITIGNORE,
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
