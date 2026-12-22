"""A Windows binary must run in its venv, however it is started.

`bazel run` and a double click give the binary no runfiles environment, and a
program that another Bazel binary starts inherits that binary's.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class LaunchTest(unittest.TestCase):
    def check(self, **extra: str) -> None:
        env = {k: v for k, v in os.environ.items() if "RUNFILES" not in k.upper()}
        for arg in sys.argv[1:]:
            version, app = arg.split("=")
            with self.subTest(version):
                result = subprocess.run(
                    [str(Path(app).absolute())],
                    cwd=tempfile.gettempdir(),
                    env={**env, **extra},
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result)
                report = json.loads(result.stdout)
                self.assertEqual(
                    report["version"], [int(v) for v in version.split(".")]
                )
                self.assertNotEqual(report["prefix"], report["base_prefix"])
                self.assertEqual(report["child"], report["prefix"])
                self.assertEqual(report["worker"], report["prefix"])

    def test_no_runfiles_environment(self) -> None:
        self.check()

    def test_environment_names_other_runfiles(self) -> None:
        self.check(RUNFILES_DIR=tempfile.gettempdir())

    def test_environment_names_other_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp, "MANIFEST")
            manifest.write_text(
                f"_main/other.exe {Path(tmp, 'other.exe').as_posix()}\n"
            )
            self.check(RUNFILES_MANIFEST_FILE=str(manifest), RUNFILES_MANIFEST_ONLY="1")


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
