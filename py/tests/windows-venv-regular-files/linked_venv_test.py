"""An IDE must be able to use the venv that `py_venv_link` links into a workspace.

It starts `python.exe` through the link, whose name doesn't end in `.runfiles`,
and without a runfiles environment.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PACKAGE = "py/tests/windows-venv-regular-files"
VENV = f"{PACKAGE}/.linked_app.venv"
PROBE = "import sys, first_party; print(sys.prefix)"


class LinkedVenvTest(unittest.TestCase):
    def output(self, *command: str, env: dict[str, str]) -> str:
        result = subprocess.run(
            command,
            cwd=tempfile.gettempdir(),
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result)
        return result.stdout

    def test_python_through_the_link(self) -> None:
        workspace = tempfile.mkdtemp(dir=os.environ.get("TEST_TMPDIR"))
        # The variables that `bazel run` sets for the link target.
        link_env = {
            "BAZEL_TARGET": f"//{PACKAGE}:linked_app.venv_link",
            "BAZEL_WORKSPACE": "_main",
            "BUILD_WORKING_DIRECTORY": workspace,
            "VIRTUAL_ENV": VENV,
        }
        self.output(
            str(Path(sys.argv[1]).absolute()),
            "--name=venv",
            env={**os.environ, **link_env},
        )
        venv = Path(workspace, "venv", "_main", VENV)
        self.assertNotIn(".runfiles", str(venv.relative_to(workspace)))
        ide_env = {k: v for k, v in os.environ.items() if "RUNFILES" not in k.upper()}
        python = str(venv / "bin" / "python.exe")
        prefix = self.output(python, "-c", PROBE, env=ide_env).strip()
        self.assertTrue(os.path.samefile(prefix, venv), prefix)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
