"""The TSan gates fail when a ring index that the kernel shares loses its atomic access."""

import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import verify_abi  # noqa: E402

SOURCE = ROOT / "pal" / "pal_stream.c"
# The other atomic accesses of the queue touch a word that only the client writes, on the client thread.
SHARED = {
    "completion tail load": (r"atomic_load_explicit\(\(_Atomic uint32_t\*\)q->cq_tail, memory_order_acquire\)", "*q->cq_tail", 2),
    "completion head store": (
        r"atomic_store_explicit\(\(_Atomic uint32_t\*\)q->cq_head, head, memory_order_release\)", "*q->cq_head = head", 1),
}


@unittest.skipUnless(sys.platform == "linux", "io_uring and the linker wraps are Linux only")
class TsanGates(unittest.TestCase):
    def test_plain_access_to_a_shared_index_is_a_race(self) -> None:
        text = SOURCE.read_text(encoding="utf-8")
        (ROOT / "build").mkdir(exist_ok=True)
        for name, (atomic, plain, count) in SHARED.items():
            sites = list(re.finditer(atomic, text))
            self.assertEqual(len(sites), count, name)
            for site in sites:
                line = text.count("\n", 0, site.start()) + 1
                with self.subTest(name, line=line), tempfile.TemporaryDirectory(dir=ROOT / "build") as tmp:
                    source = Path(tmp) / "pal_stream.c"
                    source.write_text(text[:site.start()] + plain + text[site.end():], encoding="utf-8")
                    with self.assertRaises(subprocess.CalledProcessError) as failed:
                        verify_abi.run_tsan_gates(Path(tmp), source)
                    self.assertEqual(failed.exception.returncode, 66, "the exit code of a TSan report")


if __name__ == "__main__":
    unittest.main()
