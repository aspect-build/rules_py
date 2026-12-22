"""A venv must also work when Bazel makes a runfiles manifest but no tree.

`sys.executable` and a binary in a test's data are then files in `bazel-out`.
They have no runfiles of their own, and only the test's manifest names them.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest


def rlocation(path: str) -> str:
    """Look up a runfile without a runfiles library, which would be a dependency."""
    if "RUNFILES_MANIFEST_FILE" not in os.environ:
        return os.path.join(os.environ["RUNFILES_DIR"], path)
    with open(os.environ["RUNFILES_MANIFEST_FILE"], encoding="utf-8") as manifest:
        return dict(line.rstrip("\n").split(" ", 1) for line in manifest)[path]


class ManifestOnlyTest(unittest.TestCase):
    def output(self, *command: str) -> str:
        result = subprocess.run(
            command, cwd=tempfile.gettempdir(), capture_output=True, text=True
        )
        self.assertEqual(result.returncode, 0, result)
        return result.stdout

    def test_sys_executable(self) -> None:
        self.assertNotEqual(sys.prefix, sys.base_prefix)
        child = self.output(sys.executable, "-c", "import sys; print(sys.prefix)")
        self.assertEqual(child.strip(), sys.prefix)

    def test_data_binary(self) -> None:
        report = json.loads(self.output(rlocation(sys.argv[1])))
        self.assertNotEqual(report["prefix"], report["base_prefix"])
        self.assertNotEqual(report["prefix"], sys.prefix)
        self.assertEqual(report["child"], report["prefix"])


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
