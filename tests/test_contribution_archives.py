"""Release archives carry no trace of the builder, and the symbol gate cannot pass without a symbol reader."""

import os
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import package_common


class ReleaseArchive(unittest.TestCase):
    def test_identical_content_gives_identical_bytes_without_the_builder(self):
        archives = []
        with tempfile.TemporaryDirectory() as directory:
            for run, stamp in enumerate((1_000_000_000, 1_500_000_000)):
                stage = Path(directory) / str(run) / "bundle"
                (stage / "lib").mkdir(parents=True)
                for name, mode in (("lib/core.so", 0o775), ("SHA256SUMS", 0o600)):
                    (stage / name).write_bytes(b"content")
                    (stage / name).chmod(mode)
                    os.utime(stage / name, (stamp, stamp))
                archive = stage.with_name("bundle.tar.gz")
                package_common._write_tar_gz(archive, [(stage, "bundle")])
                archives.append(archive.read_bytes())
            self.assertEqual(*archives)
            with tarfile.open(archive) as tf:
                members = tf.getmembers()
                self.assertEqual([m.name for m in members], ["bundle", "bundle/SHA256SUMS", "bundle/lib",
                                                             "bundle/lib/core.so"])
                self.assertEqual({(m.uid, m.gid, m.uname, m.gname, m.mtime) for m in members}, {(0, 0, "", "", 0)})
                if os.name != "nt":
                    self.assertEqual([m.mode for m in members], [0o755, 0o644, 0o755, 0o755])

    def test_symbol_gate_fails_when_nothing_can_read_the_symbols(self):
        with patch.object(package_common.shutil, "which", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "llvm-nm"):
                package_common._assert_zero_editor_symbols(Path("libmalphas_player.so"))


if __name__ == "__main__":
    unittest.main()
