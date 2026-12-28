"""Plan and apply updates to unmodified starter systems from the local template."""

import json
from pathlib import Path
import re
import shutil
import stat
import tempfile

from new_project import (
    BASELINE, SYSTEM_FILES, TEMPLATE, TEMPLATES, system_hashes, template_baseline, template_contents,
)

# SHA-256 of systems/__init__.mojo in the retired `voxel` template, the same in every release. The records of v0.1 do not
# name their template, so without this hash their projects would get the files of `blank`.
VOXEL_INIT = "55698ef585104537397634db24396be2c7408bf947bf93cbc90f1efa386bbc29"


def _manual(message: str) -> dict:
    return {"status": "manual", "changes": [], "warnings": [message]}


def _manifest(path: Path) -> dict[str, str]:
    """Match the schema and field limits in runtime/workbench/project.mojo."""
    if path.stat().st_size > 4096:
        raise ValueError(f"{path} exceeds 4096 bytes")
    fields = {}
    for raw in path.read_bytes().split(b"\n"):
        line = raw.removesuffix(b"\r")
        if not line or line.startswith(b"#"):
            continue
        key, _, value = line.decode("ascii").partition("=")
        if not key or not value or key in fields:
            raise ValueError(f"Invalid or duplicate field in {path}")
        fields[key] = value
    if "schema" not in fields:
        raise ValueError(f"Missing schema in {path}")
    if fields["schema"] != "1":
        return fields
    if fields.keys() - {"pak"} != {"schema", "scenes", "assets", "systems", "width", "height"}:
        raise ValueError(f"Unknown or missing fields in {path}")
    for key in ("width", "height"):
        value = fields[key]
        if not re.fullmatch(r"[0-9]{1,5}", value) or not 1 <= int(value) <= 16384:
            raise ValueError(f"Invalid {key} in {path}")
    if len(fields["scenes"]) > 255:
        raise ValueError(f"Scene list exceeds 255 bytes in {path}")
    names = [fields["systems"], fields["assets"], *fields["scenes"].split(",")]
    if "pak" in fields:
        names.append(fields["pak"])
    for name in names:
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,31}", name) or re.fullmatch(
                r"CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9]", name.upper()):
            raise ValueError(f"Invalid scene or folder name in {path}")
    return fields


def read_manifest(path: Path) -> dict[str, str]:
    """Fields of a project that this engine can open. `_manifest` does not check those of another schema."""
    fields = _manifest(path)
    if fields["schema"] != "1":
        raise ValueError(f"Unsupported schema in {path}")
    return fields


def _scene_pack(fields: dict[str, str]) -> str | None:
    """Project-relative path of the scene pack named by `pak=`."""
    return f"{fields['assets']}/{fields['pak']}.mpak" if "pak" in fields else None


def validate_project(project_dir: Path) -> dict[str, str]:
    """Validates malphas.project schema, declared scenes, assets folder, and systems folder."""
    if not project_dir.is_dir():
        raise FileNotFoundError(f"Project directory does not exist: {project_dir}")
    manifest_path = project_dir / "malphas.project"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Missing malphas.project in {project_dir}")

    fields = read_manifest(manifest_path)

    systems_dir = project_dir / fields["systems"]
    if not systems_dir.is_dir() or not (systems_dir / "__init__.mojo").is_file():
        raise FileNotFoundError(
            f"Missing systems package '{fields['systems']}/__init__.mojo' in {project_dir}"
        )

    assets_dir = project_dir / fields["assets"]
    if assets_dir.exists() and not assets_dir.is_dir():
        raise NotADirectoryError(f"Assets path '{fields['assets']}' is not a directory in {project_dir}")

    for scene_name in fields["scenes"].split(","):
        scene_file = project_dir / f"{scene_name}.mscene"
        if not scene_file.is_file() or scene_file.stat().st_size == 0:
            raise FileNotFoundError(f"Missing or empty scene '{scene_name}.mscene' in {project_dir}")

    pak = _scene_pack(fields)
    if pak and not (project_dir / pak).is_file():
        raise FileNotFoundError(f"Missing scene pack '{pak}' in {project_dir}")

    return fields


def _linked_directory(path: Path) -> bool:
    info = path.lstat()
    attributes = getattr(info, "st_file_attributes", 0)
    return stat.S_ISLNK(info.st_mode) or bool(attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT)


def _regular(path: Path) -> bool:
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False
    return stat.S_ISREG(info.st_mode) and info.st_nlink == 1


def _replace(path: Path, expected: bytes, data: bytes) -> None:
    """Stage next to the destination and check for edits before publishing."""
    if _linked_directory(path.parent):
        raise OSError(f"{path.parent} became a link")
    stream = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    staged = Path(stream.name)
    try:
        with stream:
            stream.write(data)
        if not _regular(path) or path.read_bytes() != expected:
            raise OSError(f"{path} changed while updating")
        shutil.copymode(path, staged)
        staged.replace(path)
    finally:
        staged.unlink(missing_ok=True)


