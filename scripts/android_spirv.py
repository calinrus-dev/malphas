"""Opt-in workaround for Android drivers rejecting acyclic OpTypeForwardPointer."""

import struct
from graphlib import CycleError, TopologicalSorter


def lower_forward_pointers(data: bytes) -> bytes:
    """Reorder core type declarations in a validated, little-endian SPIR-V module.

    Keep the IDs, header and all other instructions intact. Validate the returned
    module with spirv-val before publishing it, including for extension types.
    """
    if len(data) < 20 or len(data) % 4 or data[:4] != b"\x03\x02\x23\x07":
        raise ValueError("Invalid SPIR-V header or length")
    types, dependencies, forward = {}, {}, {}
    instructions = []
    offset = 20
    while offset < len(data):
        op, count = struct.unpack_from("<HH", data, offset)
        if not count or offset + 4 * count > len(data):
            raise ValueError("Invalid SPIR-V instruction length")
        if op == 54:  # OpFunction starts the untouched remainder of the module.
            break
        inst = struct.unpack_from(f"<{count}I", data, offset)
        offset += 4 * count
        if op == 39:  # OpTypeForwardPointer has no result ID.
            if count != 3 or inst[1] in forward or inst[1] in types:
                raise ValueError("Invalid OpTypeForwardPointer")
            forward[inst[1]] = inst[2]
            continue
        if op in (23, 24, 25, 27, 28, 29, 30, 32, 33):
            if count < (4 if op == 32 else 2) or inst[1] in types:
                raise ValueError("Invalid SPIR-V type declaration")
            types[inst[1]] = len(instructions)
            # Struct and function operands are all types. A pointer starts with
            # storage class. For arrays etc. only the first operand is a type.
            if op in (30, 33):
                dependencies[inst[1]] = inst[2:]
            elif op == 32:
                dependencies[inst[1]] = inst[3:4]
            else:
                dependencies[inst[1]] = inst[2:3]
        instructions.append(inst)

    if not forward:
        return data
    for target, storage in forward.items():
        ptr = instructions[types[target]] if target in types else ()
        if len(ptr) != 4 or ptr[0] & 0xFFFF != 32 or ptr[2] != storage:
            raise ValueError(f"Missing or mismatched OpTypePointer %{target}")

    # Delay a type only until its last prerequisite. Never move a declaration
    # before an array length constant or reorder non-type instructions.
    positions = {}
    moved, delayed = set(), {}
    try:
        for target in TopologicalSorter(dependencies).static_order():
            if target not in types:  # Scalar and opaque types stay in place.
                continue
            index = types[target]
            pos = max([index] + [positions.get(dep, 0) for dep in dependencies[target]])
            positions[target] = pos
            if pos > index:
                moved.add(index)
                delayed.setdefault(pos, []).append(instructions[index])
    except CycleError as exc:
        raise ValueError("Recursive SPIR-V type graph requires forward pointers") from exc

    result = bytearray(data[:20])
    for index, inst in enumerate(instructions):
        if index in moved:
            continue
        op = inst[0] & 0xFFFF
        # OpUndef, OpVariable, OpConstant* and OpSpecConstant* use a result type.
        if op in (1, 59) or 41 <= op <= 46 or 48 <= op <= 52:
            if len(inst) < 3 or positions.get(inst[1], 0) > index:
                raise ValueError("Cannot move a type after a value that uses it")
        for item in (inst, *delayed.get(index, ())):
            result.extend(struct.pack(f"<{len(item)}I", *item))
    result.extend(data[offset:])
    return bytes(result)


def main() -> int:
    import shutil
    import subprocess
    import tempfile
    from pathlib import Path

    from build_shaders import OUT_DIR, ROOT, TARGETS

    validator = shutil.which("spirv-val")
    if not validator:
        raise SystemExit("Install SPIRV-Tools (spirv-val) before preparing Android shaders")
    dest = ROOT / "build" / "android-arm64-player" / "shaders"
    dest.parent.mkdir(parents=True, exist_ok=True)
    changed = 0
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        for _, _, _, name, _, _ in TARGETS:
            source = (OUT_DIR / name).read_bytes()
            try:
                result = lower_forward_pointers(source)
            except ValueError as exc:
                raise SystemExit(f"{name}: {exc}") from exc
            changed += result != source
            path = Path(tmp) / name
            path.write_bytes(result)
            subprocess.run([validator, "--target-env", "vulkan1.3", "--scalar-block-layout", path], check=True)

        dest.mkdir(exist_ok=True)
        for path in Path(tmp).iterdir():
            path.replace(dest / path.name)
    print(f"PASS ANDROID SPIR-V | {len(TARGETS)} validated, {changed} reordered in {dest.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
