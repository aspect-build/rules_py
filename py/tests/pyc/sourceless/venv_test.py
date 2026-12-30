"""A sourceless venv imports its bytecode, including under -O / PYTHONOPTIMIZE."""

import os
import subprocess
import unittest

PYTHON = "py/tests/pyc/sourceless/.venv/bin/python"
PROBE = "import mod, importlib.machinery as m; assert isinstance(mod.__loader__, m.SourcelessFileLoader); print(mod.VALUE)"


class SourcelessVenvTest(unittest.TestCase):
    def test_imports_bytecode(self) -> None:
        self.assertFalse(os.path.exists("py/tests/pyc/sourceless/mod.py"))
        result = subprocess.run([PYTHON, "-B", "-c", PROBE], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "mod")

    def test_loads_bytecode_under_optimization(self) -> None:
        for args, env in (
            (["-O"], {}),
            ([], {"PYTHONOPTIMIZE": "1"}),
        ):
            result = subprocess.run(
                [PYTHON, *args, "-B", "-c", PROBE],
                capture_output=True,
                text=True,
                env=dict(os.environ, **env),
            )
            self.assertEqual(result.returncode, 0, (args, env, result.stderr))
            self.assertEqual(result.stdout.strip(), "mod")


if __name__ == "__main__":
    unittest.main()
