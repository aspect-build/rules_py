"""A test that starts a binary in its data through a runfiles library.

The binary gets the test's runfiles environment and a path that the library
chose: in the test's runfiles tree, or in `bazel-out` through the manifest.
Bazel builds no runfiles of its own for a binary that is only a data
dependency, so CI builds this test alone.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest

import runfiles


class RunfilesLibraryTest(unittest.TestCase):
    def test_start_data_binary(self) -> None:
        r = runfiles.Create()
        self.assertIsNotNone(r)
        # source_repo skips CurrentRepository's caller-frame inspection, which
        # cannot see through the venv's site-packages indirection.
        app = r.Rlocation(sys.argv[1], source_repo="")
        self.assertIsNotNone(app, sys.argv[1])
        result = subprocess.run(
            [app],
            cwd=tempfile.gettempdir(),
            env={**os.environ, **r.EnvVars()},
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result)
        report = json.loads(result.stdout)
        self.assertNotEqual(report["prefix"], report["base_prefix"])
        self.assertEqual(report["child"], report["prefix"])
        self.assertEqual(report["worker"], report["prefix"])


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
