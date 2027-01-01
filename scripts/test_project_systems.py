"""Compile and play every project template and the terrain sample, and reload systems over a running world."""

from pathlib import Path
import shutil
import subprocess
import tempfile

from build_core import build_project_systems
from new_project import TEMPLATES, create_project
from project_editor import ROOT, build, fingerprint, staged_library

# A type that the host and the systems read in place, by its file, and two of its fields that have one size,
# or two cases of an enum in it.
SHARED_FIELDS = (
    ("packages/ecs/api.mojo", "var _alloc: AllocPagesFn", "var _free: FreePagesFn"),
    ("packages/ecs/archetype.mojo", "var self_slab: UInt64", "var parent_slab: UInt64"),
    ("packages/ecs/registry.mojo", "var address: UInt64", "var op_fn: UInt64"),
    ("packages/ecs/saved_state.mojo", "var capacity: Int", "var size: Int"),
    ("packages/foley/foley.mojo", "case footstep\n", "case jump\n"),
    ("packages/hud/button.mojo", "var focused: UInt32", "var hovered: UInt32"),
    ("packages/input/input.mojo", "var req_mods: UInt8", "var forbid_mods: UInt8"),
    ("packages/input/input.mojo", "var pos_code: UInt32", "var neg_code: UInt32"),
    ("packages/physics/hull.mojo", "var nx: Array", "var ny: Array"),
    ("packages/physics/mesh.mojo", "var triangle_count: Int", "var node_count: Int"),
    ("packages/physics/joint_bank.mojo", "var stiffness: Float32", "var damping: Float32"),
    ("packages/physics/joint_bank.mojo", "var travel: Float32", "var rate: Float32"),
    ("packages/physics/joint_bank.mojo", "var joints_ptr: Int", "var events_ptr: Int"),
    ("modules/sim_runtime/clip_resource.mojo", "var music: ClipPlay", "var plays: UInt32"),
    ("modules/sim_runtime/clip_resource.mojo", "var gain: Float32", "var pan: Float32"),
    ("modules/sim_runtime/cue_resource.mojo", "var level: Float32", "var occlusion: Float32"),
    ("modules/sim_runtime/crossed_cue_resource.mojo", "var dropped: Bool", "var reported: Bool"),
    ("packages/animation/cues.mojo", "var payload_u32: UInt32", "var clip: UInt32"),
    ("modules/sim_runtime/hud_resource.mojo", "var count: Int\n", "var anchor_count: Int\n"),
    ("modules/sim_runtime/hud_resource.mojo", "var first: UInt32", "var count: UInt32"),
    ("modules/sim_runtime/joint_resource.mojo", "var refused: Bool", "var reported: Bool"),
    ("modules/sim_runtime/joint_resource.mojo", "var owners: Pointer[UInt64", "var slots: Pointer[UInt32"),
    ("modules/sim_runtime/level_colliders.mojo", "var point_count: UInt32", "var triangle_count: UInt32"),
    ("modules/sim_runtime/motion_resource.mojo", "var count: Int", "var dropped: Int"),
    ("modules/sim_runtime/motion_resource.mojo", "var x: Float32", "var y: Float32"),
    ("modules/sim_runtime/swarm_resource.mojo", "var voxel_slots: UInt32", "var pad: UInt32"),
    ("modules/sim_runtime/input_resource.mojo", "var map: InputActionMap", "var waiting: Bool"),
    ("modules/sim_runtime/settings.mojo", "var io: HostIoTable", "var fault: SettingsFault"),
    ("modules/scene/scene_state.mojo", "var cam_yaw: Float32", "var cam_pitch: Float32"),
    ("runtime/abi/host.mojo", "var render_table_ptr: UInt64", "var stream_table_ptr: UInt64"),
    ("runtime/abi/host.mojo", "var remove_file_fn: RemoveFileFn", "var save_root: UInt64"),
)
# A field that compiles with another type of the same size.
RETYPED_FIELD = ("modules/scene/scene_state.mojo", "var orbit_leads: UInt32", "var orbit_leads: Int32")
PRINT_LAYOUT = """from sim_runtime.project_layout import project_layout_hash


def main():
    print(project_layout_hash())
"""


def compile_systems(stage: Path, generation: int, owner: str) -> None:
    job = build_project_systems(stage, staged_library(stage, generation))
    if job.returncode != 0:
        raise AssertionError(f"The systems of the {owner} do not compile:\n{job.stderr or job.stdout}")


