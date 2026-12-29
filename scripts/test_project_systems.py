"""Compile every project template, play the blank and the third-person one, and reload systems over a running world."""

from pathlib import Path
import shutil
import subprocess
import tempfile

from build_core import build_project_systems
from new_project import TEMPLATES, create_project
from project_editor import ROOT, build, fingerprint, staged_library

# A type that the host and the systems read in place, by its file, and two of its fields that have one size.
SHARED_FIELDS = (
    ("packages/ecs/api.mojo", "var _alloc: AllocPagesFn", "var _free: FreePagesFn"),
    ("packages/ecs/registry.mojo", "var address: UInt64", "var op_fn: UInt64"),
    ("packages/ecs/saved_state.mojo", "var capacity: Int", "var size: Int"),
    ("packages/hud/button.mojo", "var focused: UInt32", "var hovered: UInt32"),
    ("packages/physics/hull.mojo", "var nx: Array", "var ny: Array"),
    ("packages/physics/mesh.mojo", "var triangle_count: Int", "var node_count: Int"),
    ("packages/physics/joint_bank.mojo", "var stiffness: Float32", "var damping: Float32"),
    ("packages/physics/joint_bank.mojo", "var travel: Float32", "var rate: Float32"),
    ("packages/physics/joint_bank.mojo", "var joints_ptr: Int", "var events_ptr: Int"),
    ("modules/sim_runtime/clip_resource.mojo", "var music: ClipPlay", "var plays: UInt32"),
    ("modules/sim_runtime/clip_resource.mojo", "var gain: Float32", "var pan: Float32"),
    ("modules/sim_runtime/joint_resource.mojo", "var refused: Bool", "var reported: Bool"),
    ("modules/sim_runtime/joint_resource.mojo", "var owners: Pointer[UInt64", "var slots: Pointer[UInt32"),
    ("modules/sim_runtime/level_colliders.mojo", "var point_count: UInt32", "var triangle_count: UInt32"),
    ("modules/sim_runtime/motion_resource.mojo", "var count: Int", "var dropped: Int"),
    ("modules/sim_runtime/motion_resource.mojo", "var x: Float32", "var y: Float32"),
)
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


def check_layout_hash(stage: Path) -> None:
    """Prints the hash from engine sources in which two fields of a shared type traded places. It has to change."""
    for folder in ("packages", "modules"):
        shutil.copytree(ROOT / folder, stage / folder)
    program = stage / "print_layout.mojo"
    program.write_text(PRINT_LAYOUT, encoding="utf-8")

    def layout() -> str:
        return subprocess.run(["mojo", "run", "-O0", "-I", "packages", "-I", "modules",
                              "-I", str(ROOT / "runtime"), "-I", str(ROOT / "deps/phoenix/src"), program.name],
                              cwd=stage, check=True, stdout=subprocess.PIPE, text=True).stdout

    ours = layout()
    for path, first, second in SHARED_FIELDS:
        source = stage / path
        code = source.read_text(encoding="utf-8")
        if code.count(first) != 1 or code.count(second) != 1:
            raise AssertionError(f"{path} no longer has one {first!r} and one {second!r}. Update SHARED_FIELDS")
        source.write_text(code.replace(first, "\0").replace(second, first).replace("\0", second), encoding="utf-8")
        if layout() == ours:
            raise AssertionError(f"project_layout_hash() accepts {path} with {first!r} and {second!r} swapped")
        source.write_text(code, encoding="utf-8")


def main() -> None:
    play = {"blank": play_blank, "third-person": play_third_person}
    for template in TEMPLATES:
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            project = scaffold(stage, template)
            if template in play:
                play[template](stage, project)
    for check in (play_world, check_layout_hash):
        with tempfile.TemporaryDirectory() as directory:
            check(Path(directory))


if __name__ == "__main__":
    main()