def _apply(folder: Path, before: dict[str, bytes], changes: dict[str, bytes]) -> str:
    backup = Path(tempfile.mkdtemp(prefix=".malphas-backup-", dir=folder))
    replaced = []
    try:
        for name in changes:
            copy = backup / name
            copy.parent.mkdir(exist_ok=True)
            copy.write_bytes(before[name])
            shutil.copymode(folder / name, copy)
        for name, data in changes.items():
            _replace(folder / name, before[name], data)
            replaced.append(name)
    except OSError as error:
        failed = []
        for name in reversed(replaced):
            try:
                _replace(folder / name, changes[name], before[name])
            except OSError:
                failed.append(name)
        detail = f" Restore manually: {', '.join(failed)}." if failed else ""
        raise OSError(f"{error}.{detail} Backup directory: {backup}") from error
    return str(backup)


def update_project(folder: Path, apply: bool = False) -> dict:
    """Compare local, original and incoming bytes. Only apply a conflict-free plan."""
    for root in (folder, TEMPLATE):
        manifest = root / "malphas.project"
        if _linked_directory(root) or manifest.is_symlink():
            return _manual(f"Use a real directory and manifest without links at {root}.")
        if not manifest.is_file():
            raise ValueError(f"Missing project manifest: {manifest}")
        fields = _manifest(manifest)
        if fields["schema"] != "1":
            return _manual(f"Unsupported schema in {root}/malphas.project. Use a matching engine.")
        if fields["systems"] != "systems" or fields["assets"].lower() == "systems":
            return _manual("Custom folder layout. Merge examples/project/systems into your systems manually.")
        systems = root / "systems"
        if not systems.is_dir() or _linked_directory(systems):
            return _manual(f"Missing or linked {systems}. Review the real files manually.")

    record = folder / BASELINE
    if not _regular(record):
        return _manual(f"Missing or linked {BASELINE}. Compare with a fresh project before adopting its baseline.")
    saved = record.read_bytes()
    try:
        baseline = json.loads(saved)
    except ValueError:
        baseline = None
    if (not isinstance(baseline, dict) or baseline.keys() - {"template"} != {"schema", "files"}
            or type(baseline["schema"]) is not int or baseline["schema"] != 1
            or baseline.get("template", "blank") not in (*TEMPLATES, "voxel")):
        return _manual(f"Invalid or unsupported {BASELINE}. Restore a known good baseline.")
    hashes = baseline.get("files")
    if not isinstance(hashes, dict) or hashes.keys() != set(SYSTEM_FILES) or not all(
            isinstance(value, str) and re.fullmatch("[a-f0-9]{64}", value) for value in hashes.values()):
        return _manual(f"Unrecognized file list or hashes in {BASELINE}. Compare with a fresh project.")
    if baseline.get("template") == "voxel" or VOXEL_INIT in hashes.values():
        return _manual("This engine has no voxel template. Your systems stay as they are.")

    # Older records do not name the template, but they share a file with it.
    starters = {name: template_contents(name) for name in TEMPLATES if name != "blank"}
    template = baseline.get("template") or next(
        (name for name, files in starters.items() if system_hashes(files).items() & hashes.items()), "blank")
    before = {BASELINE: saved}
    incoming = {}
    for name in SYSTEM_FILES:
        if not _regular(folder / name) or not _regular(TEMPLATE / name):
            return _manual(f"Missing, linked or non-regular {name}. Review both copies manually.")
        before[name] = (folder / name).read_bytes()
        incoming[name] = starters[template][name] if template in starters else (TEMPLATE / name).read_bytes()

    local = system_hashes(before)
    target = system_hashes(incoming)
    changes = {}
    warnings = []
    conflicts = []
    for name in SYSTEM_FILES:
        if local[name] == target[name]:
            continue
        if local[name] == hashes[name]:
            changes[name] = incoming[name]
        elif target[name] == hashes[name]:
            warnings.append(f"Keeping local edits in {name}.")
        else:
            conflicts.append(name)
    if conflicts:
        return _manual(f"Both copies changed: {', '.join(conflicts)}. Merge from a fresh {template} project manually.")

    # Advance the baseline even when a manual merge already matches the template.
    updated = template_baseline(target, template)
    if json.loads(updated) != baseline:
        changes[BASELINE] = updated
    result = {"status": "available" if changes else "current", "warnings": warnings, "changes": list(changes)}
    if apply and changes:
        result["backup"] = _apply(folder, before, changes)
        result["status"] = "updated"
    return result
