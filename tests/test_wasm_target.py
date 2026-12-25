"""The WebAssembly core: the toolchain limit it works around, and the SDK tests inside the module."""

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import build_wasm  # noqa: E402

MISSING = [tool for tool in ("mojo", "clang", "wasm-ld", "node") if not shutil.which(tool)]


class RetargetTest(unittest.TestCase):
    def test_rejects_ir_with_another_data_layout(self) -> None:
        ir = 'target datalayout = "e-m:e-p:64:64-i64:64-n64-S128"\ntarget triple = "x86_64-unknown-linux-gnu"\n'
        with self.assertRaisesRegex(RuntimeError, "data layout"):
            build_wasm.retarget_ir(ir, "e-m:e-p:32:32")


@unittest.skipIf(MISSING, f"not in PATH: {', '.join(MISSING)}")
class WasmCoreTest(unittest.TestCase):
    def test_mojo_has_no_wasm_backend(self) -> None:
        """When this fails, Mojo can emit wasm32 itself and build_wasm.py no longer needs riscv32 IR."""
        with tempfile.TemporaryDirectory() as out:
            source = Path(out) / "add.mojo"
            source.write_text('@export("add")\ndef add(a: Int32, b: Int32) abi("C") -> Int32:\n    return a + b\n')
            command = ["mojo", "build", "--emit", "object", str(source), "-o", f"{out}/add.o", "--target-triple"]
            direct = subprocess.run([*command, build_wasm.TRIPLE], capture_output=True, text=True)
            self.assertNotEqual(direct.returncode, 0)
            self.assertIn("No available targets are compatible with triple", direct.stderr)

    def test_sdk_runs_in_wasm(self) -> None:
        core = build_wasm.build_wasm(ROOT / "build" / "wasm")
        self.assertEqual(core.read_bytes()[:8], b"\0asm\x01\0\0\0")
        build_wasm.run_wasm_tests(core.parent)


if __name__ == "__main__":
    unittest.main()
