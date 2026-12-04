"""A sourceless venv imports its bytecode and refuses to run optimized."""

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

    def test_refuses_optimization(self) -> None:
        for args, env in (
            (["-O"], {}),
            ([], {"PYTHONOPTIMIZE": "1"}),
        ):
            result = subprocess.run(
                [PYTHON, *args, "-c", "pass"],
                capture_output=True,
                text=True,
                env=dict(os.environ, **env),
            )
            self.assertEqual(result.returncode, 1, (args, env, result.stderr))
            self.assertIn("sourceless bytecode is unoptimized", result.stderr)


if __name__ == "__main__":
    unittest.main()
