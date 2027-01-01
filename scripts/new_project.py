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
TEST_FILE = "tests/test_gameplay.mojo"
BASELINE = ".malphas-template.json"
TEMPLATES = ("blank", "third-person")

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
/saves/
/dist/
"""

QUICK_COMMANDS = """## Quick Commands

```bash
malphas dev      # open Workbench, which builds the systems again after every save
malphas play     # build the systems and run the game
malphas check    # build, load the first scene and run one tick, with --json for tools
malphas test     # run tests/test_*.mojo
malphas pack . --profile release --out dist/game.tar.gz
```

Run them in this folder. They compile the systems with the Mojo version that built the engine, from PATH or through Pixi. In a source checkout of Malphas, `malphas` is `python3 scripts/malphas_cli.py`.
"""

# Both templates turn the starter cube, which is the object at index 2. Updates of a project leave this file alone.
TEST_GAMEPLAY = '''"""Runs the systems of the project over a small world, without a host. `malphas test` runs this file."""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_true
from ecs import Entity, LocalRotation, PagePtr, World
from input import InputActionMap
from scene.scene_components import ecs_spawn_primitive, rhi_register_scene_components
from scene.scene_runtime import scene_world_init
from sim_runtime import PRIM_CUBE, PRIM_SPHERE
from systems import tick


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var a = max(UInt64(align), 64)
    var bytes = (size + a - 1) & ~(a - 1)
    var pages = external_call["aligned_alloc", PagePtr](a, bytes)
    if Int(pages) == 0:
        return None
    _ = external_call["memset", PagePtr](pages, Int32(0), bytes)
    return pages


def _free(pages: PagePtr, size: UInt64) abi("C"):
    external_call["free", NoneType](pages)


def test_starter_cube_turns() raises:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 64, _free), Int32(0))
    var ids = rhi_register_scene_components(world, _alloc, _free)
    _ = ecs_spawn_primitive(world, ids, PRIM_CUBE, 0.0, 0.0, 0.0, _alloc, _free)
    var cube = Entity.from_raw(ecs_spawn_primitive(world, ids, PRIM_CUBE, -1.35, 0.65, 0.0, _alloc, _free))
    _ = ecs_spawn_primitive(world, ids, PRIM_SPHERE, 1.35, 0.65, 0.0, _alloc, _free)
    assert_equal(cube.index(), UInt32(2))
    assert_true(world.insert(cube, LocalRotation(0.0, 0.0, 0.0, 1.0)))

    var keys = InputActionMap.empty()
    for _ in range(60):
        tick(world, keys, 1.0 / 60.0)
    assert_true(world.get[LocalRotation](cube).value().y > 0.3)
    world^.destroy()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
'''

BLANK_README = f"""# Malphas Project

An orange cube turns, and WASD, the left stick or the D-pad moves a green sphere.

{QUICK_COMMANDS}
## Layout

- `malphas.project`: project manifest (`schema=1`).
- `main.mscene`: starter scene. Edit it in Workbench.
- `systems/gameplay.mojo`: `tick`, which the host calls after the physics step of each frame.
- `tests/test_gameplay.mojo`: runs `tick` over a small world for `malphas test`.
- `assets/`: project meshes, textures and audio.
"""

THIRD_PERSON_INIT = '''"""Third-person character controller and spring-arm camera."""

from .gameplay import ThirdPersonPlayer, tick
'''

THIRD_PERSON_GAMEPLAY = '''"""Third-person starter: a kinematic character controller and a spring-arm camera swept against the physics world."""

from std.math import cos, sin
from ecs import World
from gameplay import SpringArmCamera
from input import InputActionMap
from math.vec import Vec3f
from physics import PhysicsWorld, body_handle_index, physics_get_velocity, physics_sweep_capsule
from scene.scene_state import scene_set_camera
from sim_runtime import (
    ThirdPersonController, find_role, get_position, rotate_y, set_position, set_yaw, sim_apply_impulse, sim_body_of,
    sim_physics, sim_set_velocity, third_person_input_from_map,
)

# Used while the scene binds no `spin` or `move` role. main.mscene ships without bindings.
comptime STARTER_RELIC: UInt32 = 2
comptime STARTER_AVATAR: UInt32 = 3
# Character capsule, sized for the starter sphere. `CharacterConfig.humanoid()` uses 0.35 and 0.55.
comptime AVATAR_RADIUS: Float32 = 0.65
comptime AVATAR_HALF_HEIGHT: Float32 = 0.0
comptime RELIC_TURN_RATE: Float32 = 0.85  # rad/s
comptime TOUCH: Float32 = 0.05  # Largest gap in meters to an object that the avatar pushes.
comptime KICK_MASS: Float32 = 1.5  # kg. A lighter object leaves faster than the avatar runs.


struct ThirdPersonPlayer(Movable):
    """Controller and camera state between ticks. Stored as a world resource, so a restart resets it."""

    var controller: ThirdPersonController
    var camera: SpringArmCamera

    def __init__(out self, position: Vec3f):
        self.controller = ThirdPersonController.spawn(position, grounded=False)
        self.controller.cfg.char_cfg.radius = AVATAR_RADIUS
        self.controller.cfg.char_cfg.half_height = AVATAR_HALF_HEIGHT
        self.camera = SpringArmCamera(position)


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
    """Runs after the physics step of each tick of 1/60 s, in Workbench Play and in the Player."""
    var relic = find_role(world, "spin", STARTER_RELIC)
    if relic:
        rotate_y(world, relic.value(), dt * RELIC_TURN_RATE)

    var found = find_role(world, "move", STARTER_AVATAR)
    var physics = sim_physics(world)
    guard found and physics else:
        return
    var avatar = found.value()
    var kept = world.take_resource[ThirdPersonPlayer]()
    if not kept:
        kept = ThirdPersonPlayer(get_position(world, avatar).value())
    var player = kept.take()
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

    set_position(world, avatar, at)
    set_yaw(world, avatar, player.controller.facing_yaw)
    var focus, distance = player.camera.orbit_view()
    scene_set_camera(world, player.camera.view_yaw, player.camera.view_pitch, distance, focus.x, focus.y, focus.z)
    _ = world.insert_resource(player^)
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
- `tests/test_gameplay.mojo`: runs `tick` over a small world for `malphas test`.
- `assets/`: project meshes, textures and audio.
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
        contents |= {"README.md": BLANK_README.encode("utf-8"), ".gitignore": GITIGNORE, TEST_FILE: TEST_GAMEPLAY.encode()}
        contents[BASELINE] = template_baseline(system_hashes(contents))
        return contents

    contents = {
        "malphas.project": PROJECT_MANIFEST,
        "main.mscene": (blank_dir / "main.mscene").read_bytes(),
        "systems/__init__.mojo": THIRD_PERSON_INIT.encode("utf-8"),
        "systems/gameplay.mojo": THIRD_PERSON_GAMEPLAY.encode("utf-8"),
        "README.md": THIRD_PERSON_README.encode("utf-8"),
        ".gitignore": GITIGNORE,
        TEST_FILE: TEST_GAMEPLAY.encode(),
    }
    contents[BASELINE] = template_baseline(system_hashes(contents), template)
    return contents


def create_project(path: Path, template: str = "blank") -> None:
    contents = template_contents(template)
    with ExitStack() as cleanup:
        path.mkdir(parents=True)
        cleanup.callback(path.rmdir)
        for folder in ("assets", "systems", "tests"):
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