def scaffold(stage: Path, template: str) -> Path:
    """Creates a project and builds its systems as generation 1."""
    project = stage / "Test Game"
    create_project(project, template)
    (stage / "game_systems").symlink_to(project / "systems", target_is_directory=True)
    compile_systems(stage, 1, f"{template} template")
    return project


def play_blank(stage: Path, project: Path) -> None:
    """Rebuilds after a saved edit and reloads the module during Play."""
    source = stage / "game_systems"
    first = fingerprint(source)
    gameplay = source / "gameplay.mojo"
    code = gameplay.read_text()
    gameplay.write_text(code.replace("var step = 2 * dt", "var step = -2 * dt"))
    if fingerprint(source) == first:
        raise AssertionError("A saved movement edit was ignored")
    build(stage, 2)
    if (stage / "ready").read_text().splitlines()[0] != "2 0":
        raise AssertionError("Build did not publish the edited module")
    gameplay.write_text(code)
    subprocess.run(["mojo", "run", "-O3", "--Werror", "-I", "packages", "-I", "modules", "-I", "runtime",
                    "-I", "deps/phoenix/src", "-I", str(project),
                    "tests/test_project_systems.mojo", str(staged_library(stage, 1)),
                    str(staged_library(stage, 2))], cwd=ROOT, check=True)


def play_third_person(stage: Path, project: Path) -> None:
    subprocess.run(["mojo", "run", "-O3", "--Werror", "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "deps/phoenix/src",
                    "tests/test_project_third_person.mojo", str(staged_library(stage, 1)),
                    str(project / "main.mscene")], cwd=ROOT, check=True)


def play_world(stage: Path) -> None:
    """Loads two builds of the probe systems over one world, as a hot reload does."""
    systems = stage / "game_systems"
    systems.mkdir()
    code = (ROOT / "tests" / "project_world_probe.mojo").read_text(encoding="utf-8")
    for generation in (1, 2):
        (systems / "__init__.mojo").write_text(
            code.replace("BUILD: UInt32 = 1", f"BUILD: UInt32 = {generation}"), encoding="utf-8")
        compile_systems(stage, generation, "probe")
    subprocess.run(["mojo", "run", "-O3", "--Werror", "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "deps/phoenix/src",
                    "-I", str(stage), "tests/test_project_world.mojo", str(staged_library(stage, 1)),
                    str(staged_library(stage, 2))], cwd=ROOT, check=True)


def play_terrain(stage: Path) -> None:
    """Builds the systems of the terrain sample as a project, and plays them over a fake swarm table."""
    sample = ROOT / "samples" / "procgen_nav_terrain"
    (stage / "game_systems").symlink_to(sample / "systems", target_is_directory=True)
    compile_systems(stage, 1, "terrain sample")
    subprocess.run(["mojo", "run", "-O3", "--Werror", "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "deps/phoenix/src",
                    "-I", str(sample), "tests/test_procgen_nav_terrain.mojo"], cwd=ROOT, check=True)


def check_layout_hash(stage: Path) -> None:
    """Prints the hash from engine sources in which a shared type has other fields or cases. It has to change."""
    for folder in ("packages", "modules", "runtime"):
        shutil.copytree(ROOT / folder, stage / folder)
    program = stage / "print_layout.mojo"
    program.write_text(PRINT_LAYOUT, encoding="utf-8")

    def layout() -> str:
        return subprocess.run(["mojo", "run", "-O0", "-I", "packages", "-I", "modules", "-I", "runtime",
                              "-I", str(ROOT / "deps/phoenix/src"), program.name],
                              cwd=stage, check=True, stdout=subprocess.PIPE, text=True).stdout

    ours = layout()
    for path, first, second in (*SHARED_FIELDS, RETYPED_FIELD):
        source = stage / path
        code = source.read_text(encoding="utf-8")
        in_place = 0 if (path, first, second) == RETYPED_FIELD else 1
        if code.count(first) != 1 or code.count(second) != in_place:
            raise AssertionError(f"{path} no longer has one {first!r} and {in_place} {second!r}. Update the edits above")
        source.write_text(code.replace(first, "\0").replace(second, first).replace("\0", second), encoding="utf-8")
        if layout() == ours:
            raise AssertionError(f"project_layout_hash() accepts {path} with {first!r} and {second!r} exchanged")
        source.write_text(code, encoding="utf-8")


def main() -> None:
    play = {"blank": play_blank, "third-person": play_third_person}
    for template in TEMPLATES:
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            project = scaffold(stage, template)
            if template in play:
                play[template](stage, project)
    for check in (play_world, play_terrain, check_layout_hash):
        with tempfile.TemporaryDirectory() as directory:
            check(Path(directory))


if __name__ == "__main__":
    main()
